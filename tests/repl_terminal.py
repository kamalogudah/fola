"""POSIX terminal regression tests: python3 tests/repl_terminal.py PATH_TO_FOLA."""

import os
from pathlib import Path
import pty
import select
import subprocess
import sys
import tempfile
import time


class Shell:
    def __init__(self, executable, history):
        self.master, slave = pty.openpty()
        self.process = subprocess.Popen(
            [executable], stdin=slave, stdout=slave, stderr=slave,
            env={**os.environ, "FOLA_HISTFILE": str(history), "TERM": "dumb"},
        )
        os.close(slave)
        self.expect(b"fola> ")

    def expect(self, expected):
        output = b""
        deadline = time.monotonic() + 10
        while expected not in output:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([self.master], [], [], remaining)[0]:
                raise AssertionError((expected, output))
            output += os.read(self.master, 65536)
        return output

    def send(self, data):
        os.write(self.master, data)

    def command(self, data, expected):
        self.send(data + b"\n")
        output = self.expect(b"fola> ")
        assert expected in output, output

    def close(self):
        if self.process.poll() is None:
            self.process.kill()
        self.process.wait(timeout=5)
        os.close(self.master)


def main():
    executable = str(Path(sys.argv[1]).resolve())
    with tempfile.TemporaryDirectory(prefix="fola-repl-") as directory:
        history = Path(directory) / "history"
        shell = Shell(executable, history)
        try:
            shell.command(b"x = 21", b"=> 21")
            shell.command(b"x * 2", b"=> 42")
            shell.send(b"[1,\n")
            shell.expect(b"...> ")
            shell.command(b"2]", b"=> [1, 2]")
            shell.command(b"1 + * 2", b"(repl)")
            shell.command(b"6 * 7", b"=> 42")
            # Up-arrow recall within this session.
            shell.command(b"\x1b[A", b"=> 42")
            shell.send(b"\x04")
            assert shell.process.wait(timeout=5) == 0
        finally:
            shell.close()
        assert "6 * 7" in history.read_text()

        shell = Shell(executable, history)
        try:
            # Recall from the previous process's persisted history.
            shell.command(b"\x1b[A", b"=> 42")
            shell.command(b"12345", b"=> 12345")
            shell.send(b"exit\n")
            assert shell.process.wait(timeout=5) == 0
        finally:
            shell.close()
        assert history.read_text().splitlines()[-2:] == ["12345", "exit"]
    print("REPL terminal tests passed")


if __name__ == "__main__":
    main()
