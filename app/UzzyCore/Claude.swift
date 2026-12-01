import Foundation

/// Claude adapter: asks the official Claude Code CLI for its usage report
/// and translates it into normalized quotas.
///
/// One `claude -p` run speaks Claude Code's control protocol on standard
/// input and output: an `initialize` request, which names the account's
/// kind, and a `get_usage` request, which returns the plan and the rate
/// limits. Then its input is closed and it exits. It starts no
/// conversation, keeps no session and uses no tokens, and Claude Code renews
/// its own sign-in. Uzzy never reads Claude Code's credentials or contacts
/// Anthropic itself.
enum Claude: ProviderAdapter, CLIQuery {
    static let provider = Provider.claude
    static let host = "claude"
    static let stopsQueryWhenPanelCloses = true

    /// The longest Claude Code may take to start and answer.
    static let timeout: Duration = .seconds(15)

    private static let initializeID = "uzzy-initialize"
    private static let usageID = "uzzy-usage"

    static func request(for session: Session) -> URLRequest {
        CLIQueries.request(for: self, session: session)
    }

    static func command(executable: URL, searchPath: [String]) -> Command {
        let requests = [(initializeID, "initialize"), (usageID, "get_usage")].map { id, subtype in
            ["type": "control_request", "request_id": id, "request": ["subtype": subtype]] as [String: Any]
        }
        let input = requests.compactMap { try? JSONSerialization.data(withJSONObject: $0) }
            .reduce(into: Data()) { $0.append($1); $0.append(UInt8(ascii: "\n")) }
        return Command(
            executable: executable,
            arguments: [
                "-p", "--input-format", "stream-json", "--output-format", "stream-json",
                "--verbose", "--no-session-persistence",
            ],
            input: input,
            isComplete: { output in
                let responses = controlResponses(in: CLIQueries.objects(in: output))
                return responses[usageID] != nil || responses[initializeID]?["subtype"] as? String == "error"
            },
            timeout: timeout,
            searchPath: searchPath
        )
    }

    /// `get_usage`'s `rate_limits`, with its `subscription_type`; otherwise
    /// why there are none: signed out, an API key or a cloud provider
    /// without subscription limits, or Claude Code's own error.
    static func answer(to result: CommandResult) -> HTTPResult {
        guard case .finished(_, let output, let errorOutput) = result else {
            return CLIQueries.answer(toUnfinished: result)
        }
        let messages = CLIQueries.objects(in: output)
        let responses = controlResponses(in: messages)
        if let initialize = responses[initializeID] {
            if initialize["subtype"] as? String == "error" {
                return CLIQueries.failure(in: initialize["error"] as? String ?? "")
            }
            let account = (initialize["response"] as? [String: Any])?["account"] as? [String: Any]
            if let apiProvider = account?["apiProvider"] as? String, apiProvider != "firstParty" {
                return .failure(.sessionWithoutSubscriptionQuotas)
            }
        }
        guard let usage = responses[usageID] else {
            // Only what Claude Code reports as a failure is read: the rest
            // of its output, e.g. its command list, says nothing about it.
            let results = messages.filter { $0["type"] as? String == "result" }.compactMap { $0["result"] as? String }
            return CLIQueries.failure(in: (results + [String(decoding: errorOutput, as: UTF8.self)]).joined(separator: "\n"))
        }
        if usage["subtype"] as? String == "error" {
            return CLIQueries.failure(in: usage["error"] as? String ?? "")
        }
        guard let report = usage["response"] as? [String: Any] else { return .failure(.cliFailed) }
        if report["rate_limits_available"] as? Bool == false {
            return .failure(.sessionWithoutSubscriptionQuotas)
        }
        guard var limits = report["rate_limits"] as? [String: Any] else { return CLIQueries.success(report) }
        limits["subscription_type"] = report["subscription_type"]
        return CLIQueries.success(limits)
    }

    /// The `response` of each `control_response`, by its `request_id`.
    private static func controlResponses(in messages: [[String: Any]]) -> [String: [String: Any]] {
        var responses: [String: [String: Any]] = [:]
        for message in messages where message["type"] as? String == "control_response" {
            guard let response = message["response"] as? [String: Any], let id = response["request_id"] as? String,
                  responses[id] == nil
            else { continue }
            responses[id] = response
        }
        return responses
    }

    /// Returns an error when the response does not have the expected format.
    ///
    /// `limits[]` repeats the windows (`session`, `weekly_all`) and carries the
    /// per-model limits (`weekly_scoped`), so a quota can arrive more than once.
    /// Every copy goes into the reading, which decides whether they agree.
    /// `extra_usage` adds the usage credits spent after them; nothing else in
    /// the response about spend or amounts is read.
    static func quotas(from body: Data, metadata: Data?, readAt moment: Date) -> Result<[QuotaReading], Failure> {
        guard let response = try? JSONDecoder().decode(Response.self, from: body) else { return .failure(.incompatibleResponse) }
        let hasSupportedLimit = (response.limits ?? []).contains {
            ["session", "weekly_all"].contains($0.kind ?? "")
                || ($0.kind == "weekly_scoped" && $0.scope?.model?.display_name != nil)
        }
        guard response.hasQuotaWindowKeys || hasSupportedLimit
        else { return .failure(.incompatibleResponse) }
        let limits = response.limits ?? []
        // One pass groups the entries, so reading each quota does not scan
        // `limits[]` again.
        var entries: [Limit.Key: [Window]] = [:]
        for limit in limits {
            entries[limit.key, default: []].append(limit.window)
        }
        func copies(_ window: Window?, kind: String, model: String? = nil) -> [Window] {
            [window].compactMap { $0 } + entries[Limit.Key(kind: kind, model: model), default: []]
        }

        // A missing window is still a quota: it shows as unavailable.
        let base = [
            reading(.fiveHours, copies(response.five_hour, kind: "session"), at: moment),
            reading(.weekly, copies(response.seven_day, kind: "weekly_all"), at: moment),
        ]
        // Per-model limits only count when sent explicitly and with data.
        let legacy = ["Sonnet": response.seven_day_sonnet, "Opus": response.seven_day_opus]
        let models = ["Sonnet", "Opus"] + limits.compactMap { $0.kind == "weekly_scoped" ? $0.scope?.model?.display_name : nil }
        let perModel = models.uniqued().compactMap { model in
            let windows = copies(legacy[model] ?? nil, kind: "weekly_scoped", model: model)
            return windows.contains { $0.utilization != nil } ? reading(.limit(model, .weekly), windows, at: moment) : nil
        }
        var quotas = base + perModel
        if let extraUsage = response.extra_usage, let spent = extraUsage.spent {
            quotas.append(QuotaReading(usageCreditsSpent: spent, limit: extraUsage.limit, readAt: moment))
        }
        return .success(quotas)
    }

