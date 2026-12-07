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
#                            forward-trust CA chains to the root CA, expiry, decryption rule
#   4. LB backend health   - gcloud compute backend-services get-health
#   5. (--ssh) on each firewall: show interface / routes / ssl-decrypt (read-only commands)
#
# Usage:
#   ./verify-ngfw.sh                 all checks (run 10-15 min after apply)
#   ./verify-ngfw.sh --no-health     skip the backend health check (right after apply)
#   ./verify-ngfw.sh --ssh           also log in to every firewall (keys/panw_admin), show commands only
#   ./verify-ngfw.sh --project P --region R --prefix X
#                                    no terraform state needed: read everything with gcloud
# Exit code: number of failed checks (0 = all good).
# =====================================================================================
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PRODUCER="$ROOT/producer"
CHECK_HEALTH=1
DO_SSH=0
PROJECT="" REGION="" PREFIX="" PREFIX_SET=0
SSH_KEY="${SSH_KEY:-$ROOT/keys/panw_admin}"

while [ $# -gt 0 ]; do
  case "$1" in
    --no-health) CHECK_HEALTH=0 ;;
    --ssh)       DO_SSH=1 ;;
    --project)   PROJECT="${2:?--project needs a value}"; shift ;;
    --region)    REGION="${2:?--region needs a value}"; shift ;;
    --prefix)    PREFIX="${2-}"; PREFIX_SET=1; shift ;;
    --ssh-key)   SSH_KEY="${2:?--ssh-key needs a value}"; shift ;;
    -h|--help)   sed -n '2,23p' "$0"; exit 0 ;;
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
if [ -n "$XML" ] && printf '%s' "$XML" | grep -q '<ssl-decrypt>'; then
  [ "$MODE" = "mirroring" ] && bad "bootstrap.xml enables SSL decryption but the deployment is packet MIRRORING (cannot decrypt a copy)"
  # Check the forward-trust certificate against the root CA carried in the same file.
  # Only certificates are extracted - private keys are never written or printed.
  printf '%s' "$XML" | python3 -c '
import sys, subprocess, tempfile, os, xml.etree.ElementTree as ET
r = ET.fromstring(sys.stdin.read())
c = {e.get("name"): e for e in r.findall("./shared/certificate/entry")}
def ok(m): print("  \033[1;32m[OK]\033[0m   " + m)
def bad(m): print("  \033[1;31m[FAIL]\033[0m " + m); sys.exit(3)
for n in ("decrypt-root-ca", "ngfw-forward-trust", "ngfw-forward-untrust"):
    if n not in c: bad("certificate " + n + " missing")
if c["decrypt-root-ca"].find("private-key") is not None: bad("decrypt-root-ca must not carry a private key")
for n in ("ngfw-forward-trust", "ngfw-forward-untrust"):
    if c[n].find("private-key") is None: bad(n + " has no private key")
d = tempfile.mkdtemp()
root = os.path.join(d, "root.pem"); ft = os.path.join(d, "ft.pem")
open(root, "w").write(c["decrypt-root-ca"].findtext("public-key"))
open(ft, "w").write(c["ngfw-forward-trust"].findtext("public-key"))
v = subprocess.run(["openssl", "verify", "-CAfile", root, ft], capture_output=True, text=True)
if v.returncode != 0: bad("forward-trust does not chain to the root CA: " + (v.stderr or v.stdout).strip()[:200])
ok("forward-trust CA chains to the root CA")
end = subprocess.run(["openssl", "x509", "-in", ft, "-noout", "-enddate"], capture_output=True, text=True).stdout.strip()
ok("forward-trust " + end.replace("notAfter=", "valid until "))
if subprocess.run(["openssl", "x509", "-in", ft, "-noout", "-checkend", str(30 * 86400)]).returncode != 0:
    print("  \033[1;33m[INFO]\033[0m forward-trust expires within 30 days - re-apply and replace the firewalls")
rules = r.findall(".//rulebase/decryption/rules/entry")
if not rules or rules[0].find("type/ssl-forward-proxy") is None: bad("no ssl-forward-proxy decryption rule")
state = "DISABLED" if rules[0].findtext("disabled") == "yes" else "enabled"
ok("decryption rule %s (%s)" % (rules[0].get("name"), state))
' || FAIL=$((FAIL + 1))
  note "workloads must trust the root CA (keys/ngfw-decrypt-root-ca.pem): terraform -chdir=producer output -json decryption (root_ca_pem)"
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
  HEALTH="$(gcloud compute backend-services get-health "$BACKEND" --region "$REGION" --project "$PROJECT" \
      --format='value(status.healthStatus[].healthState)' 2>/dev/null | tr ';,' '\n\n' | sed '/^$/d')"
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

# ---------------------------------------------------------------------- 5. ssh (read-only)
if [ "$DO_SSH" = 1 ]; then
  hdr "5. On-box checks over SSH (read-only show commands)"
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
exit "$FAIL"
