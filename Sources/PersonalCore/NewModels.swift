import Foundation

/// A model Proxyhub's model watch found on a provider's own list.
public struct NewModel: Decodable, Equatable, Sendable {
    public let provider: String
    public let id: String
    public let name: String
    public let seenAt: Date

    enum CodingKeys: String, CodingKey { case provider, id, name, seenAt = "seen_at" }

    public init(provider: String, id: String, name: String, seenAt: Date) {
        self.provider = provider
        self.id = id
        self.name = name
        self.seenAt = seenAt
    }

    public var title: String { self.name.isEmpty ? self.id : self.name }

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

    /// The models announced after the user last opened the menu. Without a saved mark, nothing is unseen:
    /// the first read sets the mark, so models announced before the app could show them do not blink.
    public static func unseen(_ models: [NewModel], after mark: Date?) -> [NewModel] {
        guard let mark else { return [] }
        return models.filter { $0.seenAt > mark }
    }

    /// The mark after showing `models`: the newest announcement, or the old mark when there is none newer.
    public static func mark(after models: [NewModel], previous: Date?) -> Date {
        max(models.map(\.seenAt).max() ?? .distantPast, previous ?? .distantPast)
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
