#!/usr/bin/env bash
#
# HEARTS360 Toolkit - one-command installer
#
# ---------------------------------------------------------------------------
# HOW TO RUN THIS - copy one line into Terminal
# ---------------------------------------------------------------------------
#
# Install (while the installer lives on the test-toolkit-installer branch):
#
#   curl -fsSL https://raw.githubusercontent.com/simpledotorg/h360tk_demo/test-toolkit-installer/install.sh | bash
#
# Install (use this once the installer is merged into the main branch):
#
#   curl -fsSL https://raw.githubusercontent.com/simpledotorg/h360tk_demo/main/install.sh | bash
#
# Remove everything it installed:
#
#   curl -fsSL https://raw.githubusercontent.com/simpledotorg/h360tk_demo/main/install.sh | bash -s -- --uninstall
#
# Note: GitHub caches raw files for about 5 minutes. Just pushed a change and
# want it immediately? Put the commit id in place of the branch name:
#
#   curl -fsSL https://raw.githubusercontent.com/simpledotorg/h360tk_demo/<commit-sha>/install.sh | bash
#
# Options (add after "bash -s --"):
#   --dry-run       show every step without changing anything
#   --uninstall     stop the toolkit and delete what was installed
#   --dir <path>    install somewhere other than ~/h360tk_demo
#   --ref <branch>  install a branch other than main
#   --no-open       do not open the dashboard in the browser at the end
#   -h, --help      full list
#
# ---------------------------------------------------------------------------
# Supports: macOS 11+ (Intel and Apple Silicon), Ubuntu/Debian/Amazon Linux/RHEL.
# Written for bash 3.2 so it runs on a stock macOS with no extra tools.
#
set -euo pipefail

REPO_OWNER="simpledotorg"
REPO_NAME="h360tk_demo"
REF="main"
INSTALL_DIR="${HOME}/h360tk_demo"
LOG_FILE="${TMPDIR:-/tmp}/h360tk-install-$(date +%Y%m%d-%H%M%S).log"

DRY_RUN=0
DO_UNINSTALL=0
OPEN_BROWSER=1
FIX_ENV=1
READY_TIMEOUT=900

GRAFANA_PORT=3000
REQUIRED_PORTS="3000 5050 8080 8090 2022 2121"
DASHBOARD_PATH="/d/heart360_showcase/hypertension-and-diabetes-program"
# The only service built locally. It must end up amd64 like the published images,
# otherwise "docker compose up" refuses to start it on an Apple Silicon Mac.
SFTPGO_IMAGE="h360tk-sftpgo:local"
SFTPGO_DOCKERFILE="Dockerfile.sftpgo"
SFTPGO_INGEST_PATH="/scripts/ingest_file_h360tk.py"
SFTPGO_OVERRIDE="docker-compose.override.yml"
# Pinned base image for the local build. ":latest" would let the same installer
# produce a different image on two machines, or break with no change here.
SFTPGO_BASE_VERSION="v2.7.6"
# The six published images exist only for amd64.
TARGET_PLATFORM="linux/amd64"
# Filled in at run time: the platform sftpgo is actually built for.
SFTPGO_PLATFORM=""

# Filled in by detect_platform / size_vm
PLATFORM=""; ARCH=""; APPLE_SILICON=0; TRANSLATED=0; MACOS_MAJOR=0; MACOS_VER=""; DISTRO=""
VM_CPU=2; VM_MEM=4; VM_DISK=60; COLIMA_MODE=""

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
  C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_BLUE=$'\033[34m'
else
  C_RESET=""; C_BOLD=""; C_DIM=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""
fi

TOTAL_STEPS=9
STEP_NUM=0
log()   { printf '%s\n' "$*" >> "$LOG_FILE" 2>/dev/null || true; }
step()  { STEP_NUM=$((STEP_NUM+1)); printf '\n%s[%d/%d]%s %s%s%s\n' "$C_BLUE" "$STEP_NUM" "$TOTAL_STEPS" "$C_RESET" "$C_BOLD" "$*" "$C_RESET"; log "=== STEP $STEP_NUM: $* ==="; }
info()  { printf '      %s\n' "$*"; log "INFO: $*"; }
ok()    { printf '      %s+%s %s\n' "$C_GREEN" "$C_RESET" "$*"; log "OK: $*"; }
warn()  { printf '      %s!%s %s\n' "$C_YELLOW" "$C_RESET" "$*"; log "WARN: $*"; }
die() {
  printf '\n%s  FAILED: %s%s\n' "$C_RED" "$*" "$C_RESET" >&2
  log "FATAL: $*"
  if [ -s "$LOG_FILE" ]; then
    printf '\n  %s--- last lines of the log -------------------------------%s\n' "$C_DIM" "$C_RESET" >&2
    tail -15 "$LOG_FILE" | sed 's/^/  /' >&2
    printf '  %s---------------------------------------------------------%s\n' "$C_DIM" "$C_RESET" >&2
  fi
  printf '\n      Full log: %s\n\n' "$LOG_FILE" >&2
  exit 1
}

run() {
  log "RUN: $*"
  if [ "$DRY_RUN" = "1" ]; then
    printf '      %s$ %s%s\n' "$C_DIM" "$*" "$C_RESET"
    return 0
  fi
  "$@" >>"$LOG_FILE" 2>&1
}

# Some installs (casks) ask for a password. When this script is piped into bash,
# stdin is the script itself, so the prompt must come from the terminal.
run_tty() {
  log "RUN(tty): $*"
  if [ "$DRY_RUN" = "1" ]; then
    printf '      %s$ %s%s\n' "$C_DIM" "$*" "$C_RESET"
    return 0
  fi
  # /dev/tty can exist yet be unusable (cron, CI, nested pipes) - probe it.
  if ( : </dev/tty ) 2>/dev/null; then
    "$@" </dev/tty >>"$LOG_FILE" 2>&1
  else
    "$@" >>"$LOG_FILE" 2>&1
  fi
}

