# Terraform variables

## Producer (`producer/variables.tf`)

| Variable | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `project_id` | string | **required** | Producer project. |
| `region` | string | **required** | Region for the firewalls, LB and deployments. |
| `mgmt_allow_ips` | list(string) | **required** | CIDRs allowed to reach the mgmt interface (TCP 443/22/3978). |
| `mgmt_public_ip` | bool | `false` | Public IP on the mgmt NIC (POC: `true`). |
| `prefix` | string | `null` | Prepended to every resource name (`<prefix>-...`). |
| `subnet_cidr_mgmt` | string | `10.0.0.0/28` | Management subnet. |
| `subnet_cidr_data` | string | `10.0.1.0/28` | Dataplane subnet; forwarding rules use host offsets `.11 + zone index`. |
| `image_name` | string | `vmseries-flex-bundle2-1223` | Image in `paloaltonetworksgcp-public` (POC default). |
| `machine_type` | string | `n2-standard-8` | Firewall machine type. |
| `min_firewalls` / `max_firewalls` | number | `2` / `2` | Autoscaler bounds. |
| `mirroring_mode` | bool | `true` | `true` = out-of-band packet mirroring (mirroring deployment group); `false` = in-line packet intercept (intercept deployment group, `is_mirroring_collector = false`). |
| `ssl_decryption` | bool | `false` | In-line only: SSL Forward Proxy with a forward-trust CA rendered into `bootstrap.xml` (`decryption.tf`). Ignored when `mirroring_mode = true`. |
| `decrypt_root` | string | `"local"` | Root CA that signs forward-trust: `local` (Terraform `tls` provider, no cost, root key in the state) or `cas` (Certificate Authority Service ENTERPRISE CA, billed while it exists). |
| `cas_create_pool` / `cas_pool_name` / `cas_location` | bool / string / string | `true` / `""` / `""` (= region) | `decrypt_root = "cas"` only. Create an ENTERPRISE CA pool + self-signed root CA (IDs `<prefix>-ngfw-decrypt-<hex>` / `<prefix>-ngfw-root-<hex>`; CAS never reuses deleted IDs), or issue from the existing pool `cas_pool_name`. |
| `decrypt_root_ca_lifetime_days` | number | `3650` | Lifetime of the root CA the package creates (local, or new CAS pool). |
| `decrypt_cert_lifetime_days` | number | `365` | Forward-trust / forward-untrust lifetime (30-1825). |
| `decrypt_ca_common_name` / `decrypt_organization` | string | `NGFW Forward Trust CA` / `Palo Alto Networks POC` | Subject of the CAs. |
| `zonal_affinity_spillover` | string | `ZONAL_AFFINITY_SPILL_CROSS_ZONE` | LB zonal affinity mode. |
| `zonal_affinity_spillover_ratio` | number | `0.8` | Spill-over threshold (SPILL_CROSS_ZONE only). |
| `admin_password_hash` | string (sensitive) | `""` | SHA-256 crypt hash (`$5$...`) of the firewall admin password, written into `bootstrap.xml`. **Set by `deploy.sh`** (`TF_VAR_admin_password_hash`, password in `keys/admin_password`); never put it in `terraform.tfvars`. Apply fails with a clear message if empty. |
| `panos_config_version` | string | `""` | `<config version>` of `bootstrap.xml`; empty = from `image_name` (`-1114` -> `11.1.0`, `-1223` -> `12.2.0`). Must not be newer than the image's PAN-OS. |
| `health_check_ranges` | list(string) | Google HC ranges (`35.191.0.0/16`, `130.211.0.0/22`, `209.85.152.0/22`, `209.85.204.0/22`) | Allowed on the loopback management profile and in `gcp-lb-check-allow`. |
| `roles` | set(string) | logging/monitoring/viewer roles | Roles for the firewall service account. |
| `vmseries_metrics` | map | `panSessionActive: 100` | Autoscaling metric targets. |
| `csp_authcodes`, `csp_pin_id`, `csp_pin_value`, `public_key_path`, `metadata` | - | `""`/`null` | Present for compatibility; **not used** by `main.tf` (authcodes go in `bootstrap_files/authcodes`, SSH key in `bootstrap_files/my_palo_key.pub`). |

Outputs: `ENVIRONMENT_VARIABLES` - `export PRODUCER_PROJECT / DATA_VPC / DATA_SUBNET / REGION /
ZONE / BACKEND_SERVICE / DEPLOYMENT_GROUP` plus `TF_VAR_producer_project_id`,
`TF_VAR_deployment_group`, `TF_VAR_region` bridge lines; `ngfw_loopbacks` (zone -> loopback /
forwarding-rule IP rendered into `bootstrap.xml`); `forwarding_rule_ips` (zone -> actual IP);
`ngfw_bootstrap` (bucket, object, config version, data gateway, LB / MIG names, mode,
ssl_decryption); `decryption` (enabled, root = local/cas, CAS pool (cas only), forward-trust CN, `root_ca_pem` for the
workloads' trust stores - `deploy.sh` writes it to `keys/ngfw-decrypt-root-ca.pem`).

Required files: `bootstrap_files/init-cfg.txt`, `bootstrap_files/authcodes` (may be empty),
`bootstrap_files/my_palo_key.pub`, `bootstrap_files/dashboard.json.tpl`,
`bootstrap_files/bootstrap.xml.tpl`.

## Consumer (`consumer/variables.tf`) - existing networks only

| Variable | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `project_id` | string | **required** | Consumer project (where the existing VPCs live). |
| `region` | string | `us-west1` | Provider region. |
| `prefix` | string | `""` | Name prefix for the NSI resources. |
| `consumer_networks` | list(string) | **required** | Existing VPC names or `projects/<p>/global/networks/<name>`. |
| `mirroring_mode` | bool | `true` | Must match the producer. `true` = mirroring endpoint group + packet mirroring rules; `false` = intercept endpoint group + `apply_security_profile_group` firewall rules. |
| `existing_firewall_policy` | string | `""` | Put the packet mirroring rules in this existing global network firewall policy instead of creating one. |
| `rule_priority_ingress` / `rule_priority_egress` | number | `10` / `11` | Mirroring rule priorities (unique among the policy's mirroring rules). |
| `inspect_ingress_src_ranges` | list(string) | `["0.0.0.0/0"]` | INGRESS source match. |
| `inspect_egress_dest_ranges` | list(string) | `["0.0.0.0/0"]` | EGRESS destination match. |
| `deployment_group` | string | `""` | Full producer deployment group path (`$DEPLOYMENT_GROUP`); preferred. |
| `producer_project_id` / `deployment_group_id` | string | `""` / `deployment-group` | Fallback to build the path when `deployment_group` is empty. |
| `endpoint_association_ids` | map(string) | `{}` | Override association IDs per network (adopting existing ones). |
| `policy_association_names` | map(string) | `{}` | Override policy association names per network. |

Outputs: `SET_ENV_VARS` (`CONSUMER_PROJECT`, `CONSUMER_NETWORKS`, `REGION`, `ENDPOINT_GROUP`,
`SECURITY_PROFILE_GROUP`, `FIREWALL_POLICY`) and `endpoint_group_associations`.

Precedence reminder: `terraform.tfvars` beats `TF_VAR_*` environment variables, so leave
`deployment_group` out of `consumer/terraform.tfvars` when `deploy.sh` should wire it.
