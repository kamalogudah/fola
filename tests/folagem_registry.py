"""Registry server API tests: python3 tests/folagem_registry.py FOLAGEM_REGISTRY FOLAGEM.

Starts the real folagem-registry on a loopback port and drives it with the
folagem CLI and raw HTTP requests.
"""
import json
import os
import socket
from pathlib import Path
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request


def main():
    server_exe = str(Path(sys.argv[1]).resolve())
    client_exe = str(Path(sys.argv[2]).resolve())
    base_env = {k: v for k, v in os.environ.items() if not k.startswith("FOLAGEM_")}
    with tempfile.TemporaryDirectory(prefix="folagem-registry-") as temp:
        root = Path(temp)
        store = root / "store"

        def admin(*args, ok=True):
            result = subprocess.run([server_exe, *args, "--root", str(store)], env=base_env,
                                    capture_output=True, text=True, timeout=20)
            assert (result.returncode == 0) == ok, result
            return result

        def keygen():
            out = subprocess.run([client_exe, "keygen"], capture_output=True, text=True,
                                 check=True, env=base_env).stdout
            pairs = dict(line.split("=", 1) for line in out.splitlines())
            return pairs["FOLAGEM_SIGNING_KEY"], pairs["public_key"]

        alice = admin("add-user", "alice").stdout.strip()
        bob = admin("add-user", "bob").stdout.strip()
        secret, public = keygen()
        signer = admin("add-user", "signer", "--public-key", public).stdout.strip()
        assert alice.startswith("fgm_") and len({alice, bob, signer}) == 3
        users = (store / "users.json").read_text()
        assert alice not in users and public in users, "only token hashes are stored"
        admin("add-user", "bad", "--public-key", "nothex", ok=False)

        server = subprocess.Popen([server_exe, "serve", "--root", str(store), "--listen", "127.0.0.1:0"],
                                  env=base_env, stdout=subprocess.PIPE, text=True)
        try:
            line = server.stdout.readline()
            assert "listening on http://127.0.0.1:" in line, line
            url = line.strip().rsplit(" ", 1)[1]

            def http(method, path, body=None, token=None):
                request = urllib.request.Request(url + path, data=body, method=method)
                if token:
                    request.add_header("Authorization", f"Bearer {token}")
                try:
                    with urllib.request.urlopen(request, timeout=20) as response:
                        return response.status, json.loads(response.read())
                except urllib.error.HTTPError as error:
                    return error.code, json.loads(error.read())

            def run(*args, cwd, token=None, ok=True, **extra):
                env = dict(base_env, FOLAGEM_REGISTRY=url, **extra)
                if token:
                    env["FOLAGEM_TOKEN"] = token
                result = subprocess.run([client_exe, *args], cwd=cwd, env=env,
                                        capture_output=True, text=True, timeout=20)
                assert (result.returncode == 0) == ok, result
                return result

            def package(path, name, version, dependencies=(), entry=True):
                (path / "lib").mkdir(parents=True, exist_ok=True)
                for old in (path / "lib").glob("*.fola"):
                    old.unlink()
                spec = dict(format_version=1, name=name, version=version,
                            summary=f"The {name} package", dependencies=list(dependencies))
                (path / "fola.gemspec").write_text(json.dumps(spec))
                (path / "lib" / (f"{name}.fola" if entry else "other.fola")).write_text(f"# {name} {version}\n")
                return path

            def locked(path):
                return {p["name"]: p["version"] for p in json.loads((path / "fola.lock").read_text())["packages"]}

            assert http("GET", "/health") == (200, {"status": "ok"})

            # Upload, immutability, semantic versioning, and ownership.
            leaf = package(root / "leaf", "leaf", "1.0.0")
            assert "Published leaf 1.0.0" in run("publish", cwd=leaf, token=alice).stdout
            assert "PackageAlreadyPublished" in run("publish", cwd=leaf, token=alice, ok=False).stderr
            run("publish", cwd=package(leaf, "leaf", "1.2.0"), token=alice)
            result = run("publish", cwd=package(leaf, "leaf", "1.1.0"), token=alice, ok=False)
            assert "PackageRejected" in result.stderr and "VersionNotIncreasing" in result.stderr, result.stderr
            run("publish", cwd=package(leaf, "leaf", "2.0.0"), token=alice)
            result = run("publish", cwd=package(leaf, "leaf", "2.1.0"), token=bob, ok=False)
            assert "NotPackageOwner" in result.stderr, result.stderr
            assert "RegistryUnauthorized" in run("publish", cwd=leaf, token="fgm_nope", ok=False).stderr
            assert "RegistryUnauthorized" in run("publish", cwd=leaf, ok=False).stderr
            assert http("GET", "/api/v1/packages/leaf") == (200, {"versions": ["1.0.0", "1.2.0", "2.0.0"]})

            # Manifest validation.
            odd = package(root / "odd", "odd", "1.0.0", entry=False)
            assert "MissingEntryPoint" in run("publish", cwd=odd, token=bob, ok=False).stderr
            needy = package(root / "needy", "needy", "1.0.0", [dict(name="leaf", version="~> 3.0")])
            assert "UnresolvableDependency" in run("publish", cwd=needy, token=bob, ok=False).stderr
            remote = package(root / "remote", "remote", "1.0.0", [dict(name="leaf", version="~> 1.0")])
            (remote / "lib/data").mkdir()
            binary = bytes(range(256))
            (remote / "lib/data/binary").write_bytes(binary)
            run("publish", cwd=remote, token=bob)
            status, body = http("POST", "/api/v1/packages", b'{"gemspec":"{}","files":[]}', token=bob)
            assert (status, body["error"]) == (400, "MissingField"), body
            status, body = http("POST", "/api/v1/packages", b"not json", token=bob)
            assert (status, body["error"]) == (400, "SyntaxError"), body
            # Oversized uploads are refused from the headers, before the body is read.
            host, port = url.removeprefix("http://").rsplit(":", 1)
            with socket.create_connection((host, int(port)), timeout=20) as sock:
                sock.sendall(b"POST /api/v1/packages HTTP/1.1\r\nHost: x\r\n"
                             b"Content-Length: 16777217\r\n\r\n")
                reply = sock.recv(4096)
            assert reply.startswith(b"HTTP/1.1 413 "), reply
            assert http("DELETE", "/api/v1/packages/leaf", token=alice)[0] == 405

            # Signatures: required for accounts with keys, verified on download.
            signed = package(root / "signed", "signed", "1.0.0")
            assert "SignatureRequired" in run("publish", cwd=signed, token=signer, ok=False).stderr
            other_secret, _ = keygen()
            result = run("publish", cwd=signed, token=signer, ok=False, FOLAGEM_SIGNING_KEY=other_secret)
            assert "SignatureVerificationFailed" in result.stderr
            assert "UnknownSigningKey" in run("publish", cwd=package(root / "plain", "plain", "1.0.0"),
                                              token=bob, ok=False, FOLAGEM_SIGNING_KEY=secret).stderr
            run("publish", cwd=signed, token=signer, FOLAGEM_SIGNING_KEY=secret)
            status, bundle = http("GET", "/api/v1/packages/signed/1.0.0")
            assert status == 200 and bundle["public_key"] == public and len(bundle["signature"]) == 128
            assert bundle["publisher"] == "signer" and len(bundle["sha256"]) == 64

            # Search and discovery.
            hits = json.loads(run("search", "LEAF", cwd=root).stdout)["packages"]
            assert hits == [dict(name="leaf", version="2.0.0", summary="The leaf package", downloads=0)], hits
            names = [hit["name"] for hit in http("GET", "/api/v1/search?q=package")[1]["packages"]]
            assert set(names) == {"leaf", "remote", "signed"}, names

            # Successful bundle downloads update persistent per-version statistics.
            stats = http("GET", "/api/v1/packages/signed/stats")[1]
            assert stats["total_downloads"] == 1 and stats["versions"] == [
                {"version": "1.0.0", "downloads": 1}
            ], stats

            # Clients install verified packages and can insist on signatures.
            consumer = package(root / "consumer", "consumer", "1.0.0", [dict(name="remote", version="1.0.0")])
            run("install", cwd=consumer)
            assert locked(consumer) == dict(leaf="1.2.0", remote="1.0.0")
            assert (consumer / ".folagem/packages/remote-1.0.0/lib/data/binary").read_bytes() == binary
            strict = package(root / "strict", "strict", "1.0.0", [dict(name="remote", version="*")])
            assert "UnsignedPackage" in run("install", cwd=strict, ok=False, FOLAGEM_REQUIRE_SIGNATURES="1").stderr
            trusting = package(root / "trusting", "trusting", "1.0.0", [dict(name="signed", version="*")])
            run("install", cwd=trusting, FOLAGEM_REQUIRE_SIGNATURES="1")

            # Storage tampering is caught by clients and by `verify`.
            assert "ok   signed 1.0.0" in admin("verify").stdout
            record = store / "packages/leaf/2.0.0.json"
            data = json.loads(record.read_text())
            data["files"][0]["content_base64"] = "ZXZpbAo="
            record.write_text(json.dumps(data))
            fresh = package(root / "fresh", "fresh", "1.0.0", [dict(name="leaf", version="2.0.0")])
            assert "PackageChecksumMismatch" in run("install", cwd=fresh, ok=False).stderr
            assert not (fresh / ".folagem/packages/leaf-2.0.0").exists()
            result = admin("verify", ok=False)
            assert "FAIL leaf 2.0.0: PackageChecksumMismatch" in result.stdout, result.stdout
            assert not list((store / "tmp").iterdir()), "staging must be empty"
        finally:
            server.terminate()
            server.wait(timeout=10)
    print("Folagem registry server tests passed")


if __name__ == "__main__":
    main()
