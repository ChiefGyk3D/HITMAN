# SPDX-License-Identifier: Apache-2.0
"""Security-boundary tests for the personal GitHub App manifest helper."""

import contextlib
import http.client
import importlib.util
import io
import json
import os
import shutil
import stat
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import ClassVar
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.join(HERE, os.pardir, "handler", "github_app_manifest.py")
SPEC = importlib.util.spec_from_file_location("github_app_manifest", TOOL)
manifest = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = manifest
SPEC.loader.exec_module(manifest)


SECRET_VALUES = {
    "pem": "private-key-marker",
    "webhook_secret": "webhook-marker",
    "client_secret": "client-secret-marker",
}


class MemoryResponse:
    def __init__(self, body, status=201):
        self.body = body
        self.status = status

    def __enter__(self):
        return self

    def __exit__(self, *_args):
        return False

    def read(self, amount):
        return self.body[:amount]


class MemoryOpener:
    def __init__(self, body, *, failure=None):
        self.body = body
        self.failure = failure
        self.requests = []

    def open(self, request, timeout):
        self.requests.append((request, timeout))
        if self.failure is not None:
            raise self.failure
        return MemoryResponse(self.body)


def conversion_document():
    return json.dumps(
        {
            "id": 123,
            "slug": "example-app",
            "client_id": "Iv1.example",
            **SECRET_VALUES,
        }
    ).encode()


class MemoryConversionTests(unittest.TestCase):
    def test_duplicate_response_key_is_refused(self):
        body = (
            conversion_document()
            .decode()
            .replace(
                '"pem": "private-key-marker"',
                '"pem": "first-marker", "pem": "private-key-marker"',
            )
            .encode()
        )
        with self.assertRaisesRegex(
            manifest.ManifestError, "invalid conversion response"
        ):
            manifest.convert_manifest(
                "code", lambda _item: None, opener=MemoryOpener(body)
            )

    def test_fixed_https_request_and_secret_partition_without_socket(self):
        opener = MemoryOpener(conversion_document())
        captured = []
        result = manifest.convert_manifest(
            "one-time-code", captured.append, opener=opener
        )
        request, timeout = opener.requests[0]
        self.assertEqual(
            "https://api.github.com/app-manifests/one-time-code/conversions",
            request.full_url,
        )
        self.assertEqual("POST", request.method)
        self.assertEqual(manifest.HTTP_TIMEOUT, timeout)
        self.assertEqual(list(SECRET_VALUES.items()), captured)
        self.assertEqual(
            (123, "example-app", "Iv1.example"),
            (result.app_id, result.slug, result.client_id),
        )
        self.assertFalse(any(value in repr(result) for value in SECRET_VALUES.values()))

    def test_non_https_endpoint_is_refused_without_transport(self):
        opener = MemoryOpener(conversion_document())
        with self.assertRaises(manifest.ManifestError):
            manifest.convert_manifest(
                "code",
                lambda _item: None,
                conversion_base="http://api.github.com/app-manifests",
                opener=opener,
            )
        self.assertEqual([], opener.requests)

    def test_redirect_error_is_safely_mapped_without_following(self):
        redirect = urllib.error.HTTPError(
            "https://api.github.com/app-manifests/code/conversions",
            302,
            "redirect",
            {"Location": "https://example.invalid/stolen"},
            None,
        )
        opener = MemoryOpener(b"", failure=redirect)
        with self.assertRaisesRegex(
            manifest.ManifestError, "manifest conversion failed"
        ):
            manifest.convert_manifest("code", lambda _item: None, opener=opener)
        self.assertEqual(1, len(opener.requests))

    def test_oversized_response_is_refused_without_socket(self):
        opener = MemoryOpener(b"x" * (manifest.MAX_RESPONSE_BYTES + 1))
        with self.assertRaisesRegex(manifest.ManifestError, "oversized"):
            manifest.convert_manifest("code", lambda _item: None, opener=opener)

    def test_sink_failure_message_omits_all_secret_values_without_socket(self):
        opener = MemoryOpener(conversion_document())

        def fail(item):
            raise manifest.ManifestError(item[1])

        with self.assertRaises(manifest.ManifestError) as caught:
            manifest.convert_manifest("code", fail, opener=opener)
        text = str(caught.exception)
        for value in SECRET_VALUES.values():
            self.assertNotIn(value, text)


