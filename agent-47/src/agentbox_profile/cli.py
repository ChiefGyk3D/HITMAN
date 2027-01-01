# SPDX-License-Identifier: Apache-2.0
"""Command line: python -I -m agentbox_profile.cli lint PATH

Exit codes: 0 no errors (warnings may print), 1 findings, 2 the profile could
not be read or parsed, or bad usage. Output lines are `RULE key: message`
(warnings carry a `warn ` prefix). Values from the profile are never printed.
There are deliberately no options: nothing here can loosen a limit.
"""

import sys

from . import lint

USAGE = "usage: python -I -m agentbox_profile.cli lint PATH"


def main(argv=None):
    argv = sys.argv[1:] if argv is None else list(argv)
    if len(argv) != 2 or argv[0] != "lint" or argv[1].startswith("-"):
        print(USAGE, file=sys.stderr)
        return 2
    try:
        findings = lint.lint_file(argv[1])
    except lint.ProfileError as exc:
        print(f"cannot lint profile: {exc}", file=sys.stderr)
        return 2
    for finding in findings:
        print(lint.format_finding(finding))
    return 1 if lint.errors(findings) else 0


if __name__ == "__main__":
    sys.exit(main())
