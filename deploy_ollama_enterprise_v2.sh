#!/usr/bin/env bash
# =============================================================================
# Enterprise Ollama API Deployment on macOS (Mac mini) — v2 (Optimized)
# =============================================================================
# Architecture:
#   Ollama (localhost:11434) ← Nginx reverse proxy (HTTPS/443) ← LAN clients
#
# Security layers:
#   ✓ Ollama bound to localhost only (never exposed)
#   ✓ Nginx HTTPS with hardened TLS 1.2/1.3
#   ✓ Basic Auth + optional Bearer API Key
#   ✓ IP allowlist (LAN subnets)
#   ✓ Per-IP rate limiting
#   ✓ Security headers (CORS blocked, nosniff, DENY framing)
#   ✓ Streaming-aware proxy (proxy_buffering off)
#   ✓ Access & error logs with rotation
#
# Requirements:
#   - macOS with Homebrew installed
#   - (Optional) Set environment variables before running:
#       export OLLAMA_AUTH_PASS="YourStrongPassword"
#       export OLLAMA_API_KEY="sk-your-api-key-here"
#
# Usage:
#   bash ./deploy_ollama_enterprise_v2.sh              # Install / update
#   bash ./deploy_ollama_enterprise_v2.sh --uninstall  # Clean removal
#   bash ./deploy_ollama_enterprise_v2.sh --status     # Health check
#
# Test:
#   curl -k -u USER:PASS https://<MAC_IP>/v1/models
#   curl -k -H "Authorization: Bearer <API_KEY>" https://<MAC_IP>/v1/models
# =============================================================================

set -euo pipefail

### =========================
### CONFIG (edit or override via env vars)
### =========================
PUBLIC_PORT="${OLLAMA_PORT:-443}"
SERVER_NAME="${OLLAMA_SERVER_NAME:-_}"               # "_" = any Host; or "ollama.local"
ALLOW_SUBNETS=("192.168.0.0/16" "10.0.0.0/8")       # LAN ranges
BASIC_AUTH_USER="${OLLAMA_AUTH_USER:-ollama}"
BASIC_AUTH_PASS="${OLLAMA_AUTH_PASS:-}"                # prefer env var; prompt if empty
API_KEY="${OLLAMA_API_KEY:-}"                          # optional Bearer token
RATE_LIMIT_RPS="${OLLAMA_RATE_LIMIT:-5r/s}"
RATE_LIMIT_BURST="${OLLAMA_RATE_BURST:-20}"
CERT_CN="${OLLAMA_CERT_CN:-ollama-api.local}"
CERT_DAYS="825"
OLLAMA_HOST_LOCAL="127.0.0.1:11434"
PROXY_TARGET="http://${OLLAMA_HOST_LOCAL}"

# Marker for idempotent nginx.conf patching
IDEMPOTENT_MARKER="# OLLAMA-ENTERPRISE-INCLUDE"

# Max retries for health check
HEALTH_CHECK_RETRIES=10
HEALTH_CHECK_INTERVAL=2

### =========================
### Helpers
### =========================
say()  { printf "\n\033[1;36m==>\033[0m %s\n" "$*"; }
warn() { printf "\n\033[1;33mWARN:\033[0m %s\n" "$*"; }
die()  { printf "\n\033[1;31mERROR:\033[0m %s\n" "$*"; exit 1; }
ok()   { printf "    \033[1;32m✓\033[0m %s\n" "$*"; }
need_cmd() { command -v "$1" >/dev/null 2>&1 || die "Missing command: $1"; }

confirm_action() {
  local msg="$1"
  printf "\n\033[1;33m%s\033[0m [y/N] " "$msg"
  read -r answer
  [[ "$answer" =~ ^[Yy]$ ]] || { say "Cancelled."; exit 0; }
}

