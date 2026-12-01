import Foundation

/// Codex adapter: asks the official Codex CLI's app server for the rate
/// limits of its ChatGPT account and translates them into normalized quotas.
///
/// One `codex app-server` run speaks its JSON-RPC protocol on standard input
/// and output: `initialize`, `initialized`, `account/read` and
/// `account/rateLimits/read`, then its input is closed and it exits. It uses
/// no model, and Codex renews its own session. Uzzy never reads `auth.json`
/// or contacts OpenAI itself.
enum Codex: ProviderAdapter, CLIQuery {
    static let provider = Provider.codex
    static let host = "codex"
    static let stopsQueryWhenPanelCloses = true

    /// The longest the app server may take to start and answer.
    static let timeout: Duration = .seconds(15)

    /// The JSON-RPC request ids.
    private enum RequestID {
        static let initialize = 1
        static let account = 2
        static let rateLimits = 3
    }

    static func request(for session: Session) -> URLRequest {
        CLIQueries.request(for: self, session: session)
    }

    static func command(executable: URL, searchPath: [String]) -> Command {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let messages: [[String: Any]] = [
            ["jsonrpc": "2.0", "id": RequestID.initialize, "method": "initialize",
             "params": ["clientInfo": ["name": "uzzy", "title": "Uzzy", "version": version]]],
            ["jsonrpc": "2.0", "method": "initialized", "params": [String: Any]()],
            ["jsonrpc": "2.0", "id": RequestID.account, "method": "account/read", "params": ["refreshToken": false]],
            ["jsonrpc": "2.0", "id": RequestID.rateLimits, "method": "account/rateLimits/read", "params": [String: Any]()],
        ]
        let input = messages.compactMap { try? JSONSerialization.data(withJSONObject: $0) }
            .reduce(into: Data()) { $0.append($1); $0.append(UInt8(ascii: "\n")) }
        return Command(
            executable: executable,
            arguments: ["app-server"],
            input: input,
            isComplete: { output in
                // Wait for both `account/read` and `account/rateLimits/read`
                // so account-type checks never get skipped when id 3 arrives
                // first; a failed `initialize` ends the conversation early.
                let responses = CLIQueries.objects(in: output).filter { $0["method"] == nil }
                if responses.contains(where: { $0["id"] as? Int == RequestID.initialize && $0["error"] != nil }) {
                    return true
                }
                let ids = Set(responses.compactMap { $0["id"] as? Int })
                return ids.contains(RequestID.account) && ids.contains(RequestID.rateLimits)
            },
            timeout: timeout,
            searchPath: searchPath
        )
    }

    /// The `account/rateLimits/read` result of a ChatGPT account; otherwise
    /// why there is none: signed out, an API key or another kind of account
    /// without subscription limits, or the app server's own error.
    static func answer(to result: CommandResult) -> HTTPResult {
        guard case .finished(_, let output, let errorOutput) = result else {
            return CLIQueries.answer(toUnfinished: result)
        }
        let messages = CLIQueries.objects(in: output)
        func response(_ id: Int) -> [String: Any]? {
            messages.first { $0["id"] as? Int == id && $0["method"] == nil }
        }
        if let account = response(RequestID.account)?["result"] as? [String: Any] {
            guard let details = account["account"] as? [String: Any] else { return .failure(.noSession) }
            guard details["type"] as? String == "chatgpt" else { return .failure(.sessionWithoutSubscriptionQuotas) }
        }
        guard let rateLimits = response(RequestID.rateLimits) else {
            if let error = response(RequestID.initialize)?["error"] as? [String: Any] {
                return failure(in: error["message"] as? String ?? "")
            }
            let stderr = String(decoding: errorOutput, as: UTF8.self)
            // CLI help/usage text lists subcommands such as `codex login`;
            // never mistake a usage dump for a signed-out session.
            if stderr.lowercased().contains("usage:") { return .failure(.cliFailed) }
            return failure(in: stderr)
        }
        if let error = rateLimits["error"] as? [String: Any] {
            return failure(in: error["message"] as? String ?? "")
        }
        return rateLimits["result"].map(CLIQueries.success) ?? .failure(.cliFailed)
    }

    private static func failure(in message: String) -> HTTPResult {
        if message.lowercased().contains("chatgpt authentication required") {
            return .failure(.sessionWithoutSubscriptionQuotas)
        }
        return CLIQueries.failure(in: message)
    }

    /// Returns an error when the response does not have the expected format.
    ///
    /// Each window is named by its length, never by its position: the
    /// provider may send the weekly window first. Windows of the same length
    /// and limit name are copies of one quota, wherever they appear in the
    /// response, and the reading decides whether they agree. The limits other
    /// than the main one go by their name, in its order. Credits, spend
    /// control and every identifier are ignored; the plan is read apart.
    static func quotas(from body: Data, metadata: Data?, readAt moment: Date) -> Result<[QuotaReading], Failure> {
        guard let response = try? JSONDecoder().decode(Response.self, from: body) else { return .failure(.incompatibleResponse) }
        let mainID = response.rateLimits?.limitId ?? "codex"
        // A named limit may arrive in several entries, so its windows are
        // gathered by name before they are read.
        var namedWindows: [String: [Window]] = [:]
        // A map has no order: its ids are sorted, so copies are always read
        // in the same order.
        let byID = response.rateLimitsByLimitId ?? [:]
        for id in byID.keys.sorted() where id != mainID {
            guard let limit = byID[id] else { continue }
            namedWindows[limit.limitName ?? id, default: []].append(contentsOf: limit.windows)
        }
        let limits = namedWindows.keys.sorted().flatMap { name in
            readings(of: namedWindows[name, default: []], at: moment) { .limit(name, $0) }
        }
        let quotas = readings(of: response.rateLimits?.windows ?? [], at: moment) { $0 } + limits
        // Nothing says the plan has no quotas, so a response without any
        // window is not understood.
        return quotas.isEmpty ? .failure(.incompatibleResponse) : .success(quotas)
    }

