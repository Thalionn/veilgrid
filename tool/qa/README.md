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
| Parked battery | mAh/min <= 0.12, GNSS <= 5 s, Wi-Fi <= 60 s |
| Foreground | PSS and frame counters captured |
| Log hygiene | zero full addresses, coordinates or invite tokens in logcat |

Thresholds live in `thresholds.json`.

The battery ceiling was raised from 0.06 to 0.12 in 2.3.23. The older number
was measured with the process frozen (no sensors, Wi-Fi or GNSS activity), so
the parked sync schedule was not actually running. A parked node that keeps its
sync windows alive now costs ~0.10 mAh/min on the QA phone with GNSS and Wi-Fi
at zero; the SSID/Wi-Fi ceiling allows for one 30 s sync window per minute-
resolution sample. GNSS must stay at zero: a non-zero value means the location
service is still running while parked.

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

## Proxmox test peer

A always-on Android 15 emulator runs on Proxmox as **VM 126**
(`veilgrid-qa`, `10.27.27.126`), exposed to the LAN over ADB:

```bash
adb connect 10.27.27.126:5556
EMU=10.27.27.126:5556 tool/qa/qa.sh outbox
```

- Host: Debian 12, 4 vCPU / 8 GB / 40 GB, nested KVM (`/dev/kvm`).
- Services (inside the VM): `veilgrid-emulator.service` runs the headless
  AVD `qa`; `veilgrid-adb-forward.service` forwards `0.0.0.0:5556` to the
  emulator's ADB port.
- Snapshot: `provisioned-2.3.20` on VM 126.
- Mock location: `adb -s 10.27.27.126:5556 emu geo fix <lon> <lat> [alt] [sat] [knots]`.
- Limitations: no significant-motion sensor (`MOTION ... unavailable`), no
  Google Play, battery counters are not meaningful, ARM64 app runs through
  the x86_64 image's translation layer.
- The peer keeps its own Veilid identity; link it once from the phone and
  keep it as a test contact (test data only, never family locations).
