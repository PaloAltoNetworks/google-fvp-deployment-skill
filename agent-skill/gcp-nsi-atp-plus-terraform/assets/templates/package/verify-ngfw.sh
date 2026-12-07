#!/usr/bin/env bash
# =====================================================================================
# verify-ngfw.sh - post-deploy check of the VM-Series configuration (read-only).
#
# The firewalls boot with producer/bootstrap_files/bootstrap.xml.tpl rendered by
# Terraform: one loopback per zone carrying that zone's internal LB forwarding-rule IP, so
# the LB health check (HTTPS 443 on the forwarding-rule IP) is answered. This script checks
# that those loopback IPs really match the load balancer:
#
#   1. expected loopbacks  - terraform output ngfw_loopbacks (what bootstrap.xml was rendered with)
#   2. actual LB IPs       - terraform output forwarding_rule_ips, else gcloud forwarding-rules list
#   3. uploaded file       - gs://<bucket>/config/bootstrap.xml contains those IPs + gateway
#   2b. inspection mode    - intercept / mirroring deployment group; with SSL decryption:
#                            forward-trust CA chains to the root CA, expiry; no keys in the bucket
#   4. LB backend health   - gcloud compute backend-services get-health
#   5. on-box status (XML API, read-only, needs the admin password): last commit result,
#      PAN-OS, licences, content versions, update schedule, decryption certificates
#      (keys stored encrypted), ssl-decrypt, decryption rule  -> ./configure-ngfw.sh status
#   6. (--ssh) on each firewall: show interface / routes / ssl-decrypt (read-only commands)
#
# Usage:
#   ./verify-ngfw.sh                 all checks (run 10-15 min after apply) - READ-ONLY
#   ./verify-ngfw.sh --no-health     skip the backend health check (right after apply)
#   ./verify-ngfw.sh --no-api        skip section 5 (no admin password needed)
#   ./verify-ngfw.sh --configure     if every check above passes: ./configure-ngfw.sh all
#                                    (upload decryption certificates, content update schedule,
#                                    install the latest threat / antivirus / WildFire content)
#   ./verify-ngfw.sh --configure --wait
#                                    right after apply: wait for the firewalls to boot first
#   ./verify-ngfw.sh --ssh           also log in to every firewall (keys/panw_admin), show commands only
#   ./verify-ngfw.sh --project P --region R --prefix X
#                                    no terraform state needed: read everything with gcloud
#   Options after --configure are passed to configure-ngfw.sh (e.g. --disable-decryption).
# Exit code: number of failed checks (0 = all good).
# =====================================================================================
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PRODUCER="$ROOT/producer"
CHECK_HEALTH=1
DO_SSH=0
DO_API=1
CONFIGURE=0
WAIT=0
CONF_ARGS=()
PROJECT="" REGION="" PREFIX="" PREFIX_SET=0
SSH_KEY="${SSH_KEY:-$ROOT/keys/panw_admin}"

while [ $# -gt 0 ]; do
  case "$1" in
    --no-health) CHECK_HEALTH=0 ;;
    --no-api)    DO_API=0 ;;
    --ssh)       DO_SSH=1 ;;
    --wait)      WAIT=1 ;;
    --configure) CONFIGURE=1 ;;
    --disable-decryption|--enable-decryption|--from-bucket|--force)
                 CONF_ARGS+=("$1") ;;
    --bucket)    CONF_ARGS+=("$1" "${2:?--bucket needs a value}"); shift ;;
    --project)   PROJECT="${2:?--project needs a value}"; shift ;;
    --region)    REGION="${2:?--region needs a value}"; shift ;;
    --prefix)    PREFIX="${2-}"; PREFIX_SET=1; shift ;;
    --ssh-key)   SSH_KEY="${2:?--ssh-key needs a value}"; shift ;;
    -h|--help)   sed -n '2,36p' "$0"; exit 0 ;;
    *) echo "unknown option: $1 (see --help)" >&2; exit 64 ;;
  esac
  shift
done

