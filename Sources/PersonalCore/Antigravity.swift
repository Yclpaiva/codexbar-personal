import Foundation

public struct AntigravityGroup: Codable, Sendable {
    public let name: String
    public let windows: [QuotaWindow]

    public init(name: String, windows: [QuotaWindow]) {
        self.name = name
        self.windows = windows
    }
}

public struct AntigravityQuota: Codable, Sendable {
    public let updatedAt: Date
    public let groups: [AntigravityGroup]
    /// Google account signed in to agy when the report ran; nil when it could not be read.
    public let account: String?
    /// The account's plan from Proxyhub; nil for the local agy report, which does not name it.
    public let tier: Tier?

    public init(updatedAt: Date, groups: [AntigravityGroup], account: String? = nil, tier: Tier? = nil) {
        self.updatedAt = updatedAt
        self.groups = groups
        self.account = account
        self.tier = tier
    }

    /// Usage of the shared Gemini and Claude/GPT groups for a window (10080 or 300 minutes).
    /// Model-specific extras such as Argon have their own allowance and stay in the menu instead
    /// of driving the headline.
    public func usedPercent(minutes: Int, now: Date = Date()) -> Double? {
        self.binding(minutes: minutes, now: now).map { Self.used($0, now: now) }
    }

    /// The shared window of that length with the least room left, which is what limits the account. On a tie
    /// the window with a reset still ahead wins, so a window whose reset already passed does not hide the next one.
    public func binding(minutes: Int, now: Date = Date()) -> QuotaWindow? {
        let windows = self.groups.flatMap(\.windows).filter { $0.minutes == minutes }
        let suffix = minutes == 10080 ? "weekly" : "5h"
        let shared = windows.filter { ["gemini-\(suffix)", "3p-\(suffix)"].contains($0.key) }
        let rank = { (window: QuotaWindow) -> (Double, Int) in
            (Self.used(window, now: now), window.resetsAt.map { $0 > now } == true ? 1 : 0)
        }
        return (shared.isEmpty ? windows : shared).max { rank($0) < rank($1) }
    }

    /// A window whose reset passed since the reading is empty: the old percentage no longer applies.
    public static func used(_ window: QuotaWindow, now: Date = Date()) -> Double {
        window.resetsAt.map { $0 <= now } == true ? 0 : window.usedPercent
    }
}

public enum AntigravityParser {
    /// Parses `agy -p /usage --output-format json`. Remaining fractions become used percentages.
    public static func groups(_ data: Data) throws -> [AntigravityGroup] {
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        let command = root["command"] as? [String: Any] ?? [:]
        guard root["status"] as? String == "SUCCESS", command["name"] as? String == "usage" else {
            throw PersonalError.antigravityFailed
        }
        let payload = command["data"] as? [String: Any] ?? [:]
        let groups = (payload["groups"] as? [[String: Any]] ?? []).compactMap { group -> AntigravityGroup? in
            let windows = (group["buckets"] as? [[String: Any]] ?? []).compactMap { bucket -> QuotaWindow? in
                guard let id = bucket["id"] as? String,
                      let fraction = bucket["remaining_fraction"] as? NSNumber,
                      CFGetTypeID(fraction) != CFBooleanGetTypeID(),
                      (0...1).contains(fraction.doubleValue) else { return nil }
                let window = bucket["window"] as? String
                let minutes = window == "weekly" ? 10080 : window == "5h" ? 300 : nil
                return QuotaWindow(
                    key: id,
                    label: minutes == 10080 ? "7d" : minutes == 300 ? "5h" : window ?? "?",
                    usedPercent: (1 - fraction.doubleValue) * 100,
                    resetsAt: (bucket["reset_time"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) },
                    minutes: minutes)
            }
            guard let name = group["name"] as? String, !windows.isEmpty else { return nil }
            return AntigravityGroup(name: name, windows: windows)
        }
        guard !groups.isEmpty else { throw PersonalError.invalidResponse }
        return groups
    }
}

