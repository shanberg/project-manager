import XCTest
import Foundation
@testable import PmLib

/// How a log of edges becomes spans of time. See docs/time-tracking.md D3 and D4.
final class AttentionLogTests: XCTestCase {

    // MARK: Building a log

    private let day = DateComponents(year: 2026, month: 9, day: 22)

    /// `9:00` on the test's day, in the machine's zone — the clock the assertions are written in.
    private func at(_ hour: Int, _ minute: Int = 0, calendar: Calendar = .current) -> Date {
        var parts = day
        parts.hour = hour
        parts.minute = minute
        return calendar.date(from: parts)!
    }

    private func began(_ project: String, _ when: Date, task: String? = nil) -> AttentionEvent {
        AttentionEvent(at: DoneLog.timestamp(when), event: .began, project: project,
                       key: "/PARA/active:\(project)", task: task)
    }

    private func ended(_ project: String, _ when: Date) -> AttentionEvent {
        AttentionEvent(at: DoneLog.timestamp(when), event: .ended, project: project,
                       key: "/PARA/active:\(project)")
    }

    private func minutes(_ span: AttentionSpan) -> Int { Int((span.seconds / 60).rounded()) }

    // MARK: A span with both its edges

    func testAMeasuredSpanIsWhatTheLogSays() {
        let spans = AttentionLog.spans(from: [began("W-1", at(9)), ended("W-1", at(10, 30))],
                                       now: at(12))
        XCTAssertEqual(spans.count, 1)
        XCTAssertEqual(spans.first?.basis, .measured)
        XCTAssertEqual(minutes(spans[0]), 90)
        XCTAssertEqual(spans.first?.project, "W-1")
    }

    /// One project at a time: arriving somewhere is leaving wherever you were.
    func testABeganEndsTheSpanBeforeIt() {
        let spans = AttentionLog.spans(from: [began("W-1", at(9)), began("W-2", at(9, 40))],
                                       evidence: ["W-1": [at(9, 35)]], now: at(12))
        XCTAssertEqual(spans.count, 2)
        XCTAssertEqual(spans[0].project, "W-1")
        XCTAssertEqual(minutes(spans[0]), 35, "closed by the evidence inside it, not by the next began")
        XCTAssertEqual(spans[0].basis, .inferred)
        XCTAssertEqual(spans[1].project, "W-2")
    }

    /// An `ended` naming a project that isn't the open one — Folio closing a span a later `began` from
    /// another surface already superseded. It bounds the open span without measuring it.
    func testAStaleEndedBoundsButDoesNotMeasure() {
        let spans = AttentionLog.spans(from: [began("W-1", at(9)), ended("W-2", at(9, 30))],
                                       now: at(12))
        XCTAssertEqual(spans.count, 1)
        XCTAssertEqual(spans[0].basis, .inferred)
        XCTAssertEqual(minutes(spans[0]), 30, "bounded by the edge all the same")
    }

    // MARK: Closing a span nothing closed (D4)

    /// The case the whole rule exists for: focus lands in the morning and moves at five, and that is
    /// not eight hours.
    func testAnUnclosedSpanRunsToTheLastEvidenceInIt() {
        let spans = AttentionLog.spans(from: [began("W-1", at(9)), began("W-2", at(17))],
                                       evidence: ["W-1": [at(9, 10), at(9, 20), at(16, 55)]],
                                       now: at(18))
        XCTAssertEqual(minutes(spans[0]), 475, "the latest evidence inside it, not the first")
        XCTAssertEqual(spans[0].basis, .inferred)
    }

    /// Proof beats the cap: a write at 11:40 says you were still there at 11:40.
    func testEvidenceBeyondTheCapIsCreditedInFull() {
        let spans = AttentionLog.spans(from: [began("W-1", at(9))],
                                       evidence: ["W-1": [at(11, 40)]], now: at(18))
        XCTAssertEqual(minutes(spans[0]), 160)
    }

    /// With nothing on record, an hour of the benefit of the doubt and no more.
    func testAnUnwitnessedSpanIsWorthTheCap() {
        let spans = AttentionLog.spans(from: [began("W-1", at(9)), began("W-2", at(17))], now: at(18))
        XCTAssertEqual(minutes(spans[0]), 60)
        XCTAssertEqual(spans[0].basis, .inferred)
    }

    /// Never past where attention demonstrably went elsewhere.
    func testAnInferredSpanIsClampedToTheNextEdge() {
        let spans = AttentionLog.spans(from: [began("W-1", at(9)), began("W-2", at(9, 20))],
                                       evidence: ["W-1": [at(9, 10), at(15, 0)]], now: at(18))
        XCTAssertEqual(minutes(spans[0]), 10, "the 15:00 write was in another project's time")
    }

    /// Evidence for one project says nothing about another's span.
    func testEvidenceIsPerProject() {
        let spans = AttentionLog.spans(from: [began("W-1", at(9)), began("W-2", at(17))],
                                       evidence: ["W-2": [at(9, 30)]], now: at(18))
        XCTAssertEqual(minutes(spans[0]), 60, "W-2's evidence doesn't extend W-1")
    }

    /// The span still running is bounded by the moment it's read, so a report for a past day doesn't
    /// grow every time anybody asks for it.
    func testTheOpenSpanStopsAtNow() {
        let spans = AttentionLog.spans(from: [began("W-1", at(9))],
                                       evidence: ["W-1": [at(9, 50)]], now: at(9, 30))
        XCTAssertEqual(minutes(spans[0]), 30)
    }

