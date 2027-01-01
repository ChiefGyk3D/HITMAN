# SPDX-License-Identifier: Apache-2.0
"""Create one personal GitHub App through GitHub's manifest flow."""

from __future__ import annotations

import argparse
import hmac
import html
import json
import os
import pathlib
import re
import secrets
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import weakref
import webbrowser
from collections.abc import Callable
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, HTTPServer

GITHUB_NEW_APP = "https://github.com/settings/apps/new"
CONVERSION_BASE = "https://api.github.com/app-manifests"
USER_AGENT = "github-app-manifest-helper"
MAX_RESPONSE_BYTES = 64 * 1024
MAX_COMMAND_BYTES = 16 * 1024
HTTP_TIMEOUT = 30
FLOW_TIMEOUT = 15 * 60
SECRET_FIELDS = ("pem", "webhook_secret", "client_secret")
# Renamed from the legacy /usr/local/libexec/chatty-kathy/secret-sink path during HITMAN consolidation.
ALLOWED_SINK_EXECUTABLES = ("/usr/local/libexec/hitman/secret-sink",)


class ManifestError(Exception):
    """A safe, non-secret-bearing failure."""


@dataclass(frozen=True)
class AppIdentity:
    app_id: int
    slug: str
    client_id: str


class RefuseRedirects(urllib.request.HTTPRedirectHandler):
    """Turn every redirect into an HTTPError instead of following it."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def _bounded_read(response, limit: int) -> bytes:
    data = response.read(limit + 1)
    if len(data) > limit:
        raise ManifestError("GitHub returned an oversized response")
    return data


def _unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate JSON key")
        result[key] = value
    return result


def _validate_conversion_base(value: str) -> str:
    parsed = urllib.parse.urlsplit(value)
    if (
        parsed.scheme != "https"
        or parsed.hostname != "api.github.com"
        or parsed.port is not None
        or parsed.username is not None
        or parsed.password is not None
        or parsed.query
        or parsed.fragment
        or parsed.path != "/app-manifests"
    ):
        raise ManifestError("refusing conversion endpoint")
    return value


def convert_manifest(
    code: str,
    sink: Callable[[tuple[str, str]], None],
    *,
    conversion_base: str = CONVERSION_BASE,
    opener=None,
) -> AppIdentity:
    """Exchange a one-time code and send each returned secret to ``sink``."""
    base = _validate_conversion_base(conversion_base)
    if not isinstance(code, str) or not code or len(code) > 1024:
        raise ManifestError("invalid conversion code")
    url = f"{base}/{urllib.parse.quote(code, safe='')}/conversions"
    request = urllib.request.Request(
        url,
        data=b"",
        method="POST",
        headers={
            "Accept": "application/vnd.github+json",
            "Content-Type": "application/json",
            "User-Agent": USER_AGENT,
            "X-GitHub-Api-Version": "2022-11-28",
        },
    )
    client = opener or urllib.request.build_opener(RefuseRedirects())
    try:
        with client.open(request, timeout=HTTP_TIMEOUT) as response:
            if response.status != 201:
                raise ManifestError("GitHub refused the manifest conversion")
            raw = _bounded_read(response, MAX_RESPONSE_BYTES)
    except ManifestError:
        raise
    except (OSError, urllib.error.URLError, urllib.error.HTTPError) as exc:
        raise ManifestError("manifest conversion failed") from exc

    try:
        document = json.loads(raw, object_pairs_hook=_unique_object)
        app_id = document["id"]
        slug = document["slug"]
        client_id = document["client_id"]
        secret_items = [(name, document[name]) for name in SECRET_FIELDS]
    except (KeyError, TypeError, ValueError, UnicodeDecodeError, RecursionError) as exc:
        raise ManifestError("GitHub returned an invalid conversion response") from exc
    if (
        not isinstance(app_id, int)
        or isinstance(app_id, bool)
        or app_id <= 0
        or not isinstance(slug, str)
        or not slug
        or not isinstance(client_id, str)
        or not client_id
        or any(not isinstance(value, str) or not value for _name, value in secret_items)
    ):
        raise ManifestError("GitHub returned an invalid conversion response")

    for item in secret_items:
        try:
            sink(item)
        except Exception:  # noqa: BLE001 - sink errors must be replaced before crossing the boundary
            raise ManifestError(f"secret sink failed for {item[0]}") from None
    return AppIdentity(app_id, slug, client_id)


def _validate_path_entry(
    info, *, owner_only: bool, root_only: bool = False, executable: bool = False
) -> None:
    if root_only:
        allowed_owners = {0}
    else:
        allowed_owners = (
            {os.geteuid()} if owner_only else {os.geteuid(), os.stat(os.sep).st_uid}
        )
    if info.st_uid not in allowed_owners or info.st_mode & 0o022:
        raise ManifestError("insecure sink command path")
    if executable and (not stat.S_ISREG(info.st_mode) or not info.st_mode & 0o111):
        raise ManifestError("invalid sink executable")


def _open_path(path: str, *, executable: bool = False) -> int:
    if not os.path.isabs(path):
        raise ManifestError("sink command path must be absolute")
    parts = path.split(os.sep)[1:]
    if not parts or any(part in {"", ".", ".."} for part in parts):
        raise ManifestError("invalid sink command path")
    close_on_exec = getattr(os, "O_CLOEXEC", 0)
    no_follow = getattr(os, "O_NOFOLLOW", 0)
    directory_flags = os.O_RDONLY | os.O_DIRECTORY | close_on_exec | no_follow
    parent_fd = None
    try:
        parent_fd = os.open(os.sep, directory_flags)
        _validate_path_entry(
            os.fstat(parent_fd), owner_only=False, root_only=executable
        )
        for part in parts[:-1]:
            next_fd = os.open(part, directory_flags, dir_fd=parent_fd)
            try:
                _validate_path_entry(
                    os.fstat(next_fd), owner_only=False, root_only=executable
                )
            except (OSError, ManifestError):
                os.close(next_fd)
                raise
            os.close(parent_fd)
            parent_fd = next_fd
        fd = os.open(
            parts[-1], os.O_RDONLY | close_on_exec | no_follow, dir_fd=parent_fd
        )
        try:
            _validate_path_entry(
                os.fstat(fd),
                owner_only=not executable,
                root_only=executable,
                executable=executable,
            )
        except (OSError, ManifestError):
            os.close(fd)
            raise
        return fd
    except OSError as exc:
        raise ManifestError("cannot read sink command file") from exc
    finally:
        if parent_fd is not None:
            os.close(parent_fd)


def _read_regular_file(path: str, limit: int) -> bytes:
    fd = _open_path(path)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_size > limit:
            raise ManifestError("invalid sink command file")
        chunks = []
        remaining = limit + 1
        while remaining:
            chunk = os.read(fd, remaining)
            if not chunk:
                break
            chunks.append(chunk)
            remaining -= len(chunk)
        data = b"".join(chunks)
        if len(data) > limit:
            raise ManifestError("invalid sink command file")
        return data
    except OSError as exc:
        raise ManifestError("cannot read sink command file") from exc
    finally:
        os.close(fd)


class CommandSink:
    """Send secrets to an operator-supplied command's standard input."""

    def __init__(self, command: list[str]):
        if (
            len(command) != 1
            or not all(
                isinstance(value, str) and value and "\x00" not in value
                for value in command
            )
            or not os.path.isabs(command[0])
            or any(_looks_secret(value) for value in command)
        ):
            raise ManifestError("invalid sink command")
        executable = os.path.realpath(command[0])
        if (
            command[0] not in ALLOWED_SINK_EXECUTABLES
            or executable not in ALLOWED_SINK_EXECUTABLES
        ):
            raise ManifestError("invalid sink command")
        fd = _open_path(executable, executable=True)
        self._executable_fd = fd
        self._close_executable = weakref.finalize(self, os.close, fd)
        self._command = (f"/proc/self/fd/{fd}", *command[1:])

    @classmethod
    def from_file(cls, path: str) -> CommandSink:
        try:
            command = json.loads(_read_regular_file(path, MAX_COMMAND_BYTES))
        except (json.JSONDecodeError, UnicodeDecodeError, RecursionError) as exc:
            raise ManifestError("invalid sink command file") from exc
        if not isinstance(command, list):
            raise ManifestError("invalid sink command file")
        return cls(command)

    def __call__(self, item: tuple[str, str]) -> None:
        name, value = item
        if name not in SECRET_FIELDS or not isinstance(value, str):
            raise ManifestError("invalid secret sink input")
        try:
            completed = subprocess.run(
                [*self._command, name],
                input=value.encode(),
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                env={},
                cwd="/",
                timeout=HTTP_TIMEOUT,
                check=False,
                pass_fds=(self._executable_fd,),
            )
        except (OSError, subprocess.SubprocessError) as exc:
            raise ManifestError(f"secret sink failed for {name}") from exc
        if completed.returncode != 0:
            raise ManifestError(f"secret sink failed for {name}")


