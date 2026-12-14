# Sight

Local visual context for a personal assistant. Sight looks at the Mac screen (or an
image file) and returns structured context — text, UI elements, exact coordinates,
answers — using only on-device models:

- **LFM3-VL-2B** (Liquid AI, MLX 4-bit) for visual reasoning, pointing and boxes
- **Apple Intelligence**: the macOS Accessibility tree, Vision OCR, and the Foundation
  Models on-device LLM (independent image read, agreement judge, offline fallback)

Nothing leaves the machine. Design and decisions: [PLAN.md](PLAN.md).

## Requirements

- Apple silicon Mac, macOS 27+, Apple Intelligence on (the system model must have
  finished downloading; `sightd status` says so)
- Command Line Tools for Xcode 27 (full Xcode not needed), `uv`
- Permissions for the process running `sightd`: **Accessibility** and **Screen Recording**

## Run

```sh
scripts/run.sh                       # sidecar (127.0.0.1:7879) + sightd (127.0.0.1:7878), foreground
scripts/install-agents.sh            # or: start both at login via LaunchAgents (--uninstall to remove)
```

CLI (sidecar must be running for anything that uses LFM3):

```sh
cd sightd && swift build -c release && B=.build/release/sightd
$B status                                   # permissions, sidecar, Apple model
$B locate "the Send button"                 # exact box + click point (global screen points)
$B ask "What does the error say?"           # answer + confidence + evidence
$B ask "What is this chart about?" --file ~/Desktop/chart.png
$B context --full                           # all OCR lines + AX elements as JSON
```

HTTP (localhost only): `GET /health`, `POST /context {file?}`, `POST /locate {query, file?, ax?, apple?}`,
`POST /ask {question, file?, apple?}`.

MCP (Claude Code, other agents):

```sh
claude mcp add sight -- ~/Personal/sight/sightd/.build/release/sightd mcp
```

Tools: `observe`, `find`, `ask`, `screenshot` (eyes) and `click`, `type`, `key`, `scroll`,
`open`, `wait_for`, `drag`, `hover` (hands); `steps`, which runs several actions in one call and
then observes once; and `handoff`, which pauses for things only you can do (sign-in, 2FA, a
password, an admin or Touch ID prompt), shows them in Dr Watson's notch, and continues when you
press Allow.

Hard cases:
- **Unlabeled icons:** `observe icons=true` names them with LFM3, cached on disk by pixels, and
  marks them `icon(guess)`. When `find` isn't sure, it names the icons, then falls back to a
  marked screenshot with numbered boxes, which Claude picks from. Window traffic lights are
  named by position.
- **Multi-monitor:** capture follows the display that holds the front window.
- **Ids:** element ids are stable within a run (same role, name and place → same id).
- **Typing:** after typing, the field is read back, so dropped, reordered or autocorrected
  characters are visible to the planner. Clicks, typing and key presses run without asking. With
`SIGHT_CONFIRM=risky`, risky steps (send, post, buy, delete, password fields, Return in a
messaging app) ask first: in Dr Watson's notch if it is running, otherwise in a system
dialog that defaults to Deny.

## Agent: do things in any app

```sh
$B agent "open youtube in chrome, search 3blue1brown neural network, play the first video from 2:30"
$B agent --json "..."      # one JSON event per line: start/step/say/warn/done/error/cancelled
$B do click '{"query":"Send"}'   # one tool call, for testing
```

Claude plans (Claude Code headless, `claude -p`, on your subscription, with only the Sight
MCP tools enabled). Sight sees and acts locally: Claude gets structured text (the AX tree,
OCR, and numbered elements) and a screenshot only when it asks for one. Ctrl-C or SIGTERM
stops the run.

**Voice (Wispr Flow).** Dr Watson has a command bar: press **⌥⇧⌘Space**, dictate with Wispr
Flow (or type), then press Return. The bar sits under the notch and shows each step. While
the agent works, the bar never takes the keyboard and is hidden from screen capture. Press
⌥⇧⌘Space again, or the stop button, to stop it.

**Hands-free:** hold **fn + control** and speak. Dr Watson opens the bar, Wispr Flow pastes
your words into it, and the task runs without Return. For this, Wispr's fn + control has to
be push-to-talk: in Wispr, Settings → Shortcuts, move Command Mode off fn + control and add
fn + control to push-to-talk. Wispr keeps shortcuts with your account, so editing its config
file doesn't stick. Dr Watson runs
`~/Personal/sight/sightd/.build/release/sightd` (override with `SIGHT_BIN`). Because Dr Watson
launches it, **Dr Watson** needs the Accessibility and Screen Recording permissions.

## How it works

