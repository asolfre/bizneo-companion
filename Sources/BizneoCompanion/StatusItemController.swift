import Foundation
import Cocoa
import BizneoCore

/// Owns the menu-bar status item and drives periodic refreshes.
@MainActor
final class StatusItemController: NSObject {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private var config: Config
    private var client: BizneoClient
    private var timer: Timer?
    private var lastError: String?   // the last *refresh* failed; nil once one succeeds
    private var clockBusy = false
    private var lastRefreshAt: Date?
    private var displayTimer: Timer?
    /// Period stats + their menu items, for in-place live-tick updates.
    /// `secondsLive` = show H:MM:SS while the timer runs (Today only).
    private var periodRows: [(stat: PeriodStat, item: NSMenuItem, secondsLive: Bool)] = []
    private var settingsWC: SettingsWindowController?

    // MARK: Reminder state (#16). In memory only: a restart can repeat one reminder.
    private var reminderTimer: Timer?
    private var reminderBusy = false
    /// When the last refresh attempt finished, successful or not (see
    /// `Reminders.Context.lastAttemptAt`). `lastRefreshAt` only moves on success.
    private var lastAttemptAt: Date?
    private var lastRemindedAt: Date?
    private var lastFailureNoticeAt: Date?
    private lazy var notifier = ReminderNotifier { [weak self] in self?.handleReminderAction($0) }
    private static let snoozeKey = "remindersSnoozedDay"

    // MARK: Slack sync (#13)
    /// Cached so a refresh doesn't hit the Keychain. nil while the sync is off.
    private var slackToken: String?
    /// Last target Slack confirmed, to skip re-clearing an already-cleared status.
    private var lastSlackTarget: SlackStatus.Target?

    init(config: Config) {
        self.config = config
        self.client = BizneoClient(config: config)
        self.slackToken = config.slackSync ? SlackToken.read() : nil
        super.init()
    }