class _ManifestHTTPServer(HTTPServer):
    allow_reuse_address = False

    def __init__(self, address, handler, flow):
        self.flow = flow
        super().__init__(address, handler)

    def get_request(self):
        request, address = super().get_request()
        request.settimeout(0.25)
        return request, address


class _ManifestHandler(BaseHTTPRequestHandler):
    server: _ManifestHTTPServer

    def do_GET(self):
        flow = self.server.flow
        if self.headers.get("Host") != f"127.0.0.1:{flow.port}":
            self._reply(421, b"Refused\n")
            return
        parsed = urllib.parse.urlsplit(self.path)
        if parsed.path != "/callback" or parsed.fragment:
            self._reply(404, b"Not found\n")
            return
        try:
            values = urllib.parse.parse_qs(
                parsed.query, keep_blank_values=True, strict_parsing=True
            )
        except ValueError:
            self._reply(400, b"Invalid callback\n")
            return
        if set(values) != {"code", "state"} or any(
            len(value) != 1 for value in values.values()
        ):
            self._reply(400, b"Invalid callback\n")
            return
        state = values["state"][0]
        code = values["code"][0]
        if not hmac.compare_digest(state, flow.state):
            self._reply(403, b"State mismatch\n")
            return
        if not code or len(code) > 1024 or flow.code is not None:
            self._reply(409, b"Callback already used\n")
            return
        flow.code = code
        self._reply(200, b"GitHub App created. You may close this tab.\n")

    def _reply(
        self, status: int, body: bytes, content_type: str = "text/plain; charset=utf-8"
    ):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header(
            "Content-Security-Policy",
            "default-src 'none'; script-src 'unsafe-inline'; form-action https://github.com",
        )
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, _format, *_args):
        pass


