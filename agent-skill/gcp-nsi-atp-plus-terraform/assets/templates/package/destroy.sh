#!/usr/bin/env bash
# =====================================================================================
# destroy.sh - remove everything this package created, in reverse order:
#   1. consumer (endpoint group + associations, security profile + group, and the
#      packet-mirroring rules (mirroring) or firewall-policy rules (in-line))
#   2. producer (firewalls, load balancer, mirroring/intercept deployments + group, VPCs,
#      bootstrap bucket and - with SSL decryption + root_ca = cas - the CAS CA + pool;
#      the CA is deleted immediately (no 30-day grace period), which stops its billing)
#
# Your EXISTING consumer VPC networks (and an existing firewall policy, if you used one)
# are NOT deleted - only the NSI resources this package added.
#
# After the producer destroy, the script lists any Certificate Authority Service pools /
# CAs still named <prefix>-ngfw-* (a CA that still exists keeps billing, even disabled).
# CAS never lets a deleted pool/CA name be reused; this package adds a random suffix.
#
#   ./destroy.sh            destroy consumer then producer (asks for confirmation)
#   ./destroy.sh consumer   destroy only the consumer
#   ./destroy.sh producer   destroy only the producer (destroy consumers first!)
# =====================================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET="${1:-all}"
APPROVE=()
[ "${AUTO_APPROVE:-0}" = "1" ] && APPROVE=(-auto-approve)

info() { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*"; }

tfvar() {  # tfvar <dir> <name>: simple string / bool value from <dir>/terraform.tfvars
  [ -f "$ROOT/$1/terraform.tfvars" ] || return 0
  sed -n "s/^[[:space:]]*$2[[:space:]]*=[[:space:]]*\"\{0,1\}\([^\"]*\)\"\{0,1\}[[:space:]]*$/\1/p" \
    "$ROOT/$1/terraform.tfvars" | head -1
}

# Captured BEFORE the producer destroy (state + tfvars are needed to know the CAS setup).
CAS_PROJECT=""; CAS_LOCATION=""; CAS_PREFIX=""
capture_cas_settings() {
  [ "$(tfvar producer ssl_decryption)" = "true" ] || return 0
  [ "$(tfvar producer decrypt_root)" = "cas" ] || return 0
  [ "$(tfvar producer cas_create_pool)" = "false" ] && return 0  # existing pool: not ours
  CAS_PROJECT="$(tfvar producer project_id)"
  CAS_LOCATION="$(tfvar producer cas_location)"
  [ -n "$CAS_LOCATION" ] || CAS_LOCATION="$(tfvar producer region)"
  CAS_PREFIX="$(tfvar producer prefix)"
  [ -n "$CAS_PREFIX" ] && CAS_PREFIX="${CAS_PREFIX}-"
  return 0
}

check_cas_leftovers() {
  [ -n "$CAS_PROJECT" ] && [ -n "$CAS_LOCATION" ] || return 0
  command -v gcloud >/dev/null 2>&1 || return 0
  info "Checking for leftover Certificate Authority Service resources (${CAS_PREFIX}ngfw-*) in $CAS_LOCATION"
  local pools cas
  pools="$(gcloud privateca pools list --project "$CAS_PROJECT" --location "$CAS_LOCATION" \
    --format='value(name.basename())' 2>/dev/null | grep "^${CAS_PREFIX}ngfw-" || true)"
  if [ -z "$pools" ]; then
    info "No ${CAS_PREFIX}ngfw-* CA pools left - CAS billing for this package has stopped."
    return 0
  fi
  local pool
  for pool in $pools; do
    cas="$(gcloud privateca roots list --project "$CAS_PROJECT" --location "$CAS_LOCATION" --pool "$pool" \
      --format='value(name.basename(),state)' 2>/dev/null | grep -v 'DELETED' || true)"
    warn "CA pool still exists: $pool${cas:+ - CAs: $(printf '%s' "$cas" | tr '\n\t' '; ')}"
  done
  warn "A CA that still exists is billed (also when DISABLED). Delete it with:"
  warn "  gcloud privateca roots disable <CA> --pool <POOL> --location $CAS_LOCATION --project $CAS_PROJECT   (if ENABLED)"
  warn "  gcloud privateca roots delete <CA> --pool <POOL> --location $CAS_LOCATION --project $CAS_PROJECT --skip-grace-period --ignore-active-certificates"
  warn "  gcloud privateca pools delete <POOL> --location $CAS_LOCATION --project $CAS_PROJECT"
}

destroy_consumer() {
  [ -f "$ROOT/consumer/main.tf" ] || return 0
  if [ -z "${TF_VAR_deployment_group:-}" ] && [ -f "$ROOT/producer/main.tf" ]; then
    local out
    out="$(terraform -chdir="$ROOT/producer" output -raw ENVIRONMENT_VARIABLES 2>/dev/null || true)"
    # shellcheck disable=SC1090
    [ -n "$out" ] && eval "$(printf '%s\n' "$out" | grep '^export ')"
    # Placeholder only satisfies input validation when the producer is already gone; the
    # collection must match the mode (in-line = interceptDeploymentGroups).
    local coll=mirroringDeploymentGroups
    [ "$(tfvar consumer mirroring_mode)" = "false" ] && coll=interceptDeploymentGroups
    export TF_VAR_deployment_group="${DEPLOYMENT_GROUP:-projects/unknown/locations/global/$coll/unknown}"
  fi
  info "==> consumer: terraform destroy"
  terraform -chdir="$ROOT/consumer" init -input=false >/dev/null
  terraform -chdir="$ROOT/consumer" destroy -input=false ${APPROVE[@]+"${APPROVE[@]}"}
}

destroy_producer() {
  [ -f "$ROOT/producer/main.tf" ] || return 0
  info "==> producer: terraform destroy"
  terraform -chdir="$ROOT/producer" init -input=false >/dev/null
  capture_cas_settings
  terraform -chdir="$ROOT/producer" destroy -input=false ${APPROVE[@]+"${APPROVE[@]}"}
  check_cas_leftovers
}

case "$TARGET" in
  all)      destroy_consumer; destroy_producer ;;
  consumer) destroy_consumer ;;
  producer) destroy_producer ;;
  *) echo "Usage: $0 [all|consumer|producer]" >&2; exit 1 ;;
esac
info "Done."
