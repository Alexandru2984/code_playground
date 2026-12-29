# Deployment Runbook

Production runs on a single VPS: systemd service `nimplayground`, exposed
through Nginx and Cloudflare at nim.micutu.com. It runs as `svc-nim` from the
root-owned `/opt/nimplayground`, not from a checkout. A restart alone therefore
never publishes a new build.

## Service management

```sh
systemctl status nimplayground
journalctl -u nimplayground -n 100 --no-pager
docker ps -a --filter name=nim_pg_
```

## Configuration

The service reads all configuration from environment variables (set in the
systemd unit or an `EnvironmentFile=`):

| Variable | Default | Meaning |
|---|---|---|
| `PORT` | `8888` | Listen port (binds to 127.0.0.1 only) |
| `SANDBOX_RUNTIME` | `runsc` | Docker runtime for sandbox containers; set empty to use the daemon default (CI does this) |
| `SANDBOX_UID` / `SANDBOX_GID` | `997` / `986` | UID/GID the sandboxed process runs as |
| `SNIPPET_CAPACITY_BYTES` | `268435456` | Total snippet storage; each snippet costs its size plus 4 KiB |

Any `.env` file at the repository root is loaded by systemd via
`EnvironmentFile=`, not by the application itself.

## Snippet storage

Snippets are anonymous, so storage is shared by network: one IPv4 address or one
IPv6 /48 holds at most 1/16 of the capacity (16 MiB). Once three quarters of the
capacity are used, a client gets 1/256 (1 MiB), which leaves room for new
clients until old snippets expire after 30 days. The database stores a keyed
hash of the network; the key is `data/client.key`. If that file is lost, every
client starts with a fresh share and nothing else changes.

## gVisor runtime

The Docker daemon must expose a `runsc` runtime. On Ubuntu hosts with the
`runsc` package installed, `/etc/docker/daemon.json` should keep the normal
default runtime and add only the sandbox runtime:

```json
{
  "ipv6": true,
  "runtimes": {
    "runsc": {
      "path": "/usr/bin/runsc",
      "runtimeArgs": ["--network=none"]
    }
  }
}
```

Reload Docker after editing the daemon config:

```sh
sudo kill -SIGHUP "$(pidof dockerd)"
docker info --format '{{json .Runtimes}}'
docker run --rm --runtime runsc --network none --read-only alpine:latest /bin/true
```

The `runtimeArgs` entry forces gVisor networking off at the runtime layer. The
application also passes Docker `--network none`; both controls should remain in
place for public code execution.

## Runtime images

Pre-pull official runtime images before production tests or deploys. Pulling
during `/run` counts against each language timeout and can make the first user
request fail even when the sandbox itself is healthy:

```sh
docker pull python:3.13-alpine
docker pull node:24-alpine
docker pull ruby:3.4-alpine
docker pull php:8.4-cli-alpine
docker pull perl:5.40-slim
docker pull gcc:14
docker pull rust:1-alpine
docker pull golang:1.25-alpine
docker pull eclipse-temurin:25-jdk-alpine
docker pull nimlang/nim:2.2.4-alpine
```

Build the local helper images:

```sh
docker build -t python-ds -f Dockerfile.python-ds .
docker build -t cpp-drogon -f Dockerfile.cpp-drogon .
docker build -t lua-playground -f Dockerfile.lua .
```

## Nginx

The app owns the `Content-Security-Policy` header: it computes the inline
script hashes from `public/index.html` at startup and issues a fresh style
nonce per request, so the CSP can never drift from the served page. The
proxied vhost must let it through — do **not** hide or re-add
`Content-Security-Policy` in Nginx. The remaining public security headers stay
owned by Nginx, which hides the upstream copies the app sends for direct
localhost smoke tests:

```nginx
proxy_hide_header X-Content-Type-Options;
proxy_hide_header X-Frame-Options;
proxy_hide_header Referrer-Policy;
proxy_hide_header Permissions-Policy;
```

Rate limiting is keyed to `X-Real-IP`, so the proxied location must set
`proxy_set_header X-Real-IP $remote_addr;` combined with Cloudflare
`set_real_ip_from` rules (`/etc/nginx/conf.d/cloudflare-realip.conf`) so that
`$remote_addr` is the real client address. Client-supplied `X-Forwarded-For`
is deliberately ignored by the app.

The HTTP-to-HTTPS redirect server should also set the same public security
headers explicitly. Otherwise it inherits the generic `http {}` defaults from
`/etc/nginx/nginx.conf`, which can produce different policies on port 80 than
on the HTTPS vhost.

## Deploying a new build

Before restarting production, smoke-test the new binary on a temporary port
from a scratch directory (so production `data/` and `sandbox/` stay untouched):

```sh
nimble build -d:release
cp nimplayground /tmp/stage/ && cp -r public /tmp/stage/ && cd /tmp/stage
PORT=8898 SANDBOX_RUNTIME=runsc ./nimplayground
curl -sS http://127.0.0.1:8898/healthz
curl -sS -X POST http://127.0.0.1:8898/run \
  -H 'Content-Type: application/json' \
  --data '{"code":"print(\"hello runsc\")","language":"python"}'
```

Install the tested files, keep the previous binary, restart and check. The
service reads the page and the editor bundle at startup, so a change to
`public/` needs the restart too:

```sh
sudo cp -p /opt/nimplayground/nimplayground /opt/nimplayground/nimplayground.previous
sudo install -o root -g root -m 0755 nimplayground /opt/nimplayground/nimplayground.new
sudo mv /opt/nimplayground/nimplayground.new /opt/nimplayground/nimplayground
sudo install -o root -g root -m 0644 public/index.html public/editor.js /opt/nimplayground/public/
sudo systemctl restart nimplayground
curl -fsS http://127.0.0.1:8888/healthz
```

To roll back, move `nimplayground.previous` back and restart.

## Runtime state

Runtime files are intentionally ignored by Git:

- `data/snippets.db` — the only database the service reads and writes
- `data/client.key` — key for the client hashes in that database
- `sandbox/` — per-run scratch directories
- local build binaries and backup binaries
- local `.env` files
