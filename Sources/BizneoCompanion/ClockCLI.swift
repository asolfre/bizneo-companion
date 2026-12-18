import Foundation
import BizneoCore

/// `--clock in|break|resume|out`: one clock action from Terminal, then exit. It sends
/// what the menu sends, through the same state check (`BizneoClient.performChrono`),
/// and `in` uses the menu's quick check-in project.
///
/// Exit codes: 0 done; 1 failed, or sent but not confirmed; 2 not run (usage, `--demo`,
/// `in` outside the app, Settings); 3 nothing sent, because the clock's state doesn't
/// allow the action.
enum ClockCLI {
    static let usage = "usage: BizneoCompanion --clock in|break|resume|out"
    /// Posted after every run that got as far as Bizneo, so a running menu-bar app
    /// refreshes now instead of at its next timer tick.
    static let refreshRequest = Notification.Name("com.asolfre.bizneocompanion.refresh")

    static func run(_ word: String?) -> Never {
        // Before Config.load(), which replaces an unreadable config.json with defaults.
        let bundled = Bundle.main.bundleIdentifier != nil
        if let why = refusal(word: word, demo: Demo.isActive, bundled: bundled) { exit(fail(why, 2)) }
        let config = Config.load()
        if let why = refusal(config: config) { exit(fail(why, 2)) }
        let last = UserDefaults.standard.string(forKey: ChronoAction.lastProjectIdKey)
        guard let word, let action = action(for: word, lastProjectId: last, config: config) else { exit(2) }
        let client = BizneoClient(config: config)
        Task {
            let code = await send(action, client: client, config: config)
            DistributedNotificationCenter.default().postNotificationName(
                refreshRequest, object: nil, userInfo: nil, deliverImmediately: true)
            exit(code)
        }
        dispatchMain()
    }

    static func action(for word: String, lastProjectId: String?, config: Config) -> ChronoAction? {
        switch word {
        case "in":
            let pid = ChronoAction.quickProjectId(lastProjectId: lastProjectId, config: config)
            return .checkIn(projectIds: pid.map { [$0] } ?? [], telework: config.defaultTelework)
        case "break": return .takeBreak
        case "resume": return .resume
        case "out": return .checkOut
        default: return nil
        }
    }

    /// Why the command won't run at all (exit 2), from the arguments alone: no disk,
    /// Keychain or network access.
    static func refusal(word: String?, demo: Bool, bundled: Bool) -> String? {
        guard let word, action(for: word, lastProjectId: nil, config: Config()) != nil else { return usage }
        if demo { return "--clock doesn't run with --demo: the demo never sends clock actions." }
        // Outside the bundle, UserDefaults is another domain, without the menu's last project.
        if word == "in" && !bundled {
            return "--clock in needs the app's own binary, BizneoCompanion.app/Contents/MacOS/BizneoCompanion, "
                + "or an alias to it: from a symlink or a copy it can't see the menu's last project."
        }
        return nil
    }

    /// Why the command won't run with these Settings (exit 2).
    static func refusal(config: Config) -> String? {
        if !config.enableClockActions {
            return "Clock actions are off: Settings → Clock → Show clock in/out actions."
        }
        if config.tenant.isEmpty || config.userId.isEmpty { return "Set Tenant and User ID in Settings → Account." }
        return nil
    }

    static func send(_ action: ChronoAction, client: BizneoClient, config: Config) async -> Int32 {
        do {
            try await client.performChrono(action)
        } catch {
            let (code, message) = failure(error, action: action, config: config)
            return fail(message, code)
        }
        // Confirm the way every refresh reads the clock; the reply to the action isn't trusted.
        let status: ChronoStatus
        do { status = try await client.fetchChronoState().status } catch {
            return fail("Sent, but couldn't confirm: \(error.localizedDescription)\n"
                + "Check with --probe. Running the same command again is safe: it checks the clock first.", 1)
        }
        guard status == action.resultingStatus else {
            return fail("Sent, but Bizneo shows \(describe(status)). Check with --probe.", 1)
        }
        print(done(action))
        return 0
    }

    static func failure(_ error: Error, action: ChronoAction, config: Config) -> (code: Int32, message: String) {
        switch error as? BizneoError {
        case .clockStateChanged(_, let status)? where status != .unknown:
            var message = "Nothing sent: \(describe(status)); use \(words(from: status))."
            if case .checkIn(let ids, let telework) = action {
                message += " (--clock in would use \(project(ids, telework: telework)).)"
            }
            return (3, message)
        case .clockStateChanged?:
            return (1, "Couldn't read Bizneo's clock: its page may have changed. Check with --probe.")
        case .http(404, _)?:
            // Seen in testing for an unknown User ID (see Settings → Test connection).
            return (1, "Bizneo returned HTTP 404: check the User ID in Settings → Account.")
        case .chromeAccessBlocked?:
            return (1, "macOS is blocking access to Chrome's data. Allow it in System Settings → "
                + "Privacy & Security → Files & Folders → your terminal app → Google Chrome, then run this again.")
        case .notAuthenticated? where !(config.manualCookie ?? "").isEmpty:
            return (1, "Not logged in to Bizneo: the manual cookie in Settings → Advanced has expired. "
                + "Replace it, or clear it to use Chrome's login.")
        case .notAuthenticated?:
            return (1, "Not logged in to Bizneo: log in at https://\(config.host)/ in Chrome "
                + "(profile ‘\(config.chromeProfile)’), then run this again.")
        default:
            // A timeout can come after Bizneo took the action; the state check makes a retry harmless.
            return (1, error.localizedDescription
                + "\nRunning the same command again is safe: it checks the clock before sending.")
        }
    }

    static func done(_ action: ChronoAction) -> String {
        switch action {
        case .checkIn(let ids, let telework): return "Checked in: \(project(ids, telework: telework))."
        case .takeBreak: return "On a break."
        case .resume: return "Working again."
        case .checkOut: return "Checked out."
        }
    }

    private static func describe(_ status: ChronoStatus) -> String {
        switch status {
        case .stopped: return "you're not checked in"
        case .working: return "you're working"
        case .paused: return "you're on a break"
        case .unknown: return "a clock state this app can't read"
        }
    }

    private static func words(from status: ChronoStatus) -> String {
        switch status {
        case .stopped: return "--clock in"
        case .working: return "--clock break or --clock out"
        case .paused: return "--clock resume or --clock out"
        case .unknown: return "--probe"
        }
    }

    private static func project(_ ids: [String], telework: Bool) -> String {
        "\(ids.first.map { "project \($0)" } ?? "no project"), \(telework ? "telework" : "office")"
    }

    private static func fail(_ message: String, _ code: Int32) -> Int32 {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        return code
    }
}