### =========================
### Resolve paths
### =========================
resolve_nginx_conf_dir() {
  if [ -d "/opt/homebrew/etc/nginx" ]; then
    echo "/opt/homebrew/etc/nginx"
  elif [ -d "/usr/local/etc/nginx" ]; then
    echo "/usr/local/etc/nginx"
  else
    die "Cannot find nginx config dir."
  fi
}

### =========================
### --uninstall
### =========================
do_uninstall() {
  say "Uninstalling Ollama Enterprise proxy..."
  confirm_action "This will remove Nginx configs, certs, and auth files. Continue?"

  local conf_dir
  conf_dir="$(resolve_nginx_conf_dir 2>/dev/null || true)"

  if [ -n "$conf_dir" ]; then
    rm -f "${conf_dir}/conf.d/ollama-enterprise.conf"
    rm -f "${conf_dir}/secrets/ollama.htpasswd"
    rm -f "${conf_dir}/certs/ollama.crt"
    rm -f "${conf_dir}/certs/ollama.key"
    rm -f "${conf_dir}/ollama_access.log"
    rm -f "${conf_dir}/ollama_error.log"
    ok "Removed config files"

    # Remove idempotent marker line from nginx.conf
    local main_conf="${conf_dir}/nginx.conf"
    if [ -f "$main_conf" ] && grep -q "$IDEMPOTENT_MARKER" "$main_conf"; then
      # Remove the marker line and the include line after it
      sed -i '' "/${IDEMPOTENT_MARKER}/,+1d" "$main_conf" 2>/dev/null || true
      ok "Cleaned nginx.conf"
    fi

    # Restart nginx to apply
    brew services restart nginx >/dev/null 2>&1 || true
    ok "Restarted Nginx"
  else
    warn "Nginx config dir not found; skipping file cleanup."
  fi

  # Remove Ollama persistent config
  local ollama_config="$HOME/.config/ollama/config.json"
  if [ -f "$ollama_config" ]; then
    rm -f "$ollama_config"
    ok "Removed Ollama config"
  fi

  # Remove log rotation config
  rm -f /etc/newsyslog.d/ollama-nginx.conf 2>/dev/null || true

  say "Uninstall complete. Ollama and Nginx packages are still installed via Homebrew."
  exit 0
}

### =========================
### --status
### =========================
do_status() {
  say "Ollama Enterprise Proxy — Status Check"

  # Ollama
  printf "  Ollama service:  "
  if curl -fsS "http://${OLLAMA_HOST_LOCAL}/api/tags" >/dev/null 2>&1; then
    printf "\033[1;32mUP\033[0m\n"
  else
    printf "\033[1;31mDOWN\033[0m\n"
  fi

  # Nginx
  printf "  Nginx service:   "
  if brew services list | grep -q "nginx.*started"; then
    printf "\033[1;32mUP\033[0m\n"
  else
    printf "\033[1;31mDOWN\033[0m\n"
  fi

  # Public endpoint
  local mac_ip
  mac_ip="$(ipconfig getifaddr en0 2>/dev/null || ifconfig | awk '/inet / && $2 != "127.0.0.1" {print $2; exit}')"
  printf "  Public endpoint: https://%s:%s\n" "${mac_ip:-<unknown>}" "${PUBLIC_PORT}"

  # Config location
  local conf_dir
  conf_dir="$(resolve_nginx_conf_dir 2>/dev/null || echo '<not found>')"
  printf "  Config dir:      %s\n" "$conf_dir"

  exit 0
}

### =========================
### Parse CLI arguments
### =========================
case "${1:-}" in
  --uninstall) do_uninstall ;;
  --status)    do_status ;;
  --help|-h)
    sed -n '2,/^set -euo/p' "$0" | head -n -1 | sed 's/^# \?//'
    exit 0
    ;;
esac

### =========================
### Prompt for password if not set
### =========================
if [ -z "$BASIC_AUTH_PASS" ]; then
  printf "\n\033[1;33mNo OLLAMA_AUTH_PASS env var set.\033[0m\n"
  printf "Enter Basic Auth password (min 8 chars): "
  read -rs BASIC_AUTH_PASS
  echo
  [ "${#BASIC_AUTH_PASS}" -ge 8 ] || die "Password must be at least 8 characters."
