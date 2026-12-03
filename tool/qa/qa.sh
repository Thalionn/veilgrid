#!/usr/bin/env bash
# VeilGrid QA / release benchmark harness.
#
# Runs the repeatable checks against a real phone (and optionally the
# emulator), writes raw evidence plus a JSON/Markdown report, and can save a
# baseline to compare later builds against.
#
# Usage:
#   tool/qa/qa.sh suite                  # full run (about 15-20 min)
#   tool/qa/qa.sh meta                   # device/app metadata only
#   tool/qa/qa.sh restart                # restart + persistence checks
#   tool/qa/qa.sh park                   # park the node (screen off)
#   tool/qa/qa.sh battery [seconds]      # parked battery window
#   tool/qa/qa.sh foreground             # memory / CPU / frame profile
#   tool/qa/qa.sh hygiene                # log privacy scan
#   tool/qa/qa.sh outbox                 # parked-recipient/offline outbox (needs emulator)
#   tool/qa/qa.sh baseline               # copy this run's metrics to baselines/latest.json
#   tool/qa/qa.sh compare [file]         # compare current metrics with a baseline
#
# Env:
#   PHONE (default R5CR60BCVMW), EMU (default emulator-5558), PKG
#   MEASURE seconds (default 420), PARK_WAIT seconds (default 420)
#   OUT output directory (default qa-out/<timestamp>)
#   ANDROID_HOME (default $HOME/android-sdk)
set -uo pipefail

PHONE="${PHONE:-R5CR60BCVMW}"
EMU="${EMU:-emulator-5558}"
PKG="${PKG:-app.thalionn.veilgrid}"
SDK="${ANDROID_HOME:-$HOME/android-sdk}"
ADB="$SDK/platform-tools/adb"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
STAMP="$(date +%Y%m%d-%H%M%S)"
OUT="${OUT:-$ROOT/qa-out/$STAMP}"
MEASURE="${MEASURE:-420}"
PARK_WAIT="${PARK_WAIT:-420}"
THRESHOLDS="$ROOT/tool/qa/thresholds.json"
mkdir -p "$OUT/raw" "$OUT/logs"

PASS=0; FAIL=0; SKIP=0
ok()  { printf 'PASS  %s\n' "$*"; PASS=$((PASS+1)); }
bad() { printf 'FAIL  %s\n' "$*"; FAIL=$((FAIL+1)); }
skip(){ printf 'SKIP  %s\n' "$*"; SKIP=$((SKIP+1)); }

p() { "$ADB" -s "$PHONE" "$@"; }
e() { "$ADB" -s "$EMU" "$@"; }
have_phone() { p shell echo ok >/dev/null 2>&1; }
have_emu()   { e shell echo ok >/dev/null 2>&1; }
uid_of()     { p shell cmd package list packages -U 2>/dev/null | sed -n "s/^package:$PKG uid:\([0-9]*\).*/\1/p" | head -1; }
diag()       { p logcat -d | grep -E '\[Diag\]'; }

need_phone() {
  have_phone || { echo "phone $PHONE is not available/authorized" >&2; exit 2; }
}

meta() {
  need_phone
  local uid; uid="$(uid_of)"
  echo "$uid" > "$OUT/uid.txt"
  {
    echo "timestamp=$STAMP"
    echo "commit=$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
    echo "version=$(p shell dumpsys package "$PKG" | sed -n 's/.*versionName=\(.*\)/\1/p' | head -1 | tr -d '\r')"
    echo "build=$(p shell dumpsys package "$PKG" | sed -n 's/.*versionCode=\([0-9]*\).*/\1/p' | head -1 | tr -d '\r')"
    echo "uid=$uid"
    echo "phone=$(p shell getprop ro.product.model | tr -d '\r')"
    echo "android=$(p shell getprop ro.build.version.release | tr -d '\r')"
    echo "battery=$(p shell dumpsys battery | sed -n 's/.*level: \([0-9]*\).*/\1/p' | head -1 | tr -d '\r')"
  } | tee "$OUT/meta.txt"
}

t_restart() {
  echo "--- restart / persistence ---"
  p shell am force-stop "$PKG" >/dev/null 2>&1
  sleep 2
  p logcat -c >/dev/null 2>&1
  p shell am start -n "$PKG/.MainActivity" >/dev/null 2>&1
  sleep 25
  p logcat -d > "$OUT/raw/restart.log"
  local pid; pid="$(p shell pidof "$PKG" | tr -d '\r')"
  [ -n "$pid" ] && ok "app running after restart (pid $pid)" || bad "app not running after restart"
  grep -q 'MOTION significant motion armed' "$OUT/raw/restart.log" \
    && ok "significant-motion sensor armed" \
    || bad "significant-motion sensor not armed"
  if grep -q 'LOC restored' "$OUT/raw/restart.log"; then
    ok "last known positions restored: $(grep 'LOC restored' "$OUT/raw/restart.log" | tail -1 | sed 's/.*LOC //')"
  else
    skip "no restored-position line (no saved positions yet)"
  fi
  grep -q 'FATAL EXCEPTION' "$OUT/raw/restart.log" && bad "fatal exception at start" || ok "no fatal exception at start"
}

