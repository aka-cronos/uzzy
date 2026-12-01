import Foundation

/// How Uzzy asks a provider's official CLI for the usage limits: one short
/// run that uses no model, so it costs no tokens, while the CLI keeps its
/// own session and renews it. Uzzy never reads the CLI's credentials.
///
/// The query goes through the same refresh as a provider's web query: its
/// request is `uzzy-cli://<host>/<executable path>`, and `CLITransport`
/// answers it with the CLI's usage JSON as a 200, or with why there is none.
protocol CLIQuery {
    /// The host of the query's request, which names the CLI.
    static var host: String { get }
    /// The command that asks `executable` for the usage limits.
    static func command(executable: URL, searchPath: [String]) -> Command
    /// The query's answer: the usage JSON as a 200, or why there is none.
    static func answer(to result: CommandResult) -> HTTPResult
}

enum CLIQueries {
    static let scheme = "uzzy-cli"

    /// The CLI a request's `host` names; `nil` for any other.
    static func cli(named host: String?) -> (any CLIQuery.Type)? {
        switch host {
        case .some(Antigravity.host): return Antigravity.self
        case .some(Codex.host): return Codex.self
        case .some(Claude.host): return Claude.self
        default: return nil
        }
    }

    /// The request of a query to `cli`, run by the executable a session
    /// found. Without one, e.g. in the tests, it names only the CLI.
    static func request(for cli: any CLIQuery.Type, session: Session) -> URLRequest {
        var components = URLComponents()
        components.scheme = scheme
        components.host = cli.host
        components.path = session.endpoint?.path(percentEncoded: false) ?? "/"
        return URLRequest(url: components.url ?? URL(string: "\(scheme)://\(cli.host)/")!)
    }

    /// Why a CLI that failed gave no usage, from what it printed: offline,
    /// timed out, signed out, or a failure Uzzy cannot tell apart. Network
    /// and timeout phrases are checked first so a transport error that names
    /// a login host or mentions authentication still retries.
    static func failure(in text: String) -> HTTPResult {
        let text = text.lowercased()
        let offline = [
            "offline", "network", "internet", "could not resolve", "enotfound", "econnrefused", "econnreset",
            "econnaborted", "ehostunreach", "eai_again", "socket hang up", "connection refused",
            "failed to connect", "unreachable", "dns", "tls", "ssl", "certificate",
        ]
        if offline.contains(where: text.contains) { return .networkError }
        if ["timed out", "timeout", "etimedout", "deadline exceeded"].contains(where: text.contains) { return .timeout }
        let signedOut = [
            "not logged in", "not signed in", "log in", "login", "sign in", "signed out", "logged out",
            "unauthenticated", "not authenticated", "authentication", "unauthorized", "401",
        ]
        if signedOut.contains(where: text.contains) { return .failure(.noSession) }
        return .failure(.cliFailed)
    }

    /// What every CLI's run that gave no output Uzzy reads means.
    static func answer(toUnfinished result: CommandResult) -> HTTPResult {
        switch result {
        case .finished(_, let output, let errorOutput):
            failure(in: String(decoding: errorOutput + output, as: UTF8.self))
        case .launchFailed: .failure(.cliFailed)
        case .timedOut: .timeout
        case .outputTooLarge: .responseTooLarge
        // The query that ran it was cancelled, so its answer is discarded.
        case .cancelled: .networkError
        }
    }

    /// One JSON object per line, as the CLIs that hold a conversation on
    /// standard input and output print them. Lines that are not JSON
    /// objects, e.g. logs, are left out.
    static func objects(in output: Data) -> [[String: Any]] {
        output.split(separator: UInt8(ascii: "\n")).compactMap { line in
            (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any]
        }
    }

    /// `object` as JSON, answered with a 200.
    static func success(_ object: Any) -> HTTPResult {
        guard JSONSerialization.isValidJSONObject(object),
              let body = try? JSONSerialization.data(withJSONObject: object)
        else { return .failure(.cliFailed) }
        return .response(HTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: body))
    }
}

/// The session of a provider read through its official CLI: only where the
/// CLI is installed. The CLI keeps the account and its credentials, and Uzzy
/// never reads them.
public struct CLISessionReader: SessionReader {
    /// Every reading of a CLI belongs to the account it is signed in to,
    /// which Uzzy never reads, so they all share this identity.
    public static let accountID = "cli"

    private let executableName: String
    private let locator: any ExecutableLocating

    public init(executableName: String, locator: any ExecutableLocating) {
        self.executableName = executableName
        self.locator = locator
    }

    public func read() async -> SessionReading {
        guard let executable = await locator.locate(executableName) else { return .cliNotFound }
        return .session(Session(accessToken: "", accountID: Self.accountID, endpoint: executable))
    }
}

/// Answers the queries of the providers read through their official CLIs by
/// running them, one run per query.
public struct CLITransport: HTTPTransport {
    private let runner: any CommandRunning
    private let locator: any ExecutableLocating

    public init(runner: any CommandRunning = ProcessRunner(), locator: any ExecutableLocating) {
        self.runner = runner
        self.locator = locator
    }

    public func send(_ request: URLRequest) async -> HTTPResult {
        guard let url = request.url, url.scheme == CLIQueries.scheme,
              let cli = CLIQueries.cli(named: url.host)
        else { return .failure(.cliFailed) }
        let path = url.path(percentEncoded: false)
        // The CLI may have been removed since its session was read.
        guard path != "/", FileManager.default.isExecutableFile(atPath: path) else { return .failure(.cliNotFound) }
        let executable = URL(filePath: path)
        let directory = executable.deletingLastPathComponent().path(percentEncoded: false)
        // `PATH` entries go without a trailing slash, as shells write them.
        let searchPath = [directory.count > 1 && directory.hasSuffix("/") ? String(directory.dropLast()) : directory]
            + (await locator.searchPath())
        return cli.answer(to: await runner.run(cli.command(executable: executable, searchPath: searchPath)))
    }
}

/// Sends each query where it goes: to a provider's CLI, or over the web.
public struct ProviderTransport: HTTPTransport {
    private let web: any HTTPTransport
    private let cli: any HTTPTransport

    public init(web: any HTTPTransport, cli: any HTTPTransport) {
        self.web = web
        self.cli = cli
    }

    public func send(_ request: URLRequest) async -> HTTPResult {
        request.url?.scheme == CLIQueries.scheme ? await cli.send(request) : await web.send(request)
    }
}