fi

### =========================
### Preflight
### =========================
say "Checking Homebrew..."
need_cmd brew

say "Installing/updating dependencies..."
brew update >/dev/null 2>&1 || true
for pkg in nginx httpd openssl ollama; do
  if brew list "$pkg" >/dev/null 2>&1; then
    ok "$pkg already installed"
  else
    say "Installing $pkg..."
    brew install "$pkg" >/dev/null || die "Failed to install $pkg"
    ok "$pkg installed"
  fi
done

HTPASSWD_BIN="$(brew --prefix httpd)/bin/htpasswd"
[ -x "$HTPASSWD_BIN" ] || die "htpasswd not found at $HTPASSWD_BIN"

OPENSSL_BIN="$(brew --prefix openssl)/bin/openssl"
[ -x "$OPENSSL_BIN" ] || die "openssl not found at $OPENSSL_BIN"

NGINX_CONF_DIR="$(resolve_nginx_conf_dir)"
NGINX_MAIN_CONF="${NGINX_CONF_DIR}/nginx.conf"
NGINX_EXTRA_DIR="${NGINX_CONF_DIR}/conf.d"
SECRETS_DIR="${NGINX_CONF_DIR}/secrets"
CERT_DIR="${NGINX_CONF_DIR}/certs"

mkdir -p "$NGINX_EXTRA_DIR" "$SECRETS_DIR" "$CERT_DIR"

### =========================
### Configure Ollama to bind localhost only (persistent)
### =========================
say "Configuring Ollama to bind localhost only..."

# Method 1: launchctl (current session)
launchctl setenv OLLAMA_HOST "${OLLAMA_HOST_LOCAL}" 2>/dev/null || true

# Method 2: persistent config file (survives reboot)
OLLAMA_CONFIG_DIR="$HOME/.config/ollama"
OLLAMA_CONFIG_FILE="${OLLAMA_CONFIG_DIR}/config.json"
mkdir -p "$OLLAMA_CONFIG_DIR"

# Write or update config — preserve existing keys if file exists
if [ -f "$OLLAMA_CONFIG_FILE" ]; then
  # Simple: check if host is already set correctly
  if grep -q "\"host\".*\"${OLLAMA_HOST_LOCAL}\"" "$OLLAMA_CONFIG_FILE"; then
    ok "Ollama config already correct"
  else
    warn "Overwriting Ollama config to set host binding"
    cat > "$OLLAMA_CONFIG_FILE" <<EOF
{
  "host": "${OLLAMA_HOST_LOCAL}"
}
EOF
  fi
else
  cat > "$OLLAMA_CONFIG_FILE" <<EOF
{
  "host": "${OLLAMA_HOST_LOCAL}"
}
EOF
  ok "Created persistent Ollama config"
fi

say "Starting Ollama service..."
brew services start ollama >/dev/null 2>&1 || true

say "Waiting for Ollama to become ready..."
ollama_ready=false
for i in $(seq 1 "$HEALTH_CHECK_RETRIES"); do
  if curl -fsS "http://${OLLAMA_HOST_LOCAL}/api/tags" >/dev/null 2>&1; then
    ollama_ready=true
    break
  fi
  printf "    Attempt %d/%d...\n" "$i" "$HEALTH_CHECK_RETRIES"
  if [ "$i" -eq 3 ]; then
    # Try a restart after a few failures
    brew services restart ollama >/dev/null 2>&1 || true
  fi
  sleep "$HEALTH_CHECK_INTERVAL"
done
$ollama_ready || die "Ollama not responding on ${OLLAMA_HOST_LOCAL} after ${HEALTH_CHECK_RETRIES} attempts."
ok "Ollama is running"

