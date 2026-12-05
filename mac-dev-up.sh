#!/usr/bin/env bash

# ==============================================================================
# mac-dev-up: Safe macOS Dev Environment Updater
# Version: 1.9.0
# ==============================================================================

set -euo pipefail
IFS=$'\n\t'

VERSION="1.9.0"
REPO_URL="https://raw.githubusercontent.com/luismiguelopes/mac-dev-up/main/mac-dev-up.sh"
CHECKSUM_URL="https://raw.githubusercontent.com/luismiguelopes/mac-dev-up/main/mac-dev-up.sh.sha256"
ORIG_ARGS=("$@")

# -------------------- ENVIRONMENT RECOVERY --------------------
# Ensures tools like brew, nvm, and asdf are found when run via LaunchAgent.
export PATH="/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:$HOME/.asdf/shims:$HOME/.asdf/bin:$HOME/.pyenv/shims:$HOME/.pyenv/bin:$HOME/.rbenv/shims:$HOME/.rbenv/bin:$HOME/.cargo/bin:$HOME/.local/bin:$PATH"
if [ -d "$HOME/.nvm" ]; then
  export NVM_DIR="$HOME/.nvm"
  # Source nvm to activate the default Node version — required when running via LaunchAgent,
  # which does not load shell profiles so NVM_DIR alone is not enough.
  # shellcheck disable=SC1091
  [ -s "$NVM_DIR/nvm.sh" ] && source "$NVM_DIR/nvm.sh"
fi

# -------------------- CONFIG DEFAULTS --------------------
MODE_SAFE=true
MODE_FAST=false
DRY_RUN=false
VERBOSE=false
INSTALL_CRON=false
UNINSTALL_CRON=false
IS_CRON_RUN=false
SHOW_STATUS=false
SHOW_MODULES=false
EXCLUDE_LIST=""
ONLY_LIST=""
CRON_SCHEDULE=""
BG_TIMEOUT=1800
NOTIFY=true
BREW_SKIP=""
BREW_TIMEOUT=3600
BOTTLE_REPO=""
BOTTLE_TAG="sequoia"
BREW_HELD=""

RUN_ALL=true
DO_BREW=false
DO_PYTHON=false
DO_NPM=false
DO_RUBY=false
DO_MACOS=false
DO_COMPOSER=false
DO_RUST=false
DO_MISE=false
DO_GO=false
DO_PIPX=false
DO_MAS=false
DO_UV=false
DO_GH=false
DO_VSCODE=false
DO_BUN=false
DO_DENO=false

# -------------------- COLORS --------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log()     { echo -e "${BLUE}== $* ==${NC}"; }
success() { echo -e "${GREEN}✔ $*${NC}"; }
warn()    { echo -e "${YELLOW}⚠ $*${NC}"; }
error()   { echo -e "${RED}✖ $*${NC}"; exit 1; }

# Uses bash -c in an isolated subshell instead of eval to avoid double-expansion
# and limit the blast radius of any unexpected input.
# A failed command does not abort the module: it bumps RUN_FAILURES (reset per
# module) so the module finishes its remaining commands and is then reported as
# failed — the same semantics in sequential and fast mode.
RUN_FAILURES=0

run() {
  if [ "$DRY_RUN" = true ]; then
    echo "[DRY-RUN] $*"
    return 0
  fi
  [ "$VERBOSE" = true ] && echo "[RUN] $*"
  if ! bash -c "$*"; then
    RUN_FAILURES=$((RUN_FAILURES + 1))
    warn "Command failed: $*"
    return 1
  fi
}

# Stopping each process before walking its children keeps it from spawning
# new ones mid-walk (brew → ruby → ninja → clang), so nothing is orphaned.
kill_tree() {
  local pid="$1" child
  kill -STOP "$pid" 2>/dev/null || true
  for child in $(pgrep -P "$pid" 2>/dev/null || true); do
    kill_tree "$child"
  done
  kill -TERM "$pid" 2>/dev/null || true
  kill -CONT "$pid" 2>/dev/null || true
}

# Same semantics as run(), plus a deadline (0 disables it); returns 124 on
# expiry, like timeout(1), which macOS does not have. The command runs as an async job, which ignores SIGINT when job
# control is off, so the trap forwards Ctrl-C/TERM to it explicitly.
run_with_timeout() {
  local limit="$1" start pid timed_out=false
  shift
  if [ "$DRY_RUN" = true ] || [ "$limit" -eq 0 ]; then
    run "$@"
    return
  fi
  [ "$VERBOSE" = true ] && echo "[RUN] $* (timeout ${limit}s)"
  start=$(date +%s)
  bash -c "$*" &
  pid=$!
  # shellcheck disable=SC2064
  trap "kill_tree $pid; exit 130" INT TERM
  while kill -0 "$pid" 2>/dev/null; do
    if [ $(( $(date +%s) - start )) -ge "$limit" ]; then
      warn "Timed out after ${limit}s — stopping: $*"
      kill_tree "$pid"
      timed_out=true
      break
    fi
    sleep 1
  done
  trap - INT TERM
  if ! wait "$pid" 2>/dev/null; then
    RUN_FAILURES=$((RUN_FAILURES + 1))
    if [ "$timed_out" = true ]; then return 124; fi
    warn "Command failed: $*"
    return 1
  fi
}

# -------------------- CONFIG FILE --------------------
# Reads ~/.mac-dev-up.conf and applies settings as defaults.
# Command-line arguments (parsed after this) always take precedence.
# Supported keys: MODE (safe|full), FAST (true|false), EXCLUDE (comma-separated modules),
# SCHEDULE (Day,HH:MM for --install-cron), TIMEOUT (fast-mode per-module timeout in seconds),
# NOTIFY (true|false), BREW_SKIP (comma-separated formulae), BREW_TIMEOUT (seconds, 0 = none),
# BOTTLE_REPO (owner/repo with prebuilt bottles), BOTTLE_TAG (release tag, default sequoia)
load_config() {
  local config_file="$HOME/.mac-dev-up.conf"
  [ -f "$config_file" ] || return 0

  log "Loading config from $config_file"
  while IFS='=' read -r key value; do
    # Skip comments and blank lines
    [[ "$key" =~ ^[[:space:]]*# ]] && continue
    [[ -z "${key//[[:space:]]/}" ]] && continue
    key="${key//[[:space:]]/}"
    value="${value%%#*}"
    value="${value//[[:space:]]/}"
    case "$key" in
      MODE)
        [[ "$value" == "safe" ]] && MODE_SAFE=true
        [[ "$value" == "full" ]] && MODE_SAFE=false
        ;;
      FAST)
        [[ "$value" == "true" ]] && MODE_FAST=true
        ;;
      EXCLUDE)
        EXCLUDE_LIST="$value"
        ;;
      SCHEDULE)
        CRON_SCHEDULE="$value"
        ;;
      TIMEOUT)
        [[ "$value" =~ ^[0-9]+$ ]] && BG_TIMEOUT="$value"
        ;;
      NOTIFY)
        [[ "$value" == "false" ]] && NOTIFY=false
        ;;
      BREW_SKIP)
        BREW_SKIP="$value"
        ;;
      BREW_TIMEOUT)
        [[ "$value" =~ ^[0-9]+$ ]] && BREW_TIMEOUT="$value"
        ;;
      BOTTLE_REPO)
        if [[ "$value" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then BOTTLE_REPO="$value"
        else warn "Ignoring invalid BOTTLE_REPO '$value' (expected owner/repo)."; fi
        ;;
      BOTTLE_TAG)
        [[ "$value" =~ ^[A-Za-z0-9_.-]+$ ]] && BOTTLE_TAG="$value"
        ;;
    esac
  done < "$config_file"
}

