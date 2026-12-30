#!/usr/bin/env bash
# =============================================================================
# Atyro Panel — Production Automated Installer (Debian 12, Ubuntu 22.04/24.04)
# Repository: https://github.com/atyrolabs/panel
#
# Usage:
#   chmod +x install.sh
#   sudo ./install.sh
#   sudo ./install.sh /var/www/atyro-panel 3000
#   sudo ./install.sh --upgrade [install_dir] [port]
#
# Verified from upstream repo (v1.0.1):
#   - Repo URL: https://github.com/atyrolabs/panel.git
#   - Release archive: panel.zip (contains package.json & app source)
#   - Node.js major version: 24.x LTS (upstream installer.sh NODE_MAJOR=24)
#   - Env vars: PORT, HOST, NODE_ENV, SESSION_SECRET, optional SERVERS_DIR
#   - Compatibility env file: test.env (mirrored/preserved by upstream script)
#   - SQLite database: database.db (in app dir)
#   - App logs: logs/latest.log
#   - Server files dir default: daemon/servers
#   - Auth libraries (README.md): express-session, bcryptjs
#
# Note on panel.zip introspection:
#   Because this script extracts panel.zip at runtime, it inspects package.json,
#   entry points, and the live SQLite schema dynamically instead of hardcoding
#   unverified table/column names or start commands.
# =============================================================================

set -Eeuo pipefail
IFS=$'\n\t'

# -----------------------------------------------------------------------------
# Configuration & Constants
# -----------------------------------------------------------------------------
REPO_URL="https://github.com/atyrolabs/panel.git"
ZIP_NAME="panel.zip"
DEFAULT_DIR="/var/www/atyro-panel"
DEFAULT_PORT="3000"
DEFAULT_HOST="0.0.0.0"
DEFAULT_NODE_ENV="production"
REQUIRED_NODE_MAJOR="24"
SERVICE_NAME="atyro-panel"
SERVICE_USER="atyro-panel"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"

# Initial administrator credentials
ADMIN_USERNAME="admin"
ADMIN_EMAIL="admin@gmail.com"
ADMIN_PASSWORD="${ATYRO_ADMIN_PASSWORD:-admin@123}"
ADMIN_ROLE="admin"

# Runtime flags
UPGRADE_MODE=0
NON_INTERACTIVE=0
WORK_DIR=""
INSTALL_DIR=""
PANEL_PORT=""
SUDO=()
APP_STARTED=0

# Colors (disabled when non-TTY)
if [[ -t 1 ]]; then
  ORANGE='\033[38;5;208m'
  WHITE='\033[1;37m'
  GREEN='\033[0;32m'
  YELLOW='\033[1;33m'
  RED='\033[0;31m'
  CYAN='\033[0;36m'
  DIM='\033[2m'
  BOLD='\033[1m'
  RESET='\033[0m'
else
  ORANGE='' WHITE='' GREEN='' YELLOW='' RED='' CYAN='' DIM='' BOLD='' RESET=''
fi

# -----------------------------------------------------------------------------
# Logging & Error Handling
# -----------------------------------------------------------------------------
step() { printf "\n%b➜%b %b%s%b\n" "${ORANGE}${BOLD}" "$RESET" "$WHITE" "$1" "$RESET"; }
ok()   { printf "%b✔%b %s\n" "$GREEN" "$RESET" "$1"; }
warn() { printf "%b⚠%b %s\n" "$YELLOW" "$RESET" "$1"; }
info() { printf "%bℹ%b %s\n" "$CYAN" "$RESET" "$1"; }
fail() { printf "%b✖%b %s\n" "$RED" "$RESET" "$1" >&2; }

has_tty() { [[ -r /dev/tty && -w /dev/tty ]]; }

cleanup() {
  if [[ -n "${WORK_DIR:-}" && -d "$WORK_DIR" ]]; then
    rm -rf -- "$WORK_DIR"
  fi
}

print_diagnostics() {
  if command -v systemctl >/dev/null 2>&1 && [[ -f "$SERVICE_FILE" ]]; then
    printf "\n%b--- Systemd Status (%s) ---%b\n" "$YELLOW" "$SERVICE_NAME" "$RESET" >&2
    systemctl status "$SERVICE_NAME" --no-pager -l 2>&1 | tail -n 30 >&2 || true
    printf "\n%b--- Recent Journal Logs (%s) ---%b\n" "$YELLOW" "$SERVICE_NAME" "$RESET" >&2
    journalctl -u "$SERVICE_NAME" -n 50 --no-pager 2>&1 || true
  fi
  if [[ -n "${INSTALL_DIR:-}" && -f "$INSTALL_DIR/logs/latest.log" ]]; then
    printf "\n%b--- Application Log (logs/latest.log) ---%b\n" "$YELLOW" "$RESET" >&2
    tail -n 40 "$INSTALL_DIR/logs/latest.log" >&2 || true
  fi
  if [[ -n "${WORK_DIR:-}" && -f "$WORK_DIR/npm.log" ]]; then
    printf "\n%b--- Last npm output ---%b\n" "$YELLOW" "$RESET" >&2
    tail -n 50 "$WORK_DIR/npm.log" >&2 || true
  fi
}

on_error() {
  local exit_code=$?
  local line_no="${BASH_LINENO[0]:-unknown}"
  trap - ERR
  fail "Installation failed (exit code ${exit_code}, near line ${line_no})."
  print_diagnostics
  exit "$exit_code"
}

trap on_error ERR
trap cleanup EXIT

