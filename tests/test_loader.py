# SPDX-License-Identifier: Apache-2.0
"""Hostile-input tests for reading and parsing the profile (semi-trusted)."""

import io
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest import mock

import _bootstrap  # noqa: F401

from agentbox_profile import cli, lint

HERE = os.path.dirname(os.path.abspath(__file__))
FIX = os.path.join(HERE, "fixtures")
WORK_ROOT = os.path.join(HERE, "_work")  # gitignored; never /tmp
with open(os.path.join(FIX, "base.toml"), encoding="utf-8") as fh:
    BASE = fh.read()


class TmpCase(unittest.TestCase):
    def setUp(self):
        os.makedirs(WORK_ROOT, exist_ok=True)
        self.dir = tempfile.mkdtemp(dir=WORK_ROOT)
        self.addCleanup(shutil.rmtree, self.dir, True)

    def write(self, name, data):
        path = os.path.join(self.dir, name)
        with open(path, "wb") as fh:
            fh.write(data if isinstance(data, bytes) else data.encode("utf-8"))
        return path


class ReadChecks(TmpCase):
    def test_base_loads_clean(self):
        self.assertEqual([], lint.lint_file(os.path.join(FIX, "base.toml")))

    def test_size_cap_one_over_is_refused_and_at_cap_is_not(self):
        pad = "# " + "x" * 60 + "\n"
        at_cap = (BASE + pad * 2000).encode()[: lint.MAX_BYTES]
        at_cap = at_cap[: at_cap.rfind(b"\n") + 1]
        over = at_cap + b"#" * (lint.MAX_BYTES + 1 - len(at_cap))
        self.assertEqual(lint.MAX_BYTES + 1, len(over))
        self.assertLessEqual(len(at_cap), lint.MAX_BYTES)
        lint.lint_file(self.write("ok.toml", at_cap))  # must not raise
        with self.assertRaises(lint.ProfileError):
            lint.lint_file(self.write("big.toml", over))

    def test_reads_at_most_cap_plus_one_byte(self):
        # A sparse file far over the cap: the loader must stop reading at
        # MAX_BYTES + 1, not slurp it and check afterwards.
        path = os.path.join(self.dir, "sparse.toml")
        with open(path, "wb") as fh:
            fh.truncate(50 * 1024 * 1024)
        real_read, got = os.read, []

        def spy(fd, n):
            data = real_read(fd, n)
            got.append((n, len(data)))
            return data

        with (
            mock.patch.object(lint.os, "read", spy),
            self.assertRaises(lint.ProfileError),
        ):
            lint.lint_file(path)
        self.assertTrue(got, "guard collected nothing")
        self.assertLessEqual(sum(r for _n, r in got), lint.MAX_BYTES + 1)
        self.assertLessEqual(max(n for n, _r in got), lint.MAX_BYTES + 1)

    def test_symlink_refused(self):
        target = self.write("real.toml", BASE)
        link = os.path.join(self.dir, "link.toml")
        os.symlink(target, link)
        with self.assertRaises(lint.ProfileError):
            lint.lint_file(link)

    def test_fifo_refused_without_hanging(self):
        fifo = os.path.join(self.dir, "pipe.toml")
        os.mkfifo(fifo)
        with self.assertRaises(lint.ProfileError):
            lint.lint_file(fifo)

    def test_directory_refused(self):
        with self.assertRaises(lint.ProfileError):
            lint.lint_file(self.dir)

    def test_missing_file(self):
        with self.assertRaises(lint.ProfileError):
            lint.lint_file(os.path.join(self.dir, "nope.toml"))

    def test_invalid_utf8_refused(self):
        with self.assertRaises(lint.ProfileError):
            lint.lint_file(self.write("bad.toml", BASE.encode() + b"\n# \xff\xfe\n"))

    def test_nul_byte_refused(self):
        with self.assertRaises(lint.ProfileError):
            lint.lint_file(self.write("nul.toml", BASE.encode() + b"\n# \x00\n"))


