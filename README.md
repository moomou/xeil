# Xeil

Native macOS PDF reader. Skim alternative built on PDFKit with smart
dark mode (text inverted, images preserved). Pure native, no embedded
browser, no PDF.js — uses Apple's PDFKit so zoom/scroll/selection/search
are GPU-composited and butter-smooth.

[Website](https://moomou.github.io/xeil/) ·
[Latest release](https://github.com/moomou/xeil/releases/latest) ·
[Source](https://github.com/moomou/xeil)

## Status: v0.2

- ✅ PDFKit-based viewer: native zoom, continuous scroll, link history,
  text selection, find-in-document (⌘F), bookmarks/outline (via PDFKit)
- ✅ **Smart dark mode** — inverts each visible page in place via a
  GPU `differenceBlendMode` layer, with image regions cut out by an
  even-odd mask path so figures keep their original colors
  (⌘⇧D to toggle)
- ✅ Image regions extracted directly from each PDF's content stream
  (`CGPDFScanner`), cached per-page on a background queue
- ✅ Skim-style nav history: ⌘[ Back / ⌘] Forward (uses PDFView's own
  destination stack)
- ✅ Native ⌘O open; double-click in Finder works (`CFBundleDocumentTypes`)
- ✅ Highlight annotations (⌘H) via real `PDFAnnotationHighlight`;
  persisted to `~/.xeil/annotations/<sha256>.json` (keyed by PDF
  content hash, not path — survives renames/moves) and re-applied on
  next open
- ✅ Export annotated PDF (⌘E) — Preview/Skim/Acrobat compatible
- ⏳ Outline + thumbnail sidebar
- ⏳ App icon, code signing, notarization

## Run

```
./build.sh
open -a build/Xeil.app some.pdf
```

Requires macOS 13+ and the Swift CLI toolchain (`xcode-select --install`
if `swift --version` fails). No Xcode needed.

The default build contains only the core PDF reader. AI Guided Reading
depends on the `copilot` CLI and is opt-in at compile time:

```
XEIL_ENABLE_AI=1 ./build.sh
```

The default build performs no telemetry or document uploads. In an
AI-enabled build, Xeil asks for per-document confirmation before sending
extracted PDF text through the external Copilot CLI.

## Install (from a release download)

Xeil releases are currently **ad-hoc signed and not notarized**. Verify the
published SHA-256 checksum, move `Xeil.app` into Applications, then
right-click it and choose **Open**. On macOS 15+, approval may appear under
System Settings → Privacy & Security → **Open Anyway** after the first
launch attempt.

If you build from source with `./build.sh` instead, neither step is
needed — the script ad-hoc signs the bundle and the local copy in
`/Applications` never gets a quarantine xattr.

## Architecture

```
xeil/
├── XeilApp/
│   ├── Package.swift
│   ├── Tests/XeilChecks/main.swift          # core + dark-mode verification checks
│   └── Sources/XeilApp/
│       ├── main.swift                       # NSApplication boot
│       ├── AppDelegate.swift                # menu wiring, file open, doc types
│       ├── PDFViewController.swift          # PDFView host, dark toggle, tools, find
│       ├── XeilPDFPage.swift                # vector dark mode + CGPDFScanner image detection
│       ├── XeilPDFDocumentDelegate.swift    # tells PDFKit to use XeilPDFPage
│       ├── AnnotationMarkupOverlayView.swift# live dark-mode markup overlay
│       ├── AnnotationToolbar.swift          # floating draggable tool palette
│       ├── AnnotationStore.swift            # ~/.xeil/annotations/<sha256>.json store
│       ├── FileHash.swift                   # streaming SHA-256 helper
│       ├── FindBar.swift / FindScrollTicks.swift
│       ├── OutlineNavSidebar.swift          # compact TOC sidebar
│       └── VimMode*.swift / XeilWindow.swift / XeilPDFView.swift
├── build.sh                                 # → build/Xeil.app
└── README.md
```

### How "image-preserving dark mode" works

`XeilPDFPage` subclasses `PDFPage` and overrides `draw(with:to:)`. When
dark mode is on for a document, Xeil preserves full vector sharpness
without rasterizing an intermediate bitmap:

1. Paint opaque white paper across the active display box (`transform(for: box)`)
   so PDFs with transparent backgrounds invert cleanly to black.
2. Call `super.draw(with: box, to: context)` so PDFKit draws subpixel-sharp
   vector text and graphics directly into the tile context.
3. Scan the page's content stream once with `PDFImageRectScanner`
   (`CGPDFScanner`), tracking the CTM, clip paths, Form XObject `/BBox`
   clips, repeated Forms, and inline images, then collapse the visible
   image rectangles into a non-overlapping, vertically coalesced cover.
4. Under `transform(for: box)` (so rotated and cropped pages align
   pixel-for-pixel), clip to `(page ∖ tile image holes)` via the even-odd
   rule and apply a single `.difference` white fill. Text and paper invert
   once; images stay in their original colors.

Markup annotations (highlights, underlines, strikethroughs) are hidden
from PDFKit's light-paper pass in dark mode and redrawn live in
`AnnotationMarkupOverlayView` with dark-surface luminance lifting.

### Annotations persistence

`AnnotationStore` snapshots user annotations (`Highlight`, `Underline`,
`StrikeOut`, `Text`) from the live document into
`~/.xeil/annotations/<sha256-of-pdf>.json` (caching the file hash per open
document) and replays them on next open without duplicating embedded PDF
annotations.

## Shortcuts

| Action | Shortcut |
|---|---|
| Open… | ⌘O |
| Export Annotated PDF… | ⌘E |
| Save Annotations | ⌘S |
| Find | ⌘F |
| Highlight Selection | ⌘H |
| Remove Highlights On Page | ⌘⇧H |
| Toggle Dark Mode | ⌘⇧D |
| Back | ⌘[ |
| Forward | ⌘] |
| Zoom In | ⌘+ |
| Zoom Out | ⌘- |
| Actual Size | ⌘0 |

### Vimium-style navigation

Bare keys work whenever the PDF has focus. Press `?` in Xeil for the
in-app reference. Counts work with movement commands (`5j`, `3]]`).

| Action | Key |
|---|---|
| Scroll left / down / up / right | `h` / `j` / `k` / `l` |
| Scroll half-page down / up | `d` / `u` |
| Scroll full-page down / up | `Space` / `Shift-Space` |
| Top / bottom of document | `gg` / `G` |
| Far left / far right | `zH` / `zL` |
| Previous / next PDF page | `[[` / `]]` |
| Hint and open a visible PDF link | `f` |
| Find; next / previous match | `/`; `n` / `N` |
| Back / forward in link history | `H` / `L` |
| Previous / next document window | `J` / `K` |
| Refresh rendering / open a PDF | `r` / `o` |
| Copy current file URL | `yy` |
| Cancel hints, queued keys, or find | `Esc` or `Ctrl-[` |