usage() {
  cat <<EOF
Atyro Panel Automated Installer

Usage:
  sudo ./install.sh [options] [install_dir] [port]

Examples:
  sudo ./install.sh
  sudo ./install.sh /var/www/atyro-panel 3000
  sudo ./install.sh --upgrade /var/www/atyro-panel 3000

Options:
  --upgrade          Proceed without prompting on an existing installation (preserves data/.env/db)
  --non-interactive  Fail instead of prompting when confirmation is required
  -h, --help         Show this help message and exit

Environment overrides:
  ATYRO_ADMIN_PASSWORD  Initial admin password (default: admin@123)
  ATYRO_SKIP_NODE_INIT  Set to 1 to skip automatic DB bootstrap/admin provisioning
EOF
}

# -----------------------------------------------------------------------------
# Argument Parsing
# -----------------------------------------------------------------------------
POSITIONAL=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --upgrade|-u)
      UPGRADE_MODE=1
      shift
      ;;
    --non-interactive|-y)
      NON_INTERACTIVE=1
      shift
      ;;
    --)
      shift
      while [[ $# -gt 0 ]]; do
        POSITIONAL+=("$1")
        shift
      done
      ;;
    -*)
      fail "Unknown option: $1"
      usage >&2
      exit 1
      ;;
    *)
      POSITIONAL+=("$1")
      shift
      ;;
  esac
done

INSTALL_DIR="${POSITIONAL[0]:-$DEFAULT_DIR}"
PANEL_PORT="${POSITIONAL[1]:-$DEFAULT_PORT}"

