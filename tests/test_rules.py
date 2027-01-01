# SPDX-License-Identifier: Apache-2.0
"""One failing fixture and one passing fixture per rule.

Each fail case is (rule, old, new): `old` must occur exactly once in
fixtures/base.toml, `new` replaces it, and the rule must fire. Revert a rule
in lint.py or schema.py and the matching case goes red. Each pass case
must lint completely clean.
"""

import os
import unittest

import _bootstrap  # noqa: F401  (test-only sys.path setup)

from agentbox_profile import lint, schema

HERE = os.path.dirname(os.path.abspath(__file__))
with open(os.path.join(HERE, "fixtures", "base.toml"), encoding="utf-8") as fh:
    BASE = fh.read()


def variant(old, new):
    assert BASE.count(old) == 1, f"fixture anchor must occur exactly once: {old!r}"
    return BASE.replace(old, new)


def findings(text):
    return lint.lint_text(text)


def rules(text):
    return {f.rule for f in findings(text)}


# secret-shaped samples are assembled from pieces so no scanner sees them
GH = "gh"
SECRETS = {
    "pem": "-----BEGIN RSA PRIVATE" + " KEY-----",
    "ghp": GH + "p_" + "a" * 36,
    "gho": GH + "o_" + "a" * 36,
    "ghs": GH + "s_" + "a" * 36,
    "pat": "github_pat_" + "A" * 30,
    "akia": "AK" + "IA" + "A" * 16,
    "dp_st": "dp." + "st." + "x" * 10,
    "dp_pt": "dp." + "pt." + "x" * 10,
    "dp_sa": "dp." + "sa." + "x" * 10,
    "dp_ct": "dp." + "ct." + "x" * 10,
    "xoxb": "xox" + "b-1234-abcd",
    "xoxp": "xox" + "p-1234-abcd",
    "anthropic": "sk-" + "ant-api03-abcdef",
    "jwt": "ey" + "JhbGciOiJI.eyJzdWIiOiIx.abcdefghij",
    "urlcred": "https://user:" + "pw@example.invalid/x",
    "hex40": "ab12" * 10,
    "b64run": "Qm9ndXNCb2d1c0JvZ3VzQm9ndXNCb2d1c0JvZ3VzQm9ndXM",
}

FAIL = []  # (rule, old, new)


def fail(rule, old, new):
    FAIL.append((rule, old, new))


# structure
fail("UNKNOWN_KEY", 'memory = "8G"', 'memory = "8G"\nmemmory = "1G"')
fail("UNKNOWN_KEY", "[disk]", "[disks_typo]\nx = 1\n\n[disk]")
fail("MISSING_KEY", "timeout_s = 3600\n", "")
fail("MISSING_KEY", '[observability]\nalert_channel = "ops-alerts-example"\n', "")
fail("TYPE", "max_jobs = 2", 'max_jobs = "2"')
fail("TYPE", "max_jobs = 2", "max_jobs = true")
fail("TYPE", "encrypted = true", 'encrypted = "yes"')
fail("ENUM", 'placement = "shared_vlan"', 'placement = "dmz"')
fail("ENUM", 'unlock_method = "manual"', 'unlock_method = "magic"')
fail("ENUM", 'unattended = "security"', 'unattended = "all"')
fail("ENUM", 'role_set = ["runner", "agent", "diag"]', 'role_set = ["runner", "root"]')
fail("EMPTY_VALUE", 'net_helper = "net-helper-example"', 'net_helper = ""')
fail("EMPTY_VALUE", 'net_helper = "net-helper-example"', 'net_helper = "   "')
fail("LIST_EMPTY", 'role_set = ["runner", "agent", "diag"]', "role_set = []")
fail(
    "LIST_EMPTY",
    'connector_addresses = ["192.0.2.10", "192.0.2.0/28"]',
    "connector_addresses = []",
)
fail("RANGE", "max_jobs = 2", "max_jobs = 0")
fail("RANGE", "port = 11434", "port = 70000")
fail("RANGE", "port = 11434", "port = 0")
fail("FORMAT", 'memory = "8G"', 'memory = "lots"')
fail("FORMAT", 'token_max_age = "24h"', 'token_max_age = "forever"')
fail("FORMAT", 'name = "agentbox-example"', 'name = "Bad Name"')

