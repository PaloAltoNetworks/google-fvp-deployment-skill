#!/usr/bin/env python3
"""Build a ready-to-run Terraform package for Palo Alto Networks VM-Series + Google Cloud
Network Security Integration (NSI) with Advanced Threat Prevention Plus (ATP Plus).

Standard library only (Python 3.8+), so it runs on macOS / Linux / WSL laptops and inside
agent sandboxes (Gemini CLI, Gemini Enterprise, Claude Code, Codex, ...).

Usage:
  python3 build_package.py --example > answers.json            # sample answers file
  python3 build_package.py --answers answers.json --check      # validate answers only
  python3 build_package.py --answers answers.json [--out ./nsi-package] [--zip]
                           [--bundle-script create_package.sh] [--no-keygen] [--force]

BYOL authcodes are never read from answers.json. Supply them (optional) through the
NSI_BYOL_AUTHCODES environment variable (comma separated) or `producer.authcodes_file`.
"""

import argparse
import base64
import ipaddress
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import zipfile

SKILL_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TEMPLATES = os.path.join(SKILL_DIR, "assets", "templates")
REFERENCES = os.path.join(SKILL_DIR, "references")

DEFAULT_IMAGE = "vmseries-flex-bundle2-1223"
MODES = ("mirroring", "inline")
INLINE_ALIASES = ("inline", "in-line", "intercept", "in-band", "packet-intercept")
MIRROR_ALIASES = ("mirroring", "mirror", "out-of-band", "oob", "packet-mirroring")
SPILLOVER_MODES = (
    "ZONAL_AFFINITY_DISABLED",
    "ZONAL_AFFINITY_STAY_WITHIN_ZONE",
    "ZONAL_AFFINITY_SPILL_CROSS_ZONE",
)

EXAMPLE = {
    "scope": "both",
    "inspection_mode": "mirroring",
    "prefix": "nsi",
    "region": "us-west1",
    "zone_count": 3,
    "producer": {
        "project_id": "my-producer-project",
        "mgmt_allow_ips": ["203.0.113.10/32"],
        "mgmt_public_ip": True,
        "image_name": DEFAULT_IMAGE,
        "license_type": "payg",
        "machine_type": "n2-standard-8",
        "min_firewalls": 1,
        "max_firewalls": 2,
        "subnet_cidr_mgmt": "10.0.0.0/28",
        "subnet_cidr_data": "10.0.1.0/28",
        "zonal_affinity_spillover": "ZONAL_AFFINITY_SPILL_CROSS_ZONE",
        "zonal_affinity_spillover_ratio": 0.8,
        "ssh_public_key_path": "",
        "authcodes_file": "",
    },
    "decryption": {
        "ssl_forward_proxy": False,
        "root_ca": "local",
        "cas_create_pool": True,
        "cas_pool_name": "",
        "cas_location": "",
        "cert_lifetime_days": 365,
        "ca_common_name": "NGFW Forward Trust CA",
        "organization": "Palo Alto Networks POC",
    },
    "consumer": {
        "project_id": "my-consumer-project",
        "consumer_networks": ["my-existing-vpc"],
        "existing_firewall_policy": "",
        "rule_priority_ingress": 10,
        "rule_priority_egress": 11,
        "inspect_ingress_src_ranges": ["0.0.0.0/0"],
        "inspect_egress_dest_ranges": ["0.0.0.0/0"],
        "deployment_group": "",
    },
    "atp_plus": {
        "subscription": "ATP Plus",
        "deployment_profile_updated": True,
        "scm_tenant": "",
        "notes": "POC on the current image; FVP features need PAN-OS 12.2.4+.",
    },
}


class AnswerError(Exception):
    pass


# ------------------------------------------------------------------------------------
# Validation helpers
# ------------------------------------------------------------------------------------

def _req(d, key, where):
    if key not in d or d[key] in (None, ""):
        raise AnswerError("missing required value: %s.%s" % (where, key))
    return d[key]


def _cidr(value, where):
    try:
        return ipaddress.ip_network(value, strict=True)
    except ValueError as exc:
        raise AnswerError("%s: invalid CIDR %r (%s)" % (where, value, exc))


