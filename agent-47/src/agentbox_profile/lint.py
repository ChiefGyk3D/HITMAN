# SPDX-License-Identifier: Apache-2.0
"""Box profile loader and linter.

The profile is semi-trusted input. It is read through one hardened path
(regular file only, no symlink, byte cap, strict UTF-8), parsed with the
stdlib TOML parser (which rejects duplicate keys), then size-limited before
any rule sees it. The linter only looks at the names a profile holds; it never
opens a file or host named in it. Findings never contain profile values.
"""

import ipaddress
import math
import os
import re
import stat
import tomllib
import unicodedata
from dataclasses import dataclass

from . import schema

MAX_BYTES = 64 * 1024
MAX_DEPTH = 6  # containers, counting the root table
MAX_NODES = 4096  # keys plus values
MAX_ARRAY = 256
MAX_STRING = 512
MAX_KEY = 64
MAX_BUDGET_USD = 1000


class ProfileError(Exception):
    """The profile could not be read or parsed (CLI exit 2)."""


@dataclass(frozen=True)
class Finding:
    level: str  # "error" or "warn"
    rule: str
    key: str  # rendered, sanitized key path
    message: str


def format_finding(f):
    line = f"{f.rule} {f.key}: {f.message}"
    return "warn " + line if f.level == "warn" else line


def errors(findings):
    return [f for f in findings if f.level == "error"]


# ---------------------------------------------------------------- reading


def read_profile_bytes(path):
    if type(path) is not str:
        raise ProfileError("path must be a string")
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | getattr(os, "O_CLOEXEC", 0)
    try:
        fd = os.open(path, flags)
    except OSError as exc:
        raise ProfileError(
            "cannot open profile: %s" % (exc.strerror or "error")
        ) from None
    try:
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                raise ProfileError("profile is not a regular file")
            chunks, total = [], 0
            while total <= MAX_BYTES:
                chunk = os.read(fd, MAX_BYTES + 1 - total)
                if not chunk:
                    break
                chunks.append(chunk)
                total += len(chunk)
        except OSError as exc:
            raise ProfileError(
                "cannot read profile: %s" % (exc.strerror or "error")
            ) from None
    finally:
        os.close(fd)
    if total > MAX_BYTES:
        raise ProfileError(f"profile is larger than {MAX_BYTES:d} bytes")
    return b"".join(chunks)


def check_limits(data):
    """Hard caps on the parsed tree. Over a cap means refuse, not truncate."""
    stack = [(data, 1)]
    nodes = 0
    while stack:
        node, depth = stack.pop()
        if depth > MAX_DEPTH:
            raise ProfileError(f"profile nesting is deeper than {MAX_DEPTH:d}")
        if type(node) is dict:
            children = []
            for key, value in node.items():
                if len(key) > MAX_KEY:
                    raise ProfileError(f"a key is longer than {MAX_KEY:d} characters")
                children.append(value)
        elif type(node) is list:
            if len(node) > MAX_ARRAY:
                raise ProfileError(f"an array has more than {MAX_ARRAY:d} items")
            children = node
        else:
            continue
        for child in children:
            nodes += 1
            if type(child) is str:
                if len(child) > MAX_STRING:
                    raise ProfileError(
                        f"a string is longer than {MAX_STRING:d} characters"
                    )
            elif type(child) in (dict, list):
                stack.append((child, depth + 1))
        nodes += len(children) if type(node) is dict else 0
        if nodes > MAX_NODES:
            raise ProfileError(f"profile has more than {MAX_NODES:d} values")


def parse(text):
    try:
        data = tomllib.loads(text)
    except (tomllib.TOMLDecodeError, RecursionError, ValueError, OverflowError):
        # The parser message can quote the input, so it is withheld.
        raise ProfileError(
            "invalid TOML (duplicate keys count as invalid; details withheld)"
        ) from None
    check_limits(data)
    return data


