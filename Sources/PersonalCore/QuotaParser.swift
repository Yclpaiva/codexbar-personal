import Foundation

public enum QuotaParser {
    public static func windows(provider: Provider, data: Data) throws -> [QuotaWindow] {
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        var windows: [QuotaWindow] = []
        func add(_ key: String, _ label: String, _ percent: Any?, _ reset: Any?, _ minutes: Int?) {
            guard let value = percent as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                  value.doubleValue.isFinite, value.doubleValue >= 0 else { return }
            windows.append(QuotaWindow(
                key: key,
                label: label,
                usedPercent: value.doubleValue,
                resetsAt: Self.date(reset),
                minutes: minutes))
        }
        if provider == .claude {
            for limit in root["limits"] as? [[String: Any]] ?? [] {
                let kind = limit["kind"] as? String
                if kind == "session" { add("5h", "5h", limit["percent"], limit["resets_at"], 300) }
                if kind == "weekly_all" { add("7d", "7d", limit["percent"], limit["resets_at"], 10080) }
                if kind == "weekly_scoped",
                   let scope = limit["scope"] as? [String: Any], let model = scope["model"] as? [String: Any],
                   let label = model["display_name"] as? String
                {
                    // Every Fable generation ("Fable", "Fable 5") shares the key the "fable" pool reads.
                    let key = label.lowercased().hasPrefix("fable") ? "fable" : label.lowercased()
                    add(key, label, limit["percent"], limit["resets_at"], 10080)
                }
            }
            for (key, field, minutes) in [("5h", "five_hour", 300), ("7d", "seven_day", 10080)]
                where !windows.contains(where: { $0.key == key })
            {
                let item = root[field] as? [String: Any] ?? [:]
                add(key, key, item["utilization"], item["resets_at"], minutes)
            }
        } else {
            let rate = root["rate_limit"] as? [String: Any] ?? [:]
            for field in ["primary_window", "secondary_window"] {
                guard let item = rate[field] as? [String: Any] else { continue }
                let minutes = (item["limit_window_seconds"] as? Int).map { $0 / 60 }
                let key = minutes.map(Self.codexKey) ?? "?"
                add(key, key, item["used_percent"], item["reset_at"], minutes)
            }
        }
        guard !windows.isEmpty else { throw PersonalError.invalidResponse }
        return windows
    }

    /// Codex windows are named by duration in the largest whole unit: Free's 30-day window is "30d", not "43200min".
    static func codexKey(minutes: Int) -> String {
        minutes % 1440 == 0 ? "\(minutes / 1440)d" : minutes % 60 == 0 ? "\(minutes / 60)h" : "\(minutes)min"
    }

    public static func codexDetails(_ data: Data) throws -> (Tier?, Bool) {
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        let rate = root["rate_limit"] as? [String: Any] ?? [:]
        return (
            Tier.codex(root["plan_type"] as? String),
            rate["limit_reached"] as? Bool == true || rate["allowed"] as? Bool == false)
    }

    public static func claudeTier(_ data: Data) throws -> Tier? {
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        let organization = root["organization"] as? [String: Any] ?? [:]
        let account = root["account"] as? [String: Any] ?? [:]
        let rate = organization["rate_limit_tier"] as? String ?? ""
        if rate.hasSuffix("claude_max_20x") || rate.hasSuffix("claude_max_10x") { return .ten }
        if rate.hasSuffix("claude_max_5x") { return .five }
        if organization["organization_type"] as? String == "claude_pro" || account["has_claude_pro"] as? Bool ==
            true { return .one }
        if ["claude_free", "free"].contains(organization["organization_type"] as? String ?? "") { return .free }
        return nil
    }

    /// `cedar_ember` block of Claude's `/api/oauth/usage?cedar_ember=1`: one entry per reset left in a grant
    /// that is not paused, has started and has not expired. Nil when the block is missing, so the inventory
    /// is unknown; empty when the account is not eligible, as right after using a reset. A malformed grant
    /// is skipped.
    public static func claudeResetCredits(_ data: Data, now: Date = Date()) -> [Date?]? {
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard let block = root["cedar_ember"] as? [String: Any], let eligible = block["eligible"] as? Bool
        else { return nil }
        guard eligible else { return [] }
        var expirations: [Date?] = []
        for grant in block["grants"] as? [[String: Any]] ?? [] {
            guard grant["paused"] as? Bool == false, let left = grant["resets_left"] as? Int, left > 0 else { continue }
            if let starts = Self.date(grant["starts_at"]), starts > now { continue }
            let ends = Self.date(grant["ends_at"])
            if let ends, ends <= now { continue }
            // Grants hold one reset each; a larger count is capped instead of trusted.
            expirations += Array(repeating: ends, count: min(left, 50))
        }
        return Self.soonestFirst(expirations)
    }

