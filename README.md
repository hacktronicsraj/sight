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
`open`, `wait_for`, `drag`, `hover`, `menu` (hands); `learn` (remember a how-to or an element); `steps`, which runs several actions in one call and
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
$B agent --session --json  # warm session; stdin JSON lines {"t":"task"|"cancel"|"reset"}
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

## Live mode: Skydive-style, with our own parts

OpenAI's Skydive streams live video and voice into one model that acts while the streams
run. We can't stream video into Claude, so Sight splits the job the way Freefall does:
perception and quick judgments are continuous and local, and Claude only plans.

| Skydive | Sight |
|---|---|
| Live video into the model | `Live.swift`: a 15 fps, 480 px ScreenCaptureKit stream, reduced to a 40×26 luminance grid. Actions wait until the app settles instead of fixed sleeps. The next `observe` is prepared while Claude thinks (0.1 s instead of 0.3 s). Results say "(no visible change)" when a click did nothing. |
| The model judges as it goes | A separate local decision model. `steps` items take `expect` ("the compose window is open", or quoted exact text). Apple's on-device model judges it from the screen text (permissive guardrails, about 1.5 s); the LFM3 sidecar judges the image if Apple refuses. A batch only returns to Claude when an expectation fails. `wait_for` also takes `condition`, checked again on every screen change. |
| Persistent session | `sightd agent --session --json` keeps one warm `claude -p --input-format stream-json` process. Follow-ups remember earlier requests. A message sent mid-task steers it at the next tool call. `cancel` interrupts but keeps the session. It ends after 15 idle minutes (`SIGHT_SESSION_IDLE`). |
| Live voice, no push-to-talk | Dr Watson: ⌘L toggles live voice. It transcribes on-device with SpeechAnalyzer and uses a wake word ("Sight…") or Apple's model to decide if speech is meant for the Mac. The session is pre-warmed when the bar opens. |
| Draws on screen, "show me" | `sightd overlay`: a click-through layer hidden from screen capture. It shows a status pill, a ring where it's about to click, and the risky-step countdown. The `annotate` tool circles or boxes the next control with an instruction ("show me how…" teaches instead of doing). |
| Mouse overrides, Esc Esc stops | The overlay's event tap sees every input. Sight's own events carry a marker; anything else is you. If you touch the mouse or keyboard, actions pause until you've been idle 1.5 s (over to you after 45 s). Esc twice stops the run. Phone touches count as you too. |
| Pause before sending/deleting | Steps with `risky_reason` get a 2 s on-screen countdown; one Esc cancels it. `SIGHT_COUNTDOWN=n`; `SIGHT_CONFIRM=off` skips it; `=risky` asks instead. |
| Webcam | `camera` tool: one photo, only when you ask ("look at what I'm holding"). |
| Acts while the plan is still coming | `Early.swift`: the session reads Claude's token stream (`--include-partial-messages`) and sends each `steps` element to its MCP server the moment its JSON closes; the first step starts 0.2–0.5 s before Claude finishes writing the call. Same code path as `steps` (stop checks, countdown, `expect`); risky steps, messaging apps and auth prompts never start early; the real call is matched by tool_use id and exact step equality, and nothing runs twice. `SIGHT_EARLY=0` turns it off; `SIGHT_TIMING=file.jsonl` logs the stream and tool timings. |
| Speed settings | `SIGHT_SPEED=fast` (no pause before acting), `balanced` (default; the ring lands first), `deliberate` (the pointer glides visibly). Models are routed per request (below); `SIGHT_MODEL` forces one. |
| Background mode (from Freefall) | Clicks on an accessibility element (an observe id, or a query matched by AX label) run as `AXPress` (or AXPick / AXConfirm), and `type` into a native text field sets its value. The pointer and keyboard stay with you, and the target app doesn't need to be in front. If nothing changes on screen or in the window's AX tree, the click is retried once with the pointer (not for risky steps). Right-click, double-click, drag, hover, raw x,y and OCR/vision targets always use the pointer. Results say which lane ran ("pressed … via accessibility" vs "clicked"). `SIGHT_LANE=auto` (default), `pointer` (old behaviour), `ax` (no fallback: an error instead). Calculator: 0.2–0.4 s per press vs 0.7–0.8 s with the pointer. |

