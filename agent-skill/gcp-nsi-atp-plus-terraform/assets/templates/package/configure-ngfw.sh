#!/usr/bin/env bash
# =====================================================================================
# configure-ngfw.sh - post-boot configuration of the VM-Series firewalls over the XML API.
#
#   status     read-only on-box status: chassis, commit result, content versions, licences,
#              decryption certificates (key stored encrypted?), update schedule
#   certs      SSL decryption (in-line + ssl_decryption only):
#              decrypt_cert_source = local (POC / POV): upload the Terraform-generated root CA
#              (no key) and the forward-trust / forward-untrust CAs WITH their keys, wire
#              ssl-decrypt and the SSL Forward Proxy decryption rule, commit
#              decrypt_cert_source = manual (customer PKI / PAN-OS self-signed / Panorama /
#              SCM): import nothing - check that ssl-decrypt names a Forward Trust and a
#              Forward Untrust certificate that exist with a key, then create the rule
#   schedule   automatic content updates (threats every 30 min, antivirus hourly, WildFire
#              every minute, download-and-install), commit
#   content    download + install the latest threat/app content, then antivirus, then WildFire
#   all        certs + schedule (one commit), then content                       [default]
#
# Why certificates are uploaded here and not in bootstrap.xml: PAN-OS stores a private key
# encrypted with its master key only when it is imported (API / web UI). A plain PEM key in
# bootstrap.xml is copied as-is and EVERY commit then fails with
#   "Certificate 'ngfw-forward-trust' failed to load: can't get key".
#
# Before changing a firewall the script checks: API reachable + login, chassis ready,
# operational mode normal, no commit/install job running, last (auto-)commit OK (a failure
# caused only by that key bug is accepted - the certs step is the fix), licences for content.
# Firewalls that fail a check are skipped; the summary lists them.
#
# Options:
#   --firewall <name|ip>     one firewall (default: every <prefix>-panw-firewall-* instance)
#   --disable-decryption     create the decryption rule DISABLED (default: enabled)
#   --manual                 treat certificates as customer-managed (default: from terraform.tfvars
#                            decrypt_cert_source)
#   --from-bucket            read certificates + keys from gs://<bootstrap-bucket>/config/
#                            bootstrap.xml (packages built before configure-ngfw.sh existed)
#   --bucket <name>          bootstrap bucket (default: terraform output / instance template)
#   --wait                   wait up to WAIT_MIN (25) minutes for the firewalls to be ready
#   --force                  continue although the last commit failed for another reason
#   --project P --region R --prefix X   no terraform state needed (read with gcloud)
#
# Admin password: $FW_PASSWORD, else keys/admin_password, else a hidden prompt. Password and
# API key are passed to curl from files in a private temp directory (never on the command
# line) and removed on exit. Private keys are never printed.
# Exit code: number of failed checks / steps (0 = all good).
# =====================================================================================
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PRODUCER="$ROOT/producer"
STEP="all"
ONLY_FW="" PROJECT="" REGION="" PREFIX="" PREFIX_SET=0 BUCKET=""
RULE_DISABLED="no" FROM_BUCKET=0 WAIT=0 FORCE=0 MANUAL=""
WAIT_MIN="${WAIT_MIN:-25}"
FVP_MIN_CONTENT="9157-10279"
FVP_MIN_PANOS="12.2.4"

while [ $# -gt 0 ]; do
  case "$1" in
    status|certs|schedule|content|all) STEP="$1" ;;
    --firewall)            ONLY_FW="${2:?--firewall needs a value}"; shift ;;
    --disable-decryption)  RULE_DISABLED="yes" ;;
    --enable-decryption)   RULE_DISABLED="no" ;;
    --from-bucket)         FROM_BUCKET=1 ;;
    --manual)              MANUAL=1 ;;
    --bucket)              BUCKET="${2:?--bucket needs a value}"; shift ;;
    --wait)                WAIT=1 ;;
    --force)               FORCE=1 ;;
    --project)             PROJECT="${2:?--project needs a value}"; shift ;;
    --region)              REGION="${2:?--region needs a value}"; shift ;;
    --prefix)              PREFIX="${2-}"; PREFIX_SET=1; shift ;;
    -h|--help)             sed -n '2,44p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1 (see --help)" >&2; exit 64 ;;
  esac
  shift
done

