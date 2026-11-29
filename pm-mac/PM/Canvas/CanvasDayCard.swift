import AppKit
import PmLib
import SwiftUI

/// The answer a Day card draws, kept current while the card is up.
///
/// **Its own scan, like the Waiting window's.** `session.list` is the same walk the CLI and a model
/// make, which is the point: one answer, every surface (docs/views.md, rule 1). The scan is cheap by a
/// rule the files make true: a project nothing has written to since the span began is only stat'd.
///
/// **Polled, not watched.** A day moves in files the app never opens: a tick in Obsidian, a capture
/// from Raycast, a sitting in another project's window. There's no one place all of those announce
/// themselves, and a poll every little while is a few hundred `stat`s, so the card just looks again.
/// The same poll is what rolls a Today card over at midnight and takes "now" off a sitting that has
/// gone quiet.
@MainActor
@Observable
final class CanvasDayModel {
    private(set) var list: SittingList?
    /// The aways in the range nobody has answered, drawn between the sittings (docs/away-time.md).
    private(set) var aways: [AttentionAway] = []
    private(set) var range: DoneRange?
    private(set) var failure: String?
    /// Whether sittings say how long they ran (docs/time-tracking.md D6). Time is always read, for
    /// the session ends and the focused time in no session (docs/sessions-and-time.md C2, E3); this
    /// only says whether durations are drawn.
    private(set) var showsDurations = false
    /// The calendar events of the card's projects, over what the rail, week or month draws (views.md C4).
    let events: CanvasEventFeed

    /// What the card is set to, from the node.
    var spec: CanvasViewSpec { didSet { if spec != oldValue { reload() } } }
    /// The projects with a card on the board, for a card set to show only those.
    var boardProjects: [String] = [] {
        didSet { if boardProjects != oldValue, spec.projects == .board { reload() } }
    }

    /// Told when an answer lands, for the zoomed-out summary the node view draws itself.
    @ObservationIgnored var onChange: (() -> Void)?

    /// Rows acted on whose write hasn't come back through a scan yet, drawn in the state they're going
    /// to: a tick shows as ticked on the click, not a scan later. Keyed by `CanvasDayRows.key`.
    private(set) var pending: [String: TaskState] = [:]

    /// The rows picked, all in one sitting (`CanvasDaySelection`).
    var selection = CanvasDaySelection()
    /// Whether the card is stepped into — a selection there is the one you're working in, and drawn so.
    var isEngaged = false
    /// Rows whose act has settled, so the next answer to land has seen it.
    @ObservationIgnored private var settled: Set<String> = []

    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private let queue = DispatchQueue(label: "com.stuarthanberg.pm.dayview", qos: .utility)
    /// Rising, so a slow scan can't land over a newer one.
    @ObservationIgnored private var generation = 0
    /// Whether a look is under way, and whether another was asked for meanwhile (`reload`).
    @ObservationIgnored private var inFlight = false
    @ObservationIgnored private var again = false

    /// How often the card looks again.
    static let interval: TimeInterval = 20

    init(spec: CanvasViewSpec) {
        self.spec = spec
        events = CanvasEventFeed()
        events.onChange = { [weak self] in self?.onChange?() }
    }

    /// A model holding an answer already in hand, which never looks: for drawing the card in a test.
    init(spec: CanvasViewSpec, showing list: SittingList, for range: DoneRange, events: [ProjectEvent] = []) {
        self.spec = spec
        self.list = list
        self.range = range
        self.events = CanvasEventFeed(showing: events)
    }

