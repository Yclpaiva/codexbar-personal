import Foundation
import PersonalCore
import SQLite3

struct PersonalCoreTests {
    func `pool weights paid capacity and explicitly excludes free failed and missing windows`() throws {
        let accounts = [
            Self.account("one", tier: .one, used: 100),
            Self.account("five", tier: .five, used: 20),
            Self.account("free", tier: .free, used: 100),
            Self.account("unknown", tier: nil, used: 100),
            Self.account("failed", tier: .twenty, used: 90, error: "HTTP 503"),
        ]
        let pool = try require(PoolQuota.calculate(accounts: accounts, provider: .codex, key: "7d"))
        try expect(pool.capacity == 6)
        try expect(abs(pool.usedPercent - 100.0 / 3) < 0.0001)
        try expect(pool.usedCapacity == 2)
        try expect(pool.included == 2)
        try expect(pool.excluded == 3)
        try expect(PoolQuota.calculate(accounts: accounts, provider: .claude, key: "7d") == nil)
        try expect(PoolQuota.calculate(accounts: accounts, provider: .codex, key: "5h") == nil)
    }

    func `codex windows use duration rather than primary secondary ordering`() throws {
        let data = Data(
            #"""
            {
              "rate_limit": {
                "primary_window": {
                  "used_percent": 81,
                  "limit_window_seconds": 604800,
                  "reset_at": 1794000000
                },
                "secondary_window": {
                  "used_percent": 12,
                  "limit_window_seconds": 18000
                }
              }
            }
            """#
                .utf8)
        let windows = try QuotaParser.windows(provider: .codex, data: data)
        try expect(windows.map(\.key) == ["7d", "5h"])
        try expect(windows.first?.resetsAt == Date(timeIntervalSince1970: 1_794_000_000))
        let free = Data(#"{"rate_limit":{"primary_window":{"used_percent":43,"limit_window_seconds":2592000}}}"#.utf8)
        try expect(try QuotaParser.windows(provider: .codex, data: free).map(\.key) == ["30d"])
    }

    func `claude supports structured and legacy quotas without duplicate session windows`() throws {
        let data = Data(
            #"""
            {
              "limits": [
                {
                  "kind": "session",
                  "percent": 24,
                  "resets_at": "2026-11-08T18:00:00Z"
                }
              ],
              "five_hour": {
                "utilization": 99
              },
              "seven_day": {
                "utilization": 62
              }
            }
            """#
                .utf8)
        let windows = try QuotaParser.windows(provider: .claude, data: data)
        try expect(windows.map(\.usedPercent) == [24, 62])
        try expect(windows.first?.resetsAt != nil)
        try expectThrows {
            try QuotaParser.windows(provider: .claude, data: Data(#"{"five_hour":{"utilization":true}}"#.utf8))
        }
    }

    func `claude fable windows from every account form a weighted fable pool`() throws {
        func usage(_ name: String, _ percent: Int) -> Data {
            Data(#"{"limits":[{"kind":"weekly_all","percent":50},{"kind":"weekly_scoped","percent":\#(percent),"scope":{"model":{"display_name":"\#(name)"}}}]}"#.utf8)
        }
        let ten = try QuotaParser.windows(provider: .claude, data: usage("Fable", 100))
        let five = try QuotaParser.windows(provider: .claude, data: usage("Fable 5", 40))
        try expect(ten.map(\.key) == ["7d", "fable"] && five.map(\.key) == ["7d", "fable"])
        try expect(five.last?.label == "Fable 5")
        func account(_ id: String, _ tier: Tier, _ windows: [QuotaWindow]) -> AccountQuota {
            AccountQuota(id: id, provider: .claude, label: id, tier: tier, windows: windows, blocked: false, error: nil)
        }
        let accounts = [account("ten", .ten, ten), account("five", .five, five), account("old", .ten, [ten[0]])]
        let fable = try require(PoolQuota.calculate(accounts: accounts, provider: .claude, key: "fable"))
        try expect(fable.capacity == 15 && fable.usedCapacity == 12 && fable.included == 2 && fable.excluded == 1)
        let pools = Demo.snapshot().pools
        try expect(pools.contains { $0.provider == .claude && $0.key == "fable" })
        try expect(!pools.contains { $0.provider == .codex && $0.key == "fable" })
    }

    func `tiers preserve Yuri effective Claude max capacity and Codex Pro multiples`() throws {
        try expect(Tier.codex("pro_lite") == .ten)
        try expect(Tier.codex("promax") == .fifty)
        try expect(Tier.codex("pro-max") == .fifty)
        try expect(Tier.codex("pro") == .twenty)
        try expect(try QuotaParser
            .claudeTier(Data(#"{"organization":{"rate_limit_tier":"default_claude_max_20x"}}"#.utf8)) == .ten)
    }

    func `cache and reasoning are not billed twice and long context uses whole request rates`() throws {
        let prices = try Self.prices()
        let codex = TokenCounts(input: 1000, output: 100, cacheRead: 200, cacheWrite: 100, reasoning: 30)
        try expect(try codex.total(provider: .codex) == 1100)
        try expect(try prices.cost(provider: .codex, model: "fictional-test", tokens: codex) == 0.00267)
        let claude = TokenCounts(input: 1000, output: 100, cacheRead: 200, cacheWrite: 300, reasoning: 50)
        try expect(try claude.total(provider: .claude) == 1600)
        try expect(try abs(require(prices.cost(provider: .claude, model: "fictional-test", tokens: claude)) -
                0.005685) <
            1e-12)
        let exact = TokenCounts(input: 272_000, output: 100)
        let above = TokenCounts(input: 272_001, output: 100)
        try expect(try prices.cost(provider: .codex, model: "fictional-test", tokens: exact) == 0.545)
        try expect(try abs(require(prices.cost(provider: .codex, model: "fictional-test", tokens: above)) - 1.089504) <
            1e-12)
        try expect(try prices.cost(provider: .codex, model: "unknown", tokens: exact) == nil)
        try expectThrows {
            try TokenCounts(input: 10, output: 0, cacheRead: 11).total(provider: .codex)
        }
        try expectThrows { try TokenCounts(input: .max, output: 1).total(provider: .codex) }
    }

    func `history keeps range totals unknown prices and failed attempts without writes`() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try fixture.execute("""
        INSERT INTO events VALUES ('2026-11-08','codex','fictional-test',1000,100,200,100,30,0);
        INSERT INTO events VALUES ('2026-11-07','claude','fictional-test',1000,100,200,300,50,1);
        INSERT INTO events VALUES ('2026-11-08','codex','unknown',100,5,0,0,0,0);
        INSERT INTO events VALUES ('2026-10-01','codex','fictional-test',9000,900,0,0,0,0);
        INSERT INTO events VALUES ('2026-11-09','codex','fictional-test',9000,900,0,0,0,0);
        """)
        let before = try Data(contentsOf: fixture.url)
        let report = try HistoryReader.load(
            databaseURL: fixture.url,
            days: 7,
            now: Self.now,
            calendar: Self.calendar,
            prices: Self.prices())
        try expect(report.totals.requests == 3)
        try expect(report.totals.tokens == 2805)
        try expect(report.totals.failed == 1)
        try expect(report.totals.unpricedRequests == 1)
        try expect(abs(report.totals.costUSD - 0.008355) < 1e-12)
        try expect(report.daily.count == 7)
        try expect(report.daily.first?.day == "2026-11-02")
        try expect(report.daily.map(\.totals.tokens).reduce(0, +) == report.totals.tokens)
        try expect(report.models.map(\.totals.tokens).reduce(0, +) == report.totals.tokens)
        try expect(try Data(contentsOf: fixture.url) == before)
    }

    func `missing and malformed history fail visibly without creating a database`() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let missing = fixture.url.deletingLastPathComponent().appendingPathComponent("missing.sqlite")
        try expectThrows { try HistoryReader.load(databaseURL: missing) }
        try expect(!FileManager.default.fileExists(atPath: missing.path))
        try fixture.execute("INSERT INTO events VALUES ('2026-11-08','codex','x',1,1,0,0,2,0)")
        try expectThrows {
            try HistoryReader.load(
                databaseURL: fixture.url,
                now: Self.now,
                calendar: Self.calendar,
                prices: Self.prices())
        }
    }

    func `network shares refreshes and keeps upstream token placeholders`() async throws {
        let transport = FixtureTransport()
        let client = try ProxyClient(key: "fixture-key", transport: transport)
        let snapshots = try await withThrowingTaskGroup(of: QuotaSnapshot.self) { group in
            for _ in 0..<8 {
                group.addTask { try await client.fetch() }
            }
            var snapshots: [QuotaSnapshot] = []
            for try await snapshot in group {
                snapshots.append(snapshot)
            }
            return snapshots
        }
        try expect(snapshots.count == 8)
        try expect(snapshots.allSatisfy { $0.accounts.count == 1 && $0.accounts[0].tier == .ten })
        try expect(snapshots[0].accounts[0].resetCredits?.count == 1)
        let requests = await transport.requests
        // Credentials, Proxyhub's quota and plans (absent here, as on plain CLIProxyAPI), then the account's
        // own reads.
        try expect(requests.count == 5)
        let management = requests.filter { $0.url?.path.hasPrefix("/v8/management/") == true }
        try expect(management.count == 3)
        try expect(management.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-key" })
        let body = try require(requests.last?.httpBody)
        let payload = try require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        try expect(payload["method"] as? String == "GET")
        try expect((payload["header"] as? [String: String])?["Authorization"] == "Bearer $TOKEN$")
        try expect(!(String(data: body, encoding: .utf8) ?? "").contains("fixture-key"))
    }

    func `client preserves partial account errors and rejects credential destinations outside loopback`() async throws {
        let transport = FixtureTransport(status: 429)
        let snapshot = try await ProxyClient(key: "fixture", transport: transport).fetch()
        try expect(snapshot.accounts.first?.error?.contains("429") == true)
        try expect(snapshot.pools.isEmpty)
        try expectThrows { try ProxyClient(
            base: require(URL(string: "http://example.com")),
            key: "fixture") }
        try expectThrows { try ProxyClient(
            base: require(URL(string: "http://127.0.0.1?secret=1")),
            key: "fixture") }
    }

    func `proxyhub readings keep an account whose own usage read is rate limited`() async throws {
        let read = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-60))
        let quota = Data(#"""
        {"accounts":[{"authIndex":"synthetic","provider":"codex","windows":[
          {"window":"codex_primary","utilization":0.2,"resetsAt":"2099-01-01T00:00:00Z","status":"allowed","observedAt":"\#(read)","periodSeconds":604800}]}]}
        """#.utf8)
        let plans = Data(#"{"accounts":[{"authIndex":"synthetic","provider":"codex","plan":"pro"}]}"#.utf8)
        let transport = FixtureTransport(status: 429, quota: quota, plans: plans)
        let client = try ProxyClient(key: "fixture-key", transport: transport)
        let snapshot = try await client.fetch()
        let account = try require(snapshot.accounts.first)
        try expect(account.error == nil && account.tier == .twenty && account.resetCredits == nil)
        let pool = try require(snapshot.pools.first { $0.key == "7d" })
        try expect(pool.included == 1 && pool.excluded == 0 && abs(pool.usedPercent - 20) < 0.0001)
        _ = try await client.fetch()
        let requests = await transport.requests
        let bridged = bridgedURLs(requests)
        // The windows come from Proxyhub; only the reset inventory is read upstream, once per interval.
        try expect(bridged == ["https://chatgpt.com/backend-api/wham/rate-limit-reset-credits"])
        try expect(requests.filter { $0.url?.path.hasPrefix("/taproot/") == true }
            .allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil })

        // A credential the reset read finds refused leaves the pools even while its reading is fresh.
        let revoked = try await ProxyClient(
            key: "fixture-key",
            transport: FixtureTransport(status: 401, quota: quota, plans: plans)).fetch()
        try expect(revoked.accounts.first?.error?.contains("401") == true && revoked.pools.isEmpty)

        // A reading Proxyhub stopped refreshing is read again directly; when that read fails too, the older
        // reading keeps the account in the pool instead of the error.
        let old = Date().addingTimeInterval(-7200)
        let stale = Data(String(decoding: quota, as: UTF8.self)
            .replacingOccurrences(of: read, with: ISO8601DateFormatter().string(from: old)).utf8)
        let staleTransport = FixtureTransport(status: 429, quota: stale, plans: plans)
        let kept = try await ProxyClient(key: "fixture-key", transport: staleTransport).fetch()
        try expect(kept.accounts.first?.error == nil && kept.pools.first { $0.key == "7d" }?.included == 1)
        try expect(kept.accounts.first?.readAt.map { abs($0.timeIntervalSince(old)) < 1 } == true)
        let staleRequests = await staleTransport.requests
        // The failed usage read also stands in for the reset read, so the provider is not asked twice.
        try expect(bridgedURLs(staleRequests) == ["https://chatgpt.com/backend-api/wham/usage"])
        // A refused credential is not a passing failure: the old reading does not hide the error.
        let refused = try await ProxyClient(
            key: "fixture-key",
            transport: FixtureTransport(status: 401, quota: stale, plans: plans)).fetch()
        try expect(refused.accounts.first?.error?.contains("401") == true && refused.pools.isEmpty)
        // An account Proxyhub has never read keeps the direct read's error, as before, but still gets its plan.
        let unread = Data(#"{"accounts":[]}"#.utf8)
        let direct = try await ProxyClient(
            key: "fixture-key",
            transport: FixtureTransport(status: 429, quota: unread, plans: plans)).fetch()
        try expect(direct.accounts.first?.error?.contains("429") == true && direct.pools.isEmpty)
        try expect(direct.accounts.first?.tier == .twenty)
    }

    func `proxyhub windows match the usage reads and drop placeholders and dropped windows`() throws {
        let now = try require(ISO8601DateFormatter().date(from: "2026-12-10T19:00:00Z"))
        let quota = Data(#"""
        {"accounts":[
          {"authIndex":"claude-a","provider":"claude","windows":[
            {"window":"overage","utilization":0,"resetsAt":"2026-12-01T00:00:00Z","status":"allowed","observedAt":"2026-11-20T22:14:21.309Z","periodSeconds":0},
            {"window":"seven_day_opus","utilization":0.3,"resetsAt":"2026-12-14T01:00:00Z","status":"allowed","observedAt":"2026-12-10T18:56:50.308Z","periodSeconds":604800},
            {"window":"seven_day_fable","utilization":1,"resetsAt":"2026-12-14T01:00:00.131Z","status":"rejected","observedAt":"2026-12-10T18:00:00Z","periodSeconds":604800},
            {"window":"seven_day_sonnet","utilization":0.7,"resetsAt":"2026-12-05T00:00:00Z","status":"allowed","observedAt":"2026-12-01T00:00:00Z","periodSeconds":604800},
            {"window":"seven_day_oauth_apps","utilization":1,"resetsAt":"2026-12-14T01:00:00Z","status":"allowed","observedAt":"2026-12-10T18:56:50Z","periodSeconds":604800},
            {"window":"seven_day","utilization":0.81,"resetsAt":"2026-12-14T01:00:00.131Z","status":"allowed","observedAt":"2026-12-10T18:56:50.308Z","periodSeconds":604800},
            {"window":"five_hour","utilization":0.9,"resetsAt":"2026-12-10T18:00:00Z","status":"allowed","observedAt":"2026-12-10T17:50:00Z","periodSeconds":18000},
            {"window":"five_hour","utilization":0.4,"resetsAt":"2026-12-10T22:00:00Z","status":"allowed","observedAt":"2026-12-10T18:58:00Z","periodSeconds":18000}]},
          {"authIndex":"claude-b","provider":"claude","windows":[
            {"window":"seven_day_fable_5","utilization":0.4,"resetsAt":"2026-12-14T01:00:00Z","status":"allowed","observedAt":"2026-12-10T18:56:50Z","periodSeconds":604800}]},
          {"authIndex":"codex-a","provider":"codex","windows":[
            {"window":"codex_secondary","utilization":0,"resetsAt":"2026-12-10T13:50:57Z","status":"allowed","observedAt":"2026-12-10T13:50:57Z","periodSeconds":0},
            {"window":"codex_primary","utilization":0.02,"resetsAt":"2026-12-17T09:33:19Z","status":"allowed","observedAt":"2026-12-10T18:56:50Z","periodSeconds":604800},
            {"window":"codex_bengalfox_primary","utilization":0.5,"resetsAt":null,"status":"allowed","observedAt":"2026-12-10T18:56:50Z","periodSeconds":18000}]},
          {"authIndex":"codex-b","provider":"codex","windows":[
            {"window":"codex_secondary","utilization":0.83,"resetsAt":"2026-11-19T02:04:03Z","status":"allowed","observedAt":"2026-11-14T09:47:01Z","periodSeconds":0}]},
          {"authIndex":"ext:antigravity:a@example.com","provider":"antigravity","windows":[
            {"window":"agy_gemini_weekly","utilization":0.5,"resetsAt":null,"observedAt":"2026-12-10T18:56:50Z","periodSeconds":604800}]}
        ]}
        """#.utf8)
        let plans = QuotaParser.proxyhubPlans(Data(
            #"{"accounts":[{"authIndex":"claude-a","plan":"max20"},{"authIndex":"codex-a","plan":"promax"}]}"#.utf8))
        let readings = try QuotaParser.proxyhub(quota: quota, now: now)
        try expect(Set(readings.keys) == ["claude-a", "claude-b", "codex-a"])
        let claude = try require(readings["claude-a"])
        // Fable, read by Proxyhub's poll only, lags the header-fed windows and stays while its reset is ahead;
        // Sonnet's reset passed and it went a week unread, so the account no longer reports it.
        try expect(claude.windows.map(\.key) == ["5h", "7d", "fable", "opus"])
        try expect(claude.windows.map(\.label) == ["5h", "7d", "Fable", "Opus"])
        try expect(abs(claude.windows[0].usedPercent - 40) < 0.0001 && claude.windows[0].minutes == 300)
        try expect(abs(claude.windows[1].usedPercent - 81) < 0.0001)
        try expect(claude.blocked && claude.readAt == ISO8601DateFormatter().date(from: "2026-12-10T18:58:00Z"))
        try expect(Tier.claude(plans["claude-a"]) == .ten && Tier.claude("max5") == .five && Tier.claude("team") == nil)
        try expect(readings["claude-b"]?.windows.map { "\($0.key) \($0.label)" } == ["fable Fable"])
        let codex = try require(readings["codex-a"])
        try expect(codex.windows.map(\.key) == ["7d"] && !codex.blocked && Tier.codex(plans["codex-a"]) == .fifty)
        // A reset that passed since the reading counts as empty and no longer blocks.
        let later = try require(ISO8601DateFormatter().date(from: "2026-12-14T02:00:00Z"))
        let reset = try require(QuotaParser.proxyhub(quota: quota, now: later)["claude-a"])
        try expect(!reset.blocked && QuotaParser.proxyhubPlans(Data("not json".utf8)).isEmpty)
        try expect(reset.windows.first { $0.key == "fable" }.map { $0.usedPercent == 0 && $0.resetsAt == nil } == true)
        try expectThrows { try QuotaParser.proxyhub(quota: Data("not json".utf8)) }
    }

    func `antigravity converts remaining fractions and keeps model extras out of the headline`() throws {
        let groups = try AntigravityParser.groups(Self.antigravityReport)
        try expect(groups.map(\.name) == ["Gemini Models", "Claude and GPT models", "Gemini 4 Argon"])
        try expect(groups[0].windows.map(\.label) == ["7d", "5h"])
        try expect(abs(groups[1].windows[0].usedPercent - 25) < 0.0001)
        try expect(groups[0].windows[0].resetsAt == Date(timeIntervalSince1970: 2_110_395_214))
        let quota = AntigravityQuota(updatedAt: Date(), groups: groups)
        try expect(abs((quota.usedPercent(minutes: 10080) ?? -1) - 25) < 0.0001)
        try expect(abs((quota.usedPercent(minutes: 300) ?? -1) - 10) < 0.0001)
        try expectThrows { try AntigravityParser.groups(Data(#"{"status":"ERROR"}"#.utf8)) }
        try expectThrows { try AntigravityParser.groups(Data(
            #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"G","buckets":[{"id":"x","window":"5h","remaining_fraction":true}]}]}}}"#
                .utf8)) }
    }

    func `antigravity reads only the email from the agy keychain login`() throws {
        let login = #"{"auth_method":"consumer","id_token_email":"igor@example.com","token":{"refresh_token":"r"}}"#
        let value = "go-keyring-base64:" + Data(login.utf8).base64EncodedString()
        try expect(AntigravityAccount.email(keychainValue: value) == "igor@example.com")
        try expect(AntigravityAccount.email(keychainValue: Data(login.utf8).base64EncodedString()) == "igor@example.com")
        try expect(AntigravityAccount.email(keychainValue: login) == "igor@example.com")
        try expect(AntigravityAccount.email(keychainValue: "go-keyring-base64:not-base64") == nil)
        try expect(AntigravityAccount.email(keychainValue: "go-keyring-base64:" + Data("{}".utf8).base64EncodedString()) == nil)
        let quota = AntigravityQuota(updatedAt: Date(timeIntervalSince1970: 1), groups: [], account: "igor@example.com")
        let decoded = try JSONDecoder().decode(AntigravityQuota.self, from: JSONEncoder().encode(quota))
        try expect(decoded.account == "igor@example.com" && decoded.updatedAt == quota.updatedAt)
    }

    func `antigravity reads every account from proxyhub and marks the routed one`() async throws {
        let quota = Data(#"""
        {"accounts":[
          {"authIndex":"claude-a","provider":"claude","windows":[{"window":"seven_day","utilization":0.5,"resetsAt":null,"observedAt":"2026-12-10T13:00:00Z","periodSeconds":604800}]},
          {"authIndex":"ext:antigravity:bob@example.com","provider":"antigravity","windows":[
            {"window":"agy_3p_5h","utilization":0,"resetsAt":null,"observedAt":"2026-12-09T01:00:00Z","periodSeconds":18000},
            {"window":"agy_gemini_5h","utilization":0.5,"resetsAt":"2026-12-09T06:00:00Z","observedAt":"2026-12-09T01:00:00Z","periodSeconds":18000},
            {"window":"agy_gemini_weekly","utilization":0.0004,"resetsAt":"2026-12-16T01:32:55Z","observedAt":"2026-12-10T13:51:35.578Z","periodSeconds":604800}]},
          {"authIndex":"ext:antigravity:alice@example.com","provider":"antigravity","windows":[
            {"window":"agy_gemini_weekly","utilization":0.818,"resetsAt":"2026-12-13T02:13:53Z","observedAt":"2026-12-10T13:43:05.233Z","periodSeconds":604800},
            {"window":"agy_gemini_5h","utilization":0.034,"resetsAt":"2026-12-10T17:46:47Z","observedAt":"2026-12-10T13:43:05.233Z","periodSeconds":18000},
            {"window":"agy_argon_weekly","utilization":0.1,"resetsAt":null,"observedAt":"2026-12-10T13:43:05Z","periodSeconds":604800}]}
        ]}
        """#.utf8)
        // The route keeps Google's casing; the quota index is lowercased.
        let route = Data(#"{"account":"Bob@Example.com","reason":"soonest_reset","accounts":[]}"#.utf8)
        let plans = Data(#"""
        {"accounts":[
          {"authIndex":"ext:antigravity:alice@example.com","provider":"antigravity","plan":"ultra"},
          {"authIndex":"ext:antigravity:bob@example.com","provider":"antigravity","plan":"pro"}
        ]}
        """#.utf8)
        let pool = try AntigravityProxyParser.pool(quota: quota, route: route, plans: plans)
        try expect(pool.accounts.map(\.tier) == [.twenty, .one])
        try expect(pool.source == .proxyhub && pool.accounts.map(\.account) == ["alice@example.com", "bob@example.com"])
        try expect(pool.headline?.account == "bob@example.com")
        let alice = try require(pool.accounts.first)
        try expect(alice.groups.map(\.name) == ["Gemini Models", "Argon"])
        try expect(alice.groups[0].windows.map(\.key) == ["gemini-weekly", "gemini-5h"])
        try expect(alice.groups[0].windows.map(\.label) == ["7d", "5h"])
        let now = try require(ISO8601DateFormatter().date(from: "2026-12-10T14:00:00Z"))
        try expect(abs((alice.usedPercent(minutes: 10080, now: now) ?? -1) - 81.8) < 0.0001)
        try expect(alice.groups[0].windows[0].resetsAt == ISO8601DateFormatter().date(from: "2026-12-13T02:13:53Z"))
        try expect(pool.accounts[1].groups.map(\.name) == ["Gemini Models", "Claude and GPT models"])
        try expect(pool.accounts[1].updatedAt > Date(timeIntervalSince1970: 1_796_910_000))
        try expect(pool.updatedAt == pool.accounts.map(\.updatedAt).min())
        // Bob's Gemini 5h window reset after it was read at 50%, so the headline no longer counts it.
        try expect(pool.headline?.usedPercent(minutes: 300, now: now) == 0)
        try expect(pool.headline?.usedPercent(minutes: 300, now: .distantPast) == 50)
        // Without a route the readings stay and the first account leads.
        let unrouted = try AntigravityProxyParser.pool(quota: quota, route: Data("not json".utf8))
        try expect(unrouted.next == nil && unrouted.headline?.account == "alice@example.com")

        let transport = AntigravityTransport(quota: quota, route: route, plans: plans)
        let read = try await AntigravityProxyClient(base: require(URL(string: "http://127.0.0.1:8317")), transport: transport)
            .fetch()
        try expect(read.accounts.count == 2 && read.next == "bob@example.com")
        try expect(read.accounts.map(\.tier) == [.twenty, .one])
        let requests = await transport.requests
        try expect(requests.compactMap(\.url?.path) == [
            "/taproot/api/v1/quota/current", "/taproot/api/v1/accounts", "/taproot/api/v1/antigravity/route",
        ])
        try expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil })
        // Without the plans no account could be weighted, so the read fails instead of emptying the pool.
        let planless = AntigravityTransport(quota: quota, route: route, plans: plans, failing: "accounts")
        do {
            _ = try await AntigravityProxyClient(base: require(URL(string: "http://127.0.0.1:8317")), transport: planless)
                .fetch()
            throw CheckFailure(description: "a failed plan read must not replace the pool")
        } catch is PersonalError {}
        let empty = AntigravityTransport(quota: Data(#"{"accounts":[]}"#.utf8), route: route)
        do {
            _ = try await AntigravityProxyClient(base: require(URL(string: "http://127.0.0.1:8317")), transport: empty).fetch()
            throw CheckFailure(description: "an empty Proxyhub answer must fall back to agy")
        } catch is PersonalError {}
        try expectThrows { try AntigravityProxyClient(base: require(URL(string: "http://example.com:8317"))) }
    }

    func `new models read the loopback feed without credentials`() async throws {
        let data = Data(
            #"""
            {"models":[
              {"provider":"claude","id":"claude-b","name":"Claude B","seenAt":"2026-12-12T03:00:00Z"},
              {"provider":"antigravity","id":"gemini-c","name":"","seenAt":"2026-12-12T04:00:00Z"}
            ]}
            """#.utf8)
        let models = try NewModels.parse(data)
        try expect(models.map(\.id) == ["gemini-c", "claude-b"])
        try expect(models[0].title == "gemini-c" && models[0].providerTitle == "Antigravity")
        try expectThrows { try NewModels.parse(Data("{}".utf8)) }

        let transport = NewModelsTransport(replies: [HTTPReply(status: 200, data: data)])
        let read = try await NewModelsClient(base: require(URL(string: "http://127.0.0.1:8317")), transport: transport)
            .fetch()
        try expect(read == models)
        let requests = await transport.requests
        try expect(requests.compactMap(\.url?.path) == ["/taproot/api/v1/models/new"])
        try expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil })
        try expectThrows { try NewModelsClient(base: require(URL(string: "http://example.com:8317"))) }
    }

    func `new model alerts seed silently and deduplicate across restarts and equal timestamps`() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let old = NewModel(provider: "codex", id: "shared-id", name: "Old", seenAt: now)
        let renamed = NewModel(provider: "codex", id: "shared-id", name: "Updated", seenAt: now)
        let claude = NewModel(provider: "claude", id: "shared-id", name: "Claude", seenAt: now)
        let antigravity = NewModel(provider: "antigravity", id: "other-id", name: "Gemini", seenAt: now)

        var announcements = ModelAnnouncements(baseline: [old])
        try expect(announcements.unread.isEmpty)
        try expect(announcements.observe([renamed, claude, claude, antigravity]) == [claude, antigravity])
        try expect(announcements.unread == [claude, antigravity])

        let stored = try JSONEncoder().encode(announcements)
        var restored = try JSONDecoder().decode(ModelAnnouncements.self, from: stored)
        let afterOneDay = now.addingTimeInterval(86401)
        try expect(restored.observe([]).isEmpty)
        try expect(restored.menuModels([renamed], now: afterOneDay) == [claude, antigravity])
        try expect(restored.observe([old, claude, antigravity]).isEmpty)
        restored.markRead(now: now)
        try expect(restored.unread.isEmpty && restored.menuModels([claude], now: afterOneDay).isEmpty)
        try expect(restored.menuModels([claude], now: now) == [claude])
        try expect(restored.observe([claude, antigravity]).isEmpty)

        let migrated = ModelAnnouncements(baseline: [old, claude], previousSeenThrough: now.addingTimeInterval(-1))
        try expect(migrated.unread == [old, claude])
        try expect(migrated.pendingModels.isEmpty)
    }

    func `pending model notifications survive restart and expire a day after menu reading`() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let models = (1...40).map {
            NewModel(provider: "codex", id: "model-\($0)", name: "", seenAt: now.addingTimeInterval(Double($0)))
        }
        var announcements = ModelAnnouncements(baseline: [])
        try expect(announcements.observe(models).count == 40)
        try expect(announcements.pendingModels.count == 40)

        let queued = models[0]
        let failed = models[1]
        let readAt = now.addingTimeInterval(100)
        let expiry = readAt.addingTimeInterval(86400)
        announcements.finishNotification(queued)
        try expect(announcements.unread.contains(queued) && !announcements.isPending(queued, now: readAt))
        try expect(announcements.isPending(failed, now: expiry))
        let stored = try JSONEncoder().encode(announcements)
        var restored = try JSONDecoder().decode(ModelAnnouncements.self, from: stored)
        try expect(!restored.isPending(queued, now: readAt) && restored.isPending(failed, now: readAt))
        try expect(restored.observe(models).isEmpty && restored.pendingModels.count == 39)
        try expect(restored.menuModels([], now: now).count == 40)

        let rollbackMark = NewModels.seenThrough(restored.unread, previous: nil)
        try expect(rollbackMark == models.last?.seenAt)
        try expect(NewModels.seenThrough([], previous: rollbackMark) == rollbackMark)
        try expect(NewModels.seenThrough([], previous: nil) == .distantPast)
        restored.markRead(now: readAt)
        let afterReading = try JSONEncoder().encode(restored)
        restored = try JSONDecoder().decode(ModelAnnouncements.self, from: afterReading)
        try expect(restored.pendingModels.count == 39 && restored.unread.isEmpty)
        try expect(restored.isPending(failed, now: expiry.addingTimeInterval(-1)))
        try expect(!restored.isPending(failed, now: expiry))
        try expect(restored.menuModels(models, now: expiry, focused: failed) == [failed])
        try expect(restored.discardExpiredNotices(now: expiry) && restored.pendingModels.isEmpty)
        try expect(restored.observe(models).isEmpty)
        var olderState = try require(JSONSerialization.jsonObject(with: stored) as? [String: Any])
        olderState.removeValue(forKey: "notices")
        olderState["pending"] = [failed.identity]
        let decodedOlderState = try JSONDecoder().decode(
            ModelAnnouncements.self, from: JSONSerialization.data(withJSONObject: olderState))
        try expect(decodedOlderState.unread.count == 40 && decodedOlderState.pendingModels == [failed])
    }

    func `new model alerts recover after a failed read and an empty baseline`() async throws {
        let body = Data(
            #"{"models":[{"provider":"codex","id":"gpt-new","name":"GPT New","seenAt":"2026-12-14T21:00:00Z"}]}"#
                .utf8)
        let transport = NewModelsTransport(replies: [
            HTTPReply(status: 200, data: Data(#"{"models":[]}"#.utf8)),
            HTTPReply(status: 503, data: Data()),
            HTTPReply(status: 200, data: Data("{}".utf8)),
            HTTPReply(status: 200, data: body),
            HTTPReply(status: 200, data: body),
        ])
        let client = try NewModelsClient(base: require(URL(string: "http://127.0.0.1:8317")), transport: transport)
        var announcements = ModelAnnouncements(baseline: try await client.fetch())
        do {
            _ = try await client.fetch()
            throw CheckFailure(description: "Expected 503")
        } catch PersonalError.http(503) {}
        do {
            _ = try await client.fetch()
            throw CheckFailure(description: "Expected invalid model feed")
        } catch PersonalError.invalidResponse {}
        try expect(announcements.unread.isEmpty)
        let recovered = try await client.fetch()
        try expect(announcements.observe(recovered).map(\.id) == ["gpt-new"])
        let repeated = try await client.fetch()
        try expect(announcements.observe(repeated).isEmpty && announcements.unread == recovered)
    }

    func `antigravity pool weights each account by its plan like claude and codex`() throws {
        try expect(Tier.antigravity("ultra") == .twenty && Tier.antigravity("Pro") == .one)
        try expect(Tier.antigravity("free") == .free && Tier.antigravity("plus") == nil && Tier.antigravity(nil) == nil)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func account(_ email: String, _ tier: Tier?, weekly: Double, threeP: Double = 0) -> AntigravityQuota {
            AntigravityQuota(updatedAt: now, groups: [
                AntigravityGroup(name: "Gemini Models", windows: [QuotaWindow(
                    key: "gemini-weekly", label: "7d", usedPercent: weekly,
                    resetsAt: now.addingTimeInterval(86400), minutes: 10080)]),
                AntigravityGroup(name: "Claude and GPT models", windows: [QuotaWindow(
                    key: "3p-weekly", label: "7d", usedPercent: threeP,
                    resetsAt: now.addingTimeInterval(3 * 86400), minutes: 10080)]),
            ], account: email, tier: tier)
        }
        // An Ultra (20x) account at 95% and a Pro (1x) account at 0% is 19x of 21x, not the 47.5% average.
        let pool = AntigravityPool(
            accounts: [account("ultra@example.com", .twenty, weekly: 95), account("pro@example.com", .one, weekly: 0)],
            source: .proxyhub)
        let weekly = try require(pool.pool(.week, now: now))
        try expect(weekly.capacity == 21 && abs(weekly.usedCapacity - 19) < 0.0001)
        try expect(abs(weekly.usedPercent - 1900.0 / 21) < 0.0001)
        try expect(weekly.resetsAt == now.addingTimeInterval(86400))
        try expect(pool.pool(.fiveHours, now: now) == nil)
        // The menu bar reads that same weighted pool.
        try expect(abs((Usage.percent(.antigravity, window: .week, snapshot: nil, antigravity: pool) ?? -1)
            - 1900.0 / 21) < 0.0001)
        // The tighter shared group binds each account; an account without a plan stays outside the pool.
        let mixed = AntigravityPool(
            accounts: [account("pro@example.com", .one, weekly: 10, threeP: 60), account("x@example.com", nil, weekly: 99)],
            source: .proxyhub)
        let bound = try require(mixed.pool(.week, now: now))
        try expect(bound.usedPercent == 60 && bound.included == 1 && bound.excluded == 1)
        // The local agy report names no plan; its single account is the pool.
        let local = AntigravityPool(accounts: [account("me@example.com", nil, weekly: 40)], source: .agy)
        try expect(local.pool(.week, now: now)?.usedPercent == 40)
        // Gemini reset since its reading and Claude/GPT sits at 0%: the tie binds on the window still ahead.
        let tied = AntigravityQuota(updatedAt: now, groups: [
            AntigravityGroup(name: "Gemini Models", windows: [QuotaWindow(
                key: "gemini-weekly", label: "7d", usedPercent: 80, resetsAt: now.addingTimeInterval(-60), minutes: 10080)]),
            AntigravityGroup(name: "Claude and GPT models", windows: [QuotaWindow(
                key: "3p-weekly", label: "7d", usedPercent: 0, resetsAt: now.addingTimeInterval(86400), minutes: 10080)]),
        ], account: "pro@example.com", tier: .one)
        try expect(AntigravityPool(accounts: [tied], source: .proxyhub).pool(.week, now: now)?.resetsAt
            == now.addingTimeInterval(86400))
        // The pool is as old as its oldest account.
        let older = AntigravityQuota(updatedAt: now.addingTimeInterval(-3600), groups: tied.groups, tier: .twenty)
        try expect(AntigravityPool(accounts: [tied, older], source: .proxyhub).updatedAt == now.addingTimeInterval(-3600))
    }

    func `antigravity runs agy with private home blocked browser and bounded time`() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("personal-agy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let report = directory.appendingPathComponent("report.json")
        try Self.antigravityReport.write(to: report)
        let seen = directory.appendingPathComponent("seen")
        // The fake agy only answers when the private environment is in place, and records its HOME.
        let script = """
        #!/bin/sh
        [ "$*" = "-p /usage --output-format json" ] || exit 4
        [ -L "$HOME/Library" ] && [ ! -e "$HOME/.gemini" ] || exit 5
        [ "$AGY_CLI_DISABLE_AUTO_UPDATE" = "true" ] || exit 6
        open https://accounts.google.com && exit 7
        "$BROWSER" https://accounts.google.com && exit 8
        printf '%s' "$HOME" > '\(seen.path)'
        cat '\(report.path)'
        """
        let fake = try Self.executable(script, in: directory, named: "agy")
        let quota = try await AntigravityClient(executable: fake, account: { "igor@example.com" }).fetch()
        try expect(quota.groups.count == 3)
        try expect(quota.account == "igor@example.com")
        let home = try String(contentsOf: seen, encoding: .utf8)
        try expect(home != FileManager.default.homeDirectoryForCurrentUser.path)
        try expect(!FileManager.default.fileExists(atPath: home))
        try expect(FileManager.default.fileExists(
            atPath: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library").path))

        let slow = try Self.executable("#!/bin/sh\nexec sleep 30\n", in: directory, named: "slow")
        let started = Date()
        do {
            _ = try await AntigravityClient(executable: slow, timeout: 1).fetch()
            throw CheckFailure(description: "Expected timeout")
        } catch is PersonalError {}
        try expect(Date().timeIntervalSince(started) < 10)
        let failing = try Self.executable("#!/bin/sh\necho '{}'\nexit 1\n", in: directory, named: "failing")
        do {
            _ = try await AntigravityClient(executable: failing).fetch()
            throw CheckFailure(description: "Expected failure")
        } catch is PersonalError {}
    }

    func `settings keep new providers visible and fall back when the chosen one is hidden`() throws {
        let suite = "personal-tests-\(UUID().uuidString)"
        let defaults = try require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // Nothing stored: the menu bar follows the selected tab, as in CodexBar.
        try expect(PersonalSettings.load(from: defaults).barMode == .selectedTab)
        // Stored by an older version: unknown and duplicate entries, Antigravity missing, bad interval.
        defaults.set(["codex", "gemini", "codex"], forKey: "providerOrder")
        defaults.set(["claude"], forKey: "hiddenProviders")
        defaults.set("claude", forKey: "barMode")
        defaults.set("claude", forKey: "lastTab")
        defaults.set(7, forKey: "refreshMinutes")
        var settings = PersonalSettings.load(from: defaults)
        try expect(settings.order == [.codex, .claude, .antigravity])
        try expect(settings.visible == [.codex, .antigravity])
        try expect(settings.refreshMinutes == 5)
        try expect(settings.tab == nil)
        let usage: [MenuProvider: Double] = [.claude: 99, .codex: 40, .antigravity: 60]
        // Hidden fixed provider falls back to the highest visible one.
        try expect(settings.headline { usage[$0] }?.provider == .antigravity)
        settings.hidden = []
        try expect(settings.headline { usage[$0] }?.provider == .claude)

        settings.barMode = .selectedTab
        settings.lastTab = .codex
        try expect(settings.headline { usage[$0] }?.provider == .codex)
        try expect(settings.headline { $0 == .codex ? nil : usage[$0] }.map { $0.provider == .codex
                && $0.usedPercent == nil
        } == true)
        settings.lastTab = nil
        try expect(settings.headline { usage[$0] }?.usedPercent == 99)

        settings.barMode = .highest
        settings.lastTab = .codex
        settings.showIcon = false
        settings.showBars = true
        settings.barPercent = .both
        settings.order = [.antigravity, .codex, .claude]
        settings.save(to: defaults)
        let reloaded = PersonalSettings.load(from: defaults)
        try expect(reloaded == settings)
        try expect(reloaded.headline { usage[$0] }?.provider == .claude)
        try expect(reloaded.headline { _ in nil } == nil)
        try expect(BarMode.choices.allSatisfy { BarMode(stored: $0.stored) == $0 })
        let now = Date()
        try expect(Display.reset(now.addingTimeInterval(125 * 60 + 30), now: now).hasSuffix(" 2h05"))
    }

    func `menu bar drops an exhausted or missing five hour lane and follows it in the percentages`() throws {
        let both = MenuBarContent(fiveHours: 13, week: 94, percent: .both)
        try expect(both.fiveHours == 13 && both.week == 94 && both.text == "13% · 94%")
        try expect(MenuBarContent(fiveHours: 13, week: 94, percent: .week).text == "94%")
        try expect(MenuBarContent(fiveHours: 13, week: 94, percent: .fiveHours).text == "13%")
        // Every account with a 5h window is exhausted: only the weekly meter and percentage remain.
        let exhausted = MenuBarContent(fiveHours: 100, week: 37, percent: .both)
        try expect(exhausted.fiveHours == nil && exhausted.week == 37 && exhausted.text == "37%")
        try expect(MenuBarContent(fiveHours: 100, week: 37, percent: .fiveHours).text == "37%")
        // Weekly-only plans have no 5h pool at all.
        let weekly = MenuBarContent(fiveHours: nil, week: 100, percent: .fiveHours)
        try expect(weekly.fiveHours == nil && weekly.text == "100%")
        try expect(MenuBarContent(fiveHours: 40, week: nil, percent: .week).text == "40%")
        try expect(MenuBarContent(fiveHours: 13, week: 94, percent: .none).text == nil)
        try expect(MenuBarContent(fiveHours: nil, week: nil, percent: .both).text == "—")
        try expect(PersonalSettings(barPercent: .fiveHours).rankingWindow == .fiveHours)
        try expect(PersonalSettings(barPercent: .both).rankingWindow == .week)
    }

    func `every localized key used in the sources has a Portuguese translation`() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let resources = root.appendingPathComponent("Sources/PersonalCore/Resources")
        func table(_ language: String) throws -> [String: String] {
            try require(NSDictionary(contentsOf: resources.appendingPathComponent(
                "\(language).lproj/Localizable.strings")) as? [String: String])
        }
        let english = try table("en"), portuguese = try table("pt-BR")
        let pattern = try NSRegularExpression(pattern: #"L10n\s*\.tr\(\s*"((?:[^"\\]|\\.)*)""#)
        var keys = Set<String>()
        let files = FileManager.default.enumerator(
            at: root.appendingPathComponent("Sources"),
            includingPropertiesForKeys: nil)
        while let file = files?.nextObject() as? URL {
            guard file.pathExtension == "swift" else { continue }
            let text = try String(contentsOf: file, encoding: .utf8)
            for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                keys.insert(String(text[Range(match.range(at: 1), in: text)!]).replacingOccurrences(
                    of: #"\""#,
                    with: "\""))
            }
        }
        try expect(keys.count > 50)
        try expect(keys.allSatisfy { english[$0] == $0 && portuguese[$0].map { !$0.isEmpty } == true })
        try expect(Set(portuguese.keys) == keys && Set(english.keys) == keys)
        // Format specifiers must survive translation, or String(format:) would read the wrong arguments.
        let specifiers = try NSRegularExpression(pattern: #"%(?:\d+\$)?[-0-9.]*(?:l{0,2})[@dfs%]"#)
        func specs(_ value: String) -> [String] {
            specifiers.matches(in: value, range: NSRange(value.startIndex..., in: value))
                .map { String(value[Range($0.range, in: value)!]) }
        }
        try expect(keys.allSatisfy { specs($0) == specs(portuguese[$0] ?? "") })
    }

    func `hidden proxy providers cost no account reads`() async throws {
        let transport = FixtureTransport()
        let client = try ProxyClient(key: "fixture", transport: transport)
        let snapshot = try await client.fetch(providers: [.claude])
        try expect(snapshot.accounts.isEmpty)
        let reads = await transport.requests.count
        try expect(reads == 1)
        let both = try await client.fetch()
        try expect(both.accounts.count == 1)
        let quota = try AntigravityQuota(updatedAt: Date(), groups: AntigravityParser.groups(Self.antigravityReport))
        let local = AntigravityPool(accounts: [quota], source: .agy)
        let fiveHours = Usage.percent(.antigravity, window: .fiveHours, snapshot: both, antigravity: local)
        try expect(abs((fiveHours ?? -1) - 10) < 0.0001)
        try expect(Usage.percent(.codex, window: .week, snapshot: both, antigravity: nil) == 20)
        try expect(Usage.percent(.claude, window: .week, snapshot: both, antigravity: local) == nil)
    }

    func `saved limit resets count only usable grants and credits soonest first`() throws {
        let claude = Data(
            #"""
            {"cedar_ember":{"eligible":true,"grants":[
              {"resets_left":1,"starts_at":"2026-11-09T18:00:00+00:00","ends_at":"2027-03-09T07:59:00+00:00","paused":false},
              {"resets_left":2,"ends_at":null,"paused":false},
              {"resets_left":1,"ends_at":"2026-11-17T07:59:00+00:00","paused":false},
              {"resets_left":1,"ends_at":"2026-12-01T00:00:00+00:00","paused":true},
              {"resets_left":1,"starts_at":"2026-12-01T00:00:00+00:00","paused":false},
              {"resets_left":0,"paused":false},
              {"resets_left":1,"ends_at":"2026-11-01T00:00:00+00:00","paused":false},
              {"resets_left":"1","paused":false}]}}
            """#.utf8)
        let resets = try require(QuotaParser.claudeResetCredits(claude, now: Self.resetNow))
        try expect(resets.count == 4)
        try expect(resets[0] == ISO8601DateFormatter().date(from: "2026-11-17T07:59:00Z"))
        try expect(resets[1] == ISO8601DateFormatter().date(from: "2027-03-09T07:59:00Z"))
        try expect(resets[2] == nil && resets[3] == nil)
        try expect(QuotaParser.claudeResetCredits(Data(#"{"cedar_ember":{"eligible":false,"grants":[]}}"#.utf8)) == [])
        try expect(QuotaParser.claudeResetCredits(Data(#"{"five_hour":{}}"#.utf8)) == nil)

        let codex = Data(
            #"""
            {"available_count":2,"credits":[
              {"status":"available","expires_at":"2026-12-01T22:17:43.978726Z"},
              {"status":"available","expires_at":"2026-11-30T19:28:46.435195Z"},
              {"status":"redeemed","expires_at":"2026-11-30T19:28:46Z"},
              {"status":"available","expires_at":"2026-11-01T00:00:00Z"}]}
            """#.utf8)
        let credits = try require(QuotaParser.codexResetCredits(codex, now: Self.resetNow))
        try expect(credits.count == 2)
        try expect(credits.allSatisfy { $0 != nil })
        try expect(credits[0]! < credits[1]!)
        try expect(QuotaParser.codexResetCredits(Data(#"{"detail":"Unauthorized"}"#.utf8)) == nil)
    }

    private static var resetNow: Date {
        ISO8601DateFormatter().date(from: "2026-11-09T20:00:00Z")!
    }

    private static var antigravityReport: Data {
        Data(#"""
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
          {"name":"Gemini Models","buckets":[
            {"id":"gemini-weekly","window":"weekly","remaining_fraction":1,"reset_time":"2036-11-15T20:53:34Z"},
            {"id":"gemini-5h","window":"5h","remaining_fraction":0.9,"reset_time":"2036-11-09T01:53:34Z"}]},
          {"name":"Claude and GPT models","buckets":[
            {"id":"3p-weekly","window":"weekly","remaining_fraction":0.75},
            {"id":"3p-5h","window":"5h","remaining_fraction":1}]},
          {"name":"Gemini 4 Argon","buckets":[
            {"id":"gemini-argon-wtu-weekly","window":"weekly","remaining_fraction":0.001}]}]}}}
        """#.utf8)
    }

    private static func executable(_ script: String, in directory: URL, named name: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    private static var now: Date {
        Date(timeIntervalSince1970: 1_794_153_600)
    }

    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private static func account(_ id: String, tier: Tier?, used: Double, error: String? = nil) -> AccountQuota {
        AccountQuota(
            id: id,
            provider: .codex,
            label: id,
            tier: tier,
            windows: [QuotaWindow(key: "7d", label: "7d", usedPercent: used)],
            blocked: false,
            error: error)
    }

    private static func prices() throws -> PriceBook {
        try JSONDecoder().decode(
            PriceBook.self,
            from: Data(
                #"""
                {
                  "fetchedAt": "2026-11-08",
                  "models": {
                    "codex:fictional-test": {
                      "input": 2,
                      "output": 10,
                      "cacheRead": 0.1,
                      "cacheWrite": 2.5,
                      "tiers": [
                        {
                          "threshold": 272000,
                          "input": 4,
                          "output": 15,
                          "cacheRead": 0.2,
                          "cacheWrite": 5
                        }
                      ]
                    },
                    "claude:fictional-test": {
                      "input": 3,
                      "output": 15,
                      "cacheRead": 0.3,
                      "cacheWrite": 3.75
                    }
                  }
                }
                """#
                    .utf8))
    }
}

private actor FixtureTransport: HTTPTransport {
    var requests: [URLRequest] = []
    let status: Int
    /// Proxyhub's `/quota/current` and `/accounts` answers; nil answers 404, as a proxy without the taproot API.
    let quota: Data?
    let plans: Data?

    init(status: Int = 200, quota: Data? = nil, plans: Data? = nil) {
        self.status = status
        self.quota = quota
        self.plans = plans
    }

    func response(to request: URLRequest) async throws -> HTTPReply {
        self.requests.append(request)
        try await Task.sleep(for: .milliseconds(10))
        if request.url?.path.hasPrefix("/taproot/api/v1/") == true {
            let answer = request.url?.lastPathComponent == "accounts" ? self.plans : self.quota
            return HTTPReply(status: answer == nil ? 404 : 200, data: answer ?? Data())
        }
        if request.url?.lastPathComponent == "credentials" {
            return HTTPReply(
                status: 200,
                data: Data(#"{"files":[{"auth_index":"synthetic","name":"fixture","type":"codex","disabled":false}]}"#
                    .utf8))
        }
        if let body = request.httpBody,
           String(data: body, encoding: .utf8)?.contains("rate-limit-reset-credits") == true
        {
            let credits = #"{"credits":[{"status":"available","expires_at":"2099-01-01T00:00:00Z"}]}"#
            return try HTTPReply(
                status: 200,
                data: JSONSerialization.data(withJSONObject: ["status_code": self.status, "body": credits]))
        }
        let body = #"""
        {"plan_type":"pro_lite","rate_limit":{
          "primary_window":{"used_percent":20,"limit_window_seconds":604800}
        }}
        """#
        let wrapped: [String: Any] = ["status_code": self.status, "body": body]
        return try HTTPReply(status: 200, data: JSONSerialization.data(withJSONObject: wrapped))
    }
}

private actor NewModelsTransport: HTTPTransport {
    var requests: [URLRequest] = []
    var replies: [HTTPReply]

    init(replies: [HTTPReply]) { self.replies = replies }

    func response(to request: URLRequest) async throws -> HTTPReply {
        self.requests.append(request)
        guard !self.replies.isEmpty else { throw PersonalError.invalidResponse }
        return self.replies.removeFirst()
    }
}

private actor AntigravityTransport: HTTPTransport {
    var requests: [URLRequest] = []
    let quota: Data
    let route: Data
    let plans: Data
    /// Last path component answered with a 503.
    let failing: String?

    init(quota: Data, route: Data, plans: Data = Data(#"{"accounts":[]}"#.utf8), failing: String? = nil) {
        self.quota = quota
        self.route = route
        self.plans = plans
        self.failing = failing
    }

    func response(to request: URLRequest) async throws -> HTTPReply {
        self.requests.append(request)
        if request.url?.lastPathComponent == self.failing { return HTTPReply(status: 503, data: Data()) }
        let data = switch request.url?.lastPathComponent {
        case "route": self.route
        case "accounts": self.plans
        default: self.quota
        }
        return HTTPReply(status: 200, data: data)
    }
}

private struct Fixture {
    let url: URL

    init() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("personal-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.url = directory.appendingPathComponent("usage.sqlite")
        try self
            .execute(
                """
                CREATE TABLE events(day TEXT,provider TEXT,model TEXT,input INTEGER,output INTEGER,
                cache_read INTEGER,cache_write INTEGER,reasoning INTEGER,failed INTEGER)
                """)
    }

    func execute(_ sql: String) throws {
        var database: OpaquePointer?
        guard sqlite3_open(self.url.path, &database) == SQLITE_OK,
              let database else { throw PersonalError.historyUnavailable }
        defer { sqlite3_close(database) }
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw PersonalError.invalidHistory }
    }

    func cleanup() { try? FileManager.default.removeItem(at: self.url.deletingLastPathComponent()) }
}

@main
struct PersonalCoreCheckRunner {
    static func main() async {
        let checks = PersonalCoreTests()
        do {
            try checks.`pool weights paid capacity and explicitly excludes free failed and missing windows`()
            print("PASS pool weights paid capacity and explicitly excludes free failed and missing windows")
            try checks.`codex windows use duration rather than primary secondary ordering`()
            print("PASS codex windows use duration rather than primary secondary ordering")
            try checks.`claude supports structured and legacy quotas without duplicate session windows`()
            print("PASS claude supports structured and legacy quotas without duplicate session windows")
            try checks.`claude fable windows from every account form a weighted fable pool`()
            print("PASS claude fable windows from every account form a weighted fable pool")
            try checks.`tiers preserve Yuri effective Claude max capacity and Codex Pro multiples`()
            print("PASS tiers preserve Yuri effective Claude max capacity and Codex Pro multiples")
            try checks.`cache and reasoning are not billed twice and long context uses whole request rates`()
            print("PASS cache and reasoning are not billed twice and long context uses whole request rates")
            try checks
                .`history keeps range totals unknown prices and failed attempts without writes`()
            print(
                "PASS history keeps range totals unknown prices and failed attempts without writes")
            try checks.`missing and malformed history fail visibly without creating a database`()
            print("PASS missing and malformed history fail visibly without creating a database")
            try await checks
                .`network shares refreshes and keeps upstream token placeholders`()
            print(
                "PASS network shares refreshes and keeps upstream token placeholders")
            try await checks
                .`client preserves partial account errors and rejects credential destinations outside loopback`()
            print("PASS client preserves partial account errors and rejects credential destinations outside loopback")
            try await checks.`proxyhub readings keep an account whose own usage read is rate limited`()
            print("PASS proxyhub readings keep an account whose own usage read is rate limited")
            try checks.`proxyhub windows match the usage reads and drop placeholders and dropped windows`()
            print("PASS proxyhub windows match the usage reads and drop placeholders and dropped windows")
            try await checks.`new models read the loopback feed without credentials`()
            print("PASS new models read the loopback feed without credentials")
            try checks.`new model alerts seed silently and deduplicate across restarts and equal timestamps`()
            print("PASS new model alerts seed silently and deduplicate across restarts and equal timestamps")
            try checks.`pending model notifications survive restart and expire a day after menu reading`()
            print("PASS pending model notifications survive restart and expire a day after menu reading")
            try await checks.`new model alerts recover after a failed read and an empty baseline`()
            print("PASS new model alerts recover after a failed read and an empty baseline")
            try checks.`antigravity converts remaining fractions and keeps model extras out of the headline`()
            print("PASS antigravity converts remaining fractions and keeps model extras out of the headline")
            try checks.`antigravity reads only the email from the agy keychain login`()
            print("PASS antigravity reads only the email from the agy keychain login")
            try await checks.`antigravity reads every account from proxyhub and marks the routed one`()
            print("PASS antigravity reads every account from proxyhub and marks the routed one")
            try checks.`antigravity pool weights each account by its plan like claude and codex`()
            print("PASS antigravity pool weights each account by its plan like claude and codex")
            try await checks.`antigravity runs agy with private home blocked browser and bounded time`()
            print("PASS antigravity runs agy with private home blocked browser and bounded time")
            try checks.`settings keep new providers visible and fall back when the chosen one is hidden`()
            print("PASS settings keep new providers visible and fall back when the chosen one is hidden")
            try checks.`menu bar drops an exhausted or missing five hour lane and follows it in the percentages`()
            print("PASS menu bar drops an exhausted or missing five hour lane and follows it in the percentages")
            try checks.`every localized key used in the sources has a Portuguese translation`()
            print("PASS every localized key used in the sources has a Portuguese translation")
            try await checks.`hidden proxy providers cost no account reads`()
            print("PASS hidden proxy providers cost no account reads")
            try checks.`saved limit resets count only usable grants and credits soonest first`()
            print("PASS saved limit resets count only usable grants and credits soonest first")
            print("25 behavior checks passed")
        } catch {
            print("FAIL: \(error)")
            exit(1)
        }
    }
}

/// Upstream URLs the client asked the proxy's bridge to read, in order.
private func bridgedURLs(_ requests: [URLRequest]) -> [String] {
    requests.compactMap { request in
        request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["url"] as? String
    }
}

private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
}

private func expect(
    _ condition: @autoclosure () throws -> Bool,
    file: StaticString = #filePath,
    line: UInt = #line) throws
{
    guard try condition() else { throw CheckFailure(description: "Assertion failed at \(file):\(line)") }
}

private func require<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) throws -> T {
    guard let value else { throw CheckFailure(description: "Required value missing at \(file):\(line)") }
    return value
}

private func expectThrows(_ action: () throws -> some Any, file: StaticString = #filePath, line: UInt = #line) throws {
    do {
        _ = try action()
    } catch is PersonalError {
        return
    }
    throw CheckFailure(description: "Expected PersonalError at \(file):\(line)")
}
