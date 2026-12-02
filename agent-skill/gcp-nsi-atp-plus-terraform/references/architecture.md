# Architecture (what the package builds)

Google Cloud **Network Security Integration (NSI)** uses a *producer / consumer* model.
This package implements **out-of-band (packet mirroring)** only, entirely with
**project-level** resources (no organization ID). In-line (packet intercept) requires a
detailed assessment by the Palo Alto Networks account team.

```
 CONSUMER project (existing VPCs)                PRODUCER project (created by the package)
 ┌───────────────────────────────────┐           ┌───────────────────────────────────────────┐
 │ existing VPC(s)                   │           │ mgmt VPC  ── VM-Series nic0 (mgmt, NAT)    │
 │  └ global network firewall policy │  GENEVE   │ data VPC  ── VM-Series nic1 (dataplane)    │
 │     packet mirroring rules        │ ────────► │   internal passthrough LB (UDP 6081,       │
 │     (action: mirror)              │  (copy)   │   mirroring collector)                     │
 │  └ mirroring endpoint group assoc │           │   ├ forwarding rule per zone (.11, .12..)  │
 │ mirroring endpoint group ─────────┼──────────►│   └ backend: regional MIG + autoscaler     │
 │ CUSTOM_MIRRORING security profile │           │ mirroring deployment per zone ─► group     │
 │  + security profile group         │           │ bootstrap GCS bucket, SA, dashboard        │
 └───────────────────────────────────┘           └───────────────────────────────────────────┘
```

## Producer (`producer/`)
* Management + dataplane VPCs/subnets, firewall rules (mgmt: TCP 443/22/3978 from
  `mgmt_allow_ips`; data: all), Cloud NAT for the mgmt VPC.
* Service account with logging/monitoring roles, bootstrap bucket
  (`PaloAltoNetworks/swfw-modules/google//modules/bootstrap`) with `init-cfg.txt`
  (`plugin-op-commands=geneve-inspect:enable,advance-routing:enable`) and `authcodes`.
* Instance template (image `paloaltonetworksgcp-public/<image_name>`), regional MIG across
  all zones, autoscaler on `custom.googleapis.com/VMSeries/panSessionActive`.
* Regional health check (HTTPS 443 `/unauth/php/health.php`), backend service (UDP) with
  **zonal affinity** (`network_pass_through_lb_traffic_policy`).
* One forwarding rule (UDP 6081, `is_mirroring_collector = true`) **per zone**, one
  **mirroring deployment per zone**, one global **mirroring deployment group**
  (`<prefix>-deployment-group`).
* Output `ENVIRONMENT_VARIABLES` with `export DEPLOYMENT_GROUP=...` and `TF_VAR_*` lines.

## Consumer (`consumer/`) - existing networks only
* **Mirroring endpoint group** -> producer mirroring deployment group.
* One **mirroring endpoint group association** per network in `consumer_networks`.
* Project-level **`CUSTOM_MIRRORING` security profile** + **security profile group**
  (a project-level group can only reference profiles in the same project).
* Firewall policy: new `<prefix>-consumer-policy` associated to each network, **or** rules
  added to `existing_firewall_policy`.
* Rules: `google_compute_network_firewall_policy_packet_mirroring_rule` with action
  `mirror` (INGRESS priority 10, EGRESS priority 11 by default). Mirroring rules are
  evaluated separately from firewall rules, so they may share priorities with them.

## Inspection behaviour
The firewalls receive a **copy** of the traffic. ATP Plus / Frontier Virtual Patching
signatures fire and are logged (detect / alert), but the original traffic is not blocked.

## Zonal affinity modes
| Mode | Behaviour |
| :--- | :--- |
| `ZONAL_AFFINITY_SPILL_CROSS_ZONE` (default, recommended) | stay in the consumer's zone while healthy-backend ratio >= `zonal_affinity_spillover_ratio`, then spill to other zones |
| `ZONAL_AFFINITY_STAY_WITHIN_ZONE` | always inspect in the same zone, never spill |
| `ZONAL_AFFINITY_DISABLED` | any firewall in the region |

## Providers
Terraform `> 1.5, < 2.0`; `hashicorp/google` and `google-beta` `>= 6.18, < 8.0` (producer)
and `>= 6.18, < 9.0` (consumer). NSI resources use `google-beta`.