Measured with a warm session (2026-12-15, same tasks as before):

| Task | Before | Now |
|---|---|---|
| System Settings: which displays | 20 s | 4.3 s |
| Calendar: switch to week view | 36 s | 4.3 s |
| Calculator 58 × 73 | 7 s | 5.0 s |
| YouTube search + open first video | 15 s | 10.4 s |
| "Show me where week view is" (annotate, no click) | — | 5.2 s |
| Steer mid-task (jazz → rain sounds) | — | 13 s total |

### When is an action done? (settling)

After every action Sight waits for the app to finish reacting. `SIGHT_SETTLE=smart` (default)
combines several signals; `SIGHT_SETTLE=classic` is the old rule (pixels only: 0.3 s without a
change on the 40×26 grid, 0.6 s without any change = "no visible change").

- **Accessibility notifications** (`AXWatch.swift`): one AXObserver per app (value, focus, created,
  destroyed, title, layout, selection, window, menu, `AXLoadComplete`), subscribed once, kept for the
  8 most recent apps. A source that was already repeating before the action, or repeats more than 3
  times after it (a video's time slider), doesn't count. A small change (≤ 12 grid cells) that the
  app confirmed through accessibility is done once the pixels have been still for 0.12 s.
- **Learned quiet window per app** (`~/Library/Caches/sight/settle-history.json`): the longest pause
  seen inside a settle, ×1.5 + 50 ms, separately for small and big (> 25% of the window) changes and
  per action kind. Only settles run with the full window are trusted for this, and every sixth settle
  runs with the full window again, so an app that gets slower is noticed. Calculator and System
  Settings end up at 0.12–0.16 s instead of 0.3 s; Chrome page loads keep the full window.
  `SIGHT_SETTLE_LEARN=0` turns it off.
- **Page loads**: `open` with a web URL in a browser, and Return in the address bar, wait for the
  browser's `AXLoadComplete` (or the web area's AXLoaded / AXLoadingProgress / AXElementBusy) before
  the quiet window can end, up to 6 s.
- **Ambient animation is ignored**: grid cells that keep changing (gaps < 0.6 s) for over 1 s before
  the action (a playing video, a spinner, a caret) never count; ones that start after it are ignored
  once the app's accessibility tree has been quiet for 0.5 s (or the page has loaded). After 1.5 s, if
  only ≤ 5% of the window is still changing and the app is quiet, it's done ("local-animation").
  Animation that stops after the action (a video paused) counts as a visible change.
- The baseline is re-taken when the watched window changes, so the first action after an `observe`
  no longer reports a change that was only the region switch.
- **`wait_for` text** checks the front window's accessibility text (one batched AX call per element,
  ≤ 0.15 s) on every screen change or AX notification, and the full read (AX + OCR) at most once a
  second. Text inside editable fields (the address bar holding the URL just typed) and a page title
  that is still the URL no longer count as found.
- `steps` no longer sleeps a fixed 0.3 s before its final observe when the live stream is running.
- Without a live stream (`SIGHT_LIVE=0`, or the stream not running) the old fixed sleeps stay.
  `SIGHT_AXWATCH=0` turns the accessibility notifications off.

`SIGHT_TIMING=file.jsonl` logs a `settle` event per wait (kind, app, waited, end reason: quiet,
no-change, max, local-animation, ax-digest, fallback; first/last pixel and AX change; cells changed
and masked; quiet window used). `sightd settle-bench scripts/settle-tasks.json [runs]` runs scripted tool calls (the tasks below) in
one warm process and prints per-task times and checks (`BENCH_VERBOSE=1` per step);
`sightd settle-probe [app] [seconds]` prints an app's AX notifications, page-load state and screen
changes live.