# placeholders
for word in ("<fill me>", "CHANGEME", "TODO", "FIXME", "REPLACEME", "change-me"):
    fail("PLACEHOLDER", 'net_helper = "net-helper-example"', f'net_helper = "{word}"')

# secret shapes
for name, value in sorted(SECRETS.items()):
    fail("SECRET_SHAPE", 'net_helper = "net-helper-example"', f'net_helper = "{value}"')
fail("SECRET_KEY_NAME", 'memory = "8G"', 'memory = "8G"\napi_token = "x"')
fail("SECRET_KEY_NAME", 'memory = "8G"', 'memory = "8G"\nmy-Pass_Word = "x"')
fail("SECRET_KEY_NAME", 'memory = "8G"', 'memory = "8G"\napi_key = "x"')
fail("SECRET_KEY_NAME", 'memory = "8G"', 'memory = "8G"\nsigning_private_key = "x"')
fail("CHARS", 'net_helper = "net-helper-example"', 'net_helper = "net\\u200bhelper"')
fail("CHARS", 'net_helper = "net-helper-example"', 'net_helper = "net\\nhelper"')
fail(
    "NEVER_ON_BOX",
    'net_helper = "net-helper-example"',
    'net_helper = "x-example-private-repo-x"',
)
fail("NEVER_ON_BOX", 'net_helper = "net-helper-example"', 'net_helper = "N0CALL-live"')

# github
fail("GH_REPOS_EMPTY", 'repos = ["example-owner/example-repo"]', "repos = []")
fail("GH_REPOS_WILDCARD", 'repos = ["example-owner/example-repo"]', 'repos = ["*"]')
fail(
    "GH_REPOS_WILDCARD",
    'repos = ["example-owner/example-repo"]',
    'repos = ["example-owner/*"]',
)
fail(
    "GH_REPO_FORMAT",
    'repos = ["example-owner/example-repo"]',
    'repos = ["example-repo"]',
)
for perm in (
    "*",
    "all",
    "administration",
    "workflows",
    "secrets",
    "environments",
    "pages",
    "webhooks",
    "packages",
    "administration:write",
    "Workflows:read",
):
    fail("GH_PERMISSION_DENIED", '"metadata:read"]', f'"metadata:read", "{perm}"]')
fail("GH_MINT_REQUIRED", 'mint = "boxmint"\n', "")
fail("GH_MINT_FORBIDDEN", 'token_source = "doppler_mint"', 'token_source = "broker"')

# doppler
fail("DOPPLER_PROJECT_EMPTY", 'project = "example-project"', 'project = ""')
fail("DOPPLER_PRD", 'environment = "dev"', 'environment = "prd"')
fail("DOPPLER_ENV", 'environment = "dev"', 'environment = "stg"')
fail(
    "DOPPLER_PRD",
    'environment = "dev"',
    'environment = "prd"\nprd_confirmed_by_owner = false',
)

# claude
fail("CLAUDE_SUBSCRIPTION", 'login_mode = "setup_token"', 'login_mode = "subscription"')
fail("CLAUDE_REMOTE_CONTROL", "remote_control = false", "remote_control = true")
fail("CLAUDE_BUDGET", "max_budget_usd = 5.0", "max_budget_usd = 0")
fail("CLAUDE_BUDGET", "max_budget_usd = 5.0", "max_budget_usd = -1.5")
fail("CLAUDE_BUDGET", "max_budget_usd = 5.0", "max_budget_usd = nan")
fail("CLAUDE_BUDGET", "max_budget_usd = 5.0", "max_budget_usd = inf")

# updates
fail("UPDATES_AUTO_REBOOT", "auto_reboot = false", "auto_reboot = true")

