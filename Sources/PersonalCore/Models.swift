import Foundation

public enum Provider: String, Codable, CaseIterable, Sendable {
    case claude, codex

    public var title: String {
        self == .claude ? "Claude" : "Codex"
    }
}

public enum Tier: String, Codable, Sendable {
    case free = "Free", one = "1x", five = "5x", ten = "10x", twenty = "20x", fifty = "50x"

    public var capacity: Double? {
        switch self {
        case .free: nil
        case .one: 1
        case .five: 5
        case .ten: 10
        case .twenty: 20
        case .fifty: 50
        }
    }

    /// Multiples of Plus as OpenAI published them on 2026-11-08: Pro 100, 200 and 500 give 10, 20 and 50x.
    public static func codex(_ plan: String?) -> Self? {
        switch plan?.lowercased().replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "") {
        case "free": .free
        case "plus": .one
        case "prolite": .ten
        case "pro": .twenty
        case "promax": .fifty
        default: nil
        }
    }

    /// Proxyhub's Claude plan names (`/taproot/api/v1/accounts`), mapped as `QuotaParser.claudeTier` maps the
    /// profile: Max 20x counts as 10x. `max` (a Max tier the profile does not name) and `team` stay unknown.
    public static func claude(_ plan: String?) -> Self? {
        switch plan?.lowercased() {
        case "free": .free
        case "pro": .one
        case "max5": .five
        case "max20": .ten
        default: nil
        }
    }

    /// Proxyhub's Antigravity plans (loadCodeAssist's paid tier, `g1-pro-tier` read as `pro`) as multiples of
    /// Google AI Pro, from Google's 2026-05-19 plan change: Ultra gives 5x or 20x Pro's Antigravity quota. The
    /// tier id seen so far is plain `ultra` for an Ultra account, so it counts as 20x, the Ultra plan in use; a
    /// 5x Ultra would be overweighted. Google publishes the multiple for Gemini models; the Claude/GPT group is
    /// weighted the same way. Plus and other plans stay unknown.
    public static func antigravity(_ plan: String?) -> Self? {
        switch plan?.lowercased() {
        case "free": .free
        case "pro": .one
        case "ultra": .twenty
        default: nil
        }
    }
}

extension MenuProvider {
    /// The plan multiples of every provider. Each pool, in the menu and in the menu bar, adds accounts by these
    /// multiples through `WeightedPool`, never as one account each. The switch has no default, so a new provider
    /// does not compile until it maps its plans here and its pool goes through `WeightedPool`.
    public func tier(plan: String?) -> Tier? {
        switch self {
        case .claude: .claude(plan)
        case .codex: .codex(plan)
        case .antigravity: .antigravity(plan)
        }
    }
}

/// The pool rule shared by every provider: each account counts as its plan's multiple of the provider's base
/// paid plan (`Tier.capacity`), so 95% used on a 20x account weighs twenty times 95% on a 1x account. An account
/// without a known multiple (Free, an unknown plan, a failed read) or without the window stays outside the pool.
public struct WeightedPool: Codable, Sendable, Equatable {
    public struct Member: Sendable {
        public let tier: Tier?
        /// Nil when the account has no usable reading of the window.
        public let usedPercent: Double?
        public let resetsAt: Date?

        public init(tier: Tier?, usedPercent: Double?, resetsAt: Date?) {
            self.tier = tier
            self.usedPercent = usedPercent
            self.resetsAt = resetsAt
        }
    }

    public let usedPercent: Double
    public let capacity: Double
    public let usedCapacity: Double
    public let included: Int
    public let excluded: Int
    /// The soonest reset among the included accounts.
    public let resetsAt: Date?

    public static func calculate(_ members: [Member]) -> Self? {
        let included = members.compactMap { member -> (capacity: Double, used: Double, resetsAt: Date?)? in
            guard let capacity = member.tier?.capacity, let used = member.usedPercent, used.isFinite, used >= 0
            else { return nil }
            return (capacity, used, member.resetsAt)
        }
        guard !included.isEmpty else { return nil }
        let capacity = included.reduce(0) { $0 + $1.capacity }
        let used = included.reduce(0) { $0 + $1.capacity * $1.used / 100 }
        return Self(
            usedPercent: used / capacity * 100,
            capacity: capacity,
            usedCapacity: used,
            included: included.count,
            excluded: members.count - included.count,
            resetsAt: included.compactMap(\.resetsAt).min())
    }
}

public struct QuotaWindow: Codable, Sendable, Equatable {
    public let key: String
    public let label: String
    public let usedPercent: Double
    public let resetsAt: Date?
    public let minutes: Int?

    public init(key: String, label: String, usedPercent: Double, resetsAt: Date? = nil, minutes: Int? = nil) {
        self.key = key
        self.label = label
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
        self.minutes = minutes
    }
}

