#!/usr/bin/env bash
# =====================================================================================
# destroy.sh - remove everything this package created, in reverse order:
#   1. consumer (mirroring endpoint group, associations, security profile, mirroring rules)
#   2. producer (firewalls, load balancer, mirroring deployments + group, VPCs, bucket)
#
# Your EXISTING consumer VPC networks (and an existing firewall policy, if you used one)
# are NOT deleted - only the NSI resources this package added.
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

destroy_consumer() {
  [ -f "$ROOT/consumer/main.tf" ] || return 0
  if [ -z "${TF_VAR_deployment_group:-}" ] && [ -f "$ROOT/producer/main.tf" ]; then
    local out
    out="$(terraform -chdir="$ROOT/producer" output -raw ENVIRONMENT_VARIABLES 2>/dev/null || true)"
    # shellcheck disable=SC1090
    [ -n "$out" ] && eval "$(printf '%s\n' "$out" | grep '^export ')"
    # Placeholder only satisfies input validation when the producer is already gone.
    export TF_VAR_deployment_group="${DEPLOYMENT_GROUP:-projects/unknown/locations/global/mirroringDeploymentGroups/unknown}"
  fi
  info "==> consumer: terraform destroy"
  terraform -chdir="$ROOT/consumer" init -input=false >/dev/null
  terraform -chdir="$ROOT/consumer" destroy -input=false ${APPROVE[@]+"${APPROVE[@]}"}
}

destroy_producer() {
  [ -f "$ROOT/producer/main.tf" ] || return 0
  info "==> producer: terraform destroy"
  terraform -chdir="$ROOT/producer" init -input=false >/dev/null
  terraform -chdir="$ROOT/producer" destroy -input=false ${APPROVE[@]+"${APPROVE[@]}"}
}

case "$TARGET" in
  all)      destroy_consumer; destroy_producer ;;
  consumer) destroy_consumer ;;
  producer) destroy_producer ;;
  *) echo "Usage: $0 [all|consumer|producer]" >&2; exit 1 ;;
esac
info "Done."
