# SPDX-License-Identifier: Apache-2.0
"""The shipped example must lint clean, stay placeholder-only and stay in sync."""

import os
import unittest

import _bootstrap  # noqa: F401

from agentbox_profile import lint

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), os.pardir)
EXAMPLES = (
    os.path.join(ROOT, "contracts", "examples", "box.profile.example.toml"),
    os.path.join(ROOT, "contracts", "examples", "box.profile.kvm.example.toml"),
)


class Example(unittest.TestCase):
    def test_example_lints_clean(self):
        for example in EXAMPLES:
            with self.subTest(example=os.path.basename(example)):
                self.assertEqual(
                    [], [lint.format_finding(f) for f in lint.lint_file(example)]
                )

    def test_example_has_no_em_dash_and_only_documentation_addresses(self):
        import re

        for example in EXAMPLES:
            with self.subTest(example=os.path.basename(example)):
                with open(example, encoding="utf-8") as fh:
                    text = fh.read()
                self.assertNotIn(chr(0x2014), text)
                self.assertIn("example.invalid", text)
                for ip in re.findall(
                    r"(?<![\w.])\d{1,3}(?:\.\d{1,3}){3}(?![\w.-])", text
                ):
                    self.assertTrue(
                        ip.startswith(("192.0.2.", "198.51.100.", "203.0.113.")),
                        "non-documentation address in example",
                    )


if __name__ == "__main__":
    unittest.main()