def _ip_or_cidr(value, where):
    try:
        net = ipaddress.ip_network(value, strict=False)
    except ValueError as exc:
        raise AnswerError("%s: invalid IP/CIDR %r (%s)" % (where, value, exc))
    if net.version != 4:
        raise AnswerError("%s: only IPv4 is supported (%r)" % (where, value))
    return str(net)


def _project(value, where):
    if not re.match(r"^[a-z][a-z0-9-]{4,28}[a-z0-9]$", value or ""):
        raise AnswerError("%s: %r is not a valid Google Cloud project ID" % (where, value))
    return value


# ------------------------------------------------------------------------------------
# Validation
# ------------------------------------------------------------------------------------

def _validate_producer(a, p, warnings):
    _project(_req(p, "project_id", "producer"), "producer.project_id")
    ips = p.get("mgmt_allow_ips") or []
    if not ips:
        raise AnswerError("producer.mgmt_allow_ips needs at least one IPv4 address/CIDR")
    p["mgmt_allow_ips"] = [_ip_or_cidr(i, "producer.mgmt_allow_ips") for i in ips]
    if "0.0.0.0/0" in p["mgmt_allow_ips"]:
        warnings.append("mgmt_allow_ips contains 0.0.0.0/0 - the firewall management "
                        "UI/SSH will be reachable from the whole internet.")
    p["mgmt_public_ip"] = bool(p.get("mgmt_public_ip", True))
    if p["mgmt_public_ip"]:
        warnings.append("mgmt_public_ip = true is fine for a POC; use false in production.")
    p["image_name"] = p.get("image_name") or DEFAULT_IMAGE
    lic = (p.get("license_type") or ("byol" if "byol" in p["image_name"] else "payg")).lower()
    if lic not in ("payg", "byol"):
        raise AnswerError("producer.license_type must be payg or byol")
    p["license_type"] = lic
    if lic == "byol" and "byol" not in p["image_name"]:
        warnings.append("license_type = byol but image %r is not a BYOL image." % p["image_name"])
    if lic == "payg" and "byol" in p["image_name"]:
        warnings.append("image %r is a BYOL image - it needs an authcode / deployment profile."
                        % p["image_name"])
    p["machine_type"] = p.get("machine_type") or "n2-standard-8"
    p["min_firewalls"] = int(p.get("min_firewalls", 1))
    p["max_firewalls"] = int(p.get("max_firewalls", max(p["min_firewalls"], 1)))
    if p["min_firewalls"] < 1 or p["max_firewalls"] < p["min_firewalls"]:
        raise AnswerError("need 1 <= min_firewalls <= max_firewalls")
    p["subnet_cidr_mgmt"] = p.get("subnet_cidr_mgmt") or "10.0.0.0/28"
    p["subnet_cidr_data"] = p.get("subnet_cidr_data") or "10.0.1.0/28"
    mgmt = _cidr(p["subnet_cidr_mgmt"], "producer.subnet_cidr_mgmt")
    data = _cidr(p["subnet_cidr_data"], "producer.subnet_cidr_data")
    if mgmt.overlaps(data):
        raise AnswerError("subnet_cidr_mgmt and subnet_cidr_data overlap")
    # One forwarding rule per zone at host offsets .11, .12, ... Google Cloud reserves the
    # first two and the last two addresses of every subnet.
    zones = int(a.get("zone_count") or 0)
    if zones:
        last_offset = 11 + zones - 1
        if last_offset > data.num_addresses - 3:
            raise AnswerError(
                "subnet_cidr_data %s is too small for %d zones: forwarding rules need host "
                "offsets .11-.%d but the last usable offset is .%d. Use a /27 or larger."
                % (data, zones, last_offset, data.num_addresses - 3))
        if zones + p["max_firewalls"] > data.num_addresses - 4:
            raise AnswerError("subnet_cidr_data %s cannot hold %d forwarding rules + %d firewalls"
                              % (data, zones, p["max_firewalls"]))
    else:
        warnings.append("zone_count unknown - could not verify that subnet_cidr_data fits one "
                        "forwarding rule per zone (a /28 fits at most 3 zones).")
    if p["max_firewalls"] > mgmt.num_addresses - 4:
        raise AnswerError("subnet_cidr_mgmt %s cannot hold %d firewalls" % (mgmt, p["max_firewalls"]))
    mode = p.get("zonal_affinity_spillover") or "ZONAL_AFFINITY_SPILL_CROSS_ZONE"
    if mode not in SPILLOVER_MODES:
        raise AnswerError("zonal_affinity_spillover must be one of %s" % ", ".join(SPILLOVER_MODES))
    p["zonal_affinity_spillover"] = mode
    ratio = float(p.get("zonal_affinity_spillover_ratio", 0.8))
    if not 0 <= ratio <= 1:
        raise AnswerError("zonal_affinity_spillover_ratio must be between 0.0 and 1.0")
    p["zonal_affinity_spillover_ratio"] = ratio
    if "authcodes" in p:
        raise AnswerError("do not put BYOL authcodes in answers.json - use the "
                          "NSI_BYOL_AUTHCODES env var or producer.authcodes_file")