# Long jobs run through this so the user can see something happening.
run_live() {
  log "RUN(live): $*"
  if [ "$DRY_RUN" = "1" ]; then
    printf '      %s$ %s%s\n' "$C_DIM" "$*" "$C_RESET"
    return 0
  fi
  local rc
  printf '\n'
  # pipefail is on, so a failure in "$@" propagates through tee.
  "$@" 2>&1 | tee -a "$LOG_FILE"
  rc=$?
  printf '\n'
  return "$rc"
}

# docker compose inside the install folder, safe in dry-run.
compose() {
  if [ "$DRY_RUN" = "1" ]; then
    printf '      %s$ (cd %s && docker compose %s)%s\n' "$C_DIM" "$INSTALL_DIR" "$*" "$C_RESET"
    return 0
  fi
  ( cd "$INSTALL_DIR" && run_live docker compose "$@" )
}

# "4m12s" from a number of seconds.
fmt_secs() {
  if [ "$1" -lt 60 ]; then printf '%ss' "$1"; else printf '%dm%02ds' "$(($1/60))" "$(($1%60))"; fi
}

usage() {
  cat <<USAGE
HEARTS360 Toolkit installer

  --dry-run        Show every command without running anything
  --uninstall      Stop and remove the toolkit
  --dir PATH       Install location (default: ${INSTALL_DIR})
  --ref REF        Branch or tag to install (default: ${REF})
  --no-open        Do not open the browser at the end
  --no-env-fix     Never modify .env
  -h, --help       Show this message

When piped, pass options after --   e.g.  curl ... | bash -s -- --dry-run
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --uninstall) DO_UNINSTALL=1; TOTAL_STEPS=2 ;;
    --dir) INSTALL_DIR="${2:-}"; shift ;;
    --ref) REF="${2:-}"; shift ;;
    --no-open) OPEN_BROWSER=0 ;;
    --no-env-fix) FIX_ENV=0 ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'Unknown option: %s\n' "$1" >&2; usage; exit 1 ;;
  esac
  shift
done

banner() {
  printf '\n%s===========================================================%s\n' "$C_BOLD" "$C_RESET"
  printf '%s   HEARTS360 Toolkit installer%s\n' "$C_BOLD" "$C_RESET"
  printf '%s===========================================================%s\n' "$C_BOLD" "$C_RESET"
  if [ "$DRY_RUN" = "1" ]; then
    printf '%s   DRY RUN - nothing on this computer will be changed%s\n' "$C_YELLOW" "$C_RESET"
  fi
  printf '\n  Install to : %s\n  Version    : %s\n  Log file   : %s\n' "$INSTALL_DIR" "$REF" "$LOG_FILE"
}

# ------------------------------------------------------------- 1. platform --
detect_platform() {
  ARCH="$(uname -m)"
  case "$(uname -s)" in
    Darwin)
      PLATFORM="macos"
      MACOS_VER="$(sw_vers -productVersion 2>/dev/null || echo 0)"
      MACOS_MAJOR="$(printf '%s' "$MACOS_VER" | cut -d. -f1)"
      # Ask the hardware, not uname: a terminal opened "using Rosetta" makes
      # uname -m report x86_64 even on an Apple Silicon Mac.
      if [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = "1" ]; then
        APPLE_SILICON=1
      else
        case "$ARCH" in arm64) APPLE_SILICON=1 ;; *) APPLE_SILICON=0 ;; esac
      fi
      TRANSLATED="$(sysctl -n sysctl.proc_translated 2>/dev/null || echo 0)"
      if [ "$APPLE_SILICON" = "1" ]; then
        info "macOS ${MACOS_VER} - Apple Silicon"
        if [ "$TRANSLATED" = "1" ] || [ "$ARCH" = "x86_64" ]; then
          warn "This terminal is running under Rosetta (uname says ${ARCH})."
          warn "Using the real Apple Silicon setup anyway."
        fi
      else
        info "macOS ${MACOS_VER} - Intel (${ARCH})"
      fi
      if [ "$MACOS_MAJOR" -lt 11 ] 2>/dev/null; then
        die "macOS ${MACOS_VER} is too old. macOS 11 (Big Sur) or newer is required."
      fi
      ;;
    Linux)
      PLATFORM="linux"
      if [ -f /etc/os-release ]; then . /etc/os-release; DISTRO="${ID:-unknown}"; else DISTRO="unknown"; fi
      info "Linux (${DISTRO}) on ${ARCH}"
      ;;
    *) die "Unsupported system: $(uname -s). Windows needs install.ps1 instead." ;;
  esac
}

# Choose VM size from the real machine, so small Macs are not over-committed.
size_vm() {
  local total_gb cpus free_gb
  if [ "$PLATFORM" = "macos" ]; then
    total_gb=$(( $(sysctl -n hw.memsize 2>/dev/null || echo 8589934592) / 1073741824 ))
    cpus="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
    free_gb="$(df -g "${HOME}" 2>/dev/null | awk 'NR==2 {print $4}')"
  else
    total_gb="$(free -g 2>/dev/null | awk 'NR==2 {print $2}')"; [ -n "$total_gb" ] || total_gb=8
    cpus="$(nproc 2>/dev/null || echo 4)"
    free_gb="$(df -BG "${HOME}" 2>/dev/null | awk 'NR==2 {gsub(/G/,"",$4); print $4}')"
  fi
  [ -n "$free_gb" ] || free_gb=60

  VM_MEM=$(( total_gb / 2 )); [ "$VM_MEM" -lt 4 ] && VM_MEM=4; [ "$VM_MEM" -gt 8 ] && VM_MEM=8
  VM_CPU=$(( cpus / 2 ));     [ "$VM_CPU" -lt 2 ] && VM_CPU=2; [ "$VM_CPU" -gt 4 ] && VM_CPU=4
  VM_DISK=$(( free_gb - 5 )); [ "$VM_DISK" -gt 60 ] && VM_DISK=60

  if [ "$total_gb" -lt 8 ] 2>/dev/null; then
    warn "This Mac has ${total_gb} GB RAM. The toolkit runs 7 containers and may be slow."
  fi
  ok "Machine: ${total_gb} GB RAM, ${cpus} CPUs -> VM sized ${VM_MEM} GB / ${VM_CPU} CPU / ${VM_DISK} GB"
}

