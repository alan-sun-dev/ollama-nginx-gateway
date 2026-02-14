# ollama-nginx-gateway

> **One-script deployment to secure your local Ollama instance behind an enterprise-grade Nginx HTTPS reverse proxy on macOS.**

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Platform](https://img.shields.io/badge/platform-macOS-lightgrey.svg)]()
[![Shell](https://img.shields.io/badge/shell-bash-green.svg)]()

---

## Why?

Ollama is great for running LLMs locally, but by default it listens on all interfaces with **zero authentication**. If you're exposing it to your LAN — or connecting tools like [OpenClaw](https://www.openclaw.com/), [Open WebUI](https://github.com/open-webui/open-webui), or any OpenAI-compatible client — you need a security layer in front of it.

**ollama-nginx-gateway** turns a single `bash` command into a hardened API gateway:

```
┌──────────────┐      HTTPS/443      ┌────────────────┐     localhost     ┌─────────┐
│  LAN Client  │ ──────────────────► │  Nginx Gateway │ ───────────────► │ Ollama  │
│  (OpenClaw,  │   IP allowlist      │  • TLS 1.2/1.3 │   proxy_pass     │ :11434  │
│   curl, etc) │   Basic Auth /      │  • Rate limit   │                  │ (bound  │
│              │   Bearer Token      │  • Streaming    │                  │  to lo) │
└──────────────┘                     └────────────────┘                  └─────────┘
```

## Features

| Layer | What it does |
|-------|-------------|
| **TLS** | Self-signed cert (RSA 4096 + SAN) out of the box; hardened cipher suites, TLS 1.2/1.3 only, session tickets off |
| **Authentication** | Basic Auth via htpasswd **+** optional Bearer API Key — clients can use either |
| **IP Allowlist** | Only configured LAN subnets can reach the proxy; everything else is denied |
| **Rate Limiting** | Per-IP request rate with configurable burst (default 5r/s, burst 20) |
| **Streaming** | `proxy_buffering off` — chat completions stream token-by-token, no buffering lag |
| **Localhost binding** | Ollama is locked to `127.0.0.1:11434` (persistent across reboots via config file) |
| **Security headers** | `X-Content-Type-Options`, `X-Frame-Options`, `X-XSS-Protection`, `Referrer-Policy`, CORS blocked |
| **Health endpoint** | `/health` returns `200 OK` with no auth — ideal for monitoring and load balancers |
| **Log rotation** | macOS `newsyslog` configured automatically |
| **Lifecycle** | `--status`, `--uninstall`, `--help` built in |

## Quick Start

### Prerequisites

- macOS (Apple Silicon or Intel)
- [Homebrew](https://brew.sh/) installed

### Install & Deploy

```bash
# Option A: Set credentials via environment variables (recommended)
export OLLAMA_AUTH_PASS="YourStrongPassword"
export OLLAMA_API_KEY="sk-your-secret-key"    # optional
bash deploy_ollama_enterprise_v2.sh

# Option B: Run interactively (will prompt for password)
bash deploy_ollama_enterprise_v2.sh
```

That's it. The script will:

1. Install dependencies via Homebrew (nginx, httpd, openssl, ollama)
2. Lock Ollama to localhost
3. Generate a self-signed TLS certificate
4. Create htpasswd credentials
5. Write a hardened Nginx reverse-proxy config
6. Configure log rotation
7. Start both services

### Verify

```bash
# Health check (no auth)
curl -k https://<YOUR_MAC_IP>/health

# Basic Auth
curl -k -u ollama:YourStrongPassword https://<YOUR_MAC_IP>/v1/models

# Bearer Token (if configured)
curl -k -H "Authorization: Bearer sk-your-secret-key" https://<YOUR_MAC_IP>/v1/models

# Chat completion (streaming)
curl -k -u ollama:YourStrongPassword https://<YOUR_MAC_IP>/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d '{
    "model": "qwen3:30b",
    "messages": [{"role":"user","content":"Hello!"}],
    "stream": true
  }'
```

## Configuration

All settings can be customized via **environment variables** or by editing the `CONFIG` section at the top of the script:

| Environment Variable | Default | Description |
|---------------------|---------|-------------|
| `OLLAMA_PORT` | `443` | Public HTTPS port |
| `OLLAMA_SERVER_NAME` | `_` (any host) | Nginx `server_name` |
| `OLLAMA_AUTH_USER` | `ollama` | Basic Auth username |
| `OLLAMA_AUTH_PASS` | *(prompt)* | Basic Auth password (min 8 chars) |
| `OLLAMA_API_KEY` | *(none)* | Optional Bearer token for API key auth |
| `OLLAMA_RATE_LIMIT` | `5r/s` | Per-IP request rate |
| `OLLAMA_RATE_BURST` | `20` | Rate limit burst queue |
| `OLLAMA_CERT_CN` | `ollama-api.local` | Certificate Common Name |

IP allowlists are configured in the `ALLOW_SUBNETS` array inside the script.

## Management Commands

```bash
# Check service health
bash deploy_ollama_enterprise_v2.sh --status

# Clean removal (configs, certs, auth files)
bash deploy_ollama_enterprise_v2.sh --uninstall

# Show help
bash deploy_ollama_enterprise_v2.sh --help
```

## File Locations

After deployment, configs are located at:

```
/opt/homebrew/etc/nginx/
├── conf.d/
│   └── ollama-enterprise.conf    # Nginx reverse proxy config
├── secrets/
│   └── ollama.htpasswd           # Basic Auth credentials
├── certs/
│   ├── ollama.crt                # TLS certificate
│   └── ollama.key                # TLS private key
├── ollama_access.log             # Access log
└── ollama_error.log              # Error log

~/.config/ollama/
└── config.json                   # Ollama localhost binding (persistent)
```

## Using with OpenAI-Compatible Clients

Since Ollama natively exposes OpenAI-compatible endpoints, any client that supports the OpenAI API format will work through this gateway:

**Base URL:** `https://<YOUR_MAC_IP>/v1`

| Client | Configuration |
|--------|--------------|
| **OpenClaw / Muse** | Set Ollama endpoint to `https://<IP>/v1` with Basic Auth or API key |
| **Open WebUI** | Set `OLLAMA_BASE_URL=https://<IP>` in the environment |
| **LiteLLM** | Use `ollama/model-name` with `api_base=https://<IP>` |
| **curl / httpie** | Pass `-u user:pass` or `-H "Authorization: Bearer <key>"` |

## Production Hardening Checklist

Once deployed, consider these additional steps:

- [ ] Replace the self-signed cert with an org-issued or Let's Encrypt certificate
- [ ] Narrow `ALLOW_SUBNETS` to specific host IPs (e.g., just your OpenClaw server)
- [ ] Set `OLLAMA_API_KEY` for Bearer token authentication
- [ ] Place behind a VPN or Zero Trust gateway (Tailscale, Cloudflare Tunnel, etc.)
- [ ] Enable OCSP stapling after switching to a CA-signed cert
- [ ] Set up external log shipping (Loki, Datadog, etc.)

## License

[MIT](LICENSE) — use it however you like.

## Contributing

Issues and PRs welcome. If you adapt this for Linux or add new features (e.g., mTLS, OAuth2 proxy), open a PR!
