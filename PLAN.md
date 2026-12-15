# Sight — local visual context for a personal assistant

Turns what is on the Mac screen (later: images, PDFs, camera) into structured visual
context — text, UI elements, coordinates, meaning — 100% on-device. Other apps
(Dr Watson, Vidura, ATLAS, Claude Code via MCP) call it.

Decisions (2026-12-14, updated 2026-12-15): standalone local service; Mac screen is the first input;
LFM3-VL-2B is the visual reasoner; Apple Intelligence raises accuracy; the user
upgrades to macOS 27 (needed for Foundation Models image input).

## Architecture

```
            capture (ScreenCaptureKit: display / front window / region; or file)
                                   │
              ┌────────────────────┴────────────────────┐
              │  Apple layer (Swift, sightd)            │
              │  • AX tree   exact UI elements + frames │  ~90 ms
              │  • Vision    OCR lines + boxes          │  ~1 s full Retina
              │  • Vision    saliency / rects / barcode │
              │  • FM (27)   router · fuser · 2nd look  │
              └────────────────────┬────────────────────┘
                     router picks the cheapest path that can answer
        ┌──────────────┬───────────┴───────────┬──────────────────────┐
     AX/OCR only    LFM3 point/box          LFM3 describe          FM image (27)
     (exact)        (then snap to AX/OCR)   (OCR-anchored prompt)  (cross-check)
        └──────────────┴───────────┬───────────┴──────────────────────┘
                                   │
                    Structured visual context (JSON)
                    {text[], elements[], objects[], answer,
                     confidence, provenance per field}
                                   │
                     localhost HTTP  +  MCP (stdio)
```

Processes: `sightd` (Swift, owns permissions, capture, Apple frameworks, API) and
`sidecar` (Python, mlx-vlm, keeps LFM3 warm, localhost only). Swift → sidecar over
HTTP on 127.0.0.1.

## How Apple Intelligence makes LFM3 more accurate

1. **Snap to ground truth.** LFM3 returns a 0–1000 point; snap it to the smallest AX
   element or OCR box that contains it and whose name matches the query. Coordinates
   come back exact; the VLM only decides *which* element.
2. **Skip the VLM when possible.** "Where is the Send button" → AX label match first;
   LFM3 only when AX is empty or ambiguous (canvas apps, images, games, remote desktop).
3. **OCR-anchored prompting.** Put Vision's OCR lines (text + coarse position) into the
   LFM3 prompt so it reasons over correct text instead of re-reading small glyphs.
4. **Overview → zoom.** Full Retina = ~5.5k image tokens, ~14 s. Half-size = ~1.4k
   tokens, ~3 s. Ask at half-size, then crop the region (AX window / saliency / LFM3
   box) at full resolution for detail.
5. **Foundation Models (macOS 27).** Independent image read as a second opinion and a
   guided-generation agreement judge — disagreement triggers a sharper LFM3 pass and
   lowers `confidence`; fallback answerer over OCR text when LFM3 is offline.
   (Planned router and coordinate tie-breaker were dropped after losing in eval; see below.)

## Phase 0 results (2026-12-14, M4 16 GB, macOS 15.5)

| check | result |
|---|---|
| LFM3-VL-2B-MLX-4bit via mlx-vlm 0.8.4 | works, ~1.4 GB RSS, loads in ~1 s when cached |
| full Retina 2940×1912 | ~5.5k prompt tokens, ~14 s per question |
| half-size 1470×956 | ~1.4k prompt tokens, ~3 s per question |
| pointing "browser address bar" | both sizes land in the omnibox row |
| thinking | template defaults ON; pass `enable_thinking=False` for direct answers |
| Vision OCR, full Retina | 82 lines, ~1.1 s (debug build) |
| AX tree, front window | 286 elements, 86 ms |

## Prior art (checked 2026-12-14)

- Nobody found shipping LFM3-VL + Apple Intelligence fused for accuracy.
- Closest: Haruhiyuki/vision-mcp (AX → Apple Vision OCR → visual model as fallback,
  cheapest signal first); JPWORLD/vision-agent (local Ollama VLM + Vision OCR, no AX);
  peakmojo/macos-visual-agent (AX + Vision done, local LLM "coming soon");
  BillJr99/OSScreenObserver (AX + Tesseract + Claude Vision, not local).
