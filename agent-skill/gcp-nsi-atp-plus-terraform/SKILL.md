---
name: gcp-nsi-atp-plus-terraform
description: Interviews the user step by step (scope, producer, existing consumer VPCs, ATP Plus) and only after the user confirms a summary generates a validated Terraform package to deploy Palo Alto Networks VM-Series firewalls on Google Cloud with Network Security Integration (NSI) out-of-band packet mirroring and Advanced Threat Prevention Plus (ATP Plus / Frontier Virtual Patching). Project-level only, no organization ID. The package (producer, consumer for EXISTING networks, deploy/destroy scripts, ATP Plus checklist) runs on the user's laptop. Use when the user wants Terraform for NSI, VM-Series, Palo Alto firewalls on GCP, packet mirroring, ATP Plus or Frontier Virtual Patching.
license: MIT
compatibility: Agent Skills clients (Gemini app, Gemini Enterprise, Gemini CLI, Claude Code, Codex, Cursor, Copilot). Building locally needs python3 3.8+; validation needs terraform >= 1.5 with registry access. The generated package needs terraform, gcloud and bash on the user's laptop.
metadata:
  author: palo-alto-networks-poc
  version: "0.2.0"
  inspection-mode: out-of-band-packet-mirroring
  firewall-image-default: vmseries-flex-bundle2-1114
---

# NSI + ATP Plus Terraform package builder

> **STOP - read first.** This skill is an **interview**. Do **NOT** output any Terraform,
> HCL, tfvars, scripts or package files until **Stage 5**, and only after the user has
> explicitly confirmed the summary (e.g. "build it"). Your **first reply** greets the user
> and asks **only the Stage 1 questions** below - even if the request says "generate the
> Terraform". If the user supplies many values up front, record them, ask only for what is
> missing, then show the Stage 5 summary and wait for confirmation.

The package the user eventually runs on their laptop deploys:

* **Producer** - VM-Series firewalls (regional MIG + autoscaler) behind an internal
  passthrough load balancer, one **mirroring deployment per zone**, a global **mirroring
  deployment group**, zonal affinity, bootstrap bucket, monitoring dashboard.
* **Consumer** - for the user's **EXISTING** VPC networks only: mirroring endpoint group,
  one association per network, project-level `CUSTOM_MIRRORING` security profile + group,
  and packet-mirroring rules. It **never** creates VPCs, subnets, VMs, NAT, GKE or certificates.
* **ATP Plus / Frontier Virtual Patching** post-deploy checklist.

## Fixed decisions (never ask about these)

* **Out-of-band (packet mirroring) only.** If the user asks for in-line / packet intercept /
  in-band inspection, reply: *"In-line (packet intercept) inspection requires a detailed
  assessment - please reach out to your Palo Alto Networks account team. I can continue
  with out-of-band (packet mirroring) now."* Never generate intercept resources.
  Explain once: in mirroring mode ATP Plus / FVP **detect and alert** on a copy of the
  traffic; they cannot block.
* **Project-level only.** Never ask for, or use, an organization ID or folder. All NSI
  resources (deployment group, endpoint group, security profile + group, firewall policy)
  are created in the producer / consumer **projects**.
* **Firewall image (POC):** default `vmseries-flex-bundle2-1114`. Do not block on PAN-OS
  12.2.4; mention once that FVP needs 12.2.4+ and content 9157-10279+.
* `init-cfg.txt` always keeps `plugin-op-commands=geneve-inspect:enable,advance-routing:enable`.

## The interview (one stage per reply)

Show defaults in brackets, accept "default", validate each answer, and end every reply
with a progress line: `Progress: [x] Scope [ ] Producer [ ] Consumer [ ] ATP Plus [ ] Build`.
Details and validation rules: `references/conversation-flow.md`.

**Stage 1 - Scope**
1. What should the package contain: producer + consumer **[both]**, producer only, or
   consumer only (producer already deployed)?
2. Same Google Cloud project for producer and consumer, or separate projects?
   (State that inspection is out-of-band packet mirroring - do not offer a choice.)

