#!/usr/bin/env bash
# Recover from: "claude-mem worker unreachable for N consecutive hooks."
#
# That message comes from the thedotmack/claude-mem plugin's UserPromptSubmit
# hook. Once the worker stops answering on its HTTP port, the hook counts
# consecutive failures in ~/.claude-mem/state/hook-failures.json. Past the
# fail-loud threshold (default 3) the hook starts exiting non-zero, and Claude
# Code turns that into "UserPromptSubmit operation blocked by hook" on every
# prompt. There is no circuit breaker, so it never recovers on its own.
#
# This script: resets the counter, clears stale worker metadata, frees or moves
# off a hijacked port, restarts the worker, and verifies health.
#
# Usage:
#   ./fix-claude-mem-hook.sh              # diagnose and repair
#   ./fix-claude-mem-hook.sh --dry-run    # report only, change nothing
#   ./fix-claude-mem-hook.sh --yes        # don't prompt before killing/moving
#   ./fix-claude-mem-hook.sh --fail-open  # also stop future outages blocking prompts
#   ./fix-claude-mem-hook.sh --disable    # last resort: turn claude-mem hooks off

set -uo pipefail

DRY_RUN=0
ASSUME_YES=0
FAIL_OPEN=0
DISABLE=0

for arg in "$@"; do
  case "$arg" in
    --dry-run)   DRY_RUN=1 ;;
    --yes|-y)    ASSUME_YES=1 ;;
    --fail-open) FAIL_OPEN=1 ;;
    --disable)   DISABLE=1 ;;
    -h|--help)   sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) printf 'unknown option: %s (try --help)\n' "$arg" >&2; exit 2 ;;
  esac
done

CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
MEM_DIR="$HOME/.claude-mem"
STATE_FILE="$MEM_DIR/state/hook-failures.json"
MEM_SETTINGS="$MEM_DIR/settings.json"
CLAUDE_SETTINGS="$CLAUDE_DIR/settings.json"

step() { printf '\n==> %s\n' "$1"; }
info() { printf '    %s\n' "$1"; }
warn() { printf '    ! %s\n' "$1" >&2; }
die()  { printf '\nERROR: %s\n' "$1" >&2; exit 1; }

# Honour --dry-run for every mutating action.
run() {
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '    [dry-run] %s\n' "$*"
    return 0
  fi
  "$@"
}

confirm() {
  [ "$ASSUME_YES" -eq 1 ] && return 0
  [ "$DRY_RUN" -eq 1 ] && return 0
  printf '    %s [y/N] ' "$1"
  read -r reply </dev/tty || return 1
  case "$reply" in [yY]|[yY][eE][sS]) return 0 ;; *) return 1 ;; esac
}

NODE="$(command -v node 2>/dev/null || true)"
[ -n "$NODE" ] || die "node not found on PATH; claude-mem's own hook needs it too."

# Read a JSON value without assuming jq is installed.
json_get() { # json_get <file> <dotted.key>
  "$NODE" -e '
    const fs = require("fs");
    const [file, key] = process.argv.slice(1);
    let data;
    try { data = JSON.parse(fs.readFileSync(file, "utf8")); } catch { process.exit(0); }
    const val = key.split(".").reduce((acc, k) => (acc == null ? acc : acc[k]), data);
    if (val !== undefined && val !== null && typeof val !== "object") process.stdout.write(String(val));
  ' "$1" "$2" 2>/dev/null
}

# Merge a single key into a JSON object file, creating it if absent.
json_set() { # json_set <file> <dotted.key> <value> [--number]
  local file="$1" key="$2" value="$3" kind="${4:-string}"
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '    [dry-run] set %s = %s in %s\n' "$key" "$value" "$file"
    return 0
  fi
  "$NODE" -e '
    const fs = require("fs"), path = require("path");
    const [file, key, raw, kind] = process.argv.slice(1);
    let data = {};
    if (fs.existsSync(file)) {
      const text = fs.readFileSync(file, "utf8").trim();
      if (text) {
        try { data = JSON.parse(text); }
        catch (e) { console.error("    ! " + file + " is not valid JSON; leaving it alone."); process.exit(1); }
      }
      fs.copyFileSync(file, file + ".bak-" + Date.now());
    }
    const parts = key.split(".");
    const leaf = parts.pop();
    let node = data;
    for (const p of parts) {
      if (typeof node[p] !== "object" || node[p] === null) node[p] = {};
      node = node[p];
    }
    node[leaf] = kind === "number" ? Number(raw) : raw;
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, JSON.stringify(data, null, 2) + "\n");
  ' "$file" "$key" "$value" "$kind"
}