Measured 2026-12-17, 5 runs per task, classic then smart back to back with the same binary (task
time = from the first step to the last step returning; YouTube runs open a new tab each time):

| Task | classic median / p90 | smart median / p90 | correct (classic → smart) |
|---|---|---|---|
| Calculator 12 × 7 by AX button presses (6 clicks) | 1.72 / 1.77 s | 1.26 / 1.33 s | 5/5 → 5/5 |
| Calculator `steps` [escape, type "12*7="] + observe | 1.24 / 1.27 s | 0.81 / 0.91 s | 5/5 → 5/5 |
| System Settings sidebar: General → Network → Battery | 1.63 / 1.73 s | 1.24 / 1.30 s | 5/5 → 5/5 |
| Finder: open Downloads, ⇧⌘O, ⌥⌘L | 2.35 / 2.41 s | 2.29 / 2.34 s | 5/5 → 5/5 |
| Chrome: open youtube.com, "/", type "lofi hip hop" + Return | 8.44 / 8.46 s | 3.09 / 3.40 s | 4/5 → 5/5 |
| Chrome: open a YouTube results URL + `wait_for` | 1.52 / 2.49 s | 2.07 / 2.12 s | 5/5 → 5/5 |

All settles: median 489 → 418 ms, p90 2.52 → 1.52 s; settles that hit the max went from 14 of 99
to 0 of 100. `wait_for` that finds its text: 578 → 95 ms. Classic's YouTube failure is the flakiness
this fixes: `open` called the page settled at 0.84 s, before YouTube's scripts ran, so "/" did
nothing and the search never happened; three other classic runs waited the full 5 s + 2.5 s
because the home page kept animating. In smart mode `open` waits for the page load (≈ 2 s), which is
why the `wait_for` task is slower to *open* but its text is already there.

## Instant commands, spoken replies, dry-run/guide, private mode

Task lines on the session's stdin take optional fields (Dr Watson and the phone remote pass them through):

```json
{"t":"task","text":"…","voice":true,"mode":"dry-run","private_app":"Safari"}
```

- **Instant commands (no model).** Before a request goes to Claude, `Instant.swift` matches the *whole*
  utterance (after trimming punctuation, "please", "can you"…) against a small grammar and runs it
  directly in tens of ms: next/previous tab, new tab, close tab (browsers with 2+ tabs only), back /
  forward (browsers, Finder, System Settings), scroll up/down (± "a bit" / "a lot"), scroll to top/bottom,
  page up/down, play/pause (only a media app, or YouTube in a browser), volume up/down, mute/unmute,
  undo/redo, copy/paste, open/launch/switch to `<app>` (exact installed app name only), minimize,
  full screen, zoom in/out/reset (browsers, Preview, Maps); reload / hard refresh (browsers), new window /
  new incognito window (browsers, Finder), close window (browsers ⌘⇧W; Finder and simple utility apps ⌘W; never
  quits), "go to youtube.com" (only a clear domain or URL: ⌘L, type, forward-delete to drop autocompletion,
  Return in the front browser; else the default browser), "open github.com" / "open a new tab and go to X"
  (new tab), "search X on youtube/google", "google X", "open youtube and search for X" (opens the search URL;
  "in Chrome"/"in Safari" picks the browser), "find X" (⌘F + type; browsers, Preview, TextEdit; 1–3 words, or
  "find X on this page"), play/pause Spotify, next/previous song (media keys, only while Spotify or Music
  runs), "scroll down three times", "open my downloads folder" (Finder). Anything else, anything compound ("scroll
  down to the comments and reply"), or a command that doesn't fit the front app goes to Claude unchanged.
  Events are the same (start → step → done, e.g. "Scrolled down (instant)"); the recorder logs
  `kind: "instant"` and `index.jsonl` gets `"instant": true`. Stop and user-input checks still apply.
  `SIGHT_INSTANT=0` turns it off. `sightd instant-test` checks the grammar; `sightd instant-test "phrase" --run` runs one.
- **Spoken replies.** When a request finishes, its short final answer (first sentences, ≤ 25 words;
  never "Done.") is spoken with the on-device `AVSpeechSynthesizer`; "Stopped." on cancel. Speech stops
  at once on a new task, cancel, or Esc Esc. On by default only for `"voice": true` tasks;
  `SIGHT_SPEAK=1` always, `SIGHT_SPEAK=0` never. `sightd say "text"` tries the voice.
- **Dry run / guide.** `"mode": "dry-run"`: Claude may observe, but every acting tool (click, type, key,
  scroll, drag, open, hover, and those inside `steps`) doesn't act; it marks its target on screen
  ("1: click Search") and returns "dry-run: would click …". `"mode": "guide"`: the same gate, and
  Claude is told to teach the steps with `annotate` for you to do yourself. The session passes the mode
  to the MCP tools process per request through `~/Library/Caches/sight/task-<claude pid>.json`;
  for a standalone `sightd mcp`, `SIGHT_MODE=dry-run|guide`.
- **Private mode.** `"private_app": "<bundle id or app name>"` (or `SIGHT_PRIVATE_APP`): capture
  (screenshots, observe, the live stream) includes only that app's windows (ScreenCaptureKit
  `SCContentFilter` including just that app); no accessibility data is read from another front app;
  clicks/drags/hovers/scrolls outside its windows (or covered by another window), typing or keys while
  another app is in front, and opening any other app or URL are refused.