/// Every Antigravity account Proxyhub has read, or the local agy login when Proxyhub cannot answer.
public struct AntigravityPool: Sendable {
    public enum Source: Sendable { case proxyhub, agy }

    public let accounts: [AntigravityQuota]
    /// The account Proxyhub's route sends the next agy session to.
    public let next: String?
    public let source: Source

    public init(accounts: [AntigravityQuota], next: String? = nil, source: Source) {
        self.accounts = accounts
        self.next = next
        self.source = source
    }

    /// The account that drives the headline: the one new sessions use, else the first.
    public var headline: AntigravityQuota? {
        self.accounts.first { $0.account != nil && $0.account == self.next } ?? self.accounts.first
    }

    /// When the oldest account was last read: the pool adds every account, so one account that stopped being
    /// read makes the whole figure stale.
    public var updatedAt: Date? { self.accounts.map(\.updatedAt).min() }

    /// Every account weighted by its plan, as the Claude and Codex pools are (`WeightedPool`). The local agy
    /// report holds one login and no plan, so that account alone is the pool.
    public func pool(_ window: BarWindow, now: Date = Date()) -> WeightedPool? {
        WeightedPool.calculate(self.accounts.map { quota in
            let binding = quota.binding(minutes: window.minutes, now: now)
            return WeightedPool.Member(
                tier: self.source == .agy ? .one : quota.tier,
                usedPercent: binding.map { AntigravityQuota.used($0, now: now) },
                resetsAt: binding?.resetsAt.flatMap { $0 > now ? $0 : nil })
        })
    }
}

/// Parses Proxyhub's `/taproot/api/v1/quota/current`, `/accounts` (each account's plan) and `/antigravity/route`. The relay names
/// windows `agy_<bucket id>` with `-` turned into `_`, so `agy_gemini_weekly` is bucket `gemini-weekly`.
public enum AntigravityProxyParser {
    private struct Current: Decodable { let accounts: [Account] }
    private struct Account: Decodable {
        let authIndex: String
        let provider: String
        let windows: [Window]
    }

    private struct Window: Decodable {
        let window: String
        let utilization: Double
        let resetsAt: String?
        let observedAt: String
        let periodSeconds: Int?
    }

    private struct Route: Decodable { let account: String? }

    /// Each account's `updatedAt` is its newest `observedAt`. Ingest writes an unchanged window again
    /// after five minutes, so that is when the account was last read, give or take those minutes.
    /// Emails are compared lowercased: the quota index is lowercased, the route keeps Google's casing.
    public static func pool(quota: Data, route: Data?, plans: Data? = nil) throws -> AntigravityPool {
        let plans = plans.map(QuotaParser.proxyhubPlans) ?? [:]
        let accounts = try JSONDecoder().decode(Current.self, from: quota).accounts
            .filter { $0.provider == "antigravity" && $0.authIndex.hasPrefix("ext:antigravity:") }
            .compactMap { self.account($0, tier: MenuProvider.antigravity.tier(plan: plans[$0.authIndex])) }
            .sorted { ($0.account ?? "") < ($1.account ?? "") }
        let next = route.flatMap { try? JSONDecoder().decode(Route.self, from: $0).account?.lowercased() }
        return AntigravityPool(accounts: accounts, next: next, source: .proxyhub)
    }

