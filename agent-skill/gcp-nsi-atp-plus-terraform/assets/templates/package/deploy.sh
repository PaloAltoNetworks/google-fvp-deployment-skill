#!/usr/bin/env bash
# =====================================================================================
# deploy.sh - deploy the NSI producer and/or consumer from this package on your laptop.
#
#   ./deploy.sh plan        terraform init + plan (no changes are made)      [default]
#   ./deploy.sh apply       terraform init + apply (asks for confirmation per stage)
#   ./deploy.sh producer    apply only the producer
#   ./deploy.sh consumer    apply only the consumer (needs the producer deployment group)
#
# Flow: producer apply (renders + uploads the firewall bootstrap.xml with the internal LB
#       forwarding-rule IPs as loopbacks, then creates the firewalls) -> read
#       DEPLOYMENT_GROUP from producer outputs -> export TF_VAR_deployment_group ->
#       consumer apply -> ./verify-ngfw.sh --no-health (config check).
# Then (firewalls boot in 10-15 min): ./verify-ngfw.sh --configure --wait
#       = all checks, then ./configure-ngfw.sh all (SSL decryption certificates through the
#       XML API, content update schedule, latest threat / antivirus / WildFire content).
# Set AUTO_APPROVE=1 to skip the interactive "yes" prompts (not recommended).
# Full guide (prerequisites, IAM roles, ATP Plus setup): the README of the
# agent-skills-google-cloud-nsi-ATP-plus project. ATP Plus checklist: POST-DEPLOY-ATP-PLUS.md
# =====================================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ACTION="${1:-plan}"
APPROVE=()
[ "${AUTO_APPROVE:-0}" = "1" ] && APPROVE=(-auto-approve)

info() { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2; exit 1; }

has_producer() { [ -f "$ROOT/producer/main.tf" ]; }
has_consumer() { [ -f "$ROOT/consumer/main.tf" ]; }

tfvar() {  # tfvar <dir> <name> -> value of a simple string variable in terraform.tfvars
  sed -n "s/^[[:space:]]*$2[[:space:]]*=[[:space:]]*\"\(.*\)\".*/\1/p" "$1/terraform.tfvars" | head -1
}

preflight() {
  command -v terraform >/dev/null || die "terraform not found - install it: https://developer.hashicorp.com/terraform/install"
  command -v gcloud    >/dev/null || die "gcloud not found - install it: https://cloud.google.com/sdk/docs/install"
  gcloud auth application-default print-access-token >/dev/null 2>&1 \
    || die "No Application Default Credentials. Run: gcloud auth application-default login"
}

enable_apis() {  # enable_apis <project> <api...>
  local project="$1"; shift
  info "Ensuring APIs are enabled in $project: $*"
  gcloud services enable "$@" --project "$project" \
    || warn "Could not enable APIs in $project (missing serviceusage permission?) - continuing."
}

ensure_ssh_key() {
  local pub="$ROOT/producer/bootstrap_files/my_palo_key.pub"
  [ -s "$pub" ] && return 0
  info "Generating SSH key for the firewall admin user (keys/panw_admin)"
  mkdir -p "$ROOT/keys"
  [ -f "$ROOT/keys/panw_admin" ] || ssh-keygen -q -t rsa -b 4096 -C admin -N '' -f "$ROOT/keys/panw_admin"
  cp "$ROOT/keys/panw_admin.pub" "$pub"
}

