import Foundation

// MARK: - A day across projects
//
// `task.done` answers "what got finished". This answers "what did I sit down to, and what came of it":
// every sitting dated in a span, across projects, in the order the day went, each with its prose and
// its tasks. It's the read behind the Day and Week views (docs/views.md D5, D8).
//
// Nothing new is stored. The order comes from the time each heading carries (D4), and the rest is joined
// from the two logs PM already keeps. The pick log says which sitting a task was picked up into, by
// name. The done log says only *when* a task was finished, so a completion is given to a sitting by
// time: the latest one in its project that had begun by then, that day. One that falls in no sitting
// (a tick from the menubar in a project you never sat down to) is listed on its own, as `elsewhere`.

/// One task as a sitting shows it.
public struct SittingTask: Codable, Equatable {
    public let text: String
    /// `open`, `done` or `dropped`, as the line reads now.
    public let state: String
    /// Indent within its tree, 0 for a top-level task.
    public let depth: Int
    /// Where the line is now, to act on it. Nil for a finished task whose line has since been deleted:
    /// tidying finished work away doesn't unfinish it.
    public let ref: TaskRefInput?
    /// For a picked-up task, the ISO date of the sitting it was written in.
    public let from: String?
    /// For a finished or dropped task, when that happened; for a picked-up one, when it was picked up.
    /// ISO 8601, UTC.
    public let at: String?
}

/// One sitting, with everything that happened in it.
public struct SittingEntry: Codable, Equatable {
    public let projectFolder: String
    public let projectName: String
    public let isArchived: Bool
    /// The project's `pm-color` and `pm-icon`, as its frontmatter writes them, for the chip a view draws
    /// beside every sitting. Nil when it has none.
    public var projectColor: String? = nil
    public var projectIcon: String? = nil
    /// The sitting as a `SessionRef` names it: its ISO date, which of that date's sittings (0 is the
    /// newest), and the digest of its label.
    public let session: String
    public let sessionOrdinal: Int
    public let sessionDigest: String
    /// When it began, as its heading says (`9:10 AM`). Nil for a sitting started before headings kept
    /// the time; a view draws those under one "Earlier" mark.
    public let startTime: String?
    /// The same moment as ISO 8601 in UTC, for sorting and arithmetic.
    public let startedAt: String?
    /// What someone named it, or empty.
    public let name: String
    /// The sitting's writing with its task lines taken out, whitespace-trimmed.
    public let prose: String
    /// Tasks written in it, in document order, whatever their state.
    public let written: [SittingTask]
    /// Whole trees picked up into it from older sittings.
    public let picked: [SittingTask]
    /// Tasks finished while it was going on, wherever they were written. A task written here and
    /// finished here is listed in both `written` and `finished`.
    public let finished: [SittingTask]
    /// Tasks dropped while it was going on, the same way.
    public let dropped: [SittingTask]
    /// The project's newest sitting, written into within the idle window: still going.
    public let isCurrent: Bool
    /// How long it ran, in seconds — the attention that was on this project while it was the current
    /// sitting (docs/time-tracking.md D6). Filled only when a read asked for it, and nil rather than
    /// zero when there's nothing on record: a sitting PM wasn't watching has no duration, which is a
    /// different thing from one that took no time.
    public var seconds: Double? = nil
    /// When it last showed signs of life, ISO 8601 in UTC: the latest of the end of the last attention
    /// span it owns and the last task finished, dropped or picked up in it. Derived on every read and
    /// never stored, like its duration (docs/sessions-and-time.md C2). Nil when nothing in it carries a
    /// time; a view then draws the start alone.
    public var endedAt: String? = nil
    /// True when it stands for an away that was counted as a sitting (docs/away-time.md): a standing
    /// `counted` answer for this project began in the minute its heading names. Nil otherwise, so a
    /// sitting written before this decodes as it always did.
    public var counted: Bool? = nil
    /// What kind of sitting it was, when it wasn't one you sat down to (docs/sessions-and-time.md A4,
    /// H2): a write with no attention behind it. Filled only when a read asks for time, on a day the
    /// attention log watched; nil for an ordinary sitting.
    public var kind: Kind? = nil

    public enum Kind: String, Codable, Sendable {
        /// Written into without the project ever having your attention: a quick capture.
        case capture
        /// Written into only by an agent (`mcp`), with no attention of yours behind it.
        case agent
    }
}