class ParseChecks(unittest.TestCase):
    def test_duplicate_key_rejected(self):
        text = BASE.replace('memory = "8G"', 'memory = "8G"\nmemory = "4G"')
        self.assertIn("memory", text)
        with self.assertRaises(lint.ProfileError):
            lint.lint_text(text)

    def test_duplicate_table_rejected(self):
        with self.assertRaises(lint.ProfileError):
            lint.lint_text(BASE + "\n[disk]\nencrypted = false\n")

    def test_syntax_error_is_profile_error_without_echo(self):
        with self.assertRaises(lint.ProfileError) as cm:
            lint.lint_text('[box]\nname = "zzz-marker\n')
        self.assertNotIn("zzz-marker", str(cm.exception))

    def test_depth_cap(self):
        deep = "x = " + "[" * (lint.MAX_DEPTH + 2) + "]" * (lint.MAX_DEPTH + 2) + "\n"
        with self.assertRaises(lint.ProfileError):
            lint.lint_text(deep)

    def test_depth_one_over_cap_is_refused(self):
        n = lint.MAX_DEPTH  # root plus MAX_DEPTH arrays is one container too many
        with self.assertRaises(lint.ProfileError):
            lint.lint_text("x = " + "[" * n + "]" * n + "\n")

    def test_depth_at_cap_is_not_a_cap_error(self):
        # root(1) + depth-1 nested arrays = MAX_DEPTH containers
        n = lint.MAX_DEPTH - 1
        text = "x = " + "[" * n + "]" * n + "\n"
        got = lint.lint_text(text)  # UNKNOWN_KEY finding, not a ProfileError
        self.assertTrue(any(f.rule == "UNKNOWN_KEY" for f in got))

    def test_extreme_nesting_caught_as_profile_error(self):
        text = "x = " + "[" * 30000 + "]" * 30000
        self.assertLess(len(text), lint.MAX_BYTES)
        with self.assertRaises(lint.ProfileError):
            lint.lint_text(text)

    def test_array_length_cap(self):
        n = lint.MAX_ARRAY
        ok = BASE.replace(
            '["example-private-repo"',
            "["
            + ", ".join(f'"p{i:d}"' for i in range(n - 3))
            + ', "example-private-repo"',
            1,
        )
        lint.lint_text(ok)
        over = BASE.replace(
            '["example-private-repo"',
            "["
            + ", ".join(f'"p{i:d}"' for i in range(n + 1))
            + ', "example-private-repo"',
            1,
        )
        with self.assertRaises(lint.ProfileError):
            lint.lint_text(over)

    def test_string_length_cap(self):
        ok = BASE.replace("net-helper-example", "a" * lint.MAX_STRING)
        lint.lint_text(ok)
        over = BASE.replace("net-helper-example", "a" * (lint.MAX_STRING + 1))
        with self.assertRaises(lint.ProfileError):
            lint.lint_text(over)

    def test_key_length_cap(self):
        over = BASE + "\n[extra]\n%s = 1\n" % ("k" * (lint.MAX_KEY + 1))
        with self.assertRaises(lint.ProfileError):
            lint.lint_text(over)

    def test_node_count_cap(self):
        lines = "".join(f"k{i:d} = 1\n" for i in range(lint.MAX_NODES + 1))
        with self.assertRaises(lint.ProfileError):
            lint.lint_text("[box]\n" + lines)

    def test_datetime_and_other_toml_types_are_type_findings(self):
        text = BASE.replace("max_jobs = 2", "max_jobs = 1979-05-27T07:32:00Z")
        self.assertIn("TYPE", {f.rule for f in lint.lint_text(text)})


class CliChecks(TmpCase):
    def write_secret_profile(self):
        secret = "gh" + "p_" + "0" * 36
        text = BASE.replace(
            'bundle_ref = "safo-bundle-example"', f'bundle_ref = "{secret}"'
        )
        return self.write("broken_secret.toml", text), secret

    def run_cli(self, *argv):
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            code = cli.main(list(argv))
        return code, out.getvalue(), err.getvalue()

    def test_clean_exit_0(self):
        code, out, _ = self.run_cli("lint", os.path.join(FIX, "base.toml"))
        self.assertEqual((0, ""), (code, out))

    def test_findings_exit_1_with_rule_key_message_format(self):
        code, out, _ = self.run_cli("lint", os.path.join(FIX, "broken_structure.toml"))
        self.assertEqual(1, code)
        self.assertIn("UNKNOWN_KEY box.?: ", out)
        self.assertIn("GH_REPOS_WILDCARD github.repos[0]: ", out)

    def test_secret_value_not_printed(self):
        path, secret = self.write_secret_profile()
        code, out, err = self.run_cli("lint", path)
        self.assertEqual(1, code)
        self.assertIn("SECRET_SHAPE safo.bundle_ref: ", out)
        self.assertNotIn(secret, out + err)

    def test_warn_only_exits_0_and_prints_warning(self):
        path = self.write("w.toml", BASE.replace('"setup_token"', '"subscription"'))
        code, out, _ = self.run_cli("lint", path)
        self.assertEqual(0, code)
        self.assertIn("CLAUDE_SUBSCRIPTION claude.login_mode: ", out)
        self.assertTrue(out.startswith("warn "))

    def test_unreadable_exits_2(self):
        code, out, err = self.run_cli("lint", os.path.join(self.dir, "missing.toml"))
        self.assertEqual(2, code)
        self.assertEqual("", out)
        self.assertTrue(err)

    def test_duplicate_key_exits_2(self):
        path = self.write(
            "d.toml", BASE.replace('memory = "8G"', 'memory = "8G"\nmemory = "4G"')
        )
        self.assertEqual(2, self.run_cli("lint", path)[0])

    def test_usage_errors_exit_2(self):
        for argv in ([], ["lint"], ["bogus", "x"], ["lint", "a", "b"]):
            with self.subTest(argv=argv):
                self.assertEqual(2, self.run_cli(*argv)[0])

    def test_no_test_seams_in_cli(self):
        for argv in (["lint", "--max-bytes", "9999999", "x"], ["lint", "--rules", "x"]):
            self.assertEqual(2, self.run_cli(*argv)[0])

    def test_isolated_interpreter_subprocess(self):
        # -I drops cwd and PYTHONPATH; the runner adds src explicitly.
        runner = (
            "import sys, runpy; sys.path.insert(0, sys.argv[1]); "
            "sys.argv = ['agentbox_profile.cli'] + sys.argv[2:]; "
            "runpy.run_module('agentbox_profile.cli', run_name='__main__')"
        )
        src = os.path.join(HERE, os.pardir, "agent-47", "src")
        secret_path, _secret = self.write_secret_profile()
        cases = (
            (os.path.join(FIX, "base.toml"), 0),
            (secret_path, 1),
            (os.path.join(FIX, "broken_structure.toml"), 1),
        )
        for path, want in cases:
            fixture = os.path.basename(path)
            with self.subTest(fixture=fixture):
                r = subprocess.run(
                    [sys.executable, "-I", "-c", runner, src, "lint", path],
                    capture_output=True,
                    text=True,
                    timeout=60,
                    check=False,
                )
                self.assertEqual(want, r.returncode, r.stdout + r.stderr)


if __name__ == "__main__":
    unittest.main()