    func start(demo: Snapshot? = nil) {
        menu.autoenablesItems = false
        statusItem.menu = menu
        if let demo { apply(demo); return }   // no timer, no fetch, no reminders
        setStatus(look: .loading, text: "", color: .secondaryLabelColor, dimText: true)
        rebuildMenu(snapshot: nil)
        scheduleTimer()
        refresh()
        startReminders()
        // The app is usually inactive, and macOS holds distributed notifications for
        // inactive apps unless told otherwise.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(refreshRequested), name: ClockCLI.refreshRequest,
            object: nil, suspensionBehavior: .deliverImmediately)
    }

    /// `--clock` ran. Any process can post this, so at most one refresh per 5 seconds.
    @objc private func refreshRequested() {
        let now = Date()
        if let last = lastRefreshRequest, now.timeIntervalSince(last) < 5 { return }
        lastRefreshRequest = now
        refresh()
    }
    private var lastRefreshRequest: Date?

    private func scheduleTimer() {
        timer?.invalidate()
        let interval = TimeInterval(max(60, config.refreshSeconds))
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
    }

    // MARK: - Refresh

    func refresh() {
        guard !Demo.isActive else { return }
        Task { await performRefresh() }
    }

    /// The awaitable form, so a reminder can refresh and then decide on fresh data.
    private func performRefresh() async {
        // Fade the current content while the request is in flight; keep the icon so
        // the item doesn't flicker on every refresh cycle.
        if let c = barContent() {
            setStatus(look: c.look, text: c.text, color: c.color, dimText: true)
        } else {
            setStatus(look: .loading, text: "", color: .secondaryLabelColor, dimText: true)
        }
        do {
            let snap = try await client.refresh()
            lastError = nil
            apply(snap)
        } catch {
            client.invalidateCookie()
            lastError = (error as? BizneoError)?.errorDescription ?? error.localizedDescription
            applyError()
        }
        lastAttemptAt = Date()
    }

    private var latest: Snapshot?
    private func apply(_ snap: Snapshot) {
        latest = snap
        // The demo's clock is fixed at 10:00 (see `Demo.snapshot`); its live tick
        // counts from now.
        lastRefreshAt = Demo.isActive ? Date() : snap.generatedAt
        refreshTitle()
        rebuildMenu(snapshot: snap)
        startOrStopDisplayTimer()
        syncSlack(snap.barState)
    }

    // MARK: - Slack (#13)

    /// Only from `apply`: a failed refresh (`applyError`) must not touch Slack, and
    /// `doClock` already ends in a refresh.
    private func syncSlack(_ state: BarState) {
        guard config.slackSync, let token = slackToken,
              let target = SlackStatus.target(for: state) else { return }
        // Working/break statuses are re-sent every refresh to roll the expiry forward,
        // so a quit or sleep lets Slack drop them by itself. Anything else (a clear,
        // or presence alone) is sent once per change.
        let renews = config.slackMode.setsStatus && !target.clears
        if !renews && target == lastSlackTarget { return }
        let mode = config.slackMode
        let expiresAt = Date().addingTimeInterval(TimeInterval(2 * config.refreshSeconds))
        Task {
            do {
                let result = try await SlackStatus.push(target, mode: mode, token: token, expiresAt: expiresAt)
                lastSlackTarget = result == .applied ? target : nil
            } catch {
                lastSlackTarget = nil   // retry on the next refresh
                NSLog("Slack sync failed: \(error.localizedDescription)")
            }
        }
    }

    /// Whether quitting would leave a sticky `away` behind: presence has no expiry,
    /// unlike our statuses.
    var slackPresenceNeedsReset: Bool {
        config.slackSync && config.slackMode.setsPresence && slackToken != nil
            && lastSlackTarget?.presence == "away"
    }

    /// Hand presence back to `auto` before quitting. Waits at most 3 s so Quit never
    /// hangs on the network.
    /// ponytail: a crash or force-quit still leaves `away`; it clears on the next launch's push.
    func resetSlackPresence() async {
        guard slackPresenceNeedsReset, let token = slackToken else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                _ = try? await SlackStatus.push(SlackStatus.disabled, mode: .presenceOnly,
                                                token: token, expiresAt: Date())
            }
            group.addTask { try? await Task.sleep(nanoseconds: 3_000_000_000) }
            await group.next()
            group.cancelAll()
        }
    }

    // MARK: - Live tick

    /// Whether the chronometer is currently running.
    ///
    /// Not gated on `enableClockActions`: that flag decides whether *we* may clock
    /// in/out, but the Bizneo timer runs (and the balance grows) either way.
    private var isWorking: Bool {
        latest?.chrono?.status == .working
    }

    /// Whether displayed values should count up between refreshes.
    private var isLive: Bool { config.liveTick && isWorking }

    /// Live projected balance for a period, in seconds (adds time since last refresh
    /// while the timer runs).
    private func liveSeconds(_ s: PeriodStat) -> Int {
        let elapsed = isLive ? Int(Date().timeIntervalSince(lastRefreshAt ?? Date())) : 0
        return s.liveSeconds(working: isLive, elapsedSinceRefresh: elapsed)
    }

    private func colorForSeconds(_ secs: Int) -> NSColor {
        secs < 0 ? .systemRed : (secs > 0 ? .systemGreen : .labelColor)
    }

    /// Menu-bar text for a period's live balance (H:MM, or H:MM:SS when configured).
    private func barText(_ s: PeriodStat) -> String {
        let secs = liveSeconds(s)
        if isLive && config.barShowSecondsWhileWorking {
            return TimeFmt.signedHMS(secs)
        }
        let sign = secs < 0 ? -1 : 1
        return TimeFmt.signed(sign * (abs(secs) / 60))
    }

    private func refreshTitle() {
        guard let c = barContent() else { return }
        setStatus(look: c.look, text: c.text, color: c.color, dimText: false)
    }

    private func startOrStopDisplayTimer() {
        if isLive {
            guard displayTimer == nil else { return }
            let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(t, forMode: .common)
            displayTimer = t
        } else {
            displayTimer?.invalidate()
            displayTimer = nil
        }
    }

    private func tick() {
        guard isLive else { startOrStopDisplayTimer(); return }
        refreshTitle()
        for row in periodRows { stylePeriod(row.item, row.stat, secondsLive: row.secondsLive) }
    }

    // MARK: - Bar appearance

    /// How a `BarState` presents in the menu bar.
    private struct BarLook {
        /// SF Symbol name; nil = no icon at all.
        var symbol: String?
        /// Emoji used when the symbol isn't available on this macOS version.
        var fallback: String
        /// nil = template image, i.e. it follows the menu-bar tint and dark mode.
        /// A colour makes the icon stand out — reserved for states needing action.
        var tint: NSColor?
        /// Fade the balance text (states where nothing is expected of you).
        var dim: Bool = false
        /// VoiceOver description. No tooltip on the bar: macOS 27.2 leaves status-item
        /// tooltips stuck on screen, following the pointer.
        var label: String

        static let loading = BarLook(symbol: "hourglass", fallback: "⏳", tint: nil, dim: true,
                                     label: "Loading…")
        static let error = BarLook(symbol: "exclamationmark.triangle.fill", fallback: "⚠︎",
                                   tint: .systemOrange, label: "Couldn't reach Bizneo")
    }

    /// Icon table. The icon carries the *clock state*; the text keeps carrying the
    /// balance sign in red/green, so the two never compete. Orange appears in the
    /// bar only when something is actually owed.
    private func look(for state: BarState) -> BarLook {
        switch state {
        case .working:
            return BarLook(symbol: "play.circle.fill", fallback: "●", tint: nil,
                           label: "Clocked in — timer running")
        case .onBreak:
            return BarLook(symbol: "pause.circle.fill", fallback: "⏸", tint: nil,
                           label: "On a break — timer paused")
        case .notCheckedIn:
            return BarLook(symbol: "clock.badge.exclamationmark", fallback: "⚠︎", tint: .systemOrange,
                           label: "Not clocked in — you owe hours today")
        case .checkedOutEarly:
            return BarLook(symbol: "stop.circle", fallback: "○", tint: nil, dim: true,
                           label: "Checked out — today's target not met")
        case .doneForToday:
            return BarLook(symbol: "checkmark.circle", fallback: "✓", tint: nil, dim: true,
                           label: "Checked out — today complete")
        case .offDuty:
            return BarLook(symbol: nil, fallback: "", tint: nil, dim: true,
                           label: "No hours expected today")
        case .unknown:
            return BarLook(symbol: "questionmark.circle", fallback: "?", tint: nil, dim: true,
                           label: "Clock state unknown — Bizneo's markup may have changed")
        }
    }

    /// Icon + text + colour for the current snapshot, or nil before the first one.
    private func barContent() -> (look: BarLook, text: String, color: NSColor)? {
        guard let s = latest else { return nil }
        let state = s.barState
        // The one state worth shouting about: swap the balance for a call to action
        // so the item changes *shape*, not just gains a mark. Suppressed when the
        // app may not clock in for you — then the icon alone carries the warning.
        if state.needsAttention && config.enableClockActions {
            return (look(for: state), "Check in", .systemOrange)
        }
        let stat = s.stat(for: config.barMetric)
        return (look(for: state), barText(stat), colorForSeconds(liveSeconds(stat)))
    }

    private func applyError() {
        displayTimer?.invalidate()
        displayTimer = nil
        var errorLook = BarLook.error
        if let err = lastError { errorLook.label = err }
        setStatus(look: errorLook, text: "", color: .systemOrange, dimText: false)
        rebuildMenu(snapshot: latest)
    }

    // MARK: - Status item rendering

    /// Gap between the state icon and the balance text, in points.
    private static let iconTitleGap: CGFloat = 4

    /// Draw the status item: leading SF Symbol plus the balance text.
    private func setStatus(look: BarLook, text: String, color: NSColor, dimText: Bool) {
        guard let button = statusItem.button else { return }
        var title = text
        if let name = look.symbol, let img = barIcon(name, tint: look.tint, description: look.label) {
            // Padding only when there's a title to keep clear of; an icon-only state
            // would otherwise sit visibly off-centre.
            button.image = title.isEmpty ? img : padded(img, trailing: Self.iconTitleGap)
            button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
            button.imageHugsTitle = true   // the baked-in padding is then the only gap
        } else {
            // No symbol, or unavailable on this macOS: fall back to the emoji glyph.
            button.image = nil
            button.imagePosition = .noImage
            if look.symbol != nil && !look.fallback.isEmpty {
                title = title.isEmpty ? look.fallback : look.fallback + " " + title
            }
        }
        let faded = dimText || look.dim
        button.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: faded ? color.withAlphaComponent(0.5) : color,
        ])
    }

    /// An SF Symbol sized to sit next to the 13pt title. Template unless tinted, so
    /// it follows the menu-bar appearance (dark mode, tinting, reduce transparency).
    /// Returns nil when the symbol is unavailable, so callers can fall back.
    private func barIcon(_ name: String, tint: NSColor?, description: String) -> NSImage? {
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: description) else { return nil }
        var cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        if let tint { cfg = cfg.applying(NSImage.SymbolConfiguration(hierarchicalColor: tint)) }
        guard let img = base.withSymbolConfiguration(cfg) else { return nil }
        img.isTemplate = (tint == nil)   // tinted images must opt out of templating
        img.accessibilityDescription = description
        return img
    }

    /// The bar's icon for a look, for a menu row: same symbol, same tint.
    private func icon(_ look: BarLook) -> NSImage? {
        look.symbol.flatMap { barIcon($0, tint: look.tint, description: look.label) }
    }

    /// A copy of `img` with transparent padding on its trailing edge, so the icon
    /// doesn't collide with the balance's leading "−". NSButton on macOS has no
    /// image/title spacing property (`imageEdgeInsets` is UIKit-only), so the gap
    /// has to live inside the image itself.
    private func padded(_ img: NSImage, trailing: CGFloat) -> NSImage {
        let size = NSSize(width: img.size.width + trailing, height: img.size.height)
        let out = NSImage(size: size, flipped: false) { _ in
            img.draw(at: .zero, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        // Template images draw as black + alpha, so the copy re-tints just the same.
        out.isTemplate = img.isTemplate
        out.accessibilityDescription = img.accessibilityDescription
        return out
    }

    // MARK: - Menu

    private func rebuildMenu(snapshot: Snapshot?) {
        menu.removeAllItems()
        periodRows.removeAll()

        func addError(_ err: String) {
            menu.addItem(info(err, icon: icon(.error)))
            // Before the "cookie" match: logging in again doesn't lift a macOS block.
            if err == BizneoError.chromeAccessBlocked.errorDescription {
                menu.addItem(actionItem("Open Privacy & Security…", #selector(openPrivacySettings)))
            } else if err.contains("logged in") || err.contains("cookie") {
                menu.addItem(actionItem("Open Bizneo to log in", #selector(openBizneo)))
            }
        }

        // The demo leaves the version out, so README screenshots survive a release.
        let title = Demo.isActive ? AppInfo.name : "\(AppInfo.name) v\(AppInfo.displayVersion)"
        if let s = snapshot {
            menu.addItem(header(title))
            // The figures below are the last good ones; say why the icon is ⚠︎
            // (most often an expired session).
            if let err = lastError {
                addError(err)
                menu.addItem(.separator())
            }
            menu.addItem(periodItem(s.today, isToday: true))
            menu.addItem(periodItem(s.week))
            menu.addItem(periodItem(s.month))
            if let year = s.year { menu.addItem(periodItem(year)) }

            if config.enableClockActions, let chrono = s.chrono {
                menu.addItem(.separator())
                addClockSection(chrono, state: s.barState, today: s.today)
            }

            let pend = s.pending.filter { $0.proposedMin != nil }
            if config.includePending && !pend.isEmpty {
                menu.addItem(.separator())
                let head = NSMenuItem(title: "Pending changes (\(pend.count))", action: nil, keyEquivalent: "")
                let sub = NSMenu()
                for p in pend.sorted(by: { $0.dateString < $1.dateString }) {
                    sub.addItem(pendingItem(p))
                }
                head.submenu = sub
                menu.addItem(head)
            }

            menu.addItem(.separator())
            menu.addItem(info((lastError == nil ? "Updated " : "Last successful update ") + timeString(s.generatedAt)))
        } else if let err = lastError {
            menu.addItem(header(title))
            addError(err)
            menu.addItem(.separator())
        } else {
            menu.addItem(info("Loading…", icon: icon(.loading)))
            menu.addItem(.separator())
        }

        menu.addItem(actionItem("Refresh now", #selector(refreshNow), key: "r"))
        menu.addItem(actionItem("Open Bizneo timesheet", #selector(openBizneo)))
        menu.addItem(actionItem("Settings…", #selector(openSettings), key: ","))
        menu.addItem(.separator())
        menu.addItem(actionItem("Quit", #selector(quit), key: "q"))
    }

    private func periodItem(_ s: PeriodStat, isToday: Bool = false) -> NSMenuItem {
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        stylePeriod(item, s, secondsLive: isToday)
        item.isEnabled = true
        if s.hasPending {
            item.toolTip = "Includes \(TimeFmt.signed(s.pendingDeltaMin)) of pending (unapproved) changes."
        }
        periodRows.append((s, item, isToday))
        return item
    }

    /// Title and dot for a period row, both coloured by the balance sign like the
    /// bar's text. Seconds (H:MM:SS) tick while the timer runs per
    /// `config.dropdownSecondsScope` (`none`/`today`/`all`); otherwise H:MM.
    private func stylePeriod(_ item: NSMenuItem, _ s: PeriodStat, secondsLive: Bool) {
        let secs = liveSeconds(s)
        let color = colorForSeconds(secs)
        let showSeconds = isLive && {
            switch config.dropdownSecondsScope {
            case .none:  return false
            case .today: return secondsLive   // true only for the Today row
            case .all:   return true
            }
        }()
        let mag = showSeconds ? hmsMagnitude(secs) : TimeFmt.plain(abs(secs) / 60)
        // Without a font an attributed title falls back to Helvetica 12, and
        // without a colour to black, even in dark mode.
        let font = NSFont.menuFont(ofSize: 0)
        let plain: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
        let title = NSMutableAttributedString(string: "\(s.label):  ", attributes: plain)
        title.append(NSAttributedString(string: "\(secs < 0 ? "missing" : "ahead") \(mag)",
                                        attributes: [.font: font, .foregroundColor: color]))
        if s.hasPending {
            title.append(NSAttributedString(
                string: "   (official \(TimeFmt.signed(s.officialBalanceMin)), pending \(TimeFmt.signed(s.pendingDeltaMin)))",
                attributes: plain))
        }
        item.attributedTitle = title
        item.image = secs == 0 ? barIcon("circle", tint: nil, description: "On target")
            : barIcon("circle.fill", tint: color, description: secs < 0 ? "Behind" : "Ahead")
    }

    private func hmsMagnitude(_ secs: Int) -> String {
        let a = abs(secs)
        return String(format: "%d:%02d:%02d", a / 3600, (a % 3600) / 60, a % 60)
    }

    // MARK: - Clock (chronometer) section

    /// Last project id used for check-in (persisted in UserDefaults). The demo
    /// neither reads nor writes it: a fixture project must never reach a real check-in.
    private var lastProjectId: String? {
        get { Demo.isActive ? nil : UserDefaults.standard.string(forKey: ChronoAction.lastProjectIdKey) }
        set { if !Demo.isActive { UserDefaults.standard.set(newValue, forKey: ChronoAction.lastProjectIdKey) } }
    }

    private var modeLabel: String { config.defaultTelework ? "telework" : "office" }

    private func projectName(_ id: String?, in projects: [ChronoProject]) -> String {
        guard let id, !id.isEmpty else { return "no project" }
        return projects.first(where: { $0.id == id })?.name ?? "project \(id)"
    }

    /// One-line summary of a stopped clock. Bizneo reports "never checked in" and
    /// "checked out" as the same `.stopped` status, so `BarState` is what tells
    /// "you forgot" apart from "you're done".
    private func stoppedSummary(_ state: BarState, today: PeriodStat) -> String {
        let missing = TimeFmt.plain(max(0, -today.projectedBalanceMin))
        switch state {
        case .notCheckedIn:
            return "Not clocked in · missing \(missing) today"
        case .checkedOutEarly:
            return "Checked out · logged \(TimeFmt.plain(today.loggedMin)), missing \(missing)"
        case .doneForToday:
            return "Checked out · today complete"
        case .offDuty:
            return "No hours expected today"
        default:
            return "Not clocked in"   // unreachable: clock is running
        }
    }

    /// Each row shows the bar's icon for its state; an action shows the icon of the
    /// state it leads to (Take break → pause, Check out → stop).
    private func addClockSection(_ chrono: ChronoState, state: BarState, today: PeriodStat) {
        let busy = clockBusy
        let workingIcon = icon(look(for: .working))
        let checkOutItem = actionItem("Check out…", #selector(checkOut), enabled: !busy,
                                      icon: icon(look(for: .checkedOutEarly)))
        switch state {
        case .working:
            let since = chrono.startedAt.flatMap(clockTime(_:))
            menu.addItem(info("Working (\(modeLabel))" + (since.map { " · since \($0)" } ?? ""), icon: workingIcon))
            if let leaveBy = expectedCheckoutText() {
                menu.addItem(info("Leave by \(leaveBy)",
                                  icon: barIcon("figure.walk.departure", tint: nil, description: "Leave by")))
            }
            menu.addItem(actionItem("Take break", #selector(takeBreak), enabled: !busy,
                                    icon: icon(look(for: .onBreak))))
            menu.addItem(checkOutItem)
        case .onBreak:
            let since = chrono.startedAt.flatMap(clockTime(_:))
            menu.addItem(info("On break" + (since.map { " · since \($0)" } ?? ""), icon: icon(look(for: .onBreak))))
            menu.addItem(actionItem("Resume", #selector(resumeWork), enabled: !busy, icon: workingIcon))
            menu.addItem(checkOutItem)
        case .notCheckedIn, .checkedOutEarly, .doneForToday, .offDuty:
            menu.addItem(info(stoppedSummary(state, today: today), icon: icon(look(for: state))))
            // Quick check-in with the last-used (or configured default) project.
            let quickId = ChronoAction.quickProjectId(lastProjectId: lastProjectId, config: config)
            let quick = actionItem("Check in · \(projectName(quickId, in: chrono.projects)) (\(modeLabel))",
                                   #selector(checkInQuick), enabled: !busy, icon: workingIcon)
            menu.addItem(quick)
            // Full picker.
            // AppKit draws the submenu arrow itself.
            let checkIn = NSMenuItem(title: "Check in (\(modeLabel))", action: nil, keyEquivalent: "")
            checkIn.isEnabled = !busy
            checkIn.image = workingIcon
            let sub = NSMenu()
            let none = NSMenuItem(title: "No project", action: #selector(checkInProject(_:)), keyEquivalent: "")
            none.target = self; none.representedObject = ""; none.isEnabled = !busy
            sub.addItem(none)
            if !chrono.projects.isEmpty { sub.addItem(.separator()) }
            for p in chrono.projects {
                let it = NSMenuItem(title: p.name, action: #selector(checkInProject(_:)), keyEquivalent: "")
                it.target = self; it.representedObject = p.id; it.isEnabled = !busy
                sub.addItem(it)
            }
            checkIn.submenu = sub
            menu.addItem(checkIn)
        case .unknown:
            // Previously the whole section was hidden here, which made a Bizneo
            // markup change impossible to spot. Say so instead.
            menu.addItem(info("Clock state unknown", icon: icon(look(for: .unknown))))
        }
        if busy { menu.addItem(info("   …working…")) }
    }

    private func pendingItem(_ p: PendingRequest) -> NSMenuItem {
        let when = prettyDate(p.dateString)
        let delta = TimeFmt.signed(p.deltaMin)
        if let type = p.absenceType {
            let item = NSMenuItem(title: "\(when): \(type)  (\(delta))",
                                  action: #selector(openAbsences), keyEquivalent: "")
            item.target = self
            item.toolTip = "Time off awaiting approval — click to open your Bizneo calendar."
            return item
        }
        let proposed = p.proposedMin.map { TimeFmt.plain($0) } ?? "?"
        let item = NSMenuItem(title: "\(when): proposes \(proposed)  (\(delta))",
                              action: #selector(openRequest(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = p.id
        item.toolTip = "Awaiting approval — click to open in Bizneo."
        return item
    }

    private func header(_ t: String) -> NSMenuItem {
        let i = NSMenuItem(title: t, action: nil, keyEquivalent: "")
        i.attributedTitle = NSAttributedString(string: t, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .bold),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        i.isEnabled = false
        return i
    }

    private func info(_ t: String, icon: NSImage? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: t, action: nil, keyEquivalent: "")
        i.isEnabled = false
        i.image = icon
        return i
    }

    private func actionItem(_ t: String, _ sel: Selector, key: String = "", enabled: Bool = true,
                            icon: NSImage? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: t, action: sel, keyEquivalent: key)
        i.target = self
        i.isEnabled = enabled
        i.image = icon
        return i
    }

    // MARK: - Clock actions

    @objc private func takeBreak() { doClock(.takeBreak) }
    @objc private func resumeWork() { doClock(.resume) }

    @objc private func checkInProject(_ sender: NSMenuItem) {
        let pid = (sender.representedObject as? String) ?? ""
        lastProjectId = pid
        doClock(.checkIn(projectIds: pid.isEmpty ? [] : [pid], telework: config.defaultTelework))
    }

    @objc private func checkInQuick() {
        let pid = ChronoAction.quickProjectId(lastProjectId: lastProjectId, config: config)
        doClock(.checkIn(projectIds: pid.map { [$0] } ?? [], telework: config.defaultTelework))
    }

    // MARK: - Alerts

    /// A tinted SF Symbol sized for an NSAlert's 64pt icon well.
    /// Returns nil when the symbol is unavailable, in which case the caller leaves
    /// `alert.icon` untouched and AppKit keeps its default.
    private func alertIcon(_ name: String, color: NSColor) -> NSImage? {
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        let cfg = NSImage.SymbolConfiguration(pointSize: 48, weight: .regular)
            .applying(NSImage.SymbolConfiguration(hierarchicalColor: color))
        let img = base.withSymbolConfiguration(cfg)
        img?.isTemplate = false   // keep the tint; symbol images default to template
        return img
    }

    @objc private func checkOut() {
        let alert = NSAlert()
        alert.messageText = "Check out?"
        alert.informativeText = "This will stop your Bizneo timer for today."
        alert.addButton(withTitle: "Check out")
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning
        if let icon = alertIcon("figure.walk.departure", color: .systemOrange) { alert.icon = icon }
        if alert.runModal() == .alertFirstButtonReturn {
            doClock(.checkOut)
        }
    }

    private func doClock(_ action: ChronoAction) {
        guard !clockBusy else { return }
        if Demo.isActive {
            if let s = latest { apply(Demo.perform(action, on: s)) }
            return
        }
        clockBusy = true
        rebuildMenu(snapshot: latest)
        Task { @MainActor in
            defer { clockBusy = false }
            do {
                _ = try await client.performChrono(action)
                self.refresh()   // reload state + balances
            } catch {
                client.invalidateCookie()
                // Not `lastError`: that means "the last refresh failed", which the
                // menu and the reminders read. A failed clock action isn't one.
                let message = (error as? BizneoError)?.errorDescription ?? error.localizedDescription
                // A clock action can come from a reminder while another app is in
                // front. Without activating, this modal opens behind other windows,
                // and the default-mode refresh timer waits until it's found.
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "Clock action failed"
                alert.informativeText = message
                alert.alertStyle = .critical
                if let icon = self.alertIcon("exclamationmark.triangle.fill", color: .systemRed) { alert.icon = icon }
                alert.runModal()
                switch error as? BizneoError {
                case .clockStateChanged?, .notAuthenticated?:
                    self.refresh()   // the menu was out of date; show what Bizneo has now
                default:
                    self.rebuildMenu(snapshot: self.latest)
                }
            }
        }
    }

    /// Format a chrono "data-from" like "2026-6-22 15:10:07" → "15:10".
    private func clockTime(_ s: String) -> String? {
        let parts = s.split(separator: " ")
        guard parts.count == 2 else { return nil }
        let hms = parts[1].split(separator: ":")
        guard hms.count >= 2 else { return nil }
        return "\(hms[0]):\(hms[1])"
    }

    /// Wall-clock time the user can leave to clear the configured backlog ("HH:MM",
    /// or "HH:MM (+1d)" when it spills past midnight), or nil when already at/over
    /// target. Anchored on the last refresh's snapshot, so it stays constant
    /// between refreshes. Scope comes from `Config.leaveByScope` — `.none` (the
    /// default) means today's own target, as before.
    private func expectedCheckoutText() -> String? {
        guard let s = latest else { return nil }
        let stat = Calculator.leaveByStat(s, scope: config.leaveByScope)
        guard let checkout = Calculator.expectedCheckout(stat: stat, generatedAt: s.generatedAt)
        else { return nil }
        let cal = Calculator.madridCalendar(weekStartsMonday: config.weekStartsMonday)
        return TimeFmt.clock(checkout, since: s.generatedAt, calendar: cal)
    }

    // MARK: - Actions

    @objc private func refreshNow() { refresh() }
    @objc private func openPrivacySettings() { ChromeAccess.openSettings() }

    @objc private func openBizneo() {
        if let url = URL(string: "https://\(config.host)/time-attendance/my-logs/\(config.userId)") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openRequest(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let url = URL(string: "https://\(config.host)/time-attendance/logged-time-requests/\(id)") else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func openAbsences() {
        if let url = URL(string: "https://\(config.host)/absences/my-own") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openSettings() {
        let wc = settingsWC ?? SettingsWindowController { [weak self] new in
            self?.applyConfig(new)
        }
        settingsWC = wc
        wc.show(config: config, projects: latest?.chrono?.projects ?? [])
    }

    /// Persist an edited config and bring the running app in line with it, so a
    /// change takes effect without a restart.
    private func applyConfig(_ new: Config) {
        // The quick "Check in" prefers the last project picked from the submenu,
        // which would otherwise shadow a default chosen here forever.
        if new.defaultProjectId != config.defaultProjectId { lastProjectId = nil }
        let oldSlackToken = slackToken
        let oldSlackMode = config.slackMode
        try? new.save()
        config = new
        slackToken = new.slackSync ? SlackToken.read() : nil
        lastSlackTarget = nil
        // Undo what the old setup wrote and the new one won't (sync off, token
        // replaced, or a narrower mode), so no "Working" or sticky "away" is left behind.
        if let old = oldSlackToken,
           let undo = SlackSyncMode.cleanup(from: oldSlackMode,
                                            to: old == slackToken ? new.slackMode : nil) {
            Task {
                do { _ = try await SlackStatus.push(SlackStatus.disabled, mode: undo, token: old, expiresAt: Date()) }
                catch { NSLog("Slack cleanup failed: \(error.localizedDescription)") }
            }
        }
        client = BizneoClient(config: new)   // drops the cached cookie and year totals
        scheduleTimer()                      // the interval may have changed
        // Rebuild now rather than waiting for the fetch: enableClockActions and
        // includePending change the menu's structure, and the fetch may fail.
        rebuildMenu(snapshot: latest)
        // refresh() repaints the bar from barContent() before it awaits, so a new
        // barMetric shows immediately.
        refresh()
        if !new.remindersEnabled { notifier.withdraw() }
        else { notifier.requestPermission() }   // no-op once macOS has an answer
    }

    // MARK: - Reminders (#16)

    private func startReminders() {
        if config.remindersEnabled { notifier.requestPermission() }
        // .common, like the display timer: keep ticking while the menu or an alert is open.
        let t = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reminderTick() }
        }
        RunLoop.main.add(t, forMode: .common)
        reminderTimer = t
    }

    private func reminderContext() -> Reminders.Context {
        Reminders.Context(
            now: Date(),
            calendar: Calculator.madridCalendar(weekStartsMonday: config.weekStartsMonday),
            windows: Reminders.windows(config.reminderWindows),
            intervalMinutes: config.reminderIntervalMinutes,
            screenActive: screenActive,
            snoozedDay: UserDefaults.standard.string(forKey: Self.snoozeKey),
            state: latest?.barState,
            refreshFailed: lastError != nil,
            lastAttemptAt: lastAttemptAt,
            lastRemindedAt: lastRemindedAt,
            lastFailureNoticeAt: lastFailureNoticeAt)
    }

    private func reminderTick() {
        guard !reminderBusy else { return }
        guard config.remindersEnabled else { notifier.withdraw(); return }
        guard !clockBusy else { return }   // a clock action is about to change the state
        let step = Reminders.next(reminderContext(), justRefreshed: false)
        guard step == .refresh else { actOn(step); return }
        reminderBusy = true
        Task {
            await performRefresh()
            reminderBusy = false
            guard config.remindersEnabled, !clockBusy else { return }
            actOn(Reminders.next(reminderContext(), justRefreshed: true))
        }
    }

    private func actOn(_ step: Reminders.Step) {
        switch step {
        case .idle: notifier.withdraw()
        case .wait, .refresh: break
        case .remind:
            guard let s = latest else { return }
            postReminder(for: s)
            lastRemindedAt = Date()
        case .failureNotice:
            notifier.post(.failure, title: "Can't check your Bizneo status",
                          body: lastError ?? "Bizneo couldn't be reached.")
            lastFailureNoticeAt = Date()
        }
    }

    private func postReminder(for s: Snapshot) {
        let canClock = config.enableClockActions
        switch s.barState {
        case .notCheckedIn:
            notifier.post(canClock ? .checkIn : .plain, title: "You haven't checked in",
                          body: "Hours are expected today and the clock isn't running.")
        case .checkedOutEarly:
            let left = TimeFmt.plain(max(0, -s.today.projectedBalanceMin))
            notifier.post(canClock ? .checkIn : .plain, title: "Not back yet?",
                          body: "You're checked out with \(left) still to go today.")
        case .onBreak:
            let since = s.chrono?.startedAt.flatMap(clockTime(_:)).map { " since \($0)" } ?? ""
            notifier.post(canClock ? .resume : .plain, title: "Still on a break?",
                          body: "Your break has been running\(since).")
        default:
            break   // Reminders.next only reminds for the three states above
        }
    }

    private func handleReminderAction(_ action: ReminderNotifier.Action) {
        switch action {
        case .checkIn: checkInQuick()
        case .resume: resumeWork()
        case .openBizneo: openBizneo()
        case .notToday:
            let cal = Calculator.madridCalendar(weekStartsMonday: config.weekStartsMonday)
            UserDefaults.standard.set(Reminders.dayKey(Date(), calendar: cal), forKey: Self.snoozeKey)
            notifier.withdraw()
        }
    }

    /// Display awake, this user at the console, and the session unlocked.
    private var screenActive: Bool {
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 { return false }
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
        // Value of the documented kCGSessionOnConsoleKey: false under fast user switching.
        if let onConsole = session["kCGSSessionOnConsoleKey"] as? Bool, !onConsole { return false }
        // Undocumented (not in CGSession.h). A missing key counts as unlocked, so
        // reminders degrade to "display awake" instead of going silent.
        return (session["CGSSessionScreenIsLocked"] as? Bool) != true
    }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: - Date helpers

    private func timeString(_ d: Date) -> String {
        let f = DateFormatter(); f.timeZone = TimeZone(identifier: "Europe/Madrid"); f.dateFormat = "HH:mm"
        return f.string(from: d)
    }
    private func prettyDate(_ ymd: String) -> String {
        let inF = DateFormatter(); inF.dateFormat = "yyyy-MM-dd"; inF.timeZone = TimeZone(identifier: "Europe/Madrid")
        guard let d = inF.date(from: ymd) else { return ymd }
        let outF = DateFormatter(); outF.dateFormat = "EEE d MMM"; outF.timeZone = TimeZone(identifier: "Europe/Madrid")
        return outF.string(from: d)
    }
}