/// A span's sittings, newest day first and in time order within a day, and the completions that fell
/// in none of them.
public struct SittingList: Codable, Equatable {
    public var sittings: [SittingEntry]
    /// Completions and drops in the span that no sitting owns, in time order.
    public var elsewhere: [DoneItem]
    /// Attention spans that fell in no sitting, filled when a read asks for time (`withDurations`):
    /// focused time nothing was written in, which Day offers to make a session
    /// (docs/sessions-and-time.md E3). Nil when time wasn't asked for.
    public var unsessioned: [AttentionSpan]? = nil

    public init(sittings: [SittingEntry] = [], elsewhere: [DoneItem] = []) {
        self.sittings = sittings
        self.elsewhere = elsewhere
    }
}

/// One project's part of the answer, from one read of it.
///
/// Pure, so every rule about which sitting owns what is testable without a vault. `doneEvents` are the
/// standing ones (`DoneLog.standing`); `picks` are resolved against the same read as `notes`.
func sittings(projectFolder: String, isArchived: Bool = false, notes: ProjectNotes, todos: [Todo],
              picks: [PickLog.Resolved], doneEvents: [DoneEvent], in range: DoneRange,
              notesModified: Date? = nil, now: Date = Date(),
              calendar: Calendar = .current) -> SittingList {
    let projectName = projectTitle(fromFolderName: projectFolder)

    // Every dated sitting, not only those in range: a completion just after midnight can belong to the
    // evening before, and a completion's owner has to be found before it can be left out.
    struct Dated {
        let index: Int
        let iso: String
        let day: Date
        let start: Date?
    }
    let dated: [Dated] = notes.sessions.enumerated().compactMap { index, session in
        guard let iso = sessionISODate(heading: session.date),
              let day = try? DoneRange.localDay(iso, calendar: calendar) else { return nil }
        return Dated(index: index, iso: iso, day: day,
                     start: session.startTime.flatMap { clockTime($0, on: day, calendar: calendar) })
    }

    /// The sitting of `day` that had begun by `moment`: the latest timed one that started before it,
    /// else an untimed one (which began at some earlier point nobody wrote down). Sessions are newest
    /// first in the file, so the first untimed one of the day is the latest of them.
    func owner(on day: Date, at moment: Date) -> Dated? {
        let ofDay = dated.filter { $0.day == day }
        if let timed = ofDay.filter({ ($0.start ?? .distantFuture) <= moment })
            .max(by: { $0.start! < $1.start! }) {
            return timed
        }
        return ofDay.first { $0.start == nil }
    }

    // Completions and drops, oldest first, each given to a sitting or to nobody. In time order so that
    // "the sitting's last completion" (the midnight rule) is known by the time the next one is placed.
    var owned: [Int: [DoneEvent]] = [:]
    var lastSeen: [Int: Date] = [:]
    var elsewhere: [DoneItem] = []
    // From the day before the span, so an evening's last tick is known when the first minutes of the
    // span are placed; to an idle window past its end, for the evening at the end of the span.
    let earliest = calendar.date(byAdding: .day, value: -1, to: range.start) ?? range.start
    let latest = range.end.addingTimeInterval(sessionIdleWindow)
    let timed = doneEvents.compactMap { event in DoneLog.date(event.at).map { (event, $0) } }
        .filter { $0.1 >= earliest && $0.1 < latest }
        .sorted { $0.1 < $1.1 }
    for (event, moment) in timed {
        let day = calendar.startOfDay(for: moment)
        var home = owner(on: day, at: moment)
        // Past midnight: the evening's sitting still owns it if the last thing that happened in it was
        // within the idle window. The heading is dated the day before, and so is the work.
        if home == nil, let yesterday = calendar.date(byAdding: .day, value: -1, to: day),
           let evening = owner(on: yesterday, at: moment),
           let seen = [lastSeen[evening.index], evening.start].compactMap({ $0 }).max(),
           moment.timeIntervalSince(seen) <= sessionIdleWindow {
            home = evening
        }
        if let home {
            owned[home.index, default: []].append(event)
            lastSeen[home.index] = moment
        } else if range.contains(moment) {
            elsewhere.append(DoneItem(projectFolder: projectFolder, projectName: projectName,
                                      isArchived: isArchived, at: event.at, text: event.text,
                                      session: event.session, dropped: event.event == .dropped))
        }
    }

    func row(_ todo: Todo, from: String? = nil, at: String? = nil) -> SittingTask {
        SittingTask(text: todo.text, state: todo.state.name, depth: todo.depth,
                    ref: PickLog.task(todo, in: notes).map {
                        TaskRefInput(session: $0.session, sessionOrdinal: $0.ordinal, line: $0.line,
                                     digest: $0.digest)
                    },
                    from: from, at: at)
    }

    var out: [SittingEntry] = []
    for sitting in dated where range.contains(sitting.day) {
        let session = notes.sessions[sitting.index]
        let ref = SessionRef(session: session, at: sitting.index, in: notes)

        let written = todos.filter { $0.sessionIndex == sitting.index }.map { row($0) }

        // A pick names a tree (docs/sessions.md D3), and two picks inside one tree draw it once.
        var picked: [SittingTask] = []
        var roots = Set<String>()
        for pick in picks where pick.intoIndex == sitting.index {
            guard let named = todos.first(where: {
                $0.sessionIndex == pick.sessionIndex && $0.lineIndex == pick.lineIndex
            }) else { continue }
            let root = TaskTree.root(of: named, in: todos)
            guard roots.insert("\(root.sessionIndex):\(root.lineIndex)").inserted else { continue }
            let members = TaskTree.members(of: root, in: todos)
            picked += members.map { row($0, from: $0.sessionISODate, at: pick.event.at) }
        }

        func closed(_ kind: DoneEvent.Kind) -> [SittingTask] {
            (owned[sitting.index] ?? []).filter { $0.event == kind }.map { event in
                let state: TaskState = kind == .dropped ? .dropped : .done
                // The line as it is now, when it's still there: the one of this text in the state the
                // event left it in, preferring this sitting's own.
                let line = todos.filter { ($0.digest ?? taskDigest($0.text)) == event.digest && $0.state == state }
                    .min { ($0.sessionIndex == sitting.index ? 0 : 1) < ($1.sessionIndex == sitting.index ? 0 : 1) }
                if let line { return row(line, at: event.at) }
                return SittingTask(text: event.text, state: state.name, depth: 0, ref: nil, from: nil,
                                   at: event.at)
            }
        }

        let finished = closed(.completed)
        let dropped = closed(.dropped)
        // The last moment something happened in it, as far as the notes and their logs know. Spans,
        // when a read asks for them, can only move this later (`withDurations`).
        let ended = (finished + dropped + picked).compactMap { $0.at.flatMap(DoneLog.date) }
            .filter { moment in sitting.start.map { moment >= $0 } ?? true }
            .max()

        let isCurrent = sitting.index == 0
            && notesModified.map { now.timeIntervalSince($0) <= sessionIdleWindow } == true
        out.append(SittingEntry(
            projectFolder: projectFolder, projectName: projectName, isArchived: isArchived,
            session: sitting.iso, sessionOrdinal: ref.ordinal, sessionDigest: ref.digest ?? "",
            startTime: session.startTime, startedAt: sitting.start.map(DoneLog.timestamp),
            name: session.name, prose: sittingProse(session.body),
            written: written, picked: picked,
            finished: finished, dropped: dropped, isCurrent: isCurrent))
        out[out.count - 1].endedAt = ended.map(DoneLog.timestamp)
    }
    return SittingList(sittings: out, elsewhere: elsewhere)
}

