# Xeil — Agent Onboarding

This file is the entry-point for any future AI agent picking up Xeil.
Read this **before** touching code. It captures architecture decisions,
hard-won gotchas, and the build/install/verify workflow that the
prior agents converged on after multiple painful iterations.

The `README.md` next to this file is human-facing and slightly out of
date — prefer this document for engineering context.

---

## 1. Project intent

Xeil is a **native macOS PDF reader**, aimed at being a Skim
competitor. The two features that justify the project's existence:

1. **Smart dark mode** — text inverts, but images and photo-like
   figures stay in their original colors. No web view, no PDF.js.
2. **Skim-style annotation workflow** — floating draggable tool
   palette with sticky tool modes (arm tool → drag-select →
   auto-apply), individual-pick eraser, undo/redo, central JSON store
   (`~/.xeil/annotations/<sha256>.json`, keyed by PDF content hash) +
   native PDF annotation export.

Everything else (zoom, scroll, selection, search, link history) comes
for free from `PDFKit`.

---

## 2. Build / install / verify workflow

```
cd /path/to/mono/xeil
./build.sh           # → ./build/Xeil.app, also copies to /Applications/Xeil.app
                     # and runs lsregister -f
XEIL_SKIP_INSTALL=1 ./build.sh  # CI/package-only build; leaves /Applications untouched
XEIL_ENABLE_AI=1 ./build.sh     # opt-in AI Guided Reading + copilot integration
XEIL_VERSION=0.2.1 ./build.sh   # override the app-bundle version for a tagged release
```

`build.sh` is intentionally Xcode-free — just `swift build -c release`
plus a hand-assembled bundle (Info.plist baked inline, `Xeil.icns`
dropped under `Contents/Resources/`).

### After making changes

1. `./build.sh` — should end with `==> installed: /Applications/Xeil.app`.
2. Kill any running instance:
   `PIDS=$(pgrep -f "Xeil.app/Contents/MacOS" || true); for p in $PIDS; do kill "$p"; done`
   (Note: the harness's bash safeguard refuses `kill` on an empty
   PID, so always `[ -n "$PID" ] && kill "$PID"` style or capture
   first.)
3. Launch with a local test PDF:
   `open -a /Applications/Xeil.app /path/to/test.pdf`

### Visual verification

Use the window-targeted `screencapture` recipe — area screenshots
catch overlapping terminals on this machine.

```bash
cat > /tmp/winid.swift <<'EOF'
import AppKit
let info = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: AnyObject]] ?? []
for w in info {
    if let owner = w[kCGWindowOwnerName as String] as? String, owner == "Xeil",
       let b = w[kCGWindowBounds as String] as? [String: CGFloat], (b["Height"] ?? 0) > 500 {
        print(w[kCGWindowNumber as String] ?? ""); exit(0)
    }
}
EOF
WID=$(swift /tmp/winid.swift)
screencapture -x -o -l "$WID" /tmp/xeil.png
```

Then `view /tmp/xeil.png` to confirm visually. **Always verify both a
text-heavy and an image-heavy PDF** (see §6).

### Refreshing the Dock icon

`build.sh` already runs `lsregister -f`. If the Dock still shows a
stale icon (rare):

```bash
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -kill -r -domain local -domain system -domain user
rm -rf ~/Library/Caches/com.apple.iconservices.store
# kill Dock + Finder by PID (they auto-respawn)
```

---

## 3. Architecture map