FAIL=0
ok()   { printf '  \033[1;32m[OK]\033[0m   %s\n' "$*"; }
bad()  { printf '  \033[1;31m[FAIL]\033[0m %s\n' "$*"; FAIL=$((FAIL + 1)); }
note() { printf '  \033[1;33m[INFO]\033[0m %s\n' "$*"; }
hdr()  { printf '\n\033[1;34m%s\033[0m\n' "$*"; }

command -v gcloud >/dev/null || { echo "gcloud not found" >&2; exit 1; }

tfvar() {  # simple string variable from producer/terraform.tfvars
  [ -f "$PRODUCER/terraform.tfvars" ] || return 0
  sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"\(.*\)\".*/\1/p" "$PRODUCER/terraform.tfvars" | head -1
}
tfout() {  # terraform output as JSON, empty if unavailable
  [ -f "$PRODUCER/main.tf" ] && command -v terraform >/dev/null || return 0
  terraform -chdir="$PRODUCER" output -json "$1" 2>/dev/null || true
}
# Flatten a {"zone":"ip",...} JSON map into sorted "zone ip" lines (no jq dependency).
map_lines() { tr -d '{}" \n' | tr ',' '\n' | sed -n 's/^\([^:]*\):\(.*\)$/\1 \2/p' | sort; }

# ---------------------------------------------------------------------- inputs
[ -n "$PROJECT" ] || PROJECT="$(tfvar project_id)"
[ -n "$REGION" ]  || REGION="$(tfvar region)"
[ "$PREFIX_SET" = 1 ] || PREFIX="$(tfvar prefix)"
if [ -z "$PROJECT" ] || [ -z "$REGION" ]; then
  echo "Cannot determine project/region: run from the package directory or pass --project/--region" >&2
  exit 64
fi
P="${PREFIX:+$PREFIX-}"

EXPECTED="$(tfout ngfw_loopbacks | map_lines)"
BOOT_JSON="$(tfout ngfw_bootstrap | tr -d '\n')"
jget() { printf '%s' "$BOOT_JSON" | sed -n "s/.*\"$1\":[[:space:]]*\"\([^\"]*\)\".*/\1/p"; }
BUCKET="$(jget bucket)"; OBJECT="$(jget object)"; GATEWAY="$(jget data_gateway)"
BACKEND="$(jget backend_service)"; MIG="$(jget instance_group)"
[ -n "$BACKEND" ] || BACKEND="${P}panw-lb"
[ -n "$MIG" ]     || MIG="${P}panw-mig"
[ -n "$OBJECT" ]  || OBJECT="config/bootstrap.xml"
XML=""

echo "Project: $PROJECT   Region: $REGION   Prefix: ${PREFIX:-<none>}"
# ---------------------------------------------------------------------- 1. LB IPs
hdr "1. Internal LB forwarding rules vs. firewall loopbacks"
ACTUAL="$(tfout forwarding_rule_ips | map_lines)"
SRC="terraform state"
if [ -z "$ACTUAL" ]; then
  SRC="gcloud"
  ACTUAL="$(gcloud compute forwarding-rules list --project "$PROJECT" \
      --filter="region:($REGION) AND name~^${P}panw-lb-rule-" \
      --format='value(name,IPAddress)' 2>/dev/null \
    | sed -n "s/^${P}panw-lb-rule-\([^[:space:]]*\)[[:space:]][[:space:]]*\([0-9.]*\)$/\1 \2/p" | sort)"
fi
if [ -z "$ACTUAL" ]; then
  bad "no forwarding rules named ${P}panw-lb-rule-<zone> found in $PROJECT/$REGION"
else
  ok "actual forwarding-rule IPs ($SRC):"
  printf '%s\n' "$ACTUAL" | sed 's/^/           /'
fi

if [ -z "$EXPECTED" ]; then
  note "no terraform output ngfw_loopbacks (producer not applied from this package?) - expecting loopbacks = forwarding rules"
  EXPECTED="$ACTUAL"
elif [ "$EXPECTED" = "$ACTUAL" ]; then
  ok "rendered loopbacks match the forwarding rules ($(printf '%s\n' "$EXPECTED" | wc -l | tr -d ' ') zone(s))"