FAIL=0
ok()   { printf '  \033[1;32m[OK]\033[0m   %s\n' "$*"; }
bad()  { printf '  \033[1;31m[FAIL]\033[0m %s\n' "$*"; FAIL=$((FAIL + 1)); }
note() { printf '  \033[1;33m[INFO]\033[0m %s\n' "$*"; }
hdr()  { printf '\n\033[1;34m%s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2; exit 1; }

for c in curl python3 openssl gcloud; do command -v "$c" >/dev/null || die "$c not found"; done

umask 077
W="$(mktemp -d "${TMPDIR:-/tmp}/configure-ngfw.XXXXXX")" || die "mktemp failed"
trap 'rm -rf "$W"' EXIT
# ---------------------------------------------------------------------- XML / JSON helper
cat >"$W/x.py" <<'PY'
import sys, re, os, json
import xml.etree.ElementTree as ET
cmd, args = sys.argv[1], sys.argv[2:]
def ver(v): return tuple(int(x) for x in re.findall(r"\d+", v or ""))
def w(d, n, t):
    fd = os.open(os.path.join(d, n), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f: f.write((t or "").strip() + "\n")
if cmd == "verge":                       # verge A B -> yes if A >= B
    print("yes" if ver(args[0]) >= ver(args[1]) else "no"); sys.exit()
data = sys.stdin.read()
if cmd == "bundle-from-tf":
    try: b = json.loads(data or "null")
    except Exception: b = None
    if not b: print("none"); sys.exit()
    d = args[0]
    w(d, "root.pem", b["root_ca_pem"]); w(d, "trust.crt", b["forward_trust_cert_pem"])
    w(d, "trust.key", b["forward_trust_key_pem"]); w(d, "untrust.crt", b["forward_untrust_cert_pem"])
    w(d, "untrust.key", b["forward_untrust_key_pem"]); print("ok"); sys.exit()
try: r = ET.fromstring(data)
except Exception:
    print("parse-error" if cmd == "status" else ("none" if cmd.startswith("bundle") else "")); sys.exit()
def jobs(): return [j for j in r.iter("job") if j.find("id") is not None]
if cmd == "status":
    print(r.get("status") or "?")
elif cmd == "msg":
    out = [t.strip() for e in r.iter() if e.tag in ("line", "msg") for t in [("".join(e.itertext()))] if t.strip()]
    print(" | ".join(dict.fromkeys(out))[:700])
elif cmd == "text":
    e = r.find(".//" + args[0]); print("".join(e.itertext()).strip() if e is not None else "")
elif cmd == "fields":
    print(" ".join(((r.find(".//" + a).text or "-").strip() or "-") if r.find(".//" + a) is not None else "-" for a in args))
elif cmd == "job":
    print((r.findtext(".//job") or "").strip())
elif cmd == "jobinfo":
    js = jobs()
    if not js: print("? ? ?"); sys.exit()
    j = js[0]
    print("%s %s %s" % (j.findtext("status") or "?", j.findtext("result") or "?", j.findtext("progress") or "?"))
    for l in j.iter("line"):
        t = "".join(l.itertext()).strip()
        if t: print("    " + t[:300])
elif cmd == "lastcommit":
    js = [j for j in jobs() if j.findtext("type") in ("Commit", "AutoCom", "Commit-All")]
    if not js: print("none"); sys.exit()
    j = max(js, key=lambda j: int(j.findtext("id") or 0))
    det = " ".join("".join(l.itertext()).strip() for l in j.iter("line"))
    print("%s %s %s %s %s" % (j.findtext("id"), j.findtext("type"), j.findtext("status"), j.findtext("result"), det[:600]))
elif cmd == "maxjob":
    print(max([int(j.findtext("id") or 0) for j in jobs()] or [0]))
elif cmd == "newjob":                    # newjob <after-id> <type>
    c = [int(j.findtext("id")) for j in jobs()
         if int(j.findtext("id") or 0) > int(args[0] or 0) and j.findtext("type") == args[1]]
    print(min(c) if c else "")
elif cmd == "busy":
    print(" ".join("%s:%s" % (j.findtext("type"), j.findtext("id")) for j in jobs() if j.findtext("status") != "FIN"))
elif cmd == "licenses":
    for e in r.iter("entry"):
        f = e.findtext("feature")
        if f and e.findtext("expired") != "yes": print(f)
elif cmd == "latest":                    # -> "<latest> <downloaded> <current>"
    es = [e for e in r.iter("entry") if e.findtext("version")]
    if not es: print("none none none"); sys.exit()
    b = max(es, key=lambda e: ver(e.findtext("version")))
    cur = [e.findtext("version") for e in es if e.findtext("current") == "yes"]
    print(b.findtext("version"), b.findtext("downloaded") or "no", cur[0] if cur else "none")
elif cmd == "certs":                     # certs DIR -> "name keystate"; writes DIR/cur-<name>.pem
    for e in r.iter("entry"):
        if e.find("public-key") is None: continue
        n = e.get("name"); pk = e.find("private-key")
        st = "none" if pk is None else ("plain" if "BEGIN" in (pk.text or "") else "encrypted")
        w(args[0], "cur-" + re.sub(r"[^A-Za-z0-9_.-]", "_", n) + ".pem", e.findtext("public-key"))
        print(n, st)
elif cmd == "bundle-from-bootstrap":
    c = {e.get("name"): e for e in r.findall("./shared/certificate/entry")}
    if not all(n in c for n in ("decrypt-root-ca", "ngfw-forward-trust", "ngfw-forward-untrust")) \
       or c["ngfw-forward-trust"].find("private-key") is None:
        print("none"); sys.exit()
    d = args[0]
    w(d, "root.pem", c["decrypt-root-ca"].findtext("public-key"))
    for n, f in (("ngfw-forward-trust", "trust"), ("ngfw-forward-untrust", "untrust")):
        w(d, f + ".crt", c[n].findtext("public-key")); w(d, f + ".key", c[n].findtext("private-key"))
    print("ok")
elif cmd == "haskey":                    # bootstrap.xml carries a private key?
    print("yes" if any(True for _ in r.iter("private-key")) else "no")
elif cmd == "schedule":
    us = r.find(".//update-schedule")
    good = us is not None and all(
        us.find(t + "/recurring") is not None and "download-and-install" in "".join(us.find(t).itertext())
        for t in ("threats", "anti-virus", "wildfire"))
    print("yes" if good else "no")
elif cmd == "sslwired":
    s = r.find(".//ssl-decrypt")
    print("yes" if s is not None and s.findtext("forward-trust-certificate/rsa") == "ngfw-forward-trust"
          and s.findtext("forward-untrust-certificate/rsa") == "ngfw-forward-untrust" else "no")
elif cmd == "sslnames":                  # forward-trust / forward-untrust names in ssl-decrypt
    s = r.find(".//ssl-decrypt")
    def nm(p):
        if s is None: return "-"
        for alg in ("rsa", "ecdsa"):
            t = (s.findtext(p + "/" + alg) or "").strip()
            if t: return t
        return "-"
    print(nm("forward-trust-certificate"), nm("forward-untrust-certificate"))
elif cmd == "rule":
    e = r.find(".//entry[@name='decryption']")
    print("absent" if e is None else ("disabled" if e.findtext("disabled") == "yes" else "enabled"))
PY
X() { python3 "$W/x.py" "$@"; }
# ---------------------------------------------------------------------- inputs
tfvar() {
  [ -f "$PRODUCER/terraform.tfvars" ] || return 0
  sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"\{0,1\}\([^\"]*\)\"\{0,1\}[[:space:]]*$/\1/p" "$PRODUCER/terraform.tfvars" | head -1
}
tfout() {
  [ -f "$PRODUCER/main.tf" ] && command -v terraform >/dev/null || return 0
  terraform -chdir="$PRODUCER" output -json "$1" 2>/dev/null || true
}
[ -n "$PROJECT" ] || PROJECT="$(tfvar project_id)"
[ -n "$REGION" ]  || REGION="$(tfvar region)"
[ "$PREFIX_SET" = 1 ] || PREFIX="$(tfvar prefix)"
[ -n "$PROJECT" ] && [ -n "$REGION" ] || die "Cannot determine project/region: run from the package directory or pass --project/--region"
P="${PREFIX:+$PREFIX-}"
SSL_PKG="$(tfvar ssl_decryption)"   # empty without a package: decided from the bucket / firewall
[ -n "$MANUAL" ] || { [ "$(tfvar decrypt_cert_source)" = "manual" ] && MANUAL=1; }
MANUAL="${MANUAL:-0}"

if [ -n "${FW_PASSWORD:-}" ]; then
  printf '%s' "$FW_PASSWORD" >"$W/pw"
elif [ -s "$ROOT/keys/admin_password" ]; then
  head -n1 "$ROOT/keys/admin_password" | tr -d '\r\n' >"$W/pw"
elif [ -t 0 ]; then
  read -r -s -p "Firewall admin password: " _pw; echo
  printf '%s' "$_pw" >"$W/pw"; unset _pw
else
  die "No admin password: set FW_PASSWORD or provide keys/admin_password"
fi

# ---------------------------------------------------------------------- firewall list
# CSV keeps empty columns: name,zone,status,public-ip,internal-ip (management = nic0).
if [[ "$ONLY_FW" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  FWS="$(gcloud compute instances list --project "$PROJECT" \
    --filter="networkInterfaces[0].accessConfigs[0].natIP=$ONLY_FW OR networkInterfaces[0].networkIP=$ONLY_FW" \
    --format='csv[no-heading](name,zone.basename(),status,networkInterfaces[0].accessConfigs[0].natIP,networkInterfaces[0].networkIP)' 2>/dev/null)"
  [ -n "$FWS" ] || FWS="$ONLY_FW,-,RUNNING,$ONLY_FW,"
else
  FWS="$(gcloud compute instances list --project "$PROJECT" --filter="name~^${P}panw-firewall-" \
    --format='csv[no-heading](name,zone.basename(),status,networkInterfaces[0].accessConfigs[0].natIP,networkInterfaces[0].networkIP)' 2>/dev/null)"
  [ -n "$ONLY_FW" ] && FWS="$(printf '%s\n' "$FWS" | awk -F, -v n="$ONLY_FW" '$1 == n')"
fi
[ -n "$FWS" ] || die "No firewall found (${P}panw-firewall-* in $PROJECT${ONLY_FW:+, filter $ONLY_FW})"

# ---------------------------------------------------------------------- API primitives
IP="" NAME=""
api() { curl -sk -m "${T:-120}" "$@" --data-urlencode "key@$W/key-$IP" "https://$IP/api/" 2>/dev/null; }
op()  { api --data-urlencode type=op --data-urlencode "cmd=$1"; }
cfg() {  # cfg <action> <xpath> [element]
  if [ $# -ge 3 ]; then
    api --data-urlencode type=config --data-urlencode "action=$1" --data-urlencode "xpath=$2" --data-urlencode "element=$3"
  else
    api --data-urlencode type=config --data-urlencode "action=$1" --data-urlencode "xpath=$2"
  fi
}
login() {
  local r k
  r="$(curl -sk -m 20 --data-urlencode type=keygen --data-urlencode user=admin \
        --data-urlencode "password@$W/pw" "https://$IP/api/" 2>/dev/null)"
  k="$(printf '%s' "$r" | X text key)"
  [ -n "$k" ] || return 1
  printf '%s' "$k" >"$W/key-$IP"
}
wait_job() {  # wait_job <id> <timeout-s> <label>
  local id="$1" to="$2" label="$3" t=0 info st res
  [ -n "$id" ] || { bad "$NAME: $label - no job id"; return 1; }
  while [ "$t" -lt "$to" ]; do
    sleep 10; t=$((t + 10))
    info="$(op "<show><jobs><id>$id</id></jobs></show>" | X jobinfo)"
    st="$(printf '%s\n' "$info" | head -1 | cut -d' ' -f1)"
    res="$(printf '%s\n' "$info" | head -1 | cut -d' ' -f2)"
    if [ "$st" = "FIN" ]; then
      if [ "$res" = "OK" ]; then ok "$NAME: $label (job $id)"; return 0; fi
      bad "$NAME: $label FAILED (job $id)"
      printf '%s\n' "$info" | tail -n +2 | grep -v -i 'api keygen\|api key infrastructure\|management api key' | head -15
      return 1
    fi
  done
  bad "$NAME: $label - job $id still running after ${to}s"
  return 1
}
commit() {
  local r
  [ "$(op '<check><pending-changes></pending-changes></check>' | X text result)" = "yes" ] \
    || { ok "$NAME: no pending changes - nothing to commit"; return 0; }
  r="$(api --data-urlencode type=commit --data-urlencode 'cmd=<commit></commit>')"
  if printf '%s' "$r" | grep -q 'auto-commit not yet finished successfully'; then
    note "$NAME: auto-commit never succeeded - using commit force"
    r="$(api --data-urlencode type=commit --data-urlencode 'cmd=<commit><force></force></commit>')"
  fi
  [ "$(printf '%s' "$r" | X status)" = "success" ] || { bad "$NAME: commit rejected: $(printf '%s' "$r" | X msg)"; return 1; }
  T=60 wait_job "$(printf '%s' "$r" | X job)" 900 "commit"
}
# ---------------------------------------------------------------------- pre-checks
KEYBUG=0
precheck() {
  local t=0 limit=60 info mode lc busy
  [ "$WAIT" = 1 ] && limit=$((WAIT_MIN * 60))
  KEYBUG=0
  while :; do
    if login && [ "$(op '<show><chassis-ready></chassis-ready></show>' | X text result)" = "yes" ]; then break; fi
    if [ "$t" -ge "$limit" ]; then
      bad "$NAME ($IP): API not reachable / login failed / chassis not ready (waited $((t / 60)) min)"
      [ "$WAIT" = 1 ] || note "still booting? re-run with --wait (firewalls need 10-15 min after creation)"
      return 1
    fi
    [ "$t" = 0 ] && note "$NAME ($IP): waiting for the API / chassis to become ready..."
    sleep 30; t=$((t + 30))
  done
  info="$(op '<show><system><info></info></system></show>' | X fields sw-version operational-mode)"
  mode="${info#* }"
  if [ "$mode" != "normal" ]; then bad "$NAME: operational mode '$mode' (expected normal)"; return 1; fi
  ok "$NAME ($IP): API login OK, chassis ready, PAN-OS ${info%% *}, mode normal"
  for _ in $(seq 1 30); do   # let a running commit / install finish first (max 5 min)
    busy="$(op '<show><jobs><all></all></jobs></show>' | X busy)"
    [ -z "$busy" ] && break
    note "$NAME: waiting for running job(s): $busy"; sleep 10
  done
  lc="$(op '<show><jobs><all></all></jobs></show>' | X lastcommit)"
  case "$lc" in
    none) note "$NAME: no commit job yet" ;;
    *" FIN OK "*|*" FIN OK") ok "$NAME: last commit OK (job $(printf '%s' "$lc" | cut -d' ' -f1-2))" ;;
    *"get key"*)
      KEYBUG=1
      note "$NAME: last commit FAILED because a certificate key from bootstrap.xml is plain PEM - the certs step fixes this" ;;
    *)
      bad "$NAME: last commit FAILED: $(printf '%s' "$lc" | cut -d' ' -f5- | cut -c1-300)"
      [ "$FORCE" = 1 ] || { note "fix the configuration first, or re-run with --force"; return 1; } ;;
  esac
  return 0
}

# ---------------------------------------------------------------------- decryption bundle
BUNDLE=""   # ok | none
find_bucket() {
  [ -n "$BUCKET" ] && return 0
  BUCKET="$(tfout ngfw_bootstrap | tr -d '\n ' | sed -n 's/.*"bucket":"\([^"]*\)".*/\1/p')"
  [ -n "$BUCKET" ] || BUCKET="$(gcloud compute instance-templates list --project "$PROJECT" \
      --filter="name~^${P}panw-template" --sort-by=~creationTimestamp --limit=1 --format=json 2>/dev/null \
      | tr -d '\n ' | sed -n 's/.*"key":"vmseries-bootstrap-gce-storagebucket","value":"\([^"]*\)".*/\1/p')"
}
load_bundle() {
  [ -n "$BUNDLE" ] && return 0
  mkdir -p "$W/b"
  BUNDLE="none"
  [ "$FROM_BUCKET" = 0 ] && BUNDLE="$(tfout decryption_bundle | X bundle-from-tf "$W/b")"
  if [ "$BUNDLE" != "ok" ]; then
    find_bucket
    if [ -n "$BUCKET" ]; then
      BUNDLE="$(gcloud storage cat "gs://$BUCKET/config/bootstrap.xml" 2>/dev/null | X bundle-from-bootstrap "$W/b")"
      [ "$BUNDLE" = "ok" ] && note "certificates + keys read from gs://$BUCKET/config/bootstrap.xml (package built before configure-ngfw.sh)"
    fi
  fi
  [ "$BUNDLE" = "ok" ] || { BUNDLE="none"; return 0; }
  # Sanity: forward-trust chains to the root, keys match their certificates.
  if ! openssl verify -CAfile "$W/b/root.pem" "$W/b/trust.crt" >/dev/null 2>&1; then
    bad "forward-trust certificate does not chain to the root CA - not uploading"; BUNDLE="none"; return 1
  fi
  local f
  for f in trust untrust; do
    if [ "$(openssl x509 -in "$W/b/$f.crt" -noout -pubkey | openssl sha256)" != \
         "$(openssl pkey -in "$W/b/$f.key" -pubout 2>/dev/null | openssl sha256)" ]; then
      bad "forward-$f key does not match its certificate - not uploading"; BUNDLE="none"; return 1
    fi
  done
  # One-time passphrase (PAN-OS: max 31 characters) protects the keys sent to the import API.
  openssl rand -hex 12 | tr -d '\n' >"$W/b/pp"
  for f in trust untrust; do
    if ! openssl pkey -in "$W/b/$f.key" -aes256 -passout "file:$W/b/pp" >"$W/b/$f.enc" 2>/dev/null; then
      bad "cannot encrypt the forward-$f key"; BUNDLE="none"; return 1
    fi
    cat "$W/b/$f.crt" "$W/b/$f.enc" >"$W/b/$f.pem"
    rm -f "$W/b/$f.key" "$W/b/$f.enc"
  done
  ok "decryption certificates loaded: forward-trust chains to the root CA, keys match"
}
fp() { openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2; }

import_cert() {  # import_cert <name> <certificate|keypair> <pem file>
  local name="$1" cat="$2" file="$3" r
  local args=(-F "key=<$W/key-$IP" -F type=import -F "category=$cat" -F "certificate-name=$name" -F format=pem)
  [ "$cat" = "keypair" ] && args+=(-F "passphrase=<$W/b/pp")
  r="$(curl -sk -m 120 "${args[@]}" -F "file=@$file" "https://$IP/api/" 2>/dev/null)"
  if [ "$(printf '%s' "$r" | X status)" = "success" ]; then ok "$NAME: imported $name"
  else bad "$NAME: import $name failed: $(printf '%s' "$r" | X msg)"; return 1; fi
}

VSYS="/config/devices/entry[@name='localhost.localdomain']/vsys/entry[@name='vsys1']"
DEVSYS="/config/devices/entry[@name='localhost.localdomain']/deviceconfig/system"
RULE_XP="$VSYS/rulebase/decryption/rules/entry[@name='decryption']"
# ---------------------------------------------------------------------- decryption rule
ensure_rule() {
  # SSL Forward Proxy rule data -> data, HTTPS. PAN-OS assigns the rule uuid itself.
  local want_state=enabled
  [ "$RULE_DISABLED" = "yes" ] && want_state=disabled
  if [ "$(cfg get "$RULE_XP" | X rule)" = "$want_state" ]; then
    ok "$NAME: decryption rule already $want_state"
  elif cfg set "$RULE_XP" \
      "<type><ssl-forward-proxy/></type><from><member>data</member></from><to><member>data</member></to><source><member>any</member></source><destination><member>any</member></destination><source-user><member>any</member></source-user><category><member>any</member></category><service><member>service-https</member></service><action>decrypt</action><disabled>$RULE_DISABLED</disabled>" \
      | X status | grep -q success; then
    ok "$NAME: decryption rule 'decryption' set $want_state"
  else
    bad "$NAME: could not set the decryption rule"; return 1
  fi
  [ "$want_state" = enabled ] && note "workloads must trust the root CA that signed the forward-trust certificate (INSTALL-ROOT-CA.md) or decrypted HTTPS fails"
  return 0
}

# Customer-managed certificates: nothing is imported. ssl-decrypt must name a Forward Trust
# and a Forward Untrust certificate that exist on the firewall with a private key.
MANUAL_STEPS="README section 'SSL decryption: choosing the forward-trust certificate': PAN-OS self-signed CA (Device > Certificate Management > Certificates > Generate, Certificate Authority; tick Forward Trust Certificate / Forward Untrust Certificate), or a CSR signed by your enterprise PKI, or push them from Panorama / Strata Cloud Manager"
step_certs_manual() {
  local names ft fu cur st e=0
  names="$(cfg get /config/shared/ssl-decrypt | X sslnames)"
  read -r ft fu <<<"$names"
  mkdir -p "$W/cur-$IP"
  cur="$(cfg get /config/shared/certificate | X certs "$W/cur-$IP")"
  for pair in "Forward Trust:$ft" "Forward Untrust:$fu"; do
    label="${pair%%:*}"; n="${pair#*:}"
    if [ -z "$n" ] || [ "$n" = "-" ]; then
      note "$NAME: no $label certificate selected yet"; e=1; continue
    fi
    st="$(printf '%s\n' "$cur" | awk -v n="$n" '$1 == n {print $2}')"
    case "$st" in
      encrypted) ok "$NAME: $label certificate '$n' present (customer-managed, key stored encrypted)" ;;
      plain)     bad "$NAME: $label certificate '$n' has a PLAIN key - re-import it through the web UI / API"; e=1 ;;
      none)      note "$NAME: $label certificate '$n' has no private key on this firewall (HSM is not available on VM-Series)"; e=1 ;;
      *)         note "$NAME: $label certificate '$n' not found on this firewall (pushed by Panorama / SCM? check the template)"; e=1 ;;
    esac
  done
  if [ "$e" = 1 ]; then
    note "$NAME: customer-managed certificates not ready - decryption rule NOT created. Steps: $MANUAL_STEPS"
    note "$NAME: then re-run ./configure-ngfw.sh certs"
    return 2   # not a failure: content updates still run
  fi
  ensure_rule
}

# ---------------------------------------------------------------------- step: certs
step_certs() {
  if [ "$MANUAL" = 1 ]; then step_certs_manual; return $?; fi
  load_bundle
  if [ "$BUNDLE" != "ok" ]; then
    if [ "$SSL_PKG" = "true" ]; then
      bad "$NAME: SSL decryption is on but no certificates found (terraform output decryption_bundle, or --from-bucket)"
      return 1
    fi
    note "$NAME: SSL decryption not enabled for this deployment - certs step skipped"
    return 0
  fi
  local cur state name file haskey cat want have e=0 spec
  mkdir -p "$W/cur-$IP"
  cur="$(cfg get /config/shared/certificate | X certs "$W/cur-$IP")"
  for spec in "decrypt-root-ca:root.pem:no" "ngfw-forward-trust:trust.pem:yes" "ngfw-forward-untrust:untrust.pem:yes"; do
    IFS=: read -r name file haskey <<<"$spec"
    state="$(printf '%s\n' "$cur" | awk -v n="$name" '$1 == n {print $2}')"
    want="$(fp "$W/b/$file")"; have="$(fp "$W/cur-$IP/cur-$name.pem")"
    if [ -n "$have" ] && [ "$want" = "$have" ] && { [ "$haskey" = "no" ] || [ "$state" = "encrypted" ]; }; then
      if [ "$haskey" = "yes" ]; then ok "$NAME: $name already present (key stored encrypted)"
      else ok "$NAME: $name already present"; fi
      continue
    fi
    [ "$state" = "plain" ] && note "$NAME: $name has a PLAIN key (from bootstrap.xml) - re-importing"
    cat=certificate; [ "$haskey" = "yes" ] && cat=keypair
    import_cert "$name" "$cat" "$W/b/$file" || e=1
  done
  [ "$e" = 0 ] || return 1
  if [ "$(cfg get /config/shared/ssl-decrypt | X sslwired)" = "yes" ]; then
    ok "$NAME: ssl-decrypt already uses ngfw-forward-trust / ngfw-forward-untrust"
  elif cfg set /config/shared/ssl-decrypt \
      '<forward-trust-certificate><rsa>ngfw-forward-trust</rsa></forward-trust-certificate><forward-untrust-certificate><rsa>ngfw-forward-untrust</rsa></forward-untrust-certificate><trusted-root-CA><member>decrypt-root-ca</member></trusted-root-CA>' \
      | X status | grep -q success; then
    ok "$NAME: ssl-decrypt set to ngfw-forward-trust / ngfw-forward-untrust"
  else
    bad "$NAME: could not set ssl-decrypt"; return 1
  fi
  ensure_rule
}

# ---------------------------------------------------------------------- step: schedule
SCHEDULE='<threats><recurring><every-30-mins><at>2</at><action>download-and-install</action></every-30-mins></recurring></threats><anti-virus><recurring><hourly><at>4</at><action>download-and-install</action></hourly></recurring></anti-virus><wildfire><recurring><every-min><action>download-and-install</action></every-min></recurring></wildfire>'
step_schedule() {
  if [ "$(cfg get "$DEVSYS/update-schedule" | X schedule)" = "yes" ]; then
    ok "$NAME: content update schedule already set"; return 0
  fi
  if cfg edit "$DEVSYS/update-schedule" "<update-schedule>$SCHEDULE</update-schedule>" | X status | grep -q success; then
    ok "$NAME: update schedule set: threats every 30 min, antivirus hourly, WildFire every minute (download-and-install)"
  else
    bad "$NAME: could not set the update schedule"; return 1
  fi
}
# ---------------------------------------------------------------------- step: content
# Order matters: PAN-OS offers NO antivirus version until threat/app content is installed
# and active ("Virus updates are available but you must first update threat content").
# The bootstrap update schedule may install threat content at the same moment (PAN-OS
# 12.2.3: the scheduled install ran while this script checked antivirus, so the check got
# no versions). So: wait for running update jobs, wait until threat content is active,
# re-check antivirus for up to AV_RETRY_S, and FAIL if it is still missing.
AV_RETRY_S="${AV_RETRY_S:-600}"
POLL_S="${POLL_S:-10}"

wait_idle() {  # wait_idle <job-types-regex> <timeout-s>: until no such job is running
  local types="$1" to="$2" t=0 busy
  while :; do
    busy="$(op '<show><jobs><all></all></jobs></show>' | X busy | tr ' ' '\n' | grep -E "^($types):" | tr '\n' ' ')"
    [ -z "${busy// /}" ] && return 0
    if [ "$t" -ge "$to" ]; then note "$NAME: job(s) still running after ${to}s: $busy"; return 1; fi
    [ "$t" = 0 ] && note "$NAME: waiting for running update job(s): $busy (e.g. the scheduled content update)"
    sleep "$POLL_S"; t=$((t + POLL_S))
  done
}
sysver() { op '<show><system><info></info></system></show>' | X fields "$1"; }
wait_threat_active() {  # until threat-version is set (antivirus depends on it), max $1 s
  local to="$1" t=0 v
  while :; do
    v="$(sysver threat-version)"
    case "$v" in ""|-|0) ;; *) return 0 ;; esac
    [ "$t" -ge "$to" ] && return 1
    sleep "$POLL_S"; t=$((t + POLL_S))
  done
}
# update_one <api-name> <label> <job-type> <system-info-field>: check (antivirus: retried
# while not offered yet), download, install; returns 1 (and counts a FAIL) on failure.
update_one() {
  local t="$1" label="$2" jobtype="$3" field="$4" chk latest dl cur r job before_id waited=0 retry=0
  [ "$t" = "anti-virus" ] && retry="$AV_RETRY_S"
  wait_idle "Downld|Content|Antivirus|WildFire" 900 || true
  while :; do
    chk="$(T=180 op "<request><$t><upgrade><check></check></upgrade></$t></request>")"
    if [ "$(printf '%s' "$chk" | X status)" != "success" ]; then
      bad "$NAME: $label update check failed: $(printf '%s' "$chk" | X msg) (DNS / internet access from the management interface?)"
      return 1
    fi
    read -r latest dl cur <<<"$(printf '%s' "$chk" | X latest)"
    [ "$latest" != "none" ] && break
    if [ "$waited" -ge "$retry" ]; then
      bad "$NAME: no $label version offered: $(printf '%s' "$chk" | X msg)"
      note "$NAME: re-run ./configure-ngfw.sh content in a few minutes, or Device > Dynamic Updates > Check Now"
      return 1
    fi
    [ "$waited" = 0 ] && note "$NAME: $label not offered yet ($(printf '%s' "$chk" | X msg | cut -c1-80)) - re-checking for up to $((retry / 60)) min"
    sleep 30; waited=$((waited + 30))
  done
  [ "$waited" -gt 0 ] && note "$NAME: $label offered after ${waited}s"
  if [ "$latest" = "$cur" ]; then ok "$NAME: $label $cur is the latest"; return 0; fi
  if [ "$dl" != "yes" ]; then
    r="$(T=180 op "<request><$t><upgrade><download><latest/></download></upgrade></$t></request>")"
    [ "$(printf '%s' "$r" | X status)" = "success" ] || { bad "$NAME: $label download refused: $(printf '%s' "$r" | X msg)"; return 1; }
    T=60 wait_job "$(printf '%s' "$r" | X job)" 1200 "$label $latest downloaded" || return 1
  fi
  wait_idle "Content|Antivirus|WildFire" 900 || true
  # The update schedule may have installed it in the meantime.
  if [ "$(sysver "$field")" = "$latest" ]; then ok "$NAME: $label $latest installed (by the update schedule)"; return 0; fi
  before_id="$(op '<show><jobs><all></all></jobs></show>' | X maxjob)"
  r="$(T=180 op "<request><$t><upgrade><install><version>latest</version></install></upgrade></$t></request>")"
  job="$(printf '%s' "$r" | X job)"
  if [ -z "$job" ] && printf '%s' "$r" | grep -q 'Command succeeded with no output'; then
    # PAN-OS 12.2 answers status="error" + "Command succeeded with no output" but DOES
    # start the install job: pick up the new job of that type.
    sleep 5
    job="$(op '<show><jobs><all></all></jobs></show>' | X newjob "$before_id" "$jobtype")"
  fi
  [ -n "$job" ] || { bad "$NAME: $label install refused: $(printf '%s' "$r" | X msg)"; return 1; }
  T=60 wait_job "$job" 1800 "$label $latest installed"
}