    /// `rateLimitResetCredits.availableCount`, the total the account holds,
    /// with each credit's expiry when the app server lists them all. Read on
    /// its own, so a bad value hides the count and never the quotas.
    static func bankedResets(from body: Data, readAt moment: Date) -> BankedResets? {
        guard let credits = (try? JSONDecoder().decode(ResetCredits.self, from: body)), let count = credits.availableCount, count > 0
        else { return nil }
        if let listed = credits.expiries, listed.count == count {
            return BankedResets(grants: listed.map { .init(count: 1, expiresAt: $0) })
        }
        return BankedResets(grants: [.init(count: count, expiresAt: nil)])
    }

    /// `rateLimits.planType`, by ChatGPT's name. Read on its own, like the
    /// banked resets, so a bad value hides the plan and never the quotas.
    static func plan(of session: Session, response body: Data) -> String? {
        (try? JSONDecoder().decode(Plan.self, from: body))?.rateLimits?.planType.flatMap { planNames[$0] }
    }

    /// Every `planType` Uzzy knows. Any other value shows no plan.
    private static let planNames = [
        "free": "Free", "go": "Go", "plus": "Plus", "pro": "Pro",
        "team": "Team", "business": "Business", "enterprise": "Enterprise", "edu": "Edu",
    ]

    /// One reading per window length, the shortest first.
    private static func readings(
        of windows: [Window],
        at moment: Date,
        named name: (QuotaPeriod) -> QuotaPeriod
    ) -> [QuotaReading] {
        let byLength = Dictionary(grouping: windows, by: \.seconds)
        return byLength.keys.sorted().map { length in
            let copies = byLength[length, default: []]
            return QuotaReading(
                period: name(period(lasting: length)),
                usedPercents: copies.compactMap(\.usedPercent),
                resets: copies.compactMap(\.resetsAt).map { Date(timeIntervalSince1970: $0) },
                readAt: moment,
                startsOnFirstUse: true
            )
        }
    }

    private static func period(lasting seconds: Int) -> QuotaPeriod {
        switch seconds {
        case 18_000: .fiveHours
        case 604_800: .weekly
        default: .lasting(seconds: seconds)
        }
    }

    /// Only an integer count is kept: fractional, overflowing or non-numeric
    /// values, and a `rateLimitResetCredits` that is not an object, give
    /// none. The expiries count only when every listed credit is available
    /// and has a valid one.
    private struct ResetCredits: Decodable {
        let availableCount: Int?
        let expiries: [Date]?

        private enum CodingKeys: String, CodingKey {
            case rateLimitResetCredits
        }

        private enum CreditKeys: String, CodingKey {
            case availableCount, credits
        }

        private struct Credit: Decodable {
            let status: String
            let expiresAt: Int64?
        }

        init(from decoder: any Decoder) throws {
            let credits = try? decoder.container(keyedBy: CodingKeys.self)
                .nestedContainer(keyedBy: CreditKeys.self, forKey: .rateLimitResetCredits)
            availableCount = try? credits?.decodeIfPresent(Int.self, forKey: .availableCount)
            let listed = (try? credits?.decodeIfPresent([Credit].self, forKey: .credits)) ?? nil
            if let listed, listed.allSatisfy({ $0.status == "available" && $0.expiresAt != nil }) {
                expiries = listed.compactMap { $0.expiresAt.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
            } else {
                expiries = nil
            }
        }
    }

    private struct Plan: Decodable {
        let rateLimits: Snapshot?

        struct Snapshot: Decodable {
            let planType: String?
        }
    }

    private struct Response: Decodable {
        let rateLimits: Snapshot?
        let rateLimitsByLimitId: [String: Snapshot]?
    }

    /// A limit's windows. Besides the main one the provider may send others,
    /// e.g. for a single model.
    private struct Snapshot: Decodable {
        let limitId: String?
        let limitName: String?
        let primary: Window?
        let secondary: Window?

        var windows: [Window] {
            [primary, secondary].compactMap { $0 }
        }
    }

    private struct Window: Decodable {
        let usedPercent: Double?
        let seconds: Int
        let resetsAt: Double?

        private enum CodingKeys: String, CodingKey {
            case usedPercent, windowDurationMins, resetsAt
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            usedPercent = try values.decodeIfPresent(Double.self, forKey: .usedPercent)
            let minutes = try values.decode(Int.self, forKey: .windowDurationMins)
            let (seconds, overflow) = minutes.multipliedReportingOverflow(by: 60)
            guard !overflow else {
                throw DecodingError.dataCorruptedError(forKey: .windowDurationMins, in: values, debugDescription: "Too long")
            }
            self.seconds = seconds
            // A bad reset must not discard a valid percentage. Keep an
            // invalid value so another copy cannot supply a trusted reset.
            do {
                resetsAt = try values.decodeIfPresent(Double.self, forKey: .resetsAt)
            } catch {
                resetsAt = .nan
            }
        }
    }
}