def lint_file(path):
    raw = read_profile_bytes(path)
    try:
        text = raw.decode("utf-8", errors="strict")
    except UnicodeDecodeError:
        raise ProfileError("profile is not valid UTF-8") from None
    return lint_text(text)


def lint_text(text):
    return lint_data(parse(text))


# ---------------------------------------------------------------- content shapes

_SECRET_SHAPES = (
    ("a PEM private key header", re.compile(r"-----BEGIN [A-Z0-9 ]{0,40}PRIVATE KEY")),
    (
        "a GitHub token prefix",
        re.compile(r"(?<![A-Za-z0-9])(?:gh[pousr]_|github_pat_)"),
    ),
    ("an AWS access key id", re.compile(r"(?<![A-Z0-9])AKIA[A-Z0-9]{16}")),
    ("a Doppler token prefix", re.compile(r"(?<![A-Za-z0-9])dp\.(?:st|pt|sa|ct)\b")),
    ("a Slack token prefix", re.compile(r"xox[bp]-")),
    ("an Anthropic key prefix", re.compile(r"sk-ant-")),
    (
        "a JWT",
        re.compile(r"eyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}"),
    ),
    ("a URL with embedded credentials", re.compile(r"://[^/\s?#]*@")),
)
_LONG_RUNS = (
    ("a long hex run", re.compile(r"[0-9A-Fa-f]{40,}")),
    ("a long base64 run", re.compile(r"[A-Za-z0-9+/_-]{40,}")),
)
_PLACEHOLDER = re.compile(
    r"<[^<>\n]*>|\{\{[^{}]*\}\}|(?<![A-Za-z])(?:CHANGE[_-]?ME|TODO|FIXME|REPLACE[_-]?ME)(?![A-Za-z])",
    re.IGNORECASE,
)
_SECRET_NAME_WORDS = (
    "token",
    "secret",
    "password",
    "passwd",
    "credential",
    "apikey",
    "privatekey",
)


def secret_class(value, allow_long=False):
    """Name of the secret shape a string matches, or None. Never returns the value."""
    for name, rx in _SECRET_SHAPES:
        if rx.search(value):
            return name
    if not allow_long:
        for name, rx in _LONG_RUNS:
            if rx.search(value):
                return name
    return None


def _bad_chars(value):
    for ch in value:
        cat = unicodedata.category(ch)
        if cat in ("Cc", "Cf", "Zl", "Zp", "Co", "Cs", "Cn") or (
            cat == "Zs" and ch != " "
        ):
            return True
    return False


def _walk_values(node, parts=()):
    if type(node) is dict:
        for key, value in node.items():
            yield from _walk_values(value, parts + (key,))
    elif type(node) is list:
        for i, value in enumerate(node):
            yield from _walk_values(value, parts + (i,))
    elif type(node) is str:
        yield parts, node


def _walk_keys(node, parts=()):
    if type(node) is dict:
        for key, value in node.items():
            yield parts + (key,)
            yield from _walk_keys(value, parts + (key,))
    elif type(node) is list:
        for i, value in enumerate(node):
            yield from _walk_keys(value, parts + (i,))


def _get(data, *path):
    node = data
    for key in path:
        if type(node) is not dict or key not in node:
            return None
        node = node[key]
    return node


def _strs(value):
    """(index, string) for exact-str items of an exact list, else nothing."""
    if type(value) is not list:
        return []
    return [(i, v) for i, v in enumerate(value) if type(v) is str]


# ---------------------------------------------------------------- hosts

_LABEL = r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?"
_HOST = re.compile(rf"{_LABEL}(?:\.{_LABEL})*")


def _is_ip(value):
    try:
        ipaddress.ip_address(value.strip("[]"))
        return True
    except ValueError:
        return False


