# Troubleshooting

| Symptom | Cause / fix |
| :--- | :--- |
| `Error 403: ... API has not been used in project` | Enable the API: `gcloud services enable <api> --project <p>` (deploy.sh does this on apply). Wait 1-2 minutes and retry. |
| `could not find default credentials` | `gcloud auth application-default login` |
| `cidrhost: prefix of N bits cannot accommodate a host numbered ...` or forwarding-rule IP conflicts | `subnet_cidr_data` too small for the zone count. Use a `/27` (4-zone regions) - forwarding rules use host offsets `.11 + zone index`. |
| `file ... my_palo_key.pub: no such file` | Run `./deploy.sh` (creates the key) or `ssh-keygen -t rsa -b 4096 -C admin -N '' -f keys/panw_admin && cp keys/panw_admin.pub producer/bootstrap_files/my_palo_key.pub`. |
| Image not found | Check the name: `gcloud compute images list --project paloaltonetworksgcp-public --no-standard-images --filter="name~vmseries"`. |
| Backend unhealthy / no mirrored traffic in the firewall logs | Firewalls still booting (10-15 min), not licensed (BYOL without authcode), or the loopbacks do not carry the forwarding-rule IPs. Run `./verify-ngfw.sh` (compares the rendered loopbacks with the forwarding rules, checks `config/bootstrap.xml` in the bucket and the backend health), then `./verify-ngfw.sh --ssh` for `show interface logical` / `show advanced-routing route` on each firewall. |
| `admin_password_hash is empty` on apply | Run through `./deploy.sh` (generates `keys/admin_password` and exports the hash), or `export TF_VAR_admin_password_hash=$(head -n1 keys/admin_password \| openssl passwd -5 -stdin)`. Needs OpenSSL 1.1.1+ (`openssl passwd -5`). |
| Firewall boots with factory config / commit error about `bootstrap.xml` | Config version newer than the image: set `panos_config_version` to the image's release (e.g. `11.1.0`). Check the boot log in the serial console: `gcloud compute instances get-serial-port-output <fw> --zone <z>`. |
| No route / logical-router missing on the firewall | `bootstrap.xml` uses the Advanced Routing Engine; `init-cfg.txt` must keep `advance-routing:enable`. Without it PAN-OS expects `virtual-router`. |
| Changed `subnet_cidr_data`, prefix or zones but firewalls still use the old IPs | `bootstrap.xml` is read at **first boot** only. After `./deploy.sh producer`, replace the firewalls: `gcloud compute instance-groups managed rolling-action replace <prefix>-panw-mig --region <r> --max-unavailable=1 --max-surge=0` (`verify-ngfw.sh` flags firewalls created before the current file). |
| Mirrored (GENEVE) traffic not inspected | `init-cfg.txt` must contain `plugin-op-commands=geneve-inspect:enable` (required for mirroring and intercept). Re-create instances after changing it. |
| Threats logged but not blocked | Expected: out-of-band mirroring inspects a copy. For in-line (packet intercept) blocking, contact your Palo Alto Networks account team for a detailed assessment. |
| User asks for intercept / in-line mode | Not supported by this package - refer the user to their Palo Alto Networks account team. Terraform rejects `mirroring_mode = false`. |
| Asked for an organization ID | Not needed - all resources are project-level. `build_package.py` rejects `organization_id`. |
| Consumer: `association already exists` / network already associated | A network can be associated to only one endpoint group, and only one global network firewall policy. Use `existing_firewall_policy`, or remove the old association. |
| Consumer: `priority ... already exists` | Pick free `rule_priority_ingress` / `rule_priority_egress` in the existing policy. |
| Consumer: precondition error about `mirroringDeploymentGroups` | `deployment_group` is not a `projects/<p>/locations/global/mirroringDeploymentGroups/<name>` path (e.g. it points to an intercept deployment group). |
| Consumer: `Permission 'networksecurity.mirroringDeploymentGroups.use' denied` | Grant `roles/networksecurity.mirroringDeploymentUser` on the producer project to the consumer identity. |
| `terraform destroy` producer fails: deployment group in use | Destroy consumers (endpoint groups) first: `./destroy.sh` does consumer then producer. |
| ATP Plus / FVP tab missing on the firewall | Expected on the POC image: FVP needs PAN-OS 12.2.4+ and content 9157-10279+. Licensing and ATP steps still apply. |
| Gemini app / Enterprise rejects the skill upload | Use `scripts/package_skill.sh` (strips `.DS_Store`, keeps only allowed text file types, < 100 files). |
