import Foundation

// MARK: - Where the time went, per project
//
// `task.done` answers "what got finished" and `session.list` answers "what did I sit down to". This
// answers "where did the day go": every project that had your attention in a span, how long it had it,
// and what came of that time. See docs/time-tracking.md D5.
//
// **Nothing new is read.** The spans come from the attention log and the rest is `sessionList`, over
// the same range — which already sweeps each project's done log and resolves its picks. A number on
// its own is a timesheet; a number with what came of it is a record of a day, and the second costs
// nothing once the first has been asked for.
//
// A project with changes but no time on record is still listed, with no time against it. That is worth
// saying rather than hiding: it means work happened somewhere PM was never told you were.

/// One project's share of a period.
public struct TimeSpentItem: Codable, Equatable, Sendable {
    public let projectFolder: String
    public let projectName: String
    public let isArchived: Bool
    /// The project's `pm-color` and `pm-icon`, for the chip a view draws. Nil when it has none.
    public var projectColor: String? = nil
    public var projectIcon: String? = nil
    /// How long it had your attention in the period. Zero for a project that only shows changes.
    public var seconds: Double = 0
    /// The spans that add up to it, oldest first.
    public var spans: [AttentionSpan] = []
    /// Any span whose end was worked out rather than recorded (D4). A report marks these; it doesn't
    /// leave them out, and it doesn't quietly total them as if they were measured.
    public var inferred: Bool = false
    /// Any span somebody answered for with `time.count` (docs/away-time.md). Marked like `inferred`,
    /// for the same reason: a total should say how it was arrived at.
    public var counted: Bool = false
    /// What came of the period, from the same read `session.list` does.
    public var sittings: Int = 0
    public var done: Int = 0
    public var dropped: Int = 0
    public var picked: Int = 0
    /// The period's sessions of this project with the spans each owns, oldest first, then the spans
    /// that fell in none (`session` nil), so the Time card and Day give one answer
    /// (docs/sessions-and-time.md E6).
    public var sessions: [TimeSpentSession] = []

    public init(projectFolder: String, projectName: String, isArchived: Bool) {
        self.projectFolder = projectFolder
        self.projectName = projectName
        self.isArchived = isArchived
    }
}

/// One session's part of a project's time, or the time that fell in no session (docs/sessions-and-time.md
/// E6, E3).
public struct TimeSpentSession: Codable, Equatable, Sendable {
    /// The session as a `SessionRef` names it, and its heading's time. All nil for the time in none.
    public var session: String? = nil
    public var sessionOrdinal: Int? = nil
    public var startTime: String? = nil
    public var startedAt: String? = nil
    public var endedAt: String? = nil
    /// What it was about in a line (`sittingLede`). Empty for the time in none.
    public var lede: String = ""
    public var seconds: Double = 0
    /// Its spans, oldest first.
    public var spans: [AttentionSpan] = []

    public init() {}
}

/// A period's time, longest first.
public struct TimeSpentReport: Codable, Equatable, Sendable {
    /// Every project's seconds added up.
    public var seconds: Double = 0
    public var projects: [TimeSpentItem] = []

    public init(seconds: Double = 0, projects: [TimeSpentItem] = []) {
        self.seconds = seconds
        self.projects = projects
    }
}

/// How long, as a report says it: `2h 10m`, `40m`, `<1m`.
///
/// Minutes, never seconds. The measurement is a stretch of attention bounded by a ten-minute pause,
/// and a seconds figure on it would claim a precision the thing being measured doesn't have.
public func durationLabel(_ seconds: Double) -> String {
    let minutes = Int((seconds / 60).rounded())
    if minutes < 1 { return "<1m" }
    if minutes < 60 { return "\(minutes)m" }
    let (hours, rest) = (minutes / 60, minutes % 60)
    return rest == 0 ? "\(hours)h" : "\(hours)h \(rest)m"
}