# -------------------- EXCLUDE HELPER --------------------
in_csv_list() {
  local needle="$1" list="$2" item
  local IFS=','
  for item in $list; do
    item="${item//[[:space:]]/}"
    [ "$item" = "$needle" ] && return 0
  done
  return 1
}

is_excluded() {
  in_csv_list "$1" "$EXCLUDE_LIST"
}

# -------------------- SUMMARY TRACKING --------------------
# Uses a pipe-delimited string for bash 3.2 compatibility (no associative arrays).
SUMMARY_ITEMS=""

record_result() {
  local name="$1" status="$2" elapsed="$3"
  SUMMARY_ITEMS="${SUMMARY_ITEMS}|${name}:${status}:${elapsed}"
}

print_summary() {
  echo ""
  log "Run Summary"
  local IFS='|' item name rest status elapsed
  for item in $SUMMARY_ITEMS; do
    [ -z "$item" ] && continue
    name="${item%%:*}"
    rest="${item#*:}"
    status="${rest%%:*}"
    elapsed="${rest#*:}"
    if [ "$status" = "ok" ]; then
      success "  $name — ${elapsed}"
    else
      warn "  $name — FAILED (${elapsed})"
    fi
  done
}

summary_counts() {
  local IFS='|' item name rest status
  for item in $SUMMARY_ITEMS; do
    [ -z "$item" ] && continue
    name="${item%%:*}"
    rest="${item#*:}"
    status="${rest%%:*}"
    if [ "$status" = "ok" ]; then
      OK_COUNT=$((OK_COUNT + 1))
    else
      FAIL_COUNT=$((FAIL_COUNT + 1))
      FAILED_NAMES="${FAILED_NAMES:+$FAILED_NAMES, }$name"
    fi
  done
}

write_status_file() {
  local status_dir="$HOME/Library/Logs/mac-dev-up" result="ok"
  if [ "$FAIL_COUNT" -gt 0 ]; then result="failed"; fi
  mkdir -p "$status_dir"
  {
    echo "mac-dev-up $VERSION — $(date '+%Y-%m-%d %H:%M:%S')"
    echo "result: $result — ${OK_COUNT} ok, ${FAIL_COUNT} failed (${TOTAL}s total)"
    local IFS='|' item name rest status elapsed
    for item in $SUMMARY_ITEMS; do
      [ -z "$item" ] && continue
      name="${item%%:*}"
      rest="${item#*:}"
      status="${rest%%:*}"
      elapsed="${rest#*:}"
      echo "  $name: $status ($elapsed)"
    done
  } > "$status_dir/last-run.txt"
}

# launchd opens run.log/run.err with O_APPEND, so truncating them mid-run is
# safe: subsequent writes land at the new end of file, not at a stale offset.
rotate_logs() {
  local log_dir="$HOME/Library/Logs/mac-dev-up" f size
  for f in "$log_dir/run.log" "$log_dir/run.err"; do
    [ -f "$f" ] || continue
    size=$(stat -f%z "$f" 2>/dev/null || echo 0)
    if [ "$size" -gt 1048576 ]; then
      cp "$f" "$f.old"
      : > "$f"
    fi
  done
}

# Wraps a module function to track its success/failure and elapsed time.
# Calling the module inside an if-condition disables errexit within it, which
# is what lets modules continue past failed commands; run() records every
# failure in RUN_FAILURES, so any failed command marks the module as failed.
run_module() {
  local name="$1" func="$2" start elapsed
  start=$(date +%s)
  RUN_FAILURES=0
  if "$func" && [ "$RUN_FAILURES" -eq 0 ]; then
    elapsed=$(( $(date +%s) - start ))
    record_result "$name" "ok" "${elapsed}s"
  else
    elapsed=$(( $(date +%s) - start ))
    record_result "$name" "failed" "${elapsed}s"
    warn "Module '$name' encountered errors — continuing."
  fi
}

# -------------------- AUTO-UPDATE --------------------
check_updates() {
  # Set by the cron self-update before it re-executes, so the new copy doesn't loop.
  if [ "${MAC_DEV_UP_REEXEC:-}" = 1 ]; then return; fi
  log "Checking for script updates..."

  # Single download: the file used for the version check is the same one that
  # gets checksum-verified and installed, so version and payload cannot diverge.
  local tmp_script remote_version
  tmp_script=$(mktemp)
  if ! curl -sfL "$REPO_URL" -o "$tmp_script"; then
    warn "Could not fetch remote version — skipping update check."
    rm -f "$tmp_script"
    return
  fi
  remote_version=$(grep '^VERSION=' "$tmp_script" | head -1 | cut -d'"' -f2 || true)

  if [ -z "$remote_version" ] || [ "$remote_version" = "$VERSION" ]; then
    success "mac-dev-up is up to date."
    rm -f "$tmp_script"
    return
  fi

  warn "New version available: $remote_version (Current: $VERSION)"
  if [ "$DRY_RUN" = true ]; then
    rm -f "$tmp_script"
    return
  fi
  if [ "$IS_CRON_RUN" = false ]; then
    read -p "Do you want to update mac-dev-up? (y/n) " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
      rm -f "$tmp_script"
      return
    fi
  fi

  # Integrity check: verify SHA-256 against published checksum file.
  # To publish: run `shasum -a 256 mac-dev-up.sh > mac-dev-up.sh.sha256` and commit it.
  local tmp_checksum install_path
  tmp_checksum=$(mktemp)
  log "Verifying integrity..."
  if curl -sfL "$CHECKSUM_URL" -o "$tmp_checksum" 2>/dev/null; then
    local expected actual
    expected=$(awk '{print $1}' "$tmp_checksum")
    actual=$(shasum -a 256 "$tmp_script" | awk '{print $1}')
    if [ "$expected" != "$actual" ]; then
      warn "Checksum mismatch — aborting update for safety."
      warn "  expected: $expected"
      warn "  got:      $actual"
      rm -f "$tmp_script" "$tmp_checksum"
      return
    fi
    success "Integrity verified."
  else
    warn "Checksum file not found at remote — aborting update for safety."
    rm -f "$tmp_script" "$tmp_checksum"
    return
  fi

  install_path=$(command -v mac-dev-up || echo "/usr/local/bin/mac-dev-up")

  # Cron runs have no sudo and nobody to answer a prompt: update only when the
  # install is user-writable, swap it in with mv (bash reads a running script
  # lazily, so overwriting it in place could break this very run), then re-exec.
  if [ "$IS_CRON_RUN" = true ]; then
    local staged
    if [ ! -w "$install_path" ] || [ ! -w "$(dirname "$install_path")" ]; then
      warn "$install_path is not writable without sudo — run mac-dev-up manually to update."
      rm -f "$tmp_script" "$tmp_checksum"
      return
    fi
    staged=$(mktemp "$install_path.XXXXXX")
    cp "$tmp_script" "$staged"
    chmod 755 "$staged"
    mv -f "$staged" "$install_path"
    rm -f "$tmp_script" "$tmp_checksum"
    success "Updated to $remote_version — restarting with the new version."
    export MAC_DEV_UP_REEXEC=1
    exec "$install_path" ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}
  fi

  sudo cp "$tmp_script" "$install_path"
  sudo chmod +x "$install_path"
  rm -f "$tmp_script" "$tmp_checksum"

  success "Updated to $remote_version! Please restart the script."
  exit 0
}

