# registry.fola.dev deployment

`folagem-registry` is a single static binary that stores packages in a plain
directory. Production runs it on loopback behind Caddy, which terminates TLS.

```text
client ──HTTPS──▶ Caddy (registry.fola.dev:443) ──HTTP──▶ folagem-registry (127.0.0.1:8080)
                                                              │
                                                              ▼
                                                 /var/lib/folagem-registry
```

## Host setup (systemd + Caddy)

1. Point the `registry.fola.dev` A/AAAA records at the host and open ports 80/443.
2. Build and install the binary:

   ```sh
   zig build -Doptimize=ReleaseSafe
   sudo install -m 0755 zig-out/bin/folagem-registry /usr/local/bin/
   ```

3. Create the service account, then install the unit and the proxy config:

   ```sh
   sudo useradd --system --home /var/lib/folagem-registry --shell /usr/sbin/nologin folagem-registry
   sudo cp deploy/registry/folagem-registry.service /etc/systemd/system/
   sudo cp deploy/registry/Caddyfile /etc/caddy/Caddyfile
   sudo systemctl daemon-reload
   sudo systemctl enable --now folagem-registry caddy
   curl https://registry.fola.dev/health   # {"status":"ok"}
   ```

## Container

```sh
docker build -f deploy/registry/Dockerfile -t folagem-registry .
docker run -d --name registry -p 127.0.0.1:8080:8080 \
  -v folagem-data:/var/lib/folagem-registry folagem-registry
```

Keep the container on loopback and put Caddy (or another TLS proxy that
buffers request bodies) in front of it.

## Publisher accounts

Accounts are managed on the host; the registry has no sign-up endpoint.

```sh
# The publisher generates a key pair locally and sends only the public key.
folagem keygen
# The operator registers the account. The token is printed once; only its
# SHA-256 is stored in users.json.
sudo -u folagem-registry folagem-registry add-user --root /var/lib/folagem-registry \
  alice --public-key <public_key>
```

Running `add-user` again for an existing name rotates the token (and replaces the
key if `--public-key` is given). Changes take effect on the next request; no
restart is needed. In the container, run `docker exec registry folagem-registry
add-user --root /var/lib/folagem-registry alice`.

## Operations

- **Integrity audit:** `folagem-registry verify --root /var/lib/folagem-registry`
  re-checks every stored version's checksum, signature, and identity and exits
  non-zero on any failure. Run it from a daily timer and after restores.
- **Backups:** the data directory is the whole state. Snapshot it (or `rsync`) —
  published files are written once by atomic rename and never modified.
- **Limits:** bundles are capped at 16 MiB and 10,000 files. Each connection is
  handled concurrently; publishes are serialized by an in-process lock, so run a
  single registry process per data directory.
- **Discovery:** `/` serves a small package search page. `GET /api/v1/search?q=...`
  searches names, summaries, and exact tags, and ranks results by downloads.
- **Statistics:** each successful bundle GET increments a persistent per-version
  counter; `GET /api/v1/packages/<name>/stats` returns version and package totals.
- **Security scan:** publishing rejects source containing the registry's narrow
  process-execution denylist. This is a basic heuristic, not general vulnerability
  analysis; package signatures and `verify` continue to protect integrity.
- **Not yet implemented:** yanking and a comprehensive web UI.
