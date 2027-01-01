# SPDX-License-Identifier: Apache-2.0
"""Box profile schema: the allowed keys, their types and per-key limits.

Structural checking only (unknown, missing, wrong type, enum, range, format,
empty). Cross-field and content rules live in lint.py. Messages never contain
profile values, only key paths and schema constants.
"""

import re

# Every rule id the linter can emit. tests/test_rules.py requires a failing
# fixture for each one.
ALL_RULES = (
    # structure
    "UNKNOWN_KEY",
    "MISSING_KEY",
    "TYPE",
    "ENUM",
    "EMPTY_VALUE",
    "LIST_EMPTY",
    "RANGE",
    "FORMAT",
    # content
    "PLACEHOLDER",
    "SECRET_SHAPE",
    "SECRET_KEY_NAME",
    "CHARS",
    "NEVER_ON_BOX",
    # github
    "GH_REPOS_EMPTY",
    "GH_REPOS_WILDCARD",
    "GH_REPO_FORMAT",
    "GH_PERMISSION_DENIED",
    "GH_PERMISSION_FORMAT",
    "GH_PERMISSION_NOT_ALLOWED",
    "GH_REPOS_DUPLICATE",
    "GH_MINT_REQUIRED",
    "GH_MINT_FORBIDDEN",
    # doppler
    "DOPPLER_PROJECT_EMPTY",
    "DOPPLER_PRD",
    "DOPPLER_CONFIG",
    "DOPPLER_ENV",
    # claude and updates
    "CLAUDE_SUBSCRIPTION",
    "CLAUDE_REMOTE_CONTROL",
    "CLAUDE_BUDGET",
    "UPDATES_AUTO_REBOOT",
    # network
    "ALLOW_HOST_SCHEME",
    "ALLOW_HOST_WILDCARD",
    "ALLOW_HOST_IP",
    "ALLOW_HOST_FORMAT",
    "HOST_FORMAT",
    "NET_ADDR",
    # ssh, alerts, accounts, image, safo, local model
    "SSH_PATH",
    "SSH_NOT_PUB",
    "ALERT_URL",
    "ALERT_FORMAT",
    "ACCOUNT_NAME",
    "ACCOUNT_DUPLICATE",
    "DIGEST_FORMAT",
    "SAFO_BUNDLE_REF",
    "LOCAL_MODEL_INCOMPLETE",
    # kvm
    "KVM_REQUIRED",
    "KVM_ACCOUNT_DUPLICATE",
    "KVM_RANGE",
    "KVM_HOSTILE_WITH_AGENT",
    "KVM_HOSTILE_NEEDS_ISOLATION",
    "KVM_SYSTEM_SESSION_WARN",
)

# Rules reported as warnings: printed, but they do not fail the lint.
WARN_RULES = frozenset({"CLAUDE_SUBSCRIPTION", "KVM_SYSTEM_SESSION_WARN"})

# Keys whose names contain a secret-looking word but are plain settings.
SECRET_NAME_EXEMPT = frozenset(
    {("doppler", "token_max_age"), ("github", "token_source")}
)


class Field:
    __slots__ = (
        "empty_rule",
        "enum",
        "fields",
        "item",
        "kind",
        "maxv",
        "minv",
        "nonempty",
        "pattern",
        "required",
    )

    def __init__(
        self,
        kind,
        required=True,
        enum=None,
        fields=None,
        item=None,
        minv=None,
        maxv=None,
        empty_rule="EMPTY_VALUE",
        pattern=None,
        nonempty=False,
    ):
        self.kind = kind
        self.required = required
        self.enum = enum
        self.fields = fields
        self.item = item
        self.minv = minv
        self.maxv = maxv
        self.empty_rule = empty_rule
        self.pattern = pattern  # (compiled regex, rule id) or None
        self.nonempty = nonempty


def S(required=True, enum=None, pattern=None, empty_rule="EMPTY_VALUE"):
    return Field("str", required, enum=enum, pattern=pattern, empty_rule=empty_rule)


def I(required=True, minv=None, maxv=None):
    return Field("int", required, minv=minv, maxv=maxv)


def B(required=True):
    return Field("bool", required)