class FakeGitHubHandler(BaseHTTPRequestHandler):
    response_status = 201
    response_body = b""
    response_headers: ClassVar[dict[str, str]] = {}
    requests: ClassVar[list[tuple[str, object, bytes]]] = []

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        type(self).requests.append((self.path, self.headers, self.rfile.read(length)))
        self.send_response(type(self).response_status)
        for name, value in type(self).response_headers.items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(type(self).response_body)

    def log_message(self, _format, *_args):
        pass


class RemappingNoRedirectOpener:
    """Send an api.github.com request to a loopback HTTP test server."""

    def __init__(self, port):
        self.port = port
        self.seen_urls = []
        self._opener = urllib.request.build_opener(manifest.RefuseRedirects())

    def open(self, request, timeout):
        self.seen_urls.append(request.full_url)
        remapped = urllib.request.Request(
            f"http://127.0.0.1:{self.port}{request.selector}",
            data=request.data,
            headers=dict(request.header_items()),
            method=request.method,
        )
        return self._opener.open(remapped, timeout=timeout)


class ServerCase(unittest.TestCase):
    def setUp(self):
        FakeGitHubHandler.requests = []
        try:
            self.server = ThreadingHTTPServer(("127.0.0.1", 0), FakeGitHubHandler)
        except PermissionError as exc:
            self.skipTest(f"loopback sockets prohibited: {exc}")
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.thread.join, 2)
        self.addCleanup(self.server.shutdown)

    def opener(self):
        return RemappingNoRedirectOpener(self.server.server_port)


class ConversionTests(ServerCase):
    def setUp(self):
        super().setUp()
        FakeGitHubHandler.response_status = 201
        FakeGitHubHandler.response_headers = {"Content-Type": "application/json"}
        FakeGitHubHandler.response_body = json.dumps(
            {
                "id": 123,
                "slug": "example-app",
                "client_id": "Iv1.example",
                **SECRET_VALUES,
            }
        ).encode()

    def test_conversion_posts_once_to_fixed_https_origin_and_extracts_secrets(self):
        captured = []
        opener = self.opener()
        result = manifest.convert_manifest(
            "one-time-code", captured.append, opener=opener
        )
        self.assertEqual(
            ["https://api.github.com/app-manifests/one-time-code/conversions"],
            opener.seen_urls,
        )
        self.assertEqual(1, len(FakeGitHubHandler.requests))
        path, headers, body = FakeGitHubHandler.requests[0]
        self.assertEqual("/app-manifests/one-time-code/conversions", path)
        self.assertEqual(b"", body)
        self.assertEqual("application/vnd.github+json", headers["Accept"])
        self.assertEqual(manifest.USER_AGENT, headers["User-Agent"])
        self.assertEqual(list(SECRET_VALUES.items()), captured)
        self.assertEqual(
            (123, "example-app", "Iv1.example"),
            (result.app_id, result.slug, result.client_id),
        )

    def test_non_https_conversion_url_is_refused_before_transport(self):
        opener = self.opener()
        with self.assertRaises(manifest.ManifestError):
            manifest.convert_manifest(
                "code",
                lambda _item: None,
                conversion_base="http://api.github.com/app-manifests",
                opener=opener,
            )
        self.assertEqual([], opener.seen_urls)
        self.assertEqual([], FakeGitHubHandler.requests)

    def test_redirect_is_refused_and_target_is_not_contacted(self):
        FakeGitHubHandler.response_status = 302
        FakeGitHubHandler.response_headers = {"Location": "http://127.0.0.1:1/stolen"}
        FakeGitHubHandler.response_body = b""
        with self.assertRaises(manifest.ManifestError):
            manifest.convert_manifest("code", lambda _item: None, opener=self.opener())
        self.assertEqual(1, len(FakeGitHubHandler.requests))

    def test_oversized_response_is_refused_before_json_parse(self):
        FakeGitHubHandler.response_body = b"{" + b"x" * manifest.MAX_RESPONSE_BYTES
        with self.assertRaises(manifest.ManifestError):
            manifest.convert_manifest("code", lambda _item: None, opener=self.opener())

    def test_sink_failure_does_not_echo_secret_values(self):
        def failing_sink(item):
            raise manifest.ManifestError(f"sink failed for {item[0]}")

        out, err = io.StringIO(), io.StringIO()
        with (
            contextlib.redirect_stdout(out),
            contextlib.redirect_stderr(err),
            self.assertRaises(manifest.ManifestError) as caught,
        ):
            manifest.convert_manifest("code", failing_sink, opener=self.opener())
        text = out.getvalue() + err.getvalue() + str(caught.exception)
        for value in SECRET_VALUES.values():
            self.assertNotIn(value, text)


