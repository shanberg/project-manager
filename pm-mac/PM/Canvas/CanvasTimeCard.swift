import AppKit
import PmLib
import SwiftUI

// MARK: - The model

/// The report a Time card draws (docs/time-tracking.md D7, docs/views.md D1): how long each project had
/// your attention over a period, and what came of it.
///
/// **Its own query**, `time.spent`, as every view reads the contract's answer rather than the app's
/// own arithmetic. Polled on the same cadence as the Day card, since it is answering about the same
/// stretch of the same day — and the open span grows while you sit there.
@MainActor
@Observable
final class CanvasTimeModel {
    private(set) var report: TimeSpentReport?
    /// The period's aways nobody has answered (docs/away-time.md), oldest first.
    private(set) var aways: [AttentionAway] = []
    private(set) var range: DoneRange?
    private(set) var failure: String?
    /// The same answer as markdown, for Copy as Text (views.md D10).
    private(set) var text: String?

    var spec: CanvasViewSpec { didSet { if spec != oldValue { reload() } } }
    var boardProjects: [String] = [] {
        didSet { if boardProjects != oldValue, spec.projects == .board { reload() } }
    }
    @ObservationIgnored var onChange: (() -> Void)?

    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private let queue = DispatchQueue(label: "com.stuarthanberg.pm.timeview", qos: .utility)
    @ObservationIgnored private var generation = 0
    /// Whether a look is under way, and whether another was asked for meanwhile (`reload`).
    @ObservationIgnored private var inFlight = false
    @ObservationIgnored private var again = false

    /// How often the card looks again. The Day card's, for the same reason: the span you are in now is
    /// still running, and a card that said 40m an hour ago is wrong rather than stale.
    static let interval: TimeInterval = 20

    init(spec: CanvasViewSpec) {
        self.spec = spec
    }

    /// A model holding an answer already in hand, which never looks: for drawing the card in a test.
    init(spec: CanvasViewSpec, showing report: TimeSpentReport, aways: [AttentionAway] = [],
         for range: DoneRange) {
        self.spec = spec
        self.report = report
        self.aways = aways
        self.range = range
    }

    func start() {
        reload()
        guard timer == nil else { return }
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        timer.tolerance = Self.interval / 4
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        again = false
    }

    var summary: String { report.map(CanvasTimeRows.summary) ?? "" }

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
        let projects: [String]?
        switch spec.projects {
        case .everything: projects = nil
        case .board: projects = boardProjects
        case .named(let names): projects = names
        }
        queue.async { [weak self] in
            let result = Result { () throws -> (DoneRange, TimeSpentReport, [AttentionAway]) in
                let range = try spec.period.range()
                // An empty board asks about no projects, and the answer to that is nothing.
                if projects?.isEmpty == true { return (range, TimeSpentReport(), []) }
                return (range, try timeSpent(in: range, projects: projects),
                        try attentionAways(in: range, projects: projects))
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
                case .success(let (range, report, aways)):
                    self.failure = nil
                    if range != self.range { self.range = range }
                    if report != self.report { self.report = report }
                    if aways != self.aways { self.aways = aways }
                    self.text = ViewMarkdown.time(report)
                case .failure(let error):
                    self.failure = String(describing: error)
                }
                self.onChange?()
            }
        }
    }
}

// MARK: - The card

/// A Time card: where the day (or the week) went, longest first, each project with how long it had your
/// attention and what came of it.
///
/// Its rows are projects, as the Projects card's are — a click goes there, a drag makes the project's
/// card. What it adds is the one thing no other card says: the cost.
///
/// **A bar, not a chart.** The rows are already sorted by length, so the bar is saying what the order
/// says, more quickly. Anything more — a pie, a stacked day, a rail scaled by duration — is the
/// timesheet views.md D5 refused, and it is refused here too.
struct CanvasTimeCard: View {
    let model: CanvasTimeModel
    var zoom: Double = 1
    var onOpenProject: (String) -> Void = { _ in }
    /// The card a row dragged off this one makes. Nil: rows don't drag.
    var projectCard: ((TimeSpentItem) -> NSItemProvider?)?
    /// Answer for some stretches: they were this project's (a folder), or weren't work (nil); and
    /// whether to write the one away as a sitting too.
    var onAnswer: ([CanvasTimeStretch], String?, Bool) -> Void = { _, _, _ in }
    /// Another project's link that was in front during a span, and whose it is (`BrowserWatch`). Nil:
    /// no marks.
    var spanHint: ((AttentionSpan) -> (label: String, project: String)?)?