check_not_root() {
  if [ "$(id -u)" = "0" ] && [ "$PLATFORM" = "macos" ]; then
    die "Do not run this with sudo on macOS. Run it as your normal user."
  fi
}

check_disk() {
  local avail
  if [ "$PLATFORM" = "macos" ]; then
    avail="$(df -g "${HOME}" 2>/dev/null | awk 'NR==2 {print $4}')"
  else
    avail="$(df -BG "${HOME}" 2>/dev/null | awk 'NR==2 {gsub(/G/,"",$4); print $4}')"
  fi
  if [ -n "$avail" ] && [ "$avail" -lt 12 ] 2>/dev/null; then
    die "Only ${avail} GB free disk space. About 12 GB is needed."
  fi
  ok "Disk space free: ${avail:-unknown} GB"
}

check_network() {
  if ! curl -fsS --max-time 20 -o /dev/null "https://codeload.github.com" 2>/dev/null; then
    die "Cannot reach github.com. Check internet access, proxy or firewall."
  fi
  ok "Internet reachable"
}

# ---------------------------------------------------------------- 2. ports --
port_in_use() {
  if command -v lsof >/dev/null 2>&1; then
    lsof -nP -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1
  elif command -v ss >/dev/null 2>&1; then
    ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$1\$"
  else
    return 1
  fi
}

check_ports() {
  local busy="" p holder
  for p in $REQUIRED_PORTS; do
    if port_in_use "$p"; then busy="${busy} ${p}"; fi
  done
  if [ -n "$busy" ]; then
    warn "These ports are already in use:${busy}"
    for p in $busy; do
      if command -v lsof >/dev/null 2>&1; then
        holder="$(lsof -nP -iTCP:"$p" -sTCP:LISTEN 2>/dev/null | awk 'NR==2 {print $1}')"
        [ -n "$holder" ] && info "  port ${p} is used by: ${holder}"
      fi
    done
    die "Stop whatever is using those ports, then run this installer again."
  fi
  ok "All required ports are free (${REQUIRED_PORTS})"
}

# -------------------------------------------------------------- 3. runtime --
docker_working() { command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; }

ensure_rosetta() {
  [ "$APPLE_SILICON" = "1" ] || return 0
  if /usr/bin/pgrep -q oahd 2>/dev/null || [ -d /Library/Apple/usr/libexec/oah ]; then
    ok "Rosetta 2 already installed"
    return 0
  fi
  info "Installing Rosetta 2 (needed to run the toolkit's Intel images)"
  if [ "$DRY_RUN" = "1" ]; then
    printf '      %s$ softwareupdate --install-rosetta --agree-to-license%s\n' "$C_DIM" "$C_RESET"
  else
    softwareupdate --install-rosetta --agree-to-license >>"$LOG_FILE" 2>&1 \
      || warn "Rosetta install did not complete; will fall back to slower emulation"
  fi
}

# Homebrew cannot install anything without Xcode command line tools.
ensure_xcode_clt() {
  if xcode-select -p >/dev/null 2>&1; then
    ok "Xcode command line tools present"
    return 0
  fi
  info "Xcode command line tools are missing - a dialog will appear, click Install"
  info "(if you dismiss it, the installer switches to Docker Desktop instead)"
  if [ "$DRY_RUN" = "1" ]; then
    printf '      %s$ xcode-select --install%s\n' "$C_DIM" "$C_RESET"
    return 0
  fi
  xcode-select --install >>"$LOG_FILE" 2>&1 || true
  local waited=0 limit="${H360TK_CLT_TIMEOUT:-600}"
  printf '      Waiting up to %s minutes for the command line tools' "$((limit/60))"
  while [ "$waited" -lt "$limit" ]; do
    if xcode-select -p >/dev/null 2>&1; then printf '\n'; ok "Xcode command line tools installed"; return 0; fi
    printf '.'; sleep 10; waited=$((waited+10))
  done
  printf '\n'
  warn "Xcode command line tools were not installed in time"
  return 1
}

install_homebrew() {
  if command -v brew >/dev/null 2>&1; then ok "Homebrew already installed"; return 0; fi
  # Homebrew may be installed but not on PATH yet (common on a fresh Mac).
  local p
  for p in /opt/homebrew/bin/brew /usr/local/bin/brew; do
    if [ -x "$p" ]; then eval "$("$p" shellenv)"; ok "Found Homebrew at ${p}"; return 0; fi
  done
  info "Installing Homebrew - macOS will ask for your password"
  if [ "$DRY_RUN" = "1" ]; then
    printf '      %s$ /bin/bash -c "$(curl -fsSL .../Homebrew/install/HEAD/install.sh)"%s\n' "$C_DIM" "$C_RESET"
    return 0
  fi
  if [ -t 0 ]; then
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)" \
      || return 1
  elif ( : </dev/tty ) 2>/dev/null; then
    # Piped into bash, so stdin is the script itself: take the password from the terminal.
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)" </dev/tty \
      || return 1
  else
    warn "No terminal available to install Homebrew"
    return 1
  fi
  for p in /opt/homebrew/bin/brew /usr/local/bin/brew; do
    [ -x "$p" ] && eval "$("$p" shellenv)" && break
  done
  command -v brew >/dev/null 2>&1 || return 1
  ok "Homebrew ready"
}

link_compose_plugin() {
  # Homebrew does not register docker-compose as a CLI plugin; 'docker compose' fails without it.
  local plugin_dir="${HOME}/.docker/cli-plugins" prefix target
  run mkdir -p "$plugin_dir"
  prefix="$( (brew --prefix 2>/dev/null) || true )"
  [ -n "$prefix" ] || prefix="/opt/homebrew"
  target="${prefix}/opt/docker-compose/bin/docker-compose"
  if [ -f "$target" ] || [ "$DRY_RUN" = "1" ]; then
    run ln -sfn "$target" "${plugin_dir}/docker-compose"
    ok "Registered 'docker compose' plugin"
  else
    warn "docker-compose binary not found at ${target}"
  fi
}

