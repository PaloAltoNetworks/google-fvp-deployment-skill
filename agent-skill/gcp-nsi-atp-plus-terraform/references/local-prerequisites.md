# Laptop prerequisites

The package runs from the user's laptop (macOS, Linux, or Windows via WSL2). Cloud Shell
also works.

## Tools

| Tool | Version | Install |
| :--- | :--- | :--- |
| Terraform | `> 1.5, < 2.0` | macOS: `brew tap hashicorp/tap && brew install hashicorp/tap/terraform`; others: https://developer.hashicorp.com/terraform/install |
| Google Cloud CLI | recent | macOS: `brew install --cask google-cloud-sdk`; others: https://cloud.google.com/sdk/docs/install |
| bash, ssh-keygen, curl | any | pre-installed on macOS/Linux/WSL |
| python3 | 3.8+ | only needed to (re)build the package with `build_package.py` |

`scripts/check_prereqs.sh [producer-project] [consumer-project]` checks all of the above
(read-only).

## Authentication

```bash
gcloud auth login                         # for gcloud commands
gcloud auth application-default login     # credentials used by Terraform
gcloud config set project <producer-project>
```

## APIs (deploy.sh enables them automatically on apply)

* Producer: `compute`, `iam`, `storage`, `monitoring`, `networksecurity`, `cloudresourcemanager`
  (+ `privateca` when SSL decryption uses `root_ca = cas`)
* Consumer: `compute`, `networksecurity`

```bash
gcloud services enable compute.googleapis.com networksecurity.googleapis.com --project <p>
```

## IAM roles for the deploying user

| Scope | Roles |
| :--- | :--- |
| Producer project | `roles/compute.admin`, `roles/iam.serviceAccountAdmin`, `roles/iam.serviceAccountUser`, `roles/resourcemanager.projectIamAdmin`, `roles/storage.admin`, `roles/monitoring.editor`, `roles/networksecurity.mirroringDeploymentAdmin` (in-line: `roles/networksecurity.interceptDeploymentAdmin`), `roles/serviceusage.serviceUsageAdmin`; SSL decryption with `root_ca = cas`: `roles/privateca.admin` (new pool) or `roles/privateca.certificateRequester` on an existing pool |
| Consumer project | `roles/compute.securityAdmin`, `roles/compute.networkAdmin`, `roles/networksecurity.mirroringEndpointAdmin` (in-line: `roles/networksecurity.interceptEndpointAdmin`), `roles/networksecurity.securityProfileAdmin` |
| Cross-project | `roles/networksecurity.mirroringDeploymentUser` (in-line: `roles/networksecurity.interceptDeploymentUser`) on the producer project |

All roles are granted at **project level** - no organization ID or organization-level roles
are needed. `roles/owner` on both projects covers everything for a POC.

## Quotas to check in the producer region
* CPUs for the machine family (`n2-standard-8` = 8 vCPUs per firewall, x `max_firewalls`).
* In-use external IPs if `mgmt_public_ip = true`.