## Learned app knowledge: menus, landmarks, notes

Sight learns the layout of the apps you use instead of rediscovering it with screenshots. Knowledge is a
fast path and a hint: everything is resolved against the live accessibility tree before acting.
Stored per app in `~/Library/Application Support/sight/apps/<bundle-id>.json` (private, outside the repo;
`SIGHT_APPMAP=0` turns reading and writing off).

- **Menu map + `menu` tool.** The app's menu bar is crawled through AX (titles, enabled state, shortcuts
  from AXMenuItemCmdChar/Modifiers; ~0.2 s for Chrome's 280 items), cached per app version, and crawled
  again when the version changes or an item isn't where the map says. `menu {"item": "Duplicate Tab"}` or
  `{"item": "File > New Window", "app": "Google Chrome"}` presses the item with AXPress, no pointer or
  screenshot. Matching is fuzzy, but ambiguous names ("Close") come back as a list, disabled items say
  so, and risky items (Quit, Close All/Other, Delete, Empty, Send, Log Out, Clear…) need their exact name
  and go through the same countdown as risky clicks. The first observe of an app in each task adds a
  short "menu commands" line. `menu` also works inside `steps`.
- **Landmarks.** A successful click on an AX element records its signature: role, label, AXIdentifier,
  ancestry (nearest non-group ancestor roles, e.g. `AXToolbar>AXButton`), offset from the window's
  left/top and right edges, hit/miss counts, and what the planner called it. Elements inside web pages
  are kept per site (from the browser's address bar). When `find` falls back to a marked screenshot, the
  element the planner clicks next gets the query as a name ("profile button"); `learn {id, name}` names
  one explicitly. `find` and `click(query:)` try landmarks, then plain AX labels, on the live tree before
  capturing and OCRing the screen. A landmark that matches with a new label (another Chrome profile) is
  updated; one that stops matching loses trust and is dropped after repeated misses.
- **Notes.** `learn {"note": "...", "app"?, "site"?}` saves a one-line how-to; near-duplicates replace
  each other, at most 15 per app or site. Observe shows an app's (and site's) notes the first time it is in
  front in a task. `python3 scripts/learn_from_runs.py [--app X]` scans recorded runs and prints candidate
  notes and landmark names for review; it writes nothing.