def _validate_decryption(a, d, warnings):
    """SSL Forward Proxy (in-line only). The forward-trust CA is signed by a local root
    (Terraform tls provider, default, no cost) or by Certificate Authority Service."""
    d["ssl_forward_proxy"] = bool(d.get("ssl_forward_proxy", False))
    if d["ssl_forward_proxy"] and a["mirroring_mode"]:
        raise AnswerError("decryption.ssl_forward_proxy needs inspection_mode = inline: with packet "
                          "mirroring the firewall only sees a copy of the traffic and cannot decrypt it")
    if d["ssl_forward_proxy"] and a["scope"] == "consumer":
        raise AnswerError("decryption is configured on the producer firewalls - use scope both or producer")
    d["root_ca"] = str(d.get("root_ca") or "local").strip().lower()
    if d["root_ca"] not in ("local", "cas"):
        raise AnswerError("decryption.root_ca must be local (Terraform-generated root, no cost) or cas "
                          "(Google Certificate Authority Service)")
    d["cas_create_pool"] = bool(d.get("cas_create_pool", True))
    d["cas_pool_name"] = (d.get("cas_pool_name") or "").strip()
    d["cas_location"] = (d.get("cas_location") or "").strip()
    d["cert_lifetime_days"] = int(d.get("cert_lifetime_days", 365))
    d["ca_common_name"] = (d.get("ca_common_name") or "NGFW Forward Trust CA").strip()
    d["organization"] = (d.get("organization") or "Palo Alto Networks POC").strip()
    if not d["ssl_forward_proxy"]:
        return
    if not 30 <= d["cert_lifetime_days"] <= 1825:
        raise AnswerError("decryption.cert_lifetime_days must be between 30 and 1825")
    for k in ("ca_common_name", "organization"):
        if not 1 <= len(d[k]) <= 64:
            raise AnswerError("decryption.%s must be 1-64 characters" % k)
    if d["root_ca"] == "cas":
        if not d["cas_create_pool"] and not d["cas_pool_name"]:
            raise AnswerError("decryption.cas_create_pool = false needs decryption.cas_pool_name "
                              "(an existing ENTERPRISE CA pool that may issue CA certificates)")
        if d["cas_pool_name"] and not re.match(r"^[a-zA-Z0-9_-]{1,63}$", d["cas_pool_name"]):
            raise AnswerError("decryption.cas_pool_name %r is not a valid CA pool ID" % d["cas_pool_name"])
        if d["cas_location"] and not re.match(r"^[a-z]+-[a-z]+[0-9]+$", d["cas_location"]):
            raise AnswerError("decryption.cas_location %r is not a region" % d["cas_location"])
        if d["cas_create_pool"]:
            warnings.append("SSL decryption (root_ca = cas) creates a Certificate Authority Service "
                            "ENTERPRISE CA pool + root CA: listed at US$200 per CA per month plus US$0.50 "
                            "per certificate (check current pricing / your billing SKU). The CA is billed "
                            "while it exists - disabling it does NOT stop billing; ./destroy.sh deletes it "
                            "immediately. Use root_ca = local for a no-cost POC.")
        else:
            warnings.append("Existing CA pool %r must be ENTERPRISE tier and its issuance policy must allow "
                            "CA certificates (is_ca, path length 0)." % d["cas_pool_name"])
        warnings.append("SSL decryption: the forward-trust private key is in the bootstrap bucket and the "
                        "local Terraform state - keep both private.")
    else:
        warnings.append("SSL decryption (root_ca = local): Terraform generates the root CA on this laptop "
                        "(no cost). The ROOT private key and the forward-trust key live in "
                        "producer/terraform.tfstate (and the forward-trust key in the bootstrap bucket) - "
                        "anyone with the state file can mint certificates your workloads trust.")
    warnings.append("SSL decryption: install keys/ngfw-decrypt-root-ca.pem (written by deploy.sh) in the "
                    "trust store of every inspected workload, or decrypted HTTPS fails with certificate "
                    "errors. Destroy + redeploy creates a NEW root CA.")