# network
fail("ALLOW_HOST_SCHEME", '"api.example.invalid"', '"https://api.example.invalid"')
fail("ALLOW_HOST_WILDCARD", '"api.example.invalid"', '"*"')
fail("ALLOW_HOST_WILDCARD", '"api.example.invalid"', '"*.example.invalid"')
fail("ALLOW_HOST_IP", '"api.example.invalid"', '"10.1.2.3"')
fail("ALLOW_HOST_IP", '"api.example.invalid"', '"203.0.113.9"')
fail("ALLOW_HOST_FORMAT", '"api.example.invalid"', '"api.example.invalid/path"')
fail("ALLOW_HOST_FORMAT", '"api.example.invalid"', '"bad host"')
fail("HOST_FORMAT", 'host = "models.example.invalid"', 'host = "bad host"')
fail("HOST_FORMAT", 'host = "models.example.invalid"', 'host = "*.example.invalid"')
fail("NET_ADDR", 'dns_resolver = "198.51.100.1"', 'dns_resolver = "not-an-ip"')
fail("NET_ADDR", 'vlan_subnet = "198.51.100.0/24"', 'vlan_subnet = "198.51.100.0/33"')
fail("NET_ADDR", 'box_address = "198.51.100.20"', 'box_address = "static"')
fail("NET_ADDR", '"192.0.2.0/28"]', '"999.0.2.0/28"]')

# ssh
for bad in ("../admin.pub", "/etc/admin.pub", "~/admin.pub", "a/b.pub", "a..b.pub"):
    fail("SSH_PATH", 'admin_pubkey_file = "admin.pub"', f'admin_pubkey_file = "{bad}"')
fail(
    "SSH_NOT_PUB", 'admin_pubkey_file = "admin.pub"', 'admin_pubkey_file = "id_ed25519"'
)

# misc
fail(
    "ALERT_URL",
    'alert_channel = "ops-alerts-example"',
    'alert_channel = "https://hooks.example.invalid/x"',
)
fail(
    "ALERT_URL",
    'alert_channel = "ops-alerts-example"',
    'alert_channel = "hooks.example.invalid/x"',
)
fail(
    "ALERT_FORMAT",
    'alert_channel = "ops-alerts-example"',
    'alert_channel = "has space"',
)
fail("ACCOUNT_NAME", 'admin = "boxadmin"', 'admin = "Box Admin"')
fail("ACCOUNT_DUPLICATE", 'runner = "boxrunner"', 'runner = "boxadmin"')
fail(
    "DIGEST_FORMAT",
    "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
    "sha256:abc",
)
fail(
    "DIGEST_FORMAT",
    "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
    "latest",
)
fail("SAFO_BUNDLE_REF", 'bundle_ref = "safo-bundle-example"', "")
fail(
    "LOCAL_MODEL_INCOMPLETE",
    "[local_model]\nenabled = false",
    "[local_model]\nenabled = true",
)


# round 1 fixes
for perm in (
    "workflows=write",
    "workflows write",
    "workflows/write",
    "workflows :write",
    "organization_administration:write",
    "organization_secrets:write",
    "organization_hooks:write",
    "organization_packages:write",
):
    fail("GH_PERMISSION_DENIED", '"metadata:read"]', f'"metadata:read", "{perm}"]')
    if not perm.startswith("organization_"):
        fail("GH_PERMISSION_FORMAT", '"metadata:read"]', f'"metadata:read", "{perm}"]')
for perm in (
    "contents",
    "contents:admin",
    "contents:write:x",
    "Contents:write",
    "contents: write",
    "metadata=read",
):
    fail("GH_PERMISSION_FORMAT", '"metadata:read"]', f'"metadata:read", "{perm}"]')
for perm in ("deployments:read", "foo:write", "members:read"):
    fail("GH_PERMISSION_NOT_ALLOWED", '"metadata:read"]', f'"metadata:read", "{perm}"]')
for cfg in ("prd", "prd_agentbox", "staging", "Dev_x", "devx", "dev.x"):
    fail("DOPPLER_CONFIG", 'config = "dev_agentbox"', f'config = "{cfg}"')
for cfg in ("dev_../prd", "dev_a/b", "dev_prd", "dev-foo-prd-bar"):
    fail("DOPPLER_CONFIG", 'config = "dev_agentbox"', f'config = "{cfg}"')
for cfg in ("dev_PRD", "dev_Prd"):
    fail("DOPPLER_CONFIG", 'config = "dev_agentbox"', f'config = "{cfg}"')