is_windows() {
  case "${OS:-}$(uname -s 2>/dev/null || true)" in
    *Windows*|*MINGW*|*MSYS*|*CYGWIN*) return 0 ;;
    *) return 1 ;;
  esac
}

# ---------------------------------------------------------------------------
# 1. Locate the plugin
# ---------------------------------------------------------------------------
step "Locating the claude-mem plugin"

PLUGIN_ROOT=""
# Prefer the highest version directory in the plugin cache, mirroring how the
# hook itself resolves its root.
CACHE_DIR="$CLAUDE_DIR/plugins/cache/thedotmack/claude-mem"
if [ -d "$CACHE_DIR" ]; then
  PLUGIN_ROOT="$(
    for dir in "$CACHE_DIR"/[0-9]*; do
      [ -d "$dir" ] || continue
      [ -e "$dir/.orphaned_at" ] && continue
      base="${dir##*/}"
      IFS='.' read -r major minor patch <<<"${base%%-*}"
      printf '%08d%08d%08d %s\n' "${major:-0}" "${minor:-0}" "${patch:-0}" "$dir"
    done | sort -r | head -n1 | cut -d' ' -f2-
  )"
fi
if [ -z "$PLUGIN_ROOT" ] && [ -d "$CLAUDE_DIR/plugins/marketplaces/thedotmack/plugin" ]; then
  PLUGIN_ROOT="$CLAUDE_DIR/plugins/marketplaces/thedotmack/plugin"
fi
if [ -z "$PLUGIN_ROOT" ] && [ -n "${CLAUDE_PLUGIN_ROOT:-}" ]; then
  PLUGIN_ROOT="$CLAUDE_PLUGIN_ROOT"
fi

if [ -n "$PLUGIN_ROOT" ]; then
  info "plugin root: $PLUGIN_ROOT"
else
  warn "no claude-mem install found under $CLAUDE_DIR/plugins"
  warn "the counter reset below still applies; the worker restart will be skipped."
fi

# ---------------------------------------------------------------------------
# 2. Report what is actually broken
# ---------------------------------------------------------------------------
step "Current hook failure state"

if [ -f "$STATE_FILE" ]; then
  COUNT="$(json_get "$STATE_FILE" consecutiveFailures)"
  [ -n "$COUNT" ] || COUNT="$(json_get "$STATE_FILE" count)"
  info "state file: $STATE_FILE"
  info "consecutive failures: ${COUNT:-unknown (unrecognised schema)}"
else
  info "no state file at $STATE_FILE (counter already clear)"
fi

PORT="$(json_get "$MEM_SETTINGS" CLAUDE_MEM_WORKER_PORT)"
[ -n "$PORT" ] || PORT="$(json_get "$MEM_SETTINGS" workerPort)"
[ -n "$PORT" ] || PORT="${CLAUDE_MEM_WORKER_PORT:-37777}"
HOST="$(json_get "$MEM_SETTINGS" CLAUDE_MEM_WORKER_HOST)"
[ -n "$HOST" ] || HOST="$(json_get "$MEM_SETTINGS" workerHost)"
[ -n "$HOST" ] || HOST="${CLAUDE_MEM_WORKER_HOST:-127.0.0.1}"
info "worker endpoint: http://$HOST:$PORT"

worker_healthy() {
  command -v curl >/dev/null 2>&1 || return 1
  curl -fsS --max-time 5 "http://$HOST:$PORT/api/health" >/dev/null 2>&1
}

if worker_healthy; then
  info "worker is answering /api/health"
  WORKER_UP=1
else
  info "worker is NOT answering /api/health  <-- this is the root cause"
  WORKER_UP=0
fi

