#!/bin/sh
# Automatic synchronization for the Hermes memory repository.
#
# Modes:
#   sync  commit local changes, pull (fast-forward/rebase), push
#   pull  pull only (used by subscriber notifications and boot services)
#   push  commit local changes and push only
#
# The canonical bare remote lives on Michael's phone. The phone's Hermes is
# the single writer; other machines mostly pull. A lock directory prevents
# overlapping runs from cron, timers, hooks, and boot services.
set -u

REPO="${HERMES_MEMORY_REPO:-$HOME/hermes-memory}"
MODE="${1:-sync}"
LOG="$REPO/.git/sync.log"
LOCK="$REPO/.git/sync.lock"

cd "$REPO" || exit 1
mkdir -p "$(dirname "$LOG")"
log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG"; }

if ! mkdir "$LOCK" 2>/dev/null; then
    # Stale lock older than 10 minutes is broken automatically.
    if [ -n "$(find "$LOCK" -maxdepth 0 -mmin +10 2>/dev/null)" ]; then
        rmdir "$LOCK" 2>/dev/null || true
        mkdir "$LOCK" 2>/dev/null || { log "lock held, skipping ($MODE)"; exit 0; }
    else
        log "lock held, skipping ($MODE)"
        exit 0
    fi
fi
trap 'rmdir "$LOCK" 2>/dev/null || true' EXIT INT TERM

commit_dirty() {
    if [ -n "$(git status --porcelain)" ]; then
        git add -A
        git commit -qm "memory: auto-sync $(hostname) $(date '+%Y-%m-%d %H:%M:%S')" \
            && log "committed local changes"
    fi
}

pull_latest() {
    git fetch -q origin main 2>>"$LOG" || { log "fetch failed (offline?)"; return 1; }
    if git merge -q --ff-only origin/main 2>>"$LOG"; then
        log "pull ok at $(git rev-parse --short HEAD)"
    elif git rebase -q origin/main 2>>"$LOG"; then
        log "pull ok via rebase at $(git rev-parse --short HEAD)"
    else
        git rebase --abort 2>/dev/null || true
        log "ERROR: pull conflict, manual resolution needed"
        return 1
    fi
}

push_latest() {
    if git push -q origin main 2>>"$LOG"; then
        log "push ok at $(git rev-parse --short HEAD)"
    else
        log "push failed (offline?), will retry on next sync"
        return 1
    fi
}

case "$MODE" in
    pull)
        pull_latest
        ;;
    push)
        commit_dirty
        push_latest
        ;;
    sync)
        commit_dirty
        pull_latest || true
        push_latest || true
        ;;
    *)
        echo "usage: $0 [sync|pull|push]" >&2
        exit 2
        ;;
esac