    func testASpanWithNothingAfterItsStartIsNotDrawn() {
        XCTAssertEqual(AttentionLog.spans(from: [began("W-1", at(9))], now: at(9)).count, 0)
    }

    // MARK: Days

    /// A day's total is a day's: a stretch across midnight is split, and each half keeps its basis.
    func testASpanAcrossMidnightIsSplit() {
        let start = at(23, 40)
        let end = at(23, 40).addingTimeInterval(50 * 60)   // 00:30 the next day
        let span = AttentionSpan(project: "W-1", key: "k", task: nil, start: start, end: end,
                                 basis: .measured)
        let split = AttentionLog.splittingAtMidnight([span])
        XCTAssertEqual(split.count, 2)
        XCTAssertEqual(minutes(split[0]), 20)
        XCTAssertEqual(minutes(split[1]), 30)
        XCTAssertEqual(split.map(\.basis), [.measured, .measured])
    }

    func testASpanInsideOneDayIsLeftAlone() {
        let span = AttentionSpan(project: "W-1", key: "k", task: nil, start: at(9), end: at(10),
                                 basis: .measured)
        XCTAssertEqual(AttentionLog.splittingAtMidnight([span]), [span])
    }

    /// Clipped rather than dropped: work that began at 23:50 on Monday is ten minutes of Monday.
    func testASpanStraddlingTheRangeIsClippedToIt() throws {
        let calendar = Calendar.current
        let range = try DoneRange.resolve(period: "today", since: nil, until: nil, now: at(12),
                                          calendar: calendar)
        let before = AttentionSpan(project: "W-1", key: "k", task: nil,
                                   start: at(0).addingTimeInterval(-20 * 60), end: at(0, 10),
                                   basis: .measured)
        let clipped = AttentionLog.clipped([before], to: range)
        XCTAssertEqual(clipped.count, 1)
        XCTAssertEqual(minutes(clipped[0]), 10)
    }

    func testASpanWhollyOutsideTheRangeIsDropped() throws {
        let range = try DoneRange.resolve(period: "today", since: nil, until: nil, now: at(12))
        let before = AttentionSpan(project: "W-1", key: "k", task: nil,
                                   start: at(0).addingTimeInterval(-60 * 60),
                                   end: at(0).addingTimeInterval(-30 * 60), basis: .measured)
        XCTAssertEqual(AttentionLog.clipped([before], to: range), [])
    }

    // MARK: The report

    private func span(_ project: String, _ from: Date, _ to: Date,
                      _ basis: AttentionSpan.Basis = .measured) -> AttentionSpan {
        AttentionSpan(project: project, key: "/PARA/active:\(project)", task: nil,
                      start: from, end: to, basis: basis)
    }

    func testTheReportIsLongestFirstAndTotalsEverything() {
        let report = tallying(spans: [span("W-1", at(9), at(9, 40)),
                                      span("W-2", at(10), at(12)),
                                      span("W-1", at(13), at(14, 30))],
                              sittings: SittingList(), named: [:])
        XCTAssertEqual(report.projects.map(\.projectFolder), ["W-1", "W-2"])
        XCTAssertEqual(Int(report.projects[0].seconds / 60), 130, "both of W-1's spans")
        XCTAssertEqual(Int(report.seconds / 60), 250)
        XCTAssertEqual(report.projects[0].spans.count, 2)
    }

    /// One guessed span makes the project's total a guess, and the report has to say so.
    func testOneInferredSpanMarksTheProject() {
        let report = tallying(spans: [span("W-1", at(9), at(10)),
                                      span("W-1", at(11), at(12), .inferred)],
                              sittings: SittingList(), named: [:])
        XCTAssertTrue(report.projects[0].inferred)
    }

    func testAMeasuredProjectIsNotMarked() {
        let report = tallying(spans: [span("W-1", at(9), at(10))], sittings: SittingList(), named: [:])
        XCTAssertFalse(report.projects[0].inferred)
    }

    // MARK: Saying how long

    func testDurationsReadInMinutesAndHours() {
        XCTAssertEqual(durationLabel(0), "<1m")
        XCTAssertEqual(durationLabel(20), "<1m")
        XCTAssertEqual(durationLabel(40 * 60), "40m")
        XCTAssertEqual(durationLabel(60 * 60), "1h")
        XCTAssertEqual(durationLabel(130 * 60), "2h 10m")
    }

    // MARK: The record itself

    func testAnEventRoundTripsThroughTheLogsLine() throws {
        let event = began("W-1", at(9), task: "Draft the brief")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let line = try encoder.encode(event)
        XCTAssertEqual(try JSONDecoder().decode(AttentionEvent.self, from: line), event)
    }

    /// "Not work" is a `counted` with no project, and the line says so by leaving the fields out.
    func testANotWorkAnswerHasNoProjectOnTheLine() throws {
        let event = counted(nil, at(11), at(12), answeredAt: at(13))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let line = try encoder.encode(event)
        let text = String(decoding: line, as: UTF8.self)
        XCTAssertFalse(text.contains("\"project\""), text)
        XCTAssertFalse(text.contains("\"key\""), text)
        XCTAssertEqual(try JSONDecoder().decode(AttentionEvent.self, from: line), event)
    }

    // MARK: Counting (docs/away-time.md)

