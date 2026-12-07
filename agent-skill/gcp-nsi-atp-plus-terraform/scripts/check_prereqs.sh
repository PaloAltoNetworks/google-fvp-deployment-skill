#!/usr/bin/env bash
# Read-only check of the laptop prerequisites for the NSI + ATP Plus Terraform package.
# Usage: check_prereqs.sh [producer-project] [consumer-project]
# Exit code = number of blocking problems (0 = ready).
set -uo pipefail

PRODUCER="${1:-}"
CONSUMER="${2:-}"
FAIL=0
ok()   { printf '  [OK]   %s\n' "$*"; }
warn() { printf '  [WARN] %s\n' "$*"; }
bad()  { printf '  [FAIL] %s\n' "$*"; FAIL=$((FAIL + 1)); }

echo "Tools"
if command -v terraform >/dev/null 2>&1; then
  v="$(terraform version 2>/dev/null | head -1 | sed -E 's/^Terraform v//')"
  major="${v%%.*}"; rest="${v#*.}"; minor="${rest%%.*}"
  if [ "$major" = "1" ] && [ "${minor:-0}" -ge 5 ] 2>/dev/null; then ok "terraform $v"
  else bad "terraform $v (need > 1.5, < 2.0)"; fi
else
  bad "terraform not found (brew install hashicorp/tap/terraform)"
fi
if command -v gcloud >/dev/null 2>&1; then ok "gcloud $(gcloud version 2>/dev/null | head -1 | awk '{print $NF}')"
else bad "gcloud not found (brew install --cask google-cloud-sdk)"; fi
command -v ssh-keygen >/dev/null 2>&1 && ok "ssh-keygen" || bad "ssh-keygen not found"
if command -v openssl >/dev/null 2>&1 && printf 'x' | openssl passwd -5 -stdin >/dev/null 2>&1; then
  ok "openssl (passwd -5 for the firewall admin password hash)"
else
  bad "openssl with 'passwd -5' (OpenSSL 1.1.1+) not found - deploy.sh needs it"
fi
command -v python3 >/dev/null 2>&1 && ok "python3 $(python3 -c 'import platform; print(platform.python_version())')" \
  || warn "python3 not found (only needed to rebuild the package)"

echo "Authentication"
if command -v gcloud >/dev/null 2>&1; then
  acct="$(gcloud config get-value account 2>/dev/null)"
  [ -n "$acct" ] && ok "gcloud account: $acct" || bad "no gcloud account (gcloud auth login)"
  if gcloud auth print-access-token >/dev/null 2>&1; then ok "gcloud user credentials valid"
  else bad "gcloud user credentials expired/missing (gcloud auth login)"; fi
  if gcloud auth application-default print-access-token >/dev/null 2>&1; then ok "application-default credentials"
  else bad "no application-default credentials (gcloud auth application-default login)"; fi
fi

check_project() {  # check_project <project> <label> <apis...>
  local p="$1" label="$2"; shift 2
  [ -z "$p" ] && return 0
  echo "$label project: $p"
  if ! gcloud projects describe "$p" --format='value(projectId)' >/dev/null 2>&1; then
    bad "cannot access project $p"; return 0
  fi
  ok "project accessible"
  local enabled
  enabled="$(gcloud services list --enabled --project "$p" --format='value(config.name)' 2>/dev/null)"
  for api in "$@"; do
    if printf '%s\n' "$enabled" | grep -qx "$api"; then ok "$api enabled"
    else warn "$api not enabled (deploy.sh enables it on apply)"; fi
  done
}

if command -v gcloud >/dev/null 2>&1; then
  # privateca is only needed for in-line + SSL decryption with root_ca = cas (deploy.sh enables it then).
  check_project "$PRODUCER" "Producer" compute.googleapis.com iam.googleapis.com storage.googleapis.com \
    monitoring.googleapis.com networksecurity.googleapis.com privateca.googleapis.com
  check_project "$CONSUMER" "Consumer" compute.googleapis.com networksecurity.googleapis.com
fi

echo
[ "$FAIL" -eq 0 ] && echo "Ready." || echo "$FAIL blocking problem(s) - see references/local-prerequisites.md"
exit "$FAIL"