# -------------------- CONFIG + ARG PARSER --------------------
# Load config first so command-line flags can override it.
load_config

for arg in "$@"; do
  case $arg in
    --install-cron)   INSTALL_CRON=true ;;
    --install-cron=*) INSTALL_CRON=true; CRON_SCHEDULE="${arg#--install-cron=}" ;;
    --uninstall-cron) UNINSTALL_CRON=true ;;
    --cron)           IS_CRON_RUN=true; RUN_ALL=true ;;
    --version)        echo "mac-dev-up $VERSION"; exit 0 ;;
    --all)            RUN_ALL=true ;;
    --brew)           DO_BREW=true;     RUN_ALL=false ;;
    --python)         DO_PYTHON=true;   RUN_ALL=false ;;
    --npm)            DO_NPM=true;      RUN_ALL=false ;;
    --ruby)           DO_RUBY=true;     RUN_ALL=false ;;
    --macos)          DO_MACOS=true;    RUN_ALL=false ;;
    --composer)       DO_COMPOSER=true; RUN_ALL=false ;;
    --rust)           DO_RUST=true;     RUN_ALL=false ;;
    --mise)           DO_MISE=true;     RUN_ALL=false ;;
    --go)             DO_GO=true;       RUN_ALL=false ;;
    --pipx)           DO_PIPX=true;     RUN_ALL=false ;;
    --mas)            DO_MAS=true;      RUN_ALL=false ;;
    --uv)             DO_UV=true;       RUN_ALL=false ;;
    --gh)             DO_GH=true;       RUN_ALL=false ;;
    --vscode)         DO_VSCODE=true;   RUN_ALL=false ;;
    --bun)            DO_BUN=true;      RUN_ALL=false ;;
    --deno)           DO_DENO=true;     RUN_ALL=false ;;
    --no-notify)      NOTIFY=false ;;
    --safe)           MODE_SAFE=true ;;
    --full)           MODE_SAFE=false ;;
    --fast)           MODE_FAST=true ;;
    --dry-run)        DRY_RUN=true ;;
    --verbose)        VERBOSE=true ;;
    --exclude=*)      EXCLUDE_LIST="${arg#--exclude=}" ;;
    --only=*)         ONLY_LIST="${arg#--only=}"; RUN_ALL=false ;;
    --status)         SHOW_STATUS=true ;;
    --list-modules)   SHOW_MODULES=true ;;
    --help)
      echo "Usage: mac-dev-up [options]"
      echo ""
      echo "Update targets:"
      echo "  --all              Run all updates (default)"
      echo "  --brew             Update Homebrew"
      echo "  --python           Update Python packages"
      echo "  --npm              Update npm global"
      echo "  --ruby             Update Ruby gems"
      echo "  --macos            Update macOS"
      echo "  --composer         Update Composer"
      echo "  --rust             Update Rust toolchain"
      echo "  --mise             Update mise and all managed tools"
      echo "  --go               Update Go toolchain"
      echo "  --pipx             Update all pipx-installed packages"
      echo "  --mas              Update Mac App Store apps (requires mas-cli)"
      echo "  --uv               Update uv and all uv-installed tools"
      echo "  --gh               Update GitHub CLI extensions"
      echo "  --vscode           Update VS Code extensions"
      echo "  --bun              Update the Bun runtime"
      echo "  --deno             Update the Deno runtime"
      echo "  --only=LIST        Run only these modules (comma-separated, e.g. --only=brew,npm)"
      echo "  --exclude=LIST     Skip modules (comma-separated, e.g. --exclude=macos,ruby)"
      echo ""
      echo "Execution modes:"
      echo "  --safe             Safe mode (default)"
      echo "  --full             Aggressive updates"
      echo "  --fast             Parallel execution"
      echo "  --dry-run          Preview only"
      echo "  --verbose          Debug logs"
      echo "  --no-notify        Skip the macOS notification at the end of the run"
      echo "  --status           Show the result of the last run and exit"
      echo "  --list-modules     List all modules and whether each tool is installed"
      echo "  --version          Print version and exit"
      echo "  --install-cron[=Day,HH:MM]"
      echo "                     Install macOS LaunchAgent (default: Sun,10:00)"
      echo "  --uninstall-cron   Remove the macOS LaunchAgent"
      echo ""
      echo "Config file: ~/.mac-dev-up.conf"
      echo "  MODE=safe|full"
      echo "  FAST=true|false"
      echo "  EXCLUDE=module1,module2"
      echo "  SCHEDULE=Day,HH:MM   (LaunchAgent schedule, default Sun,10:00)"
      echo "  TIMEOUT=seconds      (fast-mode per-module timeout, default 1800)"
      echo "  NOTIFY=true|false    (macOS notification at the end of the run)"
      echo "  BREW_SKIP=f1,f2      (Homebrew formulae never built from source, e.g. llvm,gcc)"
      echo "  BREW_TIMEOUT=seconds (limit for brew formula upgrades, default 3600, 0 = none)"
      echo "  BOTTLE_REPO=owner/repo (install prebuilt bottles from its GitHub release first)"
      echo "  BOTTLE_TAG=tag       (release tag in BOTTLE_REPO, default sequoia)"
      exit 0
      ;;
    *) error "Unknown option: $arg" ;;
  esac
