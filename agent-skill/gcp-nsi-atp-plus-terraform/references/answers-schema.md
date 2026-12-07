# answers.json schema

The single source of truth for the conversation. Persist it after every stage so the
session can be resumed (or handed to another agent). `python3 scripts/build_package.py
--example` prints a filled-in example; `--check` validates a file.

```json
{
  "scope": "both | producer | consumer",
  "inspection_mode": "mirroring | inline",
  "prefix": "nsi",
  "region": "us-west1",
  "zone_count": 3,
  "producer": {
    "project_id": "",
    "mgmt_allow_ips": ["203.0.113.10/32"],
    "mgmt_public_ip": true,
    "image_name": "vmseries-flex-bundle2-1223",
    "license_type": "payg | byol",
    "machine_type": "n2-standard-8",
    "min_firewalls": 1,
    "max_firewalls": 2,
    "subnet_cidr_mgmt": "10.0.0.0/28",
    "subnet_cidr_data": "10.0.1.0/28",
    "zonal_affinity_spillover": "ZONAL_AFFINITY_SPILL_CROSS_ZONE",
    "zonal_affinity_spillover_ratio": 0.8,
    "ssh_public_key_path": "",
    "authcodes_file": ""
  },
  "decryption": {
    "ssl_forward_proxy": false,
    "root_ca": "local",
    "cas_create_pool": true,
    "cas_pool_name": "",
    "cas_location": "",
    "cert_lifetime_days": 365,
    "ca_common_name": "NGFW Forward Trust CA",
    "organization": "Palo Alto Networks POC"
  },
  "consumer": {
    "project_id": "",
    "consumer_networks": ["my-existing-vpc"],
    "existing_firewall_policy": "",
    "rule_priority_ingress": 10,
    "rule_priority_egress": 11,
    "inspect_ingress_src_ranges": ["0.0.0.0/0"],
    "inspect_egress_dest_ranges": ["0.0.0.0/0"],
    "deployment_group": ""
  },
  "atp_plus": {
    "subscription": "ATP Plus",
    "deployment_profile_updated": true,
    "scm_tenant": "",
    "notes": ""
  }
}
```

## Field -> Terraform variable mapping

| answers.json | Terraform variable | Directory |
| :--- | :--- | :--- |
| `producer.project_id` | `project_id` | producer |
| `consumer.project_id` | `project_id` | consumer |
| `region`, `prefix` | same names | both |
| `inspection_mode` (`mirroring` -> `true`, `inline` -> `false`; legacy files with only `mirroring_mode` are accepted) | `mirroring_mode` | both |
| `decryption.ssl_forward_proxy` (inline only) | `ssl_decryption` | producer |
| `decryption.root_ca` (`local` / `cas`, default `local`) | `decrypt_root` | producer |
| `decryption.cas_create_pool` / `cas_pool_name` / `cas_location` (written only for `root_ca = cas`) | same names | producer |
| `decryption.cert_lifetime_days` / `ca_common_name` / `organization` | `decrypt_cert_lifetime_days` / `decrypt_ca_common_name` / `decrypt_organization` | producer |
| `producer.*` (except `license_type`, `ssh_public_key_path`, `authcodes_file`) | same names | producer |
| `consumer.*` | same names | consumer |
| `zone_count`, `atp_plus.*`, `scope`, `license_type` | - (validation / docs only) | - |

Notes
* Never add `organization_id` / `folder_id`: the package is project-level only and the build
  script rejects them.
* `producer.mgmt_allow_ips` -> producer `mgmt_allow_ips` (list of IPv4 CIDRs).
* `consumer.deployment_group` empty + scope `both` -> `deploy.sh` exports
  `TF_VAR_deployment_group` from the producer output `ENVIRONMENT_VARIABLES`.
* Never store authcodes in this file; `authcodes_file` is a local path that is stripped from
  the copy written into the package.
