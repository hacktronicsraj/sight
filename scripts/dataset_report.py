#!/usr/bin/env python3
"""Where is the agent struggling? Summarises the recorded runs and voice data.

  python3 scripts/dataset_report.py [--days 7]
"""
import argparse, collections, datetime as dt, json
from pathlib import Path

ROOT = Path.home() / "Library/Application Support/sight/datasets"


def load(p):
    return [json.loads(l) for l in p.read_text().splitlines() if l.strip()] if p.exists() else []


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--days", type=int, default=30)
    a = ap.parse_args()
    since = dt.datetime.now().astimezone() - dt.timedelta(days=a.days)
    runs = [r for r in load(ROOT / "agent/index.jsonl") if dt.datetime.fromisoformat(r["ts"]) >= since]
    print(f"== agent requests, last {a.days} days: {len(runs)}")
    if runs:
        by = collections.Counter(r["outcome"] for r in runs)
        secs = sorted(r["seconds"] for r in runs)
        print("outcomes:", dict(by), f"| median {secs[len(secs)//2]}s, p90 {secs[int(len(secs)*0.9)]}s")
        print("steered (you corrected mid-task):", sum(1 for r in runs if r["steers"]),
              "| you stopped it:", sum(1 for r in runs if r["user_stopped"]),
              "| had tool errors:", sum(1 for r in runs if r["tool_errors"]))
        bad = [r for r in runs if r["outcome"] != "done" or r["steers"] or r["user_stopped"] or r["tool_errors"] >= 2]
        print(f"\n-- struggles ({len(bad)}): task → what happened")
        for r in bad[-25:]:
            flags = [r["outcome"]] + (["steered"] if r["steers"] else []) + (["stopped"] if r["user_stopped"] else []) \
                + ([f'{r["tool_errors"]} errors'] if r["tool_errors"] else [])
            print(f'  {r["ts"][:16]} {r["seconds"]:>4}s [{", ".join(flags)}] {r["task"][:70]}  (run {r["run"]})')
        slow = sorted(runs, key=lambda r: -r["seconds"])[:8]
        print("\n-- slowest:")
        for r in slow:
            print(f'  {r["seconds"]:>4}s {r["tool_calls"]:>3} calls  {r["task"][:80]}')
    # tool-level failures across runs
    errs = collections.Counter(); apps = collections.Counter(); tools = collections.Counter()
    for d in (ROOT / "agent").glob("2*/"):
        for t in load(d / "tools.jsonl"):
            if dt.datetime.fromisoformat(t["ts"]) < since:
                continue
            tools[t["tool"]] += 1
            if t["error"]:
                errs[(t["tool"], t["result"].splitlines()[-1][:90] if t["result"] else "")] += 1
                apps[t.get("app", "")] += 1
    if tools:
        print("\n-- tool calls:", dict(tools.most_common()))
        print("-- most common tool errors:")
        for (tool, msg), n in errs.most_common(10):
            print(f"  {n:>3}× {tool}: {msg}")
        print("-- apps where errors happen:", dict(apps.most_common(8)))
    voice = load(ROOT / "voice/wispr/manifest.jsonl")
    own = list((ROOT / "voice").glob("20*/*.json"))
    mins = sum((v.get("duration") or 0) for v in voice) / 60
    print(f"\n== voice: {len(voice)} Wispr clips ({mins:.0f} min; {sum(1 for v in voice if v['edited'])} with your corrections)"
          f" + {len(own)} clips from Sight's recognizer")


if __name__ == "__main__":
    main()