class ManifestFlow:
    """One-use loopback listener for the browser portion of the flow."""

    def __init__(
        self,
        *,
        app_name: str,
        app_url: str,
        timeout: float = FLOW_TIMEOUT,
        state: str | None = None,
    ):
        if not 0 < timeout <= FLOW_TIMEOUT:
            raise ManifestError("invalid listener timeout")
        self.timeout = timeout
        self.state = state or secrets.token_urlsafe(32)
        self.code: str | None = None
        self._server = _ManifestHTTPServer(("127.0.0.1", 0), _ManifestHandler, self)
        self.port = self._server.server_port
        self._launch_directory: str | None = None
        callback = f"http://127.0.0.1:{self.port}/callback"
        manifest = {
            "name": app_name,
            "url": app_url,
            "public": False,
            "redirect_url": callback,
            "default_permissions": {
                "administration": "write",
                "actions": "read",
                "metadata": "read",
            },
            "hook_attributes": {
                "url": "https://example.invalid/inactive-webhook",
                "active": False,
            },
        }
        action = f"{GITHUB_NEW_APP}?{urllib.parse.urlencode({'state': self.state})}"
        manifest_text = json.dumps(manifest, separators=(",", ": "))
        form_page = (
            '<!doctype html><meta charset="utf-8"><title>GitHub App manifest</title>'
            f'<form method="post" action="{html.escape(action, quote=True)}">'
            f'<input type="hidden" name="manifest" value="{html.escape(manifest_text, quote=True)}">'
            '<noscript><button type="submit">Continue to GitHub</button></noscript></form>'
            "<script>document.forms[0].submit()</script>"
        ).encode()
        try:
            prior_umask = os.umask(0o077)
            try:
                self._launch_directory = tempfile.mkdtemp(prefix="github-app-manifest-")
                launch_path = os.path.join(self._launch_directory, "launch.html")
                flags = (
                    os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_CLOEXEC", 0)
                )
                fd = os.open(launch_path, flags, 0o600)
            finally:
                os.umask(prior_umask)
            with os.fdopen(fd, "wb") as stream:
                stream.write(form_page)
            self.launch_path = launch_path
            self.start_url = pathlib.Path(launch_path).as_uri()
        except Exception:
            self.close()
            raise

    def wait_for_code(self) -> str:
        deadline = time.monotonic() + self.timeout
        try:
            while self.code is None:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise ManifestError("manifest callback timed out")
                self._server.timeout = min(remaining, 0.25)
                self._server.handle_request()
            return self.code
        finally:
            self.close()

    def close(self) -> None:
        try:
            self._server.server_close()
        finally:
            launch_directory = self._launch_directory
            self._launch_directory = None
            if launch_directory is not None:
                try:
                    shutil.rmtree(launch_directory)
                except FileNotFoundError:
                    pass


