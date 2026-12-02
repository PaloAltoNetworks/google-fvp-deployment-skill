# Terraform Deployment Guide for Frontier Virtual Patching with Network Security Integration

This guide shows how to deploy Palo Alto Networks Software Firewalls (VM-Series) in Google Cloud using the **out-of-band (packet mirroring)** model of [Network Security Integration](https://cloud.google.com/network-security-integration/docs/nsi-overview) (NSI), and how to enable **Advanced Threat Prevention Plus (ATP Plus)** with **Frontier Virtual Patching (FVP)** on the deployed NGFWs. NSI gives you visibility and security for your VPC network traffic without changing your network infrastructure. Frontier Virtual Patching extends the firewall's protections by proactively discovering unknown vulnerabilities and preemptively shielding them before official vendor patches are available.

| Model | Description | This guide |
| --------------- | ----------------------- | :---: |
| **Out-of-Band** | Uses packet mirroring to forward a **copy** of network traffic to the Software Firewalls for *out-of-band* inspection. Traffic is mirrored by packet mirroring rules within your global network firewall policy. Threats are detected and alerted on. | ✅ |
| **In-line** | Uses packet intercept to steer network traffic through the Software Firewalls for *in-line* inspection and blocking. | ❌ - requires a detailed assessment; please reach out to your **Palo Alto Networks account team**. |

All resources are **project-level** (producer project + consumer project) - **no organization ID is required**.

This guide is intended for network administrators, solution architects, and security professionals who are familiar with [Compute Engine](https://cloud.google.com/compute) and [Virtual Private Cloud (VPC) networking](https://cloud.google.com/vpc).

> [!TIP]
> **Build the Terraform with an AI agent.** The Terraform for this guide is delivered through the [`agent-skill/`](agent-skill/README.md) folder: an [Agent Skills](https://agentskills.io/specification) package (`gcp-nsi-atp-plus-terraform`) for the Gemini app, Gemini Enterprise, Gemini CLI, Claude Code, Codex and others. The agent interviews you step by step and, after you confirm, generates a validated Terraform package (producer + consumer for your existing VPCs + ATP Plus checklist) that you download and run on your laptop. See [Build and deploy](#build-and-deploy).


<br>

## Architecture

NSI follows a *producer-consumer* model, where the *consumer* consumes services provided by the *producer*. The *producer* contains the cloud infrastructure responsible for inspecting network traffic, while the *consumer* environment contains the cloud resources that require inspection.

The end-to-end architecture — the NSI producer/consumer firewalls on Google Cloud combined with Advanced Threat Prevention Plus (ATP Plus) and Frontier Virtual Patching (FVP) — is shown below:

<img src="images/atpp.png" width="100%">

The underlying NSI traffic-steering model between the consumer and producer is shown below:

<img src="images/diagram.png" width="100%">

### Frontier Virtual Patching

**Frontier Virtual Patching (FVP)** is the capability added by the **Advanced Threat Prevention Plus (ATP Plus)** subscription. It delivers cloud-based, *pre-disclosure* vulnerability protection: the firewall preemptively shields your workloads against vulnerabilities **weeks or months before** they are publicly disclosed or an official vendor patch exists. FVP complements the real-time, inline detection of Advanced Threat Prevention (ATP) — together they close the "dual exposure gap" between when a vulnerability becomes exploitable and when it is patched.

**How it works**

1. **Proactive discovery** — [NOVA](https://www.paloaltonetworks.com/blog/network-security/harnessing-ai-for-prevention-introducing-frontier-virtual-patching/) (the Network and Open-Source Vulnerability Analyzer, powered by Frontier AI) automatically discovers, validates, and reports previously unknown vulnerabilities across open-source and closed-source software before threat actors find them.
2. **Pre-disclosure intelligence** — the [Critical Defense Program (CDP)](https://www.paloaltonetworks.com/critical-defense-program) securely shares embargoed vulnerability intelligence from software vendors, enabling coordinated network-level "virtual patches" (also called *air cover*).
3. **Preemptive protections** — validated protections are published to the **Frontier Virtual Patching cloud service** and streamed to the firewall (typically within hours of discovery) using *Vaulted Protection* technology, so they are in place before public disclosure.
4. **Inline enforcement** — the NGFW applies these protections inline through a **Vulnerability Protection profile** (with the Frontier Virtual Patching settings enabled) that is attached to your security policy rules, blocking exploitation attempts in real time.

**How to achieve it**

To enable FVP on the deployed NGFWs:

1. Activate the **ATP Plus (ATP+)** subscription license on the firewall. Once active, a **Frontier Virtual Patching** tab becomes available in the Vulnerability Protection profile.
2. Ensure the firewall is running **PAN-OS 12.2.4 or later**.
3. Update the content release version to **9157-10279 or later**.
4. Verify that **Advanced Forwarding** is active on the firewall (enabled by default on PAN-OS 12.2.2 and later). See [Configure Advanced Forwarding Settings](https://docs.paloaltonetworks.com/advanced-threat-prevention/getting-started/configure-advanced-forwarding-settings).
5. Configure **Frontier Virtual Patching** within a Vulnerability Protection profile and apply that profile via a security policy rule.

> [!NOTE]
> With the **out-of-band (packet mirroring)** model used in this guide, the firewalls inspect a copy of the traffic, so FVP / ATP protections **detect and alert** (threat logs) rather than block. Blocking requires the in-line (packet intercept) model - please reach out to your Palo Alto Networks account team for a detailed assessment.

> [!TIP]
> For the full, screenshot-driven walkthrough of licensing, activation, and configuring the NGFW for ATP Plus / Frontier Virtual Patching, see [Configure the NGFW for ATP Plus (Frontier Virtual Patching)](#configure-the-ngfw-for-atp-plus-frontier-virtual-patching) later in this guide.

### Producer Components

The producer creates firewalls which serve as the backend service for an internal load balancer. For each zone requiring traffic inspection, the producer creates a forwarding rule, and links it to a *mirroring deployment* which is a zone-based resource. These are consolidated into a *mirroring deployment group*, which is then made accessible to the consumer.

| Component | Description |
| :---- | :---- |
| [Load Balancer](https://cloud.google.com/network-security-integration/docs/out-of-band/configure-producer-service#create-int-lb-pm) | An internal network load balancer that distributes traffic to the NGFWs. |
| [Deployments](https://cloud.google.com/network-security-integration/docs/out-of-band/deployments-overview) | A zonal resource that acts as a backend of the load balancer, providing network inspection on traffic from the consumer. |
| [Deployment Group](https://cloud.google.com/network-security-integration/docs/out-of-band/deployment-groups-overview) | A collection of mirroring deployments that are set up across multiple zones within the same project.  It represents the firewalls as a service that consumers reference. |
| [Instance Group](https://cloud.google.com/compute/docs/instance-groups) | A managed or unmanaged instance group that contains the firewalls which enable horizontal scaling. |


#### Zone Affinity Considerations

The internal load balancer now supports Google Cloud's [**zonal affinity**](https://cloud.google.com/load-balancing/docs/internal/zonal-affinity) feature on its regional backend service, which lets you keep inspection traffic within the consumer's source zone (and control how it spills over to other zones). This Terraform plan creates **one forwarding rule per zone** in the region and links each to its own zonal mirroring **deployment**, so that every zone has a dedicated, zone-local inspection path. All zonal deployments are aggregated into a single global **deployment group**.

Zonal affinity is configured on the backend service through the following producer variables:

| Variable | Description | Default |
| :---- | :---- | :---- |
| `zonal_affinity_spillover` | Zonal affinity mode. One of `ZONAL_AFFINITY_DISABLED`, `ZONAL_AFFINITY_STAY_WITHIN_ZONE`, or `ZONAL_AFFINITY_SPILL_CROSS_ZONE`. | `ZONAL_AFFINITY_SPILL_CROSS_ZONE` |
| `zonal_affinity_spillover_ratio` | Threshold (`0.0`–`1.0`) for keeping traffic in the client's zone. Only applies when `zonal_affinity_spillover = ZONAL_AFFINITY_SPILL_CROSS_ZONE`. When the proportion of healthy, eligible backends in the client's zone drops below this value, new connections spill over to other zones. | `0.8` |

The supported modes map to the following deployment behaviors:

* **`ZONAL_AFFINITY_STAY_WITHIN_ZONE`** (zone-based): Traffic is always inspected by a firewall in the same zone as the consumer's source zone and never spills over to other zones.
* **`ZONAL_AFFINITY_SPILL_CROSS_ZONE`** (zone-based with spillover): Traffic is kept local while enough healthy backends exist in the zone; once the healthy-backend proportion falls below `zonal_affinity_spillover_ratio`, new connections spill over to firewalls in other zones within the region.
* **`ZONAL_AFFINITY_DISABLED`** (cross-zone): Traffic may be inspected by any firewall within the same region as the traffic's source (the previous behavior).

This deployment uses a **cross-zone architecture with zonal affinity enabled**, which is the recommended option and the default configured by this Terraform plan (<code>ZONAL_AFFINITY_SPILL_CROSS_ZONE</code>). Traffic is inspected by a firewall in the consumer's own zone whenever healthy backends are available there, and automatically spills over to firewalls in other zones within the region when they are not — combining the low latency of zone-local inspection with the resilience of a regional firewall fleet.

<table>
  <tr>
    <!-- Title cell with left alignment -->
    <th colspan="2" align="left">Cross-Zone Deployment (zonal affinity enabled) &mdash; recommended</th>
  </tr>
  <tr>
    <td width="35%"><img src="images/diagram_region.png" width="100%"></td>
    <td width="65%">
      <ol>
        <li>Deploy the firewalls to a regional instance group that spans every zone in the region.</li>
        <li>Add the instance group to a backend service and enable <b>zonal affinity</b> (<code>zonal_affinity_spillover = ZONAL_AFFINITY_SPILL_CROSS_ZONE</code>), so traffic stays zone-local but can spill cross-zone when needed.</li>
        <li>Create a forwarding rule per zone targeting the backend service.</li>
        <li>Link each forwarding rule to a mirroring deployment that matches the zone you are inspecting.</li>
        <li>Aggregate all zonal deployments into a single deployment group.</li>
      </ol>
      <i>Terraform performs steps 3-5 automatically for every zone in <code>var.region</code>.</i>
    </td>
  </tr>
</table>

> [!NOTE]
> A forwarding rule is created for every zone in the region, each consuming one IP from `subnet_cidr_data` starting at host offset `.11`. The default `/28` dataplane subnet supports standard 3-4 zone regions; widen `subnet_cidr_data` if your region has more zones.

<br>

### Consumer Components

The consumer works with your **existing** VPC networks - it does not create networks, VMs or clusters. It creates a *mirroring endpoint group* corresponding to the producer's *mirroring deployment group*, and associates the endpoint group with each existing VPC network requiring inspection.

Finally, the consumer adds *packet mirroring rules* to a global network firewall policy (a new one associated with each network, or an existing one you name). The rules reference a project-level *security profile group* containing a `CUSTOM_MIRRORING` security profile; traffic matching these rules is mirrored to the producer for inspection.

| Component | Description |
| :---- | :---- |
| [Mirroring Endpoint Group](https://cloud.google.com/network-security-integration/docs/out-of-band/endpoint-groups-overview) | A project-level resource that directly corresponds to a producer's mirroring deployment group. It can be associated with multiple VPC networks. |
| [Endpoint Group Association](https://cloud.google.com/network-security-integration/docs/out-of-band/configure-mirroring-endpoint-group-associations) | Associates the endpoint group with each existing consumer VPC. |
| [Packet Mirroring Rules](https://cloud.google.com/network-security-integration/docs/out-of-band/firewall-policies-overview) | Exist within a global network firewall policy and select the traffic to mirror. They are evaluated separately from firewall rules. |
| [Security Profiles](https://cloud.google.com/network-security-integration/docs/out-of-band/configure-custom-security-profiles) | A project-level `CUSTOM_MIRRORING` profile (inside a security profile group) referenced by the mirroring rules. |

<br>

### Traffic Flow Example

The global network firewall policy associated with each consumer VPC contains two packet mirroring rules that reference the security profile group. Matching traffic is copied, GENEVE-encapsulated, and sent to the producer for inspection, while the original traffic continues to its destination unchanged. Priorities and ranges are configurable via `rule_priority_*` and `inspect_*_ranges`.

<table>
  <tr>
    <th colspan="5" align="center">Packet Mirroring Rules (global network firewall policy)</th>
  </tr>
    <tr>
        <th>PRIORITY</th>
        <th>DIRECTION</th>
        <th>SOURCE</th>
        <th>DESTINATION</th>
        <th>ACTION</th>
    </tr>
    <tr>
        <td><code>10</code></td>
        <td><code>Ingress</code></td>
        <td><code>0.0.0.0/0</code></td>
        <td><code>any</code></td>
        <td><code>mirror</code></td>
    </tr>
    <tr>
        <td><code>11</code></td>
        <td><code>Egress</code></td>
        <td><code>any</code></td>
        <td><code>0.0.0.0/0</code></td>
        <td><code>mirror</code></td>
    </tr>
</table>

1. A workload in a consumer VPC sends traffic. The packet is evaluated against the packet mirroring rules of the policy associated with its VPC.
2. On a `mirror` match, a **copy** of the packet is GENEVE-encapsulated through the `mirroring endpoint group association` to the producer; the original packet is delivered normally.
3. In the producer, the `mirroring deployment group` sends the copy to the `mirroring deployment` in the same zone as the workload (zonal affinity).
4. The internal load balancer (mirroring collector) forwards the copy to a firewall, which inspects it with ATP Plus / FVP and logs any threats. Out-of-band inspection **detects and alerts**; it does not block the original traffic.

> [!IMPORTANT]
> The firewalls' `init-cfg.txt` includes `plugin-op-commands=geneve-inspect:enable`, which lets them process the GENEVE-encapsulated traffic delivered by NSI. Do not remove it.

---

<br>

## Requirements

1. A **producer** Google Cloud project and the **consumer** project(s) that host your existing VPC networks (they can be the same project). No organization ID or organization-level permissions are needed.
2. A laptop (macOS, Linux or Windows WSL2) with [Terraform](https://developer.hashicorp.com/terraform/install) `> 1.5, < 2.0`, the [Google Cloud CLI](https://cloud.google.com/sdk/docs/install), and `bash`. Log in with `gcloud auth login` and `gcloud auth application-default login`.
3. The following **project-level** IAM roles for the deploying user:

    | Scope | Roles |
    | :---- | :---- |
    | Producer project | `compute.admin`, `iam.serviceAccountAdmin`, `iam.serviceAccountUser`, `resourcemanager.projectIamAdmin`, `storage.admin`, `monitoring.editor`, `networksecurity.mirroringDeploymentAdmin`, `serviceusage.serviceUsageAdmin` |
    | Consumer project | `compute.securityAdmin`, `compute.networkAdmin`, `networksecurity.mirroringEndpointAdmin`, `networksecurity.securityProfileAdmin` |
    | Cross-project (if different projects) | `networksecurity.mirroringDeploymentUser` on the producer project |

<br>

## Build and deploy

1. **Install the skill** in your agent - see [`agent-skill/README.md`](agent-skill/README.md) (Gemini app / Gemini Enterprise: upload the zip created by `agent-skill/gcp-nsi-atp-plus-terraform/scripts/package_skill.sh`; Gemini CLI / Claude Code / Codex: copy the folder to the agent's skills directory).
2. **Start the interview**, e.g. *"Use the gcp-nsi-atp-plus-terraform skill. I want to deploy Palo Alto VM-Series with Google Cloud NSI and ATP Plus."* Answer the questions for each stage (Scope, Producer, Consumer, ATP Plus) and confirm the summary.
3. **Download the package** the agent generates (or run its `create_package.sh`) and deploy from your laptop:

    ```bash
    cd nsi-package
    ./deploy.sh plan      # terraform init + plan, no changes
    ./deploy.sh apply     # producer, then consumer (type "yes" at each prompt)
    ```

4. Follow **Configure the NGFW for ATP Plus** below (also included in the package as `POST-DEPLOY-ATP-PLUS.md`).

To build without an agent, see *Build without an agent* in [`agent-skill/README.md`](agent-skill/README.md).

<br>

# Configure the NGFW for ATP Plus (Frontier Virtual Patching)

Advanced Threat Prevention Plus (ATP Plus) adds **Frontier Virtual Patching (FVP)** to the firewall by enabling the **Advanced Forwarding** mode. Frontier Virtual Patching proactively discovers previously unknown vulnerabilities and preemptively protects them from exploitation before official vendor patches are available, extending the firewall's inline Advanced Threat Prevention protections. The following steps show how to license and configure a Software NGFW (VM-Series) so it works with ATP Plus. These steps are performed directly on the firewall (PAN-OS) and the Customer Support Portal / SCM — they are independent of the Terraform deployment above.

> [!NOTE]
> The current POC firewall image (`vmseries-flex-bundle2-1114` by default) is older than PAN-OS 12.2.4, so some FVP screens and commands below will not be present yet. Run the steps anyway to validate licensing and the ATP workflow, and re-check the FVP items after upgrading the image.

> [!NOTE]
> ATP Plus includes Advanced Threat Prevention (ATP) capabilities in addition to FVP. On a deployment profile, only **one** of "Advanced Threat Prevention" or "Advanced Threat Prevention Plus" can be selected at a time. FVP/Advanced Forwarding settings require **PAN-OS 12.2.4 or later**.

<br>

## 1. Acquire the ATP Plus Subscription

* On a **VM-Series firewall**, [edit the deployment profile](https://docs.paloaltonetworks.com/vm-series/10-1/vm-series-deployment/license-the-vm-series-firewall/software-ngfw/manage-a-deployment-profile) and select **"Advanced Threat Prevention Plus"**. Make sure you **uncheck "Advanced Threat Prevention"**, because only one can be selected. ATP Plus includes ATP as well, along with the FVP capability. See the example below:

<img src="images/atp_deployment_profile.png" width="100%">

<br>

## 2. Activate the ATP Plus Subscription License

* For new devices, [install the device certificate](https://docs.paloaltonetworks.com/ngfw/administration/certificate-management/certificate-deployment/install-device-certificate).
* Activate the ATP Plus subscription license by following this [Tech Doc](https://docs.paloaltonetworks.com/ngfw/getting-started/ngfw-compatible-subscriptions/activate-subscription-licenses).

<img src="images/atp_activate_license.png" width="100%">

* Now onboard this firewall on your SCM tenant.

<br>

## 3. Review the Change in Content Cloud Settings

On the PAN-OS UI, navigate to **DEVICE > Setup > Content-ID** and locate **"Content Cloud Settings"**.

**Pre-12.2.4** — Advanced Threat Prevention (ATP) default settings:

<img src="images/atp_content_cloud_pre1224.png" width="100%">

**12.2.4 and above** — ATP Plus default settings. Notice **"Enable Advanced Forwarding"**:

<img src="images/atp_content_cloud_1224.png" width="100%">

> [!NOTE]
> To learn more about these settings, click "?" at the top right to review the in-product help.

<br>

## 4. Verify the Changes in the Firewall CLI

**Pre-12.2.4** (ATP) — the WildFire upload (`WifUpload`) security client is connected to the cloud and in a ready state:

<img src="images/atp_cli_wifupload_atp.png" width="100%">

**12.2.4** (ATP Plus) — the `WifUpload` security client is disconnected and disabled due to Advanced Forwarding mode:

<img src="images/atp_cli_wifupload_atpplus.png" width="100%">

New FVP-related commands to check the cloud connection status and FVP configuration:

```
admin@PA-VM> show paed
  > cfg-sync-status    Show recent config sync status
  > cloud-status       Show discovery cloud connection status
  > conn-health        Show recent conn health status
  > device-info        Show device info used in discovery
  > discovery-status   Show recent discovery status
  > fqdns              Show current FQDNs
  > jobs               Show paed job history

admin@PA-VM# show deviceconfig setting pae-discovery
```

<br>

## 5. Allow all FVP FQDNs (Optional)

Only for existing ATP configurations in some production deployments — since the FVP FQDNs are different from the ATP FQDNs, ensure that all FQDNs used in the FVP configuration settings shown above are allowed by your existing security policies.

For a more detailed explanation, refer to [Enable Advanced Forwarding](https://docs.paloaltonetworks.com/advanced-threat-prevention/getting-started/configure-advanced-forwarding-settings).

<br>

## 6. Follow the FVP Configuration Steps

For a standalone firewall, the configuration screenshots are given below:

<img src="images/atp_fvp_config_1.png" width="100%">

<img src="images/atp_fvp_config_2.png" width="100%">

<img src="images/atp_fvp_config_3.png" width="100%">

<img src="images/atp_fvp_config_4.png" width="100%">

<br>

## 7. View Threat Events

For a standalone firewall, the equivalent screenshots are given below:

<img src="images/atp_threat_events_1.png" width="100%">

<img src="images/atp_threat_events_2.png" width="100%">

<br>

## 8. Fetch the Cloud Report via Threat Vault API

If you are using the firewall UI, the Cloud Report can be fetched from the Threat Vault API as shown below.

Required information:

* **Threat Vault API Key** (from your support portal account)
* **Cloud Report ID** (from the Threat Log)

<img src="images/atp_cloud_report_api.png" width="100%">

Where can I get the "Threat Vault API Key"?

<img src="images/atp_threat_vault_api_key.png" width="100%">

<br>



# (Optional) Deletion

From the package directory on your laptop:

```bash
./destroy.sh          # consumer first, then producer
```

Only the resources created by the package are removed; your existing VPC networks (and an existing firewall policy, if you used one) are kept.