/// The spans and the period's changes, added up per project — pure, so what counts is testable
/// without a vault.
///
/// `folders` names each project that should appear even with no time against it, mapped to what a
/// report prints it as.
func tallying(spans: [AttentionSpan], sittings: SittingList,
              named folders: [String: (name: String, archived: Bool)]) -> TimeSpentReport {
    var items: [String: TimeSpentItem] = [:]

    func item(_ folder: String, archived: Bool = false) -> TimeSpentItem {
        items[folder] ?? TimeSpentItem(projectFolder: folder,
                                       projectName: folders[folder]?.name
                                           ?? projectTitle(fromFolderName: folder),
                                       isArchived: folders[folder]?.archived ?? archived)
    }

    for span in spans {
        var out = item(span.project)
        out.seconds += span.seconds
        out.spans.append(span)
        out.inferred = out.inferred || span.basis == .inferred
        out.counted = out.counted || span.basis == .counted
        items[span.project] = out
    }
    for sitting in sittings.sittings {
        var out = item(sitting.projectFolder, archived: sitting.isArchived)
        out.sittings += 1
        out.done += sitting.finished.count
        out.dropped += sitting.dropped.count
        out.picked += sitting.picked.count
        out.projectColor = out.projectColor ?? sitting.projectColor
        out.projectIcon = out.projectIcon ?? sitting.projectIcon
        items[sitting.projectFolder] = out
    }
    // Each project's sessions with their spans, and the spans in none (E6).
    let owners = spanOwners(sittings, spans: spans)
    var sessionOf: [Int: TimeSpentSession] = [:]
    var none: [String: TimeSpentSession] = [:]
    for (index, sitting) in sittings.sittings.enumerated() {
        var entry = TimeSpentSession()
        entry.session = sitting.session
        entry.sessionOrdinal = sitting.sessionOrdinal
        entry.startTime = sitting.startTime
        entry.startedAt = sitting.startedAt
        entry.lede = sittingLede(name: sitting.name, prose: sitting.prose)
        sessionOf[index] = entry
    }
    for (span, owner) in zip(spans, owners) {
        if let owner {
            sessionOf[owner]?.spans.append(span)
            sessionOf[owner]?.seconds += span.seconds
        } else {
            none[span.project, default: TimeSpentSession()].spans.append(span)
            none[span.project]?.seconds += span.seconds
        }
    }
    let timed = withDurations(sittings, spans: spans)
    for (index, sitting) in sittings.sittings.enumerated() {
        guard var entry = sessionOf[index], var out = items[sitting.projectFolder] else { continue }
        entry.endedAt = timed.sittings[index].endedAt
        entry.spans.sort { $0.start < $1.start }
        out.sessions.append(entry)
        items[sitting.projectFolder] = out
    }
    for folder in items.keys {
        items[folder]?.sessions.sort { ($0.startedAt ?? "") < ($1.startedAt ?? "") }
        if var rest = none[folder] {
            rest.spans.sort { $0.start < $1.start }
            items[folder]?.sessions.append(rest)
        }
    }

    // A tick from the menubar in a project you never sat down to is still something that got done in
    // the period, and `session.list` hands it over separately for exactly that reason.
    for stray in sittings.elsewhere {
        var out = item(stray.projectFolder, archived: stray.isArchived)
        if stray.dropped { out.dropped += 1 } else { out.done += 1 }
        items[stray.projectFolder] = out
    }

    // Longest first: the question is where the time went, and the answer starts with where most of it
    // went. Projects with no time fall to the end, in name order, rather than in dictionary order.
    let projects = items.values.sorted {
        $0.seconds != $1.seconds ? $0.seconds > $1.seconds : $0.projectName < $1.projectName
    }
    return TimeSpentReport(seconds: projects.reduce(0) { $0 + $1.seconds }, projects: projects)
}

/// Every span in `range`, clipped to it and cut at midnight — the attention log, closed against the
/// evidence in the other three (docs/time-tracking.md D4).
///
/// `now` bounds the span still running, so a read of a past day doesn't grow every time anybody asks
/// for it.
public func attentionSpans(in range: DoneRange, projects: [String]? = nil, now: Date = Date(),
                           calendar: Calendar = .current) throws -> [AttentionSpan] {
    let only = try projects.map(projectFolders(named:))
    // The whole log, even for a report on one project: another project's `began` is what ends this
    // one's span, and another project's `counted` is what takes time from it. `only` is applied to the
    // spans once they're worked out.
    let events = AttentionLog.events()

    // Only the projects the log actually mentions are looked up — never every project in the vault.
    // Every mentioned one, though, and not only those with a span in the range: a span that began
    // yesterday evening runs into this morning, so the events outside the range are what place the
    // ones inside it. Evidence only closes a project's own spans, so projects the report leaves out
    // don't need any.
    let (config, paths) = try loadConfigAndPaths(skipPathValidation: true)
    let codes = Array(config.domains.keys)
    var projectPaths: [String: String] = [:]
    let mentioned = Set(events.compactMap(\.project)).filter { only?.contains($0) ?? true }
    for scope in ProjectScope.allCases {
        let base = scope.path(in: paths)
        for folder in (try? getFolders(basePath: base, scope: scope, domainCodes: codes)) ?? [] {
            guard mentioned.contains(folder), projectPaths[folder] == nil else { continue }
            projectPaths[folder] = (base as NSString).appendingPathComponent(folder)
        }
    }

    // The journal is read once and handed to every project, rather than re-read per project — it's one
    // file covering all of them, and `SessionTimes.evidence` would otherwise parse it again each time.
    let journal = ApiJournal.entries(limit: 0)
    var evidence: [String: [Date]] = [:]
    for (folder, path) in projectPaths {
        evidence[folder] = SessionTimes.evidence(projectPath: path, journal: journal).map(\.at)
    }

    let horizon = min(now, range.end)
    let agent = agentMoments(around: range)
    let spans = AttentionLog.splittingAtMidnight(
        AttentionLog.spans(from: events, evidence: evidence, agent: agent,
                           calendar: AwayCalendar.events(around: range), now: horizon, only: only),
        calendar: calendar)
    return AttentionLog.clipped(spans, to: range)
}

