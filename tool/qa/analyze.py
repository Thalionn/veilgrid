#!/usr/bin/env python3
"""Parse VeilGrid QA evidence into metrics and human-readable reports."""
from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

DUR_RE = re.compile(r"(?:(\d+)h)?\s*(?:(\d+)m)?\s*(?:(\d+)s)?\s*(?:(\d+)ms)?")
COMP_RE = re.compile(r"\b([a-z_]+(?::[a-z]+)?)=([0-9.]+)(?:\s*\(([^)]*)\))?")


def seconds(value: str | None) -> float:
    if not value:
        return 0.0
    m = DUR_RE.fullmatch(value.strip())
    if not m:
        return 0.0
    h, mi, s, ms = (int(x) if x else 0 for x in m.groups())
    return h * 3600 + mi * 60 + s + ms / 1000.0


def parse_uid(batt: str, uid: int) -> dict:
    """Return total mAh and per-component mAh/seconds for a UID block."""
    # The UID summary line, e.g. "  UID u0a342: 0.844 fgs: 0.695"
    # batterystats prints u<user>a<appid> with the 10000 app offset removed,
    # e.g. UID 10342 -> u0a342.
    user, appid = divmod(uid, 100000)
    display = appid - 10000 if appid >= 10000 else appid
    head = re.search(rf"^\s*UID u{user}a{display}:\s*([0-9.]+)", batt, re.M)
    total = float(head.group(1)) if head else None

    # Its breakdown follows on the next indented line(s).
    block = ""
    if head:
        rest = batt[head.end():].splitlines()
        # rest[0] is the remainder of the UID total line; rest[1] is the
        # component breakdown. Never include later UIDs.
        block = rest[1] if len(rest) > 1 else ""

    components: dict[str, dict] = {}
    for key, mah, dur in COMP_RE.findall(block):
        components[key] = {
            "mah": float(mah),
            "seconds": seconds(dur) if dur else None,
        }
    return {"total_mah": total, "components": components}


def battery(args) -> int:
    batt = Path(args.batt).read_text(errors="replace")
    parsed = parse_uid(batt, int(args.uid))
    thresholds = json.loads(Path(args.thresholds).read_text()) if args.thresholds else {}
    minutes = args.seconds / 60.0
    total = parsed["total_mah"]
    comps = parsed["components"]
    gnss = comps.get("gnss", {})
    wifi = comps.get("wifi", {})
    cpu = comps.get("cpu", {})

    rate = round(total / minutes, 4) if total is not None and minutes else None
    checks = {
        "mah_per_min": {
            "value": rate,
            "max": thresholds.get("parked_mah_per_min_max"),
        },
        "gnss_seconds": {
            "value": gnss.get("seconds"),
            "max": thresholds.get("parked_gnss_seconds_max"),
        },
        "wifi_seconds": {
            "value": wifi.get("seconds"),
            "max": thresholds.get("parked_wifi_seconds_max"),
        },
    }
    failed = []
    if total is None:
        failed.append("uid_not_found")
    for name, c in checks.items():
        if c["value"] is None or c["max"] is None:
            continue
        if c["value"] > c["max"]:
            failed.append(name)

    result = {
        "uid": int(args.uid),
        "seconds": args.seconds,
        "total_mah": total,
        "mah_per_min": rate,
        "mah_per_hour": round(rate * 60, 3) if rate is not None else None,
        "gnss_mah": gnss.get("mah"),
        "gnss_seconds": gnss.get("seconds") or 0.0,
        "wifi_mah": wifi.get("mah") or 0.0,
        "wifi_seconds": wifi.get("seconds") or 0.0,
        "cpu_mah": cpu.get("mah") or 0.0,
        "components": comps,
        "checks": checks,
        "failed": failed,
        "verdict": "PASS" if not failed else "FAIL",
    }
    if args.json:
        Path(args.json).write_text(json.dumps(result, indent=2) + "\n")
    print(
        f"{result['total_mah']} mAh / {args.seconds}s = "
        f"{result['mah_per_min']} mAh/min "
        f"({result['mah_per_hour']} mAh/h); "
        f"gnss={result['gnss_seconds']}s wifi={result['wifi_seconds']}s "
        f"cpu={result['cpu_mah']}mAh -> {result['verdict']}"
    )
    return 0 if result["verdict"] == "PASS" else 1


HYGIENE = {
    "full_veilid_address": re.compile(r"VLD0:[A-Za-z0-9_-]{16,}:[A-Za-z0-9_-]{16,}"),
    "coordinates": re.compile(r'"(?:lat|lng)"\s*:|\blat=-?\d+\.\d{3,}|\blng=-?\d+\.\d{3,}'),
    "invite_token": re.compile(r"(?:token=|invite_token=)[A-Za-z0-9_-]{20,}(?=[\\s\"\x27,}]|$)"),
}


def hygiene(args) -> int:
    text = Path(args.log).read_text(errors="replace")
    hits = {}
    samples = {}
    for name, rx in HYGIENE.items():
        found = rx.findall(text)
        if found:
            hits[name] = len(found)
            line = next((l for l in text.splitlines() if rx.search(l)), "")
            samples[name] = redact(line[:160])
    result = {"violations": sum(hits.values()), "by_type": hits, "samples": samples}
    if args.json:
        Path(args.json).write_text(json.dumps(result, indent=2) + "\n")
    if result["violations"]:
        print(f"{result['violations']} violation(s): {hits}")
        for k, v in samples.items():
            print(f"  {k}: {v}")
    else:
        print("no full addresses, coordinates or tokens in logs")
    return 0 if result["violations"] == 0 else 1


