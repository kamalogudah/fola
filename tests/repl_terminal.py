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
    def __init__(self, executable, history, term="dumb", no_color=False):
        self.pending = b""
        self.master, slave = pty.openpty()
        environment = {key: value for key, value in os.environ.items() if key != "NO_COLOR"}
        self.process = subprocess.Popen(
            [executable], stdin=slave, stdout=slave, stderr=slave,
            env={**environment, "FOLA_HISTFILE": str(history), "TERM": term, **({"NO_COLOR": "1"} if no_color else {})},
        )
        os.close(slave)
        self.expect(b"fola> ")

    def expect(self, expected):
        output = self.pending
        self.pending = b""
        deadline = time.monotonic() + 10
        while expected not in output:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([self.master], [], [], remaining)[0]:
                raise AssertionError((expected, output))
            output += os.read(self.master, 65536)
        end = output.index(expected) + len(expected)
        self.pending = output[end:]
        return output[:end]

    def send(self, data):
        os.write(self.master, data)

    def command(self, data, expected):
        self.send(data + b"\n")
        self.expect(expected)
        self.expect(b"fola> ")

    def wait(self, timeout=5):
        # Keep reading while the process exits: on macOS a process closing
        # its terminal blocks until the master has read pending output (such
        # as readline's echo of `exit`), so an unread pty never lets it go.
        deadline = time.monotonic() + timeout
        while self.process.poll() is None:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise subprocess.TimeoutExpired(self.process.args, timeout)
            if select.select([self.master], [], [], min(remaining, 0.1))[0]:
                try:
                    data = os.read(self.master, 65536)
                except OSError:  # EIO once the slave side is fully closed
                    data = b""
                self.pending += data
                if not data:
                    time.sleep(0.01)
        return self.process.returncode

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
            shell.command(b"greeting = \"hello\"", b'=> "hello"')
            shell.command(b"gree\t", b'=> "hello"')
            shell.command(b"greeting.upcas\t", b'=> "HELLO"')
            shell.command(b"class CustomConstant; end", b"=>")
            shell.command(b"CustomCons\t", b"CustomConstant")
            shell.command(b"def custom_method; 42; end", b"=>")
            shell.command(b"custom_met\t", b"=> 42")
            shell.command(b"class Box; def initialize; @value = 42; end; def boxed_value; @value; end; end", b"=>")
            shell.command(b"box = Box.new", b"@value=42")
            shell.command(b"box.boxed_v\t", b"=> 42")
            shell.command(b"inspect box", b"#<Box @value=42>")
            shell.command(b"help String", b"upcase")
            shell.command(b"inspect greeting", b'=> "hello"')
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
            assert shell.wait() == 0
        finally:
            shell.close()
        assert "6 * 7" in history.read_text()

        shell = Shell(executable, history)
        try:
            # Recall from the previous process's persisted history.
            shell.command(b"\x1b[A", b"=> 42")
            shell.command(b"12345", b"=> 12345")
            shell.send(b"exit\n")
            assert shell.wait() == 0
        finally:
            shell.close()
        assert history.read_text().splitlines()[-2:] == ["12345", "exit"]
        for no_color in (False, True):
            shell = Shell(executable, history, term="xterm-256color", no_color=no_color)
            try:
                shell.send(b"123")
                output = shell.expect(b"123" if no_color else b"\x1b[36m123")
                if not no_color:
                    assert b"\x1b[36m" in output, output
                else:
                    assert b"\x1b[36m" not in output, output
                shell.command(b"", b"=> 123")
                shell.command(b"\x1b[A", b"=> 123")
            finally:
                shell.close()
    print("REPL terminal tests passed")


if __name__ == "__main__":
    main()
