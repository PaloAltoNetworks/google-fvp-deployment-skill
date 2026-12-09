# Agent skill: `gcp-nsi-atp-plus-terraform`

An [Agent Skills](https://agentskills.io/specification) package for Gemini CLI, the Gemini app, Gemini Enterprise, Claude Code, Codex and other agents. The agent interviews you step by step and, after you confirm the summary, generates a Terraform package that you download and run on your laptop. The package deploys Palo Alto Networks VM-Series firewalls with Google Cloud Network Security Integration - **out-of-band packet mirroring** or **in-line packet intercept**, optionally with **SSL Forward Proxy decryption** (Terraform-generated CA for a POC / POV, or customer-managed certificates) - and ATP Plus.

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
    | Producer project | `compute.admin`, `iam.serviceAccountAdmin`, `iam.serviceAccountUser`, `resourcemanager.projectIamAdmin`, `storage.admin`, `monitoring.editor`, `networksecurity.mirroringDeploymentAdmin` (in-line: `networksecurity.interceptDeploymentAdmin`), `serviceusage.serviceUsageAdmin` |
    | Consumer project | `compute.securityAdmin`, `compute.networkAdmin`, `networksecurity.mirroringEndpointAdmin` (in-line: `networksecurity.interceptEndpointAdmin`), `networksecurity.securityProfileAdmin` |
    | Cross-project (only if the projects differ) | `networksecurity.mirroringDeploymentUser` (in-line: `networksecurity.interceptDeploymentUser`) on the producer project |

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
| 1. Scope | producer + consumer, producer only, or consumer only; same or separate projects; inspection mode: **mirroring** (copy, detect only) or **in-line** (through the firewalls, can block and decrypt) |
| 2. Producer | project ID, region, name prefix, management source IPs, firewall image, licence type, machine type, min/max firewalls, subnets, zonal affinity |
| 2b. SSL decryption (in-line only) | SSL Forward Proxy on/off, certificate source (`local` = Terraform-generated, POC / POV - default; `manual` = customer-managed, see [choosing the forward-trust certificate](#ssl-decryption-choosing-the-forward-trust-certificate)), certificate validity, CA name |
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
├── producer/                 firewalls, load balancer, mirroring or intercept deployments,
│                             decryption.tf (decryption CAs, in-line)  (+ terraform.tfvars)
├── consumer/                 mirroring or intercept setup for your existing VPC networks (+ terraform.tfvars)
├── keys/                     SSH key, admin password, decryption root CA (never commit)
├── deploy.sh / destroy.sh
├── verify-ngfw.sh            post-deploy check: firewall loopbacks = internal LB IPs, backends healthy, on-box status
├── configure-ngfw.sh         firewall API: decryption certificates, content update schedule, latest content
├── POST-DEPLOY-ATP-PLUS.md   ATP Plus / Frontier Virtual Patching checklist
├── INSTALL-ROOT-CA.md        SSL decryption only: trust the root CA on Linux workloads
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
* the `admin` user with your SSH key and a generated password (`keys/admin_password`);
* automatic content updates: threats every 30 minutes, antivirus hourly, WildFire every minute (download and install).

Certificates and private keys are **not** part of `bootstrap.xml`: PAN-OS would keep the keys unencrypted and reject every commit. `configure-ngfw.sh` imports them over the firewall API instead (next step).

> [!IMPORTANT]
> **SSL decryption (`cert_source = local`):** after `./deploy.sh apply`, install `keys/ngfw-decrypt-root-ca.pem` (the decryption root CA) in the trust store of every inspected workload (OS, browsers, language runtimes, container images). Otherwise decrypted HTTPS fails with certificate errors. Keep `producer/terraform.tfstate` private: it contains the forward-trust private key and the root private key. A destroy + redeploy creates a new root CA. Step by step: [Install the decryption root CA on a Linux host](#install-the-decryption-root-ca-on-a-linux-host). The Terraform-generated CA is for a POC / POV only - for production see [SSL decryption: choosing the forward-trust certificate](#ssl-decryption-choosing-the-forward-trust-certificate).

The firewalls take about 10-15 minutes to boot. Then check them and finish the configuration:

```bash
./verify-ngfw.sh --configure --wait   # waits for the firewalls, runs every check, then ./configure-ngfw.sh all
./verify-ngfw.sh                      # read-only: LB IPs vs. loopbacks, bucket, mode, backend health, on-box status
./verify-ngfw.sh --ssh                # also runs read-only show commands on each firewall
```

`--configure` only changes the firewalls if every check passes. It then runs `configure-ngfw.sh all` on each firewall:

| Step | What it does |
| :-- | :-- |
| pre-checks | API login, chassis ready, mode normal, no job running, last commit OK |
| `certs` (in-line + SSL decryption) | imports the root CA (certificate only) and the forward-trust / forward-untrust CAs with their keys over the XML API, sets `ssl-decrypt` and the decryption rule (**enabled**; add `--disable-decryption` to keep it off), commits |
| `schedule` | content update schedule (already in `bootstrap.xml`; re-applied if missing) |
| `content` | downloads and installs the latest threat/app content, then antivirus (PAN-OS offers it only once threat content is active - the script waits and re-checks for up to 10 minutes), then WildFire; fails if a licensed package is still not installed; reports the Frontier Virtual Patching content minimum |

Each step can also run on its own: `./configure-ngfw.sh status | certs | schedule | content [--firewall <name|ip>]`. The admin password comes from `keys/admin_password` (or `FW_PASSWORD`). Run `./configure-ngfw.sh certs` again after the autoscaler adds a firewall.

To log in:

```bash
gcloud compute instances list --filter="name~panw-firewall" --project <producer-project>
ssh -i keys/panw_admin admin@<mgmt-ip>     # web UI: https://<mgmt-ip>, user admin, password in keys/admin_password
```

#### SSL decryption: choosing the forward-trust certificate

SSL Forward Proxy needs a **Forward Trust** CA, which the firewall uses to re-sign every decrypted site, and a **Forward Untrust** CA, which re-signs sites whose own certificate is not trusted. Workloads must trust the CA chain behind the Forward Trust certificate. Choose where it comes from with `decryption.cert_source` in `answers.json` (`decrypt_cert_source` in `producer/terraform.tfvars`):

| Option | `cert_source` | Set up | Private key lives in | Autoscaled firewalls | Use for |
| :-- | :-- | :-- | :-- | :-- | :-- |
| **1. Terraform-generated CA** | `local` (default) | Automated: Terraform creates the CAs, `configure-ngfw.sh certs` imports them | `producer/terraform.tfstate` and the firewalls | Same CA on every firewall; re-run `./configure-ngfw.sh certs` after scale-out | **POC / POV only - used by this package** |
| **2. PAN-OS self-signed CA** | `manual` | Manual, generated on each firewall | Only on the firewall | Each firewall gets its own CA, unless you export it once and import it on the others | POC / POV, single-firewall labs |
| **3. Customer enterprise PKI** | `manual` | Customer: CSR on the firewall, signed by the enterprise CA as a subordinate CA | Only on the firewall | Every subordinate chains to the same enterprise root, or Panorama / SCM pushes one | **Production (best practice)** |

> [!IMPORTANT]
> Options 1 and 2 are for a **POC / POV only**. For production, use option 3 and manage the certificates centrally with Panorama or Strata Cloud Manager. (Hardware security modules are not available for VM-Series.)

**Option 1 - Terraform-generated CA (`local`, default).** Terraform's `tls` provider creates a root CA (RSA 4096), a forward-trust CA signed by it, and a self-signed forward-untrust CA. `./verify-ngfw.sh --configure` (or `./configure-ngfw.sh certs`) imports them into every firewall over the XML API, sets them as Forward Trust / Forward Untrust, and creates the decryption rule. Limits:

* the root and forward-trust **private keys are in `producer/terraform.tfstate`** on your laptop - anyone with the file can mint certificates your workloads trust;
* the root CA is **new on every destroy + redeploy**, so workloads must trust it again;
* the forward-trust certificate has no explicit `pathlen:0`; the root's `pathlen:1` still stops further CAs in clients that enforce it (OpenSSL, Go);
* workloads must install `keys/ngfw-decrypt-root-ca.pem` - see [Install the decryption root CA on a Linux host](#install-the-decryption-root-ca-on-a-linux-host).

**Option 2 - PAN-OS self-signed CA (`manual`).** On each firewall (web UI):

1. *Device > Certificate Management > Certificates > Generate*: name `ngfw-forward-trust`, any common name, tick **Certificate Authority**, Generate.
2. Generate a second CA, `ngfw-forward-untrust`, the same way.
3. Open `ngfw-forward-trust` and tick **Forward Trust Certificate**; open `ngfw-forward-untrust` and tick **Forward Untrust Certificate**. Commit.
4. Select `ngfw-forward-trust` > **Export Certificate** (PEM, *without* the private key) and install that file on the workloads, as in the Linux guide below.
5. Run `./configure-ngfw.sh certs`: it checks the two certificates and creates the decryption rule.

The key never leaves the firewall, but every firewall has a different CA. With several or autoscaled firewalls, generate the CAs once, export them **with** the key, and import them on the others, or push them from Panorama / SCM.

**Option 3 - Customer enterprise PKI (`manual`, production best practice).**

1. On the firewall: *Device > Certificate Management > Certificates > Generate*, **Signed By: External Authority (CSR)**, tick **Certificate Authority**. Export the CSR.
2. The customer's PKI team signs it as a **subordinate CA** (`CA:TRUE`, `pathlen:0`, key usage *keyCertSign*), following their policy for validity and revocation.
3. Import the signed certificate on the firewall (it pairs with the pending CSR key) and tick **Forward Trust Certificate**.
4. Create a separate self-signed CA (as in option 2) and tick **Forward Untrust Certificate**. Never sign this one with the enterprise CA.
5. Run `./configure-ngfw.sh certs` to create the decryption rule.

Workloads that already trust the enterprise root need nothing installed, and the private key never leaves the firewall.

**Panorama / Strata Cloud Manager.** In production, put the certificates, the SSL decryption settings, the decryption profile and the decryption rules in a Panorama template / device group or an SCM folder and push them. Firewalls the autoscaler adds then get the configuration automatically, and nobody has to re-run `configure-ngfw.sh certs`. See the Palo Alto Networks documentation for [Panorama](https://docs.paloaltonetworks.com/panorama) and [Strata Cloud Manager](https://docs.paloaltonetworks.com/strata-cloud-manager).

**Best practice for every option:**

* **Forward Untrust:** a separate CA that workloads must **not** trust, so users see a warning instead of a silently re-signed bad site.
* **Decryption exclusions:** certificate-pinned applications, and categories such as financial services and health, where privacy or regulation requires them.
* **Decryption profile:** block sessions with expired or untrusted server certificates, and block unsupported or weak protocol versions.
* **Validity:** short-lived forward-trust certificates, with renewal planned before they expire (`./verify-ngfw.sh` warns 30 days ahead for option 1).
* **Secrets:** never commit `terraform.tfstate` or `keys/`.
* **Production:** move from option 1 or 2 to option 3, managed with Panorama or SCM.

#### Install the decryption root CA on a Linux host

Only for in-line inspection with SSL decryption. The firewall re-signs every decrypted HTTPS site with its forward-trust CA, which chains to `keys/ngfw-decrypt-root-ca.pem`. Every inspected workload must trust that root. The file holds only the public certificate, so it is safe to copy. The package's `INSTALL-ROOT-CA.md` has the full guide, including Java, browsers, Alpine images and troubleshooting.

**1. Check the certificate (laptop).** Note the fingerprint.

```bash
cd nsi-package
openssl x509 -in keys/ngfw-decrypt-root-ca.pem -noout -subject -enddate -fingerprint -sha256
```

**2. Copy it to the host (laptop).**

```bash
gcloud compute scp keys/ngfw-decrypt-root-ca.pem <vm-name>:/tmp/ \
  --zone <zone> --project <consumer-project>        # no public IP: add --tunnel-through-iap
```

**3. Add it to the OS trust store (host).**

```bash
# Debian / Ubuntu - the file name MUST end in .crt
sudo cp /tmp/ngfw-decrypt-root-ca.pem /usr/local/share/ca-certificates/ngfw-decrypt-root-ca.crt
sudo update-ca-certificates                          # expect "1 added"

# RHEL / Rocky / Alma / CentOS Stream / Fedora
sudo cp /tmp/ngfw-decrypt-root-ca.pem /etc/pki/ca-trust/source/anchors/
sudo update-ca-trust

# SUSE / SLES
sudo cp /tmp/ngfw-decrypt-root-ca.pem /etc/pki/trust/anchors/
sudo update-ca-certificates
```

**4. Test (host).**

```bash
openssl x509 -in /tmp/ngfw-decrypt-root-ca.pem -noout -fingerprint -sha256   # same as step 1
curl -sSI https://www.google.com | head -1                                  # HTTP/2 200, no certificate error
echo | openssl s_client -connect www.google.com:443 -servername www.google.com 2>/dev/null \
  | openssl x509 -noout -issuer
# issuer=... CN = NGFW Forward Trust CA  -> decrypted by the firewall and trusted
# issuer=the site's public CA            -> not decrypted: check the consumer rules and Monitor > Logs > Decryption
```

**5. Runtimes with their own trust store.** Restart long-running services afterwards.

| Client | What to do |
| :-- | :-- |
| curl, wget, git, Go, apt / dnf | covered by step 3 |
| Python `requests` / `pip` | `export REQUESTS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt` (RHEL: `/etc/pki/tls/certs/ca-bundle.crt`) |
| Node.js | `export NODE_EXTRA_CA_CERTS=/usr/local/share/ca-certificates/ngfw-decrypt-root-ca.crt` |
| Java (own `cacerts`) | `sudo keytool -importcert -cacerts -alias ngfw-decrypt-root -file /tmp/ngfw-decrypt-root-ca.pem -storepass changeit -noprompt` |
| Container images | `COPY` the file to `/usr/local/share/ca-certificates/ngfw-decrypt-root-ca.crt`, `RUN update-ca-certificates`, rebuild |

For many hosts, use a startup script, configuration management or your golden image. **After a destroy + redeploy** the root is new: remove the old file (Debian/Ubuntu: `sudo rm /usr/local/share/ca-certificates/ngfw-decrypt-root-ca.crt && sudo update-ca-certificates --fresh`; RHEL: `sudo rm /etc/pki/ca-trust/source/anchors/ngfw-decrypt-root-ca.pem && sudo update-ca-trust`) and install the new one. Do the same at the end of the POC.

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

* **Two inspection modes.** `mirroring` (default) inspects a copy: threats are detected and logged but not blocked, and SSL decryption is not possible. `inline` (packet intercept) sends traffic through the firewalls: they can block and decrypt, but inspected traffic depends on healthy firewalls and the NSI rules are evaluated together with your existing firewall-policy rules. Test in-line in a non-production network first.
* **SSL decryption (in-line only).** The default Terraform-generated CA (`cert_source = local`) is for a POC / POV only: its private keys are in the local Terraform state and its root must be installed on every inspected workload (the package outputs it but does not install it). Production should use the customer enterprise PKI with Panorama / Strata Cloud Manager - see [SSL decryption: choosing the forward-trust certificate](#ssl-decryption-choosing-the-forward-trust-certificate). The certificates are imported into each firewall over the API by `configure-ngfw.sh` (run it again for firewalls the autoscaler adds later); renewal means re-applying and running `./configure-ngfw.sh certs`.
* **Project-level only.** No organization ID or organization-level roles are used.
* **POC firewall image.** The default is `vmseries-flex-bundle2-1223` (PAN-OS 12.2; `bootstrap.xml` is rendered with config version `12.2.0`). Frontier Virtual Patching needs PAN-OS 12.2.4+ and content 9157-10279+ - check the image's exact release with `show system info` and upgrade if it is older. Change `image_name` in `producer/terraform.tfvars` to use another image.
* The agent never runs `terraform apply` or `destroy` unless you explicitly ask it to.
* Common errors and fixes: `agent-skill/gcp-nsi-atp-plus-terraform/references/troubleshooting.md`.