    /// Codex `/wham/rate-limit-reset-credits`: credits with status `available` that have not expired.
    public static func codexResetCredits(_ data: Data, now: Date = Date()) -> [Date?]? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let credits = root["credits"] as? [[String: Any]] else { return nil }
        let expirations = credits.compactMap { credit -> Date?? in
            guard credit["status"] as? String == "available" else { return nil }
            let expires = Self.date(credit["expires_at"])
            return expires.map { $0 > now } ?? true ? .some(expires) : nil
        }
        return Self.soonestFirst(expirations)
    }

    /// Claude and Codex accounts from Proxyhub's `/taproot/api/v1/quota/current`, keyed by auth index.
    /// Windows match what `windows` reads from the usage endpoints. Zero-length slots (Claude overage, Codex placeholders) and windows the account no
    /// longer reports are skipped. A window whose reset passed since its reading counts as empty. Accounts
    /// left without windows are omitted.
    public static func proxyhub(quota: Data, now: Date = Date()) throws -> [String: ProxyhubReading] {
        struct Current: Decodable { let accounts: [Account] }
        struct Account: Decodable { let authIndex: String; let provider: String; let windows: [Window] }
        struct Window: Decodable {
            let window: String
            let utilization: Double
            let resetsAt: String?
            let status: String?
            let observedAt: String
            let periodSeconds: Int?
        }

        guard let current = try? JSONDecoder().decode(Current.self, from: quota) else {
            throw PersonalError.invalidResponse
        }
        var readings: [String: ProxyhubReading] = [:]
        for account in current.accounts {
            guard let provider = Provider(rawValue: account.provider) else { continue }
            struct Entry { let window: QuotaWindow; let status: String?; let observed: Date; let lapsed: Date }
            let entries = account.windows.compactMap { window -> Entry? in
                guard let seconds = window.periodSeconds, seconds >= 60, window.utilization.isFinite,
                      window.utilization >= 0, let observed = Self.date(window.observedAt),
                      let name = Self.proxyhubName(provider, window.window, minutes: seconds / 60)
                else { return nil }
                let reset = Self.date(window.resetsAt)
                let passed = reset.map { $0 <= now } == true
                return Entry(
                    window: QuotaWindow(
                        key: name.0,
                        label: name.1,
                        usedPercent: passed ? 0 : window.utilization * 100,
                        resetsAt: passed ? nil : reset,
                        minutes: seconds / 60),
                    status: passed ? nil : window.status?.lowercased(),
                    observed: observed,
                    // When the reading stopped applying: its reset, or one period after it was read.
                    lapsed: reset ?? observed.addingTimeInterval(TimeInterval(seconds)))
            }
            guard let newest = entries.map(\.observed).max() else { continue }
            var latest: [String: Entry] = [:]
            for entry in entries {
                // Proxyhub's dashboard rule (`activeWindows`): a window the account no longer reports has
                // both passed its reset and gone a whole period without a reading while others were read.
                let lagging = newest.timeIntervalSince(entry.observed) > TimeInterval((entry.window.minutes ?? 0) * 60)
                if lagging, entry.lapsed <= now { continue }
                if latest[entry.window.key].map({ $0.observed < entry.observed }) ?? true {
                    latest[entry.window.key] = entry
                }
            }
            guard !latest.isEmpty else { continue }
            let rank = ["5h": 0, "7d": 1, "fable": 2]
            let windows = latest.values.map(\.window).sorted {
                (rank[$0.key] ?? 3, $0.minutes ?? 0, $0.key) < (rank[$1.key] ?? 3, $1.minutes ?? 0, $1.key)
            }
            readings[account.authIndex] = ProxyhubReading(
                windows: windows,
                blocked: latest.values.contains { $0.window.usedPercent >= 100 || $0.status == "rejected" },
                readAt: newest)
        }
        return readings
    }

    /// Plan names (`max20`, `promax`, ...) from Proxyhub's `/taproot/api/v1/accounts`, keyed by auth index.
    /// Read apart from the windows, so an account Proxyhub has no reading for still gets its tier.
    public static func proxyhubPlans(_ data: Data) -> [String: String] {
        struct Plans: Decodable { let accounts: [Plan] }
        struct Plan: Decodable { let authIndex: String; let plan: String? }
        return (try? JSONDecoder().decode(Plans.self, from: data))?.accounts
            .reduce(into: [:]) { $0[$1.authIndex] = $1.plan } ?? [:]
    }

    /// How old Proxyhub's newest reading of an account may be before the app reads the account itself.
    public static let staleAfter: TimeInterval = 1800

    private static func proxyhubName(_ provider: Provider, _ window: String, minutes: Int) -> (String, String)? {
        switch provider {
        case .claude:
            if window == "five_hour" { return ("5h", "5h") }
            if window == "seven_day" { return ("7d", "7d") }
            let model = window.dropFirst("seven_day_".count)
            guard window.hasPrefix("seven_day_"), !model.isEmpty else { return nil }
            // Every Fable generation shares the key the "fable" pool reads, as in `windows`. Other model limits
            // the usage read lists are kept; feature windows such as seven_day_oauth_apps are not.
            if model.lowercased().hasPrefix("fable") { return ("fable", "Fable") }
            guard ["opus", "sonnet"].contains(model.lowercased()) else { return nil }
            return (model.lowercased(), model.capitalized)
        case .codex:
            // Additional Codex limits (codex_<name>_<slot>) are left out, as the usage read leaves them out.
            guard ["codex_primary", "codex_secondary"].contains(window) else { return nil }
            let key = Self.codexKey(minutes: minutes)
            return (key, key)
        }
    }

    private static func soonestFirst(_ dates: [Date?]) -> [Date?] {
        dates.sorted { ($0 ?? .distantFuture) < ($1 ?? .distantFuture) }
    }

    private static func date(_ value: Any?) -> Date? {
        if let seconds = value as? Double, seconds.isFinite, seconds > 0 { return Date(timeIntervalSince1970: seconds) }
        guard let string = value as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: string) ?? ISO8601DateFormatter().date(from: string)
    }
}