def N(required=True):
    return Field("num", required)


def L(item, required=True, nonempty=False, empty_rule="LIST_EMPTY"):
    return Field("list", required, item=item, nonempty=nonempty, empty_rule=empty_rule)


def T(fields, required=True):
    return Field("table", required, fields=fields)


def LT(fields, required=True):
    return Field("list_table", required, fields=fields)


def _rx(regex, rule):
    return (re.compile(regex), rule)


ACCOUNT = _rx(r"[a-z_][a-z0-9_-]{0,31}", "ACCOUNT_NAME")
NAME = _rx(r"[a-z][a-z0-9-]{0,62}", "FORMAT")
MEMORY = _rx(r"[1-9][0-9]{0,5}[MG]", "FORMAT")
DURATION = _rx(r"[1-9][0-9]{0,3}[mhd]", "FORMAT")
REF = _rx(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,63}", "FORMAT")
SSH_NAME = _rx(r"[A-Za-z0-9][A-Za-z0-9_.@+-]{0,127}", "SSH_PATH")
DIGEST = _rx(r"(?:[A-Za-z0-9._/-]{1,200}@)?sha256:[0-9a-f]{64}", "DIGEST_FORMAT")

SCHEMA = {
    "box": T(
        {
            "name": S(pattern=NAME),
            "role_set": L(
                S(enum=("runner", "agent", "diag", "local_model", "kvm_host")),
                nonempty=True,
            ),
            "placement": S(enum=("shared_vlan", "own_vlan")),
        }
    ),
    "accounts": T(
        {
            "admin": S(pattern=ACCOUNT),
            "runner": S(pattern=ACCOUNT),
            "agent": S(pattern=ACCOUNT),
            "diag": S(pattern=ACCOUNT),
            "mint": S(required=False, pattern=ACCOUNT),
        }
    ),
    "network": T(
        {
            "connector_addresses": L(S(), nonempty=True),
            "box_address": S(),
            "dns_resolver": S(),
            "vlan_subnet": S(),
            "agent_allow_hosts": L(S()),
            "named_private_hosts": LT(
                {
                    "host": S(),
                    "port": I(minv=1, maxv=65535),
                    "why": S(),
                }
            ),
        }
    ),
    "ssh": T(
        {
            "admin_pubkey_file": S(pattern=SSH_NAME),
            "runner_pubkey_file": S(pattern=SSH_NAME),
            "diag_pubkey_file": S(pattern=SSH_NAME),
            "agent_pubkey_file": S(pattern=SSH_NAME),
        }
    ),
    "disk": T(
        {
            "encrypted": B(),
            "unlock_method": S(enum=("manual", "host", "tpm", "remote")),
        }
    ),
    "updates": T(
        {
            "unattended": S(enum=("security",)),
            "auto_reboot": B(),
        }
    ),
    "runner": T(
        {
            "max_jobs": I(minv=1, maxv=64),
            "cpus": I(minv=1, maxv=256),
            "memory": S(pattern=MEMORY),
            "timeout_s": I(minv=1, maxv=86400),
            "net_helper": S(),
        }
    ),
    "image": T(
        {
            "pins": T(
                {
                    "uv_version": S(),
                    "base_image_digests": L(S(pattern=DIGEST), nonempty=True),
                    "chromium_version": S(),
                }
            ),
        }
    ),
    "claude": T(
        {
            "login_mode": S(enum=("subscription", "setup_token", "api_key")),
            "remote_control": B(required=False),
            "spawn_mode": S(enum=("worktree", "same-dir")),
            "max_budget_usd": N(),
            "schedule_mode": S(enum=("timers", "cloud_light", "both")),
        }
    ),
    "github": T(
        {
            "app_id": I(minv=1),
            "installation_id": I(minv=1),
            "repos": L(S(), nonempty=True, empty_rule="GH_REPOS_EMPTY"),
            "permissions": L(S(), nonempty=True),
            "token_source": S(enum=("broker", "doppler_mint", "manual")),
        }
    ),
    "doppler": T(
        {
            "project": S(empty_rule="DOPPLER_PROJECT_EMPTY"),
            "environment": S(),
            "config": S(),
            "token_max_age": S(pattern=DURATION),
            "prd_confirmed_by_owner": B(required=False),
        }
    ),
    "safo": T(
        {
            "mode": S(enum=("bundle", "full", "none")),
            "bundle_ref": S(required=False, pattern=REF),
        }
    ),
    "never_on_box": T({"patterns": L(S(), nonempty=True)}),
    "box_deny": T({"paths": L(S(), nonempty=True)}),
    "local_model": T(
        {
            "enabled": B(),
            "endpoint_host": S(required=False),
            "endpoint_port": I(required=False, minv=1, maxv=65535),
            "models": L(S(pattern=REF), required=False),
        }
    ),
    "kvm": T(
        {
            "libvirt_account": S(pattern=ACCOUNT),
            "storage_pool": S(pattern=NAME),
            "isolated_network_name": S(pattern=NAME),
            "max_vms": I(),
            "memory_cap_gb": I(),
            "vcpu_cap": I(),
            "allow_hostile_content": B(required=False),
            "session_mode": S(enum=("system", "user")),
        },
        required=False,
    ),
    "observability": T({"alert_channel": S()}),
}