- **Browser tabs.** Observe lists the window's tab strip on one line straight from AX
  (`tabs (20; * = current): [1] "Sids Farm Mail" · …`), so tab questions need no hovering or screenshots.

File format:

```json
{"bundle": "com.google.Chrome", "app": "Google Chrome", "version": "159.0.8154.59 (8154.59)",
 "menuVersion": "159.0.8154.59 (8154.59) #2", "menuCrawled": 1797453000,
 "menu": [{"path": ["Tab", "Duplicate Tab"], "enabled": true, "shortcut": null},
          {"path": ["File", "New tab"], "enabled": true, "shortcut": "⌘T"}],
 "landmarks": [{"scope": "", "role": "AXButton", "label": "Work", "identifier": null,
                "ancestry": "AXToolbar>AXButton", "dx": 1385, "dy": 63, "dxr": 85, "w": 80, "h": 34,
                "aliases": ["profile button"], "hits": 3, "misses": 0, "last": 1797453369}],
 "notes": [{"scope": "", "text": "…", "added": 1797453000, "uses": 2}]}
```

Measured 2026-12-17 (tool calls through `sightd mcp`; agent runs end to end):

| Task | Before | Now |
|---|---|---|
| find "profile button" in Chrome | 1.4 s, then a marked screenshot for the planner to pick from | 0.10 s (learned landmark) |
| find "gym playlist" in Spotify (the playlist is "Jim") | 1.9 s + marked screenshot | 0.24 s (learned landmark) |
| click Spotify sidebar item "Winter night" by name | 7.0 s (two exact AX names → local vision model) | 0.8 s (live AX labels, AXPress) |
| Chrome New Tab / Close Tab / Duplicate Tab | no tool (keys, or right-click → observe → click) | `menu`: 0.47 s each |
| agent: "duplicate the current tab, then close the duplicate" | 31 s | 12 s |
| agent: "list the titles of the first 3 tabs" | gave up after hovering + screenshotting each tab (40 s+) | 5 s |
## Model routing and fewer round trips (2026-12-17)

- **Routing.** One warm session; before each request `Router.swift` (a local heuristic, µs) picks the fast
  model (default Sonnet 5.5) or the strong one (default Opus 5.5) and switches with the stream-json control
  request `{"type":"control_request","request":{"subtype":"set_model","model":…}}` (tested with claude
  2.1.346: it applies from the next API call, mid-turn too, and the conversation carries over). Strong
  when: 3+ lines or numbered steps, > 28 words, words like compare/summarize/write/reply/send/delete/figure
  out/go through/logs, 2+ "then"s or 4+ sub-steps, two or more apps named, guide mode, or non-Latin script.
  `sightd route-test ["request"]` shows the choice.
- **Escalation.** A fast-model request goes to the strong model in the same conversation when it errors or
  gives up ("couldn't…" → plus a short "continue with a different approach" message), makes more than 6
  tool calls or repeats the same call, or two `expect`s fail. Never after a denial, Esc, or takeover.
- `SIGHT_MODEL` still forces one model; `SIGHT_FAST_MODEL`, `SIGHT_STRONG_MODEL` change the pair;
  `SIGHT_ROUTE=0` = strong model only. `index.jsonl` gets `model`, `api_model` (what actually answered),
  `tier`, `route` and `escalated`; run.jsonl tasks get `model` and `route`, plus `escalate` records.