    /// The stretches picked, by `CanvasTimeStretch.key` — the aways, and the spans of any project
    /// that's open. Answers act on all of them at once (docs/away-time.md).
    @State private var selection = RowSelection()
    /// The projects showing the spans their time is made of.
    @State private var expanded: Set<String> = []
    /// Whether the aways more than a week old are shown, or folded under "Older (n)".
    @State private var showsOlder = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            content
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                // The card's name, not the period — the caption below already says which span, and
                // "Today" over "Today · Tue, Sep 22" was saying it twice.
                Text("Time")
                    .font(.system(size: 13 * zoom, weight: .semibold))
                Spacer(minLength: 4)
                Text(model.report == nil ? "" : model.summary)
                    .font(.system(size: 11 * zoom))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if let range = model.range {
                Text(model.spec.caption(for: range))
                    .font(.system(size: 11 * zoom))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    @ViewBuilder private var content: some View {
        if let failure = model.failure, model.report == nil {
            quiet(failure)
        } else if let report = model.report {
            let (tracked, untracked) = CanvasTimeRows.split(report)
            if tracked.isEmpty, untracked.isEmpty, model.aways.isEmpty {
                quiet(model.spec.projects == .board && model.boardProjects.isEmpty
                      ? "No project cards on this board." : "No time on record.")
            } else {
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(tracked, id: \.projectFolder) { project in
                            row(project, among: tracked)
                            if expanded.contains(project.projectFolder) {
                                // Its sessions, each with the spans it owns, then the time in none
                                // (docs/sessions-and-time.md E6). A report from before sessions came
                                // with it has the spans alone.
                                if project.sessions.isEmpty {
                                    ForEach(project.spans.map(CanvasTimeStretch.span), id: \.key) { span in
                                        stretchRow(span).padding(.leading, 18 * zoom)
                                    }
                                } else {
                                    ForEach(Array(project.sessions.enumerated()), id: \.offset) { _, session in
                                        sessionRow(session).padding(.leading, 18 * zoom)
                                        ForEach(session.spans.map(CanvasTimeStretch.span), id: \.key) { span in
                                            stretchRow(span).padding(.leading, 30 * zoom)
                                        }
                                    }
                                }
                            }
                        }
                        if !model.aways.isEmpty { awaySection }
                        if !untracked.isEmpty { section(untracked) }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }
            }
        } else {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func quiet(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12 * zoom))
            .foregroundStyle(.tertiary)
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The projects that were worked in without PM being told you were there.
    private func section(_ projects: [TimeSpentItem]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("No time on record")
                .font(.system(size: 11 * zoom, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.top, 8)
                .padding(.bottom, 2)
            ForEach(projects, id: \.projectFolder) { row($0, among: []) }
        }
    }

    private func row(_ project: TimeSpentItem, among all: [TimeSpentItem]) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 2) {
            disclosure(project)
            projectButton(project, among: all)
        }
    }

    /// A session under its project: when it ran, what it was about, and how long. Not selectable: its
    /// spans under it are what can be answered for.
    private func sessionRow(_ session: TimeSpentSession) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(sessionLabel(session))
                .font(.system(size: 11.5 * zoom, weight: .medium))
                .lineLimit(1)
            Spacer(minLength: 4)
            if session.seconds > 0 {
                Text(durationLabel(session.seconds))
                    .font(.system(size: 11 * zoom, weight: .medium).monospacedDigit())
                    .fixedSize()
            }
        }
        .foregroundStyle(session.session == nil ? HierarchicalShapeStyle.secondary : .primary)
        .padding(.top, 4)
        .padding(.bottom, 1)
        .padding(.horizontal, 6)
    }

    /// "9:10 – 10:45 AM · Week in review", or "No Session" for the time in none.
    private func sessionLabel(_ session: TimeSpentSession) -> String {
        guard session.session != nil else { return "No Session" }
        var when = session.startTime ?? "Earlier"
        if let from = session.startedAt.flatMap(DoneLog.date), let to = session.endedAt.flatMap(DoneLog.date),
           to.timeIntervalSince(from) >= 60 {
            let formatter = DateIntervalFormatter()
            formatter.timeStyle = .short
            formatter.dateStyle = .none
            when = formatter.string(from: from, to: to)
        }
        return session.lede.isEmpty ? when : "\(when) · \(session.lede.components(separatedBy: "\n").first ?? "")"
    }

    /// Opens a project row onto the spans its time is made of, which are what can be moved.
    @ViewBuilder private func disclosure(_ project: TimeSpentItem) -> some View {
        let open = expanded.contains(project.projectFolder)
        if project.spans.isEmpty {
            Color.clear.frame(width: 12 * zoom, height: 1)
        } else {
            Button {
                if open { expanded.remove(project.projectFolder) } else { expanded.insert(project.projectFolder) }
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9 * zoom, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(open ? 90 : 0))
                    .frame(width: 12 * zoom)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(open ? "Hide Sessions" : "Show Sessions")
        }
    }

    private func projectButton(_ project: TimeSpentItem, among all: [TimeSpentItem]) -> some View {
        let share = CanvasTimeRows.share(project, of: all)
        return Button { onOpenProject(project.projectFolder) } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    CanvasProjectMark(color: project.projectColor, icon: project.projectIcon, zoom: zoom)
                    Text(project.projectName)
                        .font(.system(size: 12.5 * zoom))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if project.seconds > 0 {
                        Text(durationLabel(project.seconds))
                            .font(.system(size: 12 * zoom, weight: .medium).monospacedDigit())
                            .fixedSize()
                    }
                }
                if share > 0 {
                    GeometryReader { geometry in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.quaternary)
                            Capsule()
                                .fill(CanvasCalendarCells.tint(project.projectColor))
                                .frame(width: max(2, geometry.size.width * share))
                        }
                    }
                    .frame(height: 3 * zoom)
                }
                let came = ViewMarkdown.changes(project)
                if !came.isEmpty || project.inferred || project.counted {
                    HStack(spacing: 5) {
                        if !came.isEmpty {
                            Text(came)
                                .font(.system(size: 10.5 * zoom))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                        // Beside the number it qualifies, never in a legend at the foot of the card
                        // (docs/time-tracking.md D4).
                        if project.inferred { mark("estimated") }
                        if project.counted { mark("counted") }
                    }
                }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(helpText(project))
        .ifCondition(projectCard != nil) { view in view.onDrag { projectCard?(project) ?? NSItemProvider() } }
        .contextMenu {
            Button { onOpenProject(project.projectFolder) } label: {
                Label("Go to \(project.projectName)", systemImage: "arrow.turn.down.right")
            }
            Button { TaskPasteboard.copy(markdown: "[[\(project.projectFolder)]]") } label: {
                Label("Copy Link", systemImage: "link")
            }
        }
    }

    /// How a number was arrived at, beside the number (docs/time-tracking.md D4).
    private func mark(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9.5 * zoom))
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 4)
            .padding(.vertical, 0.5)
            .background(Capsule().fill(.quaternary))
    }

    // MARK: Stretches — aways and spans, answered for (docs/away-time.md)

    private var awaySection: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Away")
                .font(.system(size: 11 * zoom, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.top, 8)
                .padding(.bottom, 2)
            ForEach(recentAways.map(CanvasTimeStretch.away), id: \.key) { stretchRow($0) }
            if !olderAways.isEmpty {
                // Unanswered and a week old: still there to answer, but not asking any more.
                Button {
                    showsOlder.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: showsOlder ? "chevron.down" : "chevron.right")
                            .font(.system(size: 8 * zoom, weight: .semibold))
                        Text("Older (\(olderAways.count))")
                    }
                    .font(.system(size: 11 * zoom))
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 3)
                    .padding(.horizontal, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if showsOlder {
                    ForEach(olderAways.map(CanvasTimeStretch.away), id: \.key) { stretchRow($0) }
                }
            }
        }
    }

    /// The aways that began in the last week, and the ones before — folded (docs/away-time.md).
    private var recentAways: [AttentionAway] { model.aways.filter { !Self.isOlder($0) } }
    private var olderAways: [AttentionAway] { model.aways.filter(Self.isOlder) }

    private static func isOlder(_ away: AttentionAway) -> Bool {
        guard let from = away.fromDate else { return false }
        return from < Date().addingTimeInterval(-7 * 86_400)
    }

    /// Every stretch row in the order the card draws them — what a ⇧-click ranges over.
    private var stretches: [CanvasTimeStretch] {
        guard let report = model.report else { return [] }
        let spans = CanvasTimeRows.split(report).tracked
            .filter { expanded.contains($0.projectFolder) }
            .flatMap { project in
                (project.sessions.isEmpty ? project.spans : project.sessions.flatMap(\.spans))
                    .map(CanvasTimeStretch.span)
            }
        return spans + (recentAways + (showsOlder ? olderAways : [])).map(CanvasTimeStretch.away)
    }

    /// One stretch: when, and how long. An away also says what it interrupted; a span, how sure it is.
    private func stretchRow(_ stretch: CanvasTimeStretch) -> some View {
        let picked = selection.contains(stretch.key)
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(timeLabel(stretch))
                .font(.system(size: 11.5 * zoom).monospacedDigit())
                .lineLimit(1)
            if case .away(let away) = stretch {
                // The evidence's project when it names another, with the one interrupted after it.
                if let suggested = away.suggested, suggested != away.project {
                    Text("\(title(of: suggested))?")
                        .font(.system(size: 11 * zoom))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text("was on \(title(of: away.project))")
                        .font(.system(size: 11 * zoom))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                } else {
                    Text(title(of: away.project))
                        .font(.system(size: 11 * zoom))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                ForEach(Array(away.evidence.prefix(2).enumerated()), id: \.offset) { _, evidence in
                    evidenceChip(evidence)
                }
            }
            Spacer(minLength: 4)
            if case .span(let span) = stretch, let hint = spanHint?(span) {
                // Five minutes or more of another project's page while this was counted here.
                HStack(spacing: 3) {
                    Image(systemName: "safari").font(.system(size: 8.5 * zoom))
                    Text("\(hint.label) · \(title(of: hint.project))?").lineLimit(1)
                }
                .font(.system(size: 10 * zoom))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 5)
                .padding(.vertical, 0.5)
                .background(Capsule().fill(Color.accentColor.opacity(0.12)))
            }
            if case .span(let span) = stretch {
                if span.basis == .inferred { mark("estimated") }
                if span.basis == .counted { mark("counted") }
            }
            Text(durationLabel(stretch.seconds))
                .font(.system(size: 11 * zoom).monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize()
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 6)
        .background(RoundedRectangle(cornerRadius: 5).fill(picked ? Color.accentColor.opacity(0.18) : .clear))
        // The whole padded row takes the click, so it lands where the highlight is drawn.
        .contentShape(Rectangle())
        .onTapGesture {
            selection.click(stretch.key, modifiers: NSEvent.modifierFlags, in: stretches.map(\.key))
        }
        .contextMenu { answers(for: targets(of: stretch)) }
    }

    /// What went on during an away, small: "◆ Claude Code" with its folder, or "▣" and a meeting.
    private func evidenceChip(_ evidence: AwayEvidence) -> some View {
        let calendar = evidence.isCalendar
        let text = calendar ? (evidence.title ?? "") : ((evidence.folder ?? "") as NSString).lastPathComponent
        return HStack(spacing: 3) {
            Image(systemName: calendar ? "calendar" : "sparkle")
                .font(.system(size: 8.5 * zoom))
            Text(text).lineLimit(1)
        }
        .font(.system(size: 10 * zoom))
        .foregroundStyle(calendar ? Color.green : Color.accentColor)
        .padding(.horizontal, 5)
        .padding(.vertical, 0.5)
        .background(Capsule().fill((calendar ? Color.green : Color.accentColor).opacity(0.12)))
        .help(calendar ? "Calendar: \(evidence.title ?? "")" : "Claude Code in \(evidence.folder ?? "") for \(evidence.minutes)m")
    }

    /// What a right-click acts on: the selection when the row is in it, the row alone when it isn't —
    /// the Finder's rule.
    private func targets(of stretch: CanvasTimeStretch) -> [CanvasTimeStretch] {
        guard selection.contains(stretch.key) else { return [stretch] }
        return stretches.filter { selection.contains($0.key) }
    }

    @ViewBuilder private func answers(for picked: [CanvasTimeStretch]) -> some View {
        let offered = CanvasTimeAnswers.offered(for: picked,
                                                candidates: model.report?.projects.map(\.projectFolder) ?? [],
                                                hinted: sharedHint(of: picked))
        if let suggested = offered.suggested {
            Button(offered.countTitle(for: title(of: suggested))) { answer(picked, suggested) }
            if offered.canBeSitting {
                Button(offered.sittingTitle(for: title(of: suggested))) { answer(picked, suggested, sitting: true) }
            }
        }
        if !offered.projects.isEmpty {
            Menu(offered.countSubmenuTitle) {
                ForEach(offered.projects, id: \.self) { folder in
                    Button(title(of: folder)) { answer(picked, folder) }
                }
            }
        }
        Divider()
        Button(offered.notWorkTitle) { answer(picked, nil) }
    }

    /// The project every picked span's hint names, when they agree.
    private func sharedHint(of picked: [CanvasTimeStretch]) -> String? {
        let hints = picked.map { stretch -> String? in
            if case .span(let span) = stretch { return spanHint?(span)?.project } else { return nil }
        }
        guard let first = hints.first ?? nil, hints.allSatisfy({ $0 == first }) else { return nil }
        return first
    }

    private func answer(_ picked: [CanvasTimeStretch], _ project: String?, sitting: Bool = false) {
        selection = RowSelection()
        onAnswer(picked, project, sitting)
    }

    /// A project by title, never code — the one the report prints when it has it.
    private func title(of folder: String) -> String {
        model.report?.projects.first { $0.projectFolder == folder }?.projectName
            ?? projectTitle(fromFolderName: folder)
    }

    /// "12:05 – 12:35 PM", with the day as well on a card covering more than one.
    private func timeLabel(_ stretch: CanvasTimeStretch) -> String {
        guard let from = DoneLog.date(stretch.from), let to = DoneLog.date(stretch.to) else { return "" }
        let formatter = DateIntervalFormatter()
        formatter.timeStyle = .short
        let oneDay = model.range.map { $0.end.timeIntervalSince($0.start) <= 86_400 } ?? true
        formatter.dateStyle = oneDay ? .none : .short
        return formatter.string(from: from, to: to)
    }

    /// What the row can say that it hasn't room for: how the time was made up, and how sure it is.
    private func helpText(_ project: TimeSpentItem) -> String {
        guard project.seconds > 0 else { return "Go to \(project.projectName)" }
        let spans = project.spans.count
        var text = "\(durationLabel(project.seconds)) over \(spans) span\(spans == 1 ? "" : "s")"
        if project.inferred {
            text += " — some of it worked out from what was written rather than recorded, so it may be over."
        }
        return text
    }
}