def render_path(parts):
    """Render a key path for output. Only names that exist in SCHEMA are ever
    shown; any other key name (a typo, or something hostile) prints as `?`."""
    out = ""
    fields = SCHEMA
    for part in parts:
        if type(part) is int:
            out += f"[{part:d}]"
        elif fields is not None and part in fields:
            out += ("." if out else "") + part
            field = fields[part]
            fields = field.fields if field.kind in ("table", "list_table") else None
        else:
            out += ("." if out else "") + "?"
            fields = None
    return out


def check_structure(data, add):
    """Walk data against SCHEMA. `add(rule, parts, message)` records a finding."""
    _table(data, SCHEMA, (), add)


def _table(value, fields, parts, add):
    unknown = 0
    for key in value:
        if key not in fields:
            unknown += 1
            add(
                "UNKNOWN_KEY",
                parts + (key,),
                f"unknown key (name not shown), unknown entry {unknown:d} in this table",
            )
    for name, field in fields.items():
        if name not in value:
            if field.required:
                add("MISSING_KEY", parts + (name,), "required key is missing")
            continue
        _value(value[name], field, parts + (name,), add)


def _value(value, field, parts, add):
    kind = field.kind
    if kind == "table":
        if type(value) is not dict:
            add("TYPE", parts, "expected a table")
            return
        _table(value, field.fields, parts, add)
    elif kind == "list_table":
        if type(value) is not list:
            add("TYPE", parts, "expected an array of tables")
            return
        for i, item in enumerate(value):
            if type(item) is not dict:
                add("TYPE", parts + (i,), "expected a table")
            else:
                _table(item, field.fields, parts + (i,), add)
    elif kind == "list":
        if type(value) is not list:
            add("TYPE", parts, "expected an array")
            return
        if field.nonempty and not value:
            add(field.empty_rule, parts, "list must not be empty")
        for i, item in enumerate(value):
            _value(item, field.item, parts + (i,), add)
    elif kind == "str":
        if type(value) is not str:
            add("TYPE", parts, "expected a string")
            return
        if not value.strip():
            add(field.empty_rule, parts, "value must not be empty")
            return
        if field.enum is not None:
            if value not in field.enum:
                add("ENUM", parts, "must be one of: " + ", ".join(field.enum))
        elif field.pattern is not None and not field.pattern[0].fullmatch(value):
            add(field.pattern[1], parts, "value has the wrong format (value not shown)")
    elif kind == "int":
        if type(value) is not int:
            add("TYPE", parts, "expected an integer")
            return
        if (field.minv is not None and value < field.minv) or (
            field.maxv is not None and value > field.maxv
        ):
            add(
                "RANGE",
                parts,
                "integer out of range {}..{}".format(
                    field.minv, field.maxv if field.maxv is not None else "max"
                ),
            )
    elif kind == "bool":
        if type(value) is not bool:
            add("TYPE", parts, "expected true or false")
    elif kind == "num":
        if type(value) not in (int, float):
            add("TYPE", parts, "expected a number")