    private func counted(_ project: String?, _ from: Date, _ to: Date, answeredAt: Date,
                         id: String = AttentionLog.newID()) -> AttentionEvent {
        AttentionEvent(id: id, at: DoneLog.timestamp(answeredAt), event: .counted, project: project,
                       key: project.map { "/PARA/active:\($0)" },
                       from: DoneLog.timestamp(from), to: DoneLog.timestamp(to))
    }

    private func withdrawn(_ ref: String, _ when: Date) -> AttentionEvent {
        AttentionEvent(at: DoneLog.timestamp(when), event: .withdrawn, project: nil, key: nil, ref: ref)
    }

    /// Pause at 11:00, back at 11:30, away counted for the same project: three spans, 2h in all.
    func testCountingAnAwayFillsTheGap() {
        let spans = AttentionLog.spans(from: [began("W-1", at(10)), ended("W-1", at(11)),
                                              began("W-1", at(11, 30)), ended("W-1", at(12)),
                                              counted("W-1", at(11), at(11, 30), answeredAt: at(12))],
                                       now: at(13))
        XCTAssertEqual(spans.map(\.basis), [.measured, .counted, .measured])
        XCTAssertEqual(spans.map(minutes), [60, 30, 30])
        XCTAssertEqual(spans.reduce(0) { $0 + $1.seconds } / 60, 120)
    }

    func testCountingForAnotherProjectMovesTheTime() {
        let spans = AttentionLog.spans(from: [began("W-1", at(9)), ended("W-1", at(12)),
                                              counted("W-2", at(10), at(11), answeredAt: at(13))],
                                       now: at(14))
        XCTAssertEqual(spans.map(\.project), ["W-1", "W-2", "W-1"])
        XCTAssertEqual(spans.map(minutes), [60, 60, 60])
        XCTAssertEqual(spans.map(\.basis), [.measured, .counted, .measured])
    }

    func testNotWorkTakesTimeAwayAndGivesItToNobody() {
        let spans = AttentionLog.spans(from: [began("W-1", at(9)), ended("W-1", at(12)),
                                              counted(nil, at(11), at(12), answeredAt: at(13))],
                                       now: at(14))
        XCTAssertEqual(spans.map(minutes), [120])
        XCTAssertEqual(spans.first?.basis, .measured)
    }

    /// Not work over an away that was never counted changes nothing — it only answers the question.
    func testNotWorkOverAGapChangesNothing() {
        let events = [began("W-1", at(10)), ended("W-1", at(11)), began("W-1", at(11, 30)),
                      ended("W-1", at(12))]
        let before = AttentionLog.spans(from: events, now: at(13))
        let after = AttentionLog.spans(from: events + [counted(nil, at(11), at(11, 30), answeredAt: at(12))],
                                       now: at(13))
        XCTAssertEqual(after, before)
    }

    /// The answer given later wins, whatever order the lines are in.
    func testTheLaterAnswerWins() {
        let first = counted("W-1", at(11), at(12), answeredAt: at(13))
        let second = counted("W-2", at(11), at(12), answeredAt: at(14))
        for order in [[first, second], [second, first]] {
            let spans = AttentionLog.spans(from: order, now: at(15))
            XCTAssertEqual(spans.map(\.project), ["W-2"])
            XCTAssertEqual(spans.map(minutes), [60])
        }
    }

    /// A later answer over part of an earlier one cuts it like any other span.
    func testALaterAnswerCutsAnEarlierOne() {
        let spans = AttentionLog.spans(from: [counted("W-1", at(11), at(13), answeredAt: at(14)),
                                              counted(nil, at(12), at(12, 30), answeredAt: at(15))],
                                       now: at(16))
        XCTAssertEqual(spans.map(minutes), [60, 30])
        XCTAssertEqual(spans.map(\.project), ["W-1", "W-1"])
    }

    func testWithdrawingPutsBackExactlyWhatWasThere() {
        let events = [began("W-1", at(9)), ended("W-1", at(12))]
        let answer = counted("W-2", at(10), at(11), answeredAt: at(13), id: "answer")
        let spans = AttentionLog.spans(from: events + [answer, withdrawn("answer", at(13, 5))],
                                       now: at(14))
        XCTAssertEqual(spans, AttentionLog.spans(from: events, now: at(14)))
    }

    /// Nothing is known past `now` — a report for a past day passes that day's end.
    func testAnAnswerIsCutAtNow() {
        let spans = AttentionLog.spans(from: [counted("W-1", at(11), at(13), answeredAt: at(11))],
                                       now: at(12))
        XCTAssertEqual(spans.map(minutes), [60])
        XCTAssertEqual(AttentionLog.spans(from: [counted("W-1", at(13), at(14), answeredAt: at(11))],
                                          now: at(12)), [])
    }

    /// Answers don't move attention: an answer between two edges doesn't end the open span.
    func testAnAnswerDoesntEndTheOpenSpan() {
        let spans = AttentionLog.spans(from: [began("W-1", at(9)),
                                              counted(nil, at(7), at(8), answeredAt: at(9, 30)),
                                              ended("W-1", at(10))],
                                       now: at(11))
        XCTAssertEqual(spans.map(\.basis), [.measured])
        XCTAssertEqual(spans.map(minutes), [60])
    }

    func testACountedSpanIsSplitAtMidnight() {
        let spans = AttentionLog.splittingAtMidnight(
            AttentionLog.spans(from: [counted("W-1", at(23, 30), at(23, 30).addingTimeInterval(3600),
                                              answeredAt: at(23, 59).addingTimeInterval(3600))],
                               now: at(23).addingTimeInterval(4 * 3600)))
        XCTAssertEqual(spans.map(minutes), [30, 30])
        XCTAssertEqual(spans.map(\.basis), [.counted, .counted])
    }