```
xeil/
├── AGENTS.md                                    # THIS FILE
├── README.md                                    # human-facing (slightly stale)
├── .gitattributes                               # *.icns, *.png as binary
├── build.sh                                     # swift build → bundle → /Applications
├── XeilApp/
│   ├── Package.swift                            # SwiftPM, single executable target
│   ├── Resources/
│   │   ├── Xeil.icns                            # macOS icon bundle
│   │   └── Xeil-icon-source.png                 # 1024x1024 transparent squircle
│   ├── Tests/XeilChecks/
│   │   └── main.swift                           # CLT-compatible checks (dark mode, scanner, store, search, AI)
│   └── Sources/XeilApp/
│       ├── main.swift                           # NSApplication boot, 6 lines
│       ├── AppDelegate.swift                    # menus, file-open, window setup, NSWindowDelegate
│       ├── PDFViewController.swift              # the brain: PDFView host, dark toggle,
│       │                                        #   tool state, undo manager, eraser monitor,
│       │                                        #   toolbar placement/drag/persist
│       ├── XeilPDFPage.swift                    # custom PDFPage subclass — dark mode draw +
│       │                                        #   CGPDFScanner image-rect detection + XeilAnnotationKind
│       ├── XeilPDFDocumentDelegate.swift        # 1-liner: classForPage() → XeilPDFPage.self
│       ├── XeilPDFView.swift                    # PDFView subclass with Vim key fallback
│       ├── XeilWindow.swift                     # pre-dispatch Vim keys across PDFKit responders
│       ├── FileHash.swift                       # shared zero-copy streaming SHA-256 helper
│       ├── VimMode.swift                        # count-aware Vimium command parser + hint labels
│       ├── VimModeOverlay.swift                 # link hints, command HUD, and `?` key reference
│       ├── FindBar.swift                        # top-pinned find bar (exact/regex/fuzzy)
│       ├── FindScrollTicks.swift                # right-rail search match tick strip
│       ├── OutlineNavSidebar.swift              # compact right-rail TOC ticks + hover tooltip
│       ├── AnnotationMarkupOverlayView.swift     # live dark-mode markup outside PDF tile cache
│       ├── AnnotationToolbar.swift              # floating tool palette + GripHandleView
│       ├── AnnotationStore.swift                # central JSON store under ~/.xeil/annotations/<sha256>.json (PDF-hash keyed)
│       ├── AIGuideModels.swift                  # AI Guided Reading: guide model + ~/.xeil/guides/<sha>.json cache
│       ├── AIGuideService.swift                 #   text extract + copilot -p subprocess (posix_spawn) + JSON parse + quote locator
│       ├── AIGuideOverlayView.swift             #   transparent highlight overlay over the PDFView
│       ├── AIGuidePanel.swift                   #   right-docked explanation panel (cards)
│       └── AIGuideController.swift              #   coordinator — the ONLY type core Xeil touches
└── build/Xeil.app                               # build output (also mirrored to /Applications)
```

---

## 4. Feature implementation notes

### 4.1 Dark mode (`XeilPDFPage.swift`)

**Approach (current):** Crisp vector dark mode via Core Graphics
`.difference` blend mode. No per-pixel CPU work, no intermediate
bitmap → text stays subpixel-sharp at any zoom level.

Pipeline in `XeilPDFPage.draw(with:to:)`:

1. Paint opaque white paper across `rawBounds = self.bounds(for: box)`
   under `pageTransform = self.transform(for: box)` so PDFs with
   transparent/unpainted paper invert to pure black instead of white.
2. `super.draw(with: box, to: context)` — vector-crisp page into the
   target tile context (PDFKit applies `pageTransform` internally).
3. **Single masked invert under `pageTransform`.** Concatenate
   `pageTransform` so `rawBounds` and `PDFImageRectScanner`'s default
   user-space image rects align pixel-for-pixel even on rotated
   (90°/180°/270°) or cropped (`cropBox != mediaBox`) pages. Build an
   even-odd clip from `rawBounds` + the tile's intersecting image rects,
   then ONE `.difference` + white fill over `rawBounds`. Images keep
   their original colors untouched.

   Do **not** revert to the old "invert whole page, then un-invert each
   rect with a second `.difference`" scheme: overlapping/duplicated image
   rects un-invert an even number of times → black/white **checkerboard**.

4. Image rects come from `PDFImageRectScanner` (shared static
   `CGPDFOperatorTable`, zero-alloc path-op scanning, tracking CTM,
   active clip path including 4-corner rotated `re`, Form XObject
   `/BBox` clips, repeated Form XObjects via active-recursion set,
   inherited `/Resources`, and inline `BI ... EI` images). `scan()`
   returns `disjointCover(filterRects(rects, pageBounds:))` — a
   non-overlapping, vertically coalesced cover so even-odd clipping
   never double-counts overlaps or bleeds seams between stacked strips.

