#!/data/data/com.termux/files/usr/bin/sh
# Install or update the Hermes personal-assistant setup on Termux (Android).
#
#   ./install.sh            install (idempotent)
#   ./install.sh --update   update Hermes package and this setup
#
# What it does:
#   1. Adds the official signed Hermes Termux APT repository (canary channel;
#      the stable channel may not be published) and installs hermes-agent.
#   2. Creates an isolated trial home at ~/hermes-trial/home configured for
#      the OpenCode Go provider, the herdr MCP server, and the
#      freebuff-herdr skill. The API key is copied from an existing opencode
#      auth file when present, otherwise you are asked to paste it once; it
#      is stored only in the trial home's .env with mode 600.
#   3. Creates the synchronized memory repository: bare remote at
#      ~/git/hermes-memory.git (this phone is the always-running canonical
#      host), working copy at ~/hermes-memory, post-receive subscriber
#      notification hook, and memory symlinks into the Hermes home.
#   4. Installs automatic synchronization: a termux-services service that
#      pulls on start and syncs every minute, plus a Termux:Boot script.
#   5. Installs a `hermes-trial` command that uses the trial home.
set -eu

MODE="${1:-install}"
SETUP_DIR="$(cd "$(dirname "$0")" && pwd)"
TRIAL="$HOME/hermes-trial"
HERMES_HOME_DIR="$TRIAL/home"
MEMORY_REPO="$HOME/hermes-memory"
BARE_REPO="$HOME/git/hermes-memory.git"
CHANNEL="${HERMES_TERMUX_CHANNEL:-canary}"
SUITE="hermes-$CHANNEL"
FINGERPRINT="C572 B5FD D1A2 9CCF A9A9 12B6 840B 0848 E139 156D"

log() { printf '==> %s\n' "$*"; }

if [ -z "${PREFIX:-}" ] || [ ! -d "$PREFIX" ]; then
    echo "This installer is for Termux on Android (no \$PREFIX found)." >&2
    echo "On NixOS, use the flake in this repository instead." >&2
    exit 1
fi

# --- 1. Hermes package -------------------------------------------------------
if ! command -v hermes >/dev/null 2>&1 || [ "$MODE" = "--update" ]; then
    log "Installing Hermes from the official Termux APT repository ($CHANNEL)"
    command -v curl >/dev/null 2>&1 || pkg install -y curl
    command -v gpg >/dev/null 2>&1 || pkg install -y gnupg
    mkdir -p "$PREFIX/etc/apt/keyrings" "$PREFIX/etc/apt/sources.list.d"
    curl -fsSL "https://hermes-assets.nousresearch.com/releases/termux/$CHANNEL/key.asc" \
        -o "$PREFIX/etc/apt/keyrings/hermes-agent.asc"
    actual="$(gpg --show-keys --with-fingerprint \
        "$PREFIX/etc/apt/keyrings/hermes-agent.asc" 2>/dev/null \
        | grep -oE '([0-9A-F]{4} ){9}[0-9A-F]{4}' | head -1)"
    if [ "$actual" != "$FINGERPRINT" ]; then
        echo "Repository key fingerprint mismatch: $actual" >&2
        exit 1
    fi
    printf '%s\n' "deb [signed-by=$PREFIX/etc/apt/keyrings/hermes-agent.asc] https://hermes-assets.nousresearch.com/releases/termux/$CHANNEL $SUITE main" \
        > "$PREFIX/etc/apt/sources.list.d/hermes-agent.list"
    apt-get update -o Dir::Etc::sourcelist="sources.list.d/hermes-agent.list" \
        -o Dir::Etc::sourceparts="-" >/dev/null
    if [ "$MODE" = "--update" ]; then
        DEBIAN_FRONTEND=noninteractive apt-get install -y --only-upgrade hermes-agent
    else
        DEBIAN_FRONTEND=noninteractive apt-get install -y hermes-agent
    fi
fi
hermes --version | head -1

# --- 2. Trial home, provider, MCP server, skill ------------------------------
log "Configuring trial home at $HERMES_HOME_DIR"
mkdir -p "$HERMES_HOME_DIR/skills/freebuff-herdr" "$TRIAL/herdr-mcp" \
         "$HERMES_HOME_DIR/memories"