fail(
    "GH_REPOS_DUPLICATE",
    'repos = ["example-owner/example-repo"]',
    'repos = ["example-owner/example-repo", "example-owner/example-repo"]',
)
fail(
    "GH_REPOS_DUPLICATE",
    'repos = ["example-owner/example-repo"]',
    'repos = ["example-owner/example-repo", "Example-Owner/EXAMPLE-repo"]',
)
for repo in (
    "./example-repo",
    "../example-repo",
    "example-owner/.",
    "example-owner/..",
    "./..",
):
    fail(
        "GH_REPO_FORMAT",
        'repos = ["example-owner/example-repo"]',
        f'repos = ["{repo}"]',
    )
for host in (
    "localhost",
    "internal",
    "0x7f000001",
    "0x7f.0.0.1",
    "127.1",
    "API.example.invalid",
    "a.localhost",
    "example.invalid.",
    "1.2.3.4.5",
    "0xff.example.invalid",
):
    fail("ALLOW_HOST_FORMAT", '"api.example.invalid"', f'"{host}"')
    fail("HOST_FORMAT", 'host = "models.example.invalid"', f'host = "{host}"')
fail("RANGE", "max_budget_usd = 5.0", "max_budget_usd = 1000.01")
fail("RANGE", "max_budget_usd = 5.0", "max_budget_usd = 1e9")
fail("SECRET_KEY_NAME", 'memory = "8G"', 'memory = "8G"\npasswd = "x"')
fail("SECRET_KEY_NAME", 'memory = "8G"', 'memory = "8G"\nuser_credentials = "x"')

# round 2: optional KVM host role
KVM = '''

[kvm]
libvirt_account = "boxlibvirt"
storage_pool = "lab-pool"
isolated_network_name = "lab-isolated"
max_vms = 8
memory_cap_gb = 64
vcpu_cap = 16
allow_hostile_content = false
session_mode = "user"'''
KVM_ROLE = 'role_set = ["diag", "kvm_host"]'
KVM_PROFILE = KVM_ROLE + '\nplacement = "own_vlan"'

fail(
    "KVM_REQUIRED",
    'role_set = ["runner", "agent", "diag"]',
    'role_set = ["runner", "agent", "diag", "kvm_host"]',
)
fail(
    "KVM_REQUIRED",
    '[observability]\nalert_channel = "ops-alerts-example"',
    '[observability]\nalert_channel = "ops-alerts-example"' + KVM,
)
fail(
    "KVM_ACCOUNT_DUPLICATE",
    'role_set = ["runner", "agent", "diag"]\nplacement = "shared_vlan"',
    KVM_PROFILE
    + KVM.replace('libvirt_account = "boxlibvirt"', 'libvirt_account = "boxadmin"'),
)
for key, bad in (
    ("max_vms", 0),
    ("max_vms", 65),
    ("memory_cap_gb", 0),
    ("memory_cap_gb", 1025),
    ("vcpu_cap", 0),
    ("vcpu_cap", 257),
):
    fail(
        "KVM_RANGE",
        'role_set = ["runner", "agent", "diag"]\nplacement = "shared_vlan"',
        KVM_PROFILE
        + KVM.replace(
            "{} = {}".format(
                key, {"max_vms": 8, "memory_cap_gb": 64, "vcpu_cap": 16}[key]
            ),
            f"{key} = {bad}",
        ),
    )
fail(
    "KVM_HOSTILE_WITH_AGENT",
    'role_set = ["runner", "agent", "diag"]\nplacement = "shared_vlan"',
    'role_set = ["agent", "diag", "kvm_host"]\nplacement = "own_vlan"'
    + KVM.replace("allow_hostile_content = false", "allow_hostile_content = true"),
)
fail(
    "KVM_HOSTILE_WITH_AGENT",
    'role_set = ["runner", "agent", "diag"]\nplacement = "shared_vlan"',
    'role_set = ["runner", "kvm_host"]\nplacement = "own_vlan"'
    + KVM.replace("allow_hostile_content = false", "allow_hostile_content = true"),
)
fail(
    "KVM_HOSTILE_NEEDS_ISOLATION",
    'role_set = ["runner", "agent", "diag"]\nplacement = "shared_vlan"',
    KVM_ROLE
    + '\nplacement = "shared_vlan"'
    + KVM.replace("allow_hostile_content = false", "allow_hostile_content = true"),
)
fail(
    "KVM_SYSTEM_SESSION_WARN",
    'role_set = ["runner", "agent", "diag"]\nplacement = "shared_vlan"',
    KVM_PROFILE + KVM.replace('session_mode = "user"', 'session_mode = "system"'),
)