/// The aways in `range` still worth asking about (docs/away-time.md), oldest first — each one that
/// began in the range and interrupted one of `projects`, when given.
public func attentionAways(in range: DoneRange, projects: [String]? = nil) throws -> [AttentionAway] {
    let only = try projects.map(projectFolders(named:))
    // The whole log, like `attentionSpans`: an answer given about another project still settles an
    // away, and a return to another project is still what ends one.
    return AttentionLog.aways(from: AttentionLog.events(), in: range, agent: agentMoments(around: range),
                              calendar: AwayCalendar.events(around: range))
        .filter { only?.contains($0.project) ?? true }
}

/// The calendar events that can say where you were during an away. Only Folio reads calendars, so
/// only Folio sets `provider`; `pm`, MCP and Raycast see none, as with every other event (views.md C1).
public enum AwayCalendar {
    public typealias Provider = @Sendable (DateInterval, [ProjectEventLink]) -> [ProjectEvent]

    private static var stored: Provider?
    private static let lock = NSLock()

    /// What reads events for the projects with `pm-events`, over an interval. Set once at launch.
    public static var provider: Provider? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }

    /// The events of every project with `pm-events` around `range`, widened like `agentMoments`.
    static func events(around range: DoneRange) -> [ProjectEvent] {
        guard let provider, let links = try? projectEventLinks(), !links.isEmpty else { return [] }
        return provider(DateInterval(start: range.start.addingTimeInterval(-AttentionLog.longestAway),
                                     end: range.end.addingTimeInterval(AttentionLog.longestAway)), links)
    }
}

/// What agents were busy with around `range`, each minute given to the project its folder belongs to.
/// Widened by the longest away either side: an away that began in the range can run past its end, and
/// one that ended in it began before.
func agentMoments(around range: DoneRange, now: Date = Date()) -> [AgentMoment] {
    let wide = DoneRange(start: range.start.addingTimeInterval(-AttentionLog.longestAway),
                         end: range.end.addingTimeInterval(AttentionLog.longestAway))
    if let kept = AgentMomentsMemo.lookup(wide, now: now) { return kept }
    // One walk at a time while the memo is on: cards whose polls land together would otherwise all miss
    // and all walk every transcript at once, for the same answer (profiled 2026-11-29: three at once).
    // The ones that waited find the first one's answer.
    let serial = AgentMomentsMemo.lifetime > 0
    if serial { AgentMomentsMemo.walking.lock() }
    defer { if serial { AgentMomentsMemo.walking.unlock() } }
    if serial, let kept = AgentMomentsMemo.lookup(wide, now: now) { return kept }
    let moments = AgentActivity.moments(in: wide)
    // Only worth reading every notes file's head when there's a folder to place.
    guard !moments.isEmpty, let folders = try? AgentFolders.load() else {
        AgentMomentsMemo.keep(moments, for: wide, now: now)
        return moments
    }
    let resolved = folders.resolve(moments)
    AgentMomentsMemo.keep(resolved, for: wide, now: now)
    return resolved
}

/// A short-lived memory of `agentMoments`, for a process that asks the same question many times a
/// minute. **Off unless a host turns it on** (`lifetime` 0): a `pm` run asks once and exits, and a
/// test that writes a transcript and asks again must see it.
///
/// Folio turns it on because every Day card on every board asks this on its own 20-second poll, and
/// each answer walks every agent transcript on the Mac and parses the ones touched in the range.
/// Profiled 2026-11-27 with ten cards: about a fifth of a core, all day, for the same answer ten
/// times over. Agents' minutes are drawn to the minute, so an answer a few seconds old is as good.
public enum AgentMomentsMemo {
    private static let lock = NSLock()
    /// Held for a walk while the memo is on, so concurrent misses make one walk between them.
    static let walking = NSLock()
    private static var storedLifetime: TimeInterval = 0
    private static var entries: [String: (at: Date, moments: [AgentMoment])] = [:]

