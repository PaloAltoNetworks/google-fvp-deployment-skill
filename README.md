# Agent skill: `gcp-nsi-atp-plus-terraform`

An [Agent Skills](https://agentskills.io/specification) package for Gemini CLI, the Gemini app, Gemini Enterprise, Claude Code, Codex and other agents. The agent interviews you step by step and, after you confirm the summary, generates a Terraform package that you download and run on your laptop. The package deploys Palo Alto Networks VM-Series firewalls with Google Cloud Network Security Integration (out-of-band packet mirroring) and ATP Plus.

```
agent-skill/
└── gcp-nsi-atp-plus-terraform/   <- the skill (copy or upload this folder)
    ├── SKILL.md                  <- instructions and interview the agent follows
    ├── references/               <- details the agent loads when needed
    ├── assets/templates/         <- Terraform and script templates
    └── scripts/                  <- build, validate, prerequisite-check and upload-zip helpers
```

<br>

## Requirements

**To use the skill**

* One of: [Gemini CLI](https://geminicli.com), the [Gemini app](https://gemini.google.com), Gemini Enterprise (Standard, Plus or Pay-as-you-go edition), Claude Code, OpenAI Codex, Cursor, GitHub Copilot, or any agent that can read a `SKILL.md`.
* `python3` 3.8+ if the agent builds the package on your machine (Gemini CLI, Claude Code, ...).
* `bash` and `zip` to create the upload zip for the Gemini app or Gemini Enterprise.

**To run the generated package (on your laptop)**

* macOS, Linux or Windows WSL2 with `bash` and `ssh-keygen`.
* [Terraform](https://developer.hashicorp.com/terraform/install) `> 1.5, < 2.0` and the [Google Cloud CLI](https://cloud.google.com/sdk/docs/install).
* Logged in to Google Cloud:

    ```bash
    gcloud auth login
    gcloud auth application-default login
    ```

* A **producer** project (where the firewalls are created) and a **consumer** project that contains your **existing** VPC networks. They can be the same project. No organization ID is needed.
* These project-level IAM roles for your user (`roles/owner` on both projects also works for a POC):

    | Scope | Roles |
    | :---- | :---- |
    | Producer project | `compute.admin`, `iam.serviceAccountAdmin`, `iam.serviceAccountUser`, `resourcemanager.projectIamAdmin`, `storage.admin`, `monitoring.editor`, `networksecurity.mirroringDeploymentAdmin`, `serviceusage.serviceUsageAdmin` |
    | Consumer project | `compute.securityAdmin`, `compute.networkAdmin`, `networksecurity.mirroringEndpointAdmin`, `networksecurity.securityProfileAdmin` |
    | Cross-project (only if the projects differ) | `networksecurity.mirroringDeploymentUser` on the producer project |

To check your laptop and projects (read-only):

```bash
bash agent-skill/gcp-nsi-atp-plus-terraform/scripts/check_prereqs.sh <producer-project> <consumer-project>
```

<br>

## Install

| Agent | How to install |
| :--- | :--- |
| **Gemini CLI** | See [Gemini CLI](#gemini-cli) below. |
| **Gemini app** | Run `bash agent-skill/gcp-nsi-atp-plus-terraform/scripts/package_skill.sh` and unzip the result. In gemini.google.com go to *Customize > Skills > Upload* and select the `gcp-nsi-atp-plus-terraform` folder. |
| **Gemini Enterprise** | Run `bash agent-skill/gcp-nsi-atp-plus-terraform/scripts/package_skill.sh`, then go to *Skills > + > Upload skill* and select `agent-skill/gcp-nsi-atp-plus-terraform.zip`. Skills work in the assistant, not in custom agents. |
| **Claude Code** | `cp -R agent-skill/gcp-nsi-atp-plus-terraform ~/.claude/skills/` (or `<project>/.claude/skills/`). |
| **Codex, Cursor, GitHub Copilot, OpenCode** | Copy or symlink the folder to `~/.agents/skills/` or `<project>/.agents/skills/`. |
| **Other agents (Cline, ...)** | Ask the agent to read `agent-skill/gcp-nsi-atp-plus-terraform/SKILL.md` and follow it. |

### Gemini CLI

Gemini CLI looks for skills in two places ([docs](https://geminicli.com/docs/cli/skills)):

| Scope | Location | Available |
| :--- | :--- | :--- |
| **Workspace** | `.gemini/skills/` (or `.agents/skills/`) at the root of the folder where you start `gemini` | Only when you start `gemini` in that folder |
| **User** | `~/.gemini/skills/` (or `~/.agents/skills/`) | In every folder |

Pick one option:

```bash
# A) Use this repository as the workspace (start gemini from the repo root)
mkdir -p .gemini/skills && cp -R agent-skill/gcp-nsi-atp-plus-terraform .gemini/skills/
gemini

# B) Use a separate working folder (the generated nsi-package/ is written there)
mkdir -p ~/nsi-poc/.gemini/skills
cp -R agent-skill/gcp-nsi-atp-plus-terraform ~/nsi-poc/.gemini/skills/
cd ~/nsi-poc && gemini

# C) Install for every folder
mkdir -p ~/.gemini/skills && cp -R agent-skill/gcp-nsi-atp-plus-terraform ~/.gemini/skills/
```

Or link the folder from inside a Gemini CLI session (user-wide by default; later edits to the skill take effect without copying again):

```
/skills link ./agent-skill/gcp-nsi-atp-plus-terraform --scope workspace
```

Confirm with `/skills list` (run `/skills reload` if Gemini was already running). Gemini CLI asks for your consent before it activates the skill. If the skill is in both places, the workspace copy wins.

<br>

## Use

### 1. Run the interview

Start a conversation and name the skill, for example:

> *"Use the gcp-nsi-atp-plus-terraform skill. I want to deploy Palo Alto VM-Series with Google Cloud NSI and ATP Plus."*

The agent asks one stage per reply and shows the defaults:

| Stage | What you provide |
| :--- | :--- |
| 1. Scope | producer + consumer, producer only, or consumer only; same or separate projects |
| 2. Producer | project ID, region, name prefix, management source IPs, firewall image, licence type, machine type, min/max firewalls, subnets, zonal affinity |
| 3. Consumer | project ID, names of your existing VPC networks, existing firewall policy (if any), rule priorities and ranges |
| 4. ATP Plus | subscription and deployment-profile status, SCM tenant (optional) |
| 5. Review | confirm the summary ("build it") |

Say *"use defaults"* to be asked only for the required values. The agent writes no Terraform until you confirm the summary.

> [!TIP]
> **Gemini app:** if Gemini starts writing Terraform straight away, reply *"Follow the skill: interview me first, stage by stage."*

### 2. Get the package

| Agent | What you get |
| :--- | :--- |
| Runs commands on your machine (Gemini CLI, Claude Code, ...) | `./nsi-package/` and `./nsi-package.zip`, already checked with `terraform validate` |
| Python sandbox (Gemini app, Gemini Enterprise) | `create_package.sh` - run `bash create_package.sh` on your laptop to create `nsi-package/` |
| Chat only | each file in its own code block - save them with the paths shown |

The package contains:

```
nsi-package/
├── producer/                 firewalls, load balancer, mirroring deployments (+ terraform.tfvars)
├── consumer/                 mirroring setup for your existing VPC networks (+ terraform.tfvars)
├── keys/                     SSH key + generated admin password for the firewalls (never commit)
├── deploy.sh / destroy.sh
├── verify-ngfw.sh            post-deploy check: firewall loopbacks = internal LB IPs, backends healthy
├── POST-DEPLOY-ATP-PLUS.md   ATP Plus / Frontier Virtual Patching checklist
└── answers.json              your answers (re-use them to regenerate the package)
```

### 3. Deploy

```bash
cd nsi-package
chmod +x deploy.sh destroy.sh
./deploy.sh plan      # terraform init + plan, no changes
./deploy.sh apply     # producer, then consumer (type "yes" at each prompt)
```

`deploy.sh` checks your gcloud login, enables the required APIs, creates the SSH key and the firewall admin password if needed, applies the producer, passes its deployment group to the consumer, and applies the consumer. `./deploy.sh producer` or `./deploy.sh consumer` applies one part only.

**Firewall configuration is automatic.** Before the firewalls are created, Terraform renders `producer/bootstrap_files/bootstrap.xml.tpl` and uploads it to the bootstrap bucket. Each firewall boots with:

* one **loopback per zone carrying that zone's internal load balancer forwarding-rule IP** (`.11`, `.12`, ... of the data subnet - the same addresses Terraform gives the forwarding rules), so the load balancer health checks are answered;
* a health-check zone and rule limited to Google's health-check ranges, and a `data` zone with an allow rule that uses the default threat profiles;
* a **logical-router** default route via the data subnet gateway (Advanced Routing, as enabled in `init-cfg.txt`);
* the `admin` user with your SSH key and a generated password (`keys/admin_password`).

The firewalls take about 10-15 minutes to boot. Then check that they are wired to the load balancer:

```bash
./verify-ngfw.sh          # loopbacks vs. forwarding rules (terraform + gcloud), bootstrap.xml in the bucket, backend health
./verify-ngfw.sh --ssh    # also runs read-only show commands on each firewall
```

To log in:

```bash
gcloud compute instances list --filter="name~panw-firewall" --project <producer-project>
ssh -i keys/panw_admin admin@<mgmt-ip>     # web UI: https://<mgmt-ip>, user admin, password in keys/admin_password
```

> [!NOTE]
> `bootstrap.xml` is applied at **first boot**. If you later change the data subnet, prefix or region, run `./deploy.sh producer` and replace the firewalls (`verify-ngfw.sh` prints the command). The template uses the Advanced Routing Engine (`logical-router`) and a config version derived from the image name; validate it once with a test boot before production.

Then follow `POST-DEPLOY-ATP-PLUS.md` to license and configure ATP Plus on the firewalls. To change a value later, edit `producer/terraform.tfvars` or `consumer/terraform.tfvars` and run `./deploy.sh apply` again.

### 4. Remove

```bash
./destroy.sh          # consumer first, then producer
```

Only resources created by the package are removed; your existing VPC networks and firewall policy are kept.

### Build without an agent

```bash
S=agent-skill/gcp-nsi-atp-plus-terraform
python3 $S/scripts/build_package.py --example > answers.json   # edit the values
python3 $S/scripts/build_package.py --answers answers.json --out ./nsi-package --zip
bash    $S/scripts/validate_package.sh ./nsi-package
```

BYOL authcodes never go in `answers.json` or the chat: export `NSI_BYOL_AUTHCODES="code1,code2"` before building, or add them to `producer/bootstrap_files/authcodes` after download.

<br>

## Limitations

* **Out-of-band (packet mirroring) only.** The firewalls inspect a copy of the traffic, so threats are detected and logged but not blocked. For in-line (packet intercept) inspection, contact your Palo Alto Networks account team for an assessment.
* **Project-level only.** No organization ID or organization-level roles are used.
* **POC firewall image.** The default is `vmseries-flex-bundle2-1114`. Frontier Virtual Patching needs PAN-OS 12.2.4+ and content 9157-10279+, so some FVP screens are missing on this image. Change `image_name` in `producer/terraform.tfvars` when a newer image is available.
* The agent never runs `terraform apply` or `destroy` unless you explicitly ask it to.
* Common errors and fixes: `agent-skill/gcp-nsi-atp-plus-terraform/references/troubleshooting.md`.
