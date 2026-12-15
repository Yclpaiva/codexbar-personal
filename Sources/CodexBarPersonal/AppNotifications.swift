import Foundation
import OSLog
import PersonalCore
import UserNotifications

@MainActor
final class AppNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let shared = AppNotifications()

    private nonisolated static let resetPrefix = "reset-credit|"
    private nonisolated static let modelPrefix = "new-model|"
    private nonisolated static let modelPayload = "model"
    private static let leads: [TimeInterval] = [86400, 3600]
    private let log = Logger(subsystem: "dev.yuri.CodexBarPersonal", category: "notifications")

    private var openResets: (() -> Void)?
    private var openModels: ((NewModel?) -> Void)?
    private var authorization: Task<Bool, Never>?

    /// UserNotifications needs a bundled app; `swift run` builds stay silent instead of crashing.
    private var center: UNUserNotificationCenter? {
        Bundle.main.bundleIdentifier == nil ? nil : .current()
    }

    func start(openResets: @escaping () -> Void, openModels: @escaping (NewModel?) -> Void) {
        self.openResets = openResets
        self.openModels = openModels
        self.center?.delegate = self
    }

    /// Keep one reminder a day and an hour before each saved limit reset expires. An account
    /// whose inventory could not be read keeps its pending reminders.
    func syncResets(_ snapshot: QuotaSnapshot) {
        guard let center = self.center else { return }
        let now = Date()
        var requests: [UNNotificationRequest] = []
        var kept = Set<String>()
        for account in snapshot.accounts {
            let scope = "\(Self.resetPrefix)\(account.provider.rawValue)|\(account.label)|"
            guard let resets = account.resetCredits else {
                kept.insert(scope)
                continue
            }
            for expiry in Set(resets.compactMap(\.self)) {
                for lead in Self.leads where expiry.timeIntervalSince(now) - lead > 60 {
                    let content = UNMutableNotificationContent()
                    content.title = lead == 3600 ? L10n.tr("%@ reset expires in 1 hour", account.provider.title)
                        : L10n.tr("%@ reset expires in 1 day", account.provider.title)
                    content.body = L10n.tr("%@ · Use it in Proxyhub before it expires.", account.label)
                    let trigger = UNTimeIntervalNotificationTrigger(
                        timeInterval: expiry.timeIntervalSince(now) - lead,
                        repeats: false)
                    let id = "\(scope)\(Int(expiry.timeIntervalSince1970))|\(Int(lead))"
                    requests.append(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
                }
            }
        }
        let wanted = Set(requests.map(\.identifier))
        Task {
            let pending = await center.pendingNotificationRequests().map(\.identifier)
            let stale = pending.filter { id in
                id.hasPrefix(Self.resetPrefix) && !wanted.contains(id) && !kept.contains { id.hasPrefix($0) }
            }
            center.removePendingNotificationRequests(withIdentifiers: stale)
            guard !requests.isEmpty, await self.authorize(center) else { return }
            for request in requests {
                try? await center.add(request)
            }
        }
    }

    func prepareModelAlerts() {
        guard let center = self.center else { return }
        Task { _ = await self.authorize(center) }
    }

    func announceModels(
        _ models: [NewModel],
        isPending: (NewModel) -> Bool,
        didQueue: (NewModel) -> Void) async
    {
        guard let center = self.center, await self.authorize(center), !Task.isCancelled else { return }
        // A previous process may have queued a notification just before exiting. A request can move
        // from pending to delivered between these reads, so check pending first.
        let pending = await center.pendingNotificationRequests().map(\.identifier)
        let delivered = await center.deliveredNotifications().map(\.request.identifier)
        let existing = Set(pending + delivered)
        var failures = 0
        for model in models {
            guard !Task.isCancelled else { return }
            guard isPending(model) else { continue }
            let identifier = Self.modelIdentifier(model)
            if !existing.contains(identifier) {
                let content = UNMutableNotificationContent()
                content.title = L10n.tr("New model: %@", model.title)
                content.body = model.providerTitle
                content.sound = UNNotificationSound(named: UNNotificationSoundName(rawValue: "Glass.aiff"))
                if let payload = try? JSONEncoder().encode(model) {
                    content.userInfo = [Self.modelPayload: payload]
                }
                do {
                    try await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
                } catch {
                    failures += 1
                    continue
                }
            }
            didQueue(model)
        }
        if failures > 0 {
            self.log.error("macOS rejected \(failures, privacy: .public) model notifications. Will retry.")
        }
    }

    func removeDeliveredModelNotices(_ models: [NewModel], didFind: @escaping ([NewModel]) -> Void) {
        guard let center = self.center, !models.isEmpty else { return }
        Task {
            let identifiers = Set(await center.deliveredNotifications().map(\.request.identifier))
            let delivered = models.filter { identifiers.contains(Self.modelIdentifier($0)) }
            guard !delivered.isEmpty else { return }
            didFind(delivered)
            center.removeDeliveredNotifications(withIdentifiers: delivered.map(Self.modelIdentifier))
        }
    }

    private static func modelIdentifier(_ model: NewModel) -> String {
        Self.modelPrefix + model.identity
    }

    private func authorize(_ center: UNUserNotificationCenter) async -> Bool {
        let status = await center.notificationSettings().authorizationStatus
        guard status == .notDetermined else { return status == .authorized || status == .provisional }
        if let authorization { return await authorization.value }
        let request = Task { (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false }
        self.authorization = request
        defer { self.authorization = nil }
        return await request.value
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse) async
    {
        let request = response.notification.request
        let identifier = request.identifier
        if identifier.hasPrefix(Self.modelPrefix), response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            let payload = request.content.userInfo[Self.modelPayload] as? Data
            let model = payload.flatMap { try? JSONDecoder().decode(NewModel.self, from: $0) }
            await MainActor.run { self.openModels?(model) }
        } else if identifier.hasPrefix(Self.resetPrefix) {
            await MainActor.run { self.openResets?() }
        }
    }

    /// Accessory apps can be frontmost while the menu is open; show the banner anyway.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification) async -> UNNotificationPresentationOptions
    {
        notification.request.identifier.hasPrefix(Self.modelPrefix) ? [.banner, .list, .sound] : [.banner, .sound]
    }
}