    /// How long an answer is reused, in seconds. 0 turns the memo off and forgets what it holds.
    public static var lifetime: TimeInterval {
        get { lock.lock(); defer { lock.unlock() }; return storedLifetime }
        set { lock.lock(); storedLifetime = newValue; if newValue <= 0 { entries = [:] }; lock.unlock() }
    }

    static func key(_ range: DoneRange) -> String {
        "\(range.start.timeIntervalSince1970)-\(range.end.timeIntervalSince1970)"
    }

    static func lookup(_ range: DoneRange, now: Date) -> [AgentMoment]? {
        lock.lock(); defer { lock.unlock() }
        guard storedLifetime > 0, let entry = entries[key(range)],
              now.timeIntervalSince(entry.at) < storedLifetime, now >= entry.at else { return nil }
        return entry.moments
    }

    static func keep(_ moments: [AgentMoment], for range: DoneRange, now: Date) {
        lock.lock(); defer { lock.unlock() }
        guard storedLifetime > 0 else { return }
        // Drop what has expired, so ranges asked about once (a week paged past) don't pile up.
        entries = entries.filter { now.timeIntervalSince($0.value.at) < storedLifetime }
        entries[key(range)] = (now, moments)
    }
}

/// Today's aways still waiting for an answer, oldest first — what the menu bar offers and its dot
/// stands for (docs/away-time.md). Empty most of the time.
///
/// Reads only the log's tail, from the start of yesterday: the menu asks every time it opens, and the
/// log is never pruned. Yesterday's slack covers the back-dating the tail reader has to allow for.
public func todaysAways(now: Date = Date(), calendar: Calendar = .current) -> [AttentionAway] {
    let today = calendar.startOfDay(for: now)
    guard let yesterday = calendar.date(byAdding: .day, value: -1, to: today),
          let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) else { return [] }
    let events = AttentionLog.events(since: yesterday)
    let range = DoneRange(start: today, end: tomorrow)
    return AttentionLog.aways(from: events, in: range, agent: agentMoments(around: range),
                              calendar: AwayCalendar.events(around: range))
}

/// Today's newest away still waiting for an answer. Nil most of the time.
public func latestAway(now: Date = Date(), calendar: Calendar = .current) -> AttentionAway? {
    todaysAways(now: now, calendar: calendar).last
}

/// A moment as a person types it at a prompt: ISO 8601 with a zone, or a clock time today —
/// `11:07`, `14:05`, `2:05pm`, `2:05 PM`. Nil for anything else, rather than a guess.
public func parseMoment(_ text: String, now: Date = Date(), calendar: Calendar = .current) -> Date? {
    if let date = DoneLog.date(text) { return date }
    let clock = text.lowercased().replacingOccurrences(of: " ", with: "")
    let pattern = #"^(\d{1,2}):(\d{2})(am|pm)?$"#
    guard let match = clock.range(of: pattern, options: .regularExpression), match == clock.startIndex..<clock.endIndex
    else { return nil }
    let meridiem = clock.hasSuffix("am") ? "am" : clock.hasSuffix("pm") ? "pm" : nil
    let digits = meridiem.map { String(clock.dropLast($0.count)) } ?? clock
    let parts = digits.split(separator: ":").compactMap { Int($0) }
    guard parts.count == 2, parts[1] < 60 else { return nil }
    var hour = parts[0]
    if let meridiem {
        guard (1...12).contains(hour) else { return nil }
        hour = hour % 12 + (meridiem == "pm" ? 12 : 0)
    } else {
        guard hour < 24 else { return nil }
    }
    return calendar.date(bySettingHour: hour, minute: parts[1], second: 0, of: now)
}

