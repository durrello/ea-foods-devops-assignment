#!/usr/bin/env python3
import argparse
import html
import json
import os
import time
import urllib.error
import urllib.request
from datetime import UTC, datetime, timedelta
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
KEEP_DAYS = 7
SLOW_SECONDS = 2.0
LABELS = {
    "up": "Operational",
    "slow": "Degraded performance",
    "down": "Outage",
    "unknown": "Not deployed",
}


def parse_targets(raw):
    targets = {}
    for part in filter(None, (p.strip() for p in raw.split(","))):
        name, _, url = part.partition("=")
        if not name or not url.startswith(("https://", "http://")):
            raise SystemExit(f"bad target {part!r}, expected name=https://host/path")
        targets[name.strip()] = url.strip()
    return targets


def probe(url, timeout):
    started = time.monotonic()
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "eafoods-status-check"})
        with urllib.request.urlopen(req, timeout=timeout) as res:
            code = res.status
    except urllib.error.HTTPError as e:
        code = e.code
    except (urllib.error.URLError, TimeoutError, OSError):
        code = 0
    seconds = round(time.monotonic() - started, 3)
    if code != 200:
        state = "down"
    elif seconds > SLOW_SECONDS:
        state = "slow"
    else:
        state = "up"
    return {"code": code, "seconds": seconds, "state": state}


def uptime(checks, since):
    window = [c for c in checks if c["at"] >= since]
    if not window:
        return None
    good = sum(1 for c in window if c["state"] != "down")
    return round(100 * good / len(window), 2)


def render(components, incidents, now):
    overall = "up"
    for c in components:
        if c["state"] == "down":
            overall = "down"
        elif c["state"] == "slow" and overall == "up":
            overall = "slow"
    if components and all(c["state"] == "unknown" for c in components):
        overall = "unknown"
    banner = {
        "up": "All systems operational",
        "slow": "Some systems are slow",
        "down": "Some systems are down",
        "unknown": "No environment is deployed right now",
    }[overall]

    rows = []
    for c in components:
        u24 = "n/a" if c["uptime_24h"] is None else f"{c['uptime_24h']}%"
        u7 = "n/a" if c["uptime_7d"] is None else f"{c['uptime_7d']}%"
        rows.append(
            f'<tr><th scope="row">{html.escape(c["name"])}</th>'
            f'<td><span class="dot {c["state"]}" aria-hidden="true"></span>{LABELS[c["state"]]}</td>'
            f"<td>{u24}</td><td>{u7}</td></tr>"
        )
    if not rows:
        rows.append('<tr><td colspan="4">No components configured.</td></tr>')

    notices = []
    for i in sorted(incidents, key=lambda x: x.get("started", ""), reverse=True)[:10]:
        updates = "".join(
            f"<li><time>{html.escape(u.get('at', ''))}</time> {html.escape(u.get('status', ''))}: "
            f"{html.escape(u.get('message', ''))}</li>"
            for u in i.get("updates", [])
        )
        notices.append(
            f"<article><h3>{html.escape(i.get('title', 'Incident'))} "
            f"<small>({html.escape(i.get('severity', ''))}, {html.escape(i.get('state', ''))})</small></h3>"
            f"<ul>{updates}</ul></article>"
        )
    incidents_html = "".join(notices) or "<p>No incidents reported.</p>"

    return f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="refresh" content="300">
<title>EA Foods service status</title>
<style>
body{{font-family:system-ui,sans-serif;max-width:46rem;margin:2rem auto;padding:0 1rem;color:#1a1a1a;line-height:1.5}}
.banner{{padding:1rem;border-radius:.5rem;font-weight:600;margin:1rem 0}}
.banner.up{{background:#e6f4ea}}.banner.slow{{background:#fff4d6}}.banner.down{{background:#fde7e7}}.banner.unknown{{background:#eef0f3}}
table{{width:100%;border-collapse:collapse}}th,td{{text-align:left;padding:.5rem;border-bottom:1px solid #ddd}}
.dot{{display:inline-block;width:.7rem;height:.7rem;border-radius:50%;margin-right:.5rem}}
.dot.up{{background:#1e7d34}}.dot.slow{{background:#a86b00}}.dot.down{{background:#b3261e}}.dot.unknown{{background:#6b7280}}
small,footer{{color:#4b5563}}
</style>
</head>
<body>
<main>
<h1>EA Foods service status</h1>
<p class="banner {overall}" role="status">{banner}</p>
<h2>Components</h2>
<table>
<thead><tr><th scope="col">Component</th><th scope="col">Status</th><th scope="col">Uptime 24h</th>
<th scope="col">Uptime 7 days</th></tr></thead>
<tbody>{"".join(rows)}</tbody>
</table>
<h2>Incidents</h2>
{incidents_html}
</main>
<footer><p>Last checked {now:%Y-%m-%d %H:%M} UTC. Checks run on a schedule from GitHub Actions, so this page
stays up if AWS is down. Uptime counts slow responses as up and failed responses as down.</p></footer>
</body>
</html>
"""


def main():
    ap = argparse.ArgumentParser(description="Probe service URLs and build a static status page.")
    ap.add_argument("--targets", default=os.environ.get("STATUS_TARGETS", ""))
    ap.add_argument("--history", default="status-data/history.json")
    ap.add_argument("--incidents", default=str(ROOT / "status" / "incidents.json"))
    ap.add_argument("--out", default="site")
    ap.add_argument("--timeout", type=float, default=10.0)
    a = ap.parse_args()

    targets = parse_targets(a.targets)
    now = datetime.now(UTC).replace(microsecond=0)
    history_path = Path(a.history)
    history = json.loads(history_path.read_text()) if history_path.exists() else {}
    cutoff = (now - timedelta(days=KEEP_DAYS)).isoformat()

    components = []
    for name, url in targets.items():
        result = probe(url, a.timeout)
        checks = [c for c in history.get(name, []) if c["at"] >= cutoff]
        checks.append({"at": now.isoformat(), **result})
        history[name] = checks
        components.append(
            {
                "name": name,
                "state": result["state"],
                "uptime_24h": uptime(checks, (now - timedelta(days=1)).isoformat()),
                "uptime_7d": uptime(checks, cutoff),
            }
        )
        print(f"{name}: {result['state']} ({result['code']}, {result['seconds']}s)")
    if not targets:
        components.append({"name": "orders-api and notify-svc", "state": "unknown", "uptime_24h": None, "uptime_7d": None})

    incidents_path = Path(a.incidents)
    incidents = json.loads(incidents_path.read_text()) if incidents_path.exists() else []

    history_path.parent.mkdir(parents=True, exist_ok=True)
    history_path.write_text(json.dumps(history, indent=1))
    out = Path(a.out)
    out.mkdir(parents=True, exist_ok=True)
    (out / "index.html").write_text(render(components, incidents, now))
    (out / "status.json").write_text(json.dumps({"checked": now.isoformat(), "components": components}, indent=1))


if __name__ == "__main__":
    main()