done

# -------------------- ONLY HELPER --------------------
apply_only_list() {
  [ -n "$ONLY_LIST" ] || return 0
  local IFS=',' m
  for m in $ONLY_LIST; do
    m="${m//[[:space:]]/}"
    case "$m" in
      brew)     DO_BREW=true ;;
      python)   DO_PYTHON=true ;;
      npm)      DO_NPM=true ;;
      ruby)     DO_RUBY=true ;;
      macos)    DO_MACOS=true ;;
      composer) DO_COMPOSER=true ;;
      rust)     DO_RUST=true ;;
      mise)     DO_MISE=true ;;
      go)       DO_GO=true ;;
      pipx)     DO_PIPX=true ;;
      mas)      DO_MAS=true ;;
      uv)       DO_UV=true ;;
      gh)       DO_GH=true ;;
      vscode)   DO_VSCODE=true ;;
      bun)      DO_BUN=true ;;
      deno)     DO_DENO=true ;;
      *) error "Unknown module in --only: $m" ;;
    esac
  done
}

apply_only_list

# -------------------- STATUS --------------------
show_status() {
  local status_file="$HOME/Library/Logs/mac-dev-up/last-run.txt"
  if [ ! -f "$status_file" ]; then
    warn "No recorded run found at $status_file"
    exit 0
  fi
  cat "$status_file"
  exit 0
}

if [ "$SHOW_STATUS" = true ]; then
  show_status
fi

# -------------------- MODULE LISTING --------------------
list_modules() {
  log "Available modules"
  local entry name cmd
  for entry in \
    "macos:softwareupdate" "brew:brew" "mise:mise" "composer:composer" \
    "python:python3" "npm:npm" "ruby:gem" "rust:rustup" "go:go" \
    "pipx:pipx" "uv:uv" "bun:bun" "deno:deno" "mas:mas" "gh:gh" "vscode:code"; do
    name="${entry%%:*}"
    cmd="${entry#*:}"
    if command -v "$cmd" >/dev/null; then
      success "  $name — installed ($cmd)"
    else
      warn "  $name — not installed ($cmd not found)"
    fi
  done
  exit 0
}

if [ "$SHOW_MODULES" = true ]; then
  list_modules
fi