extension SittingList {
    /// Several projects' answers as one: newest day first; within a day, the untimed sittings first
    /// (they're "Earlier") by project, then the rest by when they began.
    func merged(with other: SittingList) -> SittingList {
        var out = SittingList(sittings: sittings + other.sittings, elsewhere: elsewhere + other.elsewhere)
        if unsessioned != nil || other.unsessioned != nil {
            out.unsessioned = (unsessioned ?? []) + (other.unsessioned ?? [])
        }
        return out
    }

    func sorted() -> SittingList {
        let sittings = self.sittings.sorted { a, b in
            if a.session != b.session { return a.session > b.session }
            switch (a.startedAt, b.startedAt) {
            case (nil, .some): return true
            case (.some, nil): return false
            case let (x?, y?) where x != y: return x < y
            default:
                if a.projectName != b.projectName {
                    return a.projectName.localizedCaseInsensitiveCompare(b.projectName) == .orderedAscending
                }
                // Older first, and in a file the older sitting of a day has the higher ordinal.
                return a.sessionOrdinal > b.sessionOrdinal
            }
        }
        let elsewhere = self.elsewhere.sorted { a, b in
            let (x, y) = (DoneLog.date(a.at) ?? .distantPast, DoneLog.date(b.at) ?? .distantPast)
            let (dx, dy) = (Calendar.current.startOfDay(for: x), Calendar.current.startOfDay(for: y))
            return dx != dy ? dx > dy : x < y
        }
        var out = SittingList(sittings: sittings, elsewhere: elsewhere)
        out.unsessioned = unsessioned?.sorted { $0.start < $1.start }
        return out
    }
}

