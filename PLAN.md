# Sight — local visual context for a personal assistant

Turns what is on the Mac screen (later: images, PDFs, camera) into structured visual
context — text, UI elements, coordinates, meaning — 100% on-device. Other apps
(Dr Watson, Vidura, ATLAS, Claude Code via MCP) call it.

Decisions (2026-12-14): standalone local service; Mac screen is the first input;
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
5. **Foundation Models (macOS 27).** `@Generable` router (typed route choice);
   fuser that merges AX + OCR + LFM3 into the final JSON with guided generation;
   independent image read as a second opinion — disagreement triggers a zoom retry
   and lowers `confidence`.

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

- **0 — spike** ✅ model runs, OCR + AX probes (`sightd ax|ocr`), latency known.
- **1 — sidecar API**: FastAPI on 127.0.0.1 (`/describe`, `/point`, `/boxes`), warm
  model, vision-feature cache so several questions about one screenshot reuse the encode.
- **2 — sightd core**: ScreenCaptureKit capture, `/context` endpoint returning AX + OCR
  + downscaled image; rule-based router; snap + overview→zoom; JSON schema v1.
- **3 — eval set**: ~50 labelled screenshots of the user's real apps (Chrome, T3 Code,
  Finder, Mail, Slack…) with target boxes; metrics = point-in-box hit rate, text
  exact-match, latency. Every accuracy change is measured against this.
- **4 — macOS 27 + Foundation Models**: requires the OS upgrade + Xcode 27. Router,
  fuser, second-opinion; gate with `#available(macOS 27, *)`.
- **5 — clients**: MCP server for Claude Code / agents; Dr Watson hotkey ("what's
  this?"); Vidura/ATLAS tool.
- **later**: PDFs (Vision `RecognizeDocumentsRequest`), camera, OmniParser/YOLO only if
  eval shows AX + LFM3 misses.

## Run

```
cd sidecar && uv run python bench.py ../samples/screen.png   # LFM3 latency
cd sightd && swift build && .build/debug/sightd ax           # needs Accessibility
.build/debug/sightd ocr ../samples/screen.png
```