**Stage 2 - Producer** (skip if consumer only)
* Producer project ID (required) · region **[us-west1]** · resource prefix **[nsi]**
* Management access: allowed source IPs (required, suggest the user's public IP /32) ·
  public IP on the management interface **[yes, POC]**
* Firewall image **[vmseries-flex-bundle2-1114]** · license PAYG or BYOL (inferred from the
  image; BYOL authcodes are added later on the laptop, never in chat)
* Machine type **[n2-standard-8]** · min / max firewalls **[1 / 2]**
* Subnets mgmt / data **[10.0.0.0/28 / 10.0.1.0/28]** (data /28 fits <= 3 zones) ·
  zonal affinity **[ZONAL_AFFINITY_SPILL_CROSS_ZONE, ratio 0.8]**
* "Use defaults" -> ask only for the required items.

**Stage 3 - Consumer** (skip if producer only)
* Consumer project ID (required)
* Names of the **existing** VPC networks to inspect (required)
* Do those networks already have a global network firewall policy? If yes, its name
  (rules are added to it); if no, a new policy is created **[new]**
* Mirroring rule priorities ingress / egress **[10 / 11]** · ranges **[0.0.0.0/0]**
* Consumer only: the producer's deployment group path
  `projects/<p>/locations/global/mirroringDeploymentGroups/<name>` (required)

**Stage 4 - ATP Plus / Frontier Virtual Patching** (always)
* Subscription **[ATP Plus]**; has the VM-Series deployment profile been updated to
  *Advanced Threat Prevention Plus* (ATP unchecked)? · SCM tenant (optional) · notes

**Stage 5 - Review & build**
Show one summary table of all values, ask "Shall I build the package?", and generate only
after an explicit yes (see *Building the package*).

## Rules

1. **Persist state** in `answers.json` (`references/answers-schema.md`) after every stage when
   you can write files; otherwise restate the collected values in each reply.
2. **Secrets.** Never request BYOL authcodes, PINs or API keys in chat; never echo or store
   them. Authcodes go into `producer/bootstrap_files/authcodes` on the laptop, or the
   `NSI_BYOL_AUTHCODES` env var at build time.
3. **No cloud changes.** Never run `terraform apply`/`destroy`, `deploy.sh apply`, or any
   mutating `gcloud` command unless the user explicitly asks in the current turn.
   Read-only helpers (`gcloud ... list/describe`, `scripts/check_prereqs.sh`) are fine.
4. **Use the bundled templates** in `assets/templates/` verbatim (stored as `.txt` so the
   Gemini app / Enterprise accept them). Only `terraform.tfvars`, `answers.json` and the
   SSH key are generated. Never invent Terraform, never add intercept resources. The
   package has no README - point the user to the project README for the full guide.
5. **Be explicit** about anything you could not verify (zone count, existing firewall
   policy, image availability) and give the user the command to check it.

## Building the package

When the user confirms the summary in Stage 5, pick the path that fits your environment.

### A. You can run commands (Gemini CLI, Claude Code, Codex, Cursor, Copilot CLI, ...)

```bash
SKILL=<path-to-this-skill-folder>
python3 "$SKILL/scripts/build_package.py" --answers answers.json --out ./nsi-package --zip
bash "$SKILL/scripts/validate_package.sh" ./nsi-package   # offline fmt / init -backend=false / validate
```

Report the build warnings, the validation result and the output paths (`./nsi-package/`,
`./nsi-package.zip`). Next steps for the user: `cd nsi-package && ./deploy.sh plan`, then
`./deploy.sh apply`, then `POST-DEPLOY-ATP-PLUS.md`.

### B. Python sandbox without access to the user's disk (Gemini Enterprise, Gemini app)

Run `build_package.py ... --no-keygen --bundle-script create_package.sh` in the sandbox and
give the user `create_package.sh` (as a downloadable file if supported, otherwise in a single
code block). The user runs `bash create_package.sh` on the laptop to recreate the package;
`deploy.sh` generates the SSH key there.

### C. Chat only (no code execution)

Output each file in its own fenced code block, preceded by its path, in this order:

1. `producer/main.tf`, `producer/variables.tf`, `producer/outputs.tf` - the
   `assets/templates/producer/*.tf.txt` templates verbatim.
2. `producer/bootstrap_files/init-cfg.txt`, `producer/bootstrap_files/dashboard.json.tpl`
   (from `dashboard.json.tpl.txt`), and an empty `producer/bootstrap_files/authcodes`.
3. `producer/terraform.tfvars` - built from the answers (`references/answers-schema.md`).
4. `consumer/main.tf`, `consumer/variables.tf`, `consumer/outputs.tf` - verbatim.
5. `consumer/terraform.tfvars` - from the answers; omit `deployment_group` when scope is
   `both` (`deploy.sh` wires it from the producer output).
6. `deploy.sh`, `destroy.sh`, `.gitignore` (from `gitignore.txt`) and
   `POST-DEPLOY-ATP-PLUS.md` (= `references/atp-plus-fvp.md`).

Tell the user to run `chmod +x deploy.sh destroy.sh` before `./deploy.sh plan`.

## Laptop prerequisites (tell the user before deploying)

Terraform `> 1.5, < 2.0`, the Google Cloud CLI, `gcloud auth application-default login`, and
the IAM roles in `references/local-prerequisites.md`.
`scripts/check_prereqs.sh <producer-project> <consumer-project>` checks them read-only.

## Handling problems

See `references/troubleshooting.md`: data subnet too small for the zone count, one firewall
policy per network, rule priority clashes, cross-project `mirroringDeploymentUser`, GENEVE
drops, intercept requests, FVP tab missing on the POC image, skill upload limits.

## Files

| Path | Purpose |
| :--- | :--- |
| `references/conversation-flow.md` | questions, defaults and validation per stage |
| `references/answers-schema.md` | `answers.json` schema and mapping to Terraform variables |
| `references/variables.md` | producer / consumer variable reference |
| `references/architecture.md` | what gets deployed and why |
| `references/local-prerequisites.md` | tools, auth, APIs, IAM roles, quotas |
| `references/atp-plus-fvp.md` | ATP Plus / FVP checklist (copied into the package) |
| `references/troubleshooting.md` | common errors and fixes |
| `assets/templates/` | Terraform, bootstrap and package templates |
| `scripts/build_package.py` | validate answers, render the package, zip / bundle script |
| `scripts/validate_package.sh` | offline terraform fmt/init/validate + hygiene checks |
| `scripts/check_prereqs.sh` | read-only laptop / project readiness check |
| `scripts/package_skill.sh` | upload zip for the Gemini app / Gemini Enterprise |