    // MARK: Aways (docs/away-time.md)

    private func paused(_ project: String, _ when: Date, why: String = "paused") -> AttentionEvent {
        AttentionEvent(at: DoneLog.timestamp(when), event: .ended, project: project,
                       key: "/PARA/active:\(project)", why: why)
    }

    private func resumed(_ project: String, _ when: Date) -> AttentionEvent {
        AttentionEvent(at: DoneLog.timestamp(when), event: .began, project: project,
                       key: "/PARA/active:\(project)", why: "resumed")
    }

    private func awayMinutes(_ away: AttentionAway) -> Int { Int((away.seconds / 60).rounded()) }

    func testAPauseAndAResumeIsAnAway() {
        let aways = AttentionLog.aways(from: [began("W-1", at(10)), paused("W-1", at(11)),
                                              resumed("W-1", at(11, 20))])
        XCTAssertEqual(aways.count, 1)
        XCTAssertEqual(aways.first?.project, "W-1")
        XCTAssertEqual(aways.first?.fromDate, at(11))
        XCTAssertEqual(aways.first?.toDate, at(11, 20))
        XCTAssertEqual(aways.first?.why, "paused")
        XCTAssertEqual(aways.map(awayMinutes), [20])
    }

    func testASleepIsAnAwayToo() {
        let aways = AttentionLog.aways(from: [began("W-1", at(10)), paused("W-1", at(11), why: "slept"),
                                              resumed("W-1", at(12))])
        XCTAssertEqual(aways.map(\.why), ["slept"])
    }

    /// Coming back to a different project leaves the gap just as open; it's still W-1's to offer.
    func testComingBackToAnotherProjectIsStillAnAway() {
        let aways = AttentionLog.aways(from: [began("W-1", at(10)), paused("W-1", at(11)),
                                              began("W-2", at(11, 13))])
        XCTAssertEqual(aways.map(\.project), ["W-1"])
        XCTAssertEqual(aways.map(awayMinutes), [13])
    }

    /// The log's 0-minute lock-and-back pairs, and a lid closed for a few minutes: breaks.
    func testAShortGapIsNotAsked() {
        let aways = AttentionLog.aways(from: [began("W-1", at(10)),
                                              paused("W-1", at(11), why: "slept"), resumed("W-1", at(11)),
                                              paused("W-1", at(12), why: "slept"), resumed("W-1", at(12, 9))])
        XCTAssertEqual(aways, [])
    }

    func testTheBoundsAreInclusive() {
        let aways = AttentionLog.aways(from: [began("W-1", at(8)),
                                              paused("W-1", at(9), why: "locked"), resumed("W-1", at(9, 10)),
                                              paused("W-1", at(10)), resumed("W-1", at(14))])
        XCTAssertEqual(aways.map(awayMinutes), [10, 240])
    }

    func testANightIsNotAsked() {
        let aways = AttentionLog.aways(from: [began("W-1", at(18)), paused("W-1", at(19)),
                                              resumed("W-1", at(23, 1))])
        XCTAssertEqual(aways, [])
    }

    /// Switching and quitting leave no gap; `elsewhere` was answered by opening the app.
    func testOnlyAPauseOrASleepOpensAnAway() {
        let aways = AttentionLog.aways(from: [began("W-1", at(9)), paused("W-1", at(9, 30), why: "switched"),
                                              began("W-2", at(10)), paused("W-2", at(10, 30), why: "quit"),
                                              began("W-2", at(11)), paused("W-2", at(11, 30), why: "elsewhere"),
                                              resumed("W-2", at(12))])
        XCTAssertEqual(aways, [])
    }

    func testAnAwayStillGoingIsNotAsked() {
        XCTAssertEqual(AttentionLog.aways(from: [began("W-1", at(10)), paused("W-1", at(11))]), [])
    }

    /// Only the first `ended` of a run marks when the hands left.
    func testAStaleEndedDoesntMoveTheStart() {
        let aways = AttentionLog.aways(from: [began("W-1", at(10)), paused("W-1", at(11)),
                                              paused("W-1", at(11, 5), why: "slept"),
                                              resumed("W-1", at(11, 30))])
        XCTAssertEqual(aways.map(awayMinutes), [30])
        XCTAssertEqual(aways.map(\.why), ["paused"])
    }


    /// Any standing answer settles it — "not work" and a partial correction included.
    func testAnAnsweredAwayIsNotAskedAgain() {
        let log = [began("W-1", at(10)), paused("W-1", at(11)), resumed("W-1", at(11, 30))]
        for answer in [counted("W-1", at(11), at(11, 30), answeredAt: at(12)),
                       counted(nil, at(11), at(11, 30), answeredAt: at(12)),
                       counted("W-2", at(11, 10), at(11, 20), answeredAt: at(12))] {
            XCTAssertEqual(AttentionLog.aways(from: log + [answer]), [], "\(answer.project ?? "not work")")
        }
    }

    func testAnAnswerThatOnlyTouchesTheAwayDoesntSettleIt() {
        let aways = AttentionLog.aways(from: [began("W-1", at(10)), paused("W-1", at(11)),
                                              resumed("W-1", at(11, 30)),
                                              counted("W-1", at(10), at(11), answeredAt: at(12))])
        XCTAssertEqual(aways.count, 1)
    }