public struct AccountQuota: Codable, Sendable {
    public let id: String
    public let provider: Provider
    public let label: String
    public let tier: Tier?
    public let windows: [QuotaWindow]
    public let blocked: Bool
    public let error: String?
    /// Expiry of each saved limit reset still available, soonest first; nil entries never expire.
    /// Nil when the inventory could not be read, so a failed read is not shown as "no resets".
    public let resetCredits: [Date?]?
    /// When the windows were read: Proxyhub's newest reading of the account, or the app's own read.
    public let readAt: Date?

    public init(
        id: String,
        provider: Provider,
        label: String,
        tier: Tier?,
        windows: [QuotaWindow],
        blocked: Bool,
        error: String?,
        resetCredits: [Date?]? = nil,
        readAt: Date? = nil)
    {
        self.id = id
        self.provider = provider
        self.label = label
        self.tier = tier
        self.windows = windows
        self.blocked = blocked
        self.error = error
        self.resetCredits = resetCredits
        self.readAt = readAt
    }
}

/// One Claude or Codex account as Proxyhub last read it; see `QuotaParser.proxyhub`.
public struct ProxyhubReading: Sendable {
    public let windows: [QuotaWindow]
    public let blocked: Bool
    /// Proxyhub's newest reading of the account.
    public let readAt: Date
}

public struct PoolQuota: Codable, Sendable {
    public let provider: Provider
    public let key: String
    public let pool: WeightedPool

    public var usedPercent: Double { self.pool.usedPercent }
    public var capacity: Double { self.pool.capacity }
    public var usedCapacity: Double { self.pool.usedCapacity }
    public var included: Int { self.pool.included }
    public var excluded: Int { self.pool.excluded }
    public var resetsAt: Date? { self.pool.resetsAt }

    public static func calculate(accounts: [AccountQuota], provider: Provider, key: String) -> Self? {
        let members = accounts.filter { $0.provider == provider }.map { account in
            let window = account.error == nil ? account.windows.first { $0.key == key } : nil
            return WeightedPool.Member(tier: account.tier, usedPercent: window?.usedPercent, resetsAt: window?.resetsAt)
        }
        return WeightedPool.calculate(members).map { Self(provider: provider, key: key, pool: $0) }
    }
}

public struct QuotaSnapshot: Codable, Sendable {
    public let updatedAt: Date
    public let accounts: [AccountQuota]

    /// Weighted pools per provider: 5h, weekly and, for Claude, the weekly Fable allowance.
    public var pools: [PoolQuota] {
        Provider.allCases.flatMap { provider in
            ["5h", "7d", "fable"].compactMap { PoolQuota.calculate(accounts: self.accounts, provider: provider, key: $0) }
        }
    }
}

public enum PersonalError: LocalizedError, Sendable {
    case missingCredential, invalidURL, http(Int), invalidResponse, historyUnavailable, invalidHistory
    case antigravityUnavailable, antigravityFailed

    public var errorDescription: String? {
        switch self {
        case .missingCredential: L10n
            .tr("Management credential unavailable. Start the app through the agent-kit launcher.")
        case .invalidURL: L10n.tr("The proxy must use HTTP on 127.0.0.1.")
        case let .http(status): L10n.tr("Request unavailable (HTTP %ld).", status)
        case .invalidResponse: L10n.tr("The service returned incompatible data.")
        case .historyUnavailable: L10n.tr("Could not read the local proxy history.")
        case .invalidHistory: L10n.tr("The history contains incompatible data.")
        case .antigravityUnavailable: L10n.tr("agy not found. Install the Antigravity CLI.")
        case .antigravityFailed: L10n.tr("Antigravity did not respond. Run agy in Terminal to sign in again.")
        }
    }
}

public enum Display {
    public static func compact(_ value: Int64) -> String {
        if value >= 1_000_000_000 { return L10n.tr("%.2f B", Double(value) / 1e9) }
        if value >= 1_000_000 { return L10n.tr("%.1f M", Double(value) / 1e6) }
        if value >= 1000 { return L10n.tr("%.1f K", Double(value) / 1000) }
        return String(value)
    }

    public static func reset(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return L10n.tr("reset unavailable") }
        let minutes = max(0, Int(date.timeIntervalSince(now) / 60))
        if minutes < 60 { return L10n.tr("resets in %ld min", minutes) }
        if minutes < 2880 { return L10n.tr("resets in %ldh%02ld", minutes / 60, minutes % 60) }
        return L10n.tr("resets in %ldd %ldh", minutes / 1440, minutes % 1440 / 60)
    }

    public static func resetCount(_ count: Int) -> String {
        count == 1 ? L10n.tr("1 reset") : L10n.tr("%ld resets", count)
    }

    /// Countdown under two days, calendar date after that.
    public static func expiry(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return L10n.tr("no expiry") }
        let minutes = max(0, Int(date.timeIntervalSince(now) / 60))
        if minutes < 60 { return L10n.tr("expires in %ld min", minutes) }
        if minutes < 2880 { return L10n.tr("expires in %ldh%02ld", minutes / 60, minutes % 60) }
        return L10n.tr("expires %@", date.formatted(date: .abbreviated, time: .omitted))
    }
}