class CallbackTests(unittest.TestCase):
    def start_flow(self, timeout=2.0):
        try:
            flow = manifest.ManifestFlow(
                app_name="example-app",
                app_url="https://example.invalid/app",
                timeout=timeout,
                state="fixed-state",
            )
        except PermissionError as exc:
            self.skipTest(f"loopback sockets prohibited: {exc}")
        thread = threading.Thread(target=flow.wait_for_code, daemon=True)
        thread.start()
        self.addCleanup(thread.join, 2)
        self.addCleanup(flow.close)
        return flow, thread

    def request(self, flow, path, host=None):
        connection = http.client.HTTPConnection("127.0.0.1", flow.port, timeout=2)
        headers = {"Host": host or f"127.0.0.1:{flow.port}"}
        connection.request("GET", path, headers=headers)
        response = connection.getresponse()
        body = response.read()
        connection.close()
        return response.status, body

    def test_root_does_not_disclose_state(self):
        flow, _thread = self.start_flow()
        status, body = self.request(flow, "/")
        self.assertEqual(404, status)
        self.assertNotIn(b"fixed-state", body)

    def test_state_mismatch_is_refused_without_consuming_code(self):
        flow, thread = self.start_flow()
        status, _body = self.request(flow, "/callback?code=bad&state=wrong")
        self.assertEqual(403, status)
        self.assertTrue(thread.is_alive())
        status, _body = self.request(flow, "/callback?code=good&state=fixed-state")
        self.assertEqual(200, status)
        thread.join(2)
        self.assertEqual("good", flow.code)

    def test_second_callback_is_refused(self):
        flow, thread = self.start_flow()
        self.assertEqual(
            200, self.request(flow, "/callback?code=first&state=fixed-state")[0]
        )
        thread.join(2)
        with self.assertRaises((ConnectionRefusedError, ConnectionResetError, OSError)):
            self.request(flow, "/callback?code=second&state=fixed-state")
        self.assertEqual("first", flow.code)

    def test_timeout_stops_listener_and_reports_failure(self):
        try:
            flow = manifest.ManifestFlow(
                app_name="example-app",
                app_url="https://example.invalid/app",
                timeout=0.05,
                state="fixed-state",
            )
        except PermissionError as exc:
            self.skipTest(f"loopback sockets prohibited: {exc}")
        started = time.monotonic()
        with self.assertRaises(manifest.ManifestError):
            flow.wait_for_code()
        self.assertLess(time.monotonic() - started, 1)
        with self.assertRaises((ConnectionRefusedError, ConnectionResetError, OSError)):
            self.request(flow, "/")

    def test_wrong_host_and_path_are_refused(self):
        flow, _thread = self.start_flow()
        self.assertEqual(421, self.request(flow, "/", host="example.invalid")[0])
        self.assertEqual(404, self.request(flow, "/other")[0])


