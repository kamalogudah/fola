"""Offline CLI integration tests: python3 tests/folagem_cli.py FOLAGEM FOLA."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def main():
    folagem, fola = (str(Path(arg).resolve()) for arg in sys.argv[1:])
    environment = {k: v for k, v in os.environ.items() if not k.startswith("FOLAGEM_")}
    with tempfile.TemporaryDirectory(prefix="folagem-") as temp:
        root = Path(temp)

        def run(*args, cwd=root, ok=True):
            result = subprocess.run(args, cwd=cwd, env=environment, text=True,
                                    capture_output=True, timeout=15)
            assert (result.returncode == 0) == ok, result
            return result

        assert "Usage:" in run(folagem, "--help").stdout
        run(folagem, "init")
        assert json.loads((root / "my_package/fola.gemspec").read_text())["name"] == "my_package"
        for name in ("app", "greeting"):
            run(folagem, "init", name)
        before = (root / "app/fola.gemspec").read_bytes()
        run(folagem, "init", "app", ok=False)
        assert (root / "app/fola.gemspec").read_bytes() == before
        run(folagem, "init", "../escape", ok=False)
        run(folagem, "unknown", ok=False)
        run(folagem, "install", cwd=root / "app")
        run(fola, "run", "-I", "lib", "test/smoke.fola", cwd=root / "app")
        manifest_path = root / "app/fola.gemspec"
        manifest = json.loads(manifest_path.read_text())
        manifest["dependencies"] = [{"name": "greeting", "version": "0.1.0", "path": "../greeting"}]
        manifest_path.write_text(json.dumps(manifest))
        (root / "greeting/lib/greeting.fola").write_text('def greeting; "hello from a folagem"; end\n')
        (root / "app/main.fola").write_text('require "greeting"\nputs greeting\n')
        run(folagem, "install", "greeting", cwd=root / "app")
        run(folagem, "install", cwd=root / "app")
        result = run(fola, "run", "-I", ".folagem/packages/greeting-0.1.0/lib", "main.fola", cwd=root / "app")
        assert "hello from a folagem" in result.stdout, result
        run(folagem, "install", "unknown", cwd=root / "app", ok=False)
        # Reject a library symlink without publishing the new package.
        run(folagem, "init", "unsafe")
        (root / "unsafe/lib/link").symlink_to(root / "app/main.fola")
        manifest["dependencies"] = [{"name": "unsafe", "version": "0.1.0", "path": "../unsafe"}]
        manifest_path.write_text(json.dumps(manifest))
        assert "UnsupportedPackageFile" in run(folagem, "install", cwd=root / "app", ok=False).stderr
        assert not (root / "app/.folagem/packages/unsafe-0.1.0").exists()
        assert not (root / "app/.folagem/packages/.installing").exists()
        # Bare named installs work without a project manifest and choose versions
        # numerically (0.10.0 is newer than 0.9.0), ignoring invalid directories.
        for version in ("0.9.0", "0.10.0", "invalid"):
            package = root / "store/tool" / version
            (package / "lib").mkdir(parents=True)
            (package / "lib/tool.fola").write_text('puts "tool"\n')
            (package / "fola.gemspec").write_text(json.dumps({
                "format_version": 1, "name": "tool", "version": version,
                "summary": "A tool",
            }))
        standalone = root / "standalone"
        standalone.mkdir()
        environment["FOLAGEM_PATH"] = str(root / "store")
        run(folagem, "install", "tool", cwd=standalone)
        assert (standalone / ".folagem/packages/tool-0.10.0/lib/tool.fola").exists()
        assert not (standalone / ".folagem/packages/tool-0.9.0").exists()
    print("Folagem CLI tests passed")


if __name__ == "__main__":
    main()
