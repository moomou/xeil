#if XEIL_AI_GUIDE
import Foundation
import PDFKit
import Darwin

// MARK: - AI Guided Reading — analysis service
//
// Pure logic: extract the PDF's real-content text, ask the `copilot` CLI for a
// structured professor-style guide, parse it, and locate each quote back in the
// document. No AppKit / no PDFViewController coupling — the coordinator
// (`AIGuideController`) drives it.
//
// Design (see AGENTS.md §AI Guided Reading):
//   • End-matter (references / bibliography / acknowledgements / appendix /
//     supplementary) is trimmed — it is citation noise, not content to teach.
//   • The document is split into small page chunks and analyzed CONCURRENTLY
//     (bounded), so wall-clock ≈ the slowest chunk instead of the sum, coverage
//     spans the WHOLE document (each chunk is forced to cover its own pages),
//     and there is no context truncation.
//   • Results stream in per chunk (`progress`) so the panel never looks hung.
//   • A generation token + tracked process-group set make the run a strict
//     singleton: starting a new analysis cancels every in-flight `copilot`.

final class AIGuideService {

    enum Failure: Error {
        case cancelled
        case noText
        case copilotUnavailable
        case copilotFailed(String)
        case badResponse(String)

        var message: String {
            switch self {
            case .cancelled:          return "Cancelled."
            case .noText:             return "This PDF has no selectable text to analyze."
            case .copilotUnavailable: return "The `copilot` CLI was not found on your PATH."
            case .copilotFailed(let s): return "Copilot failed: \(s)"
            case .badResponse:        return "Couldn't understand the AI response. Try again."
            }
        }
    }

    /// One page's text with its 1-based page number.
    struct PageText { let page: Int; let text: String }

    /// Safety ceiling only. Modern models handle very large contexts, so this is
    /// far above any real article; it exists purely to bound pathological input.
    private let textCeiling = 600_000
    /// Target pages per analysis chunk (kept small so each `copilot` call stays
    /// fast, streams in sooner, and is forced to cover every page it is given —
    /// fewer pages per call means less room for the model to skip some).
    private let chunkPageTarget = 3
    /// Target characters per chunk (whichever limit is hit first).
    private let chunkCharTarget = 11_000
    /// Max concurrent `copilot` processes.
    private let maxConcurrent = 3
    /// Per-chunk hard ceiling before we give up on a wedged `copilot`.
    private let chunkTimeout: TimeInterval = 360

    /// Chunks run on this CONCURRENT queue, throttled by a semaphore.
    private let workQueue = DispatchQueue(label: "dev.moomou.xeil.aiguide",
                                          qos: .userInitiated, attributes: .concurrent)

    // Singleton state, guarded by `stateLock`.
    private let stateLock = NSLock()
    private var generation = 0
    private var activePGIDs = Set<pid_t>()

    // MARK: Public API

    /// Analyze `doc`. Returns a cached result immediately when available (unless
    /// `force`). `progress` streams the merged-so-far guide as chunks land;
    /// `completion` fires once at the end. Both are delivered on the main queue.
    func analyze(document doc: PDFDocument, url: URL, force: Bool,
                 progress: @escaping (AIGuide) -> Void,
                 completion: @escaping (Result<AIGuide, Failure>) -> Void) {
        let gen = beginGeneration()   // supersedes + kills any prior run

        let sha = AIGuideCache.fileSHA256(at: url)
        if !force, let sha, let cached = AIGuideCache.load(sha: sha) {
            DispatchQueue.main.async { completion(.success(cached)) }
            return
        }

        guard Self.isCopilotAvailable() else {
            DispatchQueue.main.async { completion(.failure(.copilotUnavailable)) }
            return
        }

        // Extract on the caller's (main) thread — PDFKit is not thread-safe, so
        // all PDFDocument access happens here; chunks below carry only strings.
        let pages = Self.extractContentPages(doc, ceiling: textCeiling)
        let totalChars = pages.reduce(0) { $0 + $1.text.count }
        guard totalChars > 40 else {
            DispatchQueue.main.async { completion(.failure(.noText)) }
            return
        }

        let chunks = Self.makeChunks(pages, pageTarget: chunkPageTarget, charTarget: chunkCharTarget)
        runChunks(chunks, gen: gen, sha: sha, progress: progress, completion: completion)
    }

    func cancel() {
        stateLock.lock()
        generation += 1
        let pids = activePGIDs
        activePGIDs.removeAll()
        stateLock.unlock()
        for p in pids where p > 0 { killpg(p, SIGKILL) }
    }

    // MARK: Generation / process bookkeeping

    private func beginGeneration() -> Int {
        stateLock.lock()
        generation += 1
        let gen = generation
        let pids = activePGIDs
        activePGIDs.removeAll()
        stateLock.unlock()
        for p in pids where p > 0 { killpg(p, SIGKILL) }
        return gen
    }

    private func isStale(_ gen: Int) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return generation != gen
    }

    /// Register a live process group for `gen`. Returns false (and kills it) if
    /// the run was already superseded.
    private func registerPGID(_ pid: pid_t, gen: Int) -> Bool {
        stateLock.lock()
        if generation != gen { stateLock.unlock(); killpg(pid, SIGKILL); return false }
        activePGIDs.insert(pid)
        stateLock.unlock()
        return true
    }

    private func unregisterPGID(_ pid: pid_t) {
        stateLock.lock(); activePGIDs.remove(pid); stateLock.unlock()
    }

    // MARK: Chunk orchestration

    private func runChunks(_ chunks: [[PageText]], gen: Int, sha: String?,
                           progress: @escaping (AIGuide) -> Void,
                           completion: @escaping (Result<AIGuide, Failure>) -> Void) {
        let group = DispatchGroup()
        let sem = DispatchSemaphore(value: maxConcurrent)
        let total = chunks.count

        // Accumulators guarded by `resultsLock`.
        let resultsLock = NSLock()
        var mergedPoints: [AIGuide.Point] = []
        var title = ""
        var summary = ""
        var firstFailure: Failure?

        for (idx, chunk) in chunks.enumerated() {
            group.enter()
            workQueue.async { [weak self] in
                guard let self else { group.leave(); return }
                defer { group.leave() }
                if self.isStale(gen) { return }

                sem.wait()
                defer { sem.signal() }
                if self.isStale(gen) { return }

                let prompt = Self.buildChunkPrompt(chunk: chunk, chunkIndex: idx, chunkCount: total)
                let res = self.runCopilot(prompt: prompt, gen: gen)
                if self.isStale(gen) { return }

                switch res {
                case .failure(let f):
                    resultsLock.lock()
                    if firstFailure == nil { firstFailure = f }
                    resultsLock.unlock()
                case .success(let raw):
                    guard let parsed = Self.decodeGuide(from: raw) else {
                        resultsLock.lock()
                        if firstFailure == nil { firstFailure = .badResponse(raw) }
                        resultsLock.unlock()
                        return
                    }
                    resultsLock.lock()
                    mergedPoints.append(contentsOf: parsed.points)
                    if title.isEmpty, !parsed.title.isEmpty { title = parsed.title }
                    if summary.isEmpty, !parsed.summary.isEmpty { summary = parsed.summary }
                    let snapshot = Self.assemble(title: title, summary: summary, points: mergedPoints)
                    resultsLock.unlock()

                    if !parsed.points.isEmpty {
                        DispatchQueue.main.async {
                            guard !self.isStale(gen) else { return }
                            progress(snapshot)
                        }
                    }
                }
            }
        }

        group.notify(queue: workQueue) { [weak self] in
            guard let self, !self.isStale(gen) else { return }
            resultsLock.lock()
            let pts = mergedPoints, t = title, s = summary, fail = firstFailure
            resultsLock.unlock()

            if pts.isEmpty {
                DispatchQueue.main.async { completion(.failure(fail ?? .badResponse(""))) }
                return
            }
            let guide = Self.assemble(title: t, summary: s, points: pts)
            if let sha { AIGuideCache.save(guide, sha: sha) }
            DispatchQueue.main.async { completion(.success(guide)) }
        }
    }

    /// Sort points into reading order (page, then arrival order) and fill in
    /// sensible title/summary defaults.
    static func assemble(title: String, summary: String, points: [AIGuide.Point]) -> AIGuide {
        let ordered = points.enumerated()
            .sorted { $0.element.page != $1.element.page
                ? $0.element.page < $1.element.page
                : $0.offset < $1.offset }
            .map { $0.element }
        return AIGuide(title: title.isEmpty ? "Reading Guide" : title,
                       summary: summary,
                       points: ordered)
    }

    // MARK: Copilot subprocess

    /// True if a `copilot` binary is resolvable via the user's login shell.
    static func isCopilotAvailable() -> Bool { resolvedCopilotPath != nil }

    /// PATH augmented with the dirs where `copilot` (and its `node` runtime)
    /// actually live, so it resolves even when the app is launched from
    /// Finder/Dock. LaunchServices gives the app a minimal PATH
    /// (`/usr/bin:/bin:…`), and this user's asdf setup is NOT in any zsh
    /// dotfile, so a plain login shell can't find copilot — the probe/spawn
    /// then fail with "copilot not found" even though a terminal works. We
    /// prepend the common install locations that exist on disk (asdf shims are
    /// version-aware and resolve both copilot and node).
    static let augmentedPATH: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var candidates = ["\(home)/.asdf/shims", "\(home)/.asdf/bin"]
        // Direct nodejs install bins (fallback if shims are absent/stale).
        let nodeInstalls = "\(home)/.asdf/installs/nodejs"
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: nodeInstalls) {
            for v in versions { candidates.append("\(nodeInstalls)/\(v)/bin") }
        }
        // Homebrew (Apple Silicon + Intel), nvm, and common user/npm locations.
        candidates += ["/opt/homebrew/bin", "/usr/local/bin",
                       "\(home)/.local/bin", "\(home)/.npm-global/bin",
                       "\(home)/.nvm/current/bin"]
        let fm = FileManager.default
        let present = candidates.filter {
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: $0, isDirectory: &isDir) && isDir.boolValue
        }
        let existing = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        return (present + [existing]).joined(separator: ":")
    }()

    /// The app's environment with PATH overridden to `augmentedPATH`.
    private static func spawnEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = augmentedPATH
        return env
    }

    private static let resolvedCopilotPath: String? = {
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/bin/zsh")
        probe.arguments = ["-lc", "command -v copilot"]
        probe.environment = spawnEnvironment()
        let out = Pipe()
        probe.standardOutput = out
        probe.standardError = FileHandle.nullDevice
        do { try probe.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        probe.waitUntilExit()
        let path = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let path, !path.isEmpty { return path }
        return nil
    }()

    /// Runs one `copilot -p` invocation to completion. Self-contained: all
    /// per-call state is local so concurrent chunk calls never interfere.
    private func runCopilot(prompt: String, gen: Int) -> Result<String, Failure> {
        // Login shell resolves asdf/nvm shims; the prompt is a positional arg
        // ($1) so the (large) document text is never reparsed by the shell.
        // `--available-tools=''` gives the model NO tools: this is a pure
        // text→JSON task, and leaving tools enabled (the old --allow-all-tools)
        // let copilot burn minutes invoking tools and spawn lingering session
        // workers. No tools ⇒ a fast, deterministic single completion.
        let script = "copilot -p \"$1\" -s --no-color --available-tools='' --no-custom-instructions"
        let argv = ["/bin/zsh", "-lc", script, "xeil-aiguide", prompt]
        // PATH is augmented so copilot/node resolve when launched from Finder.
        let env = Self.spawnEnvironment().map { "\($0.key)=\($0.value)" }

        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return .failure(.copilotFailed("pipe() failed")) }
        let readFD = fds[0], writeFD = fds[1]

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        // stdout → our pipe; stderr → /dev/null. We do NOT merge stderr into the
        // pipe: a lingering copilot session process can hold stderr open, which
        // would keep the pipe from ever reaching EOF and wedge our read. stdout
        // closes when the -p run finishes.
        posix_spawn_file_actions_adddup2(&actions, writeFD, STDOUT_FILENO)
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addclose(&actions, readFD)
        posix_spawn_file_actions_addclose(&actions, writeFD)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        // New session → child is its own process-group leader (pgid == pid), so
        // we can killpg the whole tree on cancel/timeout.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))

        var pid: pid_t = 0
        let rc = Self.withCArray(argv) { cargv in
            Self.withCArray(env) { cenv in
                posix_spawn(&pid, "/bin/zsh", &actions, &attr, cargv, cenv)
            }
        }
        posix_spawn_file_actions_destroy(&actions)
        posix_spawnattr_destroy(&attr)
        close(writeFD)   // parent doesn't write

        guard rc == 0 else {
            close(readFD)
            return .failure(.copilotFailed("spawn failed (\(rc))"))
        }

        // Track this process group so cancel()/supersede can kill it.
        guard registerPGID(pid, gen: gen) else {
            close(readFD)
            var st: Int32 = 0; waitpid(pid, &st, 0)
            return .failure(.cancelled)
        }

        // Watchdog on a separate queue (this thread is blocked reading). Local
        // flag avoids any shared mutable state between concurrent calls.
        let timedOut = TimeoutFlag()
        let watchdog = DispatchWorkItem {
            timedOut.set()
            killpg(pid, SIGKILL)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + chunkTimeout, execute: watchdog)

        // Read to EOF. When the process (group) exits or is killed, all write
        // ends close → EOF → this returns, so we never wedge.
        let handle = FileHandle(fileDescriptor: readFD, closeOnDealloc: true)
        let outData = handle.readDataToEndOfFile()
        watchdog.cancel()

        // Sweep the whole process group before reaping. The copilot CLI is a
        // Node launcher that spawns a native worker which can linger after
        // stdout closes; without this, every successful analysis would orphan a
        // worker and they pile up (slowing later runs / hitting rate limits).
        // We spawned via SETSID so pgid == pid, and the output is already read,
        // so this is safe. Done before waitpid so `pid` can't be recycled.
        killpg(pid, SIGKILL)

        var status: Int32 = 0
        waitpid(pid, &status, 0)     // reap (still our child despite new session)
        unregisterPGID(pid)

        if isStale(gen) { return .failure(.cancelled) }
        if timedOut.isSet {
            return .failure(.copilotFailed("timed out after \(Int(chunkTimeout))s"))
        }
        let out = String(data: outData, encoding: .utf8) ?? ""
        // The leader (zsh) exits 0 on a normal -p run before our sweep, so the
        // reaped status reflects the real outcome; a killed lingering worker is
        // a different group member and doesn't change the leader's status.
        let exitedNormally = (status & 0x7f) == 0
        let code = (status >> 8) & 0xff
        // SIGKILL from our own sweep is expected; only treat a *non-zero* real
        // exit as failure.
        if exitedNormally, code != 0 {
            let detail = out.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(.copilotFailed(detail.isEmpty ? "exit \(code)" : String(detail.prefix(300))))
        }
        return .success(out)
    }

    /// Tiny thread-safe boolean for the watchdog↔reader handoff.
    private final class TimeoutFlag {
        private let lock = NSLock()
        private var flag = false
        func set() { lock.lock(); flag = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    }

    /// Builds a null-terminated C string array for posix_spawn and frees it
    /// after `body` returns.
    private static func withCArray<R>(_ strings: [String],
                                      _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> R) -> R {
        var c: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
        c.append(nil)
        defer { for p in c where p != nil { free(p) } }
        return c.withUnsafeBufferPointer { body($0.baseAddress!) }
    }

    // MARK: Text extraction + end-matter trimming

    /// Returns the document's real-content pages, dropping trailing end-matter
    /// (references / bibliography / acknowledgements / appendix / supplementary),
    /// which is citation noise rather than material to teach.
    static func extractContentPages(_ doc: PDFDocument, ceiling: Int) -> [PageText] {
        var raw: [(Int, String)] = []
        for i in 0..<doc.pageCount {
            let s = doc.page(at: i)?.string ?? ""
            raw.append((i + 1, s))
        }

        let cut = endMatterCut(pages: raw)

        var result: [PageText] = []
        var used = 0
        for (page, s) in raw {
            var text = s
            if let cut {
                if page > cut.page { break }
                if page == cut.page {
                    let ns = s as NSString
                    text = ns.substring(to: min(cut.offset, ns.length))
                }
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                result.append(PageText(page: page, text: text))
                used += text.count
                if used >= ceiling { break }
            }
            if let cut, page == cut.page { break }
        }
        return result
    }

    /// Finds where trailing end-matter begins: the first heading-like end-matter
    /// line at or after `minPage`. Returns its (1-based page, char offset within
    /// that page) so content above it on the same page is kept.
    static func endMatterCut(pages: [(Int, String)]) -> (page: Int, offset: Int)? {
        // References/bibliography never start on the opening pages of real
        // material, so requiring page ≥ 3 avoids false positives (e.g. a forward
        // mention of "references") while still catching short papers whose
        // bibliography inflates the page count.
        let minPage = 3
        let markers: Set<String> = ["references", "reference", "bibliography", "works cited",
            "acknowledgements", "acknowledgments", "acknowledgement", "acknowledgment",
            "appendix", "appendices", "supplementary material", "supplementary materials",
            "supplementary information", "supplement"]
        for (page, s) in pages where page >= minPage {
            if let off = headingOffset(in: s, markers: markers) {
                return (page, off)
            }
        }
        return nil
    }

    /// Strips a leading section numbering prefix such as "7 ", "a. ", "vii) "
    /// without per-line regex compilation.
    private static func stripLeadingSectionNumber(_ s: Substring) -> Substring {
        var idx = s.startIndex
        var count = 0
        while idx < s.endIndex && count < 4 {
            let ch = s[idx]
            let isSectionChar = (ch >= "0" && ch <= "9")
                || ch == "i" || ch == "v" || ch == "x" || ch == "l" || ch == "c"
            if !isSectionChar { break }
            idx = s.index(after: idx)
            count += 1
        }
        guard count > 0, idx < s.endIndex else { return s }
        let sepStart = idx
        while idx < s.endIndex {
            let ch = s[idx]
            if ch == "." || ch == ")" || ch == " " || ch == "\t" {
                idx = s.index(after: idx)
            } else {
                break
            }
        }
        return idx > sepStart ? s[idx...] : s
    }

    /// Returns the character offset of the first line that is (essentially) just
    /// an end-matter heading, or nil. Conservative: the whole trimmed line must
    /// equal a marker, or be "appendix <short>", so body prose containing the
    /// word "references" is not mistaken for the bibliography heading.
    private static func headingOffset(in text: String, markers: Set<String>) -> Int? {
        let ns = text as NSString
        var offset: Int?
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length),
                               options: [.byLines]) { sub, subRange, _, stop in
            guard let sub else { return }
            let trimmed = sub.trimmingCharacters(in: .whitespaces).lowercased()
            var line = stripLeadingSectionNumber(trimmed[...])
            while let last = line.last, last == "." || last == ":" || last == ")" || last == " " {
                line = line.dropLast()
            }
            if markers.contains(String(line)) {
                offset = subRange.location; stop.pointee = true; return
            }
            if line.hasPrefix("appendix "), line.count <= 14 {   // "appendix a", "appendix b.1"
                offset = subRange.location; stop.pointee = true; return
            }
        }
        return offset
    }

    // MARK: Chunking

    static func makeChunks(_ pages: [PageText], pageTarget: Int, charTarget: Int) -> [[PageText]] {
        var chunks: [[PageText]] = []
        var current: [PageText] = []
        var chars = 0
        for pt in pages {
            current.append(pt)
            chars += pt.text.count
            if current.count >= pageTarget || chars >= charTarget {
                chunks.append(current); current = []; chars = 0
            }
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    static func chunkText(_ chunk: [PageText]) -> String {
        chunk.map { "=== PAGE \($0.page) ===\n\($0.text)" }.joined(separator: "\n")
    }

    // MARK: Prompt

    static func buildChunkPrompt(chunk: [PageText], chunkIndex: Int, chunkCount: Int) -> String {
        let first = chunk.first?.page ?? 1
        let last = chunk.last?.page ?? first
        let isFirst = chunkIndex == 0
        let pageList = chunk.map { String($0.page) }.joined(separator: ", ")
        // Hard cap on points per chunk. Being SELECTIVE is the point — the user
        // wants the few hardest/most-novel ideas explained deeply, not an
        // exhaustive point-per-paragraph dump (which is also what made a single
        // chunk take ~4min and the whole doc feel like it never finished).
        let maxPoints = max(2, chunk.count + 1)

        let scopeLine: String
        if chunkCount > 1 {
            scopeLine = """
            You are guiding the reader through pages \(first)–\(last) of a longer document \
            (section \(chunkIndex + 1) of \(chunkCount)). Focus ONLY on the pages given below.
            """
        } else {
            scopeLine = "You are guiding the reader through the whole document below."
        }

        let titleRule = isFirst
            ? """
            - "title": a short, specific title for the WHOLE paper (name the actual system/idea).
            - "summary": 2-3 sentences on what the paper does and — most importantly — what is \
            genuinely NEW or hard about it.
            """
            : """
            - "title": "" (empty string — this is not the first section).
            - "summary": "" (empty string).
            """

        return """
        You are a sharp researcher and engineer writing study notes that help a capable reader \
        TRULY understand a technical paper — with a heavy bias toward the parts that are HARD, \
        SUBTLE, or NOVEL, and toward how the method actually works and could be IMPLEMENTED. \
        Assume a strong student or engineer, not a child: be clear and concrete, but never dumb \
        things down, pad with generic summary, or restate the obvious.

        \(scopeLine)

        WHAT TO CALL OUT (in priority order — spend your points here):
        1. The trickiest / most easily-misunderstood parts: mechanisms the paper explains \
        tersely, non-obvious steps, hidden assumptions, and "why does this even work" moments. \
        Fill in the reasoning and details the paper leaves implicit.
        2. Equations, formal definitions, and algorithms: for each, say what every symbol and \
        operation means, what it computes and why it's built that way, and tie it back to the \
        surrounding prose and the method it implements.
        3. What is genuinely novel or clever: the core insight, why it beats prior approaches, \
        and the specific design choices that make it work.
        4. Implementation-critical details: concrete steps, data flow, key hyperparameters, \
        edge cases, and gotchas someone reproducing the work would need.
        Deliberately SKIP generic background, boilerplate, and anything a knowledgeable reader \
        would already find obvious.

        SELECTIVITY (important): Be ruthlessly selective. Return AT MOST \(maxPoints) points \
        for this section — only the ones that genuinely deserve a deep explanation (the hardest, \
        most novel, or most implementation-critical). Fewer is better than padding. Do NOT write \
        a point for every paragraph or every page; a light page may get nothing. Draw from pages \
        \(pageList), but prioritize importance over even coverage.

        DEPTH: Each "explanation" is 3-5 concrete sentences that (1) pin down exactly what the \
        passage/equation says, (2) unpack the hard or subtle part, spelling out steps the paper \
        assumes, (3) for equations, define the terms and connect them to the text, (4) name what \
        is novel or why it matters, and (5) note the practical/implementation implication where \
        relevant. Be specific; no childish analogies, no filler.

        Output ONLY minified JSON (no markdown fences, no commentary before or after) with \
        exactly this schema:
        {"title":string,"summary":string,"points":[{"page":number,"quote":string,"heading":string,"importance":string,"explanation":string}]}

        Rules:
        \(titleRule)
        - "quote": a substring copied EXACTLY and VERBATIM from that page's text (same words, \
        same spelling), 4 to 14 words long. Do NOT paraphrase. For a point about an equation, \
        quote the sentence that introduces or references it (equation glyphs don't anchor well), \
        and explain the equation itself in the explanation.
        - "page": the 1-based page number the quote is on (use the "=== PAGE N ===" markers).
        - "heading": a short (2-6 word) label naming the SPECIFIC idea or mechanism (not generic).
        - "importance": EXACTLY one of "key", "important", or "note" — use "key" for the core \
        novel mechanisms, "important" for tricky supporting details, "note" for useful context.
        - "explanation": the 3-5 sentence explanation described above.

        Section text:
        \(chunkText(chunk))
        """
    }

    // MARK: Parsing

    /// Decodes a guide object from raw model output, tolerating fences/prose.
    /// Unlike a full guide, an empty `points` array is allowed here (a chunk may
    /// legitimately contribute none).
    static func decodeGuide(from raw: String) -> AIGuide? {
        guard let json = firstJSONObject(in: raw),
              let data = json.data(using: .utf8),
              let guide = try? JSONDecoder().decode(AIGuide.self, from: data) else { return nil }
        return guide
    }

    /// Scans for the first top-level `{...}` object over UTF-8 bytes without
    /// allocating an intermediate `[Character]` array.
    private static func firstJSONObject(in s: String) -> String? {
        let utf8 = s.utf8
        let openBrace: UInt8 = 0x7B   // {
        let closeBrace: UInt8 = 0x7D  // }
        let quote: UInt8 = 0x22       // "
        let backslash: UInt8 = 0x5C   // \

        guard let start = utf8.firstIndex(of: openBrace) else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        var idx = start
        while idx < utf8.endIndex {
            let byte = utf8[idx]
            if inString {
                if escaped { escaped = false }
                else if byte == backslash { escaped = true }
                else if byte == quote { inString = false }
            } else {
                if byte == quote { inString = true }
                else if byte == openBrace { depth += 1 }
                else if byte == closeBrace {
                    depth -= 1
                    if depth == 0 {
                        let end = utf8.index(after: idx)
                        return String(decoding: utf8[start..<end], as: UTF8.self)
                    }
                }
            }
            idx = utf8.index(after: idx)
        }
        return nil
    }

    // MARK: Quote → selection locator

    /// Finds `quote` on the given 1-based page and returns a PDFSelection, or nil
    /// if it can't be located. Tries an exact case-insensitive match, then a
    /// whitespace-normalized match (handles line-wrap differences), then a
    /// document-wide `findString` as a last resort.
    static func locate(quote: String, page1Based: Int, in doc: PDFDocument) -> PDFSelection? {
        let idx = page1Based - 1
        let q = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return nil }

        if idx >= 0, idx < doc.pageCount, let page = doc.page(at: idx),
           let raw = page.string {
            let hay = raw as NSString
            let exact = hay.range(of: q, options: [.caseInsensitive])
            if exact.location != NSNotFound, let sel = page.selection(for: exact) {
                return sel
            }
            if let r = normalizedRange(of: q, in: hay), let sel = page.selection(for: r) {
                return sel
            }
        }
        // Fallback: search the whole document; prefer a hit on the named page.
        let hits = doc.findString(q, withOptions: [.caseInsensitive])
        if let onPage = hits.first(where: { sel in
            guard let p = sel.pages.first else { return false }
            return doc.index(for: p) == idx
        }) { return onPage }
        return hits.first
    }

    /// Whitespace/case-insensitive substring search returning an NSRange into
    /// `hay`'s original UTF-16 indices (so it maps straight to
    /// `PDFPage.selection(for:)`). Collapses any whitespace run to a single space
    /// in both needle and haystack before matching.
    private static func normalizedRange(of needle: String, in hay: NSString) -> NSRange? {
        func isWS(_ c: unichar) -> Bool { c == 32 || c == 9 || c == 10 || c == 13 || c == 0x00A0 }
        func lower(_ c: unichar) -> unichar { (c >= 65 && c <= 90) ? c + 32 : c }

        var norm = [unichar](); norm.reserveCapacity(hay.length)
        var map = [Int](); map.reserveCapacity(hay.length)
        var lastSpace = false
        for i in 0..<hay.length {
            let ch = hay.character(at: i)
            if isWS(ch) {
                if lastSpace { continue }
                norm.append(32); map.append(i); lastSpace = true
            } else {
                norm.append(lower(ch)); map.append(i); lastSpace = false
            }
        }

        let ndl = needle as NSString
        var q = [unichar](); lastSpace = false
        for i in 0..<ndl.length {
            let ch = ndl.character(at: i)
            if isWS(ch) {
                if lastSpace || q.isEmpty { continue }
                q.append(32); lastSpace = true
            } else {
                q.append(lower(ch)); lastSpace = false
            }
        }
        while q.last == 32 { q.removeLast() }
        guard !q.isEmpty, q.count <= norm.count else { return nil }

        let hn = norm.count, qn = q.count
        var i = 0
        while i <= hn - qn {
            var k = 0
            while k < qn && norm[i + k] == q[k] { k += 1 }
            if k == qn {
                let originStart = map[i]
                let originLast = map[i + qn - 1]
                return NSRange(location: originStart, length: originLast - originStart + 1)
            }
            i += 1
        }
        return nil
    }
}
#endif