t_park() {
  echo "--- parking ---"
  local prev_stay; prev_stay="$(p shell settings get global stay_on_while_plugged_in | tr -d '\r')"
  echo "${prev_stay:-null}" > "$OUT/raw/stay_on.txt"
  p shell settings put global stay_on_while_plugged_in 0 >/dev/null 2>&1
  p shell input keyevent 223 >/dev/null 2>&1
  local waited=0
  while [ "$waited" -lt "$PARK_WAIT" ]; do
    sleep 15; waited=$((waited+15))
    if diag | grep -q 'DETACH parked'; then break; fi
    # A notification can wake the screen; with no keyguard the activity
    # resumes and never parks. Put it back to sleep.
    if p shell dumpsys power 2>/dev/null | grep -q 'mWakefulness=Awake'; then
      p shell input keyevent 223 >/dev/null 2>&1
    fi
  done
  # Give the per-minute diagnostics up to two ticks so the parked state line
  # lands even when the timer phase or a skipped doze tick delays it.
  sleep 120
  p logcat -d > "$OUT/raw/park.log"
  if grep -q 'DETACH parked' "$OUT/raw/park.log"; then
    ok "node parked (waited ${waited}s)"
  else
    bad "node did not park within ${PARK_WAIT}s"
  fi
  grep -qE 'state=(detached|off) \(parked\)' "$OUT/raw/park.log" \
    && ok "parked diagnostics line present" \
    || bad "no parked diagnostics line"
}

t_battery() {
  echo "--- parked battery window (${MEASURE}s) ---"
  p shell dumpsys batterystats --reset >/dev/null 2>&1
  sleep "$MEASURE"
  p shell dumpsys batterystats > "$OUT/raw/batterystats.txt"
  python3 "$ROOT/tool/qa/analyze.py" battery \
    --batt "$OUT/raw/batterystats.txt" \
    --uid "$(cat "$OUT/uid.txt")" \
    --seconds "$MEASURE" \
    --thresholds "$THRESHOLDS" \
    --json "$OUT/metrics-battery.json" | tee "$OUT/raw/battery.txt"
  local verdict; verdict="$(python3 -c "import json;print(json.load(open('$OUT/metrics-battery.json'))['verdict'])")"
  [ "$verdict" = "PASS" ] && ok "parked battery within thresholds" || bad "parked battery over thresholds"
}

t_foreground() {
  echo "--- foreground profile ---"
  p shell am start -n "$PKG/.MainActivity" >/dev/null 2>&1
  sleep 15
  p shell dumpsys meminfo "$PKG" > "$OUT/raw/meminfo.txt" 2>&1
  p shell dumpsys gfxinfo "$PKG" > "$OUT/raw/gfxinfo.txt" 2>&1
  p shell dumpsys cpuinfo > "$OUT/raw/cpuinfo.txt" 2>&1
  local mem janky frames
  mem="$(awk '/TOTAL PSS:/{print $3; exit}' "$OUT/raw/meminfo.txt")"
  frames="$(awk '/Total frames rendered:/{print $4; exit}' "$OUT/raw/gfxinfo.txt")"
  janky="$(awk '/Janky frames:/{print $3; exit}' "$OUT/raw/gfxinfo.txt")"
  echo "mem_pss_kb=${mem:-?} frames=${frames:-?} janky=${janky:-?}" | tee "$OUT/raw/foreground.txt"
  [ -n "${mem:-}" ] && ok "memory captured (PSS ${mem} kB)" || skip "memory not captured"
  grep -qi 'thalionn' "$OUT/raw/cpuinfo.txt" && ok "foreground CPU captured" || skip "no CPU line for app"
}

t_hygiene() {
  echo "--- log hygiene ---"
  p logcat -d > "$OUT/raw/hygiene.log"
  python3 "$ROOT/tool/qa/analyze.py" hygiene \
    --log "$OUT/raw/hygiene.log" \
    --json "$OUT/metrics-hygiene.json" | tee "$OUT/raw/hygiene.txt"
  local violations; violations="$(python3 -c "import json;print(json.load(open('$OUT/metrics-hygiene.json'))['violations'])")"
  [ "$violations" -eq 0 ] && ok "no secrets/coordinates in logs" || bad "$violations log hygiene violation(s)"
}

