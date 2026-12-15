import Foundation

/// A model Proxyhub's model watch found on a provider's own list.
public struct NewModel: Codable, Equatable, Sendable {
    public let provider: String
    public let id: String
    public let name: String
    public let seenAt: Date

    public init(provider: String, id: String, name: String, seenAt: Date) {
        self.provider = provider
        self.id = id
        self.name = name
        self.seenAt = seenAt
    }

    public var title: String { self.name.isEmpty ? self.id : self.name }

    public var identity: String { "\(self.provider):\(self.id)" }

    /// The menu's tab name for the provider.
    public var providerTitle: String {
        switch self.provider {
        case "codex": "Codex"
        case "claude": "Claude"
        case "antigravity": "Antigravity"
        default: self.provider
        }
    }
}

public enum NewModels {
    /// Proxyhub's GET /taproot/api/v1/models/new, newest first.
    public static func parse(_ data: Data) throws -> [NewModel] {
        struct Answer: Decodable { let models: [NewModel] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(Answer.self, from: data).models.sorted { $0.seenAt > $1.seenAt }
        } catch {
            throw PersonalError.invalidResponse
        }
    }

    /// The previous app version uses a timestamp to mark announcements read.
    public static func seenThrough(_ models: [NewModel], previous: Date?) -> Date {
        max(models.map(\.seenAt).max() ?? .distantPast, previous ?? .distantPast)
    }
}

/// The feed is a rolling list. Keep the identities for deduplication and the unread rows until the menu opens.
public struct ModelAnnouncements: Codable, Sendable {
    private struct PendingNotice: Codable, Sendable {
        let model: NewModel
        var readAt: Date?

        func expired(at date: Date) -> Bool {
            self.readAt.map { date.timeIntervalSince($0) >= 86400 } ?? false
        }
    }

    private var known: Set<String> = []
    /// Old app state stored only the IDs of pending unread announcements.
    private var pending: Set<String>?
    private var notices: [String: PendingNotice]?
    public private(set) var unread: [NewModel] = []

    private var pendingNotices: [String: PendingNotice] {
        get {
            if let notices { return notices }
            let pending = self.pending ?? []
            return Dictionary(uniqueKeysWithValues: self.unread.filter { pending.contains($0.identity) }
                .map { ($0.identity, PendingNotice(model: $0)) })
        }
        set {
            self.notices = newValue
            self.pending = nil
        }
    }

    public var pendingModels: [NewModel] {
        self.pendingNotices.values.map(\.model).sorted { $0.seenAt > $1.seenAt }
    }

    /// Seed silently. An upgrade keeps any unread rows from the version that used a timestamp.
    public init(baseline models: [NewModel], previousSeenThrough: Date? = nil) {
        _ = self.observe(models)
        self.pendingNotices = [:]
        if let previousSeenThrough {
            self.unread.removeAll { $0.seenAt <= previousSeenThrough }
        } else {
            self.unread.removeAll()
        }
    }

    /// Only a successful fetch advances the set. Equal timestamps and changes to display names do not
    /// determine whether a model is new.
    public mutating func observe(_ models: [NewModel]) -> [NewModel] {
        let added = models.filter { self.known.insert($0.identity).inserted }
        guard !added.isEmpty else { return [] }
        var notices = self.pendingNotices
        for model in added { notices[model.identity] = PendingNotice(model: model) }
        self.pendingNotices = notices
        self.unread = (self.unread + added).sorted { $0.seenAt > $1.seenAt }
        return added
    }

    public func isPending(_ model: NewModel, now: Date) -> Bool {
        self.pendingNotices[model.identity]?.expired(at: now) == false
    }

    public mutating func finishNotification(_ model: NewModel) {
        self.pendingNotices.removeValue(forKey: model.identity)
    }

    public mutating func markRead(now: Date) {
        var notices = self.pendingNotices
        for model in self.unread { notices[model.identity]?.readAt = now }
        self.pendingNotices = notices
        self.unread.removeAll()
    }

    @discardableResult
    public mutating func discardExpiredNotices(now: Date) -> Bool {
        let notices = self.pendingNotices
        let active = notices.filter { !$0.value.expired(at: now) }
        guard active.count != notices.count else { return false }
        self.pendingNotices = active
        return true
    }

    /// Show the current name for unread models that are still in the feed, plus recent announcements.
    public func menuModels(_ models: [NewModel], now: Date, focused: NewModel? = nil) -> [NewModel] {
        let unread = Set(self.unread.map(\.identity))
        let recentCutoff = now.addingTimeInterval(-86400)
        var shown = Set<String>()
        let recent = (models + self.unread).filter { model in
            (unread.contains(model.identity) || model.seenAt > recentCutoff) && shown.insert(model.identity).inserted
        }.sorted { $0.seenAt > $1.seenAt }
        guard let focused else { return recent }
        return [focused] + recent.filter { $0.identity != focused.identity }
    }
}

/// Reads Proxyhub's announced models. The API answers loopback without a key, like the quota readings.
public actor NewModelsClient {
    private let base: URL
    private let transport: any HTTPTransport

    public init(base: URL, transport: any HTTPTransport = LocalHTTPTransport()) throws {
        guard base.scheme == "http", base.host == "127.0.0.1", base.user == nil, base.password == nil,
              base.query == nil, base.fragment == nil,
              ["", "/"].contains(base.path) else { throw PersonalError.invalidURL }
        self.base = base
        self.transport = transport
    }

    public func fetch() async throws -> [NewModel] {
        var request = URLRequest(url: self.base.appendingPathComponent("taproot/api/v1/models/new"))
        request.setValue("CodexBarPersonal/0.1", forHTTPHeaderField: "User-Agent")
        let response = try await self.transport.response(to: request)
        guard (200..<300).contains(response.status) else { throw PersonalError.http(response.status) }
        return try NewModels.parse(response.data)
    }
}
