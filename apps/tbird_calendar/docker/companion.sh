#!/bin/sh
# tbird-calendar companion: one loop, one process.
#
# Every FETCH_EVERY seconds it downloads each calendar feed. Every minute it
# renders tbird_calendar.star twice from those copies:
#   mode=alert    renders only while an event is in its heads-up or urgent
#                 stage, and that frame doesn't change for the whole stage, so
#                 a new frame means a new stage: push it with background=false
#                 (the device interrupts whatever is showing) plus a sound.
#   mode=display  the normal view, pushed with background=true to keep the
#                 app's slot in the rotation current.
#
# Feeds are passed to pixlet as text in a JSON config file (-c) because pixlet
# has no HTTP cache between runs without Redis: letting the app fetch its own
# URLs would download every feed every minute.
#
# Required env: TRONBYT_URL, DEVICE_ID, API_KEY, CAL1_URL (CAL2-4 optional).
# Never log the calendar URLs: a Google "secret address" is a credential.
set -u

: "${TRONBYT_URL:?set TRONBYT_URL}" "${DEVICE_ID:?set DEVICE_ID}" "${API_KEY:?set API_KEY}"
INSTALL_ID="${INSTALL_ID:-tbirdcalendar}"
FETCH_EVERY="${FETCH_EVERY:-300}"
ROTATION="${ROTATION:-true}"
ALERT_SOUND="${ALERT_SOUND:-chime}"
APP="${APP:-/app/tbird_calendar.star}"
PIXLET="${PIXLET_BIN:-pixlet}"
WORK="${WORK_DIR:-/tmp/tbirdcal}"
mkdir -p "$WORK"

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*"; }

fetch_feeds() {
    for n in 1 2 3 4; do
        eval url="\${CAL${n}_URL:-}"
        [ -n "$url" ] || continue
        case "$url" in webcal://*) url="https://${url#webcal://}" ;; esac
        if curl -fsS -m 30 -o "$WORK/cal$n.tmp" "$url" 2>/dev/null; then
            mv "$WORK/cal$n.tmp" "$WORK/cal$n.ics"
        else
            log "calendar $n: download failed (keeping the last good copy, if any)"
        fi
    done
}

# Writes $WORK/config-<mode>.json for pixlet -c.
build_config() {
    mode="$1"
    filter='{mode: $mode, "$tz": $tz, days_ahead: $days, warn_minutes: $warn, urgent_minutes: $urgent, flash: $flash, show_all_day: $allday, use_24h: $h24}'
    set --
    for n in 1 2 3 4; do
        eval url="\${CAL${n}_URL:-}"
        [ -n "$url" ] || continue
        if [ -s "$WORK/cal$n.ics" ]; then
            set -- "$@" --rawfile "ics$n" "$WORK/cal$n.ics"
        else
            set -- "$@" --arg "ics$n" "-"
        fi
        filter="$filter + {cal${n}_ics: \$ics$n}"
        eval color="\${CAL${n}_COLOR:-}"
        if [ -n "$color" ]; then
            set -- "$@" --arg "color$n" "$color"
            filter="$filter + {cal${n}_color: \$color$n}"
        fi
    done
    jq -n "$@" \
        --arg mode "$mode" \
        --arg tz "${TIMEZONE:-America/New_York}" \
        --arg days "${DAYS_AHEAD:-2}" \
        --arg warn "${WARN_MINUTES:-10}" \
        --arg urgent "${URGENT_MINUTES:-2}" \
        --arg flash "${FLASH:-true}" \
        --arg allday "${SHOW_ALL_DAY:-true}" \
        --arg h24 "${USE_24H:-false}" \
        "$filter" >"$WORK/config-$mode.json"
}

# render <mode>: writes $WORK/<mode>.webp (0 bytes when the app shows nothing).
render() {
    "$PIXLET" render "$APP" -c "$WORK/config-$1.json" --silent -o "$WORK/$1.webp" >/dev/null 2>"$WORK/$1.err" || {
        log "render $1 failed: $(tail -n 3 "$WORK/$1.err")"
        return 1
    }
}

# push <file> <background true|false> [sound]
push() {
    jq -n \
        --rawfile img /dev/stdin \
        --arg id "$INSTALL_ID" \
        --argjson bg "$2" \
        --arg sound "${3:-}" \
        '{image: ($img | gsub("\\s"; "")), installationID: $id, background: $bg} + (if $sound != "" then {sound: $sound} else {} end)' \
        <<EOF | curl -fsS -m 15 -X POST "$TRONBYT_URL/v0/devices/$DEVICE_ID/push" \
            -H "Authorization: Bearer $API_KEY" \
            -H 'Content-Type: application/json' \
            --data-binary @- >/dev/null
$(base64 <"$1")
EOF
}

log "starting: installation=$INSTALL_ID rotation=$ROTATION fetch_every=${FETCH_EVERY}s sound=${ALERT_SOUND:-none}"
last_fetch=0
last_alert=""
while true; do
    now=$(date +%s)
    if [ $((now - last_fetch)) -ge "$FETCH_EVERY" ]; then
        fetch_feeds
        build_config alert
        build_config display
        last_fetch=$now
    fi

    if render alert && [ -s "$WORK/alert.webp" ]; then
        hash=$(sha256sum "$WORK/alert.webp" | cut -d' ' -f1)
        if [ "$hash" != "$last_alert" ]; then
            if push "$WORK/alert.webp" false "$ALERT_SOUND"; then
                last_alert=$hash
                log "alert pushed (interrupt)"
            else
                log "alert push failed; will retry next minute"
            fi
        fi
    else
        last_alert=""
    fi

    if [ "$ROTATION" = "true" ] && render display && [ -s "$WORK/display.webp" ]; then
        push "$WORK/display.webp" true || log "rotation push failed"
    fi

    sleep $((60 - $(date +%s) % 60))
done
