# SPDX-License-Identifier: Apache-2.0
"""Unit and hostile-input tests for bladerunner/runner/ra-build-requires."""

import os
import shutil
import subprocess
import tempfile
import types
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
SCRIPT = os.path.join(REPO, "bladerunner", "runner", "ra-build-requires")
WORK_ROOT = os.path.join(HERE, "_work")  # gitignored; never /tmp
REFUSAL = "ra-build-requires: refused pyproject"


def _load_module() -> types.ModuleType:
    module = types.ModuleType("ra_build_requires")
    module.__file__ = SCRIPT
    with open(SCRIPT, encoding="utf-8") as fh:
        source = fh.read()
    exec(compile(source, SCRIPT, "exec"), module.__dict__)  # noqa: S102
    return module


MOD = _load_module()


class BuildRequiresTestCase(unittest.TestCase):
    def setUp(self) -> None:
        os.makedirs(WORK_ROOT, exist_ok=True)
        self.dir = tempfile.mkdtemp(dir=WORK_ROOT)
        self.addCleanup(shutil.rmtree, self.dir, True)

    def write(self, name: str, data: str | bytes) -> str:
        path = os.path.join(self.dir, name)
        with open(path, "wb") as fh:
            fh.write(data if isinstance(data, bytes) else data.encode("utf-8"))
        return path

    def run_cli(
        self, *args: str, cwd: str | None = None
    ) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [SCRIPT, *args],
            cwd=cwd,
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )

    def assert_refused(self, path: str) -> None:
        for mode_args in ([path], ["--is-package", path]):
            res = self.run_cli(*mode_args)
            self.assertEqual(
                2, res.returncode, f"args={mode_args!r} stderr={res.stderr!r}"
            )
            self.assertEqual("", res.stdout, f"args={mode_args!r}")
            self.assertEqual(f"{REFUSAL}\n", res.stderr, f"args={mode_args!r}")


class PackageDetectionTests(BuildRequiresTestCase):
    def test_standard_build_system_is_package_and_prints_requires(self) -> None:
        path = self.write(
            "pyproject.toml",
            '[build-system]\nrequires = ["setuptools>=68", "wheel>=0.44"]\n'
            'build-backend = "setuptools.build_meta"\n',
        )
        req_res = self.run_cli(path)
        self.assertEqual(0, req_res.returncode)
        self.assertEqual("setuptools>=68\nwheel>=0.44\n", req_res.stdout)
        self.assertEqual("", req_res.stderr)

        pkg_res = self.run_cli("--is-package", path)
        self.assertEqual(0, pkg_res.returncode)
        self.assertEqual("", pkg_res.stdout)
        self.assertEqual("", pkg_res.stderr)

    def test_build_system_requires_without_backend_is_package(self) -> None:
        path = self.write(
            "pyproject.toml",
            '[build-system]\nrequires = ["setuptools>=75"]\n',
        )
        self.assertEqual(0, self.run_cli(path).returncode)
        pkg_res = self.run_cli("--is-package", path)
        self.assertEqual(0, pkg_res.returncode)
        self.assertEqual("", pkg_res.stdout)
        self.assertEqual("", pkg_res.stderr)

    def test_build_system_backend_with_empty_requires_is_package(self) -> None:
        path = self.write(
            "pyproject.toml",
            '[build-system]\nrequires = []\nbuild-backend = "setuptools.build_meta:__legacy__"\n',
        )
        req_res = self.run_cli(path)
        self.assertEqual(0, req_res.returncode)
        self.assertEqual("", req_res.stdout)
        pkg_res = self.run_cli("--is-package", path)
        self.assertEqual(0, pkg_res.returncode)

    def test_build_system_backend_without_requires_key_is_package(self) -> None:
        path = self.write(
            "pyproject.toml",
            '[build-system]\nbuild-backend = "custom_backend:build"\nbackend-path = ["."]\n',
        )
        self.assertEqual(0, self.run_cli(path).returncode)
        self.assertEqual(0, self.run_cli("--is-package", path).returncode)

    def test_tool_config_only_is_not_package(self) -> None:
        path = self.write(
            "pyproject.toml",
            '[tool.ruff]\nline-length = 100\n\n[tool.pytest.ini_options]\ntestpaths = ["tests"]\n',
        )
        req_res = self.run_cli(path)
        self.assertEqual(0, req_res.returncode)
        self.assertEqual("", req_res.stdout)
        self.assertEqual("", req_res.stderr)

        pkg_res = self.run_cli("--is-package", path)
        self.assertEqual(1, pkg_res.returncode)
        self.assertEqual("", pkg_res.stdout)
        self.assertEqual("", pkg_res.stderr)

    def test_empty_file_is_not_package(self) -> None:
        path = self.write("pyproject.toml", "")
        self.assertEqual(0, self.run_cli(path).returncode)
        self.assertEqual(1, self.run_cli("--is-package", path).returncode)

    def test_empty_build_system_table_is_package(self) -> None:
        for content in ("[build-system]\n", "[build-system]\nrequires = []\n"):
            path = self.write("pyproject.toml", content)
            req_res = self.run_cli(path)
            self.assertEqual(0, req_res.returncode)
            self.assertEqual("", req_res.stdout)
            self.assertEqual("", req_res.stderr)

            pkg_res = self.run_cli("--is-package", path)
            self.assertEqual(0, pkg_res.returncode)
            self.assertEqual("", pkg_res.stdout)
            self.assertEqual("", pkg_res.stderr)

    def test_project_without_build_system_is_package(self) -> None:
        self.write("setup.py", "from setuptools import setup\nsetup()\n")
        self.write("setup.cfg", "[metadata]\nname = example\n")
        for content in (
            '[project]\nname = "example"\nversion = "0.1.0"\n',
            "[project]\n",
        ):
            path = self.write("pyproject.toml", content)
            req_res = self.run_cli(path)
            self.assertEqual(0, req_res.returncode)
            self.assertEqual("", req_res.stdout)
            self.assertEqual("", req_res.stderr)

            pkg_res = self.run_cli("--is-package", path)
            self.assertEqual(0, pkg_res.returncode)
            self.assertEqual("", pkg_res.stdout)
            self.assertEqual("", pkg_res.stderr)

    def test_double_dash_separator_accepts_dash_prefixed_path(self) -> None:
        path = self.write("-pyproject.toml", "[tool.ruff]\nline-length = 88\n")
        res = self.run_cli("--is-package", "--", "-pyproject.toml", cwd=self.dir)
        self.assertEqual(1, res.returncode)
        self.assertTrue(os.path.exists(path))