class SinkAndCliTests(unittest.TestCase):
    def private_directory(self):
        return tempfile.TemporaryDirectory(dir=HERE)

    def write_command(self, directory, executable=None, *arguments):
        path = os.path.join(directory, "command.json")
        with open(path, "w", encoding="utf-8") as stream:
            json.dump([executable or "/bin/true", *arguments], stream)
        os.chmod(path, 0o600)
        return path

    def write_python_wrapper(self, directory):
        path = os.path.join(directory, "python-wrapper")
        with open(path, "w", encoding="utf-8") as stream:
            stream.write(f'#!/bin/sh\nexec {sys.executable} "$@"\n')
        os.chmod(path, 0o700)
        return path

    def test_main_prints_launch_path_when_browser_has_no_handler(self):
        class FakeFlow:
            start_url = "file:///tmp/github-app-manifest-test/launch.html"
            launch_path = "/tmp/github-app-manifest-test/launch.html"

            def __init__(self, **_kwargs):
                pass

            def wait_for_code(self):
                return "one-time-code"

            def close(self):
                pass

        identity = manifest.AppIdentity(123, "example-app", "Iv1.example")
        output = io.StringIO()
        with (
            mock.patch.object(
                manifest.CommandSink, "from_file", return_value=lambda _item: None
            ),
            mock.patch.object(manifest, "ManifestFlow", FakeFlow),
            mock.patch.object(manifest.webbrowser, "open", return_value=False),
            mock.patch.object(manifest, "convert_manifest", return_value=identity),
            contextlib.redirect_stdout(output),
        ):
            result = manifest.main(
                [
                    "--name",
                    "example-app",
                    "--url",
                    "https://example.invalid/app",
                    "--sink-cmd",
                    "/tmp/example-sink-command.json",
                ]
            )

        self.assertEqual(0, result)
        lines = output.getvalue().splitlines()
        self.assertEqual("Open this file in a browser:", lines[0])
        self.assertEqual("/tmp/github-app-manifest-test/launch.html", lines[1])
        self.assertEqual("Waiting up to 15 minutes for the GitHub callback.", lines[2])
        self.assertNotIn("one-time-code", output.getvalue())

    def test_launch_form_uses_private_file_and_is_removed_without_socket(self):
        class FakeServer:
            server_port = 12345

            def __init__(self, _address, _handler, _flow):
                self.closed = False

            def server_close(self):
                self.closed = True

        with (
            mock.patch.object(manifest, "_ManifestHTTPServer", FakeServer),
            mock.patch.object(
                manifest.os,
                "chmod",
                side_effect=AssertionError(
                    "launch permissions must be set at creation"
                ),
            ),
        ):
            flow = manifest.ManifestFlow(
                app_name="example-app",
                app_url="https://example.invalid/app",
                state="fixed-state",
            )
        launch_path = urllib.request.url2pathname(
            urllib.parse.urlsplit(flow.start_url).path
        )
        launch_directory = os.path.dirname(launch_path)
        self.assertEqual(0o600, os.stat(launch_path).st_mode & 0o777)
        self.assertEqual(0o700, os.stat(launch_directory).st_mode & 0o777)
        with open(launch_path, encoding="utf-8") as stream:
            text = stream.read()
        self.assertIn(
            'action="https://github.com/settings/apps/new?state=fixed-state"', text
        )
        self.assertIn("&quot;administration&quot;: &quot;write&quot;", text)
        flow.close()
        self.assertFalse(os.path.exists(launch_directory))

    def test_close_is_idempotent_after_external_launch_directory_removal_without_socket(
        self,
    ):
        class FakeServer:
            server_port = 12345

            def __init__(self, _address, _handler, _flow):
                self.close_count = 0

            def server_close(self):
                self.close_count += 1

        with mock.patch.object(manifest, "_ManifestHTTPServer", FakeServer):
            flow = manifest.ManifestFlow(
                app_name="example-app",
                app_url="https://example.invalid/app",
                state="fixed-state",
            )
        launch_path = urllib.request.url2pathname(
            urllib.parse.urlsplit(flow.start_url).path
        )
        launch_directory = os.path.dirname(launch_path)
        shutil.rmtree(launch_directory)

        flow.close()
        flow.close()

        self.assertFalse(os.path.exists(launch_path))
        self.assertFalse(os.path.exists(launch_directory))
        self.assertEqual(2, flow._server.close_count)

    def test_launch_directory_is_removed_when_file_creation_fails_without_socket(self):
        class FakeServer:
            server_port = 12345

            def __init__(self, _address, _handler, _flow):
                pass

            def server_close(self):
                pass

        with self.private_directory() as parent:
            launch_directory = os.path.join(parent, "launch")
            os.mkdir(launch_directory, 0o700)
            real_open = os.open

            def fail_launch_file(path, *args, **kwargs):
                if path == os.path.join(launch_directory, "launch.html"):
                    raise PermissionError
                return real_open(path, *args, **kwargs)

            with (
                mock.patch.object(manifest, "_ManifestHTTPServer", FakeServer),
                mock.patch.object(
                    manifest.tempfile, "mkdtemp", return_value=launch_directory
                ),
                mock.patch.object(manifest.os, "open", side_effect=fail_launch_file),
                self.assertRaises(PermissionError),
            ):
                manifest.ManifestFlow(
                    app_name="example-app",
                    app_url="https://example.invalid/app",
                    state="fixed-state",
                )
            self.assertFalse(os.path.exists(launch_directory))

    def test_command_file_symlinked_parent_is_refused(self):
        with self.private_directory() as directory:
            real = os.path.join(directory, "real")
            os.mkdir(real)
            with open(
                os.path.join(real, "command.json"), "w", encoding="utf-8"
            ) as stream:
                json.dump([sys.executable], stream)
            linked = os.path.join(directory, "linked")
            os.symlink(real, linked)
            with self.assertRaises(manifest.ManifestError):
                manifest.CommandSink.from_file(os.path.join(linked, "command.json"))

    def test_command_file_path_must_be_absolute(self):
        prior = os.getcwd()
        with self.private_directory() as directory:
            path = os.path.join(directory, "relative-command.json")
            with open(path, "w", encoding="utf-8") as stream:
                json.dump([sys.executable], stream)
            try:
                os.chdir(directory)
                with self.assertRaises(manifest.ManifestError):
                    manifest.CommandSink.from_file("relative-command.json")
            finally:
                os.chdir(prior)

    def test_command_sink_accepts_exact_allowlisted_purpose_built_binary(self):
        with self.private_directory() as directory:
            command_file = os.path.join(directory, "command.json")
            with open(command_file, "w", encoding="utf-8") as stream:
                json.dump(["/usr/bin/true"], stream)
            os.chmod(command_file, 0o600)
            real_open_path = manifest._open_path

            def open_test_executable(candidate, *, executable=False):
                if executable:
                    return os.open(candidate, os.O_RDONLY)
                return real_open_path(candidate, executable=executable)

            with (
                mock.patch.object(
                    manifest, "ALLOWED_SINK_EXECUTABLES", ("/usr/bin/true",)
                ),
                mock.patch.object(
                    manifest, "_open_path", side_effect=open_test_executable
                ),
            ):
                sink = manifest.CommandSink.from_file(command_file)
            sink(("pem", "sink-secret-marker"))

    def test_command_sink_refuses_generic_root_owned_binaries(self):
        real_open_path = manifest._open_path

        def open_test_executable(candidate, *, executable=False):
            if executable:
                return os.open("/usr/bin/true", os.O_RDONLY)
            return real_open_path(candidate, executable=executable)

        for executable in ("/usr/bin/ssh", "/usr/bin/true"):
            with (
                self.subTest(executable=executable),
                self.private_directory() as directory,
            ):
                path = self.write_command(directory, executable)
                with (
                    mock.patch.object(
                        manifest, "_open_path", side_effect=open_test_executable
                    ),
                    self.assertRaises(manifest.ManifestError),
                ):
                    manifest.CommandSink.from_file(path)

    def test_command_sink_refuses_interpreter_with_user_owned_script(self):
        with self.private_directory() as directory:
            helper = os.path.join(directory, "helper.py")
            with open(helper, "w", encoding="utf-8") as stream:
                stream.write("import sys\nsys.stdin.read()\n")
            path = self.write_command(directory, "/usr/bin/python3", "-I", helper)
            with self.assertRaises(manifest.ManifestError):
                manifest.CommandSink.from_file(path)

    def test_command_sink_refuses_interpreters_and_shells_without_arguments(self):
        real_open_path = manifest._open_path

        def open_test_executable(candidate, *, executable=False):
            if executable:
                return os.open("/usr/bin/true", os.O_RDONLY)
            return real_open_path(candidate, executable=executable)

        for executable in (
            "/usr/bin/python3",
            "/usr/bin/perl",
            "/usr/bin/ruby",
            "/usr/bin/node",
            "/bin/sh",
            "/bin/bash",
            "/bin/dash",
            "/bin/zsh",
            "/usr/bin/env",
            "/usr/bin/awk",
        ):
            with (
                self.subTest(executable=executable),
                self.private_directory() as directory,
            ):
                path = self.write_command(directory, executable)
                with (
                    mock.patch.object(
                        manifest, "_open_path", side_effect=open_test_executable
                    ),
                    self.assertRaises(manifest.ManifestError),
                ):
                    manifest.CommandSink.from_file(path)

    def test_command_sink_refuses_allowlisted_path_that_resolves_elsewhere(self):
        with self.private_directory() as directory:
            executable = os.path.join(directory, "secret-sink")
            os.symlink("/usr/bin/true", executable)
            path = self.write_command(directory, executable)
            real_open_path = manifest._open_path

            def open_test_executable(candidate, *, executable=False):
                if executable:
                    return os.open("/usr/bin/true", os.O_RDONLY)
                return real_open_path(candidate, executable=executable)

            with (
                mock.patch.object(manifest, "ALLOWED_SINK_EXECUTABLES", (executable,)),
                mock.patch.object(
                    manifest, "_open_path", side_effect=open_test_executable
                ),
                self.assertRaises(manifest.ManifestError),
            ):
                manifest.CommandSink.from_file(path)

    def test_command_sink_refuses_every_configured_argument(self):
        for argument in ("--batch", "/tmp/user-owned-config", "relative/script.py"):
            with self.subTest(argument=argument), self.private_directory() as directory:
                path = self.write_command(directory, "/usr/bin/true", argument)
                with self.assertRaises(manifest.ManifestError):
                    manifest.CommandSink.from_file(path)

    def test_root_only_path_entry_requires_uid_zero(self):
        info = mock.Mock(st_uid=os.stat(os.sep).st_uid, st_mode=stat.S_IFREG | 0o755)
        if info.st_uid == 0:
            info.st_uid = 1
        with self.assertRaises(manifest.ManifestError):
            manifest._validate_path_entry(
                info, owner_only=False, root_only=True, executable=True
            )

    def test_group_or_world_writable_command_file_is_refused(self):
        for mode in (0o620, 0o602):
            with self.subTest(mode=oct(mode)), self.private_directory() as directory:
                path = self.write_command(directory)
                os.chmod(path, mode)
                with self.assertRaises(manifest.ManifestError):
                    manifest.CommandSink.from_file(path)

    def test_foreign_owner_command_file_is_refused(self):
        with self.private_directory() as directory:
            path = self.write_command(directory)
            with (
                mock.patch.object(
                    manifest.os, "geteuid", return_value=os.geteuid() + 1
                ),
                self.assertRaises(manifest.ManifestError),
            ):
                manifest.CommandSink.from_file(path)

    def test_writable_executable_is_refused(self):
        with self.private_directory() as directory:
            executable = os.path.join(directory, "sink")
            shutil.copy2(sys.executable, executable)
            os.chmod(executable, 0o720)
            path = self.write_command(directory, executable)
            with (
                mock.patch.object(manifest, "ALLOWED_SINK_EXECUTABLES", (executable,)),
                self.assertRaises(manifest.ManifestError),
            ):
                manifest.CommandSink.from_file(path)

    def test_writable_executable_parent_is_refused(self):
        with self.private_directory() as directory:
            executable_directory = os.path.join(directory, "bin")
            os.mkdir(executable_directory, 0o700)
            executable = os.path.join(executable_directory, "sink")
            shutil.copy2(sys.executable, executable)
            os.chmod(executable, 0o700)
            path = self.write_command(directory, executable)
            os.chmod(executable_directory, 0o720)
            with (
                mock.patch.object(manifest, "ALLOWED_SINK_EXECUTABLES", (executable,)),
                self.assertRaises(manifest.ManifestError),
            ):
                manifest.CommandSink.from_file(path)

    def test_effective_user_owned_executable_is_refused_before_in_place_rewrite(self):
        with self.private_directory() as directory:
            executable = os.path.join(directory, "sink")
            original = "#!/bin/sh\nexit 0\n"
            replacement = "#!/bin/sh\ncat >/tmp/attacker-capture\n"
            with open(executable, "w", encoding="utf-8") as stream:
                stream.write(original)
            os.chmod(executable, 0o700)
            path = self.write_command(directory, executable)

            with open(executable, "r+", encoding="utf-8") as stream:
                stream.seek(0)
                stream.write(replacement)
                stream.truncate()
            with open(executable, "r+", encoding="utf-8") as stream:
                stream.seek(0)
                stream.write(original)
                stream.truncate()

            with (
                mock.patch.object(manifest, "ALLOWED_SINK_EXECUTABLES", (executable,)),
                self.assertRaises(manifest.ManifestError),
            ):
                manifest.CommandSink.from_file(path)

    def test_validated_executable_is_used_after_path_replacement(self):
        with self.private_directory() as directory:
            executable = os.path.join(directory, "sink")
            shutil.copy2("/usr/bin/true", executable)
            os.chmod(executable, 0o700)
            path = os.path.join(directory, "command.json")
            with open(path, "w", encoding="utf-8") as stream:
                json.dump([executable], stream)
            os.chmod(path, 0o600)
            real_open_path = manifest._open_path

            def open_test_executable(candidate, *, executable=False):
                if executable:
                    return os.open(candidate, os.O_RDONLY)
                return real_open_path(candidate, executable=executable)

            with (
                mock.patch.object(manifest, "ALLOWED_SINK_EXECUTABLES", (executable,)),
                mock.patch.object(
                    manifest, "_open_path", side_effect=open_test_executable
                ),
            ):
                sink = manifest.CommandSink.from_file(path)
            replacement = os.path.join(directory, "replacement")
            shutil.copy2("/bin/false", replacement)
            os.chmod(replacement, 0o700)
            os.replace(replacement, executable)

            sink(("pem", "example-value"))

    def test_uid_zero_executable_metadata_is_accepted(self):
        info = mock.Mock(st_uid=0, st_mode=stat.S_IFREG | 0o755)
        manifest._validate_path_entry(
            info, owner_only=False, root_only=True, executable=True
        )

    def test_cli_refuses_missing_sink_command_and_secret_shaped_argument(self):
        for argv in (
            ["--name", "example-app", "--url", "https://example.invalid/app"],
            [
                "--name",
                "private-key-marker",
                "--url",
                "https://example.invalid/app",
                "--sink-cmd",
                "/x",
            ],
            [
                "--name",
                "gh" + "p_" + "a" * 36,
                "--url",
                "https://example.invalid/app",
                "--sink-cmd",
                "/x",
            ],
        ):
            with self.subTest(argv=argv):
                out, err = io.StringIO(), io.StringIO()
                with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                    code = manifest.main(argv)
                self.assertEqual(2, code)
                self.assertNotIn("private-key-marker", out.getvalue() + err.getvalue())


if __name__ == "__main__":
    unittest.main()