else
  bad "rendered loopbacks DIFFER from the forwarding rules (expected < > actual):"
  diff <(printf '%s\n' "$EXPECTED") <(printf '%s\n' "$ACTUAL") | sed 's/^/           /'
  note "fix: ./deploy.sh producer (re-renders bootstrap.xml), then replace the firewalls (command below)"
fi

# ---------------------------------------------------------------------- 2. uploaded bootstrap.xml
hdr "2. bootstrap.xml in the bootstrap bucket"
if [ -z "$BUCKET" ]; then
  BUCKET="$(gcloud compute instance-templates list --project "$PROJECT" \
      --filter="name~^${P}panw-template" --sort-by=~creationTimestamp --limit=1 \
      --format=json 2>/dev/null \
    | tr -d '\n ' | sed -n 's/.*"key":"vmseries-bootstrap-gce-storagebucket","value":"\([^"]*\)".*/\1/p')"
fi
if [ -z "$BUCKET" ]; then
  bad "cannot find the bootstrap bucket (terraform output ngfw_bootstrap / instance template metadata)"
else
  XML="$(gcloud storage cat "gs://$BUCKET/$OBJECT" 2>/dev/null || true)"
  if [ -z "$XML" ]; then
    bad "gs://$BUCKET/$OBJECT not found - firewalls boot WITHOUT the loopback / health-check config"
    note "deployed with an older package? rebuild it and run ./deploy.sh producer"
  else
    ok "gs://$BUCKET/$OBJECT present"
    if command -v xmllint >/dev/null; then
      if printf '%s' "$XML" | xmllint --noout - 2>/dev/null; then ok "well-formed XML"
      else bad "bootstrap.xml is not well-formed XML"; fi
    fi
    if printf '%s' "$XML" | grep -q '<phash>\$5\$'; then ok "admin password hash present"
    else bad "admin <phash> missing/empty - the firewall would have no admin password"; fi
    if printf '%s' "$XML" | grep -q '<logical-router>'; then ok "routing: logical-router (Advanced Routing)"
    else bad "no <logical-router> section"; fi
    while read -r zone ip; do
      [ -n "${ip:-}" ] || continue
      if printf '%s' "$XML" | grep -q "<ip-netmask>$ip/32</ip-netmask>"; then ok "loopback for $zone = $ip"
      else bad "bootstrap.xml has no loopback address $ip/32 ($zone)"; fi
    done <<<"$EXPECTED"
    if [ -n "$GATEWAY" ]; then
      if printf '%s' "$XML" | grep -q "<ip-address>$GATEWAY</ip-address>"; then ok "default route via $GATEWAY"
      else bad "default route next hop $GATEWAY not found"; fi
    fi
    # Every rule needs a uuid, or PAN-OS 11.1 rejects every later commit.
    if command -v python3 >/dev/null; then
      noid="$(printf '%s' "$XML" | python3 -c '
import sys, xml.etree.ElementTree as ET
r = ET.fromstring(sys.stdin.read())
print(" ".join(e.get("name") for e in r.findall(".//rulebase/*/rules/entry") if not e.get("uuid")))' 2>/dev/null)"
      if [ -z "$noid" ]; then ok "all rules carry a uuid"; else bad "rules without uuid (later commits will fail): $noid"; fi
    fi
  fi
fi

# ---------------------------------------------------------------------- 2b. NSI mode + SSL decryption
MODE="$(jget mode)"
[ -n "$MODE" ] || MODE="$( [ -n "$XML" ] && printf '%s' "$XML" | grep -q '<ssl-decrypt>' && echo intercept || echo unknown)"
hdr "2b. Inspection mode / SSL decryption"
# gcloud may print bare names or full paths: compare the last path segment exactly.
dg_find() {
  gcloud network-security "$1" list --location=global --project "$PROJECT" --format='value(name)' 2>/dev/null \
    | awk -F/ -v want="${P}deployment-group" '$NF == want {print $NF; exit}'
}
DG_INT="$(dg_find intercept-deployment-groups)"
DG_MIR="$(dg_find mirroring-deployment-groups)"
if [ -n "$DG_INT" ]; then
  ok "in-line (packet intercept): ${DG_INT##*/}"
  MODE=intercept
elif [ -n "$DG_MIR" ]; then
  ok "out-of-band (packet mirroring): ${DG_MIR##*/}"
  MODE=mirroring
else
  note "no ${P}deployment-group found (gcloud network-security ... needs a recent gcloud)"
fi
SSL_TF="$(sed -n 's/^[[:space:]]*ssl_decryption[[:space:]]*=[[:space:]]*\([a-z]*\).*/\1/p' "$PRODUCER/terraform.tfvars" 2>/dev/null | head -1)"
if [ -n "$XML" ] && printf '%s' "$XML" | grep -q '<private-ke[y]>'; then
  # Packages built before configure-ngfw.sh put the keys into bootstrap.xml: PAN-OS keeps
  # them as plain PEM and every commit fails ("... failed to load: can't get key").
  # Section 5 shows whether the running firewalls are already fixed.
  note "bootstrap.xml in the bucket carries private keys (package built before configure-ngfw.sh):"
  note "  every NEW firewall booted from it fails its commits until: ./configure-ngfw.sh certs --from-bucket"
  note "  rebuild the package and run ./deploy.sh producer to remove the keys from the bucket"
  [ -z "$SSL_TF" ] && SSL_TF=bucket
fi
CERT_SRC="$(sed -n 's/^[[:space:]]*decrypt_cert_source[[:space:]]*=[[:space:]]*"\([a-z]*\)".*/\1/p' "$PRODUCER/terraform.tfvars" 2>/dev/null | head -1)"
if [ "$SSL_TF" = "true" ] && [ "$CERT_SRC" = "manual" ]; then
  note "SSL decryption with customer-managed certificates (decrypt_cert_source = manual) - on-box state in section 5"
  note "create them per the README section 'SSL decryption: choosing the forward-trust certificate', then ./configure-ngfw.sh certs"
elif [ "$SSL_TF" = "true" ] && [ "$MODE" != "mirroring" ]; then
  # Certificates come from terraform output decryption_bundle and are imported by
  # configure-ngfw.sh; check the chain and expiry here (certificates only, never keys).
  tfout decryption_bundle | python3 -c '
import sys, json, subprocess, tempfile, os
try: b = json.loads(sys.stdin.read() or "null")
except Exception: b = None
def ok(m): print("  \033[1;32m[OK]\033[0m   " + m)
def note(m): print("  \033[1;33m[INFO]\033[0m " + m)
if not b: note("terraform output decryption_bundle not available (producer not applied from this package?)"); sys.exit(0)
d = tempfile.mkdtemp()
root = os.path.join(d, "root.pem"); ft = os.path.join(d, "ft.pem")
open(root, "w").write(b["root_ca_pem"]); open(ft, "w").write(b["forward_trust_cert_pem"])
v = subprocess.run(["openssl", "verify", "-CAfile", root, ft], capture_output=True, text=True)
if v.returncode != 0:
    print("  \033[1;31m[FAIL]\033[0m forward-trust does not chain to the root CA: " + (v.stderr or v.stdout).strip()[:200]); sys.exit(3)
ok("forward-trust CA chains to the root CA")
end = subprocess.run(["openssl", "x509", "-in", ft, "-noout", "-enddate"], capture_output=True, text=True).stdout.strip()
ok("forward-trust " + end.replace("notAfter=", "valid until "))
if subprocess.run(["openssl", "x509", "-in", ft, "-noout", "-checkend", str(30 * 86400)], capture_output=True).returncode != 0:
    note("forward-trust expires within 30 days - re-apply, then ./configure-ngfw.sh certs")
' || FAIL=$((FAIL + 1))
  note "certificates are imported by ./configure-ngfw.sh certs (section 5 shows the on-box state)"
  note "workloads must trust the root CA: keys/ngfw-decrypt-root-ca.pem (INSTALL-ROOT-CA.md)"
elif [ "$SSL_TF" = "bucket" ]; then
  note "SSL decryption configured by an older package (certificates in the bucket) - on-box state in section 5"
elif [ "$MODE" = "intercept" ]; then
  note "in-line without SSL decryption (ssl_decryption = false)"
fi
# ---------------------------------------------------------------------- 3. firewalls
hdr "3. Firewalls"
FWS="$(gcloud compute instances list --project "$PROJECT" --filter="name~^${P}panw-firewall-" \
  --format='value(name,zone.basename(),status,networkInterfaces[0].accessConfigs[0].natIP,networkInterfaces[0].networkIP,creationTimestamp)' 2>/dev/null)"
if [ -z "$FWS" ]; then
  bad "no firewall instances named ${P}panw-firewall-* found"
else
  # Both timestamps are requested in UTC epoch seconds via gcloud's date() transform,
  # so the comparison is numeric and timezone-safe.
  UPDATED=""
  [ -n "$XML" ] && UPDATED="$(gcloud storage objects describe "gs://$BUCKET/$OBJECT" \
      --format='value(update_time.date(format="%s", tz=UTC))' 2>/dev/null | cut -d. -f1)"
  FWS_EPOCH="$(gcloud compute instances list --project "$PROJECT" --filter="name~^${P}panw-firewall-" \
      --format='value(name,creationTimestamp.date(format="%s", tz=UTC))' 2>/dev/null | sed 's/\.[0-9]*$//')"
  STALE=0
  while read -r name zone status ip1 ip2 created; do
    # value() leaves an empty column when there is no public IP: shift the fields back.
    if [ -z "${created:-}" ]; then created="$ip2"; ip2="$ip1"; ip1=""; fi
    msg="$name ($zone) $status mgmt=${ip1:-$ip2} created=${created%%.*}"
    c_epoch="$(printf '%s\n' "$FWS_EPOCH" | awk -v n="$name" '$1 == n {print $2}')"
    if [[ "${UPDATED:-}" =~ ^[0-9]+$ ]] && [[ "${c_epoch:-}" =~ ^[0-9]+$ ]] && [ "$c_epoch" -lt "$UPDATED" ]; then
      note "$msg - created BEFORE the current bootstrap.xml (booted with an older config)"
      STALE=1
    else
      ok "$msg"
    fi
  done <<<"$FWS"
  if [ "$STALE" = 1 ]; then
    note "replace them so they boot with the current config (one at a time):"
    note "  gcloud compute instance-groups managed rolling-action replace $MIG --region $REGION --project $PROJECT --max-unavailable=1 --max-surge=0"
  fi
fi

# ---------------------------------------------------------------------- 4. backend health
if [ "$CHECK_HEALTH" = 1 ]; then
  hdr "4. Internal LB backend health ($BACKEND)"
  get_health() {
    gcloud compute backend-services get-health "$BACKEND" --region "$REGION" --project "$PROJECT" \
      --format='value(status.healthStatus[].healthState)' 2>/dev/null | tr ';,' '\n\n' | sed '/^$/d'
  }
  HEALTH="$(get_health)"
  if [ "$WAIT" = 1 ]; then   # right after apply: give the firewalls time to boot (max WAIT_MIN)
    waited=0
    while { [ -z "$HEALTH" ] || printf '%s\n' "$HEALTH" | grep -qv '^HEALTHY$'; } && [ "$waited" -lt "$(( ${WAIT_MIN:-25} * 60 ))" ]; do
      [ "$waited" = 0 ] && note "waiting for the backends to become HEALTHY (firewalls boot in 10-15 min)..."
      sleep 30; waited=$((waited + 30)); HEALTH="$(get_health)"
    done
  fi
  if [ -z "$HEALTH" ]; then
    bad "no health status for backend service $BACKEND (firewalls still booting, or wrong name?)"
  else
    total="$(printf '%s\n' "$HEALTH" | wc -l | tr -d ' ')"
    healthy="$(printf '%s\n' "$HEALTH" | grep -c '^HEALTHY$')"
    if [ "$healthy" -eq "$total" ]; then
      ok "$healthy/$total backend health checks HEALTHY (forwarding rules x firewalls)"
    else
      bad "$healthy/$total backend health checks HEALTHY"
      note "still booting (10-15 min)? Otherwise the loopbacks do not match the forwarding-rule IPs or HTTPS is blocked: ./verify-ngfw.sh --ssh"
    fi
  fi
fi

# ---------------------------------------------------------------------- 5. on-box status (API)
# Delegated to configure-ngfw.sh status (read-only). Skipped with --configure, because
# configure-ngfw.sh runs the same pre-checks itself.
CONF="$ROOT/configure-ngfw.sh"
FW_ARGS=(--project "$PROJECT" --region "$REGION" --prefix "$PREFIX")
[ "$WAIT" = 1 ] && FW_ARGS+=(--wait)
HAVE_PW=0
{ [ -n "${FW_PASSWORD:-}" ] || [ -s "$ROOT/keys/admin_password" ] || [ -t 0 ]; } && HAVE_PW=1
if [ "$DO_API" = 1 ] && [ "$CONFIGURE" = 0 ] && [ -n "$FWS" ]; then
  hdr "5. On-box status over the XML API (read-only)"
  if [ ! -x "$CONF" ]; then
    note "configure-ngfw.sh not found next to this script - skipped"
  elif [ "$HAVE_PW" = 0 ]; then
    note "no admin password (keys/admin_password or FW_PASSWORD) - skipped (use --no-api to hide this)"
  else
    "$CONF" status "${FW_ARGS[@]}" 2>&1 | sed -n '/^  /p'
    rc="${PIPESTATUS[0]}"
    FAIL=$((FAIL + rc))
  fi
fi

# ---------------------------------------------------------------------- 6. ssh (read-only)
if [ "$DO_SSH" = 1 ]; then
  hdr "6. On-box checks over SSH (read-only show commands)"
  if [ ! -f "$SSH_KEY" ]; then
    bad "SSH key $SSH_KEY not found (use --ssh-key)"
  elif [ -n "$FWS" ]; then
    while read -r name zone status ip1 ip2 created; do
      if [ -z "${created:-}" ]; then ip2="$ip1"; ip1=""; fi
      host="${ip1:-$ip2}"
      echo "  --- $name ($host)"
      # PAN-OS reads CLI commands from stdin; operational 'show' commands only.
      out="$(printf '%s\n' 'set cli pager off' 'show interface logical' \
                'show advanced-routing route' 'show system info' \
                'show system setting ssl-decrypt certificate' 'exit' \
        | ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
              -o ConnectTimeout=15 -T "admin@$host" 2>&1 || true)"
      if [ -z "$out" ]; then bad "$name: no SSH output (key, mgmt firewall rule, or still booting?)"; continue; fi
      while read -r z ip; do
        [ -n "${ip:-}" ] || continue
        if printf '%s' "$out" | grep -q "$ip"; then ok "$name: $ip on a loopback ($z)"
        else bad "$name: $ip not shown by 'show interface logical'"; fi
      done <<<"$EXPECTED"
      if printf '%s' "$out" | grep -Eq '0\.0\.0\.0/0'; then ok "$name: default route present"
      else bad "$name: no default route in 'show advanced-routing route'"; fi
      printf '%s\n' "$out" | grep -E '^(sw-version|model|advanced-routing):' | sed 's/^/           /'
    done <<<"$FWS"
  fi
fi

echo
if [ "$FAIL" -eq 0 ]; then echo "All checks passed."; else echo "$FAIL check(s) failed."; fi

# ---------------------------------------------------------------------- --configure
if [ "$CONFIGURE" = 1 ]; then
  if [ "$FAIL" -ne 0 ]; then
    echo "Not configuring the firewalls: fix the $FAIL failed check(s) above first."
    exit "$FAIL"
  fi
  [ -x "$CONF" ] || { echo "configure-ngfw.sh not found next to this script" >&2; exit 1; }
  hdr "Configuring the firewalls: ./configure-ngfw.sh all"
  "$CONF" all "${FW_ARGS[@]}" ${CONF_ARGS[@]+"${CONF_ARGS[@]}"}
  exit $?
fi
exit "$FAIL"
