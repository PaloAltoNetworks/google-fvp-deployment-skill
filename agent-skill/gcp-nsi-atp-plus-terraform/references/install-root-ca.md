# Install the decryption root CA on a Linux host

Only needed for **in-line inspection with SSL decryption** (`decryption.ssl_forward_proxy`).
Do this on every workload whose traffic the firewalls decrypt. The firewall re-signs each
HTTPS site with its **forward-trust CA**, which chains to this root. A host that does not
trust the root shows certificate errors for every decrypted site.

`./deploy.sh apply` writes the root to `keys/ngfw-decrypt-root-ca.pem`. If it is missing,
export it again:

```bash
terraform -chdir=producer output -json decryption \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["root_ca_pem"].strip())' \
  > keys/ngfw-decrypt-root-ca.pem
```

The file contains only the **public certificate** (no private key), so it is safe to copy.

## Step 1 - check the certificate (laptop)

```bash
cd nsi-package
openssl x509 -in keys/ngfw-decrypt-root-ca.pem -noout -subject -enddate -fingerprint -sha256
# subject=O = <organization>, CN = <organization> NGFW Decryption Root CA
# notAfter=...
# sha256 Fingerprint=AB:CD:...
```

Write down the SHA-256 fingerprint - you compare it on the host in Step 4.

## Step 2 - copy it to the host (laptop)

```bash
gcloud compute scp keys/ngfw-decrypt-root-ca.pem <vm-name>:/tmp/ \
  --zone <zone> --project <consumer-project>
# VM without a public IP: add --tunnel-through-iap
```

Any other copy method (scp, configuration management, a bucket) works as well.

## Step 3 - add it to the operating system trust store (host)

| Distribution | Commands |
| :-- | :-- |
| Debian / Ubuntu | `sudo cp /tmp/ngfw-decrypt-root-ca.pem /usr/local/share/ca-certificates/ngfw-decrypt-root-ca.crt`<br>`sudo update-ca-certificates` (expect `1 added`) |
| RHEL / Rocky / Alma / CentOS Stream / Fedora | `sudo cp /tmp/ngfw-decrypt-root-ca.pem /etc/pki/ca-trust/source/anchors/`<br>`sudo update-ca-trust` |
| SUSE / SLES | `sudo cp /tmp/ngfw-decrypt-root-ca.pem /etc/pki/trust/anchors/`<br>`sudo update-ca-certificates` |
| Container-Optimized OS | Read-only root file system - install the root in your container images instead (Step 5). |

Debian / Ubuntu only pick up files ending in **`.crt`** in
`/usr/local/share/ca-certificates/` - keep the rename.

## Step 4 - test (host)

```bash
# Same fingerprint as on the laptop?
openssl x509 -in /tmp/ngfw-decrypt-root-ca.pem -noout -fingerprint -sha256

# HTTPS works without certificate errors
curl -sSI https://www.google.com | head -1          # e.g. HTTP/2 200

# Who signed the certificate the host received?
echo | openssl s_client -connect www.google.com:443 -servername www.google.com 2>/dev/null \
  | openssl x509 -noout -issuer
# issuer=O = <organization>, CN = NGFW Forward Trust CA   <- decrypted by the firewall, and trusted
```

| Result | Meaning |
| :-- | :-- |
| issuer = your forward-trust CA (`decryption.ca_common_name`), curl OK | Decryption works and the host trusts it. |
| issuer = your forward-trust CA, curl `SSL certificate problem: unable to get local issuer certificate` | The root is not (yet) in the trust store - repeat Step 3. |
| issuer = the site's public CA (e.g. Google Trust Services) | This traffic is not decrypted: check that the consumer firewall rules match the host's egress traffic and look at *Monitor > Logs > Decryption* on the firewall. |
| issuer = `NGFW Forward UNTRUST CA - do not trust` | Expected only for sites whose own certificate the firewall does not trust - the browser warning is intended. |

## Step 5 - runtimes and applications with their own trust store

| Client | What to do |
| :-- | :-- |
| curl, wget, git, Go, apt / dnf / zypper, most system tools | Covered by Step 3. |
| Python `requests` / `pip` (bundled `certifi`) | `export REQUESTS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt` (Debian / Ubuntu) or `/etc/pki/tls/certs/ca-bundle.crt` (RHEL family); pip: `pip config set global.cert <same path>` |
| Node.js | `export NODE_EXTRA_CA_CERTS=/usr/local/share/ca-certificates/ngfw-decrypt-root-ca.crt` (RHEL: `/etc/pki/ca-trust/source/anchors/ngfw-decrypt-root-ca.pem`) |
| Java with its own `cacerts` (JDK 9+) | `sudo keytool -importcert -cacerts -alias ngfw-decrypt-root -file /tmp/ngfw-decrypt-root-ca.pem -storepass changeit -noprompt` (the RHEL-packaged OpenJDK already uses the OS store) |
| Firefox / Chrome on a Linux desktop (NSS) | `certutil -d sql:$HOME/.pki/nssdb -A -t "C,," -n ngfw-decrypt-root -i /tmp/ngfw-decrypt-root-ca.pem` (package `libnss3-tools` / `nss-tools`) |
| Container images (Debian / Ubuntu base) | `COPY ngfw-decrypt-root-ca.pem /usr/local/share/ca-certificates/ngfw-decrypt-root-ca.crt`<br>`RUN update-ca-certificates` - then rebuild and redeploy |
| Container images (Alpine) | `RUN apk add --no-cache ca-certificates`, then the same `COPY` + `RUN update-ca-certificates` |

Restart long-running services after Step 3 / 5 - most read the trust store only at start-up.

## Many hosts

Do not install by hand on a fleet: put the same file in a VM startup script, OS Config /
Ansible / Puppet / Chef, your golden image, or the container base image.

## After destroy + redeploy, or at the end of the POC

Every deployment creates a **new** root CA. Remove the old one (and install the new one), or
remove it for good when the POC is over:

```bash
# Debian / Ubuntu
sudo rm -f /usr/local/share/ca-certificates/ngfw-decrypt-root-ca.crt
sudo update-ca-certificates --fresh

# RHEL / Rocky / Alma / CentOS Stream / Fedora
sudo rm -f /etc/pki/ca-trust/source/anchors/ngfw-decrypt-root-ca.pem
sudo update-ca-trust

# SUSE / SLES
sudo rm -f /etc/pki/trust/anchors/ngfw-decrypt-root-ca.pem
sudo update-ca-certificates
```

Also undo Step 5 where used (`keytool -delete -cacerts -alias ngfw-decrypt-root ...`,
`certutil -D -d sql:$HOME/.pki/nssdb -n ngfw-decrypt-root`, environment variables, images).