t_outbox() {
  echo "--- outbox: offline send and delivery ---"
  if ! have_emu; then skip "emulator $EMU not available"; return; fi
  e shell am start -n "$PKG/.MainActivity" >/dev/null 2>&1
  sleep 5
  e shell cmd connectivity airplane-mode enable >/dev/null 2>&1
  sleep 3
  # Locate the share button instead of hard-coding a layout.
  e shell uiautomator dump /sdcard/ui.xml >/dev/null 2>&1
  e pull /sdcard/ui.xml "$OUT/raw/peer-ui.xml" >/dev/null 2>&1
  local xy
  xy="$(python3 - "$OUT/raw/peer-ui.xml" <<'PYTAP'
import re, sys, xml.etree.ElementTree as ET
try:
    tree = ET.parse(sys.argv[1])
except Exception:
    print("1017 137"); raise SystemExit
for n in tree.iter("node"):
    if "Share my location" in (n.get("content-desc") or ""):
        x1, y1, x2, y2 = map(int, re.findall(r"\d+", n.get("bounds")))
        print((x1 + x2) // 2, (y1 + y2) // 2)
        break
else:
    print("1017 137")
PYTAP
)"
  # shellcheck disable=SC2086
  e shell input tap $xy >/dev/null 2>&1
  sleep 15
  e logcat -d > "$OUT/raw/outbox-offline.log"
  if grep -q 'OUTBOX no contact accepted the fix; kept for retry' "$OUT/raw/outbox-offline.log"; then
    ok "fix kept while offline"
  else
    bad "fix not kept while offline"
  fi
  e shell cmd connectivity airplane-mode disable >/dev/null 2>&1
  local waited=0
  while [ "$waited" -lt 180 ]; do
    sleep 15; waited=$((waited+15))
    if e logcat -d | grep -q 'OUTBOX pending fix delivered'; then break; fi
  done
  e logcat -d > "$OUT/raw/outbox-reconnect.log"
  grep -q 'OUTBOX pending fix delivered' "$OUT/raw/outbox-reconnect.log" \
    && ok "pending fix delivered after reconnect" \
    || bad "pending fix not delivered within 180s"
}

restore_stay() {
  local prev="15"
  [ -f "$OUT/raw/stay_on.txt" ] && prev="$(cat "$OUT/raw/stay_on.txt")"
  case "$prev" in null|'') prev=15 ;; esac
  p shell settings put global stay_on_while_plugged_in "$prev" >/dev/null 2>&1
}

suite() {
  meta
  local prev_zen; prev_zen="$(p shell settings get global zen_mode | tr -d '\r')"
  ZEN_PREV="${prev_zen:-0}"
  p shell settings put global zen_mode 3 >/dev/null 2>&1
  t_restart
  t_park
  t_battery
  restore_stay
  t_foreground
  t_hygiene
  p shell settings put global zen_mode "${ZEN_PREV:-0}" >/dev/null 2>&1
  p logcat -d > "$OUT/raw/final.log" 2>/dev/null
}

report() {
  local metrics=""
  [ -f "$OUT/metrics-battery.json" ] && metrics="$OUT/metrics-battery.json"
  python3 "$ROOT/tool/qa/analyze.py" report \
    --out "$OUT" \
    --meta "$OUT/meta.txt" \
    --battery "$metrics" \
    --hygiene "$OUT/metrics-hygiene.json" \
    --pass "$PASS" --fail "$FAIL" --skip "$SKIP"
  echo
  echo "Results: PASS=$PASS FAIL=$FAIL SKIP=$SKIP"
  echo "Artifacts: $OUT"
}

case "${1:-suite}" in
  meta) meta ;;
  restart) meta; t_restart ;;
  park) meta; t_park ;;
  battery) meta; t_battery ;;
  foreground) meta; t_foreground ;;
  hygiene) meta; t_hygiene ;;
  outbox) meta; t_outbox ;;
  suite) suite; report ;;
  baseline)
    need_phone
    mkdir -p "$ROOT/tool/qa/baselines"
    cp "$OUT/metrics-battery.json" "$ROOT/tool/qa/baselines/latest.json"
    echo "baseline written to tool/qa/baselines/latest.json"
    ;;
  compare)
    base="${2:-$ROOT/tool/qa/baselines/latest.json}"
    python3 "$ROOT/tool/qa/analyze.py" compare --base "$base" --new "$OUT/metrics-battery.json"
    ;;
  *)
    echo "usage: $0 {suite|meta|restart|park|battery|foreground|hygiene|outbox|baseline|compare}" >&2
    exit 1
    ;;
esac