def _validate_consumer(a, c, warnings):
    _project(_req(c, "project_id", "consumer"), "consumer.project_id")
    nets = c.get("consumer_networks") or []
    if not nets:
        raise AnswerError("consumer.consumer_networks needs at least one EXISTING VPC network")
    names = [n.rstrip("/").split("/")[-1] for n in nets]
    if len(set(names)) != len(names):
        raise AnswerError("consumer.consumer_networks contains duplicate network names")
    for n in names:
        if not re.match(r"^[a-z]([-a-z0-9]{0,61}[a-z0-9])?$", n):
            raise AnswerError("consumer network name %r is not a valid VPC name" % n)
    c["existing_firewall_policy"] = c.get("existing_firewall_policy") or ""
    c["rule_priority_ingress"] = int(c.get("rule_priority_ingress", 10))
    c["rule_priority_egress"] = int(c.get("rule_priority_egress", 11))
    if c["rule_priority_ingress"] == c["rule_priority_egress"]:
        raise AnswerError("rule_priority_ingress and rule_priority_egress must differ")
    for k in ("rule_priority_ingress", "rule_priority_egress"):
        if not 0 <= c[k] <= 2147483547:
            raise AnswerError("consumer.%s out of range" % k)
    c["inspect_ingress_src_ranges"] = [
        _ip_or_cidr(x, "consumer.inspect_ingress_src_ranges")
        for x in (c.get("inspect_ingress_src_ranges") or ["0.0.0.0/0"])]
    c["inspect_egress_dest_ranges"] = [
        _ip_or_cidr(x, "consumer.inspect_egress_dest_ranges")
        for x in (c.get("inspect_egress_dest_ranges") or ["0.0.0.0/0"])]
    dg = c.get("deployment_group") or ""
    if a["scope"] == "consumer" and not dg:
        raise AnswerError("scope = consumer needs consumer.deployment_group (the producer's "
                          "$DEPLOYMENT_GROUP path)")
    if dg:
        coll = "mirroringDeploymentGroups" if a["mirroring_mode"] else "interceptDeploymentGroups"
        if not re.match(r"^projects/[^/]+/locations/global/%s/[^/]+$" % coll, dg):
            raise AnswerError("consumer.deployment_group must look like projects/<producer-project>/"
                              "locations/global/%s/<name> for inspection_mode = %s (producer and "
                              "consumer must use the same mode)" % (coll, a["inspection_mode"]))
    c["deployment_group"] = dg
    if not a["mirroring_mode"]:
        warnings.append("In-line: the NSI rules (priorities %d/%d) are evaluated in the SAME order as "
                        "your existing allow/deny rules in the firewall policy - a lower number wins. "
                        "Check the policy before applying." % (c["rule_priority_ingress"],
                                                               c["rule_priority_egress"]))
    if c["existing_firewall_policy"]:
        warnings.append("NSI rules will be added to the existing policy %r - make sure priorities "
                        "%d/%d are free in it." % (c["existing_firewall_policy"],
                                                  c["rule_priority_ingress"], c["rule_priority_egress"]))