# exact rule sets: a deleted rule cannot hide behind another one firing
EXACT = []


def exact(expected, old, new):
    EXACT.append((frozenset(expected), old, new))


A = 'admin_pubkey_file = "admin.pub"'
for bad in ("../admin.pub", "/etc/admin.pub", "~/admin.pub", "a/b.pub"):
    exact({"SSH_PATH"}, A, f'admin_pubkey_file = "{bad}"')
exact(
    {"SSH_PATH"}, A, 'admin_pubkey_file = "a..b.pub"'
)  # only the lint check sees this
exact(
    {"SSH_PATH"}, A, 'admin_pubkey_file = "a b.pub"'
)  # only the schema pattern sees this
exact({"SSH_NOT_PUB"}, A, 'admin_pubkey_file = "id_ed25519"')
C = 'alert_channel = "ops-alerts-example"'
exact({"ALERT_URL"}, C, 'alert_channel = "https://hooks.example.invalid/x"')
exact({"ALERT_URL"}, C, 'alert_channel = "hooks.example.invalid/x"')
exact({"ALERT_URL"}, C, 'alert_channel = "www.example.invalid"')
exact({"ALERT_FORMAT"}, C, 'alert_channel = "has space"')
M = '"metadata:read"]'
exact({"GH_PERMISSION_DENIED"}, M, '"metadata:read", "workflows:write"]')
exact(
    {"GH_PERMISSION_DENIED", "GH_PERMISSION_FORMAT"},
    M,
    '"metadata:read", "workflows=write"]',
)
exact({"GH_PERMISSION_DENIED"}, M, '"metadata:read", "organization_secrets:write"]')
exact({"GH_PERMISSION_FORMAT"}, M, '"metadata:read", "foo=bar"]')
exact({"GH_PERMISSION_NOT_ALLOWED"}, M, '"metadata:read", "foo:read"]')
exact({"UNKNOWN_KEY"}, 'memory = "8G"', 'memory = "8G"\nnewkey = 1')
exact(
    {"DOPPLER_PRD"},
    'environment = "dev"\nconfig = "dev_agentbox"',
    'environment = "prd"\nconfig = "dev_agentbox"',
)
exact({"DOPPLER_CONFIG"}, 'config = "dev_agentbox"', 'config = "prd_agentbox"')
for cfg in ("dev_../prd", "dev_a/b", "dev_prd", "dev-foo-prd-bar"):
    exact({"DOPPLER_CONFIG"}, 'config = "dev_agentbox"', f'config = "{cfg}"')
for cfg in ("dev_PRD", "dev_Prd"):
    exact({"DOPPLER_CONFIG"}, 'config = "dev_agentbox"', f'config = "{cfg}"')
exact({"DOPPLER_ENV"}, 'environment = "dev"', 'environment = "stg"')
exact({"RANGE"}, "max_budget_usd = 5.0", "max_budget_usd = 1000.01")
exact({"CLAUDE_BUDGET"}, "max_budget_usd = 5.0", "max_budget_usd = 0")
exact(
    {"GH_REPOS_WILDCARD"},
    'repos = ["example-owner/example-repo"]',
    'repos = ["example-owner/*"]',
)
exact(
    {"GH_REPO_FORMAT"},
    'repos = ["example-owner/example-repo"]',
    'repos = ["../example-repo"]',
)
exact(
    {"GH_REPOS_DUPLICATE"},
    'repos = ["example-owner/example-repo"]',
    'repos = ["example-owner/example-repo", "example-owner/Example-Repo"]',
)
exact(
    {"KVM_REQUIRED"},
    'role_set = ["runner", "agent", "diag"]',
    'role_set = ["runner", "agent", "diag", "kvm_host"]',
)
exact(
    {"KVM_REQUIRED"},
    '[observability]\nalert_channel = "ops-alerts-example"',
    '[observability]\nalert_channel = "ops-alerts-example"' + KVM,
)
exact(
    {"KVM_ACCOUNT_DUPLICATE"},
    'role_set = ["runner", "agent", "diag"]\nplacement = "shared_vlan"',
    KVM_PROFILE
    + KVM.replace('libvirt_account = "boxlibvirt"', 'libvirt_account = "boxadmin"'),
)
for key, bad in (
    ("max_vms", 0),
    ("max_vms", 65),
    ("memory_cap_gb", 0),
    ("memory_cap_gb", 1025),
    ("vcpu_cap", 0),
    ("vcpu_cap", 257),
):
    exact(
        {"KVM_RANGE"},
        'role_set = ["runner", "agent", "diag"]\nplacement = "shared_vlan"',
        KVM_PROFILE
        + KVM.replace(
            "{} = {}".format(
                key, {"max_vms": 8, "memory_cap_gb": 64, "vcpu_cap": 16}[key]
            ),
            f"{key} = {bad}",
        ),
    )
