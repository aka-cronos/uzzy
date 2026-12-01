import Foundation

/// Antigravity adapter: asks the official Antigravity CLI (`agy`) for its
/// `/usage` report and translates each model group's limits into quotas.
///
/// `agy -p "/usage"` runs the command locally: it takes no turn and uses no
/// tokens (`num_turns` and `total_tokens` are 0), and `agy` renews its own
/// session. Uzzy never reads Antigravity's credentials or contacts Google
/// itself.
enum Antigravity: ProviderAdapter, CLIQuery {
    static let provider = Provider.antigravity
    static let host = "antigravity"
    static let stopsQueryWhenPanelCloses = true

    /// The longest `agy` may take to report: its own print timeout, plus
    /// the time to start and exit.
    static let timeout: Duration = .seconds(20)

    static func request(for session: Session) -> URLRequest {
        CLIQueries.request(for: self, session: session)
    }

    static func command(executable: URL, searchPath: [String]) -> Command {
        Command(
            executable: executable,
            arguments: ["-p", "/usage", "--output-format", "json", "--print-timeout", "15s"],
            isComplete: Self.hasCompleteReport,
            stopsOnErrorOutput: Self.hasAuthPrompt,
            timeout: timeout,
            searchPath: searchPath
        )
    }

    /// True once `agy` has printed its JSON report, or an interactive login
    /// prompt on stdout.
    private static func hasCompleteReport(_ output: Data) -> Bool {
        if let report = try? JSONDecoder().decode(Report.self, from: output), report.status != nil {
            return true
        }
        return hasAuthPrompt(output)
    }

    /// True once `agy` prints its interactive OAuth login prompt (which
    /// otherwise blocks for 60 seconds waiting for an authorization code).
    private static func hasAuthPrompt(_ output: Data) -> Bool {
        let text = String(decoding: output, as: UTF8.self).lowercased()
        return text.contains("authentication required") || text.contains("waiting for authentication")
    }

    /// `agy`'s JSON report when it says `SUCCESS` and holds the command's
    /// data; otherwise why it gave none.
    static func answer(to result: CommandResult) -> HTTPResult {
        guard case .finished(let status, let output, let errorOutput) = result else {
            return CLIQueries.answer(toUnfinished: result)
        }
        if hasAuthPrompt(output) || hasAuthPrompt(errorOutput) {
            return .failure(.noSession)
        }
        guard let report = try? JSONDecoder().decode(Report.self, from: output) else {
            // Output that is not a report: a failure if `agy` says so,
            // otherwise a format Uzzy does not know.
            return status == 0 ? .json(output) : CLIQueries.answer(toUnfinished: result)
        }
        guard report.status == "SUCCESS", report.command?.data != nil else {
            let message = [report.error, report.response].compactMap { $0 }.joined(separator: "\n")
            return CLIQueries.failure(in: message + "\n" + String(decoding: errorOutput, as: UTF8.self))
        }
        return .json(output)
    }

    /// One quota per group and window, in the report's group order, each
    /// group's 5-hour limit before its weekly one. Buckets of a window Uzzy
    /// does not know are left out; a report without any known one is not
    /// understood.
    static func quotas(from body: Data, metadata: Data?, readAt moment: Date) -> Result<[QuotaReading], Failure> {
        guard let report = try? JSONDecoder().decode(Report.self, from: body), let usage = report.command?.data else {
            return .failure(.incompatibleResponse)
        }
        var periods: [QuotaPeriod] = []
        var copies: [QuotaPeriod: [Bucket]] = [:]
        for group in usage.groups ?? [] {
            let buckets = group.buckets ?? []
            guard let name = name(of: group, buckets: buckets) else { continue }
            for window in [QuotaPeriod.fiveHours, .weekly] {
                for bucket in buckets where self.window(bucket.window) == window {
                    let period = QuotaPeriod.limit(name, window)
                    if copies[period] == nil { periods.append(period) }
                    copies[period, default: []].append(bucket)
                }
            }
        }
        guard !periods.isEmpty else { return .failure(.incompatibleResponse) }
        return .success(periods.map { period in
            let buckets = copies[period, default: []]
            return QuotaReading(
                period: period,
                usedPercents: buckets.compactMap(\.usedPercent),
                resets: buckets.filter { !$0.isUnused }.compactMap { reset($0.reset_time) },
                readAt: moment,
                startsOnFirstUse: true,
                isUnused: !buckets.isEmpty && buckets.allSatisfy(\.isUnused)
            )
        })
    }

    /// The report names no plan.
    static func plan(of session: Session, response body: Data) -> String? {
        nil
    }

    /// The groups go by a short name, as Antigravity's own quota screen
    /// shows them; any other group by the name the report gives it.
    private static func name(of group: Group, buckets: [Bucket]) -> String? {
        let ids = Set(buckets.compactMap(\.id))
        if !ids.isDisjoint(with: ["gemini-5h", "gemini-weekly"]) { return "Gemini" }
        if !ids.isDisjoint(with: ["3p-5h", "3p-weekly"]) { return "Claude and GPT" }
        let name = group.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? nil : name
    }

    private static func window(_ window: String?) -> QuotaPeriod? {
        switch window {
        case "5h": .fiveHours
        case "weekly": .weekly
        default: nil
        }
    }

    private static func reset(_ text: String?) -> Date? {
        guard let text else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
            ?? (try? Date.ISO8601FormatStyle().parse(text))
    }

    /// `agy -p "/usage" --output-format json`. `response` repeats the
    /// buckets as text, and is read only to tell failures apart.
    private struct Report: Decodable {
        let status: String?
        let response: String?
        let error: String?
        let command: ReportCommand?

        private enum CodingKeys: String, CodingKey {
            case status, response, error, command
        }

        /// Read leniently: a field of another shape is left out.
        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            status = (try? values.decodeIfPresent(String.self, forKey: .status)).flatMap { $0 }
            response = (try? values.decodeIfPresent(String.self, forKey: .response)).flatMap { $0 }
            error = (try? values.decodeIfPresent(String.self, forKey: .error)).flatMap { $0 }
            command = (try? values.decodeIfPresent(ReportCommand.self, forKey: .command)).flatMap { $0 }
        }
    }

    private struct ReportCommand: Decodable {
        let data: Usage?
    }

    private struct Usage: Decodable {
        let groups: [Group]?
    }

    private struct Group: Decodable {
        let name: String?
        let buckets: [Bucket]?
    }

    private struct Bucket: Decodable {
        let id: String?
        let window: String?
        let reset_time: String?
        let remaining_fraction: Double?

        /// A bucket nobody used yet: it is full, and its reset is the Unix
        /// epoch, which is no date it can have.
        var isUnused: Bool {
            remaining_fraction == 1 && Antigravity.reset(reset_time) == Date(timeIntervalSince1970: 0)
        }

        /// The used share, as a percentage to two decimals so a fraction such
        /// as 0.96 reads 4%. Nil when the report leaves the fraction out:
        /// never taken as zero.
        var usedPercent: Double? {
            guard let remaining_fraction else { return nil }
            let used = (1 - remaining_fraction) * 100
            return used.isFinite ? (used * 100).rounded() / 100 : used
        }
    }
}

extension HTTPResult {
    /// `body`, answered with a 200.
    static func json(_ body: Data) -> HTTPResult {
        .response(HTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: body))
    }
}