    private static func account(_ account: Account, tier: Tier?) -> AntigravityQuota? {
        var groups: [String: [QuotaWindow]] = [:]
        for window in account.windows {
            guard window.window.hasPrefix("agy_"), (0...1).contains(window.utilization),
                  let split = window.window.dropFirst(4).lastIndex(of: "_") else { continue }
            let family = String(window.window.dropFirst(4)[..<split])
            let period = String(window.window[window.window.index(after: split)...])
            let minutes = window.periodSeconds.flatMap { $0 > 0 ? $0 / 60 : nil }
                ?? (period == "weekly" ? 10080 : period == "5h" ? 300 : nil)
            groups[family, default: []].append(QuotaWindow(
                key: "\(family.replacingOccurrences(of: "_", with: "-"))-\(period)",
                label: minutes == 10080 ? "7d" : minutes == 300 ? "5h" : period,
                usedPercent: window.utilization * 100,
                resetsAt: window.resetsAt.flatMap(self.date),
                minutes: minutes))
        }
        guard !groups.isEmpty else { return nil }
        let order = ["gemini": 0, "3p": 1]
        let names = ["gemini": "Gemini Models", "3p": "Claude and GPT models"]
        let observed = account.windows.compactMap { self.date($0.observedAt) }.max() ?? .distantPast
        return AntigravityQuota(
            updatedAt: observed,
            groups: groups.keys.sorted { (order[$0] ?? 2, $0) < (order[$1] ?? 2, $1) }.map { family in
                AntigravityGroup(
                    name: names[family] ?? family.replacingOccurrences(of: "_", with: " ").capitalized,
                    windows: groups[family]!.sorted { ($0.minutes ?? 0) > ($1.minutes ?? 0) })
            },
            account: String(account.authIndex.dropFirst("ext:antigravity:".count)).lowercased(),
            tier: tier)
    }

    private static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}

/// Reads every Antigravity account from Proxyhub, which records each account's quota as agy calls pass
/// through its relay (and from the host's refresh timer for accounts no session uses). The taproot API
/// answers loopback without a key, so no credential is sent.
public actor AntigravityProxyClient {
    private let base: URL
    private let transport: any HTTPTransport

    public init(base: URL, transport: any HTTPTransport = LocalHTTPTransport()) throws {
        guard base.scheme == "http", base.host == "127.0.0.1", base.user == nil, base.password == nil,
              base.query == nil, base.fragment == nil,
              ["", "/"].contains(base.path) else { throw PersonalError.invalidURL }
        self.base = base
        self.transport = transport
    }

    /// The plans weight the pool, so without them the read fails like a missing quota (the app keeps the last pool
    /// or falls back to agy) instead of leaving every account outside the pool. The route only marks the next
    /// account, so its failure leaves the readings in place.
    public func fetch() async throws -> AntigravityPool {
        let quota = try await self.get("quota/current")
        let plans = try await self.get("accounts")
        let route = try? await self.get("antigravity/route")
        let pool = try AntigravityProxyParser.pool(quota: quota, route: route, plans: plans)
        guard !pool.accounts.isEmpty else { throw PersonalError.invalidResponse }
        return pool
    }

    private func get(_ path: String) async throws -> Data {
        var request = URLRequest(url: self.base.appendingPathComponent("taproot/api/v1/\(path)"))
        request.setValue("CodexBarPersonal/0.1", forHTTPHeaderField: "User-Agent")
        let response = try await self.transport.response(to: request)
        guard (200..<300).contains(response.status) else { throw PersonalError.http(response.status) }
        return response.data
    }
}

/// The account agy is signed in to. agy keeps its login in the Keychain item gemini/antigravity through
/// go-keyring, which writes it with /usr/bin/security, so reading it the same way needs no prompt. Only
/// the email leaves this function; `agy-account` (mac-configurations) switches which login is there.
public enum AntigravityAccount {
    /// go-keyring marks base64 with a prefix; an unmarked value may be base64 or the JSON itself.
    public static func email(keychainValue value: String) -> String? {
        let data = value.hasPrefix("go-keyring-base64:") ? Data(base64Encoded: String(value.dropFirst(18)))
            : Data(base64Encoded: value) ?? Data(value.utf8)
        guard let data,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let email = root["id_token_email"] as? String, !email.isEmpty else { return nil }
        return email
    }