```
capture (ScreenCaptureKit, front window)  ─┬─ AX tree      exact elements + frames     ~0.1 s
                                           ├─ Vision OCR   text lines + boxes          ~0.3 s
                                           └─ overview PNG (1470 px long side)

locate "q":  exact AX label? ─yes→ done (ms)
             └─no→ LFM3 point on overview → LFM3 point on full-res zoom crop
                   → snap to the AX element / OCR line under the point (exact box)
                   → exact on-screen label elsewhere? it wins over the LFM3 point

ask "q":     "where / click / point to" → locate (above), answer = element + point
             otherwise: LFM3 with OCR-anchored prompt  ┐
                        Apple model looks at the image ┴→ agree? (text check, then Apple judge)
                        agree → confidence 0.9
                        disagree → sharper LFM3 pass → agrees with Apple 0.8 /
                                   self-consistent 0.6 / unresolved 0.35 + alternatives
```

Every result says which signal produced it (`source`, `evidence`) and how long each
step took (`timings`).

## Evaluation

`sightd eval-capture eval/ 8` captures the frontmost window and labels targets
automatically from the accessibility tree (exact frames = ground truth).
`sightd eval eval/` scores each method by whether its click point lands inside the
target. Screenshots stay in `eval/` (git-ignored: they show your screen).

Results on 2026-12-15 (M4 16 GB, macOS 27.2.1; 39 targets across Calculator, Chrome,
System Settings, T3 Code, TextEdit; 12 hand-written questions):

**locate** — does the click point land inside the target?

| method | hit | within 30 pt | median |
|---|---|---|---|
| LFM3 point only | 56.4% | 66.7% | 2.9 s |
| LFM3 + zoom + snap to OCR (no AX) | 64.1%¹ | 69.2% | 4.9 s |
| **full** (AX label → LFM3 → snap) | **97.4%** | 97.4% | **4 ms** |

¹ 66.7% after the single-glyph OCR fix (Calculator "9" read as "6"), re-checked on that target.
Without AX, the misses are icon-only buttons with no visible text; the accessibility tree
names them, which is why it is consulted first.

**ask** — does the answer contain the expected fact?

| method | correct | median |
|---|---|---|
| LFM3 alone | 9/12 | 2.5 s |
| LFM3 + OCR-anchored prompt | 10/12 | 3.1 s |
| **full** (+ Apple image read, agreement check, sharper retry) | 10/12 | 5.1 s |

On this small set the Apple layer does not add correct answers; it adds a calibrated
**confidence**: agreeing answers come back at 0.9, and the remaining wrong answer ("6 rows" of
calculator buttons) came back at 0.35 with the correct "5" listed as an alternative.
Things that lost in eval and were removed or made opt-in: Apple model as router, as
text-only reader, and as coordinate tie-breaker. See PLAN.md "What the evals changed".

## Layout

```
sidecar/   Python: mlx-vlm server keeping LFM3 warm (vision-feature cache per image)
sightd/    Swift: capture, AX, OCR, Apple model, pipeline, HTTP + MCP server, eval
scripts/   run.sh, install-agents.sh
```

## Notes

- The first Vision OCR call per new binary compiles a Neural Engine model (30–50 s).
  `sightd serve` does this at startup.
- Guided generation uses runtime `DynamicGenerationSchema`, because the `@Generable`
  macro plugin ships only with full Xcode.
- Captures are written to `$TMPDIR/sight` and pruned after 10 minutes.
- `SIGHT_APPLE=0` disables the Apple model; `SIGHT_APPLE_CHOOSE=1` re-enables it as a
  locate tie-breaker; `SIGHT_DEBUG=1` logs.
- Eval: `sightd ask-eval eval/ask-eval.json` (format in `Eval.swift`); `SIGHT_EVAL_ONLY=<text>`
  and `SIGHT_EVAL_METHODS=a,b` narrow a run.
- Agent: `SIGHT_CLAUDE` sets the `claude` path (default `~/.local/bin/claude`), and
  `SIGHT_MODEL` (or `--model`) picks the Claude model. Each step costs about 1.2 s of planning,
  so speed comes from fewer round trips (`steps`), not a smaller model. Sonnet timed the same
  as the default on Calculator. Calculator: 22 s → 7 s; a YouTube search plus seek: 31 s → 15 s.
- Typing uses real key codes for the current keyboard layout, with a unicode fallback for
  other characters, because SwiftUI fields (including Calculator) ignore unicode-only key events.
  `SIGHT_AUTO_CONFIRM=1` skips risk prompts, and is meant for tests only. Run
  `sightd ocr` once after rebuilding, so the first agent step doesn't pay the OCR
  compile cost.