def validate(a):
    """Return (normalized_answers, warnings). Raise AnswerError on blocking issues."""
    warnings = []
    a = json.loads(json.dumps(a))  # deep copy

    scope = a.get("scope", "both")
    if scope not in ("both", "producer", "consumer"):
        raise AnswerError("scope must be one of both / producer / consumer")
    a["scope"] = scope

    # Inspection mode: "mirroring" (out-of-band, default) or "inline" (packet intercept).
    # Legacy answers files may carry only mirroring_mode (bool).
    mode = str(a.get("inspection_mode") or "").strip().lower()
    if not mode:
        mode = "mirroring" if a.get("mirroring_mode", True) is not False else "inline"
    if mode in INLINE_ALIASES:
        mode = "inline"
    elif mode in MIRROR_ALIASES:
        mode = "mirroring"
    else:
        raise AnswerError("inspection_mode must be one of %s" % " / ".join(MODES))
    if "mirroring_mode" in a and bool(a["mirroring_mode"]) != (mode == "mirroring"):
        raise AnswerError("inspection_mode = %s contradicts mirroring_mode = %s - remove mirroring_mode"
                          % (mode, a["mirroring_mode"]))
    a["inspection_mode"] = mode
    a["mirroring_mode"] = mode == "mirroring"

    # Project-level only: organization / folder scoped resources are not used.
    for where in (a, a.get("producer") or {}, a.get("consumer") or {}):
        for key in ("organization_id", "org_id", "organization", "folder_id"):
            if where.get(key):
                raise AnswerError("%s is not needed: this package is project-level only (all NSI "
                                  "resources live in the producer / consumer projects). Remove it."
                                  % key)

    prefix = a.get("prefix", "nsi") or ""
    if prefix and not re.match(r"^[a-z]([a-z0-9-]{0,18}[a-z0-9])?$", prefix):
        raise AnswerError("prefix must be 1-20 chars, lowercase letters/digits/hyphens, "
                          "start with a letter and not end with a hyphen")
    a["prefix"] = prefix

    region = _req(a, "region", "answers")
    if not re.match(r"^[a-z]+-[a-z]+[0-9]+$", region):
        raise AnswerError("region %r does not look like a Google Cloud region (e.g. us-west1)" % region)

    if scope in ("both", "producer"):
        _validate_producer(a, a.setdefault("producer", {}), warnings)
    _validate_decryption(a, a.setdefault("decryption", {}), warnings)
    if scope in ("both", "consumer"):
        _validate_consumer(a, a.setdefault("consumer", {}), warnings)

    if scope == "both" and a["producer"]["project_id"] != a["consumer"]["project_id"]:
        warnings.append("Producer and consumer are in different projects: the identity running "
                        "the consumer needs roles/networksecurity.%sDeploymentUser on the producer "
                        "project." % ("mirroring" if a["mirroring_mode"] else "intercept"))

    if a["mirroring_mode"]:
        warnings.append("Out-of-band (packet mirroring): the firewalls inspect a COPY of the traffic, "
                        "so ATP Plus / FVP detect and alert but cannot block, and SSL decryption is "
                        "not possible.")
    else:
        warnings.append("In-line (packet intercept): traffic flows THROUGH the firewalls - they can "
                        "block, and inspected traffic depends on healthy firewalls. Test in a "
                        "non-production network first.")
    a.setdefault("atp_plus", {})
    if scope in ("both", "producer"):
        warnings.append("Firewalls boot with a full bootstrap.xml (loopbacks on the internal LB "
                        "forwarding-rule IPs, health-check rules, logical-router default route). "
                        "Run ./verify-ngfw.sh 10-15 min after apply to confirm the backends are healthy.")
    warnings.append("ATP Plus / Frontier Virtual Patching requires PAN-OS 12.2.4+ and content "
                    "9157-10279+. On the current POC image some FVP screens/commands will not "
                    "be present yet; the checklist is in POST-DEPLOY-ATP-PLUS.md.")
    return a, warnings



# ------------------------------------------------------------------------------------
# Rendering helpers
# ------------------------------------------------------------------------------------