    func testAWithdrawnAnswerAsksAgain() {
        let aways = AttentionLog.aways(from: [began("W-1", at(10)), paused("W-1", at(11)),
                                              resumed("W-1", at(11, 30)),
                                              counted(nil, at(11), at(11, 30), answeredAt: at(12), id: "a"),
                                              withdrawn("a", at(12, 1))])
        XCTAssertEqual(aways.count, 1)
    }

    /// An away belongs to the day it began in, like a span.
    func testTheRangeKeepsAwaysThatBeganInIt() throws {
        let range = try DoneRange.resolve(period: "today", since: nil, until: nil, now: at(12))
        let lateLastNight = at(0).addingTimeInterval(-20 * 60)
        let aways = AttentionLog.aways(from: [began("W-1", at(0).addingTimeInterval(-3600)),
                                              paused("W-1", lateLastNight),
                                              resumed("W-1", at(0, 30)),
                                              paused("W-1", at(11)), resumed("W-1", at(11, 30))],
                                       in: range)
        XCTAssertEqual(aways.map(\.fromDate), [at(11)])
    }

    /// The 2026-09-22 afternoon: one touch every fifteen minutes, each pause back-dated to it.
    func testBlipsJoinIntoOneAway() {
        var log = [began("W-1", at(14)), paused("W-1", at(14, 43))]
        for quarter in [58, 73, 88] {
            let touch = at(14, 0).addingTimeInterval(Double(quarter) * 60)
            log += [resumed("W-1", touch), paused("W-1", touch.addingTimeInterval(1))]
        }
        log.append(resumed("W-1", at(16, 54)))
        let aways = AttentionLog.aways(from: log)
        XCTAssertEqual(aways.count, 1)
        XCTAssertEqual(aways.first?.fromDate, at(14, 43))
        XCTAssertEqual(aways.first?.toDate, at(16, 54))
    }

    /// Typing a prompt is a return, however short: thirty seconds of it is enough.
    func testAReturnOfThirtySecondsIsARealReturn() {
        let back = at(11, 20)
        let aways = AttentionLog.aways(from: [began("W-1", at(10)), paused("W-1", at(11)),
                                              resumed("W-1", back), paused("W-1", back.addingTimeInterval(30)),
                                              resumed("W-1", at(11, 40))])
        XCTAssertEqual(aways.count, 2)
    }

    /// Two short gaps joined by a blip are one away long enough to ask about.
    func testShortGapsCanJoinIntoOneWorthAsking() {
        let aways = AttentionLog.aways(from: [began("W-1", at(10)), paused("W-1", at(11), why: "slept"),
                                              resumed("W-1", at(11, 6)),
                                              paused("W-1", at(11, 6).addingTimeInterval(20), why: "slept"),
                                              resumed("W-1", at(11, 13))])
        XCTAssertEqual(aways.map(awayMinutes), [13])
    }

    func testJoiningCanMakeANight() {
        let aways = AttentionLog.aways(from: [began("W-1", at(18)), paused("W-1", at(18, 30)),
                                              resumed("W-1", at(21)), paused("W-1", at(21).addingTimeInterval(20)),
                                              resumed("W-1", at(23))])
        XCTAssertEqual(aways, [])
    }


    /// An answer about any part settles the whole — it's one away to the person answering.
    func testAnAnswerAboutOnePartSettlesTheWhole() {
        let aways = AttentionLog.aways(from: [began("W-1", at(10)), paused("W-1", at(11)),
                                              resumed("W-1", at(11, 20)), paused("W-1", at(11, 20)),
                                              resumed("W-1", at(11, 40)),
                                              counted(nil, at(11, 25), at(11, 30), answeredAt: at(12))])
        XCTAssertEqual(aways, [])
    }

    func testAwaysAreOldestFirst() {
        let aways = AttentionLog.aways(from: [began("W-1", at(9)),
                                              paused("W-1", at(13)), resumed("W-1", at(13, 30)),
                                              paused("W-1", at(10)), resumed("W-1", at(10, 20))])
        XCTAssertEqual(aways.map(\.fromDate), [at(10), at(13)])
    }

    // MARK: Quiet focus (docs/away-time.md)

    /// Ten minutes reading an agent's output, then back at the keys on the same project: one span.
    func testQuietOnTheSameProjectIsFocus() {
        let log = [began("W-1", at(9), task: "Draft"), paused("W-1", at(10)), resumed("W-1", at(10, 12)),
                   ended("W-1", at(11))]
        let spans = AttentionLog.spans(from: log, now: at(12))
        XCTAssertEqual(spans.map(minutes), [120])
        XCTAssertEqual(spans.map(\.basis), [.measured])
        XCTAssertEqual(spans.first?.task, "Draft", "the joined span keeps what it began on")
        XCTAssertEqual(AttentionLog.aways(from: log), [], "and there's nothing to ask")
    }

    func testFifteenMinutesIsTheLongestQuiet() {
        let quiet = AttentionLog.spans(from: [began("W-1", at(9)), paused("W-1", at(10)),
                                              resumed("W-1", at(10, 15)), ended("W-1", at(11))], now: at(12))
        XCTAssertEqual(quiet.map(minutes), [120])
        let longer = [began("W-1", at(9)), paused("W-1", at(10)), resumed("W-1", at(10, 16)),
                      ended("W-1", at(11))]
        XCTAssertEqual(AttentionLog.spans(from: longer, now: at(12)).map(minutes), [60, 44])
        XCTAssertEqual(AttentionLog.aways(from: longer).map(awayMinutes), [16], "the whole stretch is asked about")
    }