    /// Start looking, now and every `interval`.
    func start() {
        events.start()
        reload()
        guard timer == nil else { return }
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        timer.tolerance = Self.interval / 4
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Stop looking. The card calls this when it goes.
    func stop() {
        timer?.invalidate()
        timer = nil
        again = false
        events.stop()
    }

    /// Show `row` as `state` until its write has been read back.
    func expect(_ state: TaskState, for row: String) {
        pending[row] = state
    }

    /// `row`'s write has landed or been refused: look again, and draw what's there once that answer is
    /// in. A scan already under way began before the write, so it's overtaken rather than believed.
    func settle(_ row: String) {
        settled.insert(row)
        reload()
    }

    var summary: String {
        list.map(CanvasDayRows.summary) ?? ""
    }

    /// Whether every row is the one project's — a card narrowed to one, by name or as the only project
    /// on its canvas, and nothing in it from anywhere else (a master brings its members, which still
    /// say whose they are). Then no row says the project: the card's place says it, and each name would
    /// be the same word down the column. Calendar blocks lead with what the sitting was about instead.
    var showsOneProject: Bool {
        let scope: [String]? = switch spec.projects {
        case .everything: nil
        case .board: boardProjects
        case .named(let names): names
        }
        guard scope?.count == 1, let list else { return false }
        return Set(list.sittings.map(\.projectName) + list.elsewhere.map(\.projectName)).count <= 1
    }

    /// The timer's look. One already under way is answering the same question, so it's let land and
    /// one more look follows it, rather than a second queued behind it.
    private func poll() {
        guard !inFlight else { again = true; return }
        reload()
    }

    func reload() {
        generation += 1
        // One look at a time. Queued, looks piled up behind a slow one, faster than they finished — on
        // an idle Mac, five cards' queues at 100% and climbing with uptime (profiled 2026-11-29). So a
        // look asked for while one is going waits for it to finish. Asked for here (not by the timer),
        // something it was asked changed, and the look in flight lands under an older generation and
        // is dropped.
        guard !inFlight else { again = true; return }
        inFlight = true
        let mine = generation
        let spec = self.spec
        // Read on the main actor, before the work goes off it — and only asked for when it would be
        // drawn, since it's a second pass over a second log (docs/time-tracking.md D6).
        showsDurations = AttentionKeeper.showsDurations
        let wantsTime = true
        let projects: [String]?
        switch spec.projects {
        case .everything: projects = nil
        case .board: projects = boardProjects
        case .named(let names): projects = names
        }
        if case .sinceMeeting(let project) = spec.period { MeetingAnchors.refresh(project) }
        // Events are drawn on time — the rail, a week, a month — and the plain list waits (C4).
        let drawsEvents = spec.shownLayout != .list
        let eventRange = drawsEvents ? ((try? spec.calendarSpan())?.map(\.range) ?? (try? spec.period.range())) : nil
        events.load(projects: projects, interval: eventRange.map { DateInterval(start: $0.start, end: $0.end) })
        // A row just acted on has to see its own write, so it never takes a shared answer from before it.
        let fresh = !settled.isEmpty
        queue.async { [weak self] in
            let result = Result { () throws -> (DoneRange, SittingList, [AttentionAway]) in
                // A week or a month laid out asks about the whole of it, not only the period's days.
                let range = try spec.calendarSpan()?.range ?? spec.period.range()
                // An empty board asks about no projects, and the answer to that is nothing, not everything.
                if projects?.isEmpty == true { return (range, SittingList(), []) }
                return try CanvasDayScan.answer(range: range, projects: projects, time: wantsTime,
                                                fresh: fresh) {
                    let aways = (try? attentionAways(in: range, projects: projects)) ?? []
                    return (try sessionList(in: range, projects: projects, time: wantsTime), aways)
                }
            }
            Task { @MainActor in
                guard let self else { return }
                self.inFlight = false
                // After this answer is drawn, so a look the timer asked for doesn't make it stale.
                defer {
                    if self.again {
                        self.again = false
                        self.reload()
                    }
                }
                guard mine == self.generation else { return }
                switch result {
                case .success(let (range, list, aways)):
                    self.failure = nil
                    if range != self.range { self.range = range }
                    if aways != self.aways { self.aways = aways }
                    if list != self.list {
                        self.list = list
                        self.selection.keep(within: Dictionary(
                            list.sittings.map { ($0.id, CanvasDayRows.rows($0).map(\.id)) },
                            uniquingKeysWith: { a, _ in a }))
                    }
                    for row in self.settled { self.pending[row] = nil }
                    self.settled = []
                case .failure(let error):
                    self.failure = String(describing: error)
                    for row in self.settled { self.pending[row] = nil }
                    self.settled = []
                }
                self.onChange?()
            }
        }
    }
}

/// One scan shared by every Day card asking the same question.
///
/// A board commonly holds several Day cards over the same day — and the boards in other tabs and
/// windows keep theirs alive — each on its own 20-second poll. Every one of them walked the attention
/// log and every agent transcript for an identical answer. Profiled 2026-11-27 with ten up: about a
/// fifth of a core, continuously, plus a main-thread hitch each time the answers landed together.
///
/// So an answer is kept for a little under one poll, keyed by what was asked, and a card arriving
/// while it's fresh takes it. `fresh` skips it, for the scan after a write the card itself made.
enum CanvasDayScan {
    typealias Answer = (SittingList, [AttentionAway])

    /// Shorter than `CanvasDayModel.interval`, so each card's own poll still sees a new look.
    static let lifetime: TimeInterval = 15

    private static let lock = NSLock()
    private static var kept: [String: (at: Date, answer: Answer)] = [:]