cp -f "$SETUP_DIR/herdr-mcp/herdr_mcp_server.py" "$TRIAL/herdr-mcp/"
cp -f "$SETUP_DIR/skills/freebuff-herdr/SKILL.md" \
      "$HERMES_HOME_DIR/skills/freebuff-herdr/"

# HERDR_BIN must be the real binary, not the npm shim whose
# #!/usr/bin/env sh shebang fails under direct exec on Android.
HERDR_BIN="$HOME/bin/herdr"
[ -x "$HERDR_BIN" ] || HERDR_BIN="$(command -v herdr || echo herdr)"

if [ ! -f "$HERMES_HOME_DIR/config.yaml" ]; then
    cat > "$HERMES_HOME_DIR/config.yaml" <<YAML
model:
  provider: opencode-go
  default: deepseek-v4.1-flash
mcp_servers:
  herdr:
    command: python3
    args:
      - $TRIAL/herdr-mcp/herdr_mcp_server.py
    env:
      HERDR_BIN: $HERDR_BIN
      HERDR_MCP_AUDIT_LOG: $TRIAL/audit.log
YAML
fi

if [ ! -f "$HERMES_HOME_DIR/.env" ]; then
    umask 077
    key=""
    for auth in "$HOME/.local/share/opencode/auth.json" \
                "$HOME/.config/opencode/auth.json"; do
        if [ -f "$auth" ]; then
            key="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("opencode-go",{}).get("key",""))' "$auth" 2>/dev/null || true)"
            [ -n "$key" ] && break
        fi
    done
    if [ -z "$key" ]; then
        printf 'Paste your OpenCode Go API key (stored only in %s/.env): ' "$HERMES_HOME_DIR"
        read -r key
    fi
    printf 'OPENCODE_GO_API_KEY=%s\n' "$key" > "$HERMES_HOME_DIR/.env"
    chmod 600 "$HERMES_HOME_DIR/.env"
    log "API key stored in $HERMES_HOME_DIR/.env (mode 600)"
fi

# --- 3. Synchronized memory repository ---------------------------------------
log "Setting up synchronized memory repository"
mkdir -p "$HOME/git"
[ -d "$BARE_REPO" ] || git init -q --bare -b main "$BARE_REPO"
cp -f "$SETUP_DIR/memory/post-receive" "$BARE_REPO/hooks/post-receive"
chmod +x "$BARE_REPO/hooks/post-receive"
if [ ! -f "$BARE_REPO/subscribers" ]; then
    cat > "$BARE_REPO/subscribers" <<'SUBS'
# name ssh-target   (one per line; each is SSHed after every push to pull)
# nixos nixos
SUBS
fi
if [ ! -d "$MEMORY_REPO/.git" ]; then
    if git ls-remote "$BARE_REPO" main >/dev/null 2>&1 && \
       [ -n "$(git ls-remote "$BARE_REPO" main)" ]; then
        git clone -q "$BARE_REPO" "$MEMORY_REPO"
    else
        mkdir -p "$MEMORY_REPO"
        cd "$MEMORY_REPO"
        git init -q -b main
        git config user.name "${GIT_AUTHOR_NAME:-Hermes}"
        git config user.email "${GIT_AUTHOR_EMAIL:-hermes@localhost}"
        printf '# Hermes memory\n\nPlain Markdown memory, synchronized through the bare repository on this phone.\n' > README.md
        printf '# Memory\n' > MEMORY.md
        printf '# User\n' > USER.md
        git add -A
        git commit -qm "Seed Hermes memory"
        git remote add origin "$BARE_REPO"
        git push -q -u origin main
        cd "$SETUP_DIR"
    fi
fi
cp -f "$SETUP_DIR/memory/sync.sh" "$MEMORY_REPO/sync.sh"
chmod +x "$MEMORY_REPO/sync.sh"
ln -sfn "$MEMORY_REPO/MEMORY.md" "$HERMES_HOME_DIR/memories/MEMORY.md"
ln -sfn "$MEMORY_REPO/USER.md" "$HERMES_HOME_DIR/memories/USER.md"

