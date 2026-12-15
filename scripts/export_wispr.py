#!/usr/bin/env python3
"""Export Wispr Flow's local dictation history as a personal speech dataset (read-only on Wispr).

  python3 scripts/export_wispr.py            # incremental; safe to rerun (e.g. daily)

Writes ~/Library/Application Support/sight/datasets/voice/wispr/:
  <timestamp>-<id>.wav     16 kHz mono audio, as Wispr recorded it
  manifest.jsonl           one line per clip: audio, text (best label), label_source, asr, formatted, edited, app, duration
and appends Wispr's dictionary words to ~/Library/Application Support/sight/vocabulary.txt.

Labels: `edited` (you corrected Wispr's output) is the strongest; `formatted` is Wispr's cleaned-up
text (fillers removed, so not verbatim); `asr` is its raw recognizer output (has its mistakes).
"""
import json, os, sqlite3, sys
from pathlib import Path

DB = Path.home() / "Library/Application Support/Wispr Flow/flow.sqlite"
OUT = Path.home() / "Library/Application Support/sight/datasets/voice/wispr"
VOCAB = Path.home() / "Library/Application Support/sight/vocabulary.txt"


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    os.chmod(OUT.parent.parent, 0o700)
    con = sqlite3.connect(f"file:{DB}?mode=ro", uri=True)
    con.row_factory = sqlite3.Row
    cols = {r[1] for r in con.execute("PRAGMA table_info(History)")}
    want = [c for c in ["transcriptEntityId", "timestamp", "audio", "asrText", "defaultAsrText", "formattedText",
                        "editedText", "pastedText", "app", "duration", "language", "status"] if c in cols]
    manifest = OUT / "manifest.jsonl"
    seen = set()
    if manifest.exists():
        seen = {json.loads(l)["id"] for l in manifest.read_text().splitlines() if l.strip()}
    added = 0
    with manifest.open("a") as m:
        for r in con.execute(f"SELECT {', '.join(want)} FROM History WHERE audio IS NOT NULL ORDER BY timestamp"):
            rid = r["transcriptEntityId"]
            if rid in seen or not r["audio"]:
                continue
            stamp = str(r["timestamp"])[:19].replace(" ", "T").replace(":", "")
            wav = OUT / f"{stamp}-{rid[:8]}.wav"
            wav.write_bytes(r["audio"])
            edited = (r["editedText"] or "").strip() if "editedText" in want else ""
            formatted = (r["formattedText"] or "").strip()
            asr = (r["asrText"] or "").strip()
            text, src = (edited, "edited") if edited else (formatted, "formatted") if formatted else (asr, "asr")
            if not text:          # silence / accidental press: nothing to learn from
                wav.unlink(missing_ok=True)
                continue
            m.write(json.dumps({"id": rid, "audio": wav.name, "text": text, "label_source": src, "asr": asr,
                                "formatted": formatted, "edited": edited or None, "app": r["app"],
                                "duration": r["duration"], "language": r["language"] if "language" in want else None,
                                "timestamp": str(r["timestamp"])}, ensure_ascii=False) + "\n")
            added += 1
    words = []
    try:
        dcols = {r[1] for r in con.execute("PRAGMA table_info(Dictionary)")}
        col = next((c for c in ["phrase", "word", "text", "term", "value"] if c in dcols), None)
        if col:
            words = [r[0].strip() for r in con.execute(f"SELECT {col} FROM Dictionary") if r[0] and r[0].strip()]
    except sqlite3.Error:
        pass
    VOCAB.parent.mkdir(parents=True, exist_ok=True)
    have = set(VOCAB.read_text().splitlines()) if VOCAB.exists() else set()
    # Skip Wispr's built-in starter entries and anything that looks like an email (it goes into prompts).
    starter = {"Wispr Flow", "btw", "my Flow referral", "my email address", "organize thoughts prompt"}
    new = [w for w in words if w not in have and w not in starter and "@" not in w]
    if new:
        with VOCAB.open("a") as v:
            v.write("\n".join(new) + "\n")
    total = len(seen) + added
    print(f"wispr export: +{added} clips ({total} total) → {OUT}; +{len(new)} vocabulary words → {VOCAB}")


if __name__ == "__main__":
    sys.exit(main())
