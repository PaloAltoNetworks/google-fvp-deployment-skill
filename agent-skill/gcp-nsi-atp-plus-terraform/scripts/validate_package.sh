#!/usr/bin/env bash
# Offline validation of a generated package (no Google Cloud credentials needed):
#   terraform fmt -check, terraform init -backend=false, terraform validate,
#   bash -n on the scripts, and a check that no secrets/state are present.
# Usage: validate_package.sh <package-dir>
set -uo pipefail

PKG="${1:?usage: validate_package.sh <package-dir>}"
FAIL=0
ok()  { printf '  [OK]   %s\n' "$*"; }
bad() { printf '  [FAIL] %s\n' "$*"; FAIL=$((FAIL + 1)); }

command -v terraform >/dev/null 2>&1 || { echo "terraform not found"; exit 1; }

for dir in producer consumer; do
  [ -f "$PKG/$dir/main.tf" ] || continue
  echo "$dir"
  terraform -chdir="$PKG/$dir" fmt -check -recursive >/dev/null 2>&1 && ok "fmt" || bad "fmt (run: terraform -chdir=$PKG/$dir fmt)"
  if terraform -chdir="$PKG/$dir" init -backend=false -input=false >/tmp/nsi-validate-init.log 2>&1; then
    ok "init -backend=false"
    if out="$(terraform -chdir="$PKG/$dir" validate -no-color 2>&1)"; then ok "validate"
    else bad "validate"; printf '%s\n' "$out" | sed 's/^/         /'; fi
  else
    bad "init (see /tmp/nsi-validate-init.log - needs internet access to the Terraform registry)"
  fi
  [ -f "$PKG/$dir/terraform.tfvars" ] && ok "terraform.tfvars present" || bad "terraform.tfvars missing"
done

if [ -f "$PKG/producer/main.tf" ]; then
  for f in init-cfg.txt authcodes dashboard.json.tpl bootstrap.xml.tpl; do
    [ -f "$PKG/producer/bootstrap_files/$f" ] && ok "bootstrap_files/$f" || bad "bootstrap_files/$f missing"
  done
  [ -f "$PKG/producer/decryption.tf" ] && ok "producer/decryption.tf" || bad "producer/decryption.tf missing"
  # Render bootstrap.xml.tpl offline with a 3- and a 4-zone region and a dummy hash, and
  # check it is well-formed and carries one loopback per zone on cidrhost(data, 11 + i).
  if [ -f "$PKG/producer/bootstrap_files/bootstrap.xml.tpl" ]; then
    rt="$(mktemp -d)"
    cp "$PKG/producer/bootstrap_files/bootstrap.xml.tpl" "$rt/bootstrap.xml.tpl"
    cat >"$rt/main.tf" <<'TFEOF'
