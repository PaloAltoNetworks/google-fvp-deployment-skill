# Agent skill: `gcp-nsi-atp-plus-terraform`

An [Agent Skills](https://agentskills.io/specification) package that lets an AI agent hold a
**multi-turn conversation** with you, collect everything needed, and generate a
**Terraform package you download and run on your laptop** to deploy:

* Palo Alto Networks VM-Series firewalls as a Google Cloud **NSI producer**
  (**out-of-band packet mirroring**, zonal affinity, autoscaling),
* NSI **consumer** resources for your **existing** VPC networks
  (mirroring endpoint group, associations, `CUSTOM_MIRRORING` security profile group,
  packet mirroring rules),
* an **ATP Plus / Frontier Virtual Patching** post-deploy checklist.

Everything is **project-level** - no organization ID is needed. **In-line (packet intercept)**
inspection is not part of this skill; it requires a detailed assessment by your Palo Alto
Networks account team. The skill's `assets/templates/` folder is the single source of the
Terraform code in this repository.

```
agent-skill/
└── gcp-nsi-atp-plus-terraform/      <- the skill (folder name = skill name)
    ├── SKILL.md                     <- instructions the agent loads
    ├── references/                  <- loaded on demand (flow, variables, prerequisites, ATP+ ...)
    ├── assets/templates/            <- Terraform + package templates (*.txt for Gemini uploads)
    └── scripts/                     <- build / validate / prerequisite / upload-zip helpers
```

## Install

| Agent | How |
| :--- | :--- |
| **Gemini CLI** | Workspace: `mkdir -p .gemini/skills && cp -R agent-skill/gcp-nsi-atp-plus-terraform .gemini/skills/` &nbsp;·&nbsp; User-wide: copy to `~/.gemini/skills/` &nbsp;·&nbsp; or in a session: `/skills link ./agent-skill/gcp-nsi-atp-plus-terraform`. Check with `/skills list`. Gemini CLI asks for consent before activating the skill. |
| **Gemini app** (gemini.google.com) | `bash agent-skill/gcp-nsi-atp-plus-terraform/scripts/package_skill.sh` -> unzip -> *Customize > Skills > Upload* the `gcp-nsi-atp-plus-terraform` folder. Templates are `.txt`/`.md`/`.sh`/`.py` so they are accepted. |
| **Gemini Enterprise** (Standard / Plus / Pay-as-you-go) | `bash agent-skill/gcp-nsi-atp-plus-terraform/scripts/package_skill.sh` -> *Skills > + > Upload skill* -> select `gcp-nsi-atp-plus-terraform.zip`. (Frontline edition can only use skills shared with it. Skills are used by the assistant, not by custom agents.) |
| **Claude Code** | `cp -R agent-skill/gcp-nsi-atp-plus-terraform ~/.claude/skills/` (or `.claude/skills/` in a project). |
| **OpenAI Codex / Cursor / GitHub Copilot / OpenCode** | Copy or symlink to `~/.agents/skills/` or `<project>/.agents/skills/`. |
| **Other agents (Cline, ...)** | Ask the agent to read `agent-skill/gcp-nsi-atp-plus-terraform/SKILL.md` and follow it. |

## Use

Start a conversation, for example:

> *"Use the gcp-nsi-atp-plus-terraform skill. I want to deploy Palo Alto VM-Series with Google Cloud NSI and ATP Plus."*

The agent **interviews you first** - **Scope -> Producer -> Consumer (existing VPCs) -> ATP Plus
-> Review** - one stage per reply, and only generates the Terraform after you confirm the
summary ("build it"). Say *"use defaults"* to be asked only for the required values.

> [!TIP]
> **Gemini app:** naming the skill in the first message ("Use the gcp-nsi-atp-plus-terraform
> skill ...") makes it load reliably. If Gemini starts writing Terraform immediately, reply
> *"Follow the skill: interview me first, stage by stage."*

After confirmation it builds the package:

| Agent capability | What you get |
| :--- | :--- |
| Runs commands locally (Gemini CLI, Claude Code, ...) | `./nsi-package/` + `./nsi-package.zip`, validated with `terraform validate` |
| Python sandbox (Gemini Enterprise / Gemini app) | `create_package.sh` - run `bash create_package.sh` on your laptop |
| Chat only | every file in a code block, in order |

Then on your laptop:

```bash
cd nsi-package
./deploy.sh plan      # init + plan, no changes
./deploy.sh apply     # producer, then consumer (asks "yes" per stage)
# configure ATP Plus / FVP: POST-DEPLOY-ATP-PLUS.md
./destroy.sh          # consumer, then producer (existing VPCs are kept)
```

## Build without an agent

```bash
S=agent-skill/gcp-nsi-atp-plus-terraform
python3 $S/scripts/build_package.py --example > answers.json   # edit the values
python3 $S/scripts/build_package.py --answers answers.json --out ./nsi-package --zip
bash   $S/scripts/validate_package.sh ./nsi-package
bash   $S/scripts/check_prereqs.sh <producer-project> <consumer-project>
```

## POC notes

* Default firewall image: `vmseries-flex-bundle2-1114` (any image name can be given).
  **Frontier Virtual Patching requires PAN-OS 12.2.4+ and content 9157-10279+**; with the
  POC image the ATP Plus steps are still included, but FVP-specific screens/commands will
  not be available until the image is upgraded.
* Out-of-band (packet mirroring) only: the firewalls inspect a copy of the traffic, so ATP
  Plus / FVP detect and alert but cannot block. `init-cfg.txt` keeps
  `plugin-op-commands=geneve-inspect:enable` (required).
* The consumer never creates networks, VMs, GKE or certificates - it only attaches existing
  VPC networks.
* The agent never runs `apply`/`destroy` unless you explicitly ask, and never asks for BYOL
  authcodes in chat.
