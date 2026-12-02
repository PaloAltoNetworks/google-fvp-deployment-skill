#!/usr/bin/env bash
# =====================================================================================
# deploy.sh - deploy the NSI producer and/or consumer from this package on your laptop.
#
#   ./deploy.sh plan        terraform init + plan (no changes are made)      [default]
#   ./deploy.sh apply       terraform init + apply (asks for confirmation per stage)
#   ./deploy.sh producer    apply only the producer
#   ./deploy.sh consumer    apply only the consumer (needs the producer deployment group)
#
# Flow: producer apply -> read DEPLOYMENT_GROUP from producer outputs ->
#       export TF_VAR_deployment_group -> consumer apply.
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
  [ "$mode" = "apply" ] && enable_apis "$project" compute.googleapis.com iam.googleapis.com \
    storage.googleapis.com monitoring.googleapis.com networksecurity.googleapis.com \
    cloudresourcemanager.googleapis.com
  ensure_ssh_key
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
  info "Next: configure ATP Plus / Frontier Virtual Patching - see POST-DEPLOY-ATP-PLUS.md"
fi
