#!/usr/bin/python3 -I
# SPDX-License-Identifier: Apache-2.0
"""Run a command on a pseudo-terminal and answer its y/N prompts the way a person does.

usage: pty-answer.py SECONDS COMMAND [ARG...]

An answer ("y" and Enter) is typed only AFTER a prompt ending in "[y/N] " has been printed, one
answer per prompt. That is the point of this helper: piping a stream of answers into the command
would hide a prompt that does not wait for its answer. Everything the command prints is copied to
standard output. The last line printed is "pty-answer: prompts=N answers=N". The exit code is the
command's own, or 124 when it did not finish within SECONDS.
"""

import os
import pty
import select
import signal
import sys
import time

PROMPT = os.environ.get(
    "PTY_PROMPT", "[y/N] "
).encode()  # a test may wait for another prompt
ANSWER = os.environ.get("PTY_ANSWER", "y").encode() + b"\n"


def main() -> int:
    if len(sys.argv) < 3 or not sys.argv[1].isdigit():
        print("usage: pty-answer.py SECONDS COMMAND [ARG...]", file=sys.stderr)
        return 2
    deadline = time.monotonic() + int(sys.argv[1])
    pid, master = pty.fork()
    if pid == 0:
        os.execvp(sys.argv[2], sys.argv[2:])
    prompts = answers = 0
    pending = b""
    status = None
    out = sys.stdout.buffer
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            os.kill(pid, signal.SIGKILL)
            os.waitpid(pid, 0)
            out.write(b"\npty-answer: timed out\n")
            out.flush()
            return 124
        ready, _, _ = select.select([master], [], [], min(remaining, 1.0))
        if not ready:
            continue
        try:
            data = os.read(master, 65536)
        except OSError:
            data = b""
        if not data:
            break
        out.write(data)
        pending += data
        while PROMPT in pending:
            pending = pending.split(PROMPT, 1)[1]
            prompts += 1
            os.write(master, ANSWER)
            answers += 1
        pending = pending[-len(PROMPT) :]
    _, status = os.waitpid(pid, 0)
    os.close(master)
    out.write(f"\npty-answer: prompts={prompts} answers={answers}\n".encode())
    out.flush()
    return os.waitstatus_to_exitcode(status)


if __name__ == "__main__":
    raise SystemExit(main())