`PDFImageRectScanner` filters that prevent over-detection (do not loosen
without testing both reference PDFs in §6):

- Skip `ImageMask` (1-bit stencils → tall thin strips when CTM-mapped).
- Skip images with intrinsic `Width < 32 || Height < 32` (pattern
  tiles masquerading as content).
- Intersect each image rect with the active clip bbox and Form `/BBox`.
- Clip to the active display box; drop min dimension < 4pt and aspect
  ratio > 16:1; drop rects covering > 85% of the page (Form wrapping all).
- Break Form recursion cycles via `activeForms` stack (+ depth/visit caps)
  so repeated draws of the same Form XObject are all preserved.

**Per-document dark mode & per-page caches:**
- Dark mode is stored per `PDFDocument` (`XeilPDFPage.setDarkMode(_:for:)`
  via Obj-C associated object) so multiple windows stay independent and
  PDF export (`PDFDocument.write(to:)`, which invokes `draw(with:to:)`)
  can temporarily disable dark mode without corrupting the output PDF.
- Per-page image rects are stored via Obj-C associated object
  (`PageImageRectCache` with a per-page `scanLock` to deduplicate
  concurrent tile scans) — zero Swift stored properties (see §5.2),
  automatic cleanup on page dealloc (no pointer-reuse collisions), and
  no invalidation needed on dark-mode toggle.

Force-rerender on toggle (because PDFView ignores `needsDisplay` for
already-cached tiles): `pdfView.document = nil; pdfView.document =
doc` then restore auto-scaling/scale, scroll point, selection, and
find highlights. See `PDFViewController.forcePDFRerender()`.

**Live dark-mode markup is an overlay, not page-tile content.**
`configureAnnotationAppearance` hides PDFKit's light-paper highlight /
underline / strikeout pass in dark mode, and
`AnnotationMarkupOverlayView` redraws visible markup above the PDFView.
It maps page space through `PDFView.convert`, observes scale/page/scroll,
and is click-through. Annotation mutations call `annotationsChanged(on:)`
plus `annotationOverlay.refresh()`, so markup appears immediately without
detaching the document. Do not move live markup back into
`XeilPDFPage.draw`: PDFKit caches those tiles, requiring an expensive,
flashing full rerender after every annotation gesture.

Dark background recursion (`applyBackgroundColor()`): must set
`backgroundColor` + `layer.backgroundColor` on the PDFView's interior
`NSScrollView`, its `contentView`, its `documentView`, AND each
CALayer. Otherwise PDFView's tile-rasterizer briefly shows light
placeholders during scroll/zoom.

### 4.2 Annotation toolbar (`AnnotationToolbar.swift`)

Floating `NSView` containing an `NSVisualEffectView` (hudWindow,
withinWindow) + a 16-px-wide `GripHandleView` (six dots, openHand
cursor) + an `NSStackView` of buttons. Pinned to top-center by
default via `toolbarLeading`/`toolbarTop` constraints whose constants
are mutated during drag.

**Key wiring decisions (DO NOT BREAK):**

- Button `target` is set **directly** to the `PDFViewController` via
  `actionTarget` + `bindActionTarget()`. Responder-chain dispatch
  (`target: nil`) is unreliable when `PDFView` is first responder —
  it swallows the action. This bit twice in earlier iterations.
- The grip handle is the **only** drag region. The toolbar itself
  never overrides `mouseDown` — that would block button clicks.
- Drag uses **incremental top-down deltas**, not absolute frame
  origin. `AppKit frame.origin.y` is bottom-up; `topAnchor.constant`
  is top-down. Mixing them inverted vertical drag (down moved up).
  See `GripHandleView.mouseDragged`.
- Position persists in `UserDefaults` (`xeil.toolbarX/Y`) and
  re-clamps to view bounds in `viewDidLayout` on window resize.
- Double-click the grip resets to top-center
  (`resetToolbarPosition()`).
- Visibility toggle `⌘T` writes `xeil.toolbarVisible`.

### 4.3 Sticky tool mode

`PDFViewController.activeTool: AnnotationToolKind?` (none/highlight/
underline/strikeOut/note/eraser). Tool button click toggles the
arm-state; armed tool gets an accent ring in the toolbar
(`activeToolKey: String?`).