class HardeningAndRefusalTests(BuildRequiresTestCase):
    def test_cli_bad_arguments_refused(self) -> None:
        valid = self.write("pyproject.toml", "[tool.ruff]\n")
        for bad_args in (
            (),
            ("--is-package",),
            ("--unknown", valid),
            ("-h",),
            ("--is-package", valid, valid),
            (valid, valid),
            ("--is-package", "--is-package", valid),
            ("--is-package", "-"),
            ("--",),
        ):
            res = self.run_cli(*bad_args)
            self.assertEqual(2, res.returncode, f"args={bad_args!r}")
            self.assertEqual("", res.stdout)
            self.assertEqual(f"{REFUSAL}\n", res.stderr)

    def test_malformed_toml_refused_without_echoing_input(self) -> None:
        path = self.write(
            "pyproject.toml", '[build-system\nname = "secret-marker-zzz"\n'
        )
        self.assert_refused(path)

    def test_duplicate_keys_refused(self) -> None:
        path = self.write(
            "pyproject.toml",
            '[build-system]\nrequires = ["setuptools"]\nrequires = ["wheel"]\n',
        )
        self.assert_refused(path)

    def test_non_table_build_system_refused(self) -> None:
        for body in ("build-system = []\n", 'build-system = "setuptools"\n'):
            path = self.write("pyproject.toml", body)
            self.assert_refused(path)

    def test_non_table_project_refused(self) -> None:
        for body in (
            'project = "bad"\n',
            "project = []\n",
            "project = 123\n",
            'project = "bad"\n[build-system]\nrequires = ["setuptools"]\n',
        ):
            path = self.write("pyproject.toml", body)
            self.assert_refused(path)

    def test_invalid_requires_entries_refused(self) -> None:
        for bad in (
            'requires = "setuptools"',
            "requires = [123]",
            'requires = [""]',
            'requires = ["evil @ https://example.invalid/x.whl"]',
            'requires = ["--index-url"]',
            'requires = ["pkg\\n>=1.0"]',
            'requires = ["pkg\\r>=1.0"]',
        ):
            path = self.write("pyproject.toml", f"[build-system]\n{bad}\n")
            self.assert_refused(path)

    def test_invalid_build_backend_refused(self) -> None:
        for bad in (
            'build-backend = ""',
            "build-backend = 123",
            'build-backend = ["setuptools.build_meta"]',
            'build-backend = "setuptools.build_meta; id"',
            'build-backend = "setuptools.build_meta\\n"',
            'build-backend = "foo..bar"',
            'build-backend = "foo:bar:baz"',
            'build-backend = "123invalid"',
            'build-backend = "' + "a" * (MOD.MAX_BACKEND + 1) + '"',
        ):
            path = self.write("pyproject.toml", f"[build-system]\n{bad}\n")
            self.assert_refused(path)

    def test_symlink_and_dangling_symlink_refused(self) -> None:
        target = self.write("real.toml", '[build-system]\nrequires = ["setuptools"]\n')
        link = os.path.join(self.dir, "link.toml")
        os.symlink(target, link)
        self.assert_refused(link)

        dangling = os.path.join(self.dir, "dangling.toml")
        os.symlink(os.path.join(self.dir, "missing.toml"), dangling)
        self.assert_refused(dangling)

    def test_fifo_refused_without_hanging(self) -> None:
        fifo = os.path.join(self.dir, "pipe.toml")
        os.mkfifo(fifo)
        self.assert_refused(fifo)

    def test_directory_and_missing_file_refused(self) -> None:
        self.assert_refused(self.dir)
        self.assert_refused(os.path.join(self.dir, "does-not-exist.toml"))

    def test_invalid_utf8_and_nul_byte_refused(self) -> None:
        bad_utf8 = self.write("bad-utf8.toml", b"[tool.ruff]\n# \xff\xfe\n")
        self.assert_refused(bad_utf8)
        nul = self.write("nul.toml", b"[tool.ruff]\n# \x00\n")
        self.assert_refused(nul)

    def test_size_cap_boundary_and_bounded_read(self) -> None:
        header = b'[build-system]\nrequires = ["setuptools"]\n# '
        at_cap = header + b"x" * (MOD.MAX_FILE_BYTES - len(header))
        over_cap = at_cap + b"x"
        self.assertEqual(MOD.MAX_FILE_BYTES, len(at_cap))
        self.assertEqual(MOD.MAX_FILE_BYTES + 1, len(over_cap))

        ok_path = self.write("at-cap.toml", at_cap)
        self.assertEqual(0, self.run_cli("--is-package", ok_path).returncode)

        over_path = self.write("over-cap.toml", over_cap)
        self.assert_refused(over_path)

        sparse = os.path.join(self.dir, "sparse.toml")
        with open(sparse, "wb") as fh:
            fh.truncate(50 * 1024 * 1024)
        real_read = os.read
        reads: list[tuple[int, int]] = []

        def spy(fd: int, n: int) -> bytes:
            data = real_read(fd, n)
            reads.append((n, len(data)))
            return data

        with mock.patch.object(MOD.os, "read", spy), self.assertRaises(MOD.Refused):
            MOD.parse_pyproject(sparse)
        self.assertTrue(reads, "bounded-read spy collected nothing")
        self.assertLessEqual(sum(r for _n, r in reads), MOD.MAX_FILE_BYTES + 1)
        self.assertLessEqual(max(n for n, _r in reads), MOD.MAX_FILE_BYTES + 1)

    def test_depth_and_node_caps_refused(self) -> None:
        deep = "x = " + "[" * (MOD.MAX_DEPTH + 1) + "]" * (MOD.MAX_DEPTH + 1) + "\n"
        deep_path = self.write("deep.toml", deep)
        self.assert_refused(deep_path)

        many_nodes = "x = [" + ",".join("1" for _ in range(MOD.MAX_NODES + 1)) + "]\n"
        many_path = self.write("many.toml", many_nodes)
        self.assert_refused(many_path)

    def test_isolated_mode_ignores_cwd_poison_module(self) -> None:
        self.write("tomllib.py", 'raise RuntimeError("cwd module was imported")\n')
        path = self.write("pyproject.toml", "[tool.ruff]\nline-length = 100\n")
        res = self.run_cli("--is-package", path, cwd=self.dir)
        self.assertEqual(1, res.returncode, f"stderr={res.stderr!r}")
        self.assertEqual("", res.stderr)


if __name__ == "__main__":
    unittest.main()
