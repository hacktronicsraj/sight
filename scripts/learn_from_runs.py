#!/usr/bin/env python3
"""Scan recorded agent runs and print candidate per-app notes for review.

Nothing is written: read the output, and save the notes you agree with through the agent
(`learn` tool) or by hand into ~/Library/Application Support/sight/apps/<bundle-id>.json.

    python3 scripts/learn_from_runs.py                # all successful runs
    python3 scripts/learn_from_runs.py --app Spotify  # one app
    python3 scripts/learn_from_runs.py --all          # include failed / stopped runs too

Candidates come from:
  - finds/filtered observes that found nothing, followed by a click: "<what the planner asked for>"
    turned out to be the element "<label>" (a landmark alias to teach with learn id+name)
  - the click path of short successful tasks ("to switch profile: click A, then B")
  - URLs the planner typed or opened (direct links skip many clicks)
  - raw x,y clicks (elements without an accessibility label: worth naming)
  - apps where the planner needed screenshots
"""
import argparse
import json
import os
import re
import sys
from collections import Counter, defaultdict
from datetime import datetime

ROOT = os.path.expanduser("~/Library/Application Support/sight/datasets/agent")
MESSAGING = {"Messages", "Mail", "Slack", "WhatsApp", "Discord", "Telegram", "Microsoft Teams", "Signal", "Outlook"}


def ts(s):
    try:
        return datetime.fromisoformat(s).timestamp()
    except Exception:
        return 0.0


def load_jsonl(path):
    out = []
    try:
        with open(path) as f:
            for line in f:
                line = line.strip()
                if line:
                    try:
                        out.append(json.loads(line))
                    except json.JSONDecodeError:
                        pass
    except FileNotFoundError:
        pass
    return out


def label_of(result):
    """The element a click/type acted on, from its result text."""
    m = re.search(r'(?:pressed|clicked|Clicking into) "([^"]{1,80})"', result or "")
    return m.group(1) if m else None


def site_of(text):
    m = re.search(r"^site: (\S+)", text or "", re.M)
    if m:
        return m.group(1)
    m = re.search(r'textfield "Address and search bar"[^=]*= "([^"]+)"', text or "")
    if m:
        host = re.sub(r"^https?://", "", m.group(1)).split("/")[0]
        return host[4:] if host.startswith("www.") else host
    return None


def turns(run_dir, index_rows, include_all):
    """(turn meta, [tool calls]) for each recorded request of a run."""
    calls = load_jsonl(os.path.join(run_dir, "tools.jsonl"))
    for c in calls:
        c["_t"] = ts(c.get("ts", ""))
    for row in index_rows:
        end = ts(row.get("ts", ""))
        start = end - (row.get("ms") or 0) / 1000 - 1
        ok = row.get("outcome") == "done" and not row.get("user_stopped") and (row.get("tool_errors") or 0) <= 1
        if not (ok or include_all) or row.get("instant"):
            continue
        mine = [c for c in calls if start <= c["_t"] <= end + 1]
        if mine:
            yield row, mine


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--app", help="only this app (name as recorded, e.g. 'Google Chrome')")
    ap.add_argument("--all", action="store_true", help="include failed and stopped runs")
    ap.add_argument("--root", default=ROOT)
    args = ap.parse_args()

    index = load_jsonl(os.path.join(args.root, "index.jsonl"))
    by_run = defaultdict(list)
    for row in index:
        by_run[row.get("run")].append(row)

    notes = defaultdict(Counter)       # (app, site) -> note -> count
    shots = Counter()
    n_turns = 0
    for run, rows in sorted(by_run.items()):
        run_dir = os.path.join(args.root, run or "")
        if not os.path.isdir(run_dir):
            continue
        for row, calls in turns(run_dir, rows, args.all):
            n_turns += 1
            task = (row.get("task") or "").strip()
            pending = None             # (app, query) from a find/observe that found nothing
            clicks = []                # (app, site, label)
            site = None
            for c in calls:
                tool, a, res, app = c.get("tool"), c.get("args") or {}, c.get("result") or "", c.get("app") or "?"
                if app in MESSAGING:
                    continue           # never learn from conversations
                site = site_of(res) or site
                if tool in ("screenshot",) or (tool == "find" and "screenshot of" in res):
                    shots[app] += 1
                if tool == "find" and ("No element matches" in res or "Not sure where" in res):
                    pending = (app, a.get("query", ""))
                elif tool == "observe" and a.get("filter") and re.search(r"elements \(0 of 0", res):
                    pending = (app, a.get("filter"))
                elif tool == "click" and not c.get("error"):
                    lab = label_of(res)
                    if "x" in a and "y" in a and not lab:
                        notes[(app, site)][f"raw x,y click was needed during '{task[:60]}': an unlabeled element; name it with learn id+name when seen"] += 1
                    if lab:
                        clicks.append((app, site, lab))
                        if pending and pending[0] == app and pending[1]:
                            q = pending[1]
                            if q.lower() not in lab.lower():
                                notes[(app, site)][f"'{q}' is the element \"{lab}\" (teach: learn id=<its id> name=\"{q}\")"] += 1
                    pending = None
                elif tool == "steps":
                    for st in a.get("steps") or []:
                        if st.get("tool") == "type" and st.get("submit") and re.match(r"^(https?://)?[\w-]+(\.[\w-]+)+(/\S*)?$", st.get("text", "")):
                            u = st["text"]
                            notes[(app, site_of(res) or site)][f"direct URL: {u}"] += 1
                if tool == "open" and a.get("url"):
                    notes[(a.get("app") or app, site)][f"direct URL: {a['url']}"] += 1
            # Short click paths of a successful task are a how-to.
            if 2 <= len(clicks) <= 5 and len({c[0] for c in clicks}) == 1 and not args.all:
                app = clicks[0][0]
                path = " → ".join(f'"{c[2][:40]}"' for c in clicks)
                notes[(app, None)][f"to '{task[:70]}': click {path}"] += 1

    print(f"scanned {n_turns} request(s) in {args.root}\n")
    apps = sorted({k[0] for k in notes} | set(shots))
    for app in apps:
        if args.app and app.lower() != args.app.lower():
            continue
        keys = [k for k in notes if k[0] == app]
        if not keys and not shots[app]:
            continue
        print(f"== {app}")
        if shots[app]:
            print(f"   (needed {shots[app]} screenshot(s): landmarks/notes here would save the most time)")
        for k in sorted(keys, key=lambda k: k[1] or ""):
            if k[1]:
                print(f"   -- site {k[1]}")
            for note, n in notes[k].most_common(15):
                print(f"   - {note}" + (f"  (x{n})" if n > 1 else ""))
        print()


if __name__ == "__main__":
    sys.exit(main())