Auto-apply on selection settle:
- `PDFViewSelectionChanged` notification → debounced 250 ms (selection
  fires constantly during mouse drag) → `applyTool(activeTool!)`.
- The `applyTool` switch dispatches to highlight/underline/strikeOut/
  sticky-note creators or `eraseAnnotationsInSelection`.

Selectors:
- Toolbar buttons: `toolbarHighlight`, `toolbarUnderline`,
  `toolbarStrikethrough`, `toolbarStickyNote`, `toolbarEraser` → all
  call `toggleTool(_:)`.
- Menu (Annotate menu) keyboard shortcuts:
  - ⌘1…⌘5 → same toolbar* selectors (arm the tool).
  - ⌘H/⌘U/⇧⌘U/⌃⌘N → `highlightSelection`/`underlineSelection`/etc.
    which **apply immediately if a selection exists**, else toggle
    tool mode. This dual-purpose behavior is intentional.

### 4.4 Eraser

`.eraser` is a tool kind like the others. When armed:

- Local `NSEvent` monitor (`updateEraserMonitor`) intercepts
  `.leftMouseDown`, hit-tests via
  `PDFViewController.hitTestRemovableAnnotation(on:at:darkMode:)`
  (not `page.annotation(at:)`, which skips dark-mode markup because
  `shouldDisplay` is temporarily `false`), removes only that
  annotation, and returns `nil` from the monitor to **consume the
  click** (so no stray text selection starts).
- Misses pass through, so the user can still drag-select.
- Drag-select → `applyTool(.eraser)` → `eraseAnnotationsInSelection`
  removes every annotation overlapping any selected-line bounds (dedup
  by `ObjectIdentifier`).
- Cursor becomes `NSCursor.disappearingItem` while armed (`.push()`/
  `.pop()` on tool transitions).

`eraseAllOnVisiblePages()` (⇧⌘H Annotate menu) is the nuke-all
fallback. Operates on `pdfView.visiblePages` (not `currentPage`,
which can be stale in continuous mode).

### 4.5 Undo/redo

- `PDFViewController.annotationUndo = UndoManager()`, exposed via
  overridden `var undoManager: UndoManager? { annotationUndo }`.
- `AppDelegate` is the `NSWindowDelegate` and implements
  `windowWillReturnUndoManager(_:)` to return
  `controller?.undoManager` — this is what makes the standard
  `undo:` / `redo:` responder-chain actions find our manager.
- Edit menu has `Undo` (⌘Z) / `Redo` (⇧⌘Z) wired to
  `Selector(("undo:"))` / `Selector(("redo:"))`.
- All annotation mutations go through `addAnnotation(_:to:)` /
  `removeAnnotation(_:from:)` helpers that register paired undo ops
  + flush the store.
- Multi-annotation operations (line-by-line highlight, drag-erase,
  page nuke) wrap in `beginUndoGrouping()`/`endUndoGrouping()` so one
  ⌘Z reverses the whole gesture.
- Undo stack cleared on every `loadPDF(at:)`.

### 4.6 Persistence

`AnnotationStore.swift` snapshots all `PDFAnnotation`s to JSON under
`~/.xeil/annotations/<sha256-of-pdf-bytes>.json`. The key is the
SHA-256 of the PDF file contents, so renames/moves preserve
annotations and the source file's directory is never touched. Legacy
`<file>.xeil.json` sidecars next to a PDF are auto-migrated into the
central store on first load. Load + replay on
`loadPDF(at:)`. Export annotated PDF (`⌘E`) writes a new PDF with
embedded annotations via `PDFDocument.write(to:)`.

### 4.7 AI Guided Reading (`AIGuide*.swift`)

**Compile-time optional.** Default builds exclude all `AIGuide*` code and
the View-menu entry because the feature assumes a working `copilot` CLI.
`XEIL_ENABLE_AI=1 ./build.sh` passes `-DXEIL_AI_GUIDE`; every AI source file
and core integration point must remain inside `#if XEIL_AI_GUIDE`.
Before the first analysis of each opened document, `AIGuideController` must
obtain explicit consent that extracted PDF text will be sent through the
external Copilot CLI. Consent is document-scoped and is never persisted.

