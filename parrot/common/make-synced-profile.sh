#!/usr/bin/env bash
# Build the Firefox profile that every visit of a batch starts from: a plain
# profile without add-ons whose Remote Settings sync has finished.
#
#   make-synced-profile.sh            (once per run, as a setup-command)
#
# WHY
#
# A new Firefox profile downloads Mozilla's Remote Settings about 30 s after its
# first start: the CRLite certificate revocation filter and its daily deltas,
# the intermediate certificates, the add-on blocklist and about 60 smaller
# collections. On 2026-11-30 that was 33.4 MB in about 5 s, from
# firefox-settings-attachments.cdn.mozilla.net and
# firefox.settings.services.mozilla.com. Until the end of November every batch
# visit had a fresh profile from common/setup-profile.sh, so every measured
# visit contained this download, about 17 to 22 s into the visit phase. A
# visitor's Firefox has this data already and only fetches a small update once
# a day.
#
# So this script starts Firefox once on about:blank, waits until the sync has
# written its data and the network has gone quiet, quits Firefox the normal way
# and removes what the first start left that a site could see. What remains is
# the synced state: security_state/ with the CRLite filter, the Remote Settings
# database under storage/permanent/, and in prefs.js the time of the last poll
# (services.settings.last_update_seconds and
# app.update.lastUpdateTime.services-settings-poll-changes). Firefox polls again
# only when that time is 24 h old, far longer than a run.
# common/fresh-profile.sh copies the result for every visit, so each visit
# still starts without cookies, site storage or HTTP cache.
#
# A FAILURE FAILS THE RUN
#
# This runs as a setup-command, before GMT's idle phase. Without a synced
# template every visit of the run would contain the download again, so a
# template that is not complete stops the run here, and not 100 minutes later.
set -euo pipefail

export DISPLAY="${DISPLAY:-:99}"
HERE="$(dirname "$(readlink -f "$0")")"
TEMPLATE="${PARROT_TEMPLATE_PROFILE:-/tmp/parrot-profile-template}"
PROXY="http://${PARROT_PROXY_HOST:-squid}:${PARROT_PROXY_PORT:-3128}"
# The sync started 30 to 35 s after the first start on 2026-11-30. MIN_SECONDS
# keeps Firefox up past that even if the files appear early, MAX_SECONDS gives
# up, QUIET_SECONDS is how long the network has to stay quiet at the end.
MIN_SECONDS="${PARROT_SYNC_MIN_SECONDS:-45}"
MAX_SECONDS="${PARROT_SYNC_MAX_SECONDS:-240}"
QUIET_SECONDS="${PARROT_SYNC_QUIET_SECONDS:-10}"
QUIET_BYTES=100000
RX=/sys/class/net/eth0/statistics/rx_bytes

log() { printf '[synced-profile] %s\n' "$*"; }
die() { printf '[synced-profile] FATAL: %s\n' "$*" >&2; exit 1; }

# The visits reach the web only through squid. Wait for it, so that the sync
# does not fail on a proxy that is still starting.
for i in $(seq 1 90); do
    if curl -fs -o /dev/null --max-time 5 --proxy "$PROXY" --insecure https://www.mozilla.org/; then
        break
    fi
    (( i == 90 )) && die "squid at ${PROXY} did not answer within 90 s"
    sleep 1
done

pkill -f -- "--profile ${TEMPLATE} " 2>/dev/null || true
rm -rf "$TEMPLATE"
PARROT_CONSENT=none PARROT_URL=about:blank bash "${HERE}/setup-profile.sh" firefox "$TEMPLATE"

rx_now() { if [[ -r "$RX" ]]; then cat "$RX"; else echo 0; fi; }
rx_start=$(rx_now)
log "starting Firefox on about:blank and waiting for its Remote Settings sync"
bash "${HERE}/launch-browser.sh" firefox "$TEMPLATE" about:blank >/tmp/parrot-synced-profile.log 2>&1 &
started=$SECONDS

synced() {
    [[ -s "$TEMPLATE/security_state/crlite.filter" && -s "$TEMPLATE/security_state/data.safe.bin" ]]
}
quiet_since=$SECONDS
last_rx=$(rx_now)
while true; do
    sleep 1
    now_rx=$(rx_now)
    if (( now_rx - last_rx > QUIET_BYTES / QUIET_SECONDS )); then
        quiet_since=$SECONDS
    fi
    last_rx=$now_rx
    up=$(( SECONDS - started ))
    if (( up >= MIN_SECONDS )) && synced && (( SECONDS - quiet_since >= QUIET_SECONDS )); then
        break
    fi
    if (( up >= MAX_SECONDS )); then
        die "no complete sync within ${MAX_SECONDS} s (crlite.filter: $(ls -l "$TEMPLATE/security_state/crlite.filter" 2>&1)). Log: $(tail -c 500 /tmp/parrot-synced-profile.log)"
    fi
done
log "synced after $(( SECONDS - started )) s, $(( ($(rx_now) - rx_start) / 1000000 )) MB received"

# SIGTERM makes Firefox quit the normal way, which writes prefs.js with the
# time of the poll. A SIGKILL could lose it, and the copy would sync again.
pkill -TERM -f -- "--profile ${TEMPLATE} " 2>/dev/null || true
for _ in $(seq 1 60); do
    pgrep -f -- "--profile ${TEMPLATE} " >/dev/null 2>&1 || break
    sleep 0.5
done
pgrep -f -- "--profile ${TEMPLATE} " >/dev/null 2>&1 && die "Firefox did not quit within 30 s"

grep -q '"services.settings.last_update_seconds"' "$TEMPLATE/prefs.js" \
    || die "prefs.js has no services.settings.last_update_seconds, the sync state was not saved"
filter_bytes=$(stat -c %s "$TEMPLATE/security_state/crlite.filter")
(( filter_bytes > 1000000 )) || die "crlite.filter has only ${filter_bytes} bytes"

# Everything the first start left that a site could see or that would differ
# from a visitor's browser. startupCache stays: it holds Firefox's own compiled
# start-up code and nothing of a site, and it makes every start of a copy
# quieter, which is what the hidden start step waits for.
(
    cd "$TEMPLATE"
    rm -rf cache2 thumbnails safebrowsing crashes minidumps \
        storage/default/http* \
        cookies.sqlite* webappsstore.sqlite* places.sqlite* favicons.sqlite* \
        sessionstore* sessionCheckpoints.json SiteSecurityServiceState.bin \
        bounce-tracking-protection.sqlite* \
        content-prefs.sqlite* formhistory.sqlite* \
        lock .parentlock
)
log "template ready in ${TEMPLATE} ($(du -sh "$TEMPLATE" | cut -f1)), CRLite filter ${filter_bytes} bytes, $(ls "$TEMPLATE/security_state" | grep -c 'filter.delta$') deltas"
