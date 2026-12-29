# Live Code Playground

[![CI](https://github.com/Alexandru2984/code_playground/actions/workflows/ci.yml/badge.svg)](https://github.com/Alexandru2984/code_playground/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

**Live demo: [nim.micutu.com](https://nim.micutu.com)**

A production-deployed playground that runs untrusted code from strangers on
the public internet — and treats that as the security problem it is. Written
in Nim with [Prologue](https://github.com/planety/prologue); every run happens
in a fresh, throwaway Docker container under the
[gVisor](https://gvisor.dev/) user-space kernel.

- 14 languages, from Python to Rust, including compiled ones
- CodeMirror 6 editor with syntax highlighting (Ctrl+Enter to run)
- shareable snippet links with a 30-day TTL
- execution time and exit code reported per run
- structured JSON logs and live counters on `/healthz`

## Architecture

```
Browser
   │ HTTPS
   ▼
Cloudflare ──► Nginx  (TLS, origin guard, request limits, security headers)
                 │ proxy_pass 127.0.0.1:8888
                 ▼
        Nim / Prologue service
        · per-IP rate limiting on every endpoint
        · CSP computed from the served HTML at startup
          (script hashes + per-request style nonce)
        · SQLite snippet store (capped, purged hourly)
        · structured JSON logging
                 │ one dedicated thread per execution
                 ▼
        docker run --runtime runsc          (fresh container per run)
        · gVisor user-space kernel          · --network none
        · read-only rootfs, source ro       · cap-drop ALL, no-new-privileges
        · memory / CPU / PID / fd limits    · output capped at 64 KB
        · wall-clock timeout                · deterministic cleanup
```

The web process binds to `127.0.0.1` only and is reachable exclusively through
the proxy chain. The systemd unit adds another hardening layer
(`ProtectSystem=strict`, `IPAddressDeny=any` + localhost allow,
`MemoryDenyWriteExecute`, capability bounding set cleared).

Known limitation, by design at this scale: the web process and the Docker
daemon share one host. A stronger split would move execution to a dedicated
runner VM.

## Supported languages

| Interpreted | Compiled | Pre-baked images |
|---|---|---|
| Python 3.13 | C / C++ (GCC 14) | Python DS (NumPy, pandas, matplotlib) |
| JavaScript (Node 24) | Rust | C++ Drogon framework |
| Ruby 3.4 | Go 1.25 | |
| PHP 8.4 | Java 25 | |
| Lua 5.4, Perl 5.40 | Nim 2.2 | |

## API

```sh
curl -X POST https://nim.micutu.com/run \
  -H 'Content-Type: application/json' \
  --data '{"code":"print(\"hi\")","language":"python"}'
# {"output":"hi\n","exitCode":0,"durationMs":842}
```

| Endpoint | Description |
|---|---|
| `POST /run` | Execute `{code, language}`, returns `{output, exitCode, durationMs}` |
| `POST /snippet` | Save a snippet, returns `{id}` (30-day TTL) |
| `GET /snippet/{id}` | Fetch a saved snippet |
| `GET /healthz` | Sandbox readiness, limits, active/total run counters |

All endpoints are rate limited per client IP; code and output are capped at
64 KB.

## Development

```sh
nimble build -d:release          # server binary
nim c -d:release tests/test_api.nim
```

The test suite runs against a live listener and asserts actual security
properties — outbound network blocked, root filesystem read-only, gVisor
runtime active (via `docker inspect`), containers cleaned up:

```sh
PORT=8890 ./nimplayground &
BASE_URL=http://127.0.0.1:8890 ./tests/test_api
```

`BASE_URL` has no default, because the tests run code and store snippets. Do not
point it at a live server.

`TEST_FAST=1` skips the tests that need gVisor or multi-hundred-MB images, and
`TEST_GVISOR=1` brings the gVisor tests back. CI runs the fast suite on every
push, first on gVisor and then on plain runc.

The editor bundle (`public/editor.js`) is built from `frontend/` — no Node
required on the host:

```sh
docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$PWD":/repo -w /repo/frontend node:24-alpine \
  sh -c "npm install && npm run build"
```

## Observability

The service emits one JSON object per line to stdout (captured by journald):

```sh
journalctl -u nimplayground -o cat | jq 'select(.event == "run")'
```

Events: `startup`, `run` (language, duration, exit code, output size),
`snippet_saved`, `snippets_purged`, `rate_limited`.

## Deployment

Operational details — systemd, gVisor daemon config, Nginx header contract,
image pre-pulling, smoke-test procedure — live in
[docs/DEPLOY.md](docs/DEPLOY.md).

## License

[MIT](LICENSE)

## Isolated production deployment

Provision `svc-nim` as a non-login system user without Docker membership. Install the built binary and public assets as root-owned files under `/opt/nimplayground`. Keep `data/` private to svc-nim and `runner-state/` root-controlled mode 0700. Install the three systemd units under `deploy/`, pre-provision all language images from the existing recipes, and enable the runner socket before starting the HTTP service. Only the socket-activated runner can use Docker; it validates the fixed language/code request, resolves each allowlisted local image to its ID and uses gVisor. On upgrades retain the previous binary and stop the HTTP service before migrating SQLite state.