/// Where the time went in `range`, across every project.
public func timeSpent(in range: DoneRange, projects: [String]? = nil, now: Date = Date(),
                      calendar: Calendar = .current) throws -> TimeSpentReport {
    // The sittings first, and the spans after: `sessionList` sweeps each project's done log, so a tick
    // made in Obsidian an hour ago is on record *before* the spans go looking for evidence to close
    // themselves against. The other way round it would only count from the next report on.
    let sittings = try sessionList(in: range, projects: projects, now: now)
    let spans = try attentionSpans(in: range, projects: projects, now: now, calendar: calendar)

    // Each project the spans name, as a report prints it. Only the ones with time against them need
    // looking up; the rest arrive named by `sessionList`.
    let (config, paths) = try loadConfigAndPaths(skipPathValidation: true)
    let codes = Array(config.domains.keys)
    let mentioned = Set(spans.map(\.project))
    var folders: [String: (name: String, archived: Bool)] = [:]
    for scope in ProjectScope.allCases {
        let base = scope.path(in: paths)
        for folder in (try? getFolders(basePath: base, scope: scope, domainCodes: codes)) ?? [] {
            guard mentioned.contains(folder), folders[folder] == nil else { continue }
            folders[folder] = (projectTitle(fromFolderName: folder), scope.isArchived)
        }
    }

    return tallying(spans: spans, sittings: sittings, named: folders)
}

/// The sittings with each one's duration filled in (D6): the attention spans of its project that
/// began while it was the current one.
///
/// **Never wall-clock from one heading to the next.** A sitting at 9:00 and the next at 14:00 is not a
/// five-hour sitting; four of those hours were spent in other projects, or not at the desk at all. A
/// sitting is worth the attention that was actually on it.
///
/// Which sitting a span belongs to is `spanOwners`' rule.
public func withDurations(_ list: SittingList, spans: [AttentionSpan]) -> SittingList {
    var out = list
    var seconds: [Int: Double] = [:]
    var lastEnd: [Int: Date] = [:]
    var unowned: [AttentionSpan] = []
    for (span, home) in zip(spans, spanOwners(list, spans: spans)) {
        guard let home else { unowned.append(span); continue }
        seconds[home, default: 0] += span.seconds
        if let end = span.endDate { lastEnd[home] = max(lastEnd[home] ?? end, end) }
    }
    out.unsessioned = unowned
    for (index, total) in seconds { out.sittings[index].seconds = total }
    // A sitting ends at its last sign of life: the later of its last span and the last thing that
    // happened in it (docs/sessions-and-time.md C2).
    for (index, end) in lastEnd {
        let written = out.sittings[index].endedAt.flatMap(DoneLog.date)
        out.sittings[index].endedAt = DoneLog.timestamp(max(written ?? end, end))
    }
    return out
}

/// The sitting each span belongs to, by index into `list.sittings`, or nil for a span in none.
///
/// The latest sitting of its project that had begun by the moment the span started, **while that
/// sitting was still current**: its last sign of life (its start, a task finished, dropped or picked up
/// in it, or the end of a span it already owns) no more than `sessionIdleWindow` before. Attention keeps
/// a session going as writes do (docs/sessions-and-time.md D1), and a span that comes back to a project
/// hours after its session went cold is time in no session, which Day offers to make one (E3). Untimed
/// sittings own nothing, as before. Pure.
public func spanOwners(_ list: SittingList, spans: [AttentionSpan]) -> [Int?] {
    struct Home { let index: Int; let start: Date; let signs: [Date] }
    var homes: [String: [Home]] = [:]
    for (index, sitting) in list.sittings.enumerated() {
        guard let start = sitting.startedAt.flatMap(DoneLog.date) else { continue }
        let signs = (sitting.finished + sitting.dropped + sitting.picked)
            .compactMap { $0.at.flatMap(DoneLog.date) }.filter { $0 >= start }.sorted()
        homes[sitting.projectFolder, default: []].append(Home(index: index, start: start, signs: signs))
    }
    for key in homes.keys { homes[key]?.sort { $0.start > $1.start } }

    var owners = [Int?](repeating: nil, count: spans.count)
    var spanEnds: [Int: Date] = [:]
    let order = spans.indices.sorted { (spans[$0].startDate ?? .distantPast) < (spans[$1].startDate ?? .distantPast) }
    for i in order {
        let span = spans[i]
        // Newest first, so the first that had begun by then is the latest that had.
        guard let start = span.startDate,
              let home = homes[span.project]?.first(where: { $0.start <= start }) else { continue }
        let seen = ([home.start, spanEnds[home.index]].compactMap { $0 }
                    + home.signs.filter { $0 <= start }).max() ?? home.start
        guard start.timeIntervalSince(seen) <= sessionIdleWindow else { continue }
        owners[i] = home.index
        if let end = span.endDate { spanEnds[home.index] = max(spanEnds[home.index] ?? end, end) }
    }
    return owners
}