⇧⌘D's sibling ⇧⌘A. A "professor for a high-schooler" reads the PDF via
the `copilot` CLI and produces a guide: colored highlight overlay on the
key passages + a right-docked panel of plain-language explanations.
Clicking a card scrolls the PDF to that passage; clicking a highlight in
the PDF focuses (and scrolls to) its card in the panel without moving the
PDF; scrolling the PDF syncs the active card. Result is cached by PDF SHA
under `~/.xeil/guides/<sha>-v<schemaVersion>.json` so re-opening is
instant; the version suffix auto-invalidates guides from an older
(shallower) pipeline.

**Decoupled by design** (per the standing rule to keep features off the
core reader). Five self-contained files; the ONLY type core Xeil touches
is `AIGuideController`:

- `AIGuideModels.swift` — `AIGuide`/`Point` Codable + `AIGuideCache`
  (streaming SHA, schema-versioned `~/.xeil/guides/`).
- `AIGuideService.swift` — real-content text extraction (drops trailing
  references/bibliography/acknowledgements/appendix/supplementary — see
  `endMatterCut`; **no small char cap** — a 600K safety ceiling only),
  splits into small page chunks, runs `copilot -p` **concurrently** per
  chunk, merges/sorts points, streams partial guides back, plus the
  quote→`PDFSelection` locator.
- `AIGuideOverlayView.swift` — a transparent view over the PDFView drawing
  the highlight boxes. **Custom overlay, NOT PDFAnnotations** — that's the
  key decoupling: AI highlights never enter the annotation store, export,
  or undo. Converts page→view coords and repositions on
  `PDFViewScaleChanged`/`PageChanged` + the clip-view bounds notification.
- `AIGuidePanel.swift` — the side panel (title/summary + cards, loading /
  streaming / error+retry states). Cards are **compact previews** (heading
  + 1-line quote + 3-line explanation) that **expand on select** into a
  large, high-contrast "professor's note" (accent rail/tint, full text) —
  that's the readability contract. Dark-mode via `NSAppearance`.
- `AIGuideController.swift` — coordinator owning service+overlay+panel.

Core Xeil surface (intentionally tiny — see `PDFViewController`):
`aiGuide` is created lazily on first `toggleAIGuide()`; a stored
`pdfTrailing` constraint + `reserveRightInset(_:)` shrink the PDFView for
the panel (and hide the outline-nav / find-tick strips while it's open, via
`rightRailReserved` — they pin to the PDFView's inset edge and would else
float over the page); `loadPDF` calls `documentDidChange(url:)`;
`darkMode.didSet` calls `appearanceDidChange()`. That's it.

**Analysis is chunked + concurrent.** The doc is trimmed of end-matter,
split into small page chunks (`chunkPageTarget`), and each chunk is analyzed
by its own `copilot -p` call running **concurrently** (bounded by
`maxConcurrent`). Points merge/sort as chunks finish and stream to the panel
(`progress`), so wall-clock ≈ the slowest chunk (not the sum) and it never
looks hung. A generation token + tracked PGID set make it a strict singleton:
a new run supersedes and kills any in-flight one.

**The prompt is SELECTIVE and DEEP, not exhaustive.** The guide targets the
parts that are *hard, subtle, novel, or implementation-critical* — explicitly
skipping generic background — and ties equations back to the prose (define the
symbols, connect to the method). Each chunk is hard-capped to ≈`chunk.count+1`
points (`maxPoints`); this is essential — without the cap the model emitted
~20 points/chunk with ~1KB explanations each, which took ~4 min PER chunk and
made a multi-chunk doc feel like it *never finished*. Fewer, deeper, focused
points = fast AND higher quality. Bump `AIGuideCache.schemaVersion` when the
prompt/quality contract changes (currently 3) so older guides re-analyze.

**copilot subprocess — hard-won correctness (do not "simplify"):**
- Invoked as `copilot -p "$1" -s --no-color --available-tools=''
  --no-custom-instructions` via `/bin/zsh -lc SCRIPT xeil-aiguide PROMPT`
  (login shell resolves the asdf shim; the big prompt rides as a
  positional arg so the shell never reparses the document text).