start_colima() {
  # Already running?
  if colima status >/dev/null 2>&1; then
    ok "Colima is already running"
    return 0
  fi
  if [ "$APPLE_SILICON" = "1" ]; then
    if [ "$MACOS_MAJOR" -ge 13 ] 2>/dev/null; then
      COLIMA_MODE="Apple Virtualization + Rosetta (fast)"
      info "Starting Colima with ${COLIMA_MODE}"
      if run_live colima start --vm-type=vz --vz-rosetta --cpu "$VM_CPU" --memory "$VM_MEM" --disk "$VM_DISK"; then
        return 0
      fi
      warn "Rosetta mode failed - falling back to Intel emulation"
    fi
    COLIMA_MODE="x86_64 emulation (slower, works on macOS 11-12)"
    info "Starting Colima with ${COLIMA_MODE}"
    run_live colima start --arch x86_64 --cpu "$VM_CPU" --memory "$VM_MEM" --disk "$VM_DISK" \
      || return 1
  else
    COLIMA_MODE="native Intel"
    info "Starting Colima (${COLIMA_MODE})"
    run_live colima start --cpu "$VM_CPU" --memory "$VM_MEM" --disk "$VM_DISK" \
      || return 1
  fi
}

# Colima tells the docker CLI where to find it by creating a docker "context".
# If Colima was already running BEFORE the docker CLI was installed, that never
# happened, so docker talks to nothing even though the VM is up. Repair it here
# rather than failing with a confusing message.
connect_docker_to_colima() {
  local sock
  if [ "$DRY_RUN" = "1" ]; then
    printf '      %s$ docker context use colima%s\n' "$C_DIM" "$C_RESET"
    return 0
  fi
  command -v colima >/dev/null 2>&1 || return 1
  if docker_working; then return 0; fi

  info "Colima is up but Docker cannot reach it yet - connecting them"
  if docker context use colima >>"$LOG_FILE" 2>&1; then
    if docker_working; then ok "Docker is connected to Colima"; return 0; fi
  fi

  info "Restarting Colima so it re-registers with Docker"
  run_live colima restart || true
  if docker_working; then ok "Docker is connected to Colima"; return 0; fi

  # Last resort: point this run straight at Colima's socket.
  sock="${HOME}/.colima/default/docker.sock"
  if [ -S "$sock" ]; then
    export DOCKER_HOST="unix://${sock}"
    log "Falling back to DOCKER_HOST=${DOCKER_HOST}"
    if docker_working; then ok "Docker is connected to Colima"; return 0; fi
  fi
  return 1
}

# Start Colima AND prove docker can actually talk to it. Starting is not enough:
# that was the whole bug - "colima status" said yes while "docker info" said no.
colima_runtime_ready() {
  if ! start_colima; then return 1; fi
  if [ "$DRY_RUN" = "1" ]; then return 0; fi
  if docker_working; then return 0; fi
  connect_docker_to_colima
}

# H360TK_DOCKER_APP exists so the test suite can point this elsewhere.
DOCKER_APP="${H360TK_DOCKER_APP:-/Applications/Docker.app}"
# H360TK_DMG_VOL exists only so the test suite can redirect the mounted volume.
DMG_VOL="${H360TK_DMG_VOL:-/Volumes/Docker}"
docker_desktop_installed() { [ -d "$DOCKER_APP" ]; }

# A previous failed run can leave the Intel build installed on an Apple Silicon
# Mac. Starting it never works - Docker refuses with a compatibility dialog.
# 'file' is used rather than lipo/otool: those are stubs that pop the Xcode dialog.
docker_app_matches_cpu() {
  local bin="${DOCKER_APP}/Contents/MacOS/Docker"
  [ -f "$bin" ] || return 1
  [ "$APPLE_SILICON" = "1" ] || return 0
  file "$bin" 2>/dev/null | grep -q 'arm64' && return 0
  return 1
}

remove_wrong_docker_app() {
  warn "The installed Docker Desktop is the Intel build, but this Mac is Apple Silicon."
  warn "Removing it and installing the correct Apple Silicon build."
  if [ "$DRY_RUN" = "1" ]; then
    printf '      %s$ sudo rm -rf %s%s\n' "$C_DIM" "$DOCKER_APP" "$C_RESET"
    return 0
  fi
  osascript -e 'quit app "Docker"' >/dev/null 2>&1 || true
  pkill -f 'Docker.app' 2>/dev/null || true
  sleep 2
  info "Your password is needed to remove the wrong Docker Desktop"
  if ( : </dev/tty ) 2>/dev/null; then sudo -v </dev/tty || return 1; else sudo -v || return 1; fi
  sudo rm -rf "$DOCKER_APP" >>"$LOG_FILE" 2>&1 || return 1
  ok "Removed the Intel build"
}

start_docker_desktop() {
  local waited=0
  info "Docker Desktop is installed - starting it"
  if [ "$DRY_RUN" = "1" ]; then
    printf '      %s$ open -a Docker%s\n' "$C_DIM" "$C_RESET"
    return 0
  fi
  # A freshly installed Docker Desktop has not linked its CLI yet, so make its
  # own copies reachable before polling.
  local d
  for d in "${DOCKER_APP}/Contents/Resources/bin" "${HOME}/.docker/bin" /usr/local/bin; do
    [ -d "$d" ] && case ":${PATH}:" in *":${d}:"*) : ;; *) PATH="${PATH}:${d}" ;; esac
  done
  export PATH
  open -a Docker >>"$LOG_FILE" 2>&1 || return 1
  printf '      Waiting for Docker Desktop to start'
  while [ "$waited" -lt 150 ]; do
    if docker info >/dev/null 2>&1; then printf '\n'; return 0; fi
    printf '.'; sleep 5; waited=$((waited+5))
  done
  printf '\n'
  return 1
}