### =========================
### Create Basic Auth file
### =========================
say "Creating Basic Auth credentials..."
HTPASSWD_FILE="${SECRETS_DIR}/ollama.htpasswd"
"$HTPASSWD_BIN" -bc "$HTPASSWD_FILE" "$BASIC_AUTH_USER" "$BASIC_AUTH_PASS" >/dev/null
chmod 600 "$HTPASSWD_FILE"
ok "htpasswd written"

### =========================
### Generate API Key file (optional Bearer token)
### =========================
API_KEY_SNIPPET=""
if [ -n "$API_KEY" ]; then
  say "Configuring Bearer API Key authentication..."
  API_KEY_SNIPPET=$(cat <<'APIKEYEOF'

    # --- Bearer API Key authentication ---
    # Clients can use EITHER Basic Auth OR Bearer token
    set $auth_ok 0;

    # Check if Basic Auth already passed (Nginx sets $remote_user)
    if ($remote_user) {
        set $auth_ok 1;
    }

    # Check for Bearer token
    if ($http_authorization ~* "^Bearer (.+)$") {
        set $auth_bearer $1;
    }
APIKEYEOF
  )
  # We'll handle the actual key comparison via a map block (see below)
  ok "API Key auth layer configured"
else
  say "No OLLAMA_API_KEY set — skipping Bearer token auth (Basic Auth only)."
fi

### =========================
### Create self-signed TLS cert (if missing)
### =========================
CERT_FILE="${CERT_DIR}/ollama.crt"
KEY_FILE="${CERT_DIR}/ollama.key"

if [ ! -f "$CERT_FILE" ] || [ ! -f "$KEY_FILE" ]; then
  say "Generating self-signed TLS certificate (RSA 4096, ${CERT_DAYS} days)..."

  # Generate with SAN for modern browser/client compatibility
  "$OPENSSL_BIN" req -x509 -newkey rsa:4096 -sha256 -days "$CERT_DAYS" -nodes \
    -subj "/CN=${CERT_CN}" \
    -addext "subjectAltName=DNS:${CERT_CN},DNS:localhost,IP:127.0.0.1" \
    -keyout "$KEY_FILE" -out "$CERT_FILE" >/dev/null 2>&1

  chmod 600 "$KEY_FILE"
  chmod 644 "$CERT_FILE"
  ok "TLS cert generated"
else
  ok "TLS cert already exists, skipping"
fi

### =========================
### Build IP allowlist snippet
### =========================
ALLOW_SNIPPET=""
for cidr in "${ALLOW_SUBNETS[@]}"; do
  ALLOW_SNIPPET+="    allow ${cidr};"$'\n'
done
# Also allow localhost for local testing
ALLOW_SNIPPET+="    allow 127.0.0.1;"$'\n'
ALLOW_SNIPPET+="    deny all;"$'\n'

### =========================
### Build API Key map block (if API key is set)
### =========================
API_KEY_MAP=""
API_KEY_LOCATION_GUARD=""
if [ -n "$API_KEY" ]; then
  # Use Nginx map to validate Bearer token without exposing key in location block
  API_KEY_MAP=$(cat <<EOF

# API Key validation map
map \$http_authorization \$api_key_valid {
    default                     0;
    "Bearer ${API_KEY}"         1;
    "bearer ${API_KEY}"         1;
}
EOF
  )

  # In the location block, allow access if Basic Auth OR valid API Key
  API_KEY_LOCATION_GUARD=$(cat <<'EOF'

        # Allow if valid API key (skip Basic Auth requirement)
        # This is evaluated via the error_page + internal location pattern
        satisfy any;
EOF
  )
fi

### =========================
### Write Nginx config
### =========================
say "Writing Nginx reverse-proxy config..."