    static func answer(range: DoneRange, projects: [String]?, time: Bool, fresh: Bool,
                       now: Date = Date(), compute: () throws -> Answer) throws -> (DoneRange, SittingList, [AttentionAway]) {
        let key = [String(range.start.timeIntervalSince1970), String(range.end.timeIntervalSince1970),
                   projects?.sorted().joined(separator: "\u{1F}") ?? "*", time ? "t" : "-"].joined(separator: "|")
        if !fresh {
            lock.lock()
            let hit = kept[key].flatMap { now.timeIntervalSince($0.at) < lifetime ? $0.answer : nil }
            lock.unlock()
            if let hit { return (range, hit.0, hit.1) }
        }
        let answer = try compute()
        lock.lock()
        kept = kept.filter { now.timeIntervalSince($0.value.at) < lifetime }
        kept[key] = (now, answer)
        lock.unlock()
        return (range, answer.0, answer.1)
    }
}

/// A Day card: the sittings of a day across projects, in the order the day went (docs/views.md D5).
///
/// A sitting is the time it began, the project chip, its prose in full and its tasks. Over a week, each
/// sitting is drawn as its lede and what came of it, under a caption per day.
///
/// **How long it ran is optional, and off by default** (`AttentionKeeper.showsDurations`,
/// docs/time-tracking.md D6). The objection that kept durations out stands — a column of them beside
/// every sitting reads as a timesheet nobody asked for — so this is a setting for the weeks when you
/// need to know, and the rail is still never *scaled* by it.
struct CanvasDayCard: View {
    let model: CanvasDayModel
    /// The card's zoom, applied to the type, as a text card's is.
    var zoom: Double = 1
    /// How large the card is on screen, which a week and a month say less at when it's small.
    var onScreen = CanvasOnScreen()
    var onOpenProject: (String) -> Void = { _ in }
    /// Do something to a row, in its sitting's project (docs/views.md D6). Nil draws the card read-only.
    var onAct: ((CanvasDayAction, [CanvasDayRow], SittingEntry) -> Void)?
    /// The card a sitting dragged off this one makes (D7). Nil: sittings don't drag.
    var sittingCard: ((SittingEntry) -> NSItemProvider?)?
    /// Set the card's period — a week or a month paged back and on, and Today. Nil: no paging.
    var onSetPeriod: ((CanvasViewSpec.Period) -> Void)?
    /// Open a day of a week or month as a Day card of its own. Nil: days don't open.
    var onOpenDay: ((String) -> Void)?
    /// Answer an away: this project's (a folder) or not work (nil), and whether as a sitting. Nil: aways
    /// are drawn but not answered here.
    var onAnswerAway: ((AttentionAway, String?, Bool) -> Void)?
    /// Answer focused time in no session: this project's (a folder) or not work (nil), and whether as a
    /// session (docs/sessions-and-time.md E3). Nil: drawn but not answered here.
    var onAnswerFocused: ((AttentionSpan, String?, Bool) -> Void)?

    /// The row being retyped, and what it says so far.
    @State private var editing: String?
    @State private var draft = ""
    @State private var hover = RowHoverTracker()
    @State private var rightClick = RightMouseDownMonitor()