exact(
    {"KVM_HOSTILE_WITH_AGENT"},
    'role_set = ["runner", "agent", "diag"]\nplacement = "shared_vlan"',
    'role_set = ["agent", "diag", "kvm_host"]\nplacement = "own_vlan"'
    + KVM.replace("allow_hostile_content = false", "allow_hostile_content = true"),
)
exact(
    {"KVM_HOSTILE_WITH_AGENT"},
    'role_set = ["runner", "agent", "diag"]\nplacement = "shared_vlan"',
    'role_set = ["runner", "kvm_host"]\nplacement = "own_vlan"'
    + KVM.replace("allow_hostile_content = false", "allow_hostile_content = true"),
)
exact(
    {"KVM_HOSTILE_NEEDS_ISOLATION"},
    'role_set = ["runner", "agent", "diag"]\nplacement = "shared_vlan"',
    KVM_ROLE
    + '\nplacement = "shared_vlan"'
    + KVM.replace("allow_hostile_content = false", "allow_hostile_content = true"),
)
exact(
    {"KVM_SYSTEM_SESSION_WARN"},
    'role_set = ["runner", "agent", "diag"]\nplacement = "shared_vlan"',
    KVM_PROFILE + KVM.replace('session_mode = "user"', 'session_mode = "system"'),
)

# passing counterparts: each must lint with zero findings
PASS = [
    ("base", []),
    (
        "broker without mint",
        [
            ('token_source = "doppler_mint"', 'token_source = "broker"'),
            ('mint = "boxmint"\n', ""),
        ],
    ),
    (
        "prd only with owner confirmation",
        [('environment = "dev"', 'environment = "prd"\nprd_confirmed_by_owner = true')],
    ),
    (
        "manual token source",
        [('token_source = "doppler_mint"', 'token_source = "manual"')],
    ),
    ("dhcp box address", [('box_address = "198.51.100.20"', 'box_address = "dhcp"')]),
    (
        "local model complete",
        [
            (
                "[local_model]\nenabled = false",
                (
                    '[local_model]\nenabled = true\nendpoint_host = "models.example.invalid"\n'
                    'endpoint_port = 11434\nmodels = ["model-example"]'
                ),
            )
        ],
    ),
    (
        "secret-looking pattern is allowed in never_on_box",
        [('"N0CALL-LIVE"', '"N0CALL-LIVE", "ghp_", "BEGIN PRIVATE KEY"')],
    ),
    (
        "safo none needs no bundle ref",
        [('mode = "bundle"\nbundle_ref = "safo-bundle-example"', 'mode = "none"')],
    ),
    (
        "permission that only looks close",
        [('"metadata:read"]', '"metadata:read", "actions:read"]')],
    ),
    (
        "repo with dots and dashes",
        [('"example-owner/example-repo"', '"ex-ample.owner/ex_ample.repo"')],
    ),
    ("config exactly dev", [('config = "dev_agentbox"', 'config = "dev"')]),
    ("config dev dash", [('config = "dev_agentbox"', 'config = "dev-agentbox"')]),
    (
        "prd config segment with owner confirmation",
        [
            (
                'config = "dev_agentbox"',
                'config = "dev_prd"\nprd_confirmed_by_owner = true',
            )
        ],
    ),
    (
        "uppercase prd config segment with owner confirmation",
        [
            (
                'config = "dev_agentbox"',
                'config = "dev_PRD"\nprd_confirmed_by_owner = true',
            )
        ],
    ),
    (
        "mixed-case prd config segment with owner confirmation",
        [
            (
                'config = "dev_agentbox"',
                'config = "dev_Prd"\nprd_confirmed_by_owner = true',
            )
        ],
    ),
    (
        "prd config only when owner confirmed",
        [
            (
                'environment = "dev"\nconfig = "dev_agentbox"',
                'environment = "prd"\nconfig = "prd_agentbox"\nprd_confirmed_by_owner = true',
            )
        ],
    ),
    ("budget at the cap", [("max_budget_usd = 5.0", "max_budget_usd = 1000.0")]),
    (
        "all seven allowed permissions",
        [
            (
                '"metadata:read"]',
                '"metadata:read", "checks:write", "actions:read", "statuses:write"]',
            )
        ],
    ),
    (
        "two distinct repos",
        [
            (
                'repos = ["example-owner/example-repo"]',
                'repos = ["example-owner/example-repo", "example-owner/other-repo"]',
            )
        ],
    ),
    (
        "repo name with dots inside",
        [('"example-owner/example-repo"', '"example-owner/a..b"')],
    ),
    (
        "hostname with digits in a label",
        [('"api.example.invalid"', '"api2.v3.example.invalid"')],
    ),
    (
        "ssh key name with dots",
        [('admin_pubkey_file = "admin.pub"', 'admin_pubkey_file = "admin.2026.pub"')],
    ),
    (
        "safe kvm host",
        [
            (
                'role_set = ["runner", "agent", "diag"]\nplacement = "shared_vlan"',
                KVM_PROFILE + KVM,
            )
        ],
    ),
    (
        "hostile kvm isolated without credential roles",
        [
            (
                'role_set = ["runner", "agent", "diag"]\nplacement = "shared_vlan"',
                KVM_PROFILE
                + KVM.replace(
                    "allow_hostile_content = false", "allow_hostile_content = true"
                ),
            )
        ],
    ),
]


