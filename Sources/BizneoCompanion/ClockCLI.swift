import Foundation
import BizneoCore

/// `--clock in|break|resume|out`: one clock action from Terminal, then exit. It sends
/// what the menu sends, through the same state check (`BizneoClient.performChrono`),
/// and `in` uses the menu's quick check-in project.
///
/// Exit codes: 0 done; 1 failed, or sent but not confirmed; 2 not run (usage, `--demo`,
/// Settings); 3 nothing sent, because the clock's state doesn't allow the action.
enum ClockCLI {
    static let usage = "usage: BizneoCompanion --clock in|break|resume|out"

    static func run(_ word: String?) -> Never {
        let demo = Demo.isActive
        let config = demo ? Demo.config : Config.load()   // the demo never reads the real config
        if let why = refusal(word: word, demo: demo, config: config) { exit(fail(why, 2)) }
        let last = UserDefaults.standard.string(forKey: ChronoAction.lastProjectIdKey)
        guard let word, let action = action(for: word, lastProjectId: last, config: config) else { exit(2) }
        let client = BizneoClient(config: config)
        Task { exit(await send(action, client: client, config: config)) }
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

    /// Why the command won't run at all (exit 2), or nil. Needs no Keychain or network.
    static func refusal(word: String?, demo: Bool, config: Config) -> String? {
        guard let word, action(for: word, lastProjectId: nil, config: config) != nil else { return usage }
        if demo { return "--clock doesn't run with --demo: the demo never sends clock actions." }
        if !config.enableClockActions {
            return "Clock actions are off: Settings → Clock → Show clock in/out actions."
        }
        if config.tenant.isEmpty || config.userId.isEmpty { return "Set Tenant and User ID in Settings → Account." }
        return nil
    }

    static func send(_ action: ChronoAction, client: BizneoClient, config: Config) async -> Int32 {
        let want = action.resultingStatus
        do {
            var status = try await client.performChrono(action).status
            if status != want {
                // No shipped code read the action's reply before; trust a fresh read over it.
                do { status = try await client.fetchChronoState().status }
                catch { return fail("Sent, but couldn't confirm: \(error.localizedDescription)", 1) }
            }
            guard status == want else {
                return fail("Sent, but Bizneo shows \(describe(status)). Check with --probe.", 1)
            }
            print(done(action))
            return 0
        } catch {
            let (code, message) = failure(error, action: action, config: config)
            return fail(message, code)
        }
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
            return (1, "Couldn't read Bizneo's clock. Check the User ID in Settings → Account.")
        case .chromeAccessBlocked?:
            return (1, "macOS is blocking access to Chrome's data. Allow it in System Settings → "
                + "Privacy & Security → Files & Folders → your terminal app → Google Chrome, then run this again.")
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