# -------------------- CRON INSTALLER --------------------
install_cron() {
  local sched day time hour minute weekday
  sched="${CRON_SCHEDULE:-Sun,10:00}"
  if [[ "$sched" != *,* ]] || [[ "$sched" != *:* ]]; then
    error "Invalid schedule '$sched' — expected Day,HH:MM (e.g. Sun,10:00)"
  fi
  day=$(echo "${sched%%,*}" | tr '[:upper:]' '[:lower:]')
  time="${sched#*,}"
  hour="${time%%:*}"
  minute="${time#*:}"
  case "$day" in
    sun) weekday=0 ;;
    mon) weekday=1 ;;
    tue) weekday=2 ;;
    wed) weekday=3 ;;
    thu) weekday=4 ;;
    fri) weekday=5 ;;
    sat) weekday=6 ;;
    *) error "Invalid schedule day '$day' — use Sun, Mon, Tue, Wed, Thu, Fri or Sat" ;;
  esac
  if ! [[ "$hour" =~ ^[0-9]{1,2}$ ]] || [ "$hour" -gt 23 ]; then
    error "Invalid schedule hour '$hour' — expected 0-23"
  fi
  if ! [[ "$minute" =~ ^[0-9]{1,2}$ ]] || [ "$minute" -gt 59 ]; then
    error "Invalid schedule minute '$minute' — expected 0-59"
  fi
  # Strip leading zeros — plist <integer> values must be plain decimals
  hour=$((10#$hour))
  minute=$((10#$minute))

  log "Installing macOS LaunchAgent for automated weekly updates ($sched)..."

  local plist_dir="$HOME/Library/LaunchAgents"
  local plist_file="$plist_dir/com.luismiguelopes.mac-dev-up.plist"
  local script_path log_dir
  script_path=$(command -v mac-dev-up || echo "/usr/local/bin/mac-dev-up")
  log_dir="$HOME/Library/Logs/mac-dev-up"

  mkdir -p "$plist_dir" "$log_dir"

  cat <<EOF > "$plist_file"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.luismiguelopes.mac-dev-up</string>
    <key>ProgramArguments</key>
    <array>
        <string>$script_path</string>
        <string>--cron</string>
        <string>--fast</string>
    </array>
    <key>StartCalendarInterval</key>
    <dict>
        <key>Weekday</key>
        <integer>$weekday</integer>
        <key>Hour</key>
        <integer>$hour</integer>
        <key>Minute</key>
        <integer>$minute</integer>
    </dict>
    <key>RunAtLoad</key>
    <false/>
    <key>StandardOutPath</key>
    <string>$log_dir/run.log</string>
    <key>StandardErrorPath</key>
    <string>$log_dir/run.err</string>
</dict>
</plist>
EOF

  launchctl bootout "gui/$(id -u)" "$plist_file" 2>/dev/null || true
  launchctl bootstrap "gui/$(id -u)" "$plist_file"

  success "LaunchAgent installed at $plist_file"
  success "Cron logs will be written to $log_dir/"
  success "mac-dev-up will now run automatically every week ($sched)."
  exit 0
}

if [ "$INSTALL_CRON" = true ]; then
  install_cron
fi

# -------------------- CRON UNINSTALLER --------------------
uninstall_cron() {
  local plist_file="$HOME/Library/LaunchAgents/com.luismiguelopes.mac-dev-up.plist"
  if [ ! -f "$plist_file" ]; then
    warn "LaunchAgent not found at $plist_file — nothing to remove."
    exit 0
  fi
  launchctl bootout "gui/$(id -u)" "$plist_file" 2>/dev/null || true
  rm "$plist_file"
  success "LaunchAgent removed from $plist_file"
  exit 0
}

if [ "$UNINSTALL_CRON" = true ]; then
  uninstall_cron
fi

# -------------------- PRECHECK --------------------
if [ "$IS_CRON_RUN" = false ]; then
  log "Pre-checks (v$VERSION)"
else
  log "Silent Cron Run (v$VERSION)"
  if [[ "$(pmset -g batt 2>/dev/null || true)" == *"Battery Power"* ]]; then
    warn "Running on battery power — skipping scheduled run."
    exit 0
  fi
  rotate_logs
  if command -v caffeinate >/dev/null; then
    # Prevent idle sleep for the lifetime of this process; -w makes caffeinate
    # exit on its own when the script does, so no cleanup trap is needed.
    caffeinate -i -w $$ &
  fi
fi

# Resilient Internet Check
if ! curl -sfI https://1.1.1.1 > /dev/null && ! curl -sfI https://github.com > /dev/null; then
  error "No internet connection detected."
fi

check_updates

if [ "$IS_CRON_RUN" = false ]; then
  if ! sudo -v; then
    error "Sudo permissions required to run updates."
  fi

  # Sudo Heartbeat — refresh sudo token in the background so it never expires mid-run.
  ( while true; do sudo -n true; sleep 60; done ) &
  SUDO_PID=$!
  trap 'kill $SUDO_PID 2>/dev/null' EXIT
fi

# -------------------- MODULES --------------------

update_macos() {
  if [ "$IS_CRON_RUN" = true ]; then
    warn "Skipping macOS update during silent cron run (requires sudo)."
    return
  fi
  log "macOS Software Update"
  run "sudo softwareupdate --install --all"
}

brew_upgradable() {
  local f list=""
  for f in $("$1" outdated --formula --quiet 2>/dev/null || true); do
    in_csv_list "$f" "$BREW_SKIP" || in_csv_list "${f##*/}" "$BREW_SKIP" ||
      in_csv_list "$f" "$BREW_HELD" || list="$list$f"$'\n'
  done
  printf '%s' "$list"
}

version_gt() {
  [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" = "$1" ]
}

# Upgrades outdated formulae from prebuilt bottles published in BOTTLE_REPO's
# release (see mac-dev-up-bottles), so Intel Macs skip the local source build.
# manifest.txt lists dependencies before dependents:
#   name|version|asset|bottle_file|sha256|build_seconds
# Its fields end up in shell commands, so each one is validated first.
# Homebrew ships new versions all day, so a bottle can lag behind the latest
# release; one that is still newer than what is installed is used anyway and
# the formula is added to BREW_HELD, keeping it out of this run's source build.
brew_install_prebuilt() {
  local brew_cmd=$1 base manifest outdated tmp name ver asset file sum want have v
  local installed="" behind=""
  [ -n "$BOTTLE_REPO" ] || return 0
  base="https://github.com/$BOTTLE_REPO/releases/download/$BOTTLE_TAG"
  log "Prebuilt bottles ($BOTTLE_REPO)"
  if ! manifest=$(curl -fsSL --max-time 60 "$base/manifest.txt"); then
    warn "Could not fetch $base/manifest.txt — falling back to brew upgrade."
    return 0
  fi
  outdated=$("$brew_cmd" outdated --formula --verbose 2>/dev/null | grep -v '\[pinned' || true)
  [ -n "$outdated" ] || return 0
  tmp=$(mktemp -d)
  while IFS='|' read -r name ver asset file sum _; do
    [[ "$name" =~ ^[A-Za-z0-9@+._/-]+$ && "$ver" =~ ^[A-Za-z0-9+._,-]+$ ]] || continue
    [[ "$asset" =~ ^[A-Za-z0-9@+._-]+$ && "$file" =~ ^[A-Za-z0-9@+._-]+\.bottle\.tar\.gz$ ]] || continue
    [[ "$sum" =~ ^[0-9a-f]{64}$ ]] || continue
    want=$(printf '%s\n' "$outdated" | awk -v n="$name" '$1 == n { for (i = 1; i < NF; i++) if ($i == "<") print $(i + 1) }')
    [ -n "$want" ] || continue
    if [ "$want" != "$ver" ]; then
      have=""
      for v in $(printf '%s\n' "$outdated" | awk -v n="$name" '$1 == n { s = $0; sub(/^[^(]*\(/, "", s); sub(/\).*$/, "", s); gsub(/,/, " ", s); print s }'); do
        if [ -z "$have" ] || version_gt "$v" "$have"; then have=$v; fi
      done
      if [ -z "$have" ] || ! version_gt "$ver" "$have" || ! version_gt "$want" "$ver"; then continue; fi
    fi
    if run "curl -fsSL --max-time 1800 -o '$tmp/$file' '$base/$asset' && echo '$sum  $tmp/$file' | shasum -a 256 -c - >/dev/null && HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK=1 $brew_cmd install '$tmp/$file'"; then
      installed="${installed:+$installed, }$name $ver"
      if [ "$want" != "$ver" ]; then
        BREW_HELD="${BREW_HELD:+$BREW_HELD,}$name"
        behind="${behind:+$behind, }$name $ver (latest $want)"
      fi
    fi
    rm -f "$tmp/$file"
  done <<< "$manifest"
  rm -rf "$tmp"
  if [ -n "$installed" ]; then success "Installed from prebuilt bottles: $installed"
  else success "No outdated formulae with a prebuilt bottle."; fi
  [ -n "$behind" ] && warn "Bottles one version behind; latest is left for the next run: $behind"
  return 0
}

update_brew() {
  local brew_cmd="brew"

  if ! command -v brew >/dev/null; then
    if [ "$IS_CRON_RUN" = true ]; then
      warn "Homebrew not found — skipping install prompt during silent cron run."
      return
    fi
    warn "Homebrew not found."
    read -p "Do you want to install Homebrew? (y/n) " -n 1 -r
    echo
    if [[ $REPLY =~ ^[Yy]$ ]]; then
      log "Installing Homebrew..."
      # shellcheck disable=SC2016
      run '/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"'
      if [ "$DRY_RUN" = true ]; then return; fi
      if [ -x "/opt/homebrew/bin/brew" ]; then
        eval "$(/opt/homebrew/bin/brew shellenv)"
        brew_cmd="/opt/homebrew/bin/brew"
      elif [ -x "/usr/local/bin/brew" ]; then
        eval "$(/usr/local/bin/brew shellenv)"
        brew_cmd="/usr/local/bin/brew"
      fi
    else
      warn "Skipping Homebrew update."
      return
    fi
  fi

  log "Homebrew update"
  run "$brew_cmd update"

  BREW_HELD=""
  brew_install_prebuilt "$brew_cmd"

  # Intel Macs no longer get bottles, so every formula upgrade is a source
  # build; BREW_SKIP keeps heavy ones (llvm, gcc) out and BREW_TIMEOUT caps it.
  local upgrade_list skipped="" f
  for f in $("$brew_cmd" outdated --formula --quiet 2>/dev/null || true); do
    if in_csv_list "$f" "$BREW_SKIP" || in_csv_list "${f##*/}" "$BREW_SKIP"; then
      skipped="${skipped:+$skipped, }$f"
    fi
  done
  [ -n "$skipped" ] && warn "Skipping formulae listed in BREW_SKIP: $skipped"
  upgrade_list=$(brew_upgradable "$brew_cmd")

  # A single failing formula (e.g. a dead download) aborts brew's whole batch,
  # so on failure the still-outdated ones are retried one at a time within the
  # same deadline; the module is only failed by formulae that fail on their own.
  local deadline=0 limit rc=0 failures_before="$RUN_FAILURES" failed=""
  [ "$BREW_TIMEOUT" -gt 0 ] && deadline=$(( $(date +%s) + BREW_TIMEOUT ))
  if [ -z "$upgrade_list" ]; then
    success "No formulae to upgrade."
  else
    run_with_timeout "$BREW_TIMEOUT" "$brew_cmd upgrade --formula ${upgrade_list//$'\n'/ }" || rc=$?
  fi
  if [ "$rc" -eq 1 ] && [ "$DRY_RUN" = false ]; then
    RUN_FAILURES="$failures_before"
    warn "Batch upgrade failed — retrying the remaining formulae one at a time."
    for f in $(brew_upgradable "$brew_cmd"); do
      limit=0
      if [ "$deadline" -gt 0 ]; then
        limit=$(( deadline - $(date +%s) ))
        if [ "$limit" -le 0 ]; then
          RUN_FAILURES=$((RUN_FAILURES + 1))
          failed="${failed:+$failed, }$f (no time left)"
          continue
        fi
      fi
      run_with_timeout "$limit" "$brew_cmd upgrade --formula $f" || failed="${failed:+$failed, }$f"
    done
    [ -n "$failed" ] && warn "Formulae that failed to upgrade: $failed"
  fi

  if [ "$MODE_SAFE" = false ]; then
    log "Brew Casks (Aggressive)"
    run "$brew_cmd upgrade --cask --greedy || true"
  else
    log "Brew Casks (Safe)"
    run "$brew_cmd upgrade --cask || true"
  fi

  run "$brew_cmd cleanup"
}

update_python() {
  if ! command -v python3 >/dev/null; then return; fi

  local py_path
  py_path=$(which python3)

  if command -v pyenv >/dev/null && [[ "$py_path" == *"/pyenv/"* || "$py_path" == *".pyenv"* ]]; then
    log "Pyenv Python detected"
  elif command -v asdf >/dev/null && [[ "$py_path" == *"/asdf/"* || "$py_path" == *".asdf"* ]]; then
    log "ASDF Python detected"
  elif command -v mise >/dev/null && [[ "$py_path" == *"/mise/"* ]]; then
    log "mise Python detected"
  elif [[ "$py_path" == "/usr/bin/"* ]] && [ "$MODE_SAFE" = true ]; then
    warn "System Python detected. Skipping to avoid permission issues (Safe Mode)."
    return
  elif [[ "$py_path" == *"/homebrew/"* || "$py_path" == *"/Homebrew/"* || "$py_path" == "/usr/local/bin/python3" ]]; then
    log "Homebrew Python detected — managed by Homebrew (PEP 668). Skipping pip upgrade."
    warn "To update Python itself, run: brew upgrade python"
    return
  fi

  # Guard against any other externally-managed environment (PEP 668)
  local py_prefix
  py_prefix=$(python3 -c "import sys; print(sys.prefix)" 2>/dev/null || true)
  if [ -f "${py_prefix}/EXTERNALLY-MANAGED" ]; then
    warn "Python environment is externally managed (PEP 668). Skipping pip upgrade."
    return
  fi

  log "Python (pip) update"
  run "python3 -m pip install --upgrade pip setuptools wheel"
}

update_npm() {
  # Node Version Managers — update npm itself first
  if [ -n "${NVM_DIR:-}" ] && [ -s "$NVM_DIR/nvm.sh" ]; then
    log "NVM detected. Updating npm for current Node version"
    run "source \"$NVM_DIR/nvm.sh\" && npm install -g npm"
  elif command -v asdf >/dev/null && asdf current nodejs >/dev/null 2>&1; then
    log "ASDF Node.js detected. Updating npm"
    run "npm install -g npm"
  elif command -v mise >/dev/null && mise current node >/dev/null 2>&1; then
    log "mise Node.js detected. Updating npm"
    run "npm install -g npm"
  fi

  # Package managers (pnpm > yarn > npm) — same safety rules as the npm branch:
  # never touch system paths, and in safe mode only update under a version manager.
  if command -v pnpm >/dev/null; then
    local pnpm_path
    pnpm_path=$(which pnpm)
    if [[ "$pnpm_path" == "/usr/local/"* ]] || [[ "$pnpm_path" == "/usr/bin/"* ]]; then
      warn "pnpm is in a system path. Skipping for safety."
      return
    fi
    if [ "$MODE_SAFE" = true ] && [[ "$pnpm_path" != *".nvm"* ]] && [[ "$pnpm_path" != *".asdf"* ]] && [[ "$pnpm_path" != *"/mise/"* ]]; then
      warn "Skipping pnpm global update (Safe Mode)."
      return
    fi
    log "pnpm global update"
    run "pnpm update -g"
  elif command -v yarn >/dev/null; then
    local yarn_path
    yarn_path=$(which yarn)
    if [[ "$yarn_path" == "/usr/local/"* ]] || [[ "$yarn_path" == "/usr/bin/"* ]]; then
      warn "yarn is in a system path. Skipping for safety."
      return
    fi
    if [ "$MODE_SAFE" = true ] && [[ "$yarn_path" != *".nvm"* ]] && [[ "$yarn_path" != *".asdf"* ]] && [[ "$yarn_path" != *"/mise/"* ]]; then
      warn "Skipping yarn global upgrade (Safe Mode)."
      return
    fi
    log "yarn global update"
    run "yarn global upgrade"
  elif command -v npm >/dev/null; then
    local prefix
    prefix=$(npm config get prefix)

    if [[ "$prefix" == "/usr/local"* ]] || [[ "$prefix" == "/usr/bin"* ]]; then
      warn "npm global prefix is a system path. Skipping for safety."
      return
    fi

    if [ "$MODE_SAFE" = true ] && [[ "$prefix" != *".nvm"* ]] && [[ "$prefix" != *".asdf"* ]] && [[ "$prefix" != *"/mise/"* ]]; then
      warn "Skipping npm global packages update (Safe Mode)."
      return
    fi

    log "npm global update"
    run "npm update -g"
  fi
}

update_ruby() {
  if ! command -v gem >/dev/null; then return; fi

  local gem_path
  gem_path=$(which gem)

  if command -v rbenv >/dev/null && [[ "$gem_path" == *"/rbenv/"* || "$gem_path" == *".rbenv"* ]]; then
    log "Rbenv Ruby detected"
  elif command -v asdf >/dev/null && [[ "$gem_path" == *"/asdf/"* || "$gem_path" == *".asdf"* ]]; then
    log "ASDF Ruby detected"
  elif command -v mise >/dev/null && [[ "$gem_path" == *"/mise/"* ]]; then
    log "mise Ruby detected"
  elif [[ "$gem_path" == "/usr/bin/"* ]]; then
    warn "System Ruby detected (SIP Protected). Skipping."
    return
  fi

  if [ "$MODE_SAFE" = true ] && \
     [[ "$gem_path" != *"/rbenv/"* ]] && [[ "$gem_path" != *"/asdf/"* ]] && \
     [[ "$gem_path" != *".rbenv"* ]] && [[ "$gem_path" != *".asdf"* ]] && \
     [[ "$gem_path" != *"/mise/"* ]]; then
    warn "Skipping Ruby gems (Safe Mode)."
    return
  fi

  log "RubyGems update"
  run "gem update --system"
  run "gem update"
}

update_composer() {
  if ! command -v composer >/dev/null; then return; fi
  log "Composer update"
  run "composer self-update"
  if [ "$MODE_SAFE" = false ]; then
    run "composer global update"
  fi
}

update_rust() {
  if ! command -v rustup >/dev/null; then return; fi
  log "Rustup toolchain update"
  run "rustup update"
}

update_mise() {
  if ! command -v mise >/dev/null; then return; fi
  log "mise update"
  run "mise self-update --yes 2>/dev/null || true"
  run "mise upgrade"
}

update_go() {
  if ! command -v go >/dev/null; then return; fi

  local go_path
  go_path=$(which go)

  if command -v mise >/dev/null && [[ "$go_path" == *"/mise/"* ]]; then
    if [ "$DO_MISE" = true ] && ! is_excluded "mise"; then
      log "mise Go detected — already updated by the mise module."
      return
    fi
    log "mise Go detected"
    run "mise upgrade go"
    return
  fi

  if [[ "$go_path" == *"/homebrew/"* || "$go_path" == *"/Homebrew/"* || "$go_path" == "/usr/local/bin/go" ]]; then
    log "Homebrew Go detected — handled by the brew module."
    return
  fi

  if command -v asdf >/dev/null && [[ "$go_path" == *"/asdf/"* || "$go_path" == *".asdf"* ]]; then
    warn "ASDF Go detected. Update via: asdf install golang <version>"
    return
  fi

  warn "Go toolchain found but no supported version manager detected. Update manually from https://go.dev/dl/"
}

update_pipx() {
  if ! command -v pipx >/dev/null; then return; fi
  log "pipx update"
  run "pipx upgrade-all"
}

update_mas() {
  if ! command -v mas >/dev/null; then return; fi
  if [ "$IS_CRON_RUN" = true ]; then
    warn "Skipping Mac App Store update during silent cron run (requires App Store authentication)."
    return
  fi
  log "Mac App Store update"
  run "mas upgrade"
}

update_uv() {
  if ! command -v uv >/dev/null; then return; fi

  local uv_path
  uv_path=$(which uv)

  log "uv update"
  if [[ "$uv_path" == *"/homebrew/"* || "$uv_path" == *"/Homebrew/"* || "$uv_path" == "/usr/local/bin/uv" ]]; then
    log "Homebrew uv detected — self-update handled by the brew module."
  elif command -v mise >/dev/null && [[ "$uv_path" == *"/mise/"* ]]; then
    log "mise uv detected — self-update handled by the mise module."
  else
    run "uv self update"
  fi
  run "uv tool upgrade --all"
}

update_gh() {
  if ! command -v gh >/dev/null; then return; fi
  # `gh extension list` exits non-zero when no extensions are installed
  if ! gh extension list >/dev/null 2>&1; then
    log "GitHub CLI found but no extensions installed — nothing to update."
    return
  fi
  log "GitHub CLI extensions update"
  run "gh extension upgrade --all"
}

update_vscode() {
  if ! command -v code >/dev/null; then return; fi
  log "VS Code extensions update"
  run "code --update-extensions"
}

update_bun() {
  if ! command -v bun >/dev/null; then return; fi

  local bun_path
  bun_path=$(which bun)

  if [[ "$bun_path" == *"/homebrew/"* || "$bun_path" == *"/Homebrew/"* || "$bun_path" == "/usr/local/bin/bun" ]]; then
    log "Homebrew Bun detected — handled by the brew module."
    return
  fi
  if command -v mise >/dev/null && [[ "$bun_path" == *"/mise/"* ]]; then
    log "mise Bun detected — handled by the mise module."
    return
  fi
  if command -v asdf >/dev/null && [[ "$bun_path" == *"/asdf/"* || "$bun_path" == *".asdf"* ]]; then
    warn "ASDF Bun detected. Update via: asdf install bun <version>"
    return
  fi
  log "Bun update"
  run "bun upgrade"
}

update_deno() {
  if ! command -v deno >/dev/null; then return; fi

  local deno_path
  deno_path=$(which deno)

  if [[ "$deno_path" == *"/homebrew/"* || "$deno_path" == *"/Homebrew/"* || "$deno_path" == "/usr/local/bin/deno" ]]; then
    log "Homebrew Deno detected — handled by the brew module."
    return
  fi
  if command -v mise >/dev/null && [[ "$deno_path" == *"/mise/"* ]]; then
    log "mise Deno detected — handled by the mise module."
    return
  fi
  if command -v asdf >/dev/null && [[ "$deno_path" == *"/asdf/"* || "$deno_path" == *".asdf"* ]]; then
    warn "ASDF Deno detected. Update via: asdf install deno <version>"
    return
  fi
  log "Deno update"
  run "deno upgrade"
}

# -------------------- EXECUTION --------------------
# Launches a module in the background for fast mode. Relies on bash dynamic
# scoping: bg_pids/bg_names/bg_starts and tmp_dir are locals of run_selected.
# The EXIT trap records the job's own end time so elapsed isn't inflated by
# the sequential wait order in the collect loop. The if-wrapper mirrors
# run_module so failure semantics are identical in both modes.
launch_bg() {
  local name="$1" func="$2"
  bg_starts+=( "$(date +%s)" )
  (
    trap 'date +%s > "$tmp_dir/$name.end"' EXIT
    RUN_FAILURES=0
    if "$func" && [ "$RUN_FAILURES" -eq 0 ]; then
      exit 0
    fi
    exit 1
  ) > "$tmp_dir/$name.log" 2>&1 &
  bg_pids+=($!)
  bg_names+=("$name")
}

run_selected() {
  if [ "$RUN_ALL" = true ]; then
    DO_BREW=true; DO_PYTHON=true; DO_NPM=true; DO_RUBY=true
    DO_MACOS=true; DO_COMPOSER=true; DO_RUST=true; DO_MISE=true; DO_GO=true; DO_PIPX=true; DO_MAS=true
    DO_UV=true; DO_GH=true; DO_VSCODE=true; DO_BUN=true; DO_DENO=true
  fi

  if [ "$MODE_FAST" = true ]; then
    warn "Fast mode enabled. Foreground: macos, brew, mise. Background: everything else."
    local tmp_dir
    tmp_dir=$(mktemp -d)

    # Foreground — must run sequentially (sudo, brew locks; mise modifies shims)
    [ "$DO_MACOS" = true ]    && ! is_excluded "macos" && run_module "macos" update_macos
    [ "$DO_BREW"  = true ]    && ! is_excluded "brew"  && run_module "brew"  update_brew
    [ "$DO_MISE"  = true ]    && ! is_excluded "mise"  && run_module "mise"  update_mise

    # Background — safe to parallelise; collect PIDs to check exit codes individually
    local bg_pids=() bg_names=() bg_starts=()
    [ "$DO_COMPOSER" = true ] && ! is_excluded "composer" && launch_bg "composer" update_composer
    [ "$DO_PYTHON" = true ]   && ! is_excluded "python"   && launch_bg "python"   update_python
    [ "$DO_NPM" = true ]      && ! is_excluded "npm"      && launch_bg "npm"      update_npm
    [ "$DO_RUBY" = true ]     && ! is_excluded "ruby"     && launch_bg "ruby"     update_ruby
    [ "$DO_RUST" = true ]     && ! is_excluded "rust"     && launch_bg "rust"     update_rust
    [ "$DO_GO" = true ]       && ! is_excluded "go"       && launch_bg "go"       update_go
    [ "$DO_PIPX" = true ]     && ! is_excluded "pipx"     && launch_bg "pipx"     update_pipx
    [ "$DO_MAS" = true ]      && ! is_excluded "mas"      && launch_bg "mas"      update_mas
    [ "$DO_UV" = true ]       && ! is_excluded "uv"       && launch_bg "uv"       update_uv
    [ "$DO_GH" = true ]       && ! is_excluded "gh"       && launch_bg "gh"       update_gh
    [ "$DO_VSCODE" = true ]   && ! is_excluded "vscode"   && launch_bg "vscode"   update_vscode
    [ "$DO_BUN" = true ]      && ! is_excluded "bun"      && launch_bg "bun"      update_bun
    [ "$DO_DENO" = true ]     && ! is_excluded "deno"     && launch_bg "deno"     update_deno

    # Collect results and print logs in launch order.
    # Length check required: expanding an empty array trips set -u on bash < 4.4.
    if [ ${#bg_pids[@]} -gt 0 ]; then
      local i
      for i in "${!bg_pids[@]}"; do
        local name="${bg_names[$i]}" pid="${bg_pids[$i]}" status="ok" end_time
        # Watchdog: a hung module (e.g. a network call that never returns)
        # would otherwise block `wait` forever on unattended runs.
        while kill -0 "$pid" 2>/dev/null; do
          if [ $(( $(date +%s) - ${bg_starts[$i]} )) -ge "$BG_TIMEOUT" ]; then
            warn "Module '$name' timed out after ${BG_TIMEOUT}s — killing it."
            kill_tree "$pid"
            break
          fi
          sleep 1
        done
        wait "$pid" || status="failed"
        end_time=$(cat "$tmp_dir/${name}.end" 2>/dev/null || date +%s)
        record_result "$name" "$status" "$(( end_time - ${bg_starts[$i]} ))s"
        echo -e "\n${BLUE}=== $name ===${NC}"
        cat "$tmp_dir/${name}.log" 2>/dev/null || true
      done
    fi
    rm -rf "$tmp_dir"
  else
    [ "$DO_MACOS" = true ]    && ! is_excluded "macos"    && run_module "macos"    update_macos
    [ "$DO_BREW" = true ]     && ! is_excluded "brew"     && run_module "brew"     update_brew
    [ "$DO_MISE" = true ]     && ! is_excluded "mise"     && run_module "mise"     update_mise
    [ "$DO_COMPOSER" = true ] && ! is_excluded "composer" && run_module "composer" update_composer
    [ "$DO_PYTHON" = true ]   && ! is_excluded "python"   && run_module "python"   update_python
    [ "$DO_NPM" = true ]      && ! is_excluded "npm"      && run_module "npm"      update_npm
    [ "$DO_RUBY" = true ]     && ! is_excluded "ruby"     && run_module "ruby"     update_ruby
    [ "$DO_RUST" = true ]     && ! is_excluded "rust"     && run_module "rust"     update_rust
    [ "$DO_GO" = true ]       && ! is_excluded "go"       && run_module "go"       update_go
    [ "$DO_PIPX" = true ]     && ! is_excluded "pipx"     && run_module "pipx"     update_pipx
    [ "$DO_MAS" = true ]      && ! is_excluded "mas"      && run_module "mas"      update_mas
    [ "$DO_UV" = true ]       && ! is_excluded "uv"       && run_module "uv"       update_uv
    [ "$DO_GH" = true ]       && ! is_excluded "gh"       && run_module "gh"       update_gh
    [ "$DO_VSCODE" = true ]   && ! is_excluded "vscode"   && run_module "vscode"   update_vscode
    [ "$DO_BUN" = true ]      && ! is_excluded "bun"      && run_module "bun"      update_bun
    [ "$DO_DENO" = true ]     && ! is_excluded "deno"     && run_module "deno"     update_deno
  fi

  # A disabled module leaves the last &&-list with status 1, which set -e would
  # treat as run_selected failing — killing the script before the summary.
  return 0
}

# -------------------- RUN --------------------
START=$(date +%s)
run_selected
TOTAL=$(( $(date +%s) - START ))

print_summary

OK_COUNT=0
FAIL_COUNT=0
FAILED_NAMES=""
summary_counts

# Dry runs leave no trace: no status file, no notification.
if [ "$DRY_RUN" = false ]; then
  write_status_file
fi

if [ "$FAIL_COUNT" -gt 0 ]; then
  warn "Environment updated in ${TOTAL}s — ${FAIL_COUNT} of $((OK_COUNT + FAIL_COUNT)) modules failed: ${FAILED_NAMES}"
  if [ "$DRY_RUN" = false ] && [ "$NOTIFY" = true ]; then
    osascript -e "display notification \"${FAIL_COUNT} of $((OK_COUNT + FAIL_COUNT)) modules failed: ${FAILED_NAMES}\" with title \"mac-dev-up\"" || true
  fi
  exit 1
fi

success "Environment updated in ${TOTAL}s"

# A failed notification (e.g. SSH session with no GUI) must not flip the
# exit code of an otherwise successful run.
if [ "$DRY_RUN" = false ] && [ "$NOTIFY" = true ]; then
  osascript -e "display notification \"All ${OK_COUNT} modules updated successfully in ${TOTAL}s.\" with title \"mac-dev-up\"" || true
fi
