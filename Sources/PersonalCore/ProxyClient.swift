import Foundation

public struct HTTPReply: Sendable {
    public let status: Int
    public let data: Data

    public init(status: Int, data: Data) {
        self.status = status
        self.data = data
    }
}

public protocol HTTPTransport: Sendable {
    func response(to request: URLRequest) async throws -> HTTPReply
}

/// Ephemeral sessions never persist credentials, cookies or response caches; redirects are rejected.
public final class LocalHTTPTransport: HTTPTransport, Sendable {
    private let session: URLSession

    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpMaximumConnectionsPerHost = 2
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 20
        self.session = URLSession(configuration: configuration, delegate: RedirectBlocker(), delegateQueue: nil)
    }

    deinit { self.session.invalidateAndCancel() }

    public func response(to request: URLRequest) async throws -> HTTPReply {
        let (data, response) = try await self.session.data(for: request)
        guard let response = response as? HTTPURLResponse,
              data.count <= 2_000_000 else { throw PersonalError.invalidResponse }
        return HTTPReply(status: response.statusCode, data: data)
    }
}

private final class RedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void)
    {
        completionHandler(nil)
    }
}

public actor ProxyClient {
    private struct Credential: Decodable, Sendable {
        let name: String?
        let auth_index: String
        let type: String
        let email: String?
        let label: String?
        let disabled: Bool?
        let id_token: Identity?

        struct Identity: Decodable, Sendable { let chatgpt_plan_type: String? }
    }

    private struct Listing: Decodable { let files: [Credential] }
    private struct Wrapped: Decodable { let status_code: Int; let body: String? }
    private struct Profile { let tier: Tier; let expires: Date }
    private struct Resets { let value: [Date?]?; let readAt: Date }

    /// How long a saved-reset inventory is reused when the windows come from Proxyhub. Claude lists its
    /// resets only in the rate-limited usage response, so reading it on every refresh would compete with
    /// Proxyhub's own poll of the same endpoint.
    static let resetsTTL: TimeInterval = 600

    private let base: URL
    private let key: String
    private let transport: any HTTPTransport
    private var profiles: [String: Profile] = [:]
    private var resets: [String: Resets] = [:]
    private var inFlight: Task<QuotaSnapshot, Error>?
    private var inFlightProviders: Set<Provider> = []

    public init(
        base: URL = URL(string: "http://127.0.0.1:8317")!,
        key: String,
        transport: any HTTPTransport = LocalHTTPTransport()) throws
    {
        guard base.scheme == "http", base.host == "127.0.0.1", base.user == nil, base.password == nil,
              base.query == nil, base.fragment == nil,
              ["", "/"].contains(base.path) else { throw PersonalError.invalidURL }
        guard !key.isEmpty else { throw PersonalError.missingCredential }
        self.base = base
        self.key = key
        self.transport = transport
    }

    /// Concurrent callers share one observation; no overlapping quota polling or unbounded task queue.
    /// Only accounts of the requested providers are read, so hidden providers cost no upstream calls.
    public func fetch(providers: Set<Provider> = Set(Provider.allCases)) async throws -> QuotaSnapshot {
        if let inFlight, self.inFlightProviders == providers { return try await inFlight.value }
        let task = Task { try await self.load(providers) }
        self.inFlight = task
        self.inFlightProviders = providers
        defer { self.inFlight = nil }
        return try await task.value
    }

    private func load(_ providers: Set<Provider>) async throws -> QuotaSnapshot {
        let data = try await self.request("credentials")
        let listing = try JSONDecoder().decode(Listing.self, from: data)
        let files = listing.files.filter {
            Provider(rawValue: $0.type).map(providers.contains) == true && $0.disabled != true
        }
        guard files.count <= 100 else { throw PersonalError.invalidResponse }
        // Caches follow every listed credential, so hiding a provider for a while does not drop them.
        let ids = Set(listing.files.map(\.auth_index))
        self.profiles = self.profiles.filter { ids.contains($0.key) && $0.value.expires > Date() }
        self.resets = self.resets.filter { ids.contains($0.key) }
        let (readings, plans) = files.isEmpty ? ([:], [:]) : await self.proxyhubReadings()
        var accounts: [AccountQuota] = []
        // Two independent reads at a time bound the proxy load even when the pool grows.
        for start in stride(from: 0, to: files.count, by: 2) {
            let batch = Array(files[start..<min(start + 2, files.count)])
            let results = await withTaskGroup(of: AccountQuota.self) { group in
                for file in batch {
                    group.addTask {
                        await self.account(file, reading: readings[file.auth_index], plan: plans[file.auth_index])
                    }
                }
                var results: [AccountQuota] = []
                for await result in group {
                    results.append(result)
                }
                return results
            }
            accounts.append(contentsOf: results)
        }
        accounts.sort { ($0.provider.rawValue, $0.label) < ($1.provider.rawValue, $1.label) }
        return QuotaSnapshot(updatedAt: Date(), accounts: accounts)
    }

    /// Proxyhub's readings, the same the dashboard shows, and its plan names. Each is empty when the proxy
    /// has no taproot API (plain CLIProxyAPI) or that read fails, so accounts fall back to their own usage
    /// and profile reads. That API answers loopback without a key, so no credential is sent.
    private func proxyhubReadings() async -> ([String: ProxyhubReading], [String: String]) {
        let quota = try? await self.taproot("quota/current")
        let plans = try? await self.taproot("accounts")
        return (
            quota.flatMap { try? QuotaParser.proxyhub(quota: $0) } ?? [:],
            plans.map(QuotaParser.proxyhubPlans) ?? [:])
    }

    /// Windows from Proxyhub when it read the account within `QuotaParser.staleAfter`; otherwise, or for an
    /// account it has not read, the account's own usage read through the proxy's bridge. When that read
    /// fails, an older Proxyhub reading still beats dropping the account from the pools; its submenu shows
    /// when it was read.
    private func account(_ file: Credential, reading: ProxyhubReading?, plan: String?) async -> AccountQuota {
        let provider = Provider(rawValue: file.type)!
        if let reading, Date().timeIntervalSince(reading.readAt) <= QuotaParser.staleAfter {
            return await self.account(file, provider: provider, reading: reading, plan: plan)
        }
        var tier: Tier?
        var windows: [QuotaWindow] = []
        var blocked = false
        var accountError: String?
        var transient = false
        var resetCredits: [Date?]?
        var readAt: Date?
        do {
            // Claude returns its saved limit resets in the usage response when asked; Codex needs its own read.
            let data = try await self.upstream(file, path: provider == .claude ? "usage?cedar_ember=1" : "usage")
            windows = try QuotaParser.windows(provider: provider, data: data)
            readAt = Date()
            blocked = windows.contains { $0.usedPercent >= 100 }
            if provider == .codex {
                let details = try QuotaParser.codexDetails(data)
                tier = details.0
                blocked = blocked || details.1
                resetCredits = try? await QuotaParser.codexResetCredits(
                    self.upstream(file, path: "rate-limit-reset-credits"))
            } else {
                resetCredits = QuotaParser.claudeResetCredits(data)
            }
            resetCredits = Self.unexpired(resetCredits ?? self.resets[file.auth_index]?.value)
            self.resets[file.auth_index] = Resets(value: resetCredits, readAt: Date())
        } catch let failure as PersonalError {
            accountError = failure.localizedDescription
            if case let .http(status) = failure { transient = status == 429 || status >= 500 }
        } catch {
            accountError = L10n.tr("Could not query this account.")
            transient = error is URLError
        }
        // A rate limit or outage keeps the older Proxyhub reading. A refused credential stays an error: its old
        // windows would read as empty once their resets pass and count the account as free capacity.
        if transient, let reading {
            // The failed read stands in for this interval's reset read, so the endpoint is not asked again now.
            let kept = Self.unexpired(self.resets[file.auth_index]?.value)
            self.resets[file.auth_index] = Resets(value: kept, readAt: Date())
            return await self.account(file, provider: provider, reading: reading, plan: plan)
        }
        if tier == nil { tier = await self.tier(file, provider: provider, plan: plan) }
        return AccountQuota(
            id: file.auth_index,
            provider: provider,
            label: self.label(file),
            tier: tier,
            windows: windows,
            blocked: blocked,
            error: accountError,
            resetCredits: resetCredits,
            readAt: readAt)
    }

    /// A credential the reset read finds refused is an error even with a reading: the reading predates the
    /// refusal and would keep counting the account.
    private func account(_ file: Credential, provider: Provider, reading: ProxyhubReading, plan: String?) async
        -> AccountQuota
    {
        let tier = await self.tier(file, provider: provider, plan: plan)
        do {
            return try await AccountQuota(
                id: file.auth_index,
                provider: provider,
                label: self.label(file),
                tier: tier,
                windows: reading.windows,
                blocked: reading.blocked,
                error: nil,
                resetCredits: self.savedResets(file),
                readAt: reading.readAt)
        } catch {
            return AccountQuota(
                id: file.auth_index,
                provider: provider,
                label: self.label(file),
                tier: tier,
                windows: [],
                blocked: false,
                error: error.localizedDescription)
        }
    }

    private func label(_ file: Credential) -> String {
        file.email ?? file.label ?? file.name ?? L10n.tr("Account")
    }

    /// Proxyhub's plan first; then the Codex token's plan or the Claude profile.
    private func tier(_ file: Credential, provider: Provider, plan: String?) async -> Tier? {
        if provider == .codex {
            return MenuProvider.codex.tier(plan: plan) ?? Tier.codex(file.id_token?.chatgpt_plan_type)
        }
        if let tier = MenuProvider.claude.tier(plan: plan) { return tier }
        return await self.claudeTier(file)
    }

    /// The profile tier, cached for an hour.
    private func claudeTier(_ file: Credential) async -> Tier? {
        if let cached = self.profiles[file.auth_index] { return cached.tier }
        guard let data = try? await self.upstream(file, path: "profile"),
              let resolved = try? QuotaParser.claudeTier(data) else { return nil }
        self.profiles[file.auth_index] = Profile(tier: resolved, expires: Date().addingTimeInterval(3600))
        return resolved
    }

    /// The saved-reset inventory, read at most once per `resetsTTL`. A failed read keeps the last inventory
    /// (nil when there was none) and also waits out the interval, so a rate-limited account is not retried
    /// on every refresh. Resets that expired since they were read are left out. A refused credential (HTTP
    /// 401 or 403) throws and is not cached, so the next refresh reads it again.
    private func savedResets(_ file: Credential) async throws -> [Date?]? {
        let previous = self.resets[file.auth_index]
        if let previous, Date().timeIntervalSince(previous.readAt) < Self.resetsTTL {
            return Self.unexpired(previous.value)
        }
        let claude = file.type == "claude"
        var value: [Date?]?
        do {
            let data = try await self.upstream(file, path: claude ? "usage?cedar_ember=1" : "rate-limit-reset-credits")
            value = claude ? QuotaParser.claudeResetCredits(data) : QuotaParser.codexResetCredits(data)
        } catch let PersonalError.http(status) where status == 401 || status == 403 {
            self.resets[file.auth_index] = nil
            throw PersonalError.http(status)
        } catch {}
        let kept = Self.unexpired(value ?? previous?.value)
        self.resets[file.auth_index] = Resets(value: kept, readAt: Date())
        return kept
    }

    private static func unexpired(_ resets: [Date?]?) -> [Date?]? {
        let now = Date()
        return resets?.filter { $0.map { $0 > now } ?? true }
    }

    /// GET through the proxy's bridge; `path` is relative to the provider's OAuth (Claude) or wham (Codex) API.
    private func upstream(_ file: Credential, path: String) async throws -> Data {
        let claude = file.type == "claude"
        var headers = [
            "Authorization": "Bearer $TOKEN$",
            "Accept": "application/json",
            // Anthropic lists saved resets only to the Claude Code CLI surface; other agents get
            // `ineligible_reason: "surface"`. Same identity as Proxyhub's own quota cards.
            "User-Agent": claude ? "claude-cli/2.1.280 (external, cli)" : "codex_cli_rs",
        ]
        if claude { headers["anthropic-beta"] = "oauth-2025-04-20" }
        let payload: [String: Any] = [
            "auth_index": file.auth_index,
            "method": "GET",
            "header": headers,
            "url": (claude ? "https://api.anthropic.com/api/oauth/" : "https://chatgpt.com/backend-api/wham/") + path,
        ]
        let data = try await self.request("requests/api-call", body: JSONSerialization.data(withJSONObject: payload))
        let wrapped = try JSONDecoder().decode(Wrapped.self, from: data)
        // Authentication refresh remains owned by the proxy; quota observation does not mutate credentials.
        guard wrapped.status_code == 200 else { throw PersonalError.http(wrapped.status_code) }
        guard let body = wrapped.body?.data(using: .utf8) else { throw PersonalError.invalidResponse }
        return body
    }

    private func taproot(_ path: String) async throws -> Data {
        var request = URLRequest(url: self.base.appendingPathComponent("taproot/api/v1/\(path)"))
        request.setValue("CodexBarPersonal/0.1", forHTTPHeaderField: "User-Agent")
        let response = try await self.transport.response(to: request)
        guard (200..<300).contains(response.status) else { throw PersonalError.http(response.status) }
        return response.data
    }

    private func request(_ path: String, body: Data? = nil) async throws -> Data {
        var request = URLRequest(url: self.base.appendingPathComponent("v8/management/\(path)"))
        request.httpMethod = body == nil ? "GET" : "POST"
        request.httpBody = body
        request.setValue("Bearer \(self.key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("CodexBarPersonal/0.1", forHTTPHeaderField: "User-Agent")
        let response = try await self.transport.response(to: request)
        guard (200..<300).contains(response.status) else { throw PersonalError.http(response.status) }
        return response.data
    }
}