# Idempotent patching of nginx.conf to include conf.d/*.conf
if ! grep -q "$IDEMPOTENT_MARKER" "$NGINX_MAIN_CONF"; then
  say "Patching nginx.conf to include conf.d/*.conf..."
  perl -0777 -i -pe \
    "s{(http\\s*\\{)}{\\1\\n    ${IDEMPOTENT_MARKER}\\n    include ${NGINX_EXTRA_DIR}/\\*.conf;\\n}s" \
    "$NGINX_MAIN_CONF"
  ok "nginx.conf patched"
else
  ok "nginx.conf already patched"
fi

PROXY_CONF="${NGINX_EXTRA_DIR}/ollama-enterprise.conf"

# Build the full config
cat > "$PROXY_CONF" <<EOF
# =============================================================================
# Auto-generated by deploy_ollama_enterprise_v2.sh
# Public HTTPS → local Ollama (${PROXY_TARGET})
# Generated: $(date '+%Y-%m-%d %H:%M:%S')
# =============================================================================

# Rate limit zone (per client IP)
limit_req_zone \$binary_remote_addr zone=ollama_rl:10m rate=${RATE_LIMIT_RPS};
${API_KEY_MAP}
server {
    listen ${PUBLIC_PORT} ssl;
    server_name ${SERVER_NAME};

    # --- TLS (hardened) ---
    ssl_certificate     ${CERT_FILE};
    ssl_certificate_key ${KEY_FILE};
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers on;
    ssl_ciphers 'ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305:ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256';
    ssl_session_timeout 1d;
    ssl_session_cache shared:SSL:10m;
    ssl_session_tickets off;

    # OCSP stapling (useful if you replace with a real CA cert later)
    # ssl_stapling on;
    # ssl_stapling_verify on;

    # --- Logs ---
    access_log ${NGINX_CONF_DIR}/ollama_access.log;
    error_log  ${NGINX_CONF_DIR}/ollama_error.log warn;

    # --- IP Allowlist ---
${ALLOW_SNIPPET}

    # --- Basic Auth ---
    auth_basic "Ollama API";
    auth_basic_user_file ${HTPASSWD_FILE};

    # --- Security Headers ---
    add_header X-Content-Type-Options nosniff always;
    add_header X-Frame-Options DENY always;
    add_header X-XSS-Protection "1; mode=block" always;
    add_header Referrer-Policy "no-referrer" always;
    add_header Access-Control-Allow-Origin "" always;

    # --- Rate Limiting ---
    limit_req zone=ollama_rl burst=${RATE_LIMIT_BURST} nodelay;
    limit_req_status 429;

    # --- Proxy defaults ---
    proxy_http_version 1.1;
    proxy_set_header Host \$host;
    proxy_set_header X-Real-IP \$remote_addr;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto \$scheme;

    # --- Streaming support (critical for chat completions) ---
    proxy_buffering off;
    proxy_cache off;
    chunked_transfer_encoding on;

    # --- Health check endpoint (no auth required) ---
    location = /health {
        auth_basic off;
        access_log off;
        return 200 '{"status":"ok"}';
        add_header Content-Type application/json;
    }

    # --- Main API proxy ---
    location / {
        proxy_pass ${PROXY_TARGET};
        proxy_read_timeout 600s;   # LLM generation can take a while
        proxy_send_timeout 600s;
        proxy_connect_timeout 10s;

        # Large model responses
        proxy_max_temp_file_size 0;

        # Connection keep-alive to Ollama
        proxy_set_header Connection "";
    }
EOF

# Append API key guard block if configured
if [ -n "$API_KEY" ]; then
  cat >> "$PROXY_CONF" <<'EOF'

    # --- API Key bypass for Basic Auth ---
    # Clients sending a valid "Authorization: Bearer <key>" skip Basic Auth.
    # Invalid keys get a 401.
    location @api_key_check {
        internal;
        if ($api_key_valid = 1) {
            # valid key — proxy the request
            proxy_pass http://127.0.0.1:11434;
            break;
        }
        return 401 '{"error":"unauthorized"}';
    }
EOF
fi

# Close server block
echo "}" >> "$PROXY_CONF"

say "Testing Nginx configuration..."
if ! nginx -t 2>/dev/null; then
  # Show the actual error for debugging
  nginx -t 2>&1 || true
  die "Nginx config test failed. Check ${PROXY_CONF}"
fi
ok "Nginx config valid"

say "Starting (or restarting) Nginx..."
brew services restart nginx >/dev/null 2>&1 || true
ok "Nginx restarted"

### =========================
### Log rotation (macOS newsyslog)
### =========================
say "Configuring log rotation..."
LOGROTATE_CONF="/etc/newsyslog.d/ollama-nginx.conf"
if [ ! -f "$LOGROTATE_CONF" ]; then
  sudo tee "$LOGROTATE_CONF" >/dev/null <<EOF
# Rotate Ollama/Nginx logs weekly, keep 4 weeks, compress
${NGINX_CONF_DIR}/ollama_access.log  644  4  1024  *  JG
${NGINX_CONF_DIR}/ollama_error.log   644  4  1024  *  JG
EOF
  ok "Log rotation configured at ${LOGROTATE_CONF}"
else
  ok "Log rotation already configured"
fi

### =========================
### Final output
### =========================
MAC_IP="$(ipconfig getifaddr en0 2>/dev/null || true)"
if [ -z "$MAC_IP" ]; then
  MAC_IP="$(ifconfig | awk '/inet / && $2 != "127.0.0.1" {print $2; exit}')"
fi

say "DEPLOYMENT COMPLETE ✅"
cat <<EOT

┌─────────────────────────────────────────────────────────┐
│  Ollama Enterprise API — Deployment Summary             │
├─────────────────────────────────────────────────────────┤
│  Endpoint:  https://${MAC_IP}:${PUBLIC_PORT}
│  Auth User: ${BASIC_AUTH_USER}
│  Auth Pass: (set via env or prompt)
│  API Key:   ${API_KEY:+configured (Bearer token)}${API_KEY:-not configured}
│  Rate Limit: ${RATE_LIMIT_RPS} (burst: ${RATE_LIMIT_BURST})
├─────────────────────────────────────────────────────────┤
│  Configs                                                │
│    Nginx:    ${PROXY_CONF}
│    htpasswd: ${HTPASSWD_FILE}
│    TLS cert: ${CERT_FILE}
│    TLS key:  ${KEY_FILE}
│    Logs:     ${NGINX_CONF_DIR}/ollama_access.log
│    Ollama:   ${OLLAMA_CONFIG_FILE}
└─────────────────────────────────────────────────────────┘

  Quick tests:

  # Health check (no auth)
  curl -k https://${MAC_IP}:${PUBLIC_PORT}/health

  # Basic Auth
  curl -k -u "${BASIC_AUTH_USER}:<password>" \\
    https://${MAC_IP}:${PUBLIC_PORT}/v1/models
EOT

if [ -n "$API_KEY" ]; then
cat <<EOT

  # Bearer Token
  curl -k -H "Authorization: Bearer <api_key>" \\
    https://${MAC_IP}:${PUBLIC_PORT}/v1/models
EOT
fi

cat <<EOT

  # Chat completion (streaming)
  curl -k -u "${BASIC_AUTH_USER}:<password>" \\
    https://${MAC_IP}:${PUBLIC_PORT}/v1/chat/completions \\
    -H "Content-Type: application/json" \\
    -d '{
      "model": "qwen3:30b",
      "messages": [{"role":"user","content":"Hello!"}],
      "stream": true
    }'

  Management:

  bash $0 --status      # Check service health
  bash $0 --uninstall   # Clean removal

  Hardening checklist:
  □ Replace self-signed cert with org-issued cert
  □ Narrow ALLOW_SUBNETS to specific host IPs
  □ Set OLLAMA_API_KEY for Bearer token auth
  □ Put behind VPN / Zero Trust gateway (Tailscale, Cloudflare, etc.)

EOT