    /// `subscription_type` of the usage report, by Claude's name. Read on its
    /// own, so a bad value hides the plan and never the quotas.
    static func plan(of session: Session, response body: Data) -> String? {
        (try? JSONDecoder().decode(Plan.self, from: body))?.subscription_type.flatMap { planNames[$0] }
    }

    private struct Plan: Decodable {
        let subscription_type: String?
    }

    /// Every `subscriptionType` Uzzy knows. Any other value shows no plan.
    private static let planNames = ["pro": "Pro", "max": "Max", "team": "Team", "enterprise": "Enterprise"]

    private static func reading(_ period: QuotaPeriod, _ windows: [Window], at moment: Date) -> QuotaReading {
        QuotaReading(
            period: period,
            usedPercents: windows.compactMap(\.utilization),
            resets: windows.compactMap { reset($0.resets_at) },
            readAt: moment,
            startsOnFirstUse: true
        )
    }

    private static func reset(_ text: String?) -> Date? {
        guard let text else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
            ?? (try? Date.ISO8601FormatStyle().parse(text))
    }

    private struct Response: Decodable {
        let five_hour: Window?
        let seven_day: Window?
        let seven_day_sonnet: Window?
        let seven_day_opus: Window?
        let limits: [Limit]?
        let extra_usage: ExtraUsage?
        let hasQuotaWindowKeys: Bool

        private enum CodingKeys: String, CodingKey {
            case five_hour, seven_day, seven_day_sonnet, seven_day_opus, limits, extra_usage
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            hasQuotaWindowKeys = [.five_hour, .seven_day, .seven_day_sonnet, .seven_day_opus].contains { values.contains($0) }
            five_hour = try values.decodeIfPresent(Window.self, forKey: .five_hour)
            seven_day = try values.decodeIfPresent(Window.self, forKey: .seven_day)
            seven_day_sonnet = try values.decodeIfPresent(Window.self, forKey: .seven_day_sonnet)
            seven_day_opus = try values.decodeIfPresent(Window.self, forKey: .seven_day_opus)
            limits = try values.decodeIfPresent([Limit].self, forKey: .limits)
            extra_usage = try values.decodeIfPresent(ExtraUsage.self, forKey: .extra_usage)
        }
    }

    /// `extra_usage`, the usage-credit meter. It is read leniently: no value
    /// in it can make the response incompatible. `utilization` is never read.
    private struct ExtraUsage: Decodable {
        /// The usage credits spent this month. Nil unless usage credits are
        /// enabled and every amount sent, and its currency, is valid.
        let spent: Money?
        /// The monthly spend limit, above zero; nil when there is none.
        let limit: Money?

        private enum CodingKeys: String, CodingKey {
            case is_enabled, monthly_limit, used_credits, currency
        }

        init(from decoder: any Decoder) {
            (spent, limit) = Self.amounts(decoder) ?? (nil, nil)
        }

        /// Both amounts are minor units of `currency`, e.g. cents. A
        /// limit that is sent but malformed is not taken as no limit, and a
        /// zero limit shows no row.
        private static func amounts(_ decoder: any Decoder) -> (Money, Money?)? {
            guard let values = try? decoder.container(keyedBy: CodingKeys.self),
                  (try? values.decodeIfPresent(Bool.self, forKey: .is_enabled)) == true,
                  let currency = try? values.decodeIfPresent(String.self, forKey: .currency),
                  let used = try? values.decodeIfPresent(Decimal.self, forKey: .used_credits),
                  let spent = Money(minorUnits: used, currency: currency)
            else { return nil }
            let limitUnits: Decimal?
            do {
                limitUnits = try values.decodeIfPresent(Decimal.self, forKey: .monthly_limit)
            } catch {
                return nil
            }
            guard let limitUnits else { return (spent, nil) }
            guard limitUnits > 0, let limit = Money(minorUnits: limitUnits, currency: currency) else { return nil }
            return (spent, limit)
        }
    }

    private struct Window: Decodable {
        let utilization: Double?
        let resets_at: String?
    }

    /// An entry of `limits[]`. Its `percent` is 0–100, like `utilization`.
    private struct Limit: Decodable {
        let kind: String?
        let percent: Double?
        let resets_at: String?
        let scope: Scope?

        var window: Window { Window(utilization: percent, resets_at: resets_at) }
        var key: Key { Key(kind: kind, model: scope?.model?.display_name) }

        /// The quota an entry is a copy of: its kind and, if scoped, its model.
        struct Key: Hashable {
            let kind: String?
            let model: String?
        }

        struct Scope: Decodable {
            let model: Model?
        }

        struct Model: Decodable {
            let display_name: String?
        }
    }
}