def hcl(value):
    """Render a Python value as an HCL literal for terraform.tfvars."""
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (int, float)):
        return repr(value)
    if isinstance(value, str):
        return json.dumps(value).replace("${", "$${").replace("%{", "%%{")
    if isinstance(value, (list, tuple)):
        return "[" + ", ".join(hcl(v) for v in value) + "]"
    if isinstance(value, dict):
        return "{ " + ", ".join("%s = %s" % (json.dumps(k), hcl(v)) for k, v in value.items()) + " }"
    raise TypeError("unsupported type %r" % type(value))


def tfvars(header, items):
    width = max(len(k) for k, _ in items)
    lines = [("# " + line) if line else "#" for line in header]
    lines.append("")
    for k, v in items:
        lines.append("%s = %s" % (k.ljust(width), hcl(v)))
    return "\n".join(lines) + "\n"


def read(path):
    with open(path, "r", encoding="utf-8") as fh:
        return fh.read()


def write(path, content, executable=False):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="\n") as fh:
        fh.write(content)
    if executable:
        os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def _producer_files(a):
    p, files = a["producer"], {}
    for name in ("main.tf", "variables.tf", "outputs.tf", "decryption.tf"):
        files["producer/" + name] = (read(os.path.join(TEMPLATES, "producer", name + ".txt")), False)
    bs = os.path.join(TEMPLATES, "producer", "bootstrap_files")
    files["producer/bootstrap_files/init-cfg.txt"] = (read(os.path.join(bs, "init-cfg.txt")), False)
    files["producer/bootstrap_files/dashboard.json.tpl"] = (
        read(os.path.join(bs, "dashboard.json.tpl.txt")), False)
    # Full firewall configuration template. Terraform renders it with the internal LB
    # forwarding-rule IPs (one loopback per zone) and uploads it as config/bootstrap.xml
    # before the firewalls are created. The admin password hash is injected at apply time
    # (TF_VAR_admin_password_hash from deploy.sh) - it is never written into the package.
    files["producer/bootstrap_files/bootstrap.xml.tpl"] = (
        read(os.path.join(bs, "bootstrap.xml.tpl.txt")), False)
    codes = os.environ.get("NSI_BYOL_AUTHCODES", "")
    if not codes and p.get("authcodes_file"):
        codes = read(os.path.expanduser(p["authcodes_file"]))
    codes = "\n".join(x.strip() for x in re.split(r"[,\n]", codes) if x.strip())
    files["producer/bootstrap_files/authcodes"] = ((codes + "\n") if codes else "", False)
    files["producer/terraform.tfvars"] = (tfvars(
        ["Producer - generated by the gcp-nsi-atp-plus-terraform agent skill.",
         "Firewall image (POC): %s" % p["image_name"]],
        [("project_id", p["project_id"]),
         ("region", a["region"]),
         ("prefix", a["prefix"]),
         ("mgmt_allow_ips", p["mgmt_allow_ips"]),
         ("mgmt_public_ip", p["mgmt_public_ip"]),
         ("image_name", p["image_name"]),
         ("machine_type", p["machine_type"]),
         ("min_firewalls", p["min_firewalls"]),
         ("max_firewalls", p["max_firewalls"]),
         ("subnet_cidr_mgmt", p["subnet_cidr_mgmt"]),
         ("subnet_cidr_data", p["subnet_cidr_data"]),
         ("mirroring_mode", a["mirroring_mode"]),
         ("zonal_affinity_spillover", p["zonal_affinity_spillover"]),
         ("zonal_affinity_spillover_ratio", p["zonal_affinity_spillover_ratio"])]
        + _decryption_items(a)), False)
    return files


def _decryption_items(a):
    d = a.get("decryption") or {}
    if not d.get("ssl_forward_proxy"):
        return [("ssl_decryption", False)]
    items = [("ssl_decryption", True),
             ("decrypt_root", d["root_ca"]),
             ("decrypt_cert_lifetime_days", d["cert_lifetime_days"]),
             ("decrypt_ca_common_name", d["ca_common_name"]),
             ("decrypt_organization", d["organization"])]
    if d["root_ca"] == "cas":
        items.append(("cas_create_pool", d["cas_create_pool"]))
        if d["cas_pool_name"]:
            items.append(("cas_pool_name", d["cas_pool_name"]))
        if d["cas_location"]:
            items.append(("cas_location", d["cas_location"]))
    return items