    /// Blocking, so callers run it off the cooperative pool. A locked Keychain can hold `security` on a
    /// prompt; it is killed after 10 seconds and the email stays unknown.
    @Sendable public static func signedIn() -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", "gemini", "-a", "antigravity", "-w"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let watchdog = DispatchWorkItem { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: watchdog)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        guard process.terminationStatus == 0 else { return nil }
        let value = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.flatMap { self.email(keychainValue: $0) }
    }
}

/// Reads the signed-in `agy` CLI's usage report. Each run gets a private HOME whose only entry is a
/// link to the real ~/Library, so the Keychain login keeps working while the user's MCP servers,
/// conversations and settings under ~/.gemini are not loaded. Browser launchers fail, so an expired
/// login reports an error instead of opening Google sign-in. No model prompt is sent.
public actor AntigravityClient {
    private let executable: URL
    private let timeout: TimeInterval
    private let account: @Sendable () -> String?
    private var inFlight: Task<AntigravityQuota, Error>?

    public init(
        executable: URL,
        timeout: TimeInterval = 75,
        account: @escaping @Sendable () -> String? = AntigravityAccount.signedIn)
    {
        self.executable = executable
        self.timeout = timeout
        self.account = account
    }

    /// An explicit ANTIGRAVITY_CLI_PATH is authoritative; otherwise the usual install locations are tried.
    public static func locate(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = environment["ANTIGRAVITY_CLI_PATH"].map { [$0] }
            ?? ["\(home)/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }.map(URL.init(fileURLWithPath:))
    }

    public func fetch() async throws -> AntigravityQuota {
        if let inFlight { return try await inFlight.value }
        let task = Task { try await self.load() }
        self.inFlight = task
        defer { self.inFlight = nil }
        return try await task.value
    }

    private func load() async throws -> AntigravityQuota {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("codexbar-personal-agy-\(UUID().uuidString)")
        let home = root.appendingPathComponent("home")
        let work = root.appendingPathComponent("work")
        let bin = root.appendingPathComponent("bin")
        // removeItem deletes the Library link itself, never the real directory it points to.
        defer { try? manager.removeItem(at: root) }
        for directory in [home, work, bin] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [
                .posixPermissions: 0o700,
            ])
        }
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        try manager.createSymbolicLink(
            at: home.appendingPathComponent("Library"),
            withDestinationURL: manager.homeDirectoryForCurrentUser.appendingPathComponent("Library"))
        for name in ["open", "xdg-open"] {
            let launcher = bin.appendingPathComponent(name)
            try Data("#!/bin/sh\nexit 1\n".utf8).write(to: launcher)
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        }

        let inherited = ProcessInfo.processInfo.environment
        var environment = [
            "HOME": home.path,
            "PATH": "\(bin.path):/usr/bin:/bin:/usr/sbin:/sbin",
            "BROWSER": bin.appendingPathComponent("open").path,
            "AGY_CLI_DISABLE_AUTO_UPDATE": "true",
            "LANG": "en_US.UTF-8",
        ]
        for key in ["USER", "LOGNAME", "TMPDIR"] {
            environment[key] = inherited[key]
        }

        let process = Process()
        process.executableURL = self.executable
        process.arguments = ["-p", "/usage", "--output-format", "json"]
        process.currentDirectoryURL = work
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let timeout = self.timeout
        let data = try await Task.detached { () throws -> Data in
            try process.run()
            let watchdog = DispatchWorkItem {
                guard process.isRunning else { return }
                process.terminate()
                DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            watchdog.cancel()
            return data
        }.value
        guard process.terminationReason == .exit, process.terminationStatus == 0, data.count <= 1_048_576 else {
            throw PersonalError.antigravityFailed
        }
        let groups = try AntigravityParser.groups(data)
        let account = self.account
        let email = await withCheckedContinuation { done in
            DispatchQueue.global(qos: .utility).async { done.resume(returning: account()) }
        }
        return AntigravityQuota(updatedAt: Date(), groups: groups, account: email)
    }
}