- **Why Sonnet, not Haiku, as the fast model.** 6 tasks × 2 runs each (Calculator 58×73 by buttons,
  System Settings → Displays, Chrome YouTube search, "what does the Calculator show", Chrome new tab →
  github.com, Finder → Downloads), new prompt, instant commands off:

  | model | success | total | round trips | think | think per round trip |
  |---|---|---|---|---|---|
  | Opus 5.5, old prompt (1 run) | 6/6 | 59.6 s | 20 | 27.2 s (46%) | 1.36 s |
  | Haiku 5.5 | 12/12 | 56.5 s | 14.0 | 18.7 s | 1.33 s |
  | Sonnet 5.5 | 12/12 | 52.4 s | 12.5 | 14.7 s | 1.18 s |
  | Opus 5.5 | 12/12 | 52.2 s | 11.5 | 15.7 s | 1.36 s |

  Time to first token is ~0.85 s for all three; it dominates. Haiku was no faster per round trip and made
  extra ones (entered 65×93 and redid it; Chrome autocompleted github.com to another page). Opus writes
  longer and thinks sometimes (+0.2 s per round trip). The rest of each total is tool time (Finder steps
  take 14–20 s there: the tools process spends ~7 s capturing the "before" frame and ~6 s on the observe).
- **Fewer round trips (prompt).** The planner is told to aim for one `steps` call plus the answer, to wrap
  even a single open/click in `steps` when it needs to see the result (they don't return the screen), to
  put checks on `expect` instead of wait_for + ask, to click by exact label before observing, not to
  narrate, and to answer in one short sentence. Recorded runs showed open → observe pairs, wait_for →
  ask double checks, and hover + screenshot loops over tab titles. Same 6 tasks, Opus: 20 → 11.5 round
  trips, think 27.2 s → 15.7 s, 59.6 s → 52.2 s.
- **Default config** (routing + instant commands), 7 tasks (+ a two-calculation request routed to Opus):
  53.9 s, 8 round trips; the YouTube search, the github.com tab and Finder → Downloads ran instantly
  (0.4–0.5 s each instead of 6–20 s).

## Training data (recorded locally)

Every agent request is recorded under `~/Library/Application Support/sight/datasets/agent/`:
- `run.jsonl`: the conversation (task, steers, Claude's text, tool calls and results, outcome)
- `tools.jsonl`: each tool call with its args, result, timing and the screen frame before and after it
- `frames/*.jpg`
- `index.jsonl`: one line per request, with outcome, seconds, steers, Esc stops and tool errors

No frames are saved while a password field, Secure Input or an authentication prompt is up.
`SIGHT_RECORD=0` turns recording off. The size cap is `SIGHT_RECORD_MAX_GB` (default 10).

Voice:
- `scripts/export_wispr.py` (LaunchAgent `local.sight.wispr-export`, every 6 h) copies Wispr
  Flow's local history, read-only, into `datasets/voice/wispr/`: 16 kHz WAV, plus Wispr's raw
  ASR, its formatted text and your edits. It also adds Wispr's dictionary to `vocabulary.txt`.
- Dr Watson records clips from Sight's own recognizer into `datasets/voice/YYYY-MM/`.

`python3 scripts/dataset_report.py` shows where the agent struggles: failures, steers,
stops, the slowest tasks and the most common tool errors.

## Phone remote

`sightd remote` serves port 7880 (Dr Watson keeps `sightd remote --managed` running). Over
a token-locked WebSocket it streams the main display as JPEG and accepts taps, scrolls,
drags, typing, keys, and tasks for the persistent agent session (a task sent while one runs
steers it; also `cancel` and `reset`). The token is in `~/.config/sight/remote-token`
(`sightd remote-token`). A Cloudflare named tunnel (LaunchAgent `local.sight.tunnel`)
publishes it at `wss://sight-mac.<domain>`. The client is the Mac tab in the finance app
(pft-native).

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
- Agent: `SIGHT_CLAUDE` sets the `claude` path (default `~/.local/bin/claude`). Models: see "Model
  routing" above. `SIGHT_EFFORT=low|medium|high` passes `--effort` (low measured no faster on Sonnet).
- Typing uses real key codes for the current keyboard layout, with a unicode fallback for
  other characters, because SwiftUI fields (including Calculator) ignore unicode-only key events.
  `SIGHT_AUTO_CONFIRM=1` skips risk prompts, and is meant for tests only. Run
  `sightd ocr` once after rebuilding, so the first agent step doesn't pay the OCR
  compile cost.