step_content() {
  local lic has_tp=0 has_wf=0
  lic="$(op '<request><license><info></info></license></request>' | X licenses)"
  printf '%s\n' "$lic" | grep -qi 'threat prevention' && has_tp=1
  printf '%s\n' "$lic" | grep -qi 'wildfire' && has_wf=1
  [ "$has_tp" = 1 ] || note "$NAME: no Threat Prevention licence - application content only, no antivirus"
  update_one content "threat/app content" Content app-version
  if [ "$has_tp" = 1 ]; then
    if wait_threat_active 300; then update_one anti-virus antivirus Antivirus av-version
    else bad "$NAME: threat content not active after 5 min - antivirus cannot be installed yet (re-run ./configure-ngfw.sh content)"; fi
  fi
  if [ "$has_wf" = 1 ]; then update_one wildfire WildFire WildFire wildfire-version
  else note "$NAME: no WildFire licence - WildFire skipped"; fi
  show_versions
}

show_versions() {  # installed versions; FAIL for a licensed package that is not installed
  local app thr av wf lic
  read -r app thr av wf <<<"$(op '<show><system><info></info></system></show>' | X fields app-version threat-version av-version wildfire-version)"
  note "$NAME: installed app $app | threat $thr | antivirus $av | WildFire $wf"
  lic="$(op '<request><license><info></info></license></request>' | X licenses)"
  if printf '%s\n' "$lic" | grep -qi 'threat prevention'; then
    case "$thr" in ""|-|0) bad "$NAME: threat content NOT installed - run ./configure-ngfw.sh content" ;; esac
    case "$av" in ""|-|0) bad "$NAME: antivirus NOT installed - run ./configure-ngfw.sh content (or Device > Dynamic Updates > Check Now)" ;; esac
  fi
  if printf '%s\n' "$lic" | grep -qi 'wildfire'; then
    case "$wf" in ""|-|0) bad "$NAME: WildFire NOT installed - run ./configure-ngfw.sh content" ;; esac
  fi
  if [ "$app" != "-" ] && [ "$(X verge "$app" "$FVP_MIN_CONTENT")" = "yes" ] && [ "$thr" != "-" ] && [ "$thr" != "0" ]; then
    ok "$NAME: content meets the Frontier Virtual Patching minimum ($FVP_MIN_CONTENT)"
  else
    note "$NAME: content below the FVP minimum $FVP_MIN_CONTENT - run: ./configure-ngfw.sh content"
  fi
}
# ---------------------------------------------------------------------- step: status
step_status() {
  local sw lic cur state rule name
  sw="$(op '<show><system><info></info></system></show>' | X fields sw-version)"
  # (the last commit result is reported by precheck)
  [ "$KEYBUG" = 1 ] && bad "$NAME: commits fail because of a plain certificate key - fix: ./configure-ngfw.sh certs"
  if [ "$(X verge "$sw" "$FVP_MIN_PANOS")" = "yes" ]; then ok "$NAME: PAN-OS $sw (Frontier Virtual Patching needs $FVP_MIN_PANOS+)"
  else note "$NAME: PAN-OS $sw - Frontier Virtual Patching needs $FVP_MIN_PANOS+ (upgrade the firewall or image)"; fi
  lic="$(op '<request><license><info></info></license></request>' | X licenses | paste -sd, - | sed 's/,/, /g')"
  if [ -n "$lic" ]; then ok "$NAME: licences: $lic"; else bad "$NAME: no active licence"; fi
  show_versions
  if [ "$(cfg show "$DEVSYS/update-schedule" | X schedule)" = "yes" ]; then ok "$NAME: automatic content updates scheduled"
  else note "$NAME: no automatic content updates (./configure-ngfw.sh schedule)"; fi
  mkdir -p "$W/cur-$IP"
  cur="$(cfg show /config/shared/certificate | X certs "$W/cur-$IP")"
  if [ "$MANUAL" = 1 ]; then
    local ft fu n st
    read -r ft fu <<<"$(cfg show /config/shared/ssl-decrypt | X sslnames)"
    note "$NAME: decryption certificates are customer-managed (decrypt_cert_source = manual)"
    for pair in "Forward Trust:$ft" "Forward Untrust:$fu"; do
      n="${pair#*:}"; st="$(printf '%s\n' "$cur" | awk -v n="$n" '$1 == n {print $2}')"
      if [ "$n" = "-" ]; then note "$NAME: no ${pair%%:*} certificate selected (README: choosing the forward-trust certificate)"
      elif [ "$st" = "encrypted" ]; then ok "$NAME: ${pair%%:*} = '$n' (key stored encrypted)"
      else note "$NAME: ${pair%%:*} = '$n' - ${st:-not found} on this firewall"; fi
    done
    rule="$(cfg show "$RULE_XP" | X rule)"
    case "$rule" in
      enabled)  ok "$NAME: decryption rule enabled" ;;
      disabled) note "$NAME: decryption rule DISABLED" ;;
      *)        note "$NAME: no decryption rule yet (./configure-ngfw.sh certs once the certificates exist)" ;;
    esac
  elif [ "$SSL_PKG" = "true" ] || printf '%s\n' "$cur" | grep -q '^ngfw-forward'; then
    for name in decrypt-root-ca ngfw-forward-trust ngfw-forward-untrust; do
      state="$(printf '%s\n' "$cur" | awk -v n="$name" '$1 == n {print $2}')"
      case "$name:$state" in
        *:)                   bad "$NAME: certificate $name missing (./configure-ngfw.sh certs)" ;;
        decrypt-root-ca:none) ok "$NAME: $name present (certificate only, no key)" ;;
        *:encrypted)          ok "$NAME: $name present, key stored encrypted" ;;
        *:plain)              bad "$NAME: $name key is PLAIN PEM - every commit fails (./configure-ngfw.sh certs)" ;;
        *)                    bad "$NAME: $name has no private key (./configure-ngfw.sh certs)" ;;
      esac
    done
    if [ "$(cfg show /config/shared/ssl-decrypt | X sslwired)" = "yes" ]; then ok "$NAME: ssl-decrypt uses the forward-trust / forward-untrust CAs"
    else bad "$NAME: ssl-decrypt not configured (./configure-ngfw.sh certs)"; fi
    rule="$(cfg show "$RULE_XP" | X rule)"
    case "$rule" in
      enabled)  ok "$NAME: decryption rule enabled" ;;
      disabled) note "$NAME: decryption rule DISABLED (enable: ./configure-ngfw.sh certs)" ;;
      *)        bad "$NAME: no decryption rule (./configure-ngfw.sh certs)" ;;
    esac
  fi
}