def _consumer_files(a):
    c, files = a["consumer"], {}
    for name in ("main.tf", "variables.tf", "outputs.tf"):
        files["consumer/" + name] = (read(os.path.join(TEMPLATES, "consumer", name + ".txt")), False)
    items = [("project_id", c["project_id"]),
             ("region", a["region"]),
             ("prefix", a["prefix"]),
             ("consumer_networks", c["consumer_networks"]),
             ("mirroring_mode", a["mirroring_mode"]),
             ("existing_firewall_policy", c["existing_firewall_policy"]),
             ("rule_priority_ingress", c["rule_priority_ingress"]),
             ("rule_priority_egress", c["rule_priority_egress"]),
             ("inspect_ingress_src_ranges", c["inspect_ingress_src_ranges"]),
             ("inspect_egress_dest_ranges", c["inspect_egress_dest_ranges"])]
    header = ["Consumer - generated by the gcp-nsi-atp-plus-terraform agent skill.",
              "Attaches EXISTING VPC networks to the producer's deployment group."]
    if c["deployment_group"]:
        items.append(("deployment_group", c["deployment_group"]))
    else:
        header += ["",
                   "deployment_group is intentionally NOT set here: deploy.sh reads it from the",
                   "producer output and exports TF_VAR_deployment_group (a tfvars value would win)."]
    files["consumer/terraform.tfvars"] = (tfvars(header, items), False)
    return files



# ------------------------------------------------------------------------------------
# Build
# ------------------------------------------------------------------------------------

def build(a, out, keygen=True):
    files = {}  # relative path -> (content, executable)
    scope = a["scope"]
    if scope in ("both", "producer"):
        files.update(_producer_files(a))
    if scope in ("both", "consumer"):
        files.update(_consumer_files(a))

    # No README is generated: the project README is the single guide for the package.
    pkg = os.path.join(TEMPLATES, "package")
    prod = a.get("producer", {})
    files["deploy.sh"] = (read(os.path.join(pkg, "deploy.sh")), True)
    files["destroy.sh"] = (read(os.path.join(pkg, "destroy.sh")), True)
    if scope in ("both", "producer"):
        files["verify-ngfw.sh"] = (read(os.path.join(pkg, "verify-ngfw.sh")), True)
    files[".gitignore"] = (read(os.path.join(pkg, "gitignore.txt")), False)
    files["POST-DEPLOY-ATP-PLUS.md"] = (read(os.path.join(REFERENCES, "atp-plus-fvp.md")), False)
    if scope in ("both", "producer") and (a.get("decryption") or {}).get("ssl_forward_proxy"):
        files["INSTALL-ROOT-CA.md"] = (read(os.path.join(REFERENCES, "install-root-ca.md")), False)
    sanitized = json.loads(json.dumps(a))
    sanitized.get("producer", {}).pop("authcodes_file", None)
    files["answers.json"] = (json.dumps(sanitized, indent=2) + "\n", False)

    for rel, (content, exe) in files.items():
        write(os.path.join(out, rel), content, exe)

    # SSH public key for the firewall "admin" user (producer only). The private key never
    # leaves the laptop and is excluded from the zip / bundle script.
    if scope in ("both", "producer"):
        pub_dst = os.path.join(out, "producer", "bootstrap_files", "my_palo_key.pub")
        src = prod.get("ssh_public_key_path")
        if src:
            shutil.copyfile(os.path.expanduser(src), pub_dst)
        elif keygen and shutil.which("ssh-keygen"):
            key = os.path.join(out, "keys", "panw_admin")
            os.makedirs(os.path.dirname(key), exist_ok=True)
            if not os.path.exists(key):
                subprocess.run(["ssh-keygen", "-q", "-t", "rsa", "-b", "4096", "-C", "admin",
                                "-N", "", "-f", key], check=True)
            shutil.copyfile(key + ".pub", pub_dst)
        else:
            print("NOTE: no SSH key generated - deploy.sh will create one on first run.")
    return sorted(files)


def _skip(rel):
    rel = rel.replace(os.sep, "/")
    return (rel.startswith("keys/") or "/.terraform" in "/" + rel or rel.endswith(".zip")
            or rel.endswith((".tfstate", ".tfstate.backup", ".tfplan")))