# The firewall configuration (bootstrap_files/bootstrap.xml.tpl, rendered by Terraform)
# replaces the whole PAN-OS config, so it must carry an admin password hash. The password is
# generated once into keys/admin_password (git-ignored, never zipped) and only its SHA-256
# crypt hash is passed to Terraform through TF_VAR_admin_password_hash.
ensure_admin_password() {
  local pw="$ROOT/keys/admin_password"
  if [ -n "${TF_VAR_admin_password_hash:-}" ]; then
    info "Using TF_VAR_admin_password_hash from the environment"
    return 0
  fi
  command -v openssl >/dev/null || die "openssl not found - needed to hash the firewall admin password"
  if [ ! -s "$pw" ]; then
    info "Generating the firewall admin password (keys/admin_password)"
    mkdir -p "$ROOT/keys"
    ( umask 077
      # 20 chars from a safe alphabet + guaranteed upper/lower/digit for PAN-OS complexity.
      printf 'Pa9%s\n' "$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 17)" >"$pw" )
  fi
  local hash
  hash="$(head -n1 "$pw" | tr -d '\r\n' | openssl passwd -5 -stdin)" \
    || die "openssl passwd -5 failed (needs OpenSSL 1.1.1+). Install a newer openssl or export TF_VAR_admin_password_hash."
  case "$hash" in '$5$'*) ;; *) die "unexpected password hash format from openssl" ;; esac
  export TF_VAR_admin_password_hash="$hash"
}

run_stage() {  # run_stage <dir> <plan|apply>
  local dir="$1" mode="$2"
  info "==> $(basename "$dir"): terraform init"
  terraform -chdir="$dir" init -input=false -upgrade >/dev/null
  if [ "$mode" = "plan" ]; then
    info "==> $(basename "$dir"): terraform plan"
    terraform -chdir="$dir" plan -input=false
  else
    info "==> $(basename "$dir"): terraform apply"
    terraform -chdir="$dir" apply -input=false ${APPROVE[@]+"${APPROVE[@]}"}
  fi
}

producer() {
  local mode="$1" project
  has_producer || return 0
  project="$(tfvar "$ROOT/producer" project_id)"
  local apis=(compute.googleapis.com iam.googleapis.com storage.googleapis.com
    monitoring.googleapis.com networksecurity.googleapis.com cloudresourcemanager.googleapis.com)
  [ "$mode" = "apply" ] && enable_apis "$project" "${apis[@]}"
  ensure_ssh_key
  ensure_admin_password
  run_stage "$ROOT/producer" "$mode"
}

load_deployment_group() {
  if [ -n "${TF_VAR_deployment_group:-}" ]; then
    info "Using TF_VAR_deployment_group=$TF_VAR_deployment_group"
    return 0
  fi
  if grep -q '^[[:space:]]*deployment_group[[:space:]]*=' "$ROOT/consumer/terraform.tfvars" 2>/dev/null; then
    info "Using deployment_group from consumer/terraform.tfvars"
    return 0
  fi
  has_producer || die "Set TF_VAR_deployment_group to the producer's \$DEPLOYMENT_GROUP path."
  local out
  out="$(terraform -chdir="$ROOT/producer" output -raw ENVIRONMENT_VARIABLES 2>/dev/null || true)"
  if [ -z "$out" ]; then
    return 1
  fi
  # shellcheck disable=SC1090
  eval "$(printf '%s\n' "$out" | grep '^export ')"
  export TF_VAR_deployment_group="${DEPLOYMENT_GROUP:-}"
  export TF_VAR_producer_project_id="${PRODUCER_PROJECT:-}"
  [ -n "$TF_VAR_deployment_group" ] || return 1
  info "Read DEPLOYMENT_GROUP from producer outputs: $TF_VAR_deployment_group"
}

consumer() {
  local mode="$1" project
  has_consumer || return 0
  project="$(tfvar "$ROOT/consumer" project_id)"
  if ! load_deployment_group; then
    if [ "$mode" = "plan" ]; then
      warn "Producer not applied yet - skipping consumer plan (it needs the deployment group)."
      return 0
    fi
    die "Producer outputs not found. Apply the producer first: ./deploy.sh producer"
  fi
  [ "$mode" = "apply" ] && enable_apis "$project" compute.googleapis.com networksecurity.googleapis.com
  # Producer and consumer must use the same inspection mode.
  if [ -n "${INSPECTION_MODE:-}" ]; then
    local cm
    cm="$(sed -n 's/^[[:space:]]*mirroring_mode[[:space:]]*=[[:space:]]*\([a-z]*\).*/\1/p' "$ROOT/consumer/terraform.tfvars" | head -1)"
    if { [ "$INSPECTION_MODE" = "intercept" ] && [ "$cm" = "true" ]; } || { [ "$INSPECTION_MODE" = "mirroring" ] && [ "$cm" = "false" ]; }; then
      die "Producer is $INSPECTION_MODE but consumer/terraform.tfvars has mirroring_mode = $cm - rebuild the package with one inspection_mode."
    fi
  fi
  run_stage "$ROOT/consumer" "$mode"
}