- Apple's own WWDC26 pattern: Foundation Models image prompts + Vision tools (OCRTool).
- macOS 27 Foundation Models has a pluggable `LanguageModel` protocol (WWDC26 session
  339); MLX models can sit behind the same `LanguageModelSession` API. Re-evaluate the
  Python sidecar in Phase 4: if MLX Swift LM runs LFM3-VL with image attachments,
  everything can be one Swift process.
- tayarndt/LFM3-VL-2B-CoreAI: community Core AI conversion, macOS 27.2+, fixed 512×512
  input (too small for screens without tiling), fp16 3.8 GB. Watch, don't depend on.

## Phases

- **0 — spike** ✅ 2026-12-14. Model runs, OCR + AX probes, latency known.
- **1 — sidecar API** ✅ 2026-12-15. FastAPI on 127.0.0.1:7879, warm model, vision-feature
  cache (2nd question on the same image: 5.4 s → 1.9 s).
- **2 — sightd core** ✅ ScreenCaptureKit capture, AX + OCR snapshot, locate (AX → LFM3
  overview → zoom → snap), ask, HTTP on 127.0.0.1:7878, MCP over stdio.
- **3 — eval** ✅ `eval-capture` auto-labels targets from AX; `eval` (locate) and `ask-eval`
  (hand-written Q&A). Results in README.
- **4 — macOS 27 + Foundation Models** ✅ macOS 27.2.1, CLT 27.2 (no full Xcode: runtime
  `DynamicGenerationSchema` instead of `@Generable`). Image attachments work.
- **5 — clients**: MCP ready (`claude mcp add sight -- …/sightd mcp`); Vidura/ATLAS tool still
  to wire.
- **6 — agent (any app, by voice)** ✅ 2026-12-15. Claude plans and Sight sees and acts locally.
  `sightd agent` runs `claude -p` with only the Sight MCP tools: observe/find/ask/screenshot
  plus click/type/key/scroll/open/wait_for, using CGEvent and NSWorkspace. Risky steps go
  through Dr Watson's agent-prompt socket, falling back to a dialog that defaults to Deny.
  The Dr Watson command bar (⌥⇧⌘Space) is what Wispr Flow dictates into. Live tests:
  YouTube search and seek to a timestamp (31 s), Calculator 23×47 (42 s), Finder
  newest downloads (51 s).
- **7 — phone remote** ✅ 2026-12-15. `sightd remote` (screen stream + touch + tasks over a
  token WebSocket), Cloudflare tunnel, Mac tab in the finance app.
- **8 — live mode (Skydive parity)** ✅ 2026-12-15. Persistent session with steering, a live
  screen stream for settle/prefetch, a local decision model for `expect`/`condition`, overlay
  (status, rings, annotate, countdown), Esc Esc stop, pause on user input, camera, live
  voice in Dr Watson. See README "Live mode".
- **later**: PDFs (Vision `RecognizeDocumentsRequest`), camera, more eval apps, icon-only
  buttons without AX (the main remaining miss), MLX Swift LM to drop the Python sidecar.

## What the evals changed (2026-12-15)

- **AX first is the whole game for real apps**: 97.4% hit at ~4 ms vs 56% for LFM3 alone.
  LFM3 matters for apps/regions without a useful AX tree (canvas, images, remote screens).
- **Matching bugs found by eval**: role words inside names ("Copy *link*") were stripped;
  exact-name matches now win outright; long chat text mentioning the query is down-weighted.
- **Without AX**: zoom + snap + "exact OCR label beats the VLM point" raised LFM3 from 56.4%
  to 64.1%. Single-glyph OCR is not trusted (Vision read a stylised 9 as 6).
- **Apple model as coordinate tie-breaker lost** (51% vs 56%): ~3B text model is weak at
  picking among boxes. Now opt-in (`SIGHT_APPLE_CHOOSE=1`).
- **Apple model as router/text reader lost** for `ask` (7/12 vs 9/12): it routed "which
  section is selected" to locate and guessed layout from OCR text alone. `ask` now uses LFM3
  with an OCR-anchored prompt as the primary answer and Apple's model as an independent
  image read + judge; disagreement triggers a sharper LFM3 pass and self-consistency.
- **The Apple judge is unreliable on short answers** ("0" vs "0" judged as disagreeing), so
  agreement is checked deterministically first; unresolved disagreement keeps the primary
  answer at low confidence rather than a rewritten one.

## Run

```
cd sidecar && uv run python bench.py ../samples/screen.png   # LFM3 latency
cd sightd && swift build && .build/debug/sightd ax           # needs Accessibility
.build/debug/sightd ocr ../samples/screen.png
```