variable "zones" { type = list(string) }
variable "cidr" { type = string }
locals {
  lbs = [for i, z in var.zones : { index = i + 1, zone = z, ip = cidrhost(var.cidr, 11 + i) }]
}
output "xml" {
  value = templatefile("${path.module}/bootstrap.xml.tpl", {
    config_version   = "11.1.0"
    admin_phash      = "$5$validate$0000000000000000000000000000000000000000000"
    admin_public_key = base64encode("ssh-rsa AAAA validate")
    loopbacks        = local.lbs
    data_gateway     = cidrhost(var.cidr, 1)
    hc_ranges        = ["35.191.0.0/16", "130.211.0.0/22", "209.85.152.0/22", "209.85.204.0/22"]
  })
}
TFEOF
    rendered_ok=1
    for spec in "3:10.0.1.0/28:us-west1-a,us-west1-b,us-west1-c" "4:10.20.0.0/27:x-a,x-b,x-c,x-d"; do
      n="${spec%%:*}"; rest="${spec#*:}"; cidr="${rest%%:*}"; zones="${rest#*:}"
      zl="[$(printf '"%s",' ${zones//,/ } | sed 's/,$//')]"
      if ! xml="$(terraform -chdir="$rt" init -backend=false -input=false >/dev/null 2>&1 \
            && terraform -chdir="$rt" apply -auto-approve -input=false -state="$rt/s$n.tfstate" \
                 -var "zones=$zl" -var "cidr=$cidr" >/dev/null 2>&1 \
            && terraform -chdir="$rt" output -state="$rt/s$n.tfstate" -raw xml 2>/dev/null)"; then
        bad "bootstrap.xml.tpl failed to render ($n zones)"; rendered_ok=0; continue
      fi
      if command -v xmllint >/dev/null 2>&1; then
        printf '%s' "$xml" | xmllint --noout - 2>/dev/null || { bad "rendered bootstrap.xml ($n zones) is not well-formed XML"; rendered_ok=0; }
      fi
      [ "$(printf '%s' "$xml" | grep -c '<entry name="loopback\.')" -eq "$n" ] || { bad "rendered bootstrap.xml ($n zones): wrong loopback count"; rendered_ok=0; }
      base="${cidr%/*}"; pfx="${base%.*}"; last="${base##*.}"
      for i in $(seq 0 $((n - 1))); do
        printf '%s' "$xml" | grep -q "<ip-netmask>$pfx.$((last + 11 + i))/32</ip-netmask>" \
          || { bad "rendered bootstrap.xml ($n zones): loopback $pfx.$((last + 11 + i)) missing"; rendered_ok=0; }
      done
      printf '%s' "$xml" | grep -q "<ip-address>$pfx.$((last + 1))</ip-address>" \
        || { bad "rendered bootstrap.xml ($n zones): default route via $pfx.$((last + 1)) missing"; rendered_ok=0; }
      # PAN-OS 11.1 rejects every later commit if a rule has no uuid ("no UUID found for rule").
      if command -v python3 >/dev/null 2>&1; then
        missing="$(printf '%s' "$xml" | python3 -c '
import sys, xml.etree.ElementTree as ET
r = ET.fromstring(sys.stdin.read())
print(" ".join(e.get("name") for e in r.findall(".//rulebase/*/rules/entry") if not e.get("uuid")))')"
        [ -z "$missing" ] || { bad "rendered bootstrap.xml: rule(s) without uuid: $missing"; rendered_ok=0; }
      fi
    done
    [ "$rendered_ok" = 1 ] && ok "bootstrap.xml.tpl renders (3 and 4 zones): loopbacks = LB IPs .11+, default route via .1"
    xml3="$(terraform -chdir="$rt" output -state="$rt/s3.tfstate" -raw xml 2>/dev/null)"
    # PAN-OS keeps a bootstrap private key as plain PEM and every commit fails - certificates
    # are imported by configure-ngfw.sh through the XML API instead.
    if printf '%s' "$xml3" | grep -qE '<private-key>|<certificate>|BEGIN [A-Z ]*PRIVATE KEY'; then
      bad "rendered bootstrap.xml contains certificates / private keys (commits would fail)"
    else
      ok "rendered bootstrap.xml carries no certificates / private keys"
    fi
    if printf '%s' "$xml3" | python3 -c '
import sys, xml.etree.ElementTree as ET
us = ET.fromstring(sys.stdin.read()).find(".//update-schedule")
sys.exit(0 if us is not None and all("download-and-install" in "".join(us.find(t).itertext())
         for t in ("threats", "anti-virus", "wildfire") if us.find(t) is not None)
         and all(us.find(t) is not None for t in ("threats", "anti-virus", "wildfire")) else 1)' 2>/dev/null; then
      ok "update-schedule: threats, antivirus, WildFire download-and-install"
    else
      bad "update-schedule for threats / antivirus / WildFire missing"
    fi
    rm -rf "$rt"
  fi
  if grep -Eq '^[[:space:]]*ssl_decryption[[:space:]]*=[[:space:]]*true' "$PKG/producer/terraform.tfvars" 2>/dev/null; then
    [ -s "$PKG/INSTALL-ROOT-CA.md" ] && ok "INSTALL-ROOT-CA.md (SSL decryption)" || bad "INSTALL-ROOT-CA.md missing (SSL decryption is on)"
  fi
  grep -q 'geneve-inspect:enable' "$PKG/producer/bootstrap_files/init-cfg.txt" 2>/dev/null \
    && ok "init-cfg.txt enables geneve-inspect" || bad "init-cfg.txt lacks geneve-inspect:enable"
  [ -s "$PKG/producer/bootstrap_files/my_palo_key.pub" ] && ok "my_palo_key.pub" \
    || printf '  [INFO] my_palo_key.pub not present yet - deploy.sh will generate it\n'
fi

echo "scripts"
SCRIPTS="deploy.sh destroy.sh"
[ -f "$PKG/producer/main.tf" ] && SCRIPTS="$SCRIPTS verify-ngfw.sh configure-ngfw.sh"
for s in $SCRIPTS; do
  [ -f "$PKG/$s" ] || { bad "$s missing"; continue; }
  bash -n "$PKG/$s" && ok "$s syntax" || bad "$s syntax"
  [ -x "$PKG/$s" ] && ok "$s executable" || bad "$s not executable"
done

echo "hygiene"
if find "$PKG" -name '*.tfstate*' -not -path '*/.terraform/*' | grep -q .; then bad "state files present"; else ok "no state files"; fi
# A real crypt hash ($1$/$5$/$6$...) or private key must never be in the package. Template
# placeholders (<phash>${admin_phash}</phash>, <private-key>${...}) are fine: Terraform
# fills them at apply time and the rendered file only exists in the bootstrap bucket.
if grep -RIl --exclude-dir=.terraform --exclude-dir=keys \
     -E '<phash>\$[0-9a-z]+\$|BEGIN (RSA |OPENSSH |ENCRYPTED |EC )?PRIVATE KEY|<private-key>[^$<]' "$PKG" >/dev/null 2>&1; then
  bad "password hash or private key found outside keys/"
else ok "no password hashes / private keys outside keys/"; fi

echo
[ "$FAIL" -eq 0 ] && echo "Package valid." || echo "$FAIL problem(s) found."
exit "$FAIL"