# Normalize & validate INSTALL_DIR
INSTALL_DIR="${INSTALL_DIR%/}"
if [[ -z "$INSTALL_DIR" || "$INSTALL_DIR" == "/" || "$INSTALL_DIR" != /* ]]; then
  fail "Installation directory must be a valid absolute path (got: '${INSTALL_DIR:-empty}')."
  exit 1
fi
if [[ -e "$INSTALL_DIR" && ! -d "$INSTALL_DIR" ]]; then
  fail "Target path exists and is not a directory: $INSTALL_DIR"
  exit 1
fi

# Validate PORT
if ! [[ "$PANEL_PORT" =~ ^[0-9]+$ ]] || (( PANEL_PORT < 1 || PANEL_PORT > 65535 )); then
  fail "Invalid port number: '$PANEL_PORT'. Must be an integer between 1 and 65535."
  exit 1
fi

# -----------------------------------------------------------------------------
# Banner
# -----------------------------------------------------------------------------
printf "%b" "${ORANGE}${BOLD}"
cat <<'BANNER'
     _   _______   __ ____   ___    ____   _    _   _ _____ _
    / \ |_   _\ \ / /|  _ \ / _ \  |  _ \ / \  | \ | | ____| |
   / _ \  | |  \ V / | |_) | | | | | |_) / _ \ |  \| |  _| | |
  / ___ \ | |   | |  |  _ <| |_| | |  __/ ___ \| |\  | |___| |___
 /_/   \_\|_|   |_|  |_| \_\\___/  |_| /_/   \_\_| \_|_____|_____|
BANNER
printf "%b" "$RESET"
printf "%b         Atyro Panel Automated Installer (Debian/Ubuntu)%b\n" "${WHITE}${BOLD}" "$RESET"
printf "%b      Target: %s | Port: %s%b\n\n" "$DIM" "$INSTALL_DIR" "$PANEL_PORT" "$RESET"

# -----------------------------------------------------------------------------
# 1. Root / Sudo & OS Validation
# -----------------------------------------------------------------------------
step "Checking privileges and operating system"

if [[ "$EUID" -eq 0 ]]; then
  SUDO=()
elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
  SUDO=(sudo)
elif has_tty && command -v sudo >/dev/null 2>&1; then
  SUDO=(sudo)
else
  fail "This installer must be run as root or via sudo. Example: sudo ./install.sh"
  exit 1
fi
ok "Root/sudo privileges confirmed."

if [[ ! -r /etc/os-release ]]; then
  fail "Cannot identify OS (/etc/os-release missing). Supported: Debian 12, Ubuntu 22.04, Ubuntu 24.04."
  exit 1
fi
# shellcheck disable=SC1091
source /etc/os-release
OS_ID="${ID:-unknown}"
OS_VERSION="${VERSION_ID:-unknown}"

case "${OS_ID}:${OS_VERSION}" in
  debian:12|ubuntu:22.04|ubuntu:24.04)
    ok "Supported OS detected: ${PRETTY_NAME:-$OS_ID $OS_VERSION}"
    ;;
  debian:*|ubuntu:*)
    warn "Detected ${PRETTY_NAME:-$OS_ID $OS_VERSION}. Officially targeted versions are Debian 12, Ubuntu 22.04, and Ubuntu 24.04."
    ;;
  *)
    fail "Unsupported OS: ${PRETTY_NAME:-$OS_ID $OS_VERSION}. Supported: Debian 12, Ubuntu 22.04, Ubuntu 24.04."
    exit 1
    ;;
esac

if ! command -v apt-get >/dev/null 2>&1; then
  fail "apt-get is required but not found."
  exit 1
fi
if ! command -v systemctl >/dev/null 2>&1; then
  fail "systemd (systemctl) is required for service management."
  exit 1
fi

# -----------------------------------------------------------------------------
# 2. Existing Installation Safety Check
# -----------------------------------------------------------------------------
EXISTING_INSTALL=0
if [[ -d "$INSTALL_DIR" ]] && find "$INSTALL_DIR" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null | grep -q .; then
  EXISTING_INSTALL=1
  step "Existing files detected in $INSTALL_DIR"
  warn "Existing directory is not empty. Existing .env, test.env, database.db, logs/, and daemon/servers/ will be preserved and backed up before updating."
  if (( UPGRADE_MODE == 1 )); then
    info "Upgrade mode enabled; proceeding while preserving existing data."
  elif (( NON_INTERACTIVE == 1 )); then
    fail "Non-empty target directory in --non-interactive mode. Re-run with --upgrade to preserve data and update."
    exit 1
  elif has_tty; then
    printf "%bProceed with safe update/re-install? [y/N]: %b" "$WHITE" "$RESET" >/dev/tty
    IFS= read -r CONFIRM_ANSWER </dev/tty || CONFIRM_ANSWER=""
    if [[ ! "$CONFIRM_ANSWER" =~ ^[Yy]$ ]]; then
      info "Installation cancelled. No files were modified."
      exit 0
    fi
  else
    fail "Non-empty target directory requires confirmation. Re-run interactively or pass --upgrade."
    exit 1
  fi
fi

# Check if target port is already in use by a different process
check_port_available() {
  local port="$1"
  local existing_pid=""
  if command -v ss >/dev/null 2>&1; then
    if ss -ltnp "sport = :${port}" 2>/dev/null | grep -q LISTEN; then
      existing_pid="$(systemctl show -p MainPID --value "$SERVICE_NAME" 2>/dev/null || echo 0)"
      if [[ "$existing_pid" != "0" && -n "$existing_pid" ]]; then
        if ss -ltnp "sport = :${port}" 2>/dev/null | grep -q "pid=${existing_pid},"; then
          info "Port $port is currently used by the existing $SERVICE_NAME service (will be restarted)."
          return 0
        fi
      fi
      fail "Port $port is already in use by another process:"
      ss -ltnp "sport = :${port}" 2>/dev/null >&2 || true
      exit 1
    fi
  fi
}
check_port_available "$PANEL_PORT"

# -----------------------------------------------------------------------------
# 3. Install System Dependencies
# -----------------------------------------------------------------------------
step "Installing system dependencies"
APT_PACKAGES=(
  git
  unzip
  curl
  ca-certificates
  gnupg
  build-essential
  python3
  make
  g++
  sqlite3
  openssl
)
"${SUDO[@]}" apt-get update -y
"${SUDO[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y "${APT_PACKAGES[@]}"
ok "System dependencies installed."

# -----------------------------------------------------------------------------
# 4. Install Node.js LTS & npm
# -----------------------------------------------------------------------------
NEED_NODE=0
if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
  NEED_NODE=1
else
  NODE_MAJOR_INSTALLED="$(node -p 'Number(process.versions.node.split(".")[0])' 2>/dev/null || echo 0)"
  if (( NODE_MAJOR_INSTALLED < REQUIRED_NODE_MAJOR )); then
    warn "Found Node.js $(node --version), which is older than upstream installer's ${REQUIRED_NODE_MAJOR}.x LTS requirement."
    NEED_NODE=1
  fi
fi

if (( NEED_NODE == 1 )); then
  step "Installing Node.js ${REQUIRED_NODE_MAJOR}.x LTS and npm via NodeSource"
  NODE_SETUP="$(mktemp -t atyro-nodesource.XXXXXX)"
  curl -fsSL "https://deb.nodesource.com/setup_${REQUIRED_NODE_MAJOR}.x" -o "$NODE_SETUP"
  "${SUDO[@]}" bash "$NODE_SETUP"
  rm -f "$NODE_SETUP"
  "${SUDO[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y nodejs
fi

for cmd in git unzip curl node npm sqlite3 openssl; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    fail "Required command '$cmd' is missing after installation."
    exit 1
  fi
done

NODE_BIN="$(command -v node)"
NPM_BIN="$(command -v npm)"
NODE_VERSION="$("$NODE_BIN" --version)"
NPM_VERSION="$("$NPM_BIN" --version)"
NODE_MAJOR_INSTALLED="$("$NODE_BIN" -p 'Number(process.versions.node.split(".")[0])')"
if (( NODE_MAJOR_INSTALLED < REQUIRED_NODE_MAJOR )); then
  fail "Node.js ${REQUIRED_NODE_MAJOR}.x or newer is required; found $NODE_VERSION."
  exit 1
fi
ok "Node.js ${NODE_VERSION} (${NODE_BIN}) and npm ${NPM_VERSION} are ready."

# -----------------------------------------------------------------------------
# 5. Prepare Workspace & Backup Existing User Data
# -----------------------------------------------------------------------------
WORK_DIR="$(mktemp -d -t atyro-panel-install.XXXXXX)"
BACKUP_DIR="$WORK_DIR/backup"
mkdir -p "$BACKUP_DIR"

if (( EXISTING_INSTALL == 1 )); then
  step "Backing up existing configuration and data"
  # Stop running service cleanly before copying database files
  if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    info "Stopping running $SERVICE_NAME service for safe backup..."
    "${SUDO[@]}" systemctl stop "$SERVICE_NAME"
  fi
  for f in .env test.env database.db database.db-wal database.db-shm; do
    if [[ -f "$INSTALL_DIR/$f" ]]; then
      cp -p "$INSTALL_DIR/$f" "$BACKUP_DIR/$f"
    fi
  done
  if [[ -f "$INSTALL_DIR/database.db" ]]; then
    PERSIST_BACKUP="/var/backups/atyro-panel"
    "${SUDO[@]}" mkdir -p "$PERSIST_BACKUP"
    "${SUDO[@]}" chmod 700 "$PERSIST_BACKUP"
    TS="$(date +%Y%m%d_%H%M%S)"
    "${SUDO[@]}" cp -p "$INSTALL_DIR/database.db" "${PERSIST_BACKUP}/database-${TS}.db"
    "${SUDO[@]}" chmod 600 "${PERSIST_BACKUP}/database-${TS}.db"
    ok "Database backup saved to ${PERSIST_BACKUP}/database-${TS}.db"
  fi
  ok "Configuration and database snapshots staged."
fi

# -----------------------------------------------------------------------------
# 6. Clone Official Repository & Extract panel.zip
# -----------------------------------------------------------------------------
step "Cloning official Atyro Panel repository"
if ! git clone --depth 1 "$REPO_URL" "$WORK_DIR/repository" >"$WORK_DIR/git.log" 2>&1; then
  cat "$WORK_DIR/git.log" >&2
  fail "Failed to clone $REPO_URL. Verify network connectivity and GitHub availability."
  exit 1
fi
REPO_VERSION="unknown"
if [[ -f "$WORK_DIR/repository/version" ]]; then
  REPO_VERSION="$(tr -d '[:space:]' < "$WORK_DIR/repository/version")"
fi
ok "Repository cloned (version: ${REPO_VERSION})."

ZIP_PATH="$WORK_DIR/repository/$ZIP_NAME"
if [[ ! -f "$ZIP_PATH" ]]; then
  fail "Expected release archive '$ZIP_NAME' was not found at repository root."
  exit 1
fi

step "Extracting $ZIP_NAME and inspecting package structure"
mkdir -p "$WORK_DIR/extracted"
if ! unzip -q "$ZIP_PATH" -d "$WORK_DIR/extracted"; then
  fail "Failed to extract $ZIP_NAME."
  exit 1
fi

SOURCE_DIR="$WORK_DIR/extracted"
if [[ ! -f "$SOURCE_DIR/package.json" ]]; then
  FOUND_PKG="$(find "$WORK_DIR/extracted" -mindepth 2 -maxdepth 5 -type f -name package.json -print -quit)"
  if [[ -n "$FOUND_PKG" ]]; then
    SOURCE_DIR="$(dirname "$FOUND_PKG")"
  fi
fi

if [[ ! -f "$SOURCE_DIR/package.json" ]]; then
  fail "package.json was not found inside $ZIP_NAME."
  exit 1
fi

# Validate package.json and discover start command / entry point without guessing
PKG_JSON_INFO="$("$NODE_BIN" -e '
const fs = require("fs");
const path = require("path");
const pkgPath = process.argv[1];
const srcDir = process.argv[2];
const pkg = JSON.parse(fs.readFileSync(pkgPath, "utf8"));
if (!pkg.name) {
  console.error("package.json missing name field");
  process.exit(1);
}
let startMode = "";
let startTarget = "";
if (pkg.scripts && typeof pkg.scripts.start === "string" && pkg.scripts.start.trim()) {
  startMode = "npm-start";
  startTarget = pkg.scripts.start.trim();
} else if (pkg.main && fs.existsSync(path.join(srcDir, pkg.main))) {
  startMode = "node-main";
  startTarget = pkg.main;
} else {
  for (const candidate of ["server.js", "app.js", "index.js", "src/server.js", "src/app.js", "src/index.js"]) {
    if (fs.existsSync(path.join(srcDir, candidate))) {
      startMode = "node-file";
      startTarget = candidate;
      break;
    }
  }
}
console.log(JSON.stringify({ name: pkg.name, version: pkg.version || "", startMode, startTarget }));
' "$SOURCE_DIR/package.json" "$SOURCE_DIR")"

START_MODE="$("$NODE_BIN" -e 'console.log(JSON.parse(process.argv[1]).startMode)' "$PKG_JSON_INFO")"
START_TARGET="$("$NODE_BIN" -e 'console.log(JSON.parse(process.argv[1]).startTarget)' "$PKG_JSON_INFO")"
PKG_NAME="$("$NODE_BIN" -e 'console.log(JSON.parse(process.argv[1]).name)' "$PKG_JSON_INFO")"

if [[ -z "$START_MODE" ]]; then
  fail "Could not determine application start command from package.json or standard entry files."
  exit 1
fi
ok "Detected package '${PKG_NAME}' | Start mode: ${START_MODE} (${START_TARGET})"

# Copy extracted source into INSTALL_DIR while preserving user runtime directories
"${SUDO[@]}" mkdir -p "$INSTALL_DIR"
INSTALL_DIR="$(cd "$INSTALL_DIR" && pwd)"

# Use cp -a to update application code without deleting runtime data directories (daemon/servers, logs, uploads, backups)
"${SUDO[@]}" cp -a "$SOURCE_DIR/." "$INSTALL_DIR/"

# Restore backed-up config and database files (never overwrite user data on upgrade)
for f in .env test.env database.db database.db-wal database.db-shm; do
  if [[ -f "$BACKUP_DIR/$f" ]]; then
    "${SUDO[@]}" cp -p "$BACKUP_DIR/$f" "$INSTALL_DIR/$f"
  fi
done

# Ensure required runtime directories exist
"${SUDO[@]}" mkdir -p "$INSTALL_DIR/logs" "$INSTALL_DIR/daemon/servers"
ok "Panel files deployed to $INSTALL_DIR."

# -----------------------------------------------------------------------------
# 7. Configure Environment Variables (.env & test.env compatibility)
# -----------------------------------------------------------------------------
step "Configuring environment variables"
ENV_FILE="$INSTALL_DIR/.env"
TEST_ENV_FILE="$INSTALL_DIR/test.env"

generate_secret() {
  "$NODE_BIN" -e 'process.stdout.write(require("crypto").randomBytes(48).toString("hex"))'
}

set_env_var() {
  local file="$1" key="$2" value="$3"
  if grep -q "^${key}=" "$file"; then
    # Use a delimiter safe for arbitrary secrets/paths
    local escaped
    escaped="$(printf '%s' "$value" | sed 's/[&|\\]/\\&/g')"
    sed -i "s|^${key}=.*|${key}=${escaped}|" "$file"
  else
    printf '\n%s=%s\n' "$key" "$value" >>"$file"
  fi
}

ensure_env_file() {
  local file="$1"
  if [[ ! -f "$file" ]]; then
    local secret
    secret="$(generate_secret)"
    umask 077
    cat >"$WORK_DIR/new.env" <<EOF
PORT=${PANEL_PORT}
HOST=${DEFAULT_HOST}
NODE_ENV=${DEFAULT_NODE_ENV}
SESSION_SECRET=${secret}
SERVERS_DIR=${INSTALL_DIR}/daemon/servers
EOF
    "${SUDO[@]}" cp "$WORK_DIR/new.env" "$file"
    rm -f "$WORK_DIR/new.env"
    ok "Created new environment file with secure random SESSION_SECRET (not logged)."
  else
    info "Preserving existing .env settings."
    cp -p "$file" "$WORK_DIR/edit.env"
    # Ensure required keys exist; update PORT only if explicitly provided on CLI
    grep -q '^PORT=' "$WORK_DIR/edit.env" || printf '\nPORT=%s\n' "$PANEL_PORT" >>"$WORK_DIR/edit.env"
    if [[ -n "${POSITIONAL[1]:-}" ]]; then
      set_env_var "$WORK_DIR/edit.env" "PORT" "$PANEL_PORT"
    fi
    grep -q '^HOST=' "$WORK_DIR/edit.env" || printf 'HOST=%s\n' "$DEFAULT_HOST" >>"$WORK_DIR/edit.env"
    grep -q '^NODE_ENV=' "$WORK_DIR/edit.env" || printf 'NODE_ENV=%s\n' "$DEFAULT_NODE_ENV" >>"$WORK_DIR/edit.env"
    grep -q '^SERVERS_DIR=' "$WORK_DIR/edit.env" || printf 'SERVERS_DIR=%s/daemon/servers\n' "$INSTALL_DIR" >>"$WORK_DIR/edit.env"
    if ! grep -q '^SESSION_SECRET=' "$WORK_DIR/edit.env" ||
       grep -q '^SESSION_SECRET=$' "$WORK_DIR/edit.env" ||
       grep -q '^SESSION_SECRET=change-this-to-a-random-secret-key$' "$WORK_DIR/edit.env"; then
      local secret
      secret="$(generate_secret)"
      set_env_var "$WORK_DIR/edit.env" "SESSION_SECRET" "$secret"
      info "Generated a new secure SESSION_SECRET to replace empty/placeholder value."
    fi
    "${SUDO[@]}" cp "$WORK_DIR/edit.env" "$file"
    rm -f "$WORK_DIR/edit.env"
  fi
  "${SUDO[@]}" chmod 600 "$file"
}

if [[ ! -f "$ENV_FILE" && -f "$TEST_ENV_FILE" ]]; then
  "${SUDO[@]}" cp -p "$TEST_ENV_FILE" "$ENV_FILE"
fi
ensure_env_file "$ENV_FILE"

# Upstream installer.sh preserves test.env for compatibility
if [[ ! -f "$TEST_ENV_FILE" ]]; then
  "${SUDO[@]}" cp "$ENV_FILE" "$TEST_ENV_FILE"
  "${SUDO[@]}" chmod 600 "$TEST_ENV_FILE"
else
  "${SUDO[@]}" chmod 600 "$TEST_ENV_FILE"
fi

# Read effective PORT back from .env (in case existing .env had a custom port)
EFFECTIVE_PORT="$(grep '^PORT=' "$ENV_FILE" | tail -n1 | cut -d= -f2- | tr -d '[:space:]')"
if [[ -n "$EFFECTIVE_PORT" && "$EFFECTIVE_PORT" =~ ^[0-9]+$ ]]; then
  PANEL_PORT="$EFFECTIVE_PORT"
fi
ok "Environment ready (PORT=${PANEL_PORT}; secrets redacted)."

# -----------------------------------------------------------------------------
# 8. Install npm Dependencies
# -----------------------------------------------------------------------------
step "Installing npm dependencies"
pushd "$INSTALL_DIR" >/dev/null
if [[ -f package-lock.json ]]; then
  if ! "${SUDO[@]}" "$NPM_BIN" ci --no-audit --no-fund >"$WORK_DIR/npm.log" 2>&1; then
    warn "npm ci failed (lockfile mismatch possible); retrying with npm install."
    if ! "${SUDO[@]}" "$NPM_BIN" install --no-audit --no-fund >>"$WORK_DIR/npm.log" 2>&1; then
      tail -n 60 "$WORK_DIR/npm.log" >&2
      fail "npm dependency installation failed."
      popd >/dev/null
      exit 1
    fi
  fi
else
  if ! "${SUDO[@]}" "$NPM_BIN" install --no-audit --no-fund >"$WORK_DIR/npm.log" 2>&1; then
    tail -n 60 "$WORK_DIR/npm.log" >&2
    fail "npm dependency installation failed."
    popd >/dev/null
    exit 1
  fi
fi
popd >/dev/null
ok "npm dependencies installed."

# -----------------------------------------------------------------------------
# 9. Create Dedicated Service User & Apply Permissions
# -----------------------------------------------------------------------------
step "Configuring dedicated service user '$SERVICE_USER' and permissions"
if ! id "$SERVICE_USER" >/dev/null 2>&1; then
  "${SUDO[@]}" useradd --system --home-dir "$INSTALL_DIR" --no-create-home --shell /usr/sbin/nologin "$SERVICE_USER"
  ok "Created system user '$SERVICE_USER'."
else
  ok "System user '$SERVICE_USER' already exists."
fi

"${SUDO[@]}" chown -R "${SERVICE_USER}:${SERVICE_USER}" "$INSTALL_DIR"
"${SUDO[@]}" find "$INSTALL_DIR" -maxdepth 1 -type f -name '*.env' -exec chmod 600 {} +
"${SUDO[@]}" chmod 600 "$INSTALL_DIR/.env" "$INSTALL_DIR/test.env" 2>/dev/null || true
if [[ -f "$INSTALL_DIR/database.db" ]]; then
  "${SUDO[@]}" chmod 600 "$INSTALL_DIR/database.db"
fi
"${SUDO[@]}" chmod 750 "$INSTALL_DIR"
"${SUDO[@]}" chmod 750 "$INSTALL_DIR/logs" "$INSTALL_DIR/daemon" "$INSTALL_DIR/daemon/servers"
ok "Directory ownership and restrictive file permissions applied."

# -----------------------------------------------------------------------------
# 10. Create & Configure Systemd Service
# -----------------------------------------------------------------------------
step "Creating systemd service ($SERVICE_FILE)"

if [[ "$START_MODE" == "npm-start" ]]; then
  EXEC_START="${NPM_BIN} start"
else
  EXEC_START="${NODE_BIN} ${INSTALL_DIR}/${START_TARGET}"
fi

cat >"$WORK_DIR/${SERVICE_NAME}.service" <<EOF
[Unit]
Description=Atyro Panel — Minecraft Server Management Panel
Documentation=https://github.com/atyrolabs/panel
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_USER}
WorkingDirectory=${INSTALL_DIR}
EnvironmentFile=-${INSTALL_DIR}/.env
Environment=NODE_ENV=production
ExecStart=${EXEC_START}
Restart=always
RestartSec=5
StandardOutput=journal
StandardError=journal
SyslogIdentifier=${SERVICE_NAME}

# Basic hardening compatible with SQLite & Node.js
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ReadWritePaths=${INSTALL_DIR}

[Install]
WantedBy=multi-user.target
EOF

"${SUDO[@]}" cp "$WORK_DIR/${SERVICE_NAME}.service" "$SERVICE_FILE"
"${SUDO[@]}" chmod 644 "$SERVICE_FILE"
"${SUDO[@]}" systemctl daemon-reload
"${SUDO[@]}" systemctl enable "$SERVICE_NAME"
ok "Systemd service created and enabled for boot persistence."

# -----------------------------------------------------------------------------
# 11. Initialize Database (by Starting the Real App Briefly)
# -----------------------------------------------------------------------------
DB_FILE="$INSTALL_DIR/database.db"
step "Starting Atyro Panel to initialize SQLite database"
"${SUDO[@]}" systemctl restart "$SERVICE_NAME"
APP_STARTED=1

# Wait up to 30s for HTTP endpoint and database.db creation
WAIT_OK=0
for i in $(seq 1 30); do
  if ! systemctl is-active --quiet "$SERVICE_NAME"; then
    fail "Service $SERVICE_NAME exited unexpectedly during startup."
    exit 1
  fi
  HTTP_CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${PANEL_PORT}/" || echo 000)"
  if [[ "$HTTP_CODE" != "000" && -f "$DB_FILE" ]]; then
    WAIT_OK=1
    break
  fi
  sleep 1
done

if (( WAIT_OK != 1 )); then
  if [[ ! -f "$DB_FILE" ]]; then
    fail "Database file ($DB_FILE) was not created within 30 seconds of starting the panel."
    exit 1
  fi
  warn "Panel responded slowly on port ${PANEL_PORT}, continuing with database check."
fi

"${SUDO[@]}" chown "${SERVICE_USER}:${SERVICE_USER}" "$DB_FILE" 2>/dev/null || true
"${SUDO[@]}" chmod 600 "$DB_FILE" 2>/dev/null || true
ok "SQLite database initialized at $DB_FILE."

# -----------------------------------------------------------------------------
# 12. Provision & Verify Default Administrator Account (Dynamic Schema Check)
# -----------------------------------------------------------------------------
if [[ "${ATYRO_SKIP_NODE_INIT:-0}" == "1" ]]; then
  warn "Skipping automatic admin provisioning (ATYRO_SKIP_NODE_INIT=1)."
  ADMIN_STATUS="skipped"
else
  step "Configuring administrator account using app bcryptjs & live SQLite schema"

  # Stop service briefly so SQLite writes are cleanly flushed with zero lock races
  "${SUDO[@]}" systemctl stop "$SERVICE_NAME"

  cat >"$WORK_DIR/provision_admin.js" <<'JSEOF'
const fs = require("fs");
const path = require("path");
const { execFileSync } = require("child_process");

const installDir = process.argv[2];
const dbPath = process.argv[3];
const username = process.argv[4];
const email = process.argv[5];
const password = process.argv[6];
const targetRole = process.argv[7];

// Load the application's own bcryptjs dependency (never plaintext passwords)
let bcrypt;
try {
  bcrypt = require(path.join(installDir, "node_modules", "bcryptjs"));
} catch (e1) {
  try {
    bcrypt = require(path.join(installDir, "node_modules", "bcrypt"));
  } catch (e2) {
    console.error("ERROR: Could not load bcryptjs or bcrypt from node_modules.");
    process.exit(2);
  }
}

function sqlString(val) {
  if (val === null || val === undefined) return "NULL";
  return "'" + String(val).replace(/'/g, "''") + "'";
}

function runSqliteJson(sql) {
  const out = execFileSync("sqlite3", ["-json", dbPath, sql], { encoding: "utf8" }).trim();
  return out ? JSON.parse(out) : [];
}

function runSqliteExec(sql) {
  execFileSync("sqlite3", [dbPath, sql], { encoding: "utf8" });
}

if (!fs.existsSync(dbPath)) {
  console.error("ERROR: SQLite database does not exist at " + dbPath);
  process.exit(3);
}

// 1. Discover tables dynamically (no guessed schema)
const tables = runSqliteJson(
  "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name;"
).map(r => r.name);

if (tables.length === 0) {
  console.error("ERROR: database.db contains no user tables.");
  process.exit(4);
}

// Locate the users table
const userTableCandidates = ["users", "user", "accounts", "account"];
let userTable = tables.find(t => userTableCandidates.includes(t.toLowerCase()));
if (!userTable) {
  userTable = tables.find(t => t.toLowerCase().includes("user"));
}
if (!userTable) {
  console.error("ERROR: Could not automatically identify users table. Found tables: " + tables.join(", "));
  process.exit(5);
}

// 2. Inspect actual columns
const colsInfo = runSqliteJson(`PRAGMA table_info("${userTable.replace(/"/g, '""')}");`);
const cols = colsInfo.map(c => c.name);
const findCol = (names) => cols.find(c => names.includes(c.toLowerCase()));

const usernameCol = findCol(["username", "user_name", "name", "login"]);
const emailCol = findCol(["email", "mail", "email_address"]);
const passwordCol = findCol(["password", "password_hash", "passhash", "pass", "hash"]);
const roleCol = findCol(["role", "user_role", "account_role"]);
const isAdminCol = findCol(["is_admin", "isadmin", "admin"]);
const statusCol = findCol(["status", "account_status"]);

if (!usernameCol || !passwordCol) {
  console.error(
    `ERROR: Table "${userTable}" is missing expected username/password columns. Columns found: ${cols.join(", ")}`
  );
  process.exit(6);
}

const qt = `"${userTable.replace(/"/g, '""')}"`;
const hash = bcrypt.hashSync(password, 10);

// 3. Check for existing admin rows (avoid duplicates)
const existingWhere = emailCol
  ? `LOWER("${usernameCol}") = LOWER(${sqlString(username)}) OR LOWER("${emailCol}") = LOWER(${sqlString(email)})`
  : `LOWER("${usernameCol}") = LOWER(${sqlString(username)})`;

const existingRows = runSqliteJson(`SELECT * FROM ${qt} WHERE ${existingWhere};`);

if (existingRows.length > 0) {
  const pkCol = (colsInfo.find(c => c.pk === 1) || {}).name || usernameCol;
  // Determine role value matching existing admin style if present
  let roleVal = targetRole;
  const currentRole = roleCol ? existingRows[0][roleCol] : null;
  if (typeof currentRole === "string" && currentRole.toLowerCase().includes("admin")) {
    roleVal = currentRole;
  }

  const sets = [`"${passwordCol}" = ${sqlString(hash)}`];
  if (emailCol) sets.push(`"${emailCol}" = ${sqlString(email)}`);
  if (roleCol) sets.push(`"${roleCol}" = ${sqlString(roleVal)}`);
  if (isAdminCol) sets.push(`"${isAdminCol}" = 1`);
  if (statusCol && typeof existingRows[0][statusCol] === "string") {
    sets.push(`"${statusCol}" = 'active'`);
  }

  const firstId = existingRows[0][pkCol];
  runSqliteExec(`UPDATE ${qt} SET ${sets.join(", ")} WHERE "${pkCol}" = ${sqlString(firstId)};`);
  console.log(`ACTION=updated TABLE=${userTable} MATCHED=${existingRows.length}`);
} else {
  const insertCols = [usernameCol, passwordCol];
  const insertVals = [sqlString(username), sqlString(hash)];
  if (emailCol) {
    insertCols.push(emailCol);
    insertVals.push(sqlString(email));
  }
  if (roleCol) {
    insertCols.push(roleCol);
    insertVals.push(sqlString(targetRole));
  }
  if (isAdminCol) {
    insertCols.push(isAdminCol);
    insertVals.push("1");
  }
  if (statusCol) {
    insertCols.push(statusCol);
    insertVals.push("'active'");
  }
  const colList = insertCols.map(c => `"${c}"`).join(", ");
  runSqliteExec(`INSERT INTO ${qt} (${colList}) VALUES (${insertVals.join(", ")});`);
  console.log(`ACTION=created TABLE=${userTable}`);
}

// 4. Verify stored hash matches password using bcryptjs (never plaintext)
const verifyRows = runSqliteJson(
  `SELECT "${usernameCol}" AS u, "${passwordCol}" AS p${emailCol ? `, "${emailCol}" AS e` : ""} FROM ${qt} WHERE LOWER("${usernameCol}") = LOWER(${sqlString(username)}) LIMIT 1;`
);
if (verifyRows.length !== 1) {
  console.error("ERROR: Failed to read back administrator account after provisioning.");
  process.exit(7);
}
const storedHash = verifyRows[0].p;
if (!storedHash || storedHash === password || !bcrypt.compareSync(password, storedHash)) {
  console.error("ERROR: Stored password hash verification failed.");
  process.exit(8);
}
console.log("VERIFIED=true");
JSEOF

  ADMIN_OUT="$("${SUDO[@]}" "$NODE_BIN" "$WORK_DIR/provision_admin.js" \
    "$INSTALL_DIR" "$DB_FILE" "$ADMIN_USERNAME" "$ADMIN_EMAIL" "$ADMIN_PASSWORD" "$ADMIN_ROLE" 2>&1)" || {
      printf "%s\n" "$ADMIN_OUT" >&2
      fail "Administrator provisioning failed. Inspect the schema output above and update the admin account manually."
      exit 1
    }

  "${SUDO[@]}" chown "${SERVICE_USER}:${SERVICE_USER}" "$DB_FILE"
  "${SUDO[@]}" chmod 600 "$DB_FILE"
  rm -f "$WORK_DIR/provision_admin.js"

  # Restart service so app picks up the updated database cleanly
  "${SUDO[@]}" systemctl start "$SERVICE_NAME"
  ADMIN_STATUS="verified (${ADMIN_OUT//$'\n'/, })"
  ok "Administrator account configured and bcrypt hash verified."
fi

# -----------------------------------------------------------------------------
# 13. Final Health Verification
# -----------------------------------------------------------------------------
step "Verifying Atyro Panel service and HTTP response"

HEALTH_OK=0
HTTP_CODE="000"
for i in $(seq 1 20); do
  if ! systemctl is-active --quiet "$SERVICE_NAME"; then
    fail "$SERVICE_NAME is not running after final restart."
    exit 1
  fi
  HTTP_CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://127.0.0.1:${PANEL_PORT}/" || echo 000)"
  if [[ "$HTTP_CODE" =~ ^(200|301|302|303|307|308|401)$ ]]; then
    HEALTH_OK=1
    break
  fi
  sleep 1
done

if (( HEALTH_OK != 1 )); then
  fail "Health check failed on http://127.0.0.1:${PANEL_PORT}/ (last HTTP status: ${HTTP_CODE})."
  exit 1
fi
ok "Panel is responding on port ${PANEL_PORT} (HTTP ${HTTP_CODE})."

# Detect primary server IP for display
SERVER_IP="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
SERVER_IP="${SERVER_IP:-YOUR_SERVER_IP}"
SERVICE_STATE="$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || echo unknown)"
SERVICE_ENABLED="$(systemctl is-enabled "$SERVICE_NAME" 2>/dev/null || echo unknown)"

# -----------------------------------------------------------------------------
# 14. Completion Summary
# -----------------------------------------------------------------------------
printf "\n%b━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━%b\n" "${GREEN}${BOLD}" "$RESET"
printf "%b  ✔ ATYRO PANEL INSTALLATION COMPLETE%b\n" "${GREEN}${BOLD}" "$RESET"
printf "%b━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━%b\n" "${GREEN}${BOLD}" "$RESET"
printf "  %bStatus:%b             %s (service: %s, boot: %s)\n" "$WHITE" "$RESET" "Running" "$SERVICE_STATE" "$SERVICE_ENABLED"
printf "  %bPanel URL:%b          http://%s:%s\n" "$WHITE" "$RESET" "$SERVER_IP" "$PANEL_PORT"
printf "  %bPort:%b               %s\n" "$WHITE" "$RESET" "$PANEL_PORT"
printf "  %bInstall Directory:%b  %s\n" "$WHITE" "$RESET" "$INSTALL_DIR"
printf "  %bRepository Version:%b %s\n" "$WHITE" "$RESET" "$REPO_VERSION"
printf "  %bNode.js / npm:%b      %s / %s\n" "$WHITE" "$RESET" "$NODE_VERSION" "$NPM_VERSION"
printf "  %bService User:%b       %s\n" "$WHITE" "$RESET" "$SERVICE_USER"
printf "  %bDatabase:%b           %s (chmod 600)\n" "$WHITE" "$RESET" "$DB_FILE"
printf "  %bEnvironment File:%b   %s (chmod 600, SESSION_SECRET generated)\n" "$WHITE" "$RESET" "$ENV_FILE"
printf "\n%bDefault Administrator Credentials%b\n" "${ORANGE}${BOLD}" "$RESET"
printf "  %bUsername:%b           %s\n" "$WHITE" "$RESET" "$ADMIN_USERNAME"
printf "  %bEmail:%b              %s\n" "$WHITE" "$RESET" "$ADMIN_EMAIL"
printf "  %bPassword:%b           %s\n" "$WHITE" "$RESET" "$ADMIN_PASSWORD"
printf "  %bRole:%b               %s\n" "$WHITE" "$RESET" "Administrator"
printf "  %bProvisioning:%b       %s\n" "$WHITE" "$RESET" "$ADMIN_STATUS"
printf "\n%bSecurity Reminder%b\n" "${RED}${BOLD}" "$RESET"
printf "  • CHANGE the default administrator password immediately after first login.\n"
printf "  • Put the panel behind an HTTPS reverse proxy (Nginx/Caddy) before public exposure.\n"
printf "  • Keep database.db, .env, and test.env private (not web-accessible).\n"
printf "\n%bRemote Node Architecture Notice%b\n" "${YELLOW}${BOLD}" "$RESET"
printf "  • Atyro Panel uses a remote-node architecture for Minecraft server operations.\n"
printf "  • Live Minecraft server management, console, and file operations require a\n"
printf "    configured remote node agent connected to this panel.\n"
printf "\n%bService Management Commands%b\n" "${CYAN}${BOLD}" "$RESET"
printf "  View logs:    sudo journalctl -u %s -f\n" "$SERVICE_NAME"
printf "  App log:      sudo tail -f %s/logs/latest.log\n" "$INSTALL_DIR"
printf "  Restart:      sudo systemctl restart %s\n" "$SERVICE_NAME"
printf "  Stop:         sudo systemctl stop %s\n" "$SERVICE_NAME"
printf "  Status:       sudo systemctl status %s\n" "$SERVICE_NAME"
printf "%b━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━%b\n\n" "${GREEN}${BOLD}" "$RESET"