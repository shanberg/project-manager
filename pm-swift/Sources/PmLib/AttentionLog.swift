import Foundation

// MARK: - Where the attention went
//
// The three records PM already keeps with a clock in them — the journal, the done log, the pick log —
// each record a *moment*: this was finished at 14:26, this was picked up at 15:02. That is enough to
// put a day in order, which is what `SessionTimes` wanted of them. It is not enough to say how long
// anything took, because time spent is the question of what you were doing *between* two moments.
//
// This is the record of that. One project or area has your attention at a time — `focused.json`, a
// single global slot every surface reads — and this is that slot with a log behind it.
// See docs/time-tracking.md.
//
// ## Global, where the done and pick logs are per project
//
// A deliberate departure from done-report.md's reasoning, and a forced one: a span ends because your
// attention went *somewhere else*, and the only file that can know that is one both projects write to.
// A per-project log would record a hundred openings and never once say which of them was still going.
//
// The price, accepted: it doesn't travel with a project through archiving, and it isn't synced or
// backed up with the vault. Both are the right way round. A span is a fact about a Tuesday rather than
// about a project's history, and two Macs keeping one timeline between them would be two Macs each
// claiming the same hour.
//
// ## No duration is ever written
//
// A span is arithmetic between two edges, done on read, the way `SittingList` stores nothing new and
// joins the logs PM already keeps. What's on disk is only ever "attention arrived" and "attention
// left", each with the moment it happened.

/// One edge of a span, as the log records it.
public struct AttentionEvent: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// Attention arrived at a project. Implicitly ends whatever it was on before.
        case began
        /// Attention left it. Always back-dated to the last sign of life (D3), never stamped at the
        /// moment the pause was noticed.
        case ended
        /// An answer about `from`..`to`: it was this project's, or (no project) it wasn't work.
        /// Overrides whatever the edges say about that range. See docs/away-time.md.
        case counted
        /// Takes back the `counted` named by `ref` — what undo appends, since the log is never rewritten.
        case withdrawn
    }

    public var id: String
    /// When it happened, ISO 8601 in UTC. For `counted`, when the answer was given — which is what
    /// decides between two answers about the same range — not the range it's about.
    public var at: String
    public var event: Kind
    /// The project's folder name — what a report groups and prints by. Nil only on a `counted` that
    /// says "not work", and on a `withdrawn`.
    public var project: String?
    /// Its `<basePath>:<folder>` key, the spelling `focused.json` uses. Kept beside the folder name so
    /// two projects of the same name in different scopes are two projects here too.
    public var key: String?
    /// `began`: the focused task when it did, as colour. Never totalled — see D1.
    public var task: String?
    /// Why the edge happened. `began`: `switched` (the default, not written), `resumed` after a pause.
    /// `ended`: `switched`, `paused`, `slept`, `locked`, `elsewhere`, `quit`.
    public var why: String?
    /// Which surface did it — "app", "cli", "raycast", a model.
    public var source: String?
    /// `counted`: the range the answer covers, ISO 8601 in UTC, end exclusive.
    public var from: String?
    public var to: String?
    /// `withdrawn`: the `id` of the `counted` it takes back.
    public var ref: String?

    public init(id: String = AttentionLog.newID(), at: String, event: Kind, project: String?,
                key: String?, task: String? = nil, why: String? = nil, source: String? = nil,
                from: String? = nil, to: String? = nil, ref: String? = nil) {
        self.id = id
        self.at = at
        self.event = event
        self.project = project
        self.key = key
        self.task = task
        self.why = why
        self.source = source
        self.from = from
        self.to = to
        self.ref = ref
    }
}

/// A stretch nobody touched the machine, between a pause and the next time attention landed
/// anywhere — the question docs/away-time.md asks. Derived on read, never stored.
public struct AttentionAway: Codable, Equatable, Sendable {
    /// The project the pause interrupted: what "Count for …" offers first.
    public var project: String
    public var key: String
    /// ISO 8601 in UTC, both. `from` is the last input before the pause, `to` the first `began` after.
    public var from: String
    public var to: String
    public var seconds: Double
    /// What ended the span before it: `paused`, `slept` or `locked`.
    public var why: String
    /// What else was going on while nobody was at the keys, busiest first. Empty when nothing was.
    public var evidence: [AwayEvidence]
    /// The project the evidence says the time was, when it says so clearly enough (`agentCoverage`).
    /// What "Count for …" offers first, ahead of `project`.
    public var suggested: String?

    public init(project: String, key: String, from: Date, to: Date, why: String,
                evidence: [AwayEvidence] = [], suggested: String? = nil) {
        self.project = project
        self.key = key
        self.from = DoneLog.timestamp(from)
        self.to = DoneLog.timestamp(to)
        self.seconds = max(0, to.timeIntervalSince(from))
        self.why = why
        self.evidence = evidence
        self.suggested = suggested
    }

    public var fromDate: Date? { DoneLog.date(from) }
    public var toDate: Date? { DoneLog.date(to) }
}

/// Something that went on during an away: an agent busy in a folder (`AgentActivity`), or a calendar
/// event a project's `pm-events` claims (`AwayCalendar`).
public struct AwayEvidence: Codable, Equatable, Sendable {
    /// `agent` or `calendar`.
    public var kind: String
    /// `agent`: where it ran, with the home folder as `~`.
    public var folder: String?
    /// `calendar`: the event's title.
    public var title: String?
    /// The project or area it belongs to — the folder's (`AgentFolders`), or nil when none claims it;
    /// always the event's.
    public var project: String?
    /// How many minutes of the away it covered.
    public var minutes: Int

    /// An agent busy in `folder`.
    public init(folder: String, project: String?, minutes: Int) {
        self.kind = "agent"
        self.folder = folder
        self.project = project
        self.minutes = minutes
    }

    /// A calendar event of `project`'s.
    public init(event title: String, project: String, minutes: Int) {
        self.kind = "calendar"
        self.title = title
        self.project = project
        self.minutes = minutes
    }

    public var isAgent: Bool { kind == "agent" }
    public var isCalendar: Bool { kind == "calendar" }
}

/// A stretch of attention on one project, as a read works it out.
public struct AttentionSpan: Codable, Equatable, Sendable {
    /// Where the span's end came from.
    public enum Basis: String, Codable, Sendable {
        /// An `ended` is on record. The span is what it says.
        case measured
        /// No `ended`. Closed by the evidence in the other logs, or by the cap — `endOfUnclosed`. Also
        /// an away an agent's work settled without asking (`AwayCandidate.automatic`).
        case inferred
        /// Neither edge was seen: you said this range was this project's (docs/away-time.md).
        case counted
    }

    public var project: String
    public var key: String
    public var task: String?
    /// ISO 8601 in UTC, both.
    public var start: String
    public var end: String
    public var basis: Basis
    /// How long it ran, in seconds. Written into the report rather than recomputed by every reader,
    /// because the midnight split (D4) means `end - start` is not always the answer.
    public var seconds: Double

    public init(project: String, key: String, task: String?, start: Date, end: Date, basis: Basis) {
        self.project = project
        self.key = key
        self.task = task
        self.start = DoneLog.timestamp(start)
        self.end = DoneLog.timestamp(end)
        self.basis = basis
        self.seconds = max(0, end.timeIntervalSince(start))
    }

    public var startDate: Date? { DoneLog.date(start) }
    public var endDate: Date? { DoneLog.date(end) }
}

public enum AttentionLog {
    /// How long with no input before Folio writes a pause, back-dated to the last sign of life (D3).
    /// Whether that quiet counts is decided on read, not here: back on the same project within
    /// `longestQuiet`, it was focus all along (docs/away-time.md).
    ///
    /// Hardcoded, with the same note `sessionIdleWindow` carries: the obvious thing to lift into
    /// Settings when it earns a control.
    public static let attentionPause: TimeInterval = 10 * 60

    /// What an unwitnessed span is worth. A `began` with no `ended` and nothing in any other log to
    /// show for it gets an hour of the benefit of the doubt and no more.
    public static let attentionCap: TimeInterval = 60 * 60

    /// The longest gap that's still a question. Past it, a gap is a night or a day off, and asking
    /// whether it was work would be noise (docs/away-time.md). The shortest is `attentionPause`, for a
    /// lock or a lid as much as for a pause: under it is a break, and it isn't asked about either.
    public static let longestAway: TimeInterval = 4 * 60 * 60

    /// The longest return that doesn't break a gap in two. Something that touches the machine once —
    /// a keep-awake jiggle, a nudged mouse — resumes a span for a moment, and ten minutes later the
    /// pause is back-dated to that one touch. The log from 2026-09-22 has five of these in a row, one
    /// every fifteen minutes: one eighty-minute absence, which must neither pass for five short quiet
    /// stretches (`longestQuiet`) nor be asked about five times.
    ///
    /// Short, because a real return can be short — typing a prompt, scrolling an agent's output. It
    /// can be, because Folio stamps a resumption within seconds of the first input (`AttentionKeeper`).
    public static let awayBlip: TimeInterval = 30

    /// The longest quiet stretch that's still focus (docs/away-time.md): no input, but nothing that
    /// says you left — no lock, no lid, no sleep, no app you've said isn't work — and you came back to
    /// the same project. Reading an agent's work, thinking about it. The display going dark on its own
    /// timer doesn't count as leaving.
    ///
    /// Past it, the whole stretch is an away, to be counted or not; an unlocked lunch and a long
    /// agent run look the same from here, and only you know which it was.
    public static let longestQuiet: TimeInterval = 15 * 60

    /// The share of an away's minutes an agent has to have been busy in before its folder's project is
    /// suggested for it, or counted without asking. Under it, the agent most likely finished just after
    /// you left — the October 2026 log has 40 aways where it was busy for under a fifth of the time.
    public static let agentCoverage: Double = 0.2

    /// The longest return between two aways with the same evidence that still makes them one. A minute
    /// back at the Mac to answer an agent, then gone again, is one stretch of the agent's work, not two
    /// questions about it.
    public static let awayJoin: TimeInterval = 5 * 60

    /// Beside the journal in the config dir, not in a project folder — see the note at the top.
    public static var logPath: String {
        (getConfigDir() as NSString).appendingPathComponent("attention.ndjson")
    }

    public static func newID() -> String { UUID().uuidString.lowercased() }

    // MARK: Writing

    /// Append events, under the `flock` discipline the other two logs use: Folio's timekeeper and a
    /// `pm` call can write at the same moment, and two appends interleaving mid-line would corrupt both.
    ///
    /// Never throws. Failing to record where the time went must not fail the thing that moved it — the
    /// same rule the journal keeps, for the same reason: a full disk is a reason to lose the record,
    /// not the work. A dropped `ended` costs an inferred span rather than a wrong one.
    public static func append(_ events: [AttentionEvent]) {
        guard !events.isEmpty else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var lines = ""
        for event in events {
            guard let data = try? encoder.encode(event) else { continue }
            lines += String(decoding: data, as: UTF8.self) + "\n"
        }
        guard !lines.isEmpty else { return }
        try? FileManager.default.createDirectory(atPath: getConfigDir(), withIntermediateDirectories: true)
        let fd = open(logPath, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard fd >= 0 else { return }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { return }
        defer { flock(fd, LOCK_UN) }
        let bytes = Array(lines.utf8)
        _ = write(fd, bytes, bytes.count)
    }

    /// Record that attention arrived at a project. What `project.focus` and Folio's timekeeper both call.
    public static func began(project: String, key: String, task: String? = nil, why: String? = nil,
                             source: String? = nil, at: Date = Date()) {
        append([AttentionEvent(at: DoneLog.timestamp(at), event: .began, project: project, key: key,
                               task: task, why: why, source: source)])
    }

    /// Record that attention left it, at the moment it actually left (D3) rather than now.
    public static func ended(project: String, key: String, why: String? = nil, source: String? = nil,
                             at: Date = Date()) {
        append([AttentionEvent(at: DoneLog.timestamp(at), event: .ended, project: project, key: key,
                               why: why, source: source)])
    }

    /// Record an answer about `from`..`to`: it was `project`'s, or, with no project, it wasn't work.
    /// Returns the event so undo can name it in a `withdraw`.
    @discardableResult
    public static func counted(from: Date, to: Date, project: String? = nil, key: String? = nil,
                               source: String? = nil, at: Date = Date()) -> AttentionEvent {
        let event = AttentionEvent(at: DoneLog.timestamp(at), event: .counted, project: project,
                                   key: key, source: source, from: DoneLog.timestamp(from),
                                   to: DoneLog.timestamp(to))
        append([event])
        return event
    }

    /// Take back a `counted`, by its id. The range reads as if the answer had never been given.
    public static func withdraw(_ id: String, source: String? = nil, at: Date = Date()) {
        append([AttentionEvent(at: DoneLog.timestamp(at), event: .withdrawn, project: nil, key: nil,
                               source: source, ref: id)])
    }

    // MARK: Reading

    /// The last edge written, without reading the whole log.
    ///
    /// What Folio's timekeeper checks before writing a `began` of its own: a focus that came through
    /// `project.focus` has already recorded one, and two in a row would put a stray few-second span
    /// against the project. Reads the file's tail, so it costs the same on a log of any age.
    public static func lastEvent() -> AttentionEvent? {
        guard let handle = FileHandle(forReadingAtPath: logPath) else { return nil }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd() else { return nil }
        let window: UInt64 = 8 * 1024
        try? handle.seek(toOffset: end > window ? end - window : 0)
        guard let data = try? handle.readToEnd(),
              let last = String(decoding: data, as: UTF8.self)
                  .split(separator: "\n", omittingEmptySubsequences: true).last
        else { return nil }
        return try? JSONDecoder().decode(AttentionEvent.self, from: Data(last.utf8))
    }

    /// The events on or after `cutoff`, read backwards from the end of the file until the lines are
    /// older than that — so what it costs follows the period asked about, not the age of a log that's
    /// never pruned. What the menu bar reads every time it opens.
    ///
    /// The log is appended in the order things were noticed, not quite the order they happened: a pause
    /// is back-dated to the last input by up to a check's length. Stopping at the first line older than
    /// `cutoff` is safe as long as the caller's cutoff has more slack than that, which a day boundary
    /// minus a day does.
    public static func events(since cutoff: Date, chunk: Int = 64 * 1024) -> [AttentionEvent] {
        guard let handle = FileHandle(forReadingAtPath: logPath) else { return [] }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return [] }
        let decoder = JSONDecoder()
        var offset = size
        var tail = Data()
        var reachedCutoff = false
        while offset > 0, !reachedCutoff {
            let start = offset > UInt64(chunk) ? offset - UInt64(chunk) : 0
            try? handle.seek(toOffset: start)
            tail = ((try? handle.read(upToCount: Int(offset - start))) ?? Data()) + tail
            offset = start
            // The first line in what's been read may be cut off by the chunk; the one after the first
            // newline is whole, and if it's already older than the cutoff there's no need to go on.
            guard offset > 0, let newline = tail.firstIndex(of: 0x0A) else { continue }
            let rest = tail[tail.index(after: newline)...]
            if let end = rest.firstIndex(of: 0x0A),
               let first = try? decoder.decode(AttentionEvent.self, from: Data(rest[..<end])),
               let at = DoneLog.date(first.at), at < cutoff {
                reachedCutoff = true
            }
        }
        var lines = tail.split(separator: 0x0A, omittingEmptySubsequences: true)
        // Stopped partway into the file: the first line is a fragment of one before it.
        if offset > 0, !lines.isEmpty { lines.removeFirst() }
        return lines
            .compactMap { try? decoder.decode(AttentionEvent.self, from: Data($0)) }
            .filter { DoneLog.date($0.at).map { $0 >= cutoff } ?? false }
    }

    /// Every event in the log, oldest first.
    ///
    /// **Parsed once per version of the file.** The log is never pruned (about 4,000 lines and 1 MB by
    /// November 2026), and Folio's Day and Time cards each asked for all of it every 20 seconds —
    /// decoding every line with `JSONDecoder` each time. Profiled 2026-11-29: that decode was a large
    /// part of five card queues pinned at 100% while Folio sat idle in the background. The file only
    /// changes by being appended to or replaced, so its inode, size and modification time say whether
    /// the last parse still holds; a `stat` is all a repeat costs.
    public static func events() -> [AttentionEvent] {
        let path = logPath
        var info = stat()
        guard stat(path, &info) == 0 else { return [] }
        let version = ParsedLog.Version(path: path, inode: UInt64(info.st_ino), size: Int64(info.st_size),
                                        modified: info.st_mtimespec.tv_sec, nanos: info.st_mtimespec.tv_nsec)
        if let kept = ParsedLog.lookup(version) { return kept }
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        let events = text.split(separator: "\n")
            .compactMap { try? decoder.decode(AttentionEvent.self, from: Data($0.utf8)) }
        ParsedLog.keep(events, for: version)
        return events
    }

    /// The last full parse of the log, and the version of the file it was made from.
    enum ParsedLog {
        struct Version: Equatable {
            let path: String
            let inode: UInt64
            let size: Int64
            let modified: Int
            let nanos: Int
        }

        private static let lock = NSLock()
        private static var kept: (version: Version, events: [AttentionEvent])?

        static func lookup(_ version: Version) -> [AttentionEvent]? {
            lock.lock(); defer { lock.unlock() }
            guard let kept, kept.version == version else { return nil }
            return kept.events
        }

        static func keep(_ events: [AttentionEvent], for version: Version) {
            lock.lock(); defer { lock.unlock() }
            kept = (version, events)
        }
    }

    // MARK: The derivation
    //
    // Pure, and the whole of what's worth testing: everything above it is file handling and everything
    // below it is presentation.

    /// One edge, parsed and in order.
    struct Edge {
        let at: Date
        let event: AttentionEvent
    }

    /// The spans the log describes, oldest first.
    ///
    /// `evidence` is the moments the other three logs tie to each project, by folder name — what
    /// `SessionTimes.evidence` already gathers. It closes the spans no `ended` closed (D4).
    ///
    /// `now` bounds the span still running. A report for a past day passes the end of that day, so
    /// yesterday's last span doesn't grow every time it's read.
    ///
    /// `only` keeps the spans of those project folders and drops the rest — *after* the whole log has
    /// been read, never before: another project's `began` is what ends this one's span, and a
    /// `counted` for another project is what takes time away from it.
    ///
    /// `agent` is what agents were busy with, resolved to projects (`AgentActivity`). An away whose
    /// evidence all points back at the project it interrupted is counted to it without asking, as
    /// `inferred` — estimated, like any span worked out rather than recorded.
    public static func spans(from events: [AttentionEvent], evidence: [String: [Date]] = [:],
                             agent: [AgentMoment] = [], calendar: [ProjectEvent] = [],
                             now: Date = Date(), only: Set<String>? = nil) -> [AttentionSpan] {
        let edges = events
            .compactMap { event in DoneLog.date(event.at).map { Edge(at: $0, event: event) } }
            .sorted { $0.at < $1.at }
        var out: [Piece] = []
        // The span still open, if any: where it began, and on what.
        var open: (start: Date, project: String, key: String, task: String?)?

        func closeSpan(_ span: (start: Date, project: String, key: String, task: String?),
                       by edge: Edge?) {
            // Never past the next edge: that's where attention demonstrably went somewhere else.
            let limit = min(edge?.at ?? now, now)
            guard limit > span.start else { open = nil; return }
            let end: Date
            let basis: AttentionSpan.Basis
            if let edge, edge.event.event == .ended, edge.event.key == span.key {
                end = limit
                basis = .measured
            } else {
                end = endOfUnclosed(span.start, limit: limit, evidence: evidence[span.project] ?? [])
                basis = .inferred
            }
            guard end > span.start else { open = nil; return }
            out.append(Piece(AttentionSpan(project: span.project, key: span.key, task: span.task,
                                           start: span.start, end: end, basis: basis)))
            open = nil
        }

        for edge in edges {
            switch edge.event.event {
            case .began:
                guard let project = edge.event.project, let key = edge.event.key else { continue }
                // A `began` implicitly ends whatever attention was on: one project at a time.
                if let span = open { closeSpan(span, by: edge) }
                open = (edge.at, project, key, edge.event.task)
            case .ended:
                guard let span = open else { continue }
                // An `ended` for a project that isn't the open one is a stale edge — Folio closing a
                // span a later `began` from another surface already superseded. It still bounds this
                // one, but it doesn't measure it.
                closeSpan(span, by: edge)
            case .counted, .withdrawn:
                // Answers, not movements of attention: they neither open nor close a span, and are
                // laid over the finished spans below.
                continue
            }
        }
        if let span = open { closeSpan(span, by: nil) }
        // Quiet first, answers over it: an answer about a range beats what the log implies about it.
        let quiet = resolvingGaps(out, gaps: gaps(edges), now: now)
        let estimated = fillingAutomatic(quiet, candidates: awayCandidates(edges, agent: agent, calendar: calendar),
                                         now: now)
        let counted = applyingCounts(to: estimated, from: edges, now: now)
        guard let only else { return counted.map(\.span) }
        return counted.map(\.span).filter { only.contains($0.project) }
    }

    /// A span with its edges parsed once. Cutting and sorting work on these: parsing `start` and `end`
    /// again at every comparison made a read cost gaps × spans parses, a minute on a few months' log.
    ///
    /// The dates are always the span's own strings read back, never the `Date`s it was built from,
    /// so every cut and comparison sees exactly what it would by parsing the span.
    struct Piece {
        let span: AttentionSpan
        let start: Date?
        let end: Date?

        init(_ span: AttentionSpan) {
            self.span = span
            start = span.startDate
            end = span.endDate
        }

        var sortKey: Date { start ?? .distantPast }
    }

    /// `pieces` with `from`..`to` taken out of each, in place and in order. Only the pieces that
    /// overlap it are touched.
    static func remove(_ from: Date, _ to: Date, from pieces: inout [Piece]) {
        guard let first = pieces.firstIndex(where: { overlaps($0, from, to) }) else { return }
        var out = Array(pieces[..<first])
        out.reserveCapacity(pieces.count + 1)
        for piece in pieces[first...] {
            if overlaps(piece, from, to) {
                out.append(contentsOf: removing(from, to, from: piece.span).map(Piece.init))
            } else {
                out.append(piece)
            }
        }
        pieces = out
    }

    /// Whether `removing` would cut `piece`.
    private static func overlaps(_ piece: Piece, _ from: Date, _ to: Date) -> Bool {
        guard let start = piece.start, let end = piece.end else { return false }
        return from < end && to > start
    }

    /// The spans with every standing `counted` laid over them (docs/away-time.md).
    ///
    /// Applied in the order the answers were *given*, so a later answer about a range beats an earlier
    /// one — including an earlier `counted` span, which the later one cuts like any other. A `counted`
    /// that a `withdrawn` names is skipped entirely, which puts back exactly what it covered.
    static func applyingCounts(to spans: [Piece], from edges: [Edge], now: Date) -> [Piece] {
        let withdrawn = Set(edges.compactMap { $0.event.event == .withdrawn ? $0.event.ref : nil })
        var spans = spans
        for edge in edges where edge.event.event == .counted && !withdrawn.contains(edge.event.id) {
            // Nothing is known past `now`, so no answer can claim it.
            guard let from = edge.event.from.flatMap(DoneLog.date),
                  let to = edge.event.to.flatMap(DoneLog.date).map({ min($0, now) }),
                  to > from else { continue }
            remove(from, to, from: &spans)
            if let project = edge.event.project, let key = edge.event.key {
                spans.append(Piece(AttentionSpan(project: project, key: key, task: nil,
                                                 start: from, end: to, basis: .counted)))
            }
        }
        return spans.sorted { $0.sortKey < $1.sortKey }
    }

    // MARK: Gaps

    /// A stretch with nobody at the keys: from a pause, a lock or a sleep to the next `began` on any
    /// project, with touch-short returns inside it joined up (`awayBlip`). What both quiet focus and
    /// aways are cut from (docs/away-time.md).
    struct Gap {
        var from: Date
        var to: Date
        /// The project it interrupted.
        var project: String
        var key: String
        /// What opened it: `paused`, `slept`, `locked`.
        var why: String
        /// A lock, a lid or a sleep anywhere in it: you left the machine.
        var left: Bool
        /// An app you've said isn't work came to the front during it.
        var elsewhere: Bool
        /// Where attention landed when it ended.
        var returnKey: String?

        var seconds: TimeInterval { to.timeIntervalSince(from) }

        /// Still focus: nothing says you left, you came back to the same project, and not after so
        /// long that it could as easily have been lunch (`longestQuiet`).
        var isQuiet: Bool { !left && !elsewhere && returnKey == key && seconds <= longestQuiet }
    }

    /// The reasons an `ended` gives that mean you left the machine rather than stopped touching it.
    /// `slept` in logs written before 2026-09-23 also covers the display sleeping on its own timer;
    /// those gaps are read as leaving, which is the direction that never overcounts.
    static let leaves: Set<String> = ["slept", "locked"]

    /// Every gap in the log, oldest first, of any length. Nothing is filtered here: a short gap can be
    /// part of a long one once blips are joined, and what each reader wants of them differs.
    static func gaps(_ edges: [Edge]) -> [Gap] {
        var gaps: [Gap] = []
        // The gap still waiting for attention to land somewhere again.
        var pending: Gap?
        for edge in edges {
            let event = edge.event
            switch event.event {
            case .ended:
                if var gap = pending {
                    // Already quiet: a later `ended` doesn't move when the hands left, but it says what
                    // happened while they were gone.
                    if leaves.contains(event.why ?? "") { gap.left = true }
                    if event.why == "elsewhere" { gap.elsewhere = true }
                    pending = gap
                    continue
                }
                guard let why = event.why, why == "paused" || leaves.contains(why),
                      let project = event.project, let key = event.key else { continue }
                pending = Gap(from: edge.at, to: edge.at, project: project, key: key, why: why,
                              left: leaves.contains(why), elsewhere: false, returnKey: nil)
            case .began:
                guard var gap = pending else { continue }
                pending = nil
                gap.to = edge.at
                gap.returnKey = event.key
                if var last = gaps.last, gap.from.timeIntervalSince(last.to) < awayBlip {
                    // The first part says what was interrupted and why; what any part saw holds for
                    // the whole, and the last part says where attention landed.
                    last.to = gap.to
                    last.left = last.left || gap.left
                    last.elsewhere = last.elsewhere || gap.elsewhere
                    last.returnKey = gap.returnKey
                    gaps[gaps.count - 1] = last
                } else {
                    gaps.append(gap)
                }
            case .counted, .withdrawn:
                continue
            }
        }
        return gaps
    }

    /// The spans with every gap made whole. A quiet gap is given back to the project it interrupted,
    /// joined to the spans either side of it — measured, not counted: nobody answered anything, and
    /// the log says exactly where the quiet began and ended. Any other gap is emptied of the
    /// touch-short spans its joining swallowed: it's one away, not an away with seconds of work in it.
    static func resolvingGaps(_ spans: [Piece], gaps: [Gap], now: Date) -> [Piece] {
        var spans = spans
        for gap in gaps {
            let to = min(gap.to, now)
            guard to > gap.from else { continue }
            remove(gap.from, to, from: &spans)
            if gap.isQuiet {
                spans.append(Piece(AttentionSpan(project: gap.project, key: gap.key, task: nil,
                                                 start: gap.from, end: to, basis: .measured)))
            }
        }
        return coalescing(spans)
    }

    /// Adjacent spans of one project on one basis, as one span. Keeps the first one's task.
    static func coalescing(_ spans: [Piece]) -> [Piece] {
        var out: [Piece] = []
        for piece in spans.sorted(by: { $0.sortKey < $1.sortKey }) {
            let span = piece.span
            if let last = out.last?.span, last.key == span.key, last.basis == span.basis,
               last.end == span.start, let start = out.last?.start, let end = piece.end {
                out[out.count - 1] = Piece(AttentionSpan(project: last.project, key: last.key,
                                                         task: last.task ?? span.task, start: start,
                                                         end: end, basis: last.basis))
            } else {
                out.append(piece)
            }
        }
        return out
    }

    // MARK: Aways

    /// The gaps still worth asking about, oldest first (docs/away-time.md). Every gap is one, except:
    ///
    /// - quiet — it's focus already, and there's nothing to ask (`Gap.isQuiet`);
    /// - one with an app you've said isn't work in it — you answered by opening it;
    /// - under `attentionPause` or over `longestAway` — a break, or a night;
    /// - one a standing `counted` overlaps, whatever it said — "not work" is an answer too.
    ///
    /// A gap still going isn't one yet: nobody's back to be asked.
    ///
    /// `range`, when given, keeps the aways that *began* in it, as a span belongs to the day it began.
    ///
    /// `agent`, resolved to projects, is laid over each one as evidence (`AwayCandidate`). An away the
    /// evidence settles on its own is counted by `spans` and not asked about here.
    public static func aways(from events: [AttentionEvent], in range: DoneRange? = nil,
                             agent: [AgentMoment] = [], calendar: [ProjectEvent] = []) -> [AttentionAway] {
        let edges = events
            .compactMap { event in DoneLog.date(event.at).map { Edge(at: $0, event: event) } }
            .sorted { $0.at < $1.at }
        let withdrawn = Set(edges.compactMap { $0.event.event == .withdrawn ? $0.event.ref : nil })
        let answers: [(from: Date, to: Date)] = edges.compactMap { edge in
            guard edge.event.event == .counted, !withdrawn.contains(edge.event.id),
                  let from = edge.event.from.flatMap(DoneLog.date),
                  let to = edge.event.to.flatMap(DoneLog.date) else { return nil }
            return (from, to)
        }

        return awayCandidates(edges, agent: agent, calendar: calendar).compactMap { away in
            guard !away.automatic, away.isAsked else { return nil }
            if let range, !(away.from >= range.start && away.from < range.end) { return nil }
            guard !answers.contains(where: { $0.from < away.to && $0.to > away.from }) else { return nil }
            return AttentionAway(project: away.project, key: away.key, from: away.from, to: away.to,
                                 why: away.why, evidence: away.evidence, suggested: away.suggested)
        }
    }

    /// A gap that isn't focus, with what the agents were doing during it. What both an away and an
    /// automatic count are made from.
    struct AwayCandidate {
        var from: Date
        var to: Date
        var project: String
        var key: String
        var why: String
        var evidence: [AwayEvidence]
        var suggested: String?
        /// What the agent evidence alone would suggest. Only that is ever counted without asking.
        var agentSuggested: String?

        var seconds: TimeInterval { to.timeIntervalSince(from) }
        /// Long enough to be more than a break and short enough not to be a night.
        var isAsked: Bool { seconds >= attentionPause && seconds <= longestAway }
        /// Settled without asking: an agent's evidence names the project you left, and nothing else of
        /// note — another folder, or a meeting of another project's — says otherwise.
        var automatic: Bool {
            guard isAsked, agentSuggested == project, suggested == project else { return false }
            let needed = AttentionLog.minutesNeeded(for: seconds)
            return !evidence.contains { $0.project != project && $0.minutes >= needed }
        }
        /// Two aways a short return apart are one when their evidence says the same thing.
        func sharesEvidence(with other: AwayCandidate) -> Bool {
            guard !evidence.isEmpty, !other.evidence.isEmpty else { return false }
            if let suggested, let theirs = other.suggested { return suggested == theirs }
            return Set(evidence.compactMap(\.folder)) == Set(other.evidence.compactMap(\.folder))
        }
    }

    /// Every gap that isn't quiet focus and had no not-work app in it, oldest first, with its evidence,
    /// and with neighbours a short return apart joined when their evidence agrees (`awayJoin`). Not yet
    /// filtered by length: two short gaps can join into one long enough to ask about.
    static func awayCandidates(_ edges: [Edge], agent: [AgentMoment],
                               calendar: [ProjectEvent] = []) -> [AwayCandidate] {
        // Sorted by minute, so each gap finds its own minutes by a binary search rather than a pass over
        // every one. The log's gaps go back to its first line and the moments cover the range asked
        // about, so a pass per gap was gaps × moments — most of the cost of an idle Day card (2026-11-29).
        let agent = zip(agent, agent.dropFirst()).allSatisfy({ $0.minute <= $1.minute })
            ? agent : agent.enumerated().sorted {
                $0.element.minute != $1.element.minute ? $0.element.minute < $1.element.minute : $0.offset < $1.offset
            }.map(\.element)
        var out: [AwayCandidate] = []
        for gap in gaps(edges) where !gap.isQuiet && !gap.elsewhere {
            let next = candidate(from: gap.from, to: gap.to, project: gap.project, key: gap.key,
                                 why: gap.why, agent: agent, calendar: calendar)
            if let last = out.last, next.from.timeIntervalSince(last.to) <= awayJoin,
               last.sharesEvidence(with: next) {
                // Weighed again over the whole stretch, the return included: the agent didn't stop for it.
                out[out.count - 1] = candidate(from: last.from, to: next.to, project: last.project,
                                               key: last.key, why: last.why, agent: agent,
                                               calendar: calendar)
            } else {
                out.append(next)
            }
        }
        return out
    }

    static func candidate(from: Date, to: Date, project: String, key: String, why: String,
                          agent: [AgentMoment], calendar: [ProjectEvent] = []) -> AwayCandidate {
        // A busy minute counts when any of it falls inside the stretch.
        var minutes: [String: (project: String?, count: Int)] = [:]
        // Per project too, as a set: a minute busy in two of one project's folders is one minute of it.
        var byProject: [String: Set<Date>] = [:]
        for moment in agentMoments(sorted: agent, from: from, to: to) {
            minutes[moment.folder, default: (moment.project, 0)].count += 1
            if let project = moment.project { byProject[project, default: []].insert(moment.minute) }
        }
        let agentEvidence = minutes
            .map { AwayEvidence(folder: abbreviatingHome(in: $0.key), project: $0.value.project,
                                minutes: $0.value.count) }
            .sorted { $0.minutes != $1.minutes ? $0.minutes > $1.minutes : ($0.folder ?? "") < ($1.folder ?? "") }
        // A timed event, for as many whole minutes as it overlaps the stretch. All-day events say
        // nothing about an afternoon.
        let meetings = calendar.compactMap { event -> AwayEvidence? in
            guard !event.isAllDay else { return nil }
            let overlap = min(event.end, to).timeIntervalSince(max(event.start, from))
            guard overlap >= 60 else { return nil }
            return AwayEvidence(event: event.title, project: event.projectFolder, minutes: Int(overlap / 60))
        }.sorted { $0.minutes > $1.minutes }
        let needed = minutesNeeded(for: to.timeIntervalSince(from))
        let agentSuggested = byProject
            .filter { $0.value.count >= needed }
            .max { $0.value.count != $1.value.count ? $0.value.count < $1.value.count : $0.key > $1.key }?
            .key
        // A meeting is where you were; an agent is what ran while you were there. When both say
        // something, the meeting is the suggestion.
        let meeting = meetings.first { $0.minutes >= needed }?.project
        return AwayCandidate(from: from, to: to, project: project, key: key, why: why,
                             evidence: meetings + agentEvidence, suggested: meeting ?? agentSuggested,
                             agentSuggested: agentSuggested)
    }

    /// The moments of `agent`, sorted by minute, any of whose minute falls inside `from`..<`to`.
    static func agentMoments(sorted agent: [AgentMoment], from: Date, to: Date) -> ArraySlice<AgentMoment> {
        let earliest = from.addingTimeInterval(-60)
        // The first moment whose minute ends after `from`: minute + 60 > from, so minute > from - 60.
        var lo = agent.startIndex, hi = agent.endIndex
        while lo < hi {
            let mid = (lo + hi) / 2
            if agent[mid].minute > earliest { hi = mid } else { lo = mid + 1 }
        }
        var end = lo
        while end < agent.endIndex, agent[end].minute < to { end += 1 }
        return agent[lo..<end]
    }

    /// Busy minutes an agent needs in a stretch this long to say whose it was (`agentCoverage`).
    static func minutesNeeded(for seconds: TimeInterval) -> Int {
        max(1, Int((seconds / 60 * agentCoverage).rounded(.up)))
    }

    /// The spans with each automatic away filled by an estimated span on the project it interrupted.
    /// Before the answers, so anything you said about the same time still wins.
    static func fillingAutomatic(_ spans: [Piece], candidates: [AwayCandidate],
                                 now: Date) -> [Piece] {
        var spans = spans
        for away in candidates where away.automatic {
            let to = min(away.to, now)
            guard to > away.from else { continue }
            remove(away.from, to, from: &spans)
            spans.append(Piece(AttentionSpan(project: away.project, key: away.key, task: nil,
                                             start: away.from, end: to, basis: .inferred)))
        }
        return coalescing(spans)
    }

    static func abbreviatingHome(in path: String) -> String {
        let home = NSHomeDirectory()
        guard path == home || path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }

    /// What's left of `span` once `from`..`to` is taken out of it: itself, one piece or two.
    static func removing(_ from: Date, _ to: Date, from span: AttentionSpan) -> [AttentionSpan] {
        guard let start = span.startDate, let end = span.endDate, from < end, to > start else {
            return [span]
        }
        var pieces: [AttentionSpan] = []
        if start < from {
            pieces.append(AttentionSpan(project: span.project, key: span.key, task: span.task,
                                        start: start, end: from, basis: span.basis))
        }
        if to < end {
            pieces.append(AttentionSpan(project: span.project, key: span.key, task: span.task,
                                        start: to, end: end, basis: span.basis))
        }
        return pieces
    }

    /// Where an unclosed span ends (D4).
    ///
    /// **Proof beats the cap.** A write at 11:40 says you were still on it at 11:40, so a long stretch
    /// of evidence is credited in full. It is only the case with *nothing* on record that the cap
    /// decides, and there it is the whole of what's known: an hour of the benefit of the doubt.
    static func endOfUnclosed(_ start: Date, limit: Date, evidence: [Date]) -> Date {
        let inside = evidence.filter { $0 > start && $0 <= limit }
        if let latest = inside.max() { return latest }
        return min(limit, start.addingTimeInterval(attentionCap))
    }

    /// The spans that fall in `range`, each cut back to it.
    ///
    /// A span is clipped rather than dropped: a stretch of work that began at 23:50 on Monday is ten
    /// minutes of Monday, and a report for Tuesday shouldn't be given them. (`splittingAtMidnight` has
    /// usually done this already; a range of several days is where the clip earns its place.)
    public static func clipped(_ spans: [AttentionSpan], to range: DoneRange) -> [AttentionSpan] {
        spans.compactMap { span in
            guard let start = span.startDate, let end = span.endDate else { return nil }
            let from = max(start, range.start)
            let to = min(end, range.end)
            guard to > from else { return nil }
            guard from != start || to != end else { return span }
            return AttentionSpan(project: span.project, key: span.key, task: span.task,
                                 start: from, end: to, basis: span.basis)
        }
    }

    /// The spans, cut at midnight so a day's total is a day's (D4). A span that runs from 23:40 to
    /// 00:30 is forty minutes of one day and thirty of the next, and neither day should be told the
    /// other's story.
    public static func splittingAtMidnight(_ spans: [AttentionSpan],
                                           calendar: Calendar = .current) -> [AttentionSpan] {
        var out: [AttentionSpan] = []
        for span in spans {
            guard var start = span.startDate, let end = span.endDate else { continue }
            while start < end {
                let midnight = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: start))
                let piece = min(midnight ?? end, end)
                out.append(AttentionSpan(project: span.project, key: span.key, task: span.task,
                                         start: start, end: piece, basis: span.basis))
                start = piece
            }
        }
        return out
    }
}
