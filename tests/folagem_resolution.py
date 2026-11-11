"""Resolution and HTTP registry integration: python3 tests/folagem_resolution.py FOLAGEM."""
import base64
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
from urllib.parse import parse_qs, urlsplit


def checksum(bundle):
    """Folagem v1 bundle checksum: length-prefixed manifest and sorted files."""
    digest = hashlib.sha256(b"folagem-bundle-v1\n")

    def field(data):
        digest.update(len(data).to_bytes(8, "little"))
        digest.update(data)

    field(bundle["gemspec"].encode())
    for entry in bundle["files"]:
        field(entry["path"].encode())
        field(base64.b64decode(entry["content_base64"]))
    return digest.hexdigest()


def main():
    executable = str(Path(sys.argv[1]).resolve())
    env = {k: v for k, v in os.environ.items() if not k.startswith("FOLAGEM_")}
    with tempfile.TemporaryDirectory(prefix="folagem-resolution-") as temp:
        root = Path(temp)

        def run(*args, cwd, ok=True):
            result = subprocess.run([executable, *args], cwd=cwd, env=env,
                                    capture_output=True, text=True, timeout=20)
            assert (result.returncode == 0) == ok, result
            return result

        def package(path, name, version, dependencies=()):
            (path / "lib").mkdir(parents=True, exist_ok=True)
            spec = dict(format_version=1, name=name, version=version,
                        summary="Test package", dependencies=list(dependencies))
            (path / "fola.gemspec").write_text(json.dumps(spec))
            (path / "lib" / f"{name}.fola").write_text(f'# {name} {version}\n')
            return path

        def dep(name, version):
            return dict(name=name, version=version)

        def locked(path):
            lock = json.loads((path / "fola.lock").read_text())
            return {p["name"]: p["version"] for p in lock["packages"]}

        store = root / "store"
        env["FOLAGEM_PATH"] = str(store)
        for version in ("1.0.0", "2.0.0"):
            package(store / "shared" / version, "shared", version)
            package(store / "alpha" / version, "alpha", version,
                    [dep("shared", f"~> {version[0]}.0")])
        package(store / "beta/1.0.0", "beta", "1.0.0", [dep("shared", "< 2.0")])
        app = package(root / "app", "app", "1.0.0", [dep("alpha", ">= 1.0"), dep("beta", "1.0.0")])
        run("install", cwd=app)
        assert locked(app) == dict(alpha="1.0.0", beta="1.0.0", shared="1.0.0")
        before = (app / "fola.lock").read_bytes()
        package(store / "alpha/3.0.0", "alpha", "3.0.0", [dep("shared", "~> 1.0")])
        package(store / "shared/1.1.0", "shared", "1.1.0")
        run("install", cwd=app)
        assert (app / "fola.lock").read_bytes() == before
        run("update", cwd=app)
        assert locked(app) == dict(alpha="3.0.0", beta="1.0.0", shared="1.1.0")
        # A cyclic highest candidate must not prevent choosing a valid lower one.
        package(store / "alpha/4.0.0", "alpha", "4.0.0", [dep("alpha", "4.0.0")])
        run("update", cwd=app)
        assert locked(app)["alpha"] == "3.0.0"
        before = (app / "fola.lock").read_bytes()
        package(app, "app", "1.0.0", [dep("alpha", ">= 1"), dep("shared", ">= 5")])
        run("install", cwd=app, ok=False)
        assert (app / "fola.lock").read_bytes() == before
        assert not (app / ".folagem/packages/.installing").exists()
        # Empty projects still receive a lockfile; corrupt locks fail explicitly.
        empty = package(root / "empty", "empty", "1.0.0")
        run("install", cwd=empty)
        assert locked(empty) == {}
        (empty / "fola.lock").write_text("not json")
        run("install", cwd=empty, ok=False)
        run("update", cwd=empty)
        assert locked(empty) == {}

        del env["FOLAGEM_PATH"]
        bundles = {}
        queries = []
        requests = []

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def respond(self, code, data):
                body = json.dumps(data).encode()
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_POST(self):
                requests.append(("POST", self.path))
                if self.headers.get("Authorization") != "Bearer test-secret":
                    return self.respond(401, {})
                assert self.path == "/api/v1/packages"
                bundle = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                spec = json.loads(bundle["gemspec"])
                key = spec["name"], spec["version"]
                if key in bundles:
                    return self.respond(409, {})
                assert bundle["sha256"] == checksum(bundle)
                bundles[key] = bundle
                self.respond(201, {})

            def do_GET(self):
                requests.append(("GET", self.path))
                url = urlsplit(self.path)
                if url.path == "/api/v1/search":
                    queries.append(parse_qs(url.query)["q"][0])
                    return self.respond(200, {"packages": ["remote"]})
                parts = url.path.split("/")
                if len(parts) == 5:
                    versions = [v for n, v in bundles if n == parts[4]]
                    return self.respond(200 if versions else 404, {"versions": versions})
                if len(parts) == 6:
                    bundle = bundles.get((parts[4], parts[5]))
                    return self.respond(200 if bundle else 404, bundle or {})
                self.respond(404, {})

        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        env["FOLAGEM_REGISTRY"] = f"http://127.0.0.1:{server.server_port}"
        env["FOLAGEM_TOKEN"] = "test-secret"
        try:
            leaf = package(root / "leaf", "leaf", "1.0.0")
            run("publish", cwd=leaf)
            remote = package(root / "remote", "remote", "1.0.0", [dep("leaf", ">= 1.0")])
            (remote / "lib/data").mkdir()
            binary = bytes(range(256))
            (remote / "lib/data/binary").write_bytes(binary)
            run("publish", cwd=remote)
            assert "PackageAlreadyPublished" in run("publish", cwd=remote, ok=False).stderr
            env["FOLAGEM_TOKEN"] = "incorrect"
            assert "RegistryUnauthorized" in run("publish", cwd=remote, ok=False).stderr
            env["FOLAGEM_TOKEN"] = "test-secret"
            result = run("search", "a & b/é", cwd=root)
            assert json.loads(result.stdout) == {"packages": ["remote"]}
            assert queries == ["a & b/é"]
            consumer = package(root / "consumer", "consumer", "1.0.0", [dep("remote", "~> 1.0")])
            run("install", cwd=consumer)
            assert locked(consumer) == dict(leaf="1.0.0", remote="1.0.0")
            assert (consumer / ".folagem/packages/remote-1.0.0/lib/data/binary").read_bytes() == binary
            package(leaf, "leaf", "1.1.0")
            run("publish", cwd=leaf)
            run("install", cwd=consumer)
            assert locked(consumer)["leaf"] == "1.0.0"
            run("update", cwd=consumer)
            assert locked(consumer)["leaf"] == "1.1.0"
            # Unsafe server payloads never escape the staging directory.
            evil_spec = dict(format_version=1, name="evil", version="1.0.0", summary="Bad")
            bundles["evil", "1.0.0"] = dict(gemspec=json.dumps(evil_spec), files=[
                dict(path="lib/../../escaped", content_base64=base64.b64encode(b"bad").decode())])
            assert "InvalidPackagePath" in run("install", "evil", cwd=consumer, ok=False).stderr
            assert not list(consumer.rglob("escaped"))
            assert not list(consumer.rglob("*.downloading"))
            # Mismatched identities and registry path dependencies are rejected.
            bundles["evil", "1.0.0"]["files"] = []
            evil_spec["name"] = "different"
            bundles["evil", "1.0.0"]["gemspec"] = json.dumps(evil_spec)
            assert "MissingPackageChecksum" in run("install", "evil", cwd=consumer, ok=False).stderr
            bundles["evil", "1.0.0"]["sha256"] = "0" * 64
            assert "PackageChecksumMismatch" in run("install", "evil", cwd=consumer, ok=False).stderr
            bundles["evil", "1.0.0"]["sha256"] = checksum(bundles["evil", "1.0.0"])
            assert "PackageIdentityMismatch" in run("install", "evil", cwd=consumer, ok=False).stderr
            package(remote, "remote", "1.0.0", [dict(name="leaf", version="1", path="../leaf")])
            count = len(requests)
            assert "RegistryPathDependency" in run("publish", cwd=remote, ok=False).stderr
            assert len(requests) == count
        finally:
            server.shutdown()
            server.server_close()
            thread.join()
        # A locked graph can be reinstalled offline and relocated with its cache.
        before = (consumer / "fola.lock").read_bytes()
        relocated = root / "relocated"
        consumer.rename(relocated)
        run("install", cwd=relocated)
        assert (relocated / "fola.lock").read_bytes() == before
    print("Folagem resolution and registry tests passed")


if __name__ == "__main__":
    main()