def _hostname_ok(value):
    """Lowercase dotted hostname only. No single labels, no localhost, no
    numeric or 0x-hex labels (they can spell an IP), no silent case folding."""
    if len(value) > 253 or value != value.lower() or _HOST.fullmatch(value) is None:
        return False
    labels = value.split(".")
    if len(labels) < 2 or labels[-1] == "localhost":
        return False
    return not any(label.isdigit() or label.startswith("0x") for label in labels)


def _allow_host_rule(value):
    if "://" in value:
        return "ALLOW_HOST_SCHEME", "entry must be a bare hostname, not a URL"
    if "*" in value:
        return "ALLOW_HOST_WILDCARD", "wildcards are not allowed"
    if _is_ip(value):
        return "ALLOW_HOST_IP", "IP literals are not allowed, name the host"
    if not _hostname_ok(value):
        return "ALLOW_HOST_FORMAT", "entry must be a bare hostname"
    return None


# ---------------------------------------------------------------- rules

_GH_DENIED = frozenset(
    {
        "administration",
        "workflows",
        "secrets",
        "environments",
        "pages",
        "webhooks",
        "repository_hooks",
        "packages",
    }
)
_GH_ALLOWED = frozenset(
    {
        "metadata",
        "contents",
        "pull_requests",
        "issues",
        "checks",
        "actions",
        "statuses",
    }
)
_DEV_CONFIG = re.compile(r"dev(?:[_-][A-Za-z0-9_-]+)?")
_REPO = re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+")
_ALERT_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,63}")


def lint_data(data):
    check_limits(data)
    out = []
    seen = set()

    def add(rule, parts, message):
        assert rule in schema.ALL_RULES, rule
        key = schema.render_path(parts)
        if (rule, key, message) in seen:
            return
        seen.add((rule, key, message))
        level = "warn" if rule in schema.WARN_RULES else "error"
        out.append(Finding(level, rule, key, message))

    schema.check_structure(data, add)
    _content_rules(data, add)
    _github_rules(data, add)
    _doppler_rules(data, add)
    _claude_rules(data, add)
    _network_rules(data, add)
    _ssh_rules(data, add)
    _kvm_rules(data, add)
    _misc_rules(data, add)
    out.sort(key=lambda f: (f.key, f.rule))
    return out


def _content_rules(data, add):
    for parts in _walk_keys(data):
        key = parts[-1]
        if type(key) is str:
            norm = key.lower().replace("_", "").replace("-", "")
            if (
                any(w in norm for w in _SECRET_NAME_WORDS)
                and parts not in schema.SECRET_NAME_EXEMPT
            ):
                add(
                    "SECRET_KEY_NAME",
                    parts,
                    "key name suggests a secret; the profile holds references, never values",
                )
    patterns = [
        p.casefold() for _i, p in _strs(_get(data, "never_on_box", "patterns")) if p
    ]
    for parts, value in _walk_values(data):
        in_patterns = parts[:2] == ("never_on_box", "patterns")
        in_deny = parts[:2] == ("box_deny", "paths")
        if _bad_chars(value):
            add(
                "CHARS",
                parts,
                "control, invisible or non-ASCII space character (value not shown)",
            )
        if _PLACEHOLDER.search(value):
            add("PLACEHOLDER", parts, "placeholder left in (value not shown)")
        if not in_patterns:
            digest_key = any(type(p) is str and "digest" in p for p in parts)
            cls = secret_class(value, allow_long=digest_key)
            if cls:
                add("SECRET_SHAPE", parts, f"value looks like {cls} (value not shown)")
        if not (in_patterns or in_deny):
            folded = value.casefold()
            for i, pat in enumerate(patterns):
                if pat in folded:
                    add(
                        "NEVER_ON_BOX",
                        parts,
                        f"value matches never_on_box.patterns[{i:d}] (value not shown)",
                    )
                    break