# ---------------------------------------------------------------------------
# 3. Optional escape hatches
# ---------------------------------------------------------------------------
if [ "$DISABLE" -eq 1 ]; then
  step "Disabling claude-mem hooks (last resort)"
  info "Run this in Claude Code, which unregisters the hooks cleanly:"
  info "    /plugin disable claude-mem@thedotmack"
  info "Prompts stop being blocked immediately; memory capture stops too."
  info "Re-enable later with: /plugin enable claude-mem@thedotmack"
  exit 0
fi

# ---------------------------------------------------------------------------
# 4. Free the port if something dead is squatting on it
# ---------------------------------------------------------------------------
if [ "$WORKER_UP" -eq 0 ]; then
  step "Checking whether the port is held by a stale process"

  HOLDER_PID=""
  HOLDER_NAME=""
  if is_windows; then
    if command -v netstat >/dev/null 2>&1; then
      HOLDER_PID="$(netstat -ano 2>/dev/null | tr -d '\r' \
        | awk -v p=":$PORT" '$0 ~ p && $0 ~ /LISTEN/ {print $NF; exit}')"
    fi
    if [ -n "$HOLDER_PID" ] && command -v tasklist >/dev/null 2>&1; then
      HOLDER_NAME="$(tasklist //FI "PID eq $HOLDER_PID" //NH 2>/dev/null | tr -d '\r' | awk 'NF {print $1; exit}')"
    fi
  else
    if command -v lsof >/dev/null 2>&1; then
      HOLDER_PID="$(lsof -ti "tcp:$PORT" -sTCP:LISTEN 2>/dev/null | head -n1)"
    elif command -v ss >/dev/null 2>&1; then
      HOLDER_PID="$(ss -lptnH "sport = :$PORT" 2>/dev/null | grep -o 'pid=[0-9]*' | head -n1 | cut -d= -f2)"
    fi
    if [ -n "$HOLDER_PID" ]; then
      HOLDER_NAME="$(ps -p "$HOLDER_PID" -o comm= 2>/dev/null | awk 'NF {print $1; exit}')"
    fi
  fi

  if [ -z "$HOLDER_PID" ]; then
    info "nothing is listening on $PORT — the worker simply is not running"
  else
    info "port $PORT is held by PID $HOLDER_PID (${HOLDER_NAME:-unknown process})"
    info "it is listening but not serving /api/health, i.e. hung or orphaned"

    # Only ever offer to kill something that plausibly *is* the worker.
    case "${HOLDER_NAME:-}" in
      *node*|*bun*|*Node*|*Bun*)
        if confirm "Kill PID $HOLDER_PID to free port $PORT?"; then
          info "killing PID $HOLDER_PID"
          if is_windows; then
            run taskkill //PID "$HOLDER_PID" //F || warn "taskkill failed (likely an unenumerable ghost socket)"
          else
            run kill -9 "$HOLDER_PID" || warn "kill failed"
          fi
          sleep 1
        else
          info "left it running; will relocate the worker to a free port instead"
        fi
        ;;
      *)
        warn "PID $HOLDER_PID is '${HOLDER_NAME:-unknown}', not node/bun — not touching it."
        warn "Will relocate the worker to a free port instead."
        ;;
    esac
  fi

  # If the port is still occupied, move the worker rather than fight for it.
  port_free() {
    if is_windows; then
      ! netstat -ano 2>/dev/null | tr -d '\r' | awk -v p=":$1" '$0 ~ p && $0 ~ /LISTEN/ {found=1} END {exit !found}'
    elif command -v lsof >/dev/null 2>&1; then
      [ -z "$(lsof -ti "tcp:$1" -sTCP:LISTEN 2>/dev/null)" ]
    else
      return 0
    fi
  }

  if [ -n "$HOLDER_PID" ] && ! port_free "$PORT"; then
    step "Relocating the worker to an unoccupied port"
    NEW_PORT=""
    for candidate in $((PORT + 1)) $((PORT + 2)) $((PORT + 13)) $((PORT + 23)) $((PORT + 101)); do
      if port_free "$candidate"; then NEW_PORT="$candidate"; break; fi
    done
    if [ -n "$NEW_PORT" ]; then
      info "moving worker port $PORT -> $NEW_PORT in $MEM_SETTINGS"
      json_set "$MEM_SETTINGS" CLAUDE_MEM_WORKER_PORT "$NEW_PORT" number \
        && PORT="$NEW_PORT"
    else
      warn "could not find a free port near $PORT"
    fi
  fi

  # ------------------------------------------------------------------------
  # 5. Clear stale worker metadata so the spawner stops deferring to a corpse
  # ------------------------------------------------------------------------
  step "Clearing stale worker metadata"
  for stale in "$MEM_DIR/worker.pid" "$MEM_DIR/worker.json" "$MEM_DIR/supervisor.json"; do
    if [ -f "$stale" ]; then
      info "removing $stale"
      run rm -f "$stale"
    fi
  done
