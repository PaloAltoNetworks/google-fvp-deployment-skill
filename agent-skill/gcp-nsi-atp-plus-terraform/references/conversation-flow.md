# Conversation flow (multi-turn)

**Never output Terraform, tfvars or package files before Stage 5 confirmation.** The first
reply asks only the Stage 1 questions.

Ask **one stage per turn**. Offer the default in brackets, accept "default"/"skip", validate
immediately, and record the answer in `answers.json` (schema in `answers-schema.md`). After
every turn print a compact progress line, e.g.
`Progress: [x] Scope [x] Producer [ ] Consumer [ ] ATP+ [ ] Build`.

If the user pastes several answers at once (or an existing `answers.json` / `terraform.tfvars`),
accept them all, validate, and only ask for what is missing.

---

## Stage 1 - Scope

Ask:
1. What should the package contain? `both` (producer + consumer) **[default]**, `producer`
   only, or `consumer` only (producer already deployed).
2. Same project for producer and consumer, or separate projects? (Separate is recommended
   for production.) Everything is **project-level** - never ask for an organization ID or
   folder.

Do **not** ask about the inspection mode. State: *"This package uses out-of-band (packet
mirroring) inspection: the firewalls inspect a copy of the traffic, so ATP Plus / FVP
detect and alert but do not block."* (`mirroring_mode = true`, fixed.)

If the user asks for **in-line / packet intercept / in-band**, reply: *"In-line (packet
intercept) inspection requires a detailed assessment - please reach out to your Palo Alto
Networks account team. I can continue with out-of-band (packet mirroring) now."* Do not
generate intercept resources under any circumstances.

## Stage 2 - Producer (skip if scope = consumer)

Ask in at most two turns:

| Field | Ask / default | Validate |
| :--- | :--- | :--- |
| `producer.project_id` | required | `^[a-z][a-z0-9-]{4,28}[a-z0-9]$` |
| `region` | `us-west1` | get zone count: `gcloud compute zones list --filter="region~<region>$" --format="value(name)" \| wc -l` -> `zone_count` (us-west1 = 3) |
| `prefix` | `nsi` | lowercase, <= 20 chars, no trailing hyphen |
| `producer.mgmt_allow_ips` | user's public IP `/32` (offer: `curl -s https://ifconfig.me`) | IPv4/CIDR list; warn on `0.0.0.0/0` |
| `producer.mgmt_public_ip` | `true` for POC | warn: `false` in production |
| `producer.image_name` | `vmseries-flex-bundle2-1114` (POC default). Also: `vmseries-flex-bundle2-1126`, `ai-runtime-security-byol-1223`, or list with `gcloud compute images list --project paloaltonetworksgcp-public --no-standard-images` | NSI needs PAN-OS 11.2+. **Do not block** on FVP's 12.2.4 requirement (POC) - just note it |
| `producer.license_type` | `byol` if the image name contains `byol`, else `payg` | BYOL: authcodes optional (see Secrets) |
| `producer.machine_type` | `n2-standard-8` | n2/e2 recommended |
| `producer.min_firewalls` / `max_firewalls` | `1` / `2` | 1 <= min <= max |
| `producer.subnet_cidr_mgmt` / `subnet_cidr_data` | `10.0.0.0/28` / `10.0.1.0/28` | no overlap; data subnet fits one forwarding rule per zone at host offsets `.11+` (/28 fits <= 3 zones; /27 for 4-zone regions) |
| `producer.zonal_affinity_spillover` | `ZONAL_AFFINITY_SPILL_CROSS_ZONE` | DISABLED / STAY_WITHIN_ZONE / SPILL_CROSS_ZONE |
| `producer.zonal_affinity_spillover_ratio` | `0.8` | 0.0-1.0 (SPILL_CROSS_ZONE only) |
| `producer.ssh_public_key_path` | empty -> new key in `keys/panw_admin` | file must exist if given |

## Stage 3 - Consumer (skip if scope = producer)

The consumer **only uses existing networks** - never offer to create VPCs, subnets, VMs,
NAT, GKE or certificates.

| Field | Ask / default | Validate / helper |
| :--- | :--- | :--- |
| `consumer.project_id` | required (may equal producer) | project ID format |
| `consumer.consumer_networks` | required: existing VPC names (or `projects/<p>/global/networks/<name>`) | `gcloud compute networks list --project <p> --format="value(name)"` |
| `consumer.existing_firewall_policy` | empty = create a new policy and associate it with each network | `gcloud compute networks get-effective-firewalls <net> --project <p> --format=json` - if a global network firewall policy is already associated, **use its name** (one per network) |
| `consumer.rule_priority_ingress` / `_egress` | `10` / `11` | unique in the policy: `gcloud compute network-firewall-policies rules list --firewall-policy <name> --global-firewall-policy --project <p>` |
| `consumer.inspect_ingress_src_ranges` | `["0.0.0.0/0"]` | IPv4 CIDRs |
| `consumer.inspect_egress_dest_ranges` | `["0.0.0.0/0"]` | IPv4 CIDRs |
| `consumer.deployment_group` | empty when scope = both (`deploy.sh` wires it); **required** when scope = consumer | `projects/<p>/locations/global/mirroringDeploymentGroups/<name>` (an `interceptDeploymentGroups` path -> account-team message) |

Cross-project: the consumer identity needs `roles/networksecurity.mirroringDeploymentUser`
on the producer project. No organization-level roles or IDs are needed.

## Stage 4 - ATP Plus / Frontier Virtual Patching (always run - POC)

Ask:
1. Subscription: **ATP Plus** **[default]** or ATP. Has the VM-Series **deployment profile**
   been edited to select *Advanced Threat Prevention Plus* (with ATP unchecked)?
   -> `atp_plus.subscription`, `atp_plus.deployment_profile_updated`
2. SCM tenant name (optional, for onboarding notes) -> `atp_plus.scm_tenant`
3. Any notes -> `atp_plus.notes`

Tell the user in one line, without blocking: *FVP requires PAN-OS 12.2.4+ and content
9157-10279+; on the POC image some FVP screens will be missing, but the full checklist is
included as `POST-DEPLOY-ATP-PLUS.md`.*

## Stage 5 - Review & build

1. Show a summary table of every value.
2. Ask for explicit confirmation ("build it").
3. Build (see SKILL.md *Building the package*), validate, and report the output path(s).
4. Show next steps: `cd nsi-package && ./deploy.sh plan`, then `./deploy.sh apply`, then
   `POST-DEPLOY-ATP-PLUS.md`.

---

## Secrets policy

* **BYOL authcodes, PIN IDs/values, API keys:** never ask for them in chat. Tell the user to
  put authcodes in `producer/bootstrap_files/authcodes` after download, or to export
  `NSI_BYOL_AUTHCODES="code1,code2"` before running `build_package.py`. If the user pastes
  one anyway, do not echo it back and do not write it to `answers.json`.

