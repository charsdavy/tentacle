import Foundation
import OSLog
import TentacleKit
#if canImport(UserNotifications)
@preconcurrency import UserNotifications
#endif

/// Cross-platform local notification helper for remote terminal alerts
/// (`OSC 9`, `OSC 777`, `BEL`, and session process exit).
@MainActor
public final class TerminalNotificationRouter: NSObject, UNUserNotificationCenterDelegate {
    public static let shared = TerminalNotificationRouter()
    public nonisolated static let hostIDUserInfoKey = "tentacle.hostID"
    public nonisolated static let sessionIDUserInfoKey = "tentacle.sessionID"
    private nonisolated static let activityTimeKey = "tentacle.activityUpdatedAt"

    private nonisolated let log = Logger(subsystem: "com.tentacle", category: "notifications")
    private var throttle = TerminalAlertThrottle()
    private var authorization: Task<Bool, Never>?

    // All alerts arriving while the permission sheet is visible must wait
    // for its answer. Don't retain a denial across a Settings change.
    private func canDeliver() async -> Bool {
        if let authorization { return await authorization.value }
        let task = Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            switch settings.authorizationStatus {
            case .notDetermined:
                return (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) == true
            case .denied: return false
            default: return true
            }
        }
        authorization = task
        defer { authorization = nil }
        return await task.value
    }

    public static let route = Notification.Name("tentacle.openActivity")
    public struct Target: Identifiable, Sendable {
        public let id = UUID()
        public let host, session: String
        public let activityUpdatedAt: String?
    }
    public private(set) var pending: Target?
    public func install() { UNUserNotificationCenter.current().delegate = self }
    public func consume() { pending = nil }

    // A different click can arrive while the first window is refreshing its host.
    public func consume(_ target: Target) -> Bool {
        guard pending?.id == target.id else { return false }
        pending = nil
        return true
    }

    func receive(action: String, host: String?, session: String?, activityUpdatedAt: String? = nil) {
        guard action == UNNotificationDefaultActionIdentifier,
              let host, !host.isEmpty, let session, !session.isEmpty else { return }
        pending = Target(host: host, session: session, activityUpdatedAt: activityUpdatedAt)
        NotificationCenter.default.post(name: Self.route, object: nil)
    }
    public func muted(_ host: String, _ session: String) -> Bool {
        UserDefaults.standard.double(forKey: "activity.mute.\(host).\(session)") > Date().timeIntervalSince1970
    }
    public func toggleMute(_ host: String, _ session: String) {
        let deadline = muted(host, session) ? 0 : Date().addingTimeInterval(3600).timeIntervalSince1970
        UserDefaults.standard.set(deadline, forKey: "activity.mute.\(host).\(session)")
    }
    public nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping @Sendable () -> Void) {
        let request = response.notification.request
        let info = request.content.userInfo
        #if DEBUG
        // Only log the random request suffix, never host, session or terminal text.
        let trace = UUID(uuidString: String(request.identifier.suffix(36)))?.uuidString ?? "unknown"
        log.notice("Notification response \(trace, privacy: .public) default=\(response.actionIdentifier == UNNotificationDefaultActionIdentifier)")
        #endif
        handleResponse(action: response.actionIdentifier, host: info[Self.hostIDUserInfoKey] as? String,
                       session: info[Self.sessionIDUserInfoKey] as? String,
                       activityUpdatedAt: info[Self.activityTimeKey] as? String, completionHandler: completionHandler)
    }

    nonisolated func handleResponse(action: String, host: String?, session: String?, activityUpdatedAt: String?,
                                    completionHandler: @escaping @Sendable () -> Void) {
        // UIKit may update its background snapshot synchronously in the completion
        // handler. The async delegate bridge can invoke it on a worker thread.
        Task { @MainActor in
            receive(action: action, host: host, session: session, activityUpdatedAt: activityUpdatedAt)
            completionHandler()
        }
    }

    public nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // A foreground banner alone disappears before the user can switch
        // tasks. Keep it available in Notification Center for a later click.
        completionHandler([.banner, .list])
    }

    public func postTerminalAlert(
        hostID: String,
        sessionID: String,
        sessionTitle: String,
        kind: String,
        title: String?,
        body: String?,
        activity: ProgramState? = nil,
        activityUpdatedAt: String? = nil
    ) {
        #if canImport(UserNotifications)
        // Only post when running inside a real app bundle (not `swift test` CLI runner).
        guard !muted(hostID, sessionID), Bundle.main.bundleIdentifier != nil else { return }
        guard throttle.accept(host: hostID, session: sessionID, kind: kind, activity: activity) else { return }
        let content = UNMutableNotificationContent()
        let resolvedTitle = (title?.isEmpty == false) ? title! : (sessionTitle.isEmpty ? L10n.string(.notificationDefaultTitle) : sessionTitle)
        content.title = resolvedTitle
        if let body, !body.isEmpty {
            content.body = body
        } else {
            let target = sessionTitle.isEmpty ? sessionID : sessionTitle
            switch kind {
            case "bell":
                content.body = L10n.string(.notificationBellBodyFormat, target)
            case "exit":
                content.body = L10n.string(.notificationExitedBodyFormat, target)
            default:
                content.body = L10n.string(.notificationAttentionBodyFormat, target)
            }
        }
        content.sound = .default
        content.userInfo = [
            Self.hostIDUserInfoKey: hostID,
            Self.sessionIDUserInfoKey: sessionID,
        ]
        if let activityUpdatedAt { content.userInfo[Self.activityTimeKey] = activityUpdatedAt }
        let trace = UUID().uuidString
        let identifier = "tentacle.alert.\(hostID).\(sessionID).\(trace)"
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        Task {
            guard await canDeliver(), !muted(hostID, sessionID) else { return }
            do {
                try await UNUserNotificationCenter.current().add(request)
                #if DEBUG
                log.notice("Notification scheduled \(trace, privacy: .public)")
                #endif
            } catch {
                log.error("Local notification failed: \(error.localizedDescription, privacy: .private)")
            }
        }
        #endif
    }
}

struct TerminalAlertThrottle {
    private struct Key: Hashable {
        let host, session: String
    }
    private var last: [Key: (date: Date, activity: ProgramState?)] = [:]

    mutating func accept(host: String, session: String, kind: String, activity: ProgramState? = nil, now: Date = Date()) -> Bool {
        let key = Key(host: host, session: session)
        last = last.filter { now.timeIntervalSince($0.value.date) < 2 }
        // A bell or a different state must not swallow a short turn's result.
        if let prior = last[key], kind != "attention", activity == nil || prior.activity == activity {
            return false
        }
        last[key] = (now, activity)
        return true
    }
}