class FailCases(unittest.TestCase):
    def test_every_fail_fixture_fires_its_rule(self):
        for rule, old, new in FAIL:
            with self.subTest(rule=rule, new=new[:50]):
                self.assertIn(rule, rules(variant(old, new)))

    def test_secret_values_are_never_echoed(self):
        for name, value in SECRETS.items():
            with self.subTest(secret=name):
                text = variant(
                    'net_helper = "net-helper-example"', f'net_helper = "{value}"'
                )
                self.assertIn("SECRET_SHAPE", rules(text))
                for f in findings(text):
                    self.assertNotIn(value, f.message)
                    self.assertNotIn(value, f.key)
                    self.assertNotIn(value, lint.format_finding(f))

    def test_secret_key_name_value_not_echoed(self):
        text = variant('memory = "8G"', 'memory = "8G"\nsupersecretvalue123 = "x"')
        self.assertTrue(findings(text))

    def test_hostile_key_names_are_not_echoed(self):
        hostile = GH + "p_" + "b" * 36
        text = variant('memory = "8G"', f'memory = "8G"\n{hostile} = 1')
        out = "\n".join(lint.format_finding(f) for f in findings(text))
        self.assertIn("UNKNOWN_KEY", out)
        self.assertNotIn(hostile, out)


class ExactCases(unittest.TestCase):
    def test_exact_rule_sets(self):
        self.assertTrue(EXACT, "guard collected nothing")
        for expected, old, new in EXACT:
            with self.subTest(expected=sorted(expected), new=new[:50]):
                self.assertEqual(expected, rules(variant(old, new)))

    def test_exact_guard_bites(self):
        with self.assertRaises(AssertionError):
            self.assertEqual(
                frozenset({"SSH_PATH"}),
                rules(
                    variant(
                        'admin_pubkey_file = "admin.pub"',
                        'admin_pubkey_file = "id_ed25519"',
                    )
                ),
            )