# Install only what is genuinely missing. Installing 'docker' when Docker
# Desktop already provides it makes Homebrew fail on a symlink clash.
brew_install_missing() {
  local want="" pkg
  command -v colima >/dev/null 2>&1 || want="${want} colima"
  command -v docker >/dev/null 2>&1 || want="${want} docker"
  if ! docker compose version >/dev/null 2>&1; then
    [ -f "${HOME}/.docker/cli-plugins/docker-compose" ] || want="${want} docker-compose"
  fi
  if [ -z "$want" ]; then
    ok "Colima and the Docker tools are already present"
    return 0
  fi
  info "Installing:${want}"
  for pkg in $want; do
    if ! run_live brew install "$pkg"; then
      warn "brew reported a problem installing ${pkg} - checking if it works anyway"
    fi
  done
  if [ "$DRY_RUN" != "1" ]; then
    command -v colima >/dev/null 2>&1 || return 1
    command -v docker >/dev/null 2>&1 || return 1
  fi
  ok "Container tools ready"
}

# Intel Macs: Homebrew has no prebuilt colima/docker for recent macOS, so
# installing them would compile from source and fail. Docker Desktop ships a
# ready-made Intel build instead.
install_docker_desktop() {
  local url dmg
  if [ "${MACOS_MAJOR:-0}" -lt 14 ] 2>/dev/null; then
    warn "Docker Desktop needs macOS 14 or newer; this Mac runs ${MACOS_VER}."
    warn "Install an older Docker Desktop by hand, then re-run:"
    warn "  https://docs.docker.com/desktop/release-notes/"
    die "Unsupported macOS version for an automatic Docker Desktop install."
  fi

  if [ "$APPLE_SILICON" = "1" ]; then
    url="https://desktop.docker.com/mac/main/arm64/Docker.dmg"
  else
    url="https://desktop.docker.com/mac/main/amd64/Docker.dmg"
  fi
  dmg="${TMPDIR:-/tmp}/H360TK-Docker.dmg"

  if docker_desktop_installed && ! docker_app_matches_cpu; then
    remove_wrong_docker_app || die "Remove /Applications/Docker.app by hand, then re-run."
  fi
  info "Installing Docker Desktop directly from Docker"
  info "(this avoids needing Homebrew or Xcode command line tools)"
  if [ "$DRY_RUN" = "1" ]; then
    printf '      %s$ curl -fL %s -o %s%s\n' "$C_DIM" "$url" "$dmg" "$C_RESET"
    printf '      %s$ sudo hdiutil attach %s%s\n' "$C_DIM" "$dmg" "$C_RESET"
    printf '      %s$ sudo "${DMG_VOL}/Docker.app/Contents/MacOS/install" --accept-license%s\n' "$C_DIM" "$C_RESET"
    return 0
  fi

  info "Downloading Docker Desktop (about 1.5 GB) - please wait"
  curl -fL --progress-bar "$url" -o "$dmg" || die "Could not download Docker Desktop from ${url}"

  info "macOS will now ask for your password to install Docker Desktop"
  printf '\n'
  # Authenticate once, on its own, so the password is never echoed.
  if ( : </dev/tty ) 2>/dev/null; then
    sudo -v </dev/tty || { rm -f "$dmg"; die "Password was not accepted."; }
  else
    sudo -v || { rm -f "$dmg"; die "Password was not accepted."; }
  fi
  sudo hdiutil attach "$dmg" -nobrowse -quiet \
    || { rm -f "$dmg"; die "Could not open the Docker Desktop installer image."; }
  if ! sudo "${DMG_VOL}/Docker.app/Contents/MacOS/install" --accept-license --user="$(whoami)" >>"$LOG_FILE" 2>&1; then
    sudo hdiutil detach "$DMG_VOL" -quiet 2>/dev/null || true
    rm -f "$dmg"
    die "Docker Desktop installation did not complete."
  fi
  sudo hdiutil detach "$DMG_VOL" -quiet 2>/dev/null || true
  rm -f "$dmg"
  printf '\n'
  ok "Docker Desktop installed"

  start_docker_desktop || die "Docker Desktop installed but would not start. Open it from Applications, then re-run this installer."
  ok "Docker Desktop is running"
}

# Colima is free and light, but needs Homebrew + Xcode tools. If any of that is
# missing or fails, Docker Desktop's .dmg needs nothing but curl and sudo.
try_colima_route() {
  ensure_xcode_clt   || { warn "Xcode command line tools unavailable"; return 1; }
  install_homebrew   || { warn "Homebrew unavailable"; return 1; }
  ensure_rosetta
  brew_install_missing || { warn "Could not install Colima via Homebrew"; return 1; }
  docker compose version >/dev/null 2>&1 || link_compose_plugin
  colima_runtime_ready || { warn "Colima started but Docker could not connect to it"; return 1; }
  return 0
}

install_runtime_macos() {
  if [ "$APPLE_SILICON" = "1" ]; then
    info "Apple Silicon - setting up Colima (free, no licence needed)"
    if try_colima_route && { [ "$DRY_RUN" = "1" ] || docker_working; }; then
      ok "Container runtime is running"
      return 0
    fi
    warn "Colima could not be set up - using Docker Desktop instead"
  else
    info "Intel Mac - Colima has no prebuilt Intel build for macOS ${MACOS_VER}"
  fi
  install_docker_desktop
}

install_runtime_linux() {
  info "Installing Docker Engine"
  if [ "$DISTRO" = "amzn" ]; then
    run sudo dnf install -y docker || die "Docker install failed"
    run sudo systemctl enable --now docker || true
  else
    if [ "$DRY_RUN" = "1" ]; then
      printf '      %s$ curl -fsSL https://get.docker.com | sudo sh%s\n' "$C_DIM" "$C_RESET"
    else
      curl -fsSL https://get.docker.com -o /tmp/get-docker.sh || die "Could not download Docker installer"
      sudo sh /tmp/get-docker.sh >>"$LOG_FILE" 2>&1 || die "Docker install failed. See ${LOG_FILE}"
    fi
    run sudo systemctl enable --now docker || true
  fi
  run sudo usermod -aG docker "$USER" || true
  warn "You may need to log out and back in before docker works without sudo"
  ok "Docker Engine installed"
}