def _github_rules(data, add):
    seen_repos = {}
    for i, repo in _strs(_get(data, "github", "repos")):
        if "*" in repo or "?" in repo:
            add(
                "GH_REPOS_WILDCARD",
                ("github", "repos", i),
                "name repos explicitly; no wildcards",
            )
        elif repo.strip() and (
            not _REPO.fullmatch(repo) or any(c in (".", "..") for c in repo.split("/"))
        ):
            add(
                "GH_REPO_FORMAT",
                ("github", "repos", i),
                "expected owner/name, no '.' or '..' parts",
            )
        elif repo.strip():
            if repo.casefold() in seen_repos:
                add(
                    "GH_REPOS_DUPLICATE",
                    ("github", "repos", i),
                    f"repeats github.repos[{seen_repos[repo.casefold()]:d}] (names compare without case)",
                )
            else:
                seen_repos[repo.casefold()] = i
    for i, perm in _strs(_get(data, "github", "permissions")):
        where = ("github", "permissions", i)
        lead = re.match(r"[A-Za-z_]+", perm.strip())
        name = lead.group(0).lower() if lead else ""
        denied = (
            name in _GH_DENIED
            or name.startswith("organization_")
            or perm.strip() in ("*", "all")
        )
        shape = re.fullmatch(r"([a-z_]+):(read|write)", perm)
        if denied:
            add(
                "GH_PERMISSION_DENIED",
                where,
                "this permission is on the deny list for the box app",
            )
        if not shape:
            add(
                "GH_PERMISSION_FORMAT",
                where,
                "expected exactly name:read or name:write, lowercase",
            )
        elif not denied and shape.group(1) not in _GH_ALLOWED:
            add(
                "GH_PERMISSION_NOT_ALLOWED",
                where,
                "permission is not on the allow list ("
                + ", ".join(sorted(_GH_ALLOWED))
                + ")",
            )
    source = _get(data, "github", "token_source")
    accounts = _get(data, "accounts")
    if type(accounts) is dict:
        mint = accounts.get("mint")
        if source == "doppler_mint" and not (type(mint) is str and mint.strip()):
            add(
                "GH_MINT_REQUIRED",
                ("accounts", "mint"),
                "token_source doppler_mint requires accounts.mint",
            )
        if source == "broker" and "mint" in accounts:
            add(
                "GH_MINT_FORBIDDEN",
                ("accounts", "mint"),
                "token_source broker forbids accounts.mint",
            )
    elif source == "doppler_mint":
        add(
            "GH_MINT_REQUIRED",
            ("accounts", "mint"),
            "token_source doppler_mint requires accounts.mint",
        )


def _doppler_rules(data, add):
    env = _get(data, "doppler", "environment")
    if type(env) is str and env.strip():
        if env == "prd":
            if _get(data, "doppler", "prd_confirmed_by_owner") is not True:
                add(
                    "DOPPLER_PRD",
                    ("doppler", "environment"),
                    "prd needs the owner's explicit say-so; set doppler.prd_confirmed_by_owner "
                    "only after the owner has said so",
                )
        elif env != "dev":
            add("DOPPLER_ENV", ("doppler", "environment"), "environment must be dev")
    cfg = _get(data, "doppler", "config")
    if (
        type(cfg) is str
        and cfg.strip()
        and _get(data, "doppler", "prd_confirmed_by_owner") is not True
    ):
        has_prd_segment = "prd" in re.split(r"[_-]", cfg.casefold())
        if not _DEV_CONFIG.fullmatch(cfg) or has_prd_segment:
            add(
                "DOPPLER_CONFIG",
                ("doppler", "config"),
                "config must be dev or use dev-prefixed safe segments; prd segments need the "
                "owner's explicit confirmation (value not shown)",
            )


def _claude_rules(data, add):
    mode = _get(data, "claude", "login_mode")
    if mode == "subscription":
        add(
            "CLAUDE_SUBSCRIPTION",
            ("claude", "login_mode"),
            "subscription login has the widest blast radius (accepted for the pilot)",
        )
    if (
        _get(data, "claude", "remote_control") is True
        and type(mode) is str
        and mode != "subscription"
    ):
        add(
            "CLAUDE_REMOTE_CONTROL",
            ("claude", "remote_control"),
            "remote_control requires login_mode subscription",
        )
    budget = _get(data, "claude", "max_budget_usd")
    if type(budget) in (int, float) and not (math.isfinite(budget) and budget > 0):
        add(
            "CLAUDE_BUDGET",
            ("claude", "max_budget_usd"),
            "must be a finite number above 0",
        )
    elif type(budget) in (int, float) and budget > MAX_BUDGET_USD:
        add(
            "RANGE", ("claude", "max_budget_usd"), f"must not exceed {MAX_BUDGET_USD:d}"
        )
    if _get(data, "updates", "auto_reboot") is True:
        add(
            "UPDATES_AUTO_REBOOT",
            ("updates", "auto_reboot"),
            "auto_reboot must be false",
        )


def _net_ok(fn, value):
    try:
        fn(value)
        return True
    except ValueError:
        return False


def _network_rules(data, add):
    net = _get(data, "network")
    if type(net) is not dict:
        return
    for i, v in _strs(net.get("connector_addresses")):
        if v.strip() and not _net_ok(
            lambda s: ipaddress.ip_network(s, strict=False), v
        ):
            add(
                "NET_ADDR",
                ("network", "connector_addresses", i),
                "expected an IP address or CIDR",
            )
    box = net.get("box_address")
    if (
        type(box) is str
        and box.strip()
        and box != "dhcp"
        and not _net_ok(ipaddress.ip_interface, box)
    ):
        add(
            "NET_ADDR",
            ("network", "box_address"),
            'expected "dhcp", an IP address or CIDR',
        )
    dns = net.get("dns_resolver")
    if type(dns) is str and dns.strip() and not _net_ok(ipaddress.ip_address, dns):
        add("NET_ADDR", ("network", "dns_resolver"), "expected an IP address")
    vlan = net.get("vlan_subnet")
    if (
        type(vlan) is str
        and vlan.strip()
        and not _net_ok(lambda s: ipaddress.ip_network(s, strict=False), vlan)
    ):
        add("NET_ADDR", ("network", "vlan_subnet"), "expected a CIDR")
    for i, host in _strs(net.get("agent_allow_hosts")):
        if host.strip():
            hit = _allow_host_rule(host)
            if hit:
                add(hit[0], ("network", "agent_allow_hosts", i), hit[1])
    hosts = net.get("named_private_hosts")
    if type(hosts) is list:
        for i, entry in enumerate(hosts):
            host = entry.get("host") if type(entry) is dict else None
            if (
                type(host) is str
                and host.strip()
                and not (_is_ip(host) or _hostname_ok(host))
            ):
                add(
                    "HOST_FORMAT",
                    ("network", "named_private_hosts", i, "host"),
                    "expected a hostname or IP address, no wildcards",
                )
    model = _get(data, "local_model")
    if type(model) is dict:
        host = model.get("endpoint_host")
        if (
            type(host) is str
            and host.strip()
            and not (_is_ip(host) or _hostname_ok(host))
        ):
            add(
                "HOST_FORMAT",
                ("local_model", "endpoint_host"),
                "expected a hostname or IP address",
            )
        if model.get("enabled") is True:
            for name in ("endpoint_host", "endpoint_port", "models"):
                if name not in model or model[name] in ("", []):
                    add(
                        "LOCAL_MODEL_INCOMPLETE",
                        ("local_model", name),
                        "required when local_model.enabled is true",
                    )


def _ssh_rules(data, add):
    ssh = _get(data, "ssh")
    if type(ssh) is not dict:
        return
    for name, value in ssh.items():
        if (
            type(value) is not str
            or not value.strip()
            or name
            not in (
                "admin_pubkey_file",
                "runner_pubkey_file",
                "diag_pubkey_file",
                "agent_pubkey_file",
            )
        ):
            continue
        if (
            ".." in value
            or value.startswith(("/", "~"))
            or "/" in value
            or "\\" in value
        ):
            add(
                "SSH_PATH",
                ("ssh", name),
                "must be a plain file name: no path, no '..', no '~'",
            )
        elif not value.endswith(".pub"):
            add(
                "SSH_NOT_PUB",
                ("ssh", name),
                "must name a public key file ending in .pub",
            )


def _kvm_rules(data, add):
    roles = _get(data, "box", "role_set")
    has_role = any(value == "kvm_host" for _i, value in _strs(roles))
    kvm = _get(data, "kvm")
    has_table = type(kvm) is dict
    if has_role != has_table:
        add(
            "KVM_REQUIRED",
            ("kvm",),
            "the kvm table is required if and only if box.role_set includes kvm_host",
        )
    if not has_table:
        return

    account = kvm.get("libvirt_account")
    accounts = _get(data, "accounts")
    if type(account) is str and account.strip() and type(accounts) is dict:
        for name, value in accounts.items():
            if (
                type(value) is str
                and value.strip()
                and account.casefold() == value.casefold()
            ):
                add(
                    "KVM_ACCOUNT_DUPLICATE",
                    ("kvm", "libvirt_account"),
                    "must differ from every accounts entry (one account per purpose)",
                )
                break

    for name, low, high in (
        ("max_vms", 1, 64),
        ("memory_cap_gb", 1, 1024),
        ("vcpu_cap", 1, 256),
    ):
        value = kvm.get(name)
        if type(value) is int and not low <= value <= high:
            add(
                "KVM_RANGE",
                ("kvm", name),
                f"integer out of KVM range {low:d}..{high:d}",
            )

    if kvm.get("allow_hostile_content") is True:
        if any(value in ("agent", "runner") for _i, value in _strs(roles)):
            add(
                "KVM_HOSTILE_WITH_AGENT",
                ("kvm", "allow_hostile_content"),
                "hostile-content VMs must not share a box with the credential-bearing agent "
                "or the runner",
            )
        if _get(data, "box", "placement") != "own_vlan":
            add(
                "KVM_HOSTILE_NEEDS_ISOLATION",
                ("kvm", "allow_hostile_content"),
                "hostile-content VMs require an isolated network name and own_vlan placement "
                "to avoid shared-VLAN risk",
            )

    if kvm.get("session_mode") == "system":
        add(
            "KVM_SYSTEM_SESSION_WARN",
            ("kvm", "session_mode"),
            "system session means libvirtd runs as root; use user instead",
        )


def _misc_rules(data, add):
    alert = _get(data, "observability", "alert_channel")
    if type(alert) is str and alert.strip():
        low = alert.lower()
        if "://" in low or low.startswith("www.") or any(c in low for c in "/?#@"):
            add(
                "ALERT_URL",
                ("observability", "alert_channel"),
                "alert_channel is a NAME reference, never a URL (value not shown)",
            )
        elif not _ALERT_NAME.fullmatch(alert):
            add(
                "ALERT_FORMAT",
                ("observability", "alert_channel"),
                "expected a short name of letters, digits, '_', '.', '-'",
            )
    accounts = _get(data, "accounts")
    if type(accounts) is dict:
        seen = {}
        for name in ("admin", "runner", "agent", "diag", "mint"):
            value = accounts.get(name)
            if type(value) is str and value.strip():
                if value.casefold() in seen:
                    add(
                        "ACCOUNT_DUPLICATE",
                        ("accounts", name),
                        f"must differ from accounts.{seen[value.casefold()]} (one account per purpose)",
                    )
                else:
                    seen[value.casefold()] = name
    if _get(data, "safo", "mode") == "bundle":
        ref = _get(data, "safo", "bundle_ref")
        if not (type(ref) is str and ref.strip()):
            add(
                "SAFO_BUNDLE_REF",
                ("safo", "bundle_ref"),
                "required when safo.mode is bundle",
            )