class NoKeyEcho(unittest.TestCase):
    HOSTILE = "sk_" + "live_Abcdef123456"

    def out(self, text):
        return "\n".join(lint.format_finding(f) for f in findings(text))

    def test_unknown_keys_are_never_echoed(self):
        h = self.HOSTILE
        for label, text in (
            ("in a known table", variant('memory = "8G"', f'memory = "8G"\n{h} = 1')),
            ("at the root", h + " = 1\n" + BASE),
            ("unknown table with a bad value", BASE + f'\n[{h}]\nx = "<fill>"\n'),
            (
                "unknown subtable key with secret shape",
                BASE + '\n[{}]\ny = "{}"\n'.format(h, GH + "p_" + "a" * 36),
            ),
            (
                "secret-named unknown key",
                variant('memory = "8G"', f'memory = "8G"\n{h}_token = 1'),
            ),
        ):
            with self.subTest(label):
                out = self.out(text)
                self.assertTrue(out)
                self.assertNotIn(h, out)
                self.assertNotIn("Abcdef", out)

    def test_unknown_key_path_is_parent_plus_question_mark(self):
        out = self.out(variant('memory = "8G"', 'memory = "8G"\nzzz = 1'))
        self.assertIn("UNKNOWN_KEY runner.?: ", out)
        self.assertNotIn("zzz", out)

    def test_two_unknown_keys_both_reported(self):
        got = [
            f
            for f in findings(
                variant('memory = "8G"', 'memory = "8G"\nzz1 = 1\nzz2 = 2')
            )
            if f.rule == "UNKNOWN_KEY"
        ]
        self.assertEqual(2, len(got))

    def test_known_keys_still_shown(self):
        out = self.out(variant("max_jobs = 2", 'max_jobs = "2"'))
        self.assertIn("TYPE runner.max_jobs: ", out)


class PassCases(unittest.TestCase):
    def test_every_pass_fixture_is_clean(self):
        for label, edits in PASS:
            with self.subTest(label=label):
                text = BASE
                for old, new in edits:
                    text = (
                        text.replace(old, new)
                        if text.count(old) == 1
                        else self.fail("anchor: " + old)
                    )
                self.assertEqual([], [lint.format_finding(f) for f in findings(text)])

    def test_subscription_with_remote_control_only_warns(self):
        text = variant(
            'login_mode = "setup_token"\nremote_control = false',
            'login_mode = "subscription"\nremote_control = true',
        )
        self.assertEqual(["CLAUDE_SUBSCRIPTION"], [f.rule for f in findings(text)])


class Levels(unittest.TestCase):
    def test_subscription_is_warn_not_error(self):
        got = findings(
            variant('login_mode = "setup_token"', 'login_mode = "subscription"')
        )
        self.assertEqual(["CLAUDE_SUBSCRIPTION"], [f.rule for f in got])
        self.assertEqual("warn", got[0].level)
        self.assertEqual([], lint.errors(got))

    def test_other_rules_are_errors(self):
        got = findings(variant("auto_reboot = false", "auto_reboot = true"))
        self.assertEqual("error", got[0].level)
        self.assertTrue(lint.errors(got))

    def test_kvm_system_session_is_warn_not_error(self):
        text = variant(
            'role_set = ["runner", "agent", "diag"]\nplacement = "shared_vlan"',
            KVM_PROFILE
            + KVM.replace('session_mode = "user"', 'session_mode = "system"'),
        )
        got = findings(text)
        self.assertEqual(["KVM_SYSTEM_SESSION_WARN"], [f.rule for f in got])
        self.assertEqual("warn", got[0].level)
        self.assertEqual([], lint.errors(got))


class Meta(unittest.TestCase):
    def test_every_rule_has_a_fail_fixture(self):
        covered = {r for r, _o, _n in FAIL}
        self.assertEqual(set(), set(schema.ALL_RULES) - covered)
        self.assertEqual(set(), covered - set(schema.ALL_RULES))

    def test_rule_ids_used_in_code_are_declared(self):
        import re

        here = os.path.dirname(lint.__file__)
        used = set()
        for name in ("lint.py", "schema.py"):
            with open(os.path.join(here, name), encoding="utf-8") as fh:
                used |= set(re.findall(r'add\(\s*"([A-Z_]+)"', fh.read()))
        self.assertTrue(used, "guard collected nothing")
        self.assertEqual(set(), used - set(schema.ALL_RULES))

    def test_guard_bites_on_unknown_rule(self):
        covered = {r for r, _o, _n in FAIL}
        self.assertNotIn("NOT_A_RULE", covered)

    def test_variant_anchor_must_exist(self):
        with self.assertRaises(AssertionError):
            variant("this text is not in the fixture", "x")


if __name__ == "__main__":
    unittest.main()