# ---------------------------------------------------------------------- main
echo "Project: $PROJECT   Region: $REGION   Prefix: ${PREFIX:-<none>}   Step: $STEP"
FAILED_FWS=""
while IFS=, read -r NAME zone status pub priv; do
  [ -n "$NAME" ] || continue
  IP="${pub:-$priv}"
  hdr "$NAME (${zone}, $IP)"
  before=$FAIL
  if [ "$status" != "RUNNING" ]; then bad "$NAME is $status"; FAILED_FWS="$FAILED_FWS $NAME"; continue; fi
  if ! precheck; then FAILED_FWS="$FAILED_FWS $NAME"; continue; fi
  case "$STEP" in
    status)   step_status ;;
    certs)    step_certs; rc=$?
              { [ "$rc" = 0 ] || [ "$rc" = 2 ]; } && commit ;;
    schedule) step_schedule && commit ;;
    content)  [ "$KEYBUG" = 1 ] && note "$NAME: commits still fail (plain key) - run ./configure-ngfw.sh certs too"
              step_content ;;
    all)      c_ok=1
              step_certs; rc=$?; [ "$rc" = 0 ] || [ "$rc" = 2 ] || c_ok=0
              step_schedule || c_ok=0
              if [ "$c_ok" = 1 ] && commit; then step_content
              else note "$NAME: content step skipped (configuration step failed)"; fi ;;
  esac
  [ "$FAIL" -gt "$before" ] && FAILED_FWS="$FAILED_FWS $NAME"
done <<<"$FWS"

echo
if [ "$FAIL" -eq 0 ]; then echo "All steps succeeded ($STEP)."
else echo "$FAIL problem(s) -${FAILED_FWS:+ firewall(s):$FAILED_FWS}"; fi
exit "$FAIL"