    private static let gutter: CGFloat = 62

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            content
        }
        .onAppear {
            rightClick.onRightMouseDown = { [model, hover] in
                // Only on the card you're in, as on a project card: a highlight moving in a card across
                // the board from the one you right-clicked is a selection changing where you aren't.
                guard model.isEngaged, let key = hover.key else { return }
                let (sitting, row) = Self.split(key)
                model.selection.revealForContextMenu(row, in: sitting)
            }
            rightClick.start()
        }
        .onDisappear { rightClick.stop() }
    }

    /// The hover tracker's key for a row: its sitting and its id, which is unique only within one.
    private static func hoverKey(_ row: String, _ sitting: String) -> String { sitting + "\u{1}" + row }
    private static func split(_ key: String) -> (String, String) {
        let parts = key.split(separator: "\u{1}", maxSplits: 1).map(String.init)
        return (parts.first ?? "", parts.count > 1 ? parts[1] : "")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title)
                    .font(.system(size: 13 * zoom, weight: .semibold))
                    .lineLimit(1)
                if span != nil, onSetPeriod != nil { pager }
                Spacer(minLength: 4)
                // Not on an empty day, where the card's body already says so in words.
                Text(model.list.map { $0.sittings.isEmpty && $0.elsewhere.isEmpty } == true ? "" : model.summary)
                    .font(.system(size: 11 * zoom))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            // Said only when it's narrowed by name: across everything is what a Day card is unless told,
            // and the canvas's own projects are what a card on it would be expected to show.
            if case .named = model.spec.projects {
                Text(model.spec.projects.title)
                    .font(.system(size: 11 * zoom))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    /// What a week or month layout covers, or nil for the list and the rail.
    private var span: CanvasCalendarSpan? { try? model.spec.calendarSpan() }

    private var title: String {
        if let span { return span.title }
        return model.range.map { model.spec.caption(for: $0) } ?? model.spec.period.title
    }

    /// Back a week or month, on one, and Today when it isn't the one today is in. Each is a change to
    /// the node, as the Period menu's are: paging a journal is choosing which page it shows.
    private var pager: some View {
        HStack(spacing: 2) {
            ForEach([-1, 1], id: \.self) { step in
                Button {
                    if let period = try? model.spec.stepped(by: step) { onSetPeriod?(period) }
                } label: {
                    Image(systemName: step < 0 ? "chevron.left" : "chevron.right")
                        .font(.system(size: 10 * zoom, weight: .semibold))
                        .frame(width: 16 * zoom, height: 16 * zoom)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(step < 0 ? "Previous \(model.spec.shownLayout.title)" : "Next \(model.spec.shownLayout.title)")
            }
            if !model.spec.showsToday() {
                Button("Today") { onSetPeriod?(.today) }
                    .buttonStyle(.plain)
                    .font(.system(size: 11 * zoom))
                    .foregroundStyle(Color.accentColor)
                    .padding(.leading, 2)
            }
        }
    }

    @ViewBuilder private var content: some View {
        if let failure = model.failure, model.list == nil {
            quiet(failure)
        } else if let list = model.list, let span {
            // A week or a month is drawn even when it's empty: an empty week is still seven days.
            if model.spec.shownLayout == .week {
                CanvasDayWeek(span: span, list: list, events: model.events.events, zoom: zoom, onScreen: onScreen, onOpenProject: onOpenProject,
                              onOpenDay: onOpenDay, sittingCard: sittingCard, namesProjects: !model.showsOneProject)
            } else {
                CanvasMonthGrid(span: span, zoom: zoom, isQuiet: { !$0.hasPrefix(span.month ?? $0) },
                                onOpenDay: onOpenDay) { day, room in
                    CanvasDayMonthCell(sittings: CanvasTimeGrid.ordered(list.sittings.filter { $0.session == day }),
                                       events: model.events.events.on(day), day: day, room: room, zoom: zoom, readable: onScreen.finePrintReadable,
                                       namesProjects: !model.showsOneProject)
                }
            }
        } else if let list = model.list {
            // A day of meetings and nothing written is still a day to draw, on the rail.
            if list.sittings.isEmpty && list.elsewhere.isEmpty
                && (model.spec.shownLayout != .rail || railEvents.isEmpty) {
                quiet(emptyMessage)
            } else {
                ScrollView(.vertical) {
                    if model.spec.shownLayout == .rail {
                        rail(list)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(days(list), id: \.self) { day in
                                dayBlock(day, in: list)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                }
            }
        } else {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// An empty day says so quietly, the way an empty session does, and offers nothing: starting work
    /// is done in a project, not here.
    private var emptyMessage: String {
        switch model.spec.projects {
        case .board where model.boardProjects.isEmpty: return "No project cards on this canvas."
        default:
            switch model.spec.period {
            case .today: return "No work today."
            case .yesterday: return "No work yesterday."
            case .week: return "No work this week."
            case .month: return "No work this month."
            case .day: return "No work that day."
            case .sinceMeeting: return "No work since the last meeting."
            }
        }
    }

    private func quiet(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12 * zoom))
            .foregroundStyle(.tertiary)
            .multilineTextAlignment(.center)
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Days

    /// The days in the answer, newest first — each sitting's own, and each day something was finished
    /// in no sitting.
    private func days(_ list: SittingList) -> [String] {
        var days = Set(list.sittings.map(\.session))
        for item in list.elsewhere { if let day = Self.localISO(item.at) { days.insert(day) } }
        return days.sorted(by: >)
    }

    @ViewBuilder private func dayBlock(_ day: String, in list: SittingList) -> some View {
        let sittings = list.sittings.filter { $0.session == day }
        let elsewhere = list.elsewhere.filter { Self.localISO($0.at) == day }
        let aways = model.aways.filter { $0.fromDate.map(Self.isoDay) == day }
        if model.spec.period.isSpan {
            Text(Self.dayCaption(day))
                .font(.system(size: 11 * zoom, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 2)
        }
        // Focused time no session owns, on a single day only: over a week it would be noise.
        let focused = model.spec.period.isSpan ? []
            : (list.unsessioned ?? []).filter { $0.startDate.map(Self.isoDay) == day && $0.seconds >= 60 }
        // The aways between the sittings, each where it began: a sitting with no time comes first.
        ForEach(Self.interleaved(sittings, aways, focused: focused), id: \.id) { item in
            switch item {
            case .sitting(let sitting): sittingBlock(sitting)
            case .away(let away): awayBand(away)
            case .focused(let span): focusedRow(span)
            }
        }
        if !elsewhere.isEmpty { alsoFinished(elsewhere) }
    }

    // MARK: The rail

    /// One day down its time gutter (D9): each sitting at least as far below the last as the time
    /// between them, and each completion from no sitting at its own time, so a tick from the menubar at
    /// 4:02 is on the rail at 4:02. A faint line runs down the gutter's edge, which is the rail.
    /// The rail's one day, and the events on it.
    private var railDay: String? { model.range.map { CanvasDayCard.isoDay($0.start) } }
    private var railEvents: [ProjectEvent] { railDay.map { model.events.events.on($0) } ?? [] }

    private func rail(_ list: SittingList) -> some View {
        let entries = CanvasTimeGrid.railEntries(list, events: model.events.events, aways: model.aways, day: railDay)
        return CanvasRailLayout(perMinute: 0.8 * zoom, gap: 0) {
            ForEach(entries) { entry in
                Group {
                    switch entry.kind {
                    case .sitting(let sitting): sittingBlock(sitting)
                    case .done(let item): railDone(item)
                    case .event(let event): railEvent(event)
                    case .away(let away): awayBand(away)
                    }
                }
                .layoutValue(key: CanvasRailLayout.Minute.self, value: entry.minute)
            }
        }
        .background(alignment: .leading) {
            Rectangle().fill(.quaternary).frame(width: 1).padding(.leading, 4 + Self.gutter * zoom + 3.5)
        }
        .padding(.vertical, 6)
    }

    /// A completion on the rail: its time in the gutter, then what it was and where.
    private func railDone(_ item: DoneItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(Self.clock(item.at) ?? "")
                .font(.system(size: 11 * zoom).monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(width: Self.gutter * zoom, alignment: .trailing)
                .lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                TaskStatusIcon(state: item.dropped ? .dropped : .done, size: 12 * zoom)
                Text(item.text)
                    .font(.system(size: 12.5 * zoom))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                Spacer(minLength: 4)
                if !model.showsOneProject {
                    Text(item.projectName)
                        .font(.system(size: 10 * zoom))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
        }
        .padding(.leading, 4)
        .padding(.trailing, 12)
        .padding(.vertical, 3)
    }

    /// An event on the rail (C4): its start in the gutter, then a span that was scheduled, drawn unlike a
    /// sitting — an outline in its project's colour, not a block of it — with when it runs, what it's
    /// called and, on a card of several projects, whose it is. Read only: the calendar is the truth.
    private func railEvent(_ event: ProjectEvent) -> some View {
        let tint = CanvasCalendarCells.tint(event.projectColor)
        let starts = railDay.flatMap { event.startMinute(on: $0) }
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(event.isAllDay ? "All day" : starts.map { CanvasCalendarCells.clock(minute: $0) } ?? "")
                .font(.system(size: 11 * zoom).monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(width: Self.gutter * zoom, alignment: .trailing)
                .lineLimit(1)
            CanvasEventLabel(event: event, zoom: zoom, namesProject: !model.showsOneProject)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(CanvasEventShape(tint: tint, zoom: zoom))
        }
        .padding(.leading, 4)
        .padding(.trailing, 12)
        .padding(.vertical, 3)
        .help(CanvasCalendarCells.help(event, namesProject: !model.showsOneProject))
    }

    // MARK: An away

    /// A sitting or an away, in the order a day went.
    enum DayItem: Identifiable {
        case sitting(SittingEntry)
        case away(AttentionAway)
        /// Focused time in no session (docs/sessions-and-time.md E3).
        case focused(AttentionSpan)
        var id: String {
            switch self {
            case .sitting(let sitting): sitting.id
            case .away(let away): "away/\(away.from)"
            case .focused(let span): "focused/\(span.project)/\(span.start)"
            }
        }
    }

    /// The day's sittings with its aways and focused time between them by start; a sitting with no
    /// time first, as ever.
    static func interleaved(_ sittings: [SittingEntry], _ aways: [AttentionAway],
                            focused: [AttentionSpan] = []) -> [DayItem] {
        let timed = sittings.map { (at: $0.startedAt.flatMap(DoneLog.date), item: DayItem.sitting($0)) }
            + aways.map { (at: $0.fromDate, item: DayItem.away($0)) }
            + focused.map { (at: $0.startDate, item: DayItem.focused($0)) }
        return timed.enumerated().sorted { a, b in
            switch (a.element.at, b.element.at) {
            case (nil, nil): return a.offset < b.offset
            case (nil, _): return true
            case (_, nil): return false
            case (let x?, let y?): return x != y ? x < y : a.offset < b.offset
            }
        }.map(\.element.item)
    }

    /// An away between the sittings: a hatched band with its length, whose it probably was and what
    /// went on, and a click that answers it (docs/away-time.md).
    private func awayBand(_ away: AttentionAway) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(Self.clock(away.from) ?? "")
                .font(.system(size: 11 * zoom).monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(width: Self.gutter * zoom, alignment: .trailing)
                .lineLimit(1)
            Menu {
                awayAnswers(away)
            } label: {
                HStack(spacing: 6) {
                    Text("Away · \(durationLabel(away.seconds))")
                    if let suggested = away.suggested, suggested != away.project {
                        Text("\(projectTitle(fromFolderName: suggested))?").fontWeight(.medium)
                        Text("was on \(projectTitle(fromFolderName: away.project))").foregroundStyle(.tertiary)
                    } else if !model.showsOneProject {
                        Text(projectTitle(fromFolderName: away.project)).foregroundStyle(.tertiary)
                    }
                    ForEach(Array(away.evidence.prefix(2).enumerated()), id: \.offset) { _, evidence in
                        Text(evidence.isCalendar ? "▣ \(evidence.title ?? "")"
                             : "◆ \(((evidence.folder ?? "") as NSString).lastPathComponent)")
                            .foregroundStyle(evidence.isCalendar ? Color.green : Color.accentColor)
                    }
                    Spacer(minLength: 0)
                }
                .font(.system(size: 11.5 * zoom))
                .foregroundStyle(Color(nsColor: .systemOrange))
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AwayHatch(zoom: zoom))
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .disabled(onAnswerAway == nil)
            .help(AwayAnswers.evidenceLines(away).joined(separator: "\n"))
        }
        .padding(.leading, 4)
        .padding(.trailing, 12)
        .padding(.vertical, 3)
    }

    /// The same answers the menu bar offers (`AwayAnswers`), less Count and Switch: a Day card is a
    /// record, not where you are.
    @ViewBuilder private func awayAnswers(_ away: AttentionAway) -> some View {
        let offered = AwayAnswers.offered(for: away, focused: PMFiles.focusedProjectKey().flatMap(PMFiles.projectName(fromKey:)))
        ForEach(offered, id: \.self) { folder in
            Button("Count for \(AwayAnswers.title(folder))") { onAnswerAway?(away, folder, false) }
        }
        if let first = offered.first {
            Button("Count as a Session in \(AwayAnswers.title(first, limit: 30))") { onAnswerAway?(away, first, true) }
        }
        Divider()
        Button("Not Work") { onAnswerAway?(away, nil, false) }
    }

    // MARK: Focused time in no session

    /// Time a project had your attention with no session to show for it: a quiet row, not a band,
    /// whose menu makes it a session or gives it to another project (docs/sessions-and-time.md E3).
    private func focusedRow(_ span: AttentionSpan) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(Self.clock(span.start) ?? "")
                .font(.system(size: 11 * zoom).monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(width: Self.gutter * zoom, alignment: .trailing)
                .lineLimit(1)
            Menu {
                Button("Count as a Session in \(AwayAnswers.title(span.project, limit: 30))") {
                    onAnswerFocused?(span, span.project, true)
                }
                // The away answers' other projects, for time that was really someone else's.
                ForEach(Self.otherProjects(for: span), id: \.self) { folder in
                    Button("Count for \(AwayAnswers.title(folder))") { onAnswerFocused?(span, folder, false) }
                }
                Divider()
                Button("Not Work") { onAnswerFocused?(span, nil, false) }
            } label: {
                HStack(spacing: 6) {
                    Text("Focused · \(durationLabel(span.seconds)) · no session")
                    if !model.showsOneProject {
                        Text(projectTitle(fromFolderName: span.project)).foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 0)
                }
                .font(.system(size: 11.5 * zoom))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 5).fill(.quaternary.opacity(0.6)))
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .disabled(onAnswerFocused == nil)
        }
        .padding(.leading, 4)
        .padding(.trailing, 12)
        .padding(.vertical, 3)
    }

    /// Who else focused time might have been: what an away over the same stretch would offer, less
    /// the project it was already counted to.
    static func otherProjects(for span: AttentionSpan) -> [String] {
        guard let from = span.startDate, let to = span.endDate else { return [] }
        let away = AttentionAway(project: span.project, key: span.key, from: from, to: to, why: "focused")
        let focused = PMFiles.focusedProjectKey().flatMap(PMFiles.projectName(fromKey:))
        return AwayAnswers.offered(for: away, focused: focused).filter { $0 != span.project }
    }

    /// A sitting's end as its gutter says it, when it's on record a minute or more after it began
    /// (docs/sessions-and-time.md C2).
    static func endClock(_ sitting: SittingEntry) -> String? {
        guard let start = sitting.startedAt.flatMap(DoneLog.date),
              let endText = sitting.endedAt, let end = DoneLog.date(endText),
              end.timeIntervalSince(start) >= 60 else { return nil }
        return clock(endText)
    }

    // MARK: A sitting

    private func sittingBlock(_ sitting: SittingEntry) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            // The time is the sitting's handle: dragged off, it makes a card of this one sitting (D7).
            VStack(alignment: .trailing, spacing: 1) {
                Text(sitting.startTime ?? "Earlier")
                    .font(.system(size: 11 * zoom).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                // How long it ran, under when it began, and only when asked for
                // (docs/time-tracking.md D6). The rail is still not scaled by it: this says what the
                // sitting cost, and the block's height still says what it holds.
                if let kind = sitting.kind {
                    // A write no attention was on is a line, not a stretch of time (A4, H2).
                    Text(Self.kindLabel(kind))
                        .font(.system(size: 9.5 * zoom))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 0.5)
                        .background(Capsule().fill(.quaternary))
                        .lineLimit(1)
                } else if let end = Self.endClock(sitting) {
                    Text("– \(end)")
                        .font(.system(size: 9.5 * zoom).monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                if model.showsDurations, sitting.kind == nil, let seconds = sitting.seconds {
                    Text(durationLabel(seconds))
                        .font(.system(size: 9.5 * zoom).monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                // An away counted as this sitting, rather than one you sat down to.
                if sitting.counted == true {
                    Text("counted")
                        .font(.system(size: 9.5 * zoom))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 0.5)
                        .background(Capsule().fill(Color.green.opacity(0.14)))
                        .lineLimit(1)
                }
            }
            .frame(width: Self.gutter * zoom, alignment: .trailing)
            .contentShape(Rectangle())
            .ifCondition(sittingCard != nil) { view in view.onDrag { sittingCard?(sitting) ?? NSItemProvider() } }
            .help(sittingCard == nil ? "" : "Drag to make a card of this sitting")
            VStack(alignment: .leading, spacing: 3) {
                chip(sitting)
                    .ifCondition(sittingCard != nil) { view in view.onDrag { sittingCard?(sitting) ?? NSItemProvider() } }
                if sitting.kind != nil {
                    // One line: what was written, without the block a session you sat down to gets.
                    let lede = sittingLede(name: "", prose: sitting.prose)
                    let counts = CanvasDayRows.counts(sitting)
                    let line = [lede.isEmpty ? nil : lede, counts.isEmpty ? nil : counts].compactMap { $0 }
                    if !line.isEmpty {
                        Text(line.joined(separator: " · "))
                            .font(.system(size: 11.5 * zoom))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                } else if model.spec.period.isSpan {
                    // The chip already says the sitting's name, so the lede is what it says.
                    let lede = sittingLede(name: "", prose: sitting.prose)
                    if !lede.isEmpty, lede != sitting.name {
                        Text(lede)
                            .font(.system(size: 12 * zoom))
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    let counts = CanvasDayRows.counts(sitting)
                    if !counts.isEmpty {
                        Text(counts)
                            .font(.system(size: 11 * zoom))
                            .foregroundStyle(.tertiary)
                    }
                } else {
                    if !sitting.prose.isEmpty {
                        RenderedNote(prose: sitting.prose, font: .systemFont(ofSize: 12.5 * zoom),
                                     noteURL: nil, maxImageHeight: 240)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    let rows = CanvasDayRows.rows(sitting)
                    if !rows.isEmpty {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(rows) { row($0, in: sitting, among: rows) }
                        }
                        .padding(.top, sitting.prose.isEmpty ? 0 : 3)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, 4)
        .padding(.trailing, 12)
        .padding(.vertical, sitting.kind == nil ? 6 : 3)
    }

    /// The gutter tag for a sitting no attention was on.
    static func kindLabel(_ kind: SittingEntry.Kind) -> String {
        switch kind {
        case .capture: "Capture"
        case .agent: "Agent"
        }
    }

    /// The project chip (views.md rule 3): its icon, else its colour as a dot, then its name — and the
    /// sitting's own name after it, and *now* on one still going.
    ///
    /// On a card of one project, the sitting's own name alone, in the project's place: the project is
    /// the card's, and a sitting with no name is "Session", so the row still has a head to drag by.
    @ViewBuilder
    private func chip(_ sitting: SittingEntry) -> some View {
        if model.showsOneProject {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(sitting.name.isEmpty ? "Session" : sitting.name)
                    .font(.system(size: 12 * zoom, weight: .semibold))
                    .foregroundStyle(sitting.name.isEmpty ? .secondary : .primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if sitting.isCurrent { nowBadge }
            }
        } else {
            projectChip(sitting)
        }
    }

    private var nowBadge: some View {
        Text("now")
            .font(.system(size: 10 * zoom, weight: .medium))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.accentColor.opacity(0.12)))
    }

    private func projectChip(_ sitting: SittingEntry) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Button { onOpenProject(sitting.projectFolder) } label: {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    CanvasProjectMark(color: sitting.projectColor, icon: sitting.projectIcon, zoom: zoom)
                    Text(sitting.projectName)
                        .font(.system(size: 12 * zoom, weight: .semibold))
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Go to \(sitting.projectName)")
            if !sitting.name.isEmpty {
                Text(sitting.name)
                    .font(.system(size: 12 * zoom))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if sitting.isCurrent { nowBadge }
        }
    }

    // MARK: Rows

    private func row(_ row: CanvasDayRow, in sitting: SittingEntry, among rows: [CanvasDayRow]) -> some View {
        let state = model.pending[CanvasDayRows.key(row, in: sitting)] ?? row.state
        let order = rows.map(\.id)
        let acts = onAct == nil ? [] : CanvasDayAction.offered(for: row, in: sitting)
        return CanvasViewRow(
            row: row, state: state,
            isSelected: model.selection.contains(row.id, in: sitting.id),
            isEngaged: model.isEngaged, zoom: zoom,
            // The box ticks and unticks that row alone; the selection is the menu's.
            toggle: acts.contains(.complete) ? .complete : acts.contains(.reopen) ? .reopen : nil,
            onToggle: { perform(state == .open ? .complete : .reopen, [row], in: sitting) },
            isEditing: editing == row.id, draft: $draft,
            onSubmitEdit: {
                onAct?(.edit(draft), [row], sitting)
                editing = nil
            },
            onCancelEdit: { editing = nil },
            onOpenProject: onOpenProject,
            onHover: { hover.set(Self.hoverKey(row.id, sitting.id), inside: $0) },
            // `clickCount` rather than a double-tap gesture, which would hold every single click for the
            // double-click interval — the project card's reason, and its gesture: the first click
            // selects, the second opens (focus an open task, retype a closed one or with ⌥).
            onClick: {
                guard onAct != nil, editing == nil else { return }
                if NSApp.currentEvent?.clickCount == 2 {
                    if NSEvent.modifierFlags.contains(.option) || state != .open { beginEditing(row) }
                    else { perform(.focus, [row], in: sitting) }
                } else {
                    model.selection.click(row.id, in: sitting.id, modifiers: NSEvent.modifierFlags, order: order)
                }
            },
            // A task dragged off is its markdown, and lands as a text card — what a task dragged off a
            // project card does. The selection goes with it when the row is in it.
            drag: {
                NSItemProvider(object: CanvasDayRows.markdown(targets(row, in: sitting, among: rows)) as NSString)
            },
            trailing: {
                if let origin = row.origin {
                    Text(row.pickedUp ? "\(origin) · picked up" : origin)
                        .font(.system(size: 10 * zoom))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                        .fixedSize()
                }
            },
            menu: { menu(row, in: sitting, among: rows) })
    }

    /// The rows a command on `row` acts on, in the order they're drawn: the selection when the row is in
    /// it, else the row alone (Finder's rule, and `RowSelection.targets`).
    private func targets(_ row: CanvasDayRow, in sitting: SittingEntry, among rows: [CanvasDayRow]) -> [CanvasDayRow] {
        let ids = model.selection.targets(clicked: row.id, in: sitting.id)
        return rows.filter { ids.contains($0.id) }
    }

    /// The project card's menu for a row or a selection, as far as rows alone can answer it, and Go to
    /// Project. Counts say how many rows each item touches, when that's more than one.
    @ViewBuilder
    private func menu(_ row: CanvasDayRow, in sitting: SittingEntry, among rows: [CanvasDayRow]) -> some View {
        let scope = targets(row, in: sitting, among: rows)
        if onAct != nil {
            let acts = CanvasDayAction.offered(for: scope, in: sitting)
            ForEach(acts, id: \.title) { act in
                Button { perform(act, scope, in: sitting) } label: {
                    Label(act.title(count: act.count(of: scope, among: rows)), systemImage: act.symbol)
                }
            }
            if scope.count == 1, row.ref != nil {
                Button { beginEditing(row) } label: {
                    Label(CanvasDayAction.edit("").title, systemImage: CanvasDayAction.edit("").symbol)
                }
            }
            if !acts.isEmpty { Divider() }
        }
        Button { TaskPasteboard.copy(markdown: CanvasDayRows.markdown(scope)) } label: {
            Label(scope.count > 1 ? "Copy \(scope.count) Tasks" : "Copy", systemImage: "doc.on.doc")
        }
        Divider()
        Button { onOpenProject(sitting.projectFolder) } label: {
            Label("Go to \(sitting.projectName)", systemImage: "arrow.turn.down.right")
        }
    }

    private func beginEditing(_ row: CanvasDayRow) {
        guard row.ref != nil else { return }
        draft = row.text
        editing = row.id
    }

    /// Act, drawing the rows as they're about to be where that's certain.
    private func perform(_ act: CanvasDayAction, _ rows: [CanvasDayRow], in sitting: SittingEntry) {
        for row in rows {
            let key = CanvasDayRows.key(row, in: sitting)
            switch act {
            case .complete where row.state == .open: model.expect(.done, for: key)
            case .reopen where row.state != .open: model.expect(.open, for: key)
            case .drop where row.state == .open: model.expect(.dropped, for: key)
            default: break
            }
        }
        onAct?(act, rows, sitting)
    }

    // MARK: Also finished

    /// Completions that fell in no sitting — a tick from the menubar in a project you never sat down to.
    /// Each carries its project and its time.
    private func alsoFinished(_ items: [DoneItem]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Also finished")
                .font(.system(size: 11 * zoom))
                .foregroundStyle(.tertiary)
                .padding(.bottom, 1)
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    TaskStatusIcon(state: item.dropped ? .dropped : .done, size: 12 * zoom)
                    Text(item.text)
                        .font(.system(size: 12.5 * zoom))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutPriority(1)
                    Spacer(minLength: 4)
                    Text([model.showsOneProject ? nil : item.projectName, Self.clock(item.at)]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 10 * zoom))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
        }
        .padding(.leading, 12 + Self.gutter * zoom - 8)
        .padding(.trailing, 12)
        .padding(.vertical, 6)
    }

    // MARK: Dates

    private static let isoInstant: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// The local day a date falls on, as `YYYY-MM-DD`.
    static func isoDay(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    /// The local day an instant fell on, as `YYYY-MM-DD`.
    static func localISO(_ instant: String) -> String? {
        guard let date = isoInstant.date(from: instant) else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    static func clock(_ instant: String) -> String? {
        guard let date = isoInstant.date(from: instant) else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "h:mm a"
        return f.string(from: date)
    }

    /// A week's caption for one of its days: "Thu, Sep 17".
    static func dayCaption(_ iso: String) -> String {
        let reader = DateFormatter()
        reader.locale = Locale(identifier: "en_US_POSIX")
        reader.dateFormat = "yyyy-MM-dd"
        guard let date = reader.date(from: iso) else { return iso }
        let f = DateFormatter()
        f.dateFormat = "EEE, MMM d"
        return f.string(from: date)
    }
}

/// The hatching an away is drawn with: diagonal stripes in the away's orange, under a dashed leading
/// edge, so it reads as time missing from the day rather than a block of it.
private struct AwayHatch: View {
    var zoom: Double

    var body: some View {
        let tint = Color(nsColor: .systemOrange)
        ZStack(alignment: .leading) {
            Canvas { context, size in
                let step = 9 * zoom
                var x = -size.height
                while x < size.width {
                    var stripe = Path()
                    stripe.move(to: CGPoint(x: x, y: size.height))
                    stripe.addLine(to: CGPoint(x: x + size.height, y: 0))
                    context.stroke(stripe, with: .color(tint.opacity(0.16)), lineWidth: 3 * zoom)
                    x += step
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 5 * zoom))
            Rectangle()
                .fill(tint.opacity(0.55))
                .frame(width: 2)
                .mask(VStack(spacing: 2) { ForEach(0..<40, id: \.self) { _ in Rectangle().frame(height: 3) } })
        }
    }
}
