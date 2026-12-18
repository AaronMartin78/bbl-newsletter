#!/usr/bin/env bash
# Daily pipeline run on HUB: collect -> schedule -> cluster -> summarize ->
# render -> publish, then NAS backup and Uptime Kuma heartbeat.
# Called by CM4 over SSH after wake (deploy/cm4/bbl-newsletter-wake.sh),
# runnable by hand any time. Idempotent: a re-run resumes.
set -o pipefail
cd "$(dirname "$0")"
export PATH="$HOME/.local/bin:$PATH"   # uv; non-interactive ssh skips .bashrc

LOG="data/run-$(date +%F).log"
exec > >(tee -a "$LOG") 2>&1
echo "=== bbl-newsletter daily run $(date -Is) ==="

# Shutdown protection comes from "bbl_newsletter" in HUB's auto-shutdown
# PROTECTED_PROCESSES (added 2026-10-24). systemd-inhibit was dropped: it is
# refused in non-interactive ssh sessions ("Failed to inhibit: Access
# denied"), which killed the first CM4-triggered run before the pipeline ran.
uv run python -m bbl_newsletter --config config.yaml run
status=$?

# One-line secret file, NOT in the vault (vault documents it as <push-url>).
KUMA_URL_FILE="$HOME/.config/bbl-newsletter/kuma-push-url"

if [ $status -eq 0 ]; then
    BACKUP_DIR=/mnt/data_lake/newsletters/bbl   # NAS CIFS mount on HUB
    if mountpoint -q /mnt/data_lake; then
        mkdir -p "$BACKUP_DIR"
        if rsync -a data/ "$BACKUP_DIR/data/" && rsync -a site/ "$BACKUP_DIR/site/"; then
            echo "NAS backup done: $BACKUP_DIR"
        else
            echo "BACKUP FAILED: rsync to $BACKUP_DIR"
            status=1
        fi
    else
        echo "WARN: /mnt/data_lake not mounted, NAS backup skipped"
    fi
    # Box-score guard (added 2026-12-18). The canonical bbl.db behind the
    # score cards went stale for nine days (Hermes collector HTTP 401) and
    # editions went out with "Box score unavailable" until someone read them.
    # Report placeholders in today's edition, or a bbl.db older than a week,
    # as "down" in Kuma. The run still exits 0: the edition itself is fine.
    guard_msg=""
    edition_file="site/bbl/$(date +%F).qmd"
    if [ -f "$edition_file" ]; then
        missing=$(grep -c 'Box score unavailable' "$edition_file")
        [ "${missing:-0}" -gt 0 ] && guard_msg="boxscore-missing-${missing}"
    fi
    boxscore_db=$(sed -n 's/^boxscore_database: *//p' config.yaml)
    if [ -n "$boxscore_db" ] && [ -f "$boxscore_db" ] && [ -n "$(find "$boxscore_db" -mtime +7)" ]; then
        guard_msg="${guard_msg:+$guard_msg,}boxscore-db-stale"
    fi
    [ -n "$guard_msg" ] && echo "WARN: box-score guard: $guard_msg"
    # Re-check status: the backup above may have failed after a good
    # pipeline run, and "up" must only ever mean everything succeeded.
    if [ -f "$KUMA_URL_FILE" ]; then
        if [ $status -eq 0 ] && [ -z "$guard_msg" ]; then
            curl -fsS "$(cat "$KUMA_URL_FILE")?status=up&msg=edition-ok" >/dev/null \
                || echo "WARN: Kuma heartbeat failed"
        elif [ $status -eq 0 ]; then
            curl -fsS "$(cat "$KUMA_URL_FILE")?status=down&msg=${guard_msg}" >/dev/null \
                || echo "WARN: Kuma heartbeat failed"
        else
            curl -fsS "$(cat "$KUMA_URL_FILE")?status=down&msg=backup-failed" >/dev/null \
                || true
        fi
    fi
else
    echo "RUN FAILED with status $status"
    if [ -f "$KUMA_URL_FILE" ]; then
        curl -fsS "$(cat "$KUMA_URL_FILE")?status=down&msg=run-failed-$status" >/dev/null \
            || true
    fi
fi
exit $status
