"""The lab browser's US proxy (moks-cms D-277, KAN-114): Squid's rules, the VM's firewall and the workflow stay safe.
Reads the files only."""
from __future__ import annotations

import re
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
TF = ROOT / "lab-us-proxy" / "terraform"
SQUID = (TF / "squid.conf").read_text()
MAIN = (TF / "main.tf").read_text()
WORKFLOW = yaml.safe_load((ROOT / ".github" / "workflows" / "lab-us-proxy.yml").read_text())


def access_rules() -> list[str]:
    return [line.split(None, 1)[1] for line in SQUID.splitlines() if line.startswith("http_access ")]


def test_squid_needs_the_password_and_refuses_everything_else():
    rules = access_rules()
    assert rules[-2:] == ["allow authed", "deny all"]
    assert "acl authed proxy_auth REQUIRED" in SQUID
    assert not [r for r in rules if r.startswith("allow") and r != "allow authed"]


def test_squid_refuses_private_and_metadata_addresses_before_any_allow():
    rules = access_rules()
    assert rules.index("deny to_private") < rules.index("allow authed")
    private = " ".join(line for line in SQUID.splitlines() if line.startswith("acl to_private dst"))
    for net in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16", "127.0.0.0/8", "100.64.0.0/10", "fc00::/7"):
        assert net in private


def test_squid_carries_websites_only_and_names_nobody():
    rules = access_rules()
    assert rules.index("deny !Safe_ports") < rules.index("allow authed")
    assert rules.index("deny CONNECT !SSL_ports") < rules.index("allow authed")
    # Any website on any port (the lab browser reaches anything on the internet), but no mail ports, and the private
    # networks stay refused.
    assert re.findall(r"^acl Safe_ports port (.+)$", SQUID, re.M) == ["1-65535"]
    assert re.findall(r"^acl mail_ports port (.+)$", SQUID, re.M) == ["25 465 587"]
    assert rules.index("deny mail_ports") < rules.index("allow authed")
    assert rules.index("deny to_private") < rules.index("allow authed")
    for line in ("forwarded_for delete", "via off", "cache deny all"):
        assert line in SQUID


def test_the_firewall_lets_in_only_the_cluster_nodes_and_linux_lab_on_squids_port():
    ingress = MAIN.split('resource "oci_core_security_list" "proxy"')[1].split("\nresource ")[0]
    assert 'for_each = local.client_ips' in ingress
    assert "client_ips = sort(distinct(concat(local.node_ips, var.extra_client_ips)))" in MAIN
    variables = (TF / "_variables.tf").read_text()
    assert re.search(r'variable "extra_client_ips" \{[^}]*default\s*=\s*\[\]', variables, re.S)
    # linux-lab's address comes from its secret, resolved and masked, never from the repository.
    steps = {s.get("name"): s for s in WORKFLOW["jobs"]["proxy"]["steps"]}
    lab = steps["The linux-lab desktop's address"]
    assert lab["env"] == {"LINUX_LAB_HOST": "${{ secrets.LINUX_LAB_HOST }}"}
    assert 'echo "::add-mask::$LINUX_LAB_HOST"' in lab["run"] and 'echo "::add-mask::$ip"' in lab["run"]
    assert lab["run"].index('::add-mask::$ip') < lab["run"].index('TF_VAR_extra_client_ips')
    assert '"${ingress_security_rules.value}/32"' in ingress
    assert re.findall(r"min = (\d+)", ingress) == ["3128", "22"] and re.findall(r"max = (\d+)", ingress) == ["3128", "22"]


def test_ssh_is_only_for_diagnose_and_only_from_the_control_plane_node():
    ingress = MAIN.split('resource "oci_core_security_list" "proxy"')[1].split("\nresource ")[0]
    ssh = ingress.split("min = 22")[0].rsplit('dynamic "ingress_security_rules"', 1)[1]
    assert "for_each = var.ssh_from_master ? [local.master_ip] : []" in ssh
    variables = (TF / "_variables.tf").read_text()
    assert re.search(r'variable "ssh_from_master" \{[^}]*default\s*=\s*false', variables, re.S)
    steps = {s.get("name"): s for s in WORKFLOW["jobs"]["proxy"]["steps"]}
    close = steps["Close SSH again (diagnose)"]
    assert close["if"] == "always() && inputs.action == 'diagnose'"
    assert "ssh_from_master" not in close["run"]  # default false: the rule goes


def test_the_workflow_runs_from_master_with_the_environments_secrets():
    job = WORKFLOW["jobs"]["proxy"]
    assert job["if"] == "github.ref == 'refs/heads/master'"
    assert job["environment"] == "contabo-k3s"
    assert WORKFLOW["permissions"] == {"contents": "read"}
    on = WORKFLOW.get("on", WORKFLOW.get(True))
    assert list(on) == ["schedule", "workflow_dispatch"]
    # The schedule has no inputs: it runs "check", never an apply or a destroy.
    assert job["env"]["ACTION"] == "${{ inputs.action || 'check' }}"
    steps = {s.get("name"): s for s in job["steps"]}
    assert steps["Apply"]["if"] == "env.ACTION != 'plan' && env.ACTION != 'check'"
    assert "env.ACTION == 'check'" in steps["Repair (new VM on the same address)"]["if"]
    assert "-replace=oci_core_instance.proxy" in steps["Repair (new VM on the same address)"]["run"]


def test_the_password_never_reaches_a_command_line_or_the_log():
    steps = {s.get("name"): s for s in WORKFLOW["jobs"]["proxy"]["steps"]}
    check = (ROOT / "lab-us-proxy" / "check-proxy.sh").read_text()
    assert '-K -' in check and "PROXY_PASSWORD" in check.split("| ssh_master")[0]
    assert "lab-us-proxy/check-proxy.sh" in steps["Check the proxy from the cluster"]["run"]
    assert 'add-mask::$password' in steps["Proxy settings"]["run"]
    secret = steps["Create or update the cluster's Secret"]["run"]
    assert '--from-file=LAB_BROWSER_PROXY_PASSWORD=<(printf' in secret


def test_the_address_is_reserved_and_moves_to_each_new_vm():
    assert "assign_public_ip = false" in MAIN
    reserved = MAIN.split('resource "oci_core_public_ip" "proxy"')[1]
    assert 'lifetime       = "RESERVED"' in reserved
    assert "create_before_destroy = true" in MAIN
    outputs = (TF / "outputs.tf").read_text()
    assert "oci_core_public_ip.proxy.ip_address" in outputs