ensure_runtime() {
  if docker_working; then
    ok "Docker is already installed and running"
    return 0
  fi
  if [ "$PLATFORM" = "macos" ]; then
    # Docker Desktop installed but not started is the most common case.
    if docker_desktop_installed; then
      if docker_app_matches_cpu; then
        if start_docker_desktop; then ok "Docker Desktop is running"; return 0; fi
        warn "Docker Desktop would not start - trying Colima"
      else
        remove_wrong_docker_app || warn "Could not remove the wrong Docker Desktop"
      fi
    fi
    if [ "$APPLE_SILICON" = "1" ] && command -v colima >/dev/null 2>&1; then
      info "Colima is installed - starting it and checking Docker can reach it"
      if colima_runtime_ready; then ok "Container runtime is running"; return 0; fi
      warn "Colima is running but Docker could not connect to it"
    fi
    install_runtime_macos
  else
    install_runtime_linux
  fi
  if [ "$DRY_RUN" != "1" ] && ! docker_working; then
    die "Docker is still not responding. Open a new terminal and run this installer again."
  fi
}

# ------------------------------------------------------------- 4. download --
download_toolkit() {
  local url keep_env tmp extracted
  url="https://codeload.github.com/${REPO_OWNER}/${REPO_NAME}/tar.gz/${REF}"
  if [ -d "$INSTALL_DIR" ]; then
    warn "${INSTALL_DIR} already exists - updating files, your uploaded data is kept"
  fi
  info "Downloading ${REPO_NAME} (${REF})"
  if [ "$DRY_RUN" = "1" ]; then
    printf '      %s$ curl -fsSL %s | tar xz%s\n' "$C_DIM" "$url" "$C_RESET"
    run mkdir -p "$INSTALL_DIR"
    ok "Toolkit files would be placed in ${INSTALL_DIR}"
    return 0
  fi
  tmp="$(mktemp -d)"
  curl -fsSL "$url" -o "${tmp}/src.tar.gz" || die "Download failed. Is the version '${REF}' correct?"
  tar xzf "${tmp}/src.tar.gz" -C "$tmp" || die "Could not unpack the download"
  extracted="$(find "$tmp" -maxdepth 1 -type d -name "${REPO_NAME}-*" | head -1)"
  [ -n "$extracted" ] || die "Unexpected archive contents"
  mkdir -p "$INSTALL_DIR"
  # An update must never silently wipe settings the user edited.
  keep_env=0
  if [ -f "${INSTALL_DIR}/.env" ]; then cp "${INSTALL_DIR}/.env" "${tmp}/keep.env"; keep_env=1; fi
  ( cd "$extracted" && tar cf - . ) | ( cd "$INSTALL_DIR" && tar xf - ) || die "Could not copy files"
  if [ "$keep_env" = "1" ]; then
    if cmp -s "${tmp}/keep.env" "${INSTALL_DIR}/.env"; then
      :
    else
      cp "${INSTALL_DIR}/.env" "${INSTALL_DIR}/.env.new"
      warn "Your existing .env was kept; the new default is saved as .env.new"
    fi
    cp "${tmp}/keep.env" "${INSTALL_DIR}/.env"
  fi
  rm -rf "$tmp"
  [ -f "${INSTALL_DIR}/docker-compose.yml" ] || die "docker-compose.yml is missing after download"
  ok "Toolkit files in ${INSTALL_DIR}"
}

prepare_dirs() {
  local d
  for d in .upload .export logs/sftpgo-ingest; do
    run mkdir -p "${INSTALL_DIR}/${d}"
  done
  ok "Created upload, export and log folders"
}

check_env_upload_target() {
  local env_file="$1" host
  grep -qE '^UPLOAD_PROTOCOL=sftp' "$env_file" 2>/dev/null || return 0
  host="$(grep -E '^SFTP_HOST=' "$env_file" | head -1 | cut -d= -f2 | tr -d '[:space:]')"
  warn "Exports are set to upload to remote host ${host}"
  info "  To keep everything local, set UPLOAD_PROTOCOL=local in ${env_file}"
}

prepare_env() {
  local env_file="${INSTALL_DIR}/.env" my_uid my_gid cur_uid cur_gid
  if [ "$DRY_RUN" = "1" ]; then info "Would check HOST_UID/HOST_GID match this machine"; return 0; fi
  if [ ! -f "$env_file" ]; then warn ".env not found - skipping"; return 0; fi
  # On macOS, DO NOT touch HOST_UID/HOST_GID.
  # Docker runs inside a Linux VM there, and the VM already maps bind-mounted
  # folders to the container's user - so matching ids buys nothing. Worse, the
  # sftpgo image keeps its database in /var/lib/sftpgo, owned by uid 1000. Set
  # the container's user to the Mac's own 501:20 and sftpgo cannot create its
  # database, crashes on startup, and port 8090 is dead.
  # Matching ids is only needed on Linux, where bind mounts keep real ids.
  if [ "$PLATFORM" = "macos" ]; then
    ok "Leaving HOST_UID/HOST_GID alone (macOS maps folder owners for you)"
    check_env_upload_target "$env_file"
    return 0
  fi
  my_uid="$(id -u)"; my_gid="$(id -g)"
  cur_uid="$(grep -E '^HOST_UID=' "$env_file" 2>/dev/null | head -1 | cut -d= -f2 | tr -d '[:space:]')"
  cur_gid="$(grep -E '^HOST_GID=' "$env_file" 2>/dev/null | head -1 | cut -d= -f2 | tr -d '[:space:]')"
  if [ "$cur_uid" = "$my_uid" ] && [ "$cur_gid" = "$my_gid" ]; then
    ok "HOST_UID/HOST_GID already match this machine (${my_uid}:${my_gid})"
  elif [ "$FIX_ENV" = "0" ]; then
    warn "HOST_UID/HOST_GID are ${cur_uid}:${cur_gid} but this user is ${my_uid}:${my_gid} - uploads may fail"
  else
    cp "$env_file" "${env_file}.bak"
    sed -i.tmp -E "s/^HOST_UID=.*/HOST_UID=${my_uid}/; s/^HOST_GID=.*/HOST_GID=${my_gid}/" "$env_file"
    rm -f "${env_file}.tmp"
    ok "Set HOST_UID=${my_uid} HOST_GID=${my_gid} (was ${cur_uid}:${cur_gid}, backup .env.bak)"
  fi
  check_env_upload_target "$env_file"
}

