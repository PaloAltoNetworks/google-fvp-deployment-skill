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
  for f in init-cfg.txt authcodes dashboard.json.tpl; do
    [ -f "$PKG/producer/bootstrap_files/$f" ] && ok "bootstrap_files/$f" || bad "bootstrap_files/$f missing"
  done
  grep -q 'geneve-inspect:enable' "$PKG/producer/bootstrap_files/init-cfg.txt" 2>/dev/null \
    && ok "init-cfg.txt enables geneve-inspect" || bad "init-cfg.txt lacks geneve-inspect:enable"
  [ -s "$PKG/producer/bootstrap_files/my_palo_key.pub" ] && ok "my_palo_key.pub" \
    || printf '  [INFO] my_palo_key.pub not present yet - deploy.sh will generate it\n'
fi

echo "scripts"
for s in deploy.sh destroy.sh; do
  [ -f "$PKG/$s" ] || { bad "$s missing"; continue; }
  bash -n "$PKG/$s" && ok "$s syntax" || bad "$s syntax"
  [ -x "$PKG/$s" ] && ok "$s executable" || bad "$s not executable"
done

echo "hygiene"
if find "$PKG" -name '*.tfstate*' -not -path '*/.terraform/*' | grep -q .; then bad "state files present"; else ok "no state files"; fi
if grep -RIl --exclude-dir=.terraform --exclude-dir=keys -E '<phash>|BEGIN (RSA |OPENSSH )?PRIVATE KEY' "$PKG" >/dev/null 2>&1; then
  bad "password hash or private key found outside keys/"
else ok "no password hashes / private keys outside keys/"; fi

echo
[ "$FAIL" -eq 0 ] && echo "Package valid." || echo "$FAIL problem(s) found."
exit "$FAIL"