def write_zip(out):
    zpath = out.rstrip("/") + ".zip"
    base = os.path.basename(out.rstrip("/"))
    with zipfile.ZipFile(zpath, "w", zipfile.ZIP_DEFLATED) as z:
        for root, _, names in os.walk(out):
            for n in sorted(names):
                full = os.path.join(root, n)
                rel = os.path.relpath(full, out)
                if not _skip(rel):
                    z.write(full, os.path.join(base, rel))
    return zpath



def bundle_script(out, script_path):
    """Write ONE self-extracting bash script that recreates the package (no keys/state).

    Used by chat-only agents (Gemini app / Gemini Enterprise) that cannot hand over a zip:
    the user saves the script and runs it on the laptop.
    """
    lines = ["#!/usr/bin/env bash",
             "# Recreates the NSI + ATP Plus Terraform package generated by the",
             "# gcp-nsi-atp-plus-terraform agent skill.",
             "# Usage: bash create_package.sh [target-dir]   (default: ./nsi-package)",
             "set -euo pipefail",
             'DEST="${1:-nsi-package}"',
             'mkdir -p "$DEST" && cd "$DEST"',
             "b64d() { if base64 --help 2>&1 | grep -q -- '--decode'; then base64 --decode; "
             "else base64 -D; fi; }"]
    for root, _, names in os.walk(out):
        for n in sorted(names):
            full = os.path.join(root, n)
            rel = os.path.relpath(full, out).replace(os.sep, "/")
            if _skip(rel) or rel.endswith("my_palo_key.pub"):
                continue
            with open(full, "rb") as fh:
                data = base64.b64encode(fh.read()).decode()
            lines.append('mkdir -p "$(dirname %s)"' % json.dumps(rel))
            lines.append("b64d > %s <<'NSI_B64_EOF'" % json.dumps(rel))
            lines.extend(data[i:i + 76] for i in range(0, len(data), 76))
            lines.append("NSI_B64_EOF")
            if os.access(full, os.X_OK):
                lines.append("chmod +x %s" % json.dumps(rel))
    lines.append('echo "Package created in $(pwd). Next: ./deploy.sh plan   (then ./deploy.sh apply)"')
    write(script_path, "\n".join(lines) + "\n", executable=True)


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--answers", help="answers.json collected during the conversation")
    ap.add_argument("--out", default="./nsi-package", help="output directory (default ./nsi-package)")
    ap.add_argument("--zip", action="store_true", help="also create <out>.zip")
    ap.add_argument("--bundle-script", help="also write a single self-extracting bash script")
    ap.add_argument("--no-keygen", action="store_true", help="do not generate an SSH key (deploy.sh will)")
    ap.add_argument("--force", action="store_true", help="allow writing into a non-empty output directory")
    ap.add_argument("--check", action="store_true", help="validate answers only")
    ap.add_argument("--example", action="store_true", help="print an example answers.json")
    args = ap.parse_args()

    if args.example:
        print(json.dumps(EXAMPLE, indent=2))
        return 0
    if not args.answers:
        ap.error("--answers is required")
    with open(args.answers, "r", encoding="utf-8") as fh:
        raw = json.load(fh)
    try:
        answers, warnings = validate(raw)
    except AnswerError as exc:
        print("ERROR: %s" % exc, file=sys.stderr)
        return 2
    for w in warnings:
        print("WARNING: %s" % w)
    if args.check:
        print("answers OK")
        return 0

    out = os.path.abspath(args.out)
    if os.path.isdir(out) and os.listdir(out) and not args.force:
        print("ERROR: %s is not empty (use --force to overwrite generated files)" % out, file=sys.stderr)
        return 3
    written = build(answers, out, keygen=not args.no_keygen)
    print("Package written to %s" % out)
    for f in written:
        print("  " + f)
    if args.zip:
        print("Zip written to %s" % write_zip(out))
    if args.bundle_script:
        bundle_script(out, os.path.abspath(args.bundle_script))
        print("Bundle script written to %s" % os.path.abspath(args.bundle_script))
    return 0


if __name__ == "__main__":
    sys.exit(main())