/// A heading's `9:10 AM` on a local day, or nil if it doesn't read as one.
func clockTime(_ time: String, on day: Date, calendar: Calendar = .current) -> Date? {
    let reader = DateFormatter()
    reader.locale = Locale(identifier: "en_US_POSIX")
    reader.timeZone = calendar.timeZone
    reader.dateFormat = "h:mm a"
    let compact = time.replacingOccurrences(of: #"\s*([AaPp][Mm])$"#, with: " $1", options: .regularExpression)
    guard let clock = reader.date(from: compact.uppercased()) else { return nil }
    let parts = calendar.dateComponents(in: calendar.timeZone, from: clock)
    return calendar.date(bySettingHour: parts.hour ?? 0, minute: parts.minute ?? 0, second: 0, of: day)
}

/// What a sitting was about, in a line or a paragraph: its name if someone gave it one, else its first
/// subheading, else the first paragraph of its prose. What a week draws for each sitting (docs/views.md
/// D4, D5), since seven days of prose in full is a document rather than a view. Empty for a sitting that
/// is only tasks.
public func sittingLede(name: String, prose: String) -> String {
    if !name.isEmpty { return name }
    let first = prose.components(separatedBy: "\n").first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    if let first, first.range(of: #"^#{1,6}\s+\S"#, options: .regularExpression) != nil {
        return first.replacingOccurrences(of: #"^#{1,6}\s+"#, with: "", options: .regularExpression)
    }
    let paragraph = prose.components(separatedBy: "\n\n").first {
        !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    return (paragraph ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
}

/// A sitting's writing without its task lines, which the view draws as rows of their own.
func sittingProse(_ body: String) -> String {
    body.components(separatedBy: "\n")
        .filter { $0.range(of: #"^\s*[-*+]\s+\[[ xX-]\]\s"#, options: .regularExpression) == nil }
        .joined(separator: "\n")
        .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

extension TaskState {
    /// The state as one word, for anything reading it over a wire.
    var name: String {
        switch self {
        case .open: return "open"
        case .done: return "done"
        case .dropped: return "dropped"
        }
    }
}

// MARK: - Across the vault

/// The folders a `projects` field names: each by name or prefix, as a `[[link]]` or bare, and a master
/// with its members, since a master already rolls them up. The one reading of the field, for every query
/// that takes it.
public func projectFolders(named projects: [String]) throws -> Set<String> {
    var folders = Set<String>()
    for name in projects {
        let written = ProjectPartOf.writtenName(in: name) ?? name
        folders.insert((try resolveProjectPath(nameOrPrefix: written) as NSString).lastPathComponent)
    }
    for membership in try projectMemberships() {
        if let master = membership.master, folders.contains(master) { folders.insert(membership.member) }
    }
    return folders
}

/// Every sitting dated in `range`, across projects, with its tasks and prose.
///
/// `projects` narrows it to those projects, by name or prefix, as `[[links]]` or bare. A master brings
/// its members with it, since a master already rolls them up. Absent, it's everything, archive
/// included: a project archived today had today's sittings too.
///
/// **Cheap by a rule the files make true.** A project whose notes and logs haven't been written since
/// the span began can't have anything dated in it, so a Today view stats every project and parses only
/// the handful touched today. Each project that is read is looked at first (`DoneLog.observe`), so a
/// tick made in Obsidian an hour ago is in the answer.
/// `time` fills each sitting's duration from the attention log (docs/time-tracking.md D6). Asked for
/// rather than always paid: it's a second pass over a second log, and only a view that draws durations
/// wants it.
public func sessionList(in range: DoneRange, projects: [String]? = nil, now: Date = Date(),
                        time: Bool = false) throws -> SittingList {
    let (config, paths) = try loadConfigAndPaths(skipPathValidation: true)
    let codes = Array(config.domains.keys)

    let only = try projects.map(projectFolders(named:))

    var answer = SittingList()
    var seen = Set<String>()
    for scope in ProjectScope.allCases {
        let base = scope.path(in: paths)
        for folder in (try? getFolders(basePath: base, scope: scope, domainCodes: codes)) ?? [] {
            if let only, !only.contains(folder) { continue }
            let projectPath = (base as NSString).appendingPathComponent(folder)
            guard seen.insert(projectPath).inserted,
                  let notesPath = (try? resolveNotesPath(projectPath: projectPath)) ?? nil else { continue }
            let modified = notesLastEdited(path: notesPath)
            let touched = ([modified] + [DoneLog.logPath(projectPath: projectPath),
                                         PickLog.logPath(projectPath: projectPath)].map(notesLastEdited))
                .compactMap { $0 }.max()
            guard let touched, touched >= range.start,
                  let rawText = try? String(contentsOfFile: notesPath, encoding: .utf8) else { continue }
            if let modified, modified >= range.start {
                DoneLog.observe(projectPath: projectPath, rawText: rawText, now: now)
            }
            guard let read = try? notesShow(rawText: rawText) else { continue }
            let picks = PickLog.resolved(projectPath: projectPath, notes: read.notes, todos: read.todos)
            var part = sittings(
                projectFolder: folder, isArchived: scope.isArchived, notes: read.notes, todos: read.todos,
                picks: picks, doneEvents: DoneLog.standing(DoneLog.events(projectPath: projectPath)),
                in: range, notesModified: modified, now: now)
            let color = projectColor(rawText: rawText)?.value
            let icon = projectIcon(rawText: rawText, notesPath: notesPath)?.value
            for i in part.sittings.indices {
                part.sittings[i].projectColor = color
                part.sittings[i].projectIcon = icon
            }
            answer = answer.merged(with: part)
        }
    }
    // The log's tail only, from a day before the range: an answer is given after the away it's about.
    let sorted = markingCounted(answer.sorted(),
                                events: AttentionLog.events(since: range.start.addingTimeInterval(-86_400)))
    guard time, let spans = try? attentionSpans(in: range, projects: projects, now: now) else {
        return sorted
    }
    return markingKinds(withDurations(sorted, spans: spans), spans: spans,
                        journal: ApiJournal.entries(limit: 0))
}

/// `list` with each sitting no attention was on marked as a capture or an agent's (A4, H2): it owns no
/// span (`withDurations` gave it no duration), and the log watched its day — some project had a span
/// then, so silence means nobody was at this one rather than that nothing was recording. Agent when
/// every journal write to it came from `mcp`; a capture otherwise. Pure.
public func markingKinds(_ list: SittingList, spans: [AttentionSpan], journal: [JournalEntry]) -> SittingList {
    let watched = Set(spans.compactMap { $0.startDate.map { isoDay($0) } })
    guard !watched.isEmpty else { return list }
    var out = list
    for i in out.sittings.indices {
        let sitting = out.sittings[i]
        guard sitting.seconds == nil, sitting.counted != true,
              let start = sitting.startedAt.flatMap(DoneLog.date),
              watched.contains(isoDay(start)) else { continue }
        let until = (sitting.endedAt.flatMap(DoneLog.date) ?? start).addingTimeInterval(sessionIdleWindow)
        let sources = journal.compactMap { entry -> String? in
            guard let project = entry.project,
                  (project as NSString).lastPathComponent == sitting.projectFolder,
                  let at = DoneLog.date(entry.at), at >= start.addingTimeInterval(-60), at <= until,
                  entry.changed.contains(where: { $0.ref?.session == sitting.session }) || entry.changed.isEmpty
            else { return nil }
            return entry.source
        }
        out.sittings[i].kind = !sources.isEmpty && sources.allSatisfy({ $0 == "mcp" }) ? .agent : .capture
    }
    return out
}

/// `list` with each sitting that stands for a counted away marked so: a standing `counted` answer for
/// its project whose range begins in the minute the sitting's heading names. Pure.
func markingCounted(_ list: SittingList, events: [AttentionEvent]) -> SittingList {
    let withdrawn = Set(events.compactMap { $0.event == .withdrawn ? $0.ref : nil })
    var starts: [String: Set<Int>] = [:]
    for event in events where event.event == .counted && !withdrawn.contains(event.id) {
        guard let project = event.project, let from = event.from.flatMap(DoneLog.date) else { continue }
        starts[project, default: []].insert(Int(from.timeIntervalSince1970 / 60))
    }
    guard !starts.isEmpty else { return list }
    var out = list
    for i in out.sittings.indices {
        let sitting = out.sittings[i]
        guard let began = sitting.startedAt.flatMap(DoneLog.date),
              starts[sitting.projectFolder]?.contains(Int(began.timeIntervalSince1970 / 60)) == true else { continue }
        out.sittings[i].counted = true
    }
    return out
}