fi

# ---------------------------------------------------------------------------
# 6. Reset the failure counter — this is what unblocks prompts
# ---------------------------------------------------------------------------
step "Resetting the consecutive-failure counter"
if [ -f "$STATE_FILE" ]; then
  info "removing $STATE_FILE"
  run rm -f "$STATE_FILE"
  info "the hook recreates it on demand, starting from zero"
else
  info "nothing to reset"
fi

# ---------------------------------------------------------------------------
# 7. Restart the worker
# ---------------------------------------------------------------------------
if [ "$WORKER_UP" -eq 1 ]; then
  step "Skipping worker restart"
  info "the worker is already healthy — leaving the running process alone"
elif [ -n "$PLUGIN_ROOT" ]; then
  step "Restarting the worker"
  ENTRY=""
  for candidate in \
    "$PLUGIN_ROOT/scripts/worker-cli.js" \
    "$PLUGIN_ROOT/scripts/worker-service.cjs" \
    "$PLUGIN_ROOT/scripts/worker.cjs"
  do
    if [ -f "$candidate" ]; then ENTRY="$candidate"; break; fi
  done

  if [ -z "$ENTRY" ]; then
    warn "no worker entry point under $PLUGIN_ROOT/scripts"
    warn "list that directory and run its worker script with 'start' manually."
  else
    info "entry point: $ENTRY"
    export CLAUDE_MEM_WORKER_PORT="$PORT"
    export CLAUDE_MEM_WORKER_HOST="$HOST"
    if [ "$DRY_RUN" -eq 1 ]; then
      printf '    [dry-run] %s "%s" start\n' "$NODE" "$ENTRY"
    else
      "$NODE" "$ENTRY" start >/dev/null 2>&1 &
      info "started; waiting for it to bind..."
      for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
        if worker_healthy; then break; fi
        sleep 1
      done
    fi
  fi
fi

# ---------------------------------------------------------------------------
# 8. Durable mitigation: an outage should warn, not block
# ---------------------------------------------------------------------------
if [ "$FAIL_OPEN" -eq 1 ]; then
  step "Making hook failures non-blocking"
  info "setting CLAUDE_MEM_HOOK_FAIL_LOUD_THRESHOLD=1000000 in $CLAUDE_SETTINGS"
  info "the hook keeps counting failures but never crosses the threshold,"
  info "so a dead worker degrades memory capture instead of blocking prompts."
  json_set "$CLAUDE_SETTINGS" env.CLAUDE_MEM_HOOK_FAIL_LOUD_THRESHOLD 1000000 string
  info "restart Claude Code for the env change to take effect"
fi

# ---------------------------------------------------------------------------
# 9. Verdict
# ---------------------------------------------------------------------------
step "Result"
if [ "$DRY_RUN" -eq 1 ]; then
  info "dry run — nothing was changed. Re-run without --dry-run to apply."
  exit 0
fi

if worker_healthy; then
  printf '    OK: worker healthy at http://%s:%s and the counter is clear.\n' "$HOST" "$PORT"
  printf '    Start a new Claude Code session; prompts should submit normally.\n'
  exit 0
fi

printf '    Counter cleared, but the worker is still not answering on %s.\n' "$PORT"
printf '\n    The counter reset alone buys you %s more prompts before the hook\n' "${CLAUDE_MEM_HOOK_FAIL_LOUD_THRESHOLD:-3}"
printf '    starts blocking again. To stop the bleeding for good, either:\n'
printf '      %s --fail-open    # outages warn instead of block\n' "$0"
printf '      %s --disable      # turn the claude-mem hooks off entirely\n' "$0"
printf '\n    Then check %s/logs/ for why the worker will not start.\n' "$MEM_DIR"
exit 1