    /// The lid, a lock or a sleep says you left, however short the gap.
    func testLeavingIsNeverQuiet() {
        for why in ["locked", "slept"] {
            let log = [began("W-1", at(9)), paused("W-1", at(10), why: why), resumed("W-1", at(10, 12)),
                       ended("W-1", at(11))]
            XCTAssertEqual(AttentionLog.spans(from: log, now: at(12)).map(minutes), [60, 48], why)
            XCTAssertEqual(AttentionLog.aways(from: log).count, 1, why)
        }
    }

    /// Quiet first, then the lock: the pause was written before anyone noticed you'd gone.
    func testALeaveDuringTheQuietEndsIt() {
        let log = [began("W-1", at(9)), paused("W-1", at(10)), paused("W-1", at(10, 4), why: "locked"),
                   resumed("W-1", at(10, 12)), ended("W-1", at(11))]
        XCTAssertEqual(AttentionLog.spans(from: log, now: at(12)).map(minutes), [60, 48])
        XCTAssertEqual(AttentionLog.aways(from: log).map(\.why), ["paused"])
    }

    /// Opening an app you've said isn't work answers the question: neither focus nor asked.
    func testANotWorkAppDuringTheQuietEndsIt() {
        let log = [began("W-1", at(9)), paused("W-1", at(10)), paused("W-1", at(10, 5), why: "elsewhere"),
                   resumed("W-1", at(10, 12)), ended("W-1", at(11))]
        XCTAssertEqual(AttentionLog.spans(from: log, now: at(12)).map(minutes), [60, 48])
        XCTAssertEqual(AttentionLog.aways(from: log), [])
    }

    /// Coming back to another project is a switch after a pause; the quiet wasn't this project's.
    func testQuietEndingOnAnotherProjectIsNotFocus() {
        let log = [began("W-1", at(9)), paused("W-1", at(10)), began("W-2", at(10, 12)),
                   ended("W-2", at(11))]
        let spans = AttentionLog.spans(from: log, now: at(12))
        XCTAssertEqual(spans.map(\.project), ["W-1", "W-2"])
        XCTAssertEqual(spans.map(minutes), [60, 48])
        XCTAssertEqual(AttentionLog.aways(from: log).map(\.project), ["W-1"])
    }

    /// The jiggler at lunch: each piece is quiet-sized, the whole isn't. Judged whole.
    func testJoinedTouchesAreJudgedWhole() {
        var log = [began("W-1", at(12)), paused("W-1", at(12, 30))]
        for quarter in [45, 60, 75] {
            let touch = at(12).addingTimeInterval(Double(quarter) * 60)
            log += [resumed("W-1", touch), paused("W-1", touch.addingTimeInterval(1))]
        }
        log += [resumed("W-1", at(13, 25)), ended("W-1", at(14))]
        XCTAssertEqual(AttentionLog.spans(from: log, now: at(15)).map(minutes), [30, 35])
        XCTAssertEqual(AttentionLog.aways(from: log).map(awayMinutes), [55])
    }

    /// Quiet that joins across a touch is filled whole, touch and all.
    func testQuietAcrossATouchIsOneSpan() {
        let touch = at(10, 6)
        let log = [began("W-1", at(9)), paused("W-1", at(10)), resumed("W-1", touch),
                   paused("W-1", touch.addingTimeInterval(1)), resumed("W-1", at(10, 14)), ended("W-1", at(11))]
        XCTAssertEqual(AttentionLog.spans(from: log, now: at(12)).map(minutes), [120])
    }

    /// An answer still beats what the log implies: "not work" over quiet takes it back out.
    func testAnAnswerBeatsQuiet() {
        let log = [began("W-1", at(9)), paused("W-1", at(10)), resumed("W-1", at(10, 12)),
                   ended("W-1", at(11)), counted(nil, at(10), at(10, 12), answeredAt: at(12))]
        XCTAssertEqual(AttentionLog.spans(from: log, now: at(13)).map(minutes), [60, 48])
    }

    /// A report on a past day doesn't take quiet past its end.
    func testQuietIsCutAtNow() {
        let log = [began("W-1", at(9)), paused("W-1", at(10)), resumed("W-1", at(10, 12))]
        XCTAssertEqual(AttentionLog.spans(from: log, now: at(10, 5)).map(minutes), [65])
    }

    // MARK: A report on some projects

    /// Reading one project still reads the whole log: W-2's `began` is what ends W-1's span.
    func testOnlyIsAppliedAfterTheWholeLogIsRead() {
        let spans = AttentionLog.spans(from: [began("W-1", at(9)), began("W-2", at(9, 40))],
                                       now: at(12), only: ["W-1"])
        XCTAssertEqual(spans.map(\.project), ["W-1"])
        XCTAssertEqual(spans.map(minutes), [40])
    }

    func testAnotherProjectsAnswerStillTakesTimeFromThisOne() {
        let spans = AttentionLog.spans(from: [began("W-1", at(9)), ended("W-1", at(12)),
                                              counted("W-2", at(10), at(11), answeredAt: at(13))],
                                       now: at(14), only: ["W-1"])
        XCTAssertEqual(spans.map(minutes), [60, 60])
    }
}

// MARK: - Agent evidence (docs/away-time.md, untracked activity)