# The installer downloads the repository's main branch, which may still carry
# "drakkan/sftpgo:latest". Pin it here too, so every machine builds the same
# base image even before the Dockerfile change reaches main.
pin_sftpgo_base() {
  local f="${INSTALL_DIR}/${SFTPGO_DOCKERFILE}"
  [ -f "$f" ] || return 0
  grep -q 'drakkan/sftpgo:latest' "$f" 2>/dev/null || return 0
  if [ "$DRY_RUN" = "1" ]; then
    printf '      %s$ pin %s to drakkan/sftpgo:%s%s\n' "$C_DIM" "$SFTPGO_DOCKERFILE" "$SFTPGO_BASE_VERSION" "$C_RESET"
    return 0
  fi
  info "Pinning the SFTP base image to drakkan/sftpgo:${SFTPGO_BASE_VERSION}"
  sed -i.bak "s|drakkan/sftpgo:latest|drakkan/sftpgo:${SFTPGO_BASE_VERSION}|" "$f" \
    && rm -f "${f}.bak" \
    && log "Pinned ${f}"
}

# Which platform can this Docker daemon actually build for? Ask the daemon, not
# the Mac: Colima on macOS 11-12 runs an x86_64 VM on an arm64 Mac.
docker_server_platform() {
  local a
  a="$(docker version --format '{{.Server.Arch}}' 2>/dev/null || true)"
  case "$a" in
    amd64|arm64) printf 'linux/%s' "$a"; return 0 ;;
  esac
  if [ "$APPLE_SILICON" = "1" ]; then printf 'linux/arm64'; else printf 'linux/amd64'; fi
}

# sftpgo is built here, on this machine, so build it for THIS machine.
# Forcing linux/amd64 fails on Apple Silicon: Colima ships the old Docker
# builder, which cannot cross-build - it quietly fetches arm64 packages and
# then refuses to tag the result as amd64. Containers of different platforms
# run side by side happily, so there is nothing to gain by forcing it.
build_sftpgo() {
  if [ "$DRY_RUN" = "1" ]; then
    printf '      %s$ docker image rm -f %s%s\n' "$C_DIM" "$SFTPGO_IMAGE" "$C_RESET"
    printf '      %s$ (cd %s && docker build --platform <this machine> -t %s -f %s .)%s\n' \
      "$C_DIM" "$INSTALL_DIR" "$SFTPGO_IMAGE" "$SFTPGO_DOCKERFILE" "$C_RESET"
    return 0
  fi
  pin_sftpgo_base
  log "Removing any previous ${SFTPGO_IMAGE}"
  docker image rm -f "$SFTPGO_IMAGE" >>"$LOG_FILE" 2>&1 || true
  # DOCKER_DEFAULT_PLATFORM is amd64 for the published images; it must not leak
  # into this build, or the base image is pulled for the wrong platform.
  ( cd "$INSTALL_DIR" \
    && unset DOCKER_DEFAULT_PLATFORM \
    && run_live docker build \
      --platform "$SFTPGO_PLATFORM" \
      -t "$SFTPGO_IMAGE" \
      -f "$SFTPGO_DOCKERFILE" \
      --build-arg "INGEST_SCRIPT_PATH=${SFTPGO_INGEST_PATH}" \
      --build-arg "SFTPGO_VERSION=${SFTPGO_BASE_VERSION}" \
      . )
}

# Compose is run with DOCKER_DEFAULT_PLATFORM=linux/amd64 for the published
# images. Tell it that this one service is different, so it does not demand an
# amd64 sftpgo and refuse to start.
write_sftpgo_override() {
  local f="${INSTALL_DIR}/${SFTPGO_OVERRIDE}"
  if [ "$DRY_RUN" = "1" ]; then
    printf '      %s$ write %s (sftpgo platform: <this machine>)%s\n' "$C_DIM" "$f" "$C_RESET"
    return 0
  fi
  cat > "$f" <<EOF
# Written by install.sh - rewritten on every run, safe to delete.
# The published images are amd64-only, so the installer asks Compose for amd64.
# sftpgo is built on this machine instead, so it is pinned to this machine's
# own platform. Mixed-platform containers run together without a problem.
services:
  sftpgo:
    platform: ${SFTPGO_PLATFORM}
EOF
  log "Wrote ${f} pinning sftpgo to ${SFTPGO_PLATFORM}"
}

# Confirm the image we built is the platform we asked for, before starting it.
sftpgo_platform_ok() {
  local arch want
  if [ "$DRY_RUN" = "1" ]; then return 0; fi
  want="${SFTPGO_PLATFORM##*/}"
  arch="$(docker image inspect --format '{{.Architecture}}' "$SFTPGO_IMAGE" 2>/dev/null || echo unknown)"
  log "sftpgo image architecture: ${arch} (wanted ${want})"
  [ "$arch" = "$want" ]
}

# "docker compose up -d" succeeds even when a container starts and immediately
# crashes, so say plainly which services are not running and why. Without this
# a broken service is invisible until someone opens its page and finds nothing.
report_dead_services() {
  local dead svc n
  if [ "$DRY_RUN" = "1" ]; then return 0; fi
  # Give the containers a moment to crash, if they are going to.
  sleep "${H360TK_SETTLE:-5}"
  # grep exits 1 when every service is running, and pipefail would turn that
  # into a fatal error, so swallow it: an empty list is the good case.
  dead="$( ( cd "$INSTALL_DIR" \
    && docker compose ps --all --format '{{.Service}} {{.State}}' 2>/dev/null \
    | grep -v ' running$' | awk '{print $1}' | tr '\n' ' ' ) || true )"
  dead="$(printf '%s' "$dead" | sed 's/[[:space:]]*$//')"
  if [ -z "$dead" ]; then
    ok "All services are running"
    return 0
  fi
  warn "These services are NOT running: ${dead}"
  for svc in $dead; do
    info "  --- last lines from ${svc} ---"
    n=0
    ( cd "$INSTALL_DIR" && docker compose logs --tail 5 "$svc" 2>&1 ) | while IFS= read -r line; do
      n=$((n+1)); [ "$n" -le 5 ] || break
      printf '      %s%s%s\n' "$C_DIM" "$(printf '%s' "$line" | cut -c1-160)" "$C_RESET"
    done
    log "${svc} is not running"
  done
  warn "The rest of the toolkit is still usable; see ${LOG_FILE}"
}

