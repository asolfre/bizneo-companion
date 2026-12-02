import XCTest
@testable import BizneoCore

final class ParserTests: XCTestCase {

    func fixture(_ name: String) throws -> String {
        guard let url = Bundle.module.url(forResource: name, withExtension: "html", subdirectory: "Fixtures")
            ?? Bundle.module.url(forResource: name, withExtension: "html") else {
            throw XCTSkip("fixture \(name).html not found")
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    // MARK: TimeFmt

    func testTimeParsing() {
        XCTAssertEqual(TimeFmt.parseHM("8:00"), 480)
        XCTAssertEqual(TimeFmt.parseHM("-2:43"), -163)
        XCTAssertEqual(TimeFmt.parseHM("+0:14"), 14)
        XCTAssertEqual(TimeFmt.parseHhMm("93h 39m"), 93 * 60 + 39)
        XCTAssertEqual(TimeFmt.parseHhMm("-14h 21m"), -(14 * 60 + 21))
        XCTAssertEqual(TimeFmt.rangeMinutes("09:48", "18:48"), 540)
        XCTAssertEqual(TimeFmt.signed(-163), "-2:43")
        XCTAssertEqual(TimeFmt.signed(14), "+0:14")
    }

    // MARK: hub_chrono (today)

    func testHubChrono() throws {
        let html = try fixture("hub_chrono")
        let r = TimesheetParser.parseHubChrono(html)
        XCTAssertNotNil(r)
        XCTAssertEqual(r?.scheduledMin, 480)        // 8:00
        XCTAssertEqual(r?.loggedMin, 7 * 60 + 31)   // 7:31
    }

    // MARK: my-logs header (month)

    func testMonthBalance() throws {
        let html = try fixture("my_logs")
        let bal = TimesheetParser.parseMonthBalance(html)
        XCTAssertEqual(bal, -(14 * 60 + 21))        // -14h 21m "Until today"
    }

    func testMonthLogged() throws {
        let html = try fixture("my_logs")
        let logged = TimesheetParser.parseMonthLogged(html)
        XCTAssertEqual(logged, 93 * 60 + 39)        // 93h 39m
    }

    // MARK: day rows + pending detection

    func testParseDays() throws {
        let html = try fixture("my_logs")
        let days = TimesheetParser.parseDays(html)
        let byDate = Dictionary(uniqueKeysWithValues: days.map { ($0.dateString, $0) })

        // Mon 15: expected 8:00, logged 5:55, balance -2:05, pending request 1275258.
        let mon = try XCTUnwrap(byDate["2026-06-15"])
        XCTAssertEqual(mon.expectedMin, 480)
        XCTAssertEqual(mon.balanceMin, -(2 * 60 + 5))
        XCTAssertEqual(mon.loggedMin, 5 * 60 + 55)
        XCTAssertEqual(mon.pendingRequestId, "1275258")
        XCTAssertEqual(mon.scheduleName, "Mon-Thu")

        // Jun 5 "Fridom" = company day off; Jun 12 "Friday" = normal.
        XCTAssertEqual(byDate["2026-06-05"]?.scheduleName, "Fridom")
        XCTAssertTrue(byDate["2026-06-05"]?.isDayOff(["Fridom"]) ?? false)
        XCTAssertFalse(byDate["2026-06-12"]?.isDayOff(["Fridom"]) ?? true)

        // Wed 17: pending request 1283627, balance -5:01.
        let wed = try XCTUnwrap(byDate["2026-06-17"])
        XCTAssertEqual(wed.pendingRequestId, "1283627")
        XCTAssertEqual(wed.balanceMin, -(5 * 60 + 1))

        // Tue 16: "Request change" CTA only → NOT pending.
        let tue = try XCTUnwrap(byDate["2026-06-16"])
        XCTAssertNil(tue.pendingRequestId)
        XCTAssertEqual(tue.balanceMin, -5)          // -0:05

        // Today (Thu 18): no pending, balance -2:43.
        let thu = try XCTUnwrap(byDate["2026-06-18"])
        XCTAssertNil(thu.pendingRequestId)
        XCTAssertEqual(thu.balanceMin, -(2 * 60 + 43))
    }

    func testExactlyTwoPending() throws {
        let html = try fixture("my_logs")
        let days = TimesheetParser.parseDays(html)
        let pendingIds = Set(days.compactMap { $0.pendingRequestId })
        XCTAssertEqual(pendingIds, ["1275258", "1283627"])
    }

    // MARK: calculator end-to-end (with a synthetic pending duration)

    func testCalculatorProjected() throws {
        let html = try fixture("my_logs")
        let days = TimesheetParser.parseDays(html)
        let hub = TimesheetParser.parseHubChrono(try fixture("hub_chrono"))
        let monthBal = TimesheetParser.parseMonthBalance(html)

        // Simulate fetched request details: Mon15 proposes 8:14, Wed17 proposes 8:00.
        let pending = [
            PendingRequest(id: "1275258", dateString: "2026-06-15", proposedMin: 8 * 60 + 14,
                           currentLoggedMin: 5 * 60 + 55),
            PendingRequest(id: "1283627", dateString: "2026-06-17", proposedMin: 8 * 60,
                           currentLoggedMin: 2 * 60 + 59),
        ]

        var cfg = Config()
        cfg.includePending = true
        // Pin "now" to Thu 18 Jun 2026 12:00 Madrid.
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Madrid")!
        let now = c.date(from: DateComponents(year: 2026, month: 6, day: 18, hour: 12))!

        let snap = Calculator.makeSnapshot(config: cfg, hubChrono: hub, monthBalanceMin: monthBal,
                                           monthLoggedMin: nil, days: days, pending: pending, now: now)

        // Reconcile: week/month fold in the live "today" delta (hub_chrono includes
        // the running session) vs the committed my-logs Thu18 row.
        // = (7:31-8:00) - (-2:43) = -0:29 + 2:43 = +2:14 = 134 min.
        let reconcile = ((7 * 60 + 31) - 480) - -(2 * 60 + 43)

        // Month official = -14:21 (header) + 6:00 (Jun5 Fridom correction) + reconcile.
        XCTAssertEqual(snap.month.officialBalanceMin, -(14 * 60 + 21) + 360 + reconcile)
        // Pending delta = (8:14-5:55) + (8:00-2:59) = 2:19 + 5:01 = 7:20 = 440 min.
        XCTAssertEqual(snap.month.pendingDeltaMin, (2 * 60 + 19) + (5 * 60 + 1))
        // Projected month = -861 + 360 + reconcile + 440.
        XCTAssertEqual(snap.month.projectedBalanceMin, -(14 * 60 + 21) + 360 + reconcile + ((2 * 60 + 19) + (5 * 60 + 1)))

        // Week (Mon15..Thu18) official = sum of daily balances + reconcile.
        let expectedWeek = -(2*60+5) + -(5) + -(5*60+1) + -(2*60+43)
        XCTAssertEqual(snap.week.officialBalanceMin, expectedWeek + reconcile)
        XCTAssertEqual(snap.week.pendingDeltaMin, (2*60+19) + (5*60+1))

        // Today from hub_chrono: 7:31 - 8:00 = -29 min, no pending.
        XCTAssertEqual(snap.today.officialBalanceMin, (7*60+31) - 480)
        XCTAssertEqual(snap.today.pendingDeltaMin, 0)

        // Expected checkout: 0:29 behind (projected) at 12:00 → leave by 12:29.
        let checkout = Calculator.expectedCheckout(stat: snap.today, generatedAt: snap.generatedAt)
        XCTAssertEqual(checkout, now.addingTimeInterval(29 * 60))
        let madrid = Calculator.madridCalendar(weekStartsMonday: true)
        XCTAssertEqual(checkout.map { TimeFmt.clock($0, calendar: madrid) }, "12:29")
        XCTAssertEqual(TimeFmt.clock(
            c.date(from: DateComponents(year: 2026, month: 6, day: 18, hour: 16, minute: 28))!,
            calendar: madrid), "16:28")
        // At/over target → no checkout time.
        XCTAssertNil(Calculator.expectedCheckout(
            stat: PeriodStat(label: "Today", officialBalanceMin: 15), generatedAt: now))

        // ----- leaveByScope: which backlog "Leave by" clears -----
        XCTAssertEqual(Calculator.leaveByStat(snap, scope: .none).label, "Today")
        XCTAssertEqual(Calculator.leaveByStat(snap, scope: .week).label, "This week")
        XCTAssertEqual(Calculator.leaveByStat(snap, scope: .month).label, "This month")
        // .year falls back to month when the year total is off, like Snapshot.stat(for:).
        XCTAssertEqual(Calculator.leaveByStat(snap, scope: .year).label, "This month")
        var withYear = snap
        withYear.year = PeriodStat(label: "This year", officialBalanceMin: -1000)
        XCTAssertEqual(Calculator.leaveByStat(withYear, scope: .year).label, "This year")

        // Week projected = -460 + 440 = -20 → 12:20, a different answer from today's 12:29.
        let weekLeave = Calculator.expectedCheckout(
            stat: Calculator.leaveByStat(snap, scope: .week), generatedAt: snap.generatedAt)
        XCTAssertEqual(weekLeave.map { TimeFmt.clock($0, calendar: madrid) }, "12:20")
        // Month projected = -367 + 440 = +73, already ahead → no time at all.
        XCTAssertNil(Calculator.expectedCheckout(
            stat: Calculator.leaveByStat(snap, scope: .month), generatedAt: snap.generatedAt))

        // A backlog spilling past midnight must not render as a bare early-morning time.
        var deep = PeriodStat(label: "This month")
        deep.officialBalanceMin = -(13 * 60)
        let spill = try XCTUnwrap(Calculator.expectedCheckout(stat: deep, generatedAt: now))
        XCTAssertEqual(TimeFmt.clock(spill, calendar: madrid), "01:00")
        XCTAssertEqual(TimeFmt.clock(spill, since: now, calendar: madrid), "01:00 (+1d)")
        XCTAssertEqual(TimeFmt.clock(now, since: now, calendar: madrid), "12:00")
    }

    // MARK: config round-trip

    /// `Config` overrides the synthesized decoder, so a field missing its
    /// `decodeIfPresent` line compiles fine and then silently resets on every load.
    func testConfigRoundTripAndLegacyFile() throws {
        XCTAssertEqual(Config().leaveByScope, .none)

        var custom = Config()
        custom.leaveByScope = .month
        custom.barMetric = .today
        let back = try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(custom))
        XCTAssertEqual(back.leaveByScope, .month)
        XCTAssertEqual(back.barMetric, .today)

        // A config.json written before the field existed must still load.
        let legacy = try XCTUnwrap(#"{"tenant":"x","userId":"1"}"#.data(using: .utf8))
        let old = try JSONDecoder().decode(Config.self, from: legacy)
        XCTAssertEqual(old.leaveByScope, .none)
        XCTAssertEqual(old.tenant, "x")
    }

    // MARK: pending change-requests across months

    /// The year figure counts pending requests from past months, so the menu list
    /// has to span the year too — otherwise it empties out after a month rollover
    /// while "This year" still shows a pending total.
    func testMergePendingAcrossMonths() throws {
        let jun15 = PendingRequest(id: "1275258", dateString: "2026-06-15", proposedMin: 8 * 60 + 14,
                                   currentLoggedMin: 5 * 60 + 55)
        let jun17 = PendingRequest(id: "1283627", dateString: "2026-06-17", proposedMin: 8 * 60,
                                   currentLoggedMin: 2 * 60 + 59)
        let current = [jun15, jun17]
        let may = PendingRequest(id: "1200001", dateString: "2026-05-04", proposedMin: 8 * 60,
                                 currentLoggedMin: 400)
        let apr = PendingRequest(id: "1100002", dateString: "2026-04-02", proposedMin: 7 * 60,
                                 currentLoggedMin: 300)

        // Mirrors BizneoClient.refresh(): current month first, then the year cache's
        // `.values` — a Dictionary, hence unordered, hence the sort.
        let cache: [Int: [PendingRequest]] = [5: [may], 4: [apr]]
        let merged = Calculator.mergePending([current] + cache.values.map { $0 })
        XCTAssertEqual(merged.count, 4)
        XCTAssertEqual(merged.map(\.dateString),
                       ["2026-04-02", "2026-05-04", "2026-06-15", "2026-06-17"])

        // A past month holding a stale copy of a current-month request must not win:
        // the cache only refreshes every 3h, the current month is resolved every pass.
        let stale = PendingRequest(id: "1275258", dateString: "2026-06-15", proposedMin: 1,
                                   currentLoggedMin: 0)
        let deduped = Calculator.mergePending([current, [stale]])
        XCTAssertEqual(deduped.count, 2)
        XCTAssertEqual(deduped.first(where: { $0.id == "1275258" })?.proposedMin, 8 * 60 + 14)

        // Empty cache (enableYearTotal off, or January) → current month untouched.
        XCTAssertEqual(Calculator.mergePending([current] + []).map(\.id), current.map(\.id))
        XCTAssertTrue(Calculator.mergePending([]).isEmpty)
    }

    // MARK: pending absences (time off awaiting approval)

    func testParsePendingAbsences() throws {
        let html = try fixture("absences")
        let list = try XCTUnwrap(TimesheetParser.parsePendingAbsences(html, year: 2026))
        // February's spill-over copy of Mar 2, the approved Mar 11 and the rejected Mar 4 are skipped.
        XCTAssertEqual(list.map(\.dateString),
                       ["2026-03-02", "2026-03-12", "2026-03-13", "2026-03-14", "2026-03-15", "2026-03-16"])
        XCTAssertEqual(list.first, PendingAbsence(id: "9000001", dateString: "2026-03-02", type: "Type A", halfDay: false))
        XCTAssertEqual(list[1], PendingAbsence(id: "9000002", dateString: "2026-03-12",
                                               type: "Type B - (Second half)", halfDay: true))
        // Mar 16's cell lists its attributes in another order.
        XCTAssertEqual(list.last, PendingAbsence(id: "9000003", dateString: "2026-03-16", type: "Type B", halfDay: false))

        // Dates come from each month's position: with one missing they'd shift, so nothing.
        var eleven = html
        eleven.replaceSubrange(try XCTUnwrap(eleven.range(of: #"class="calendar-month""#)), with: #"class="x""#)
        XCTAssertNil(TimesheetParser.parsePendingAbsences(eleven, year: 2026))
        XCTAssertNil(TimesheetParser.parsePendingAbsences("", year: 2026))
    }

    func testAbsenceRequests() throws {
        let absences = try XCTUnwrap(TimesheetParser.parsePendingAbsences(try fixture("absences"), year: 2026))
        // Rows as my-logs shows them: workdays at a full deficit, the weekend without a balance.
        let days = [
            DayLog(dateString: "2026-03-02", scheduleName: "Mon-Thu", expectedMin: 480, loggedMin: 0, balanceMin: -480),
            DayLog(dateString: "2026-03-12", scheduleName: "Mon-Thu", expectedMin: 480, loggedMin: 0, balanceMin: -480),
            DayLog(dateString: "2026-03-13", scheduleName: "Friday", expectedMin: 360, loggedMin: 0, balanceMin: -360),
            DayLog(dateString: "2026-03-14"), DayLog(dateString: "2026-03-15"),
            DayLog(dateString: "2026-03-16", scheduleName: "Mon-Thu", expectedMin: 480, loggedMin: 0, balanceMin: -480),
        ]
        let reqs = Calculator.absenceRequests(absences, days: days, dayOffNames: ["Fridom"], today: "2026-03-13")
        // Full day → 8:00, half day → 4:00, the Friday → 6:00; weekend: no balance; Mar 16: after today.
        XCTAssertEqual(reqs.map(\.dateString), ["2026-03-02", "2026-03-12", "2026-03-13"])
        XCTAssertEqual(reqs.map(\.deltaMin), [480, 240, 360])
        XCTAssertEqual(reqs.first?.absenceType, "Type A")

        // Once Mar 16 has come it counts too, and both days of absence 9000003 stay listed.
        let later = Calculator.absenceRequests(absences, days: days, dayOffNames: ["Fridom"], today: "2026-03-16")
        XCTAssertEqual(Calculator.mergePending([later]).filter { $0.id == "9000003" }.map(\.dateString),
                       ["2026-03-13", "2026-03-16"])

        // A day off is corrected already, and a day whose row shows no balance isn't counted
        // by Bizneo; days without a row (here all others) get nothing either.
        let fridom = [DayLog(dateString: "2026-03-13", scheduleName: "Fridom", expectedMin: 360,
                             loggedMin: 0, balanceMin: -360),
                      DayLog(dateString: "2026-03-12", scheduleName: "Mon-Thu", expectedMin: 480)]
        XCTAssertTrue(Calculator.absenceRequests(absences, days: fridom, dayOffNames: ["Fridom"],
                                                 today: "2026-03-31").isEmpty)

        // In the snapshot they're pending: Bizneo's own figure stays as it is.
        var cfg = Config()
        cfg.includePending = true
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Madrid")!
        let now = c.date(from: DateComponents(year: 2026, month: 3, day: 13, hour: 12))!
        let snap = Calculator.makeSnapshot(config: cfg, hubChrono: nil, monthBalanceMin: nil, monthLoggedMin: nil,
                                           days: days, pending: reqs, now: now)
        XCTAssertEqual(snap.week.officialBalanceMin, -480 - 360)    // Mon 9 .. Fri 13
        XCTAssertEqual(snap.week.pendingDeltaMin, 240 + 360)
        XCTAssertEqual(snap.month.pendingDeltaMin, 480 + 240 + 360)
        XCTAssertEqual(snap.today.projectedBalanceMin, 0)
    }

    // MARK: menu-bar clock state

    /// Bizneo reports "never checked in" and "checked out" as the same `.stopped`
    /// status, so the three stopped sub-states are inferred from today's figures.
    func testBarState() throws {
        let working = TimesheetParser.parseChronoState(try fixture("chrono_working")).status
        let paused = TimesheetParser.parseChronoState(try fixture("chrono_paused")).status
        let stopped = TimesheetParser.parseChronoState(try fixture("chrono_stopped")).status

        let freshDay = PeriodStat(label: "Today", loggedMin: 0, expectedMin: 480, officialBalanceMin: -480)
        XCTAssertEqual(BarState.derive(chrono: working, today: freshDay), .working)
        XCTAssertEqual(BarState.derive(chrono: paused, today: freshDay), .onBreak)

        // The state this feature exists for.
        XCTAssertEqual(BarState.derive(chrono: stopped, today: freshDay), .notCheckedIn)
        XCTAssertTrue(BarState.derive(chrono: stopped, today: freshDay).needsAttention)

        // Deliberate early stop: same deficit, but not a "you forgot" warning.
        let short = PeriodStat(label: "Today", loggedMin: 400, expectedMin: 480, officialBalanceMin: -80)
        XCTAssertEqual(BarState.derive(chrono: stopped, today: short), .checkedOutEarly)
        XCTAssertFalse(BarState.derive(chrono: stopped, today: short).needsAttention)

        let complete = PeriodStat(label: "Today", loggedMin: 480, expectedMin: 480, officialBalanceMin: 0)
        XCTAssertEqual(BarState.derive(chrono: stopped, today: complete), .doneForToday)

        // Pending (unapproved) changes count towards the target, matching the
        // "missing" figure on the Today row.
        let viaPending = PeriodStat(label: "Today", loggedMin: 0, expectedMin: 480,
                                    officialBalanceMin: -480, pendingDeltaMin: 480)
        XCTAssertEqual(BarState.derive(chrono: stopped, today: viaPending), .doneForToday)

        // Weekend / holiday / company day off — Calculator zeroes expected minutes.
        let dayOff = PeriodStat(label: "Today", loggedMin: 0, expectedMin: 0, officialBalanceMin: 0)
        XCTAssertEqual(BarState.derive(chrono: stopped, today: dayOff), .offDuty)

        XCTAssertEqual(BarState.derive(chrono: .unknown, today: freshDay), .unknown)
        XCTAssertEqual(BarState.derive(chrono: nil, today: freshDay), .unknown)
    }

    /// A healthy weekly total (what the bar shows by default) must not mask a
    /// forgotten check-in today.
    func testBarStateIgnoresBarMetric() throws {
        let stopped = TimesheetParser.parseChronoState(try fixture("chrono_stopped"))
        var snap = Snapshot(today: PeriodStat(label: "Today", loggedMin: 0, expectedMin: 480,
                                              officialBalanceMin: -480),
                            week: PeriodStat(label: "This week", officialBalanceMin: 120),
                            month: PeriodStat(label: "This month", officialBalanceMin: 300),
                            pending: [], monthLoggedMin: nil, generatedAt: Date())
        snap.chrono = stopped
        XCTAssertGreaterThan(snap.stat(for: .week).projectedBalanceMin, 0)
        XCTAssertEqual(snap.barState, .notCheckedIn)
    }
}