# --- 4. Automatic synchronization --------------------------------------------
log "Installing automatic synchronization service and boot script"
mkdir -p "$PREFIX/var/service/hermes-memory-sync/log" "$HOME/.termux/boot"
cat > "$PREFIX/var/service/hermes-memory-sync/run" <<'RUN'
#!/data/data/com.termux/files/usr/bin/sh
exec 2>&1
~/hermes-memory/sync.sh sync
while true; do
    sleep 60
    ~/hermes-memory/sync.sh sync
done
RUN
chmod +x "$PREFIX/var/service/hermes-memory-sync/run"
cat > "$HOME/.termux/boot/start-hermes-memory-sync" <<'BOOT'
#!/data/data/com.termux/files/usr/bin/sh
~/hermes-memory/sync.sh sync
service-daemon start >/dev/null 2>&1 || true
BOOT
chmod +x "$HOME/.termux/boot/start-hermes-memory-sync"
service-daemon start >/dev/null 2>&1 || true

# --- 5. Command wrapper -------------------------------------------------------
cat > "$PREFIX/bin/hermes-trial" <<'WRAP'
#!/data/data/com.termux/files/usr/bin/sh
export HERMES_HOME="$HOME/hermes-trial/home"
exec hermes "$@"
WRAP
chmod +x "$PREFIX/bin/hermes-trial"

# --- 6. Tailnet web interface (dashboard) ------------------------------------
# Dashboard binds loopback only; Tailscale Serve publishes it tailnet-only.
# Set a dashboard password first (generated, stored mode 600 for retrieval),
# declare the public URL so host-header validation accepts the tailnet name,
# and supervise the dashboard like the sync service.
if [ ! -f "$TRIAL/dashboard-password.txt" ]; then
    umask 077
    python3 -c 'import secrets,string; print("".join(secrets.choice(string.ascii_letters+string.digits) for _ in range(24)))'         > "$TRIAL/dashboard-password.txt"
    chmod 600 "$TRIAL/dashboard-password.txt"
    HERMES_HOME="$HERMES_HOME_DIR" hermes dashboard password         --username "${HERMES_DASHBOARD_USER:-michael}"         --password-stdin < "$TRIAL/dashboard-password.txt" >/dev/null
    log "Dashboard password generated at $TRIAL/dashboard-password.txt"
fi
if [ -n "${HERMES_DASHBOARD_PUBLIC_URL:-}" ]; then
    HERMES_HOME="$HERMES_HOME_DIR" hermes config set         dashboard.public_url "$HERMES_DASHBOARD_PUBLIC_URL" >/dev/null
fi
mkdir -p "$PREFIX/var/service/hermes-dashboard/log"
cat > "$PREFIX/var/service/hermes-dashboard/run" <<'RUN'
#!/data/data/com.termux/files/usr/bin/sh
exec 2>&1
export HERMES_HOME="$HOME/hermes-trial/home"
exec hermes dashboard --host 127.0.0.1 --port 9119 --no-open
RUN
chmod +x "$PREFIX/var/service/hermes-dashboard/run"
cat > "$HOME/.termux/boot/start-hermes-dashboard" <<'BOOT'
#!/data/data/com.termux/files/usr/bin/sh
service-daemon start >/dev/null 2>&1 || true
BOOT
chmod +x "$HOME/.termux/boot/start-hermes-dashboard"
service-daemon start >/dev/null 2>&1 || true
log "Dashboard on 127.0.0.1:9119; publish tailnet-only with:"
log "  tailscale serve --bg --https=9119 http://127.0.0.1:9119"
log "and set HERMES_DASHBOARD_PUBLIC_URL=https://<machine>.<tailnet>.ts.net:9119 before re-running, or set dashboard.public_url in config.yaml."

# Restart the gateway so MCP tools register for new sessions.
HERMES_HOME="$HERMES_HOME_DIR" hermes gateway stop --yes >/dev/null 2>&1 || true

log "Done. Try: hermes-trial status"
log "Chat: hermes-trial   One-shot: hermes-trial -z 'your question'"