extension AttentionLogTests {
    /// An agent busy in `folder` every minute from `from` up to `to`, given to `project`.
    private func agent(_ folder: String, _ project: String?, _ from: Date, _ to: Date) -> [AgentMoment] {
        stride(from: from.timeIntervalSince1970, to: to.timeIntervalSince1970, by: 60).map {
            AgentMoment(minute: Date(timeIntervalSince1970: $0), folder: folder, project: project)
        }
    }

    private var lunchOnW1: [AttentionEvent] {
        [began("W-1", at(10)), paused("W-1", at(11)), resumed("W-1", at(12))]
    }

    func testAnAgentBusyElsewhereIsEvidenceAndASuggestion() {
        let aways = AttentionLog.aways(from: lunchOnW1,
                                       agent: agent("/dev/carmody", "H-4", at(11, 5), at(11, 50)))
        XCTAssertEqual(aways.count, 1)
        XCTAssertEqual(aways.first?.suggested, "H-4")
        XCTAssertEqual(aways.first?.evidence, [AwayEvidence(folder: "/dev/carmody", project: "H-4", minutes: 45)])
    }

    /// Busy for under a fifth of the away: shown, but it doesn't say whose the time was.
    func testAnAgentThatStoppedSoonAfterIsEvidenceOnly() {
        let aways = AttentionLog.aways(from: lunchOnW1,
                                       agent: agent("/dev/carmody", "H-4", at(11), at(11, 10)))
        XCTAssertNil(aways.first?.suggested)
        XCTAssertEqual(aways.first?.evidence.map(\.minutes), [10])
    }

    func testAFolderNobodyClaimsSuggestsNothing() {
        let aways = AttentionLog.aways(from: lunchOnW1, agent: agent("/dev/designs", nil, at(11), at(12)))
        XCTAssertNil(aways.first?.suggested)
        XCTAssertEqual(aways.first?.evidence.first?.project, nil)
    }

    /// Two folders of one project add up, and a minute busy in both is one minute.
    func testASuggestionCountsAProjectsFoldersTogether() {
        let moments = agent("/dev/carmody", "H-4", at(11), at(11, 8))
            + agent("/dev/carmody/core", "H-4", at(11, 4), at(11, 14))
        let aways = AttentionLog.aways(from: lunchOnW1, agent: moments)
        XCTAssertEqual(aways.first?.suggested, "H-4", "14 distinct minutes of 60 reach the 12 needed")
    }

    /// The evidence names the project you left: counted to it, estimated, and not asked about.
    func testAnAgentOnTheInterruptedProjectCountsWithoutAsking() {
        let moments = agent("/dev/w1", "W-1", at(11), at(12))
        XCTAssertTrue(AttentionLog.aways(from: lunchOnW1, agent: moments).isEmpty)
        let spans = AttentionLog.spans(from: lunchOnW1 + [ended("W-1", at(12, 30))], agent: moments, now: at(13))
        XCTAssertEqual(spans.map(\.basis), [.measured, .inferred, .measured])
        XCTAssertEqual(spans.map(minutes), [60, 60, 30])
        XCTAssertEqual(Set(spans.map(\.project)), ["W-1"])
    }

    func testAnAnswerBeatsAnAutomaticCount() {
        let log = lunchOnW1 + [ended("W-1", at(12, 30)), counted(nil, at(11), at(12), answeredAt: at(13))]
        let spans = AttentionLog.spans(from: log, agent: agent("/dev/w1", "W-1", at(11), at(12)),
                                       now: at(14))
        XCTAssertEqual(spans.map(minutes), [60, 30], "not work takes the estimated hour back out")
    }

    /// Something else busy enough to matter means it isn't settled.
    func testOtherEvidenceKeepsAnAwayAsked() {
        let moments = agent("/dev/w1", "W-1", at(11), at(12)) + agent("/dev/designs", nil, at(11), at(11, 30))
        let aways = AttentionLog.aways(from: lunchOnW1, agent: moments)
        XCTAssertEqual(aways.count, 1)
        XCTAssertEqual(aways.first?.suggested, "W-1")
    }

    func testAnAutomaticCountStaysInsideTheAwayLimits() {
        let night = [began("W-1", at(10)), paused("W-1", at(11)), resumed("W-1", at(16)), ended("W-1", at(16, 30))]
        let spans = AttentionLog.spans(from: night, agent: agent("/dev/w1", "W-1", at(11), at(16)),
                                       now: at(17))
        XCTAssertFalse(spans.contains { $0.basis == .inferred }, "over four hours is never filled")
    }

    /// A minute back to answer the agent, then gone again: one stretch of its work.
    func testNeighboursWithTheSameEvidenceJoin() {
        let log = [began("W-1", at(10)), paused("W-1", at(11)), resumed("W-1", at(11, 40)),
                   paused("W-1", at(11, 42)), resumed("W-1", at(12, 30))]
        let moments = agent("/dev/carmody", "H-4", at(11), at(12, 30))
        let aways = AttentionLog.aways(from: log, agent: moments)
        XCTAssertEqual(aways.map(\.fromDate), [at(11)])
        XCTAssertEqual(aways.map(\.toDate), [at(12, 30)])
        XCTAssertEqual(AttentionLog.aways(from: log).count, 2, "without evidence they stay two")
    }

    func testNeighboursWithDifferentEvidenceStayApart() {
        let log = [began("W-1", at(10)), paused("W-1", at(11)), resumed("W-1", at(11, 40)),
                   paused("W-1", at(11, 42)), resumed("W-1", at(12, 30))]
        let moments = agent("/dev/carmody", "H-4", at(11), at(11, 40)) + agent("/dev/w2", "W-2", at(11, 42), at(12, 30))
        XCTAssertEqual(AttentionLog.aways(from: log, agent: moments).count, 2)
    }