# ---------------------------------------------------------------- 5. start --
start_stack() {
  # Every published image is amd64-only, so be explicit rather than letting Compose guess.
  export DOCKER_DEFAULT_PLATFORM=linux/amd64
  local t0 t1
  info "Downloading 6 container images, about 3 GB - progress shown below"
  info "This usually takes 5-20 minutes depending on your connection"
  t0=$(date +%s)
  compose pull || warn "Some images failed to download; continuing"
  t1=$(date +%s); ok "Images downloaded in $(fmt_secs $((t1-t0)))"

  SFTPGO_PLATFORM="$(docker_server_platform)"
  info "Building the SFTP upload service for ${SFTPGO_PLATFORM} (a few minutes)"
  info "This one is built here, so it is built for this machine's own chip"
  t0=$(date +%s)
  build_sftpgo || die "The SFTP upload service could not be built. See ${LOG_FILE}"
  sftpgo_platform_ok || die "The SFTP upload service was built for the wrong chip type. See ${LOG_FILE}"
  write_sftpgo_override
  t1=$(date +%s); ok "Build finished in $(fmt_secs $((t1-t0))) (${SFTPGO_PLATFORM})"

  info "Starting all 7 services"
  compose up -d || die "The toolkit could not start. See ${LOG_FILE}"
  ok "Containers started"
  report_dead_services
}

wait_until_ready() {
  local waited=0
  if [ "$DRY_RUN" = "1" ]; then info "Would wait for http://localhost:${GRAFANA_PORT}/api/health"; return 0; fi
  info "Grafana is starting up and connecting to the database"
  while [ "$waited" -lt "$READY_TIMEOUT" ]; do
    if curl -fsS --max-time 3 "http://localhost:${GRAFANA_PORT}/api/health" >/dev/null 2>&1; then
      printf '\r      Waiting for the dashboard... ready after %s        \n' "$(fmt_secs "$waited")"
      ok "Dashboard is responding"
      return 0
    fi
    printf '\r      Waiting for the dashboard... %s elapsed   ' "$(fmt_secs "$waited")"
    sleep 5; waited=$((waited+5))
  done
  printf '\n' 
  printf '\n'
  warn "The dashboard did not answer within $((READY_TIMEOUT/60)) minutes"
  info "Watch progress with:  cd ${INSTALL_DIR} && docker compose logs -f grafana"
  return 1
}

open_dashboard() {
  local url="http://localhost:${GRAFANA_PORT}${DASHBOARD_PATH}"
  [ "$OPEN_BROWSER" = "1" ] || return 0
  if [ "$PLATFORM" = "macos" ]; then
    run open "$url" || true
  elif command -v xdg-open >/dev/null 2>&1; then
    run xdg-open "$url" || true
  fi
}

summary() {
  printf '\n%s%s  HEARTS360 Toolkit is running.%s\n\n' "$C_GREEN" "$C_BOLD" "$C_RESET"
  printf '  %sDashboard%s     http://localhost:3000%s\n' "$C_BOLD" "$C_RESET" "$DASHBOARD_PATH"
  printf '  %sHome%s          http://localhost:3000/d/heart360-home\n' "$C_BOLD" "$C_RESET"
  printf '  %sFile upload%s   http://localhost:8080\n' "$C_BOLD" "$C_RESET"
  printf '  %sSFTP admin%s    http://localhost:8090\n' "$C_BOLD" "$C_RESET"
  printf '  %spgAdmin%s       http://localhost:5050\n' "$C_BOLD" "$C_RESET"
  printf '  %sFTP%s           ftp://127.0.0.1:2121\n\n' "$C_BOLD" "$C_RESET"
  printf '  Usernames and passwords are in %s/.env\n\n' "$INSTALL_DIR"
  printf '  %sEveryday commands%s\n' "$C_BOLD" "$C_RESET"
  printf '    cd %s\n' "$INSTALL_DIR"
  printf '    docker compose ps          # what is running\n'
  printf '    docker compose logs -f     # watch the logs\n'
  printf '    docker compose stop        # stop the toolkit\n'
  printf '    docker compose start       # start it again\n\n'
  if [ "$PLATFORM" = "macos" ]; then
    printf '  Note: the toolkit needs Colima running. After a reboot: colima start\n\n'
  fi
  printf '  Uninstall:  curl -fsSL https://raw.githubusercontent.com/%s/%s/main/install.sh | bash -s -- --uninstall\n\n' "$REPO_OWNER" "$REPO_NAME"
}

do_uninstall() {
  step "Stopping the toolkit"
  if [ -f "${INSTALL_DIR}/docker-compose.yml" ]; then
    ( cd "$INSTALL_DIR" && run docker compose down -v ) || warn "Containers may already be stopped"
    ok "Containers and data removed"
  else
    warn "No installation found at ${INSTALL_DIR}"
  fi
  step "Removing files"
  run rm -rf "$INSTALL_DIR"
  ok "Removed ${INSTALL_DIR}"
  printf '\n  Uninstalled. Colima and Docker were left installed.\n\n'
}

main() {
  : > "$LOG_FILE" 2>/dev/null || LOG_FILE=/dev/null
  banner
  detect_platform
  if [ "$DO_UNINSTALL" = "1" ]; then do_uninstall; exit 0; fi

  step "Checking this computer"
  check_not_root; check_disk; check_network; size_vm

  step "Checking that the ports are free"
  check_ports

  step "Setting up the container runtime"
  ensure_runtime

  step "Downloading the toolkit"
  download_toolkit

  step "Preparing folders"
  prepare_dirs

  step "Checking settings"
  prepare_env

  step "Starting the toolkit"
  start_stack

  step "Waiting until it is ready"
  wait_until_ready || true

  step "Opening the dashboard"
  open_dashboard
  ok "Finished"
  summary
}

main "$@"