- **PATH must be augmented (`augmentedPATH`).** Finder/Dock launches inherit a
  minimal PATH and may not source the shell configuration that locates
  `copilot` or `node`. The probe AND the spawn set PATH to the app env's PATH
  plus `~/.asdf/shims`, `~/.asdf/bin`,
  `~/.asdf/installs/nodejs/*/bin`, Homebrew, and `~/.local/bin` (dirs that
  exist). A terminal launch masks this bug because it inherits asdf on PATH.
- **`--available-tools=''` (NO tools) is mandatory.** The old
  `--allow-all-tools` let the model invoke tools: runs ballooned to
  2–9 min with wild variance AND spawned session workers that piled up.
  No tools ⇒ a fast (~10–40s), deterministic single completion.
- Launched with **`posix_spawn` + `POSIX_SPAWN_SETSID`** so the whole
  copilot tree (the Node launcher **and** its native `copilot-darwin-arm64`
  child) is its own process group. **`killpg(pgid, SIGKILL)` after EVERY
  run** (not just cancel/timeout) — the Node launcher orphans a native
  worker that lingers after stdout closes; without the sweep, every
  successful analysis leaks a worker and they accumulate until the machine
  swaps itself to death. `kill(pid)`/`Process.terminate()` miss the worker.
- **stderr → `/dev/null`, stdout → its own pipe.** Do NOT merge them: a
  lingering copilot session process can hold stderr open, so a merged pipe
  never hits EOF and `readDataToEndOfFile` blocks forever. stdout closes
  when the `-p` run finishes.
- The per-chunk timeout watchdog runs on `DispatchQueue.global()` with a
  local flag (no shared state between concurrent calls); guard is 360s.
- Text is NOT capped small (600K safety ceiling only) — modern models take
  the whole real-content doc. `extractContentPages`/`endMatterCut` drop
  trailing references/bibliography/acknowledgements/appendix/supplementary
  (citation noise, not material to teach) before chunking.

Quote anchoring: the model returns a verbatim `quote` per point;
`AIGuideService.locate` finds it on the named page via exact →
whitespace-normalized (handles line-wrap) → doc-wide `findString`.
Unlocatable quotes still show a card (no box) — graceful degradation.

### 4.8 Vimium-style navigation

`XeilWindow.sendEvent` normalizes bare keys and delegates them to
`PDFViewController` before PDFKit's private document subviews can consume
them. It bypasses `NSText`/`NSTextView`/`NSTextField` responders so find and
annotation editors retain normal input. Handled events never reach `super`,
which is essential to avoid PDFKit's `NSBeep`. `XeilPDFView.keyDown` keeps
the same dispatch as a fallback. Command parsing lives in the UI-free
`VimKeyInterpreter`, including counts and multi-key queues. Prefixes expire
after 1.2 seconds and are shown by `VimModeOverlay`.

Mappings follow Vimium where they make sense for a PDF reader:
`h/j/k/l` scroll, `d/u` move half a viewport, `gg/G` go to document edges,
`H/L` traverse PDF link history, `/` + `n/N` drive the custom find bar,
`J/K` cycle document windows, and `[[`/`]]` change PDF pages. `f` enumerates
visible `/Link` annotations, assigns prefix-free labels, and dispatches the
selected annotation's `PDFAction` or destination. `?` draws the in-app key
reference. Counts work for movement, history, page, find, and window
commands.

The overlay is a full-window sibling above the reader but returns `nil` from
`hitTest`, so it never steals mouse input or first-responder status. Keep key
handling in the window pre-dispatch path with the PDFView responder fallback;
the previous local-event-monitor implementation swallowed events but still
reached AppKit's text-input path and beeped.

---

## 5. Sharp edges (must-know gotchas)

### 5.1 PDFKit subtype string mismatch

`PDFAnnotationSubtype.highlight.rawValue` returns `"/Highlight"`
(leading slash, PDF wire format), but `PDFAnnotation.type` returns
`"Highlight"` (no slash). **Always use `XeilAnnotationKind`**
(`normalizedType(of:)`, `isRemovable(_:)`, `isMarkup(_:)`) instead of
comparing `ann.type` directly against `.rawValue`.