def redact(line: str) -> str:
    return re.sub(r"VLD0:[A-Za-z0-9_-]+:[A-Za-z0-9_-]+", "VLD0:***:***", line)


def read_meta(path: Path) -> dict:
    meta = {}
    if path.exists():
        for line in path.read_text(errors="replace").splitlines():
            if "=" in line:
                k, v = line.split("=", 1)
                meta[k.strip()] = v.strip()
    return meta


def count(path: Path, pattern: str) -> int:
    if not path.exists():
        return 0
    return len(re.findall(pattern, path.read_text(errors="replace")))


def report(args) -> int:
    out = Path(args.out)
    meta = read_meta(Path(args.meta))
    battery = json.loads(Path(args.battery).read_text()) if args.battery and Path(args.battery).exists() else None
    hygiene_data = json.loads(Path(args.hygiene).read_text()) if args.hygiene and Path(args.hygiene).exists() else None

    park = out / "raw" / "final.log"
    if not park.exists():
        park = out / "raw" / "park.log"
    restart = out / "raw" / "restart.log"
    restored_total = 0
    if restart.exists():
        restored_total = sum(
            int(x) for x in re.findall(r"LOC restored (\d+)", restart.read_text(errors="replace"))
        )

    lines = [
        f"# VeilGrid QA report — {meta.get('version', '?')} ({meta.get('build', '?')})",
        "",
        f"- date: {meta.get('timestamp', '?')}",
        f"- commit: `{meta.get('commit', '?')}`",
        f"- device: {meta.get('phone', '?')} / Android {meta.get('android', '?')}",
        f"- battery at start: {meta.get('battery', '?')}%",
        f"- result: **PASS {args.pass_} / FAIL {args.fail} / SKIP {args.skip}**",
        "",
        "## Parked battery",
        "",
    ]
    if battery:
        lines += [
            "| metric | value | limit |",
            "|---|---:|---:|",
            f"| total | {battery['total_mah']} mAh / {battery['seconds']}s | — |",
            f"| rate | {battery['mah_per_min']} mAh/min ({battery['mah_per_hour']} mAh/h) | {battery['checks']['mah_per_min']['max']} |",
            f"| GNSS | {battery['gnss_seconds']}s | {battery['checks']['gnss_seconds']['max']} |",
            f"| Wi-Fi | {battery['wifi_seconds']}s | {battery['checks']['wifi_seconds']['max']} |",
            f"| CPU | {battery['cpu_mah']} mAh | — |",
            "",
            f"Verdict: **{battery['verdict']}**",
        ]
    else:
        lines.append("not run")
    lines += [
        "",
        "## Log signals",
        "",
        f"- parked detaches: {count(park, 'DETACH parked')}",
        f"- sync windows: {count(park, 'ATTACH sync window')}",
        f"- motion triggers: {count(park, 'MOTION significant motion detected')}",
        f"- pause transitions: {count(park, 'PAUSE sharing')}",
        f"- outbox deliveries: {count(park, 'OUTBOX pending fix delivered')}",
        f"- restored positions: {restored_total}",
        "",
        "## Log hygiene",
        "",
    ]
    if hygiene_data:
        lines.append(
            "clean" if hygiene_data["violations"] == 0
            else f"{hygiene_data['violations']} violation(s): {hygiene_data['by_type']}"
        )
    else:
        lines.append("not run")
    lines += ["", "Raw evidence: `raw/`", ""]

    path = out / "report.md"
    path.write_text("\n".join(lines))
    print("\n".join(lines))
    return 0


def compare(args) -> int:
    base = json.loads(Path(args.base).read_text())
    new = json.loads(Path(args.new).read_text())
    keys = ["total_mah", "mah_per_min", "mah_per_hour", "gnss_seconds", "wifi_seconds", "cpu_mah"]
    print(f"{'metric':16s} {'baseline':>12s} {'new':>12s} {'delta':>12s}")
    for k in keys:
        b, n = base.get(k), new.get(k)
        if b is None or n is None:
            continue
        print(f"{k:16s} {b:>12} {n:>12} {n - b:>+12.4f}")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)

    b = sub.add_parser("battery")
    b.add_argument("--batt", required=True)
    b.add_argument("--uid", required=True)
    b.add_argument("--seconds", type=int, required=True)
    b.add_argument("--thresholds")
    b.add_argument("--json")
    b.set_defaults(func=battery)

    h = sub.add_parser("hygiene")
    h.add_argument("--log", required=True)
    h.add_argument("--json")
    h.set_defaults(func=hygiene)

    r = sub.add_parser("report")
    r.add_argument("--out", required=True)
    r.add_argument("--meta")
    r.add_argument("--battery")
    r.add_argument("--hygiene")
    r.add_argument("--pass", dest="pass_", type=int, default=0)
    r.add_argument("--fail", type=int, default=0)
    r.add_argument("--skip", type=int, default=0)
    r.set_defaults(func=report)

    c = sub.add_parser("compare")
    c.add_argument("--base", required=True)
    c.add_argument("--new", required=True)
    c.set_defaults(func=compare)

    args = ap.parse_args()
    return args.func(args)


    return report(a)


if __name__ == "__main__":
    sys.exit(main())
