# Post-deploy: configure ATP Plus / Frontier Virtual Patching (FVP)

Advanced Threat Prevention Plus (**ATP Plus**) adds **Frontier Virtual Patching (FVP)** to
the firewall through **Advanced Forwarding** mode. FVP pre-emptively shields workloads
against vulnerabilities before public disclosure / vendor patches (NOVA discovery + the
Critical Defense Program), and enforces the protections inline through a **Vulnerability
Protection profile**. These steps run on the firewall (PAN-OS), the Customer Support Portal
(CSP) and Strata Cloud Manager (SCM) - they are independent of Terraform.

> **POC note.** FVP needs **PAN-OS 12.2.4 or later** and content **9157-10279 or later**.
> The POC image may be older, so some screens/commands below (Advanced Forwarding,
> the Frontier Virtual Patching tab, `show paed`) will not appear yet. Run every step anyway
> to validate licensing, onboarding and the ATP workflow; re-check the FVP-specific items
> after upgrading the image.

Each step links to the Palo Alto Networks documentation for the exact screens.

## Checklist

- [ ] **1. Acquire the ATP Plus subscription** - in the CSP, edit the VM-Series
      [deployment profile](https://docs.paloaltonetworks.com/vm-series/10-1/vm-series-deployment/license-the-vm-series-firewall/software-ngfw/manage-a-deployment-profile)
      and select **Advanced Threat Prevention Plus**. **Uncheck "Advanced Threat Prevention"** -
      only one of the two can be selected (ATP Plus includes ATP).
- [ ] **2. Activate the license** -
      [install the device certificate](https://docs.paloaltonetworks.com/ngfw/administration/certificate-management/certificate-deployment/install-device-certificate)
      (new devices), then
      [activate subscription licenses](https://docs.paloaltonetworks.com/ngfw/getting-started/ngfw-compatible-subscriptions/activate-subscription-licenses)
      (*Device > Licenses > Retrieve license keys from license server*). Onboard the firewall
      to your **SCM tenant**.
- [ ] **3. Review Content Cloud settings** - *Device > Setup > Content-ID > Content Cloud
      Settings*. On 12.2.4+ you will see **Enable Advanced Forwarding** (default on from
      12.2.2). Pre-12.2.4 shows the classic ATP settings.
- [ ] **4. Verify on the CLI**
      ```
      admin@PA-VM> show ctd-agent status security-client     # WifUpload client: ready (ATP) / disabled (ATP Plus, Advanced Forwarding)
      admin@PA-VM> show paed cfg-sync-status
      admin@PA-VM> show paed cloud-status                    # FVP discovery cloud connection
      admin@PA-VM> show paed device-info
      admin@PA-VM> show paed jobs
      admin@PA-VM> show paed conn-health
      admin@PA-VM> show paed discovery-status
      admin@PA-VM> show paed fqdns
      admin@PA-VM# show deviceconfig setting pae-discovery
      ```
- [ ] **5. Allow the FVP FQDNs (optional)** - only if existing security policies restrict the
      firewall's own outbound traffic: the FVP FQDNs differ from the ATP FQDNs. See
      [Configure Advanced Forwarding Settings](https://docs.paloaltonetworks.com/advanced-threat-prevention/getting-started/configure-advanced-forwarding-settings).
- [ ] **6. Update content** - `./configure-ngfw.sh content` downloads and installs the latest
      Applications and Threats, then antivirus, then WildFire on every firewall and reports
      whether **9157-10279 or later** is installed (`./verify-ngfw.sh --configure` runs it
      too). `bootstrap.xml` also schedules automatic updates (threats every 30 min, antivirus
      hourly, WildFire every minute). Manual alternative: *Device > Dynamic Updates*.
- [ ] **7. Configure FVP** - *Objects > Security Profiles > Vulnerability Protection*: create
      or clone a profile, open the **Frontier Virtual Patching** tab and enable it. Attach
      the profile (or a profile group) to the security policy rule(s) that match the
      inspected traffic, then **Commit**.
- [ ] **8. NSI-specific policy** - the firewall receives GENEVE-encapsulated traffic on the
      dataplane interface (`geneve-inspect` must stay enabled in `init-cfg.txt`); make sure
      the security rule(s) covering the `data` zone (`data-allow` from `bootstrap.xml`)
      reference the Vulnerability Protection profile.
      * **Mirroring:** the firewall inspects a **copy** - it **detects and alerts** only.
      * **In-line:** the firewall can **block**. FVP and other threat profiles see inside
        HTTPS only when **SSL Forward Proxy** is enabled (`decryption.ssl_forward_proxy`)
        and the workloads trust the decryption root CA (`keys/ngfw-decrypt-root-ca.pem`). Check
        decrypted sessions in *Monitor > Logs > Decryption*.
- [ ] **9. View threat events** - *Monitor > Logs > Threat* (filter on the FVP threat
      category / cloud report ID).
- [ ] **10. Fetch the cloud report via Threat Vault API** - needs a **Threat Vault API key**
      (Customer Support Portal > Assets > API Key Management) and the **Cloud Report ID**
      from the threat log. Call the Threat Vault API report endpoint documented at
      https://pan.dev/threat-vault/api/ with the header `X-API-KEY: <your key>`.

## Verify traffic is being inspected

From a VM in one of the consumer networks, generate some traffic (for example
`curl -I https://www.google.com`) and confirm the sessions appear in the firewall
*Monitor > Logs > Traffic* log. Because traffic is mirrored, the workloads keep working even
if no firewall is healthy - but then nothing is inspected, so check the backend health.