    func testNeighboursFurtherApartThanTheJoinStayApart() {
        let log = [began("W-1", at(10)), paused("W-1", at(11)), resumed("W-1", at(11, 40)),
                   paused("W-1", at(11, 50)), resumed("W-1", at(12, 30))]
        let moments = agent("/dev/carmody", "H-4", at(11), at(12, 30))
        XCTAssertEqual(AttentionLog.aways(from: log, agent: moments).count, 2)
    }
}

// MARK: - Calendar evidence

extension AttentionLogTests {
    private func meeting(_ title: String, _ project: String, _ start: Date, _ end: Date,
                         allDay: Bool = false) -> ProjectEvent {
        ProjectEvent(id: "\(project)/\(title)", title: title, start: start, end: end, isAllDay: allDay,
                     projectFolder: project, projectName: project, projectColor: nil)
    }

    private var lunch: [AttentionEvent] { [began("W-1", at(10)), paused("W-1", at(11)), resumed("W-1", at(12))] }

    private func busy(_ folder: String, _ project: String?, _ from: Date, _ to: Date) -> [AgentMoment] {
        stride(from: from.timeIntervalSince1970, to: to.timeIntervalSince1970, by: 60).map {
            AgentMoment(minute: Date(timeIntervalSince1970: $0), folder: folder, project: project)
        }
    }

    func testAMeetingIsEvidenceAndASuggestion() {
        let aways = AttentionLog.aways(from: lunch, calendar: [meeting("Carmody review", "H-4", at(11, 15), at(11, 45))])
        XCTAssertEqual(aways.first?.suggested, "H-4")
        XCTAssertEqual(aways.first?.evidence, [AwayEvidence(event: "Carmody review", project: "H-4", minutes: 30)])
    }

    /// Where you were beats what ran while you were there.
    func testAMeetingBeatsAnAgentForTheSuggestion() {
        let aways = AttentionLog.aways(from: lunch, agent: busy("/dev/w2", "W-2", at(11), at(12)),
                                       calendar: [meeting("Standup", "H-4", at(11), at(11, 30))])
        XCTAssertEqual(aways.first?.suggested, "H-4")
        XCTAssertEqual(aways.first?.evidence.map(\.kind), ["calendar", "agent"])
    }

    /// An agent on the project you left would count it without asking; another project's meeting stops that.
    func testAnotherProjectsMeetingKeepsAnAwayAsked() {
        let agent = busy("/dev/w1", "W-1", at(11), at(12))
        XCTAssertTrue(AttentionLog.aways(from: lunch, agent: agent).isEmpty)
        let aways = AttentionLog.aways(from: lunch, agent: agent,
                                       calendar: [meeting("Standup", "H-4", at(11), at(11, 30))])
        XCTAssertEqual(aways.map(\.suggested), ["H-4"])
    }

    /// A meeting alone never counts time without asking, even on the project you left.
    func testAMeetingAloneIsNeverCountedWithoutAsking() {
        let aways = AttentionLog.aways(from: lunch, calendar: [meeting("Review", "W-1", at(11), at(12))])
        XCTAssertEqual(aways.map(\.suggested), ["W-1"])
    }

    func testAllDayAndBriefEventsSayLittle() {
        let aways = AttentionLog.aways(from: lunch, calendar: [meeting("Offsite", "H-4", at(0), at(23, 59), allDay: true),
                                                               meeting("Ping", "W-2", at(11, 50), at(12, 30))])
        XCTAssertEqual(aways.first?.evidence.map(\.minutes), [10], "the all-day one is left out")
        XCTAssertNil(aways.first?.suggested, "ten minutes of sixty is under the fifth needed")
    }
}

// MARK: - Finding a gap's agent minutes (2026-11-29, idle CPU)

extension AttentionLogTests {
    private func moments(_ minutes: [Int]) -> [AgentMoment] {
        minutes.map { AgentMoment(minute: at(11, $0), folder: "/dev/carmody", project: "H-4") }
    }

    /// A minute counts when any of it is inside the stretch: one that began before `from` but runs past
    /// it is in, and one that begins at `to` is out.
    func testAGapFindsExactlyTheMinutesThatTouchIt() {
        let sorted = moments([0, 4, 5, 6, 9, 10, 11])
        let found = AttentionLog.agentMoments(sorted: sorted, from: at(11, 5).addingTimeInterval(30),
                                              to: at(11, 10))
        XCTAssertEqual(found.map(\.minute), [at(11, 5), at(11, 6), at(11, 9)])
        XCTAssertTrue(AttentionLog.agentMoments(sorted: sorted, from: at(12), to: at(13)).isEmpty)
        XCTAssertTrue(AttentionLog.agentMoments(sorted: [], from: at(11), to: at(12)).isEmpty)
        XCTAssertEqual(AttentionLog.agentMoments(sorted: sorted, from: at(10), to: at(12)).count, sorted.count)
    }

    /// Moments handed over out of order give the same aways as the same moments in order.
    func testAgentMomentsOutOfOrderGiveTheSameAways() {
        let inOrder = agent("/dev/carmody", "H-4", at(11, 5), at(11, 50))
        let shuffled = Array(inOrder.reversed())
        XCTAssertEqual(AttentionLog.aways(from: lunchOnW1, agent: shuffled),
                       AttentionLog.aways(from: lunchOnW1, agent: inOrder))
    }
}