### 5.2 PDFKit `+alloc/-init` skips Swift property init

`PDFKit` instantiates `PDFPage` subclasses via Objective-C
`+alloc`/`-init`, which **does not run Swift stored-property
initializers**. Any instance `var dict: [K:V] = [:]` is uninitialized
garbage memory and crashes with `EXC_BAD_ACCESS at 0x10` inside
`Dictionary.subscript.getter` on `PDFKit.PDFTilePool.workQueue`.

**Always store per-page/per-document state via Obj-C associated objects
or static caches, never Swift stored properties on `PDFPage`.** See
`XeilPDFPage.pageImageRectCache()` and `XeilPDFPage.setDarkMode(_:for:)`.

### 5.3 AppKit coordinate-system mixing

- `NSView.frame.origin.y` is **bottom-up** by default.
- `NSLayoutConstraint(equalTo: topAnchor).constant` is **top-down**.

Don't mix them. The toolbar drag was inverted because we computed
delta in window space (bottom-up y) and added to a top-anchor
constant. Fix: flip dy = `downY - nowY` and use **incremental**
deltas (`dragMouse = now` after each mouseDragged).

### 5.4 Responder-chain dispatch for toolbar buttons

When `PDFView` is first responder it absorbs many actions silently.
Toolbar buttons must have an explicit `target` (the
`PDFViewController`), not rely on `target: nil` responder-chain
dispatch. Setting `AnnotationToolbar.actionTarget` auto-binds every button.

### 5.5 PDFView tile caching

`needsDisplay` / `layoutDocumentView` do NOT re-rasterize already-
cached tiles. The only reliable way to force re-render is
`pdfView.document = nil; pdfView.document = doc` then restore scale,
current page, and scroll point. See `forcePDFRerender()`.

### 5.6 Mutate-while-iterate on `page.annotations`

`page.removeAnnotation(ann)` while iterating `page.annotations` skips
items. Always snapshot first: `for ann in Array(page.annotations)`.

### 5.7 `.gitattributes` for binaries

`*.icns` and `*.png` are marked binary in `xeil/.gitattributes`.
Without this, git's autocrlf truncates icns files (lost 25 bytes on
first commit, broke the icon). Don't remove these rules.

### 5.8 `kill` in the agent harness

The bash safeguard refuses `kill` with no PID. Always:

```bash
PIDS=$(pgrep -f "Xeil.app/Contents/MacOS" || true)
for p in $PIDS; do [ -n "$p" ] && kill "$p"; done
```

---

## 6. Test PDFs

Keep test documents outside the repository and refer to them through local
environment variables rather than committing filenames or filesystem paths:

```bash
export XEIL_TEXT_TEST_PDF=/path/to/text-heavy.pdf
export XEIL_IMAGE_TEST_PDF=/path/to/image-heavy.pdf
```

Always verify both a text-heavy PDF and an image-heavy PDF. The image fixture
should include photos, logos, and multi-colored charts. If a feature touches
dark mode or image regions, test both before declaring it fixed.

---

## 7. Icon generation

`XeilApp/Resources/Xeil-icon-source.png` is the canonical 1024×1024 source.
When redesigning, keep the painted squircle at roughly 80% of the canvas,
preserve transparency, generate the standard 16–1024 px iconset with `sips`,
and compile it with `iconutil -c icns`. Do not commit private generation
hosts, account names, or local infrastructure paths.

---

## 8. Known gaps / next-step ideas

- Outline / thumbnail sidebar (PDFKit gives both natively).
- Color picker on the toolbar (highlight/underline/strike currently
  hard-coded yellow/blue/red).
- Drag-resize the sticky note instead of fixed 20×20.
- Free-text annotation tool.
- App code signing / notarization.
- The `README.md` (human-facing) is slightly stale — references
  `PDFImageRegionScanner.swift` and `CIColorMatrix` from the old
  per-pixel CPU implementation. Update it when you have time.

---

## 9. Workflow conventions

- Commits use `git commit -m "xeil: <short summary>` and end with
  the trailer:
  `Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>`
- Push to `origin/master` directly — no PR workflow on this repo.
- The Xeil project lives under `xeil/` in the mono repository. Run `git`
  from the repository root.