preflight
case "$ACTION" in
  plan)     producer plan;  consumer plan ;;
  apply)    producer apply; consumer apply ;;
  producer) producer apply ;;
  consumer) consumer apply ;;
  *) die "Unknown action '$ACTION' (use plan | apply | producer | consumer)" ;;
esac

if [ "$ACTION" != "plan" ]; then
  has_producer && { info "Producer outputs:"; terraform -chdir="$ROOT/producer" output -raw ENVIRONMENT_VARIABLES 2>/dev/null || true; }
  has_consumer && { info "Consumer outputs:"; terraform -chdir="$ROOT/consumer" output -raw SET_ENV_VARS 2>/dev/null || true; }
  if has_producer && [ "$ACTION" != "consumer" ] && [ -x "$ROOT/verify-ngfw.sh" ]; then
    info "Checking the firewall configuration (loopbacks = internal LB forwarding-rule IPs)"
    "$ROOT/verify-ngfw.sh" --no-health --no-api || warn "verify-ngfw.sh reported a problem - see above."
    info "Firewalls need 10-15 min to boot. Next step (waits for them, checks everything, then"
    info "uploads the SSL decryption certificates and installs the latest threat / antivirus /"
    info "WildFire content):  ./verify-ngfw.sh --configure --wait"
  fi
  has_producer && info "Firewall admin login: ssh -i keys/panw_admin admin@<mgmt-ip>  (web UI password: keys/admin_password)"
  if has_producer && grep -Eq '^[[:space:]]*ssl_decryption[[:space:]]*=[[:space:]]*true' "$ROOT/producer/terraform.tfvars" \
      && grep -Eq '^[[:space:]]*decrypt_cert_source[[:space:]]*=[[:space:]]*"manual"' "$ROOT/producer/terraform.tfvars"; then
    warn "SSL decryption with customer-managed certificates (decrypt_cert_source = manual): create the Forward Trust / Forward Untrust certificates on the firewalls (or push them from Panorama / Strata Cloud Manager) - README section 'SSL decryption: choosing the forward-trust certificate' - then run ./configure-ngfw.sh certs."
  elif has_producer && grep -Eq '^[[:space:]]*ssl_decryption[[:space:]]*=[[:space:]]*true' "$ROOT/producer/terraform.tfvars"; then
    mkdir -p "$ROOT/keys"
    if terraform -chdir="$ROOT/producer" output -json decryption 2>/dev/null \
        | python3 -c 'import json,sys; print(json.load(sys.stdin)["root_ca_pem"].strip())' >"$ROOT/keys/ngfw-decrypt-root-ca.pem" 2>/dev/null \
        && [ -s "$ROOT/keys/ngfw-decrypt-root-ca.pem" ]; then
      warn "SSL decryption is ON: install keys/ngfw-decrypt-root-ca.pem (the decryption root CA) in the trust store of every inspected workload, otherwise decrypted HTTPS fails with certificate errors. Step by step (Linux): INSTALL-ROOT-CA.md"
    else
      rm -f "$ROOT/keys/ngfw-decrypt-root-ca.pem"
      warn "SSL decryption is ON: export the decryption root CA with: terraform -chdir=producer output -json decryption"
    fi
  fi
  info "Next: configure ATP Plus / Frontier Virtual Patching - see POST-DEPLOY-ATP-PLUS.md"
fi