def _looks_secret(value: str) -> bool:
    folded = value.casefold()
    markers = (
        "private-key",
        "private_key",
        "client-secret",
        "client_secret",
        "webhook-secret",
        "webhook_secret",
        "password",
        "token=",
    )
    known_shapes = (
        r"gh[pousr]_[A-Za-z0-9_]{20,}",
        r"github_pat_[A-Za-z0-9_]{20,}",
        r"AKIA[A-Z0-9]{16}",
        r"https?://[^/@\s:]+:[^/@\s]+@",
    )
    return (
        any(marker in folded for marker in markers)
        or "-----begin " in folded
        or any(re.search(pattern, value) for pattern in known_shapes)
    )


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--name", required=True, help="GitHub App name")
    parser.add_argument("--url", required=True, help="public project URL")
    parser.add_argument(
        "--sink-cmd", required=True, metavar="FILE", help="path to a JSON argv array"
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    arguments = list(sys.argv[1:] if argv is None else argv)
    if any(_looks_secret(value) for value in arguments):
        print("error: refusing secret-shaped argument", file=sys.stderr)
        return 2
    flow = None
    try:
        options = _parser().parse_args(arguments)
        sink = CommandSink.from_file(options.sink_cmd)
        flow = ManifestFlow(app_name=options.name, app_url=options.url)
        if not webbrowser.open(flow.start_url):
            print("Open this file in a browser:")
            print(flow.launch_path)
            print("Waiting up to 15 minutes for the GitHub callback.")
        code = flow.wait_for_code()
        identity = convert_manifest(code, sink)
    except SystemExit as exc:
        return int(exc.code)
    except ManifestError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    finally:
        if flow is not None:
            flow.close()
    print(f"app id: {identity.app_id}")
    print(f"slug: {identity.slug}")
    print(f"client id: {identity.client_id}")
    print(f"install URL: https://github.com/apps/{identity.slug}/installations/new")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
