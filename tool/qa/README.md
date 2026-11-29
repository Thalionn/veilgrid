# VeilGrid QA harness

Repeatable release checks against a real phone (and optionally the Android
emulator). Each run leaves raw evidence, a `metrics-battery.json`, and a
Markdown report in `qa-out/<timestamp>/`.

## Requirements

- `adb` from `$ANDROID_HOME` (default `~/android-sdk`) with the phone
  authorized and unlocked once for the first connection.
- The phone must stay untouched during a run: the harness turns the screen
  off, waits for the node to park, then measures.
- For `outbox`, a running emulator (`EMU`, default `emulator-5558`) with the
  app installed and at least one linked contact on the phone.

## Commands

```bash
tool/qa/qa.sh suite          # meta + restart + park + battery + foreground + hygiene (~15 min)
tool/qa/qa.sh restart        # restart/persistence checks
tool/qa/qa.sh park           # screen off and wait for DETACH parked
tool/qa/qa.sh battery 600    # measure a parked window (seconds)
tool/qa/qa.sh foreground     # PSS, frame counts, CPU line
tool/qa/qa.sh hygiene        # scan logcat for addresses/coords/tokens
tool/qa/qa.sh outbox         # offline send -> kept -> delivered (emulator)
tool/qa/qa.sh baseline       # save this run's battery metrics as the baseline
tool/qa/qa.sh compare FILE   # compare current metrics with a baseline
```

Environment: `PHONE`, `EMU`, `PKG`, `MEASURE`, `PARK_WAIT`, `OUT`,
`ANDROID_HOME`.

## What the suite asserts

| Check | Pass condition |
|---|---|
| App restart | process running, no fatal exception |
| Motion sensor | `MOTION significant motion armed` |
| Persistence | `LOC restored N` when positions exist |
| Parking | `DETACH parked` within `PARK_WAIT`, then `state=detached (parked)` |
| Parked battery | mAh/min <= 0.06, GNSS <= 5 s, Wi-Fi <= 5 s |
| Foreground | PSS and frame counters captured |
| Log hygiene | zero full addresses, coordinates or invite tokens in logcat |

Thresholds live in `thresholds.json`.

## Baseline workflow

```bash
tool/qa/qa.sh suite
tool/qa/qa.sh baseline          # writes tool/qa/baselines/latest.json
# after the next build:
tool/qa/qa.sh suite
tool/qa/qa.sh compare           # prints baseline vs new deltas
```

Commit `baselines/latest.json` when a release is accepted so the next
release has a reference point.

## Caveats

- USB + adb keeps the CPU awake; unplugged doze will measure lower than the
  parked numbers here.
- The battery window attributes energy to the app UID; screen and radio
  energy are counted elsewhere.
- The emulator has no significant-motion sensor and its battery counters are
  not comparable to a phone.
- `battery` assumes the node is already parked (run `park` first, or use the
  suite).
