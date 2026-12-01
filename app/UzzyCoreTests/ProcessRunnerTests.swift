import Foundation
import Testing
@testable import UzzyCore

/// The runner behind every CLI query: bounded in time and output, in a
/// neutral working directory, and it never leaves a process behind.
@Suite(.timeLimit(.minutes(1)))
struct ProcessRunnerTests {
    let shell = URL(filePath: "/bin/sh")

    func sh(_ script: String, input: String = "", isComplete: (@Sendable (Data) -> Bool)? = nil, timeout: Duration = .seconds(10), searchPath: [String] = []) -> Command {
        Command(executable: shell, arguments: ["-c", script], input: Data(input.utf8), isComplete: isComplete, timeout: timeout, searchPath: searchPath)
    }

    func isRunning(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0
    }

    @Test func aCommandGivesItsOutputErrorOutputAndStatus() async {
        let result = await ProcessRunner().run(sh("echo out; echo err >&2; exit 3"))

        #expect(result == .finished(status: 3, output: Data("out\n".utf8), errorOutput: Data("err\n".utf8)))
    }

    @Test func aMissingExecutableFailsToLaunch() async {
        let command = Command(executable: URL(filePath: "/nonexistent/agy"), arguments: [], timeout: .seconds(5))

        #expect(await ProcessRunner().run(command) == .launchFailed)
    }

    @Test func itRunsInTheNeutralWorkingDirectory() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = await ProcessRunner(workingDirectory: directory).run(sh("pwd -P"))

        guard case .finished(0, let output, _) = result else {
            Issue.record("Not finished: \(result)")
            return
        }
        let printed = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .newlines)
        // `pwd` prints the directory without the trailing slash a URL keeps.
        let expected = directory.resolvingSymlinksInPath().path(percentEncoded: false)
        #expect(URL(filePath: printed).resolvingSymlinksInPath().path(percentEncoded: false) + "/" == expected)
    }

    @Test func theSearchPathComesFirstOnPATH() async {
        let runner = ProcessRunner(environment: ["PATH": "/usr/bin:/bin"])

        let result = await runner.run(sh(#"printf %s "$PATH""#, searchPath: ["/opt/sample/bin", "/usr/bin"]))

        #expect(result == .finished(status: 0, output: Data("/opt/sample/bin:/usr/bin:/bin".utf8), errorOutput: Data()))
    }

    /// A command that reads requests until its input ends exits once its
    /// complete answer arrived.
    @Test func completeOutputClosesTheInputSoTheCommandExits() async {
        let command = sh(
            #"read line; echo "got $line"; cat > /dev/null; echo done"#,
            input: "hello\n",
            isComplete: { String(decoding: $0, as: UTF8.self).contains("got hello") }
        )

        let result = await ProcessRunner().run(command)

        #expect(result == .finished(status: 0, output: Data("got hello\ndone\n".utf8), errorOutput: Data()))
    }

    /// Without a completeness check the input is closed right after it is
    /// written.
    @Test func withoutACheckTheInputIsClosedAtOnce() async {
        let result = await ProcessRunner().run(sh("cat", input: "request\n"))

        #expect(result == .finished(status: 0, output: Data("request\n".utf8), errorOutput: Data()))
    }

    @Test func emptyInputClosesAtOnceEvenWithACompletenessCheck() async {
        let command = sh(
            #"cat > /dev/null; echo '{"status":"SUCCESS"}'"#,
            isComplete: { String(decoding: $0, as: UTF8.self).contains("SUCCESS") },
            timeout: .seconds(5)
        )

        let result = await ProcessRunner().run(command)

        #expect(result == .finished(status: 0, output: Data("{\"status\":\"SUCCESS\"}\n".utf8), errorOutput: Data()))
    }

    @Test func stopsOnErrorOutputEndsABlockingCommandEarly() async {
        let command = Command(
            executable: shell,
            arguments: ["-c", #"echo "Authentication required" >&2; sleep 30"#],
            stopsOnErrorOutput: { String(decoding: $0, as: UTF8.self).contains("Authentication required") },
            timeout: .seconds(10)
        )

        let result = await ProcessRunner().run(command)

        guard case .finished(_, _, let errorOutput) = result else {
            Issue.record("Expected finished with error output, got \(result)")
            return
        }
        #expect(String(decoding: errorOutput, as: UTF8.self).contains("Authentication required"))
    }

    @Test func aCommandThatTakesTooLongIsStopped() async {
        let start = ContinuousClock.now
        let result = await ProcessRunner().run(sh("sleep 30", timeout: .milliseconds(300)))

        #expect(result == .timedOut)
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test func aTimeoutKeepsCompleteOutputOfALingeringCommand() async {
        let command = sh(
            #"echo '{"status":"SUCCESS"}'; sleep 30"#,
            isComplete: { String(decoding: $0, as: UTF8.self).contains("SUCCESS") },
            timeout: .milliseconds(500)
        )

        let result = await ProcessRunner().run(command)

        guard case .finished(_, let output, _) = result else {
            Issue.record("Expected finished with output, got \(result)")
            return
        }
        #expect(String(decoding: output, as: UTF8.self).contains("SUCCESS"))
    }

    @Test func tooMuchOutputIsDroppedAndTheCommandStopped() async {
        let result = await ProcessRunner().run(sh("yes"))

        #expect(result == .outputTooLarge)
    }

    @Test func cancellingTheTaskStopsTheCommand() async {
        let task = Task { await ProcessRunner().run(sh("sleep 30")) }
        try? await Task.sleep(for: .milliseconds(300))
        task.cancel()

        #expect(await task.value == .cancelled)
    }

    /// The id of the process a script started in the background, which
    /// it wrote to `file`.
    func childID(in file: URL) -> pid_t? {
        (try? String(contentsOf: file, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    /// A process the command started is stopped with it when it times out:
    /// nothing outlives the run.
    @Test func aProcessTheCommandStartedIsStoppedWhenItTimesOut() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }

        let result = await ProcessRunner().run(sh(#"sleep 30 & echo $! > "\#(file.path(percentEncoded: false))"; wait"#, timeout: .milliseconds(500)))

        #expect(result == .timedOut)
        let pid = try #require(childID(in: file))
        try await Task.sleep(for: ProcessRunner.terminationGrace + .milliseconds(500))
        #expect(!isRunning(pid))
    }

    /// A command that exits leaves nothing it started running either.
    @Test func aProcessTheCommandLeftBehindIsStoppedWhenItExits() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }

        let result = await ProcessRunner().run(sh(#"sleep 30 > /dev/null 2>&1 & echo $! > "\#(file.path(percentEncoded: false))"; echo ok"#))

        #expect(result == .finished(status: 0, output: Data("ok\n".utf8), errorOutput: Data()))
        let pid = try #require(childID(in: file))
        try await Task.sleep(for: ProcessRunner.terminationGrace + .milliseconds(500))
        #expect(!isRunning(pid))
    }
}

/// Where the CLIs are looked for when the app is opened from the Finder,
/// with launchd's short `PATH`.
struct ExecutableLocatorTests {
    actor CountingRunner: CommandRunning {
        private(set) var runs = 0
        let output: String

        init(output: String) {
            self.output = output
        }

        func run(_ command: Command) async -> CommandResult {
            runs += 1
            return .finished(status: 0, output: Data(output.utf8), errorOutput: Data())
        }
    }

    func makeHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    func install(_ name: String, in directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appending(path: name)
        try Data("#!/bin/sh\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path(percentEncoded: false))
        return file
    }

    /// A name no CLI installed on the Mac running the tests has.
    let name = "uzzy-sample-\(UUID().uuidString)"

    @Test func aCLIInLocalBinIsFoundWithoutTheShell() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let cli = try install(name, in: home.appending(path: ".local/bin", directoryHint: .isDirectory))
        let runner = CountingRunner(output: "")
        let locator = ExecutableLocator(environment: ["PATH": "/usr/bin:/bin"], home: home, runner: runner)

        #expect(await locator.locate(name)?.resolvingSymlinksInPath() == cli.resolvingSymlinksInPath())
        #expect(await runner.runs == 0)
    }

    @Test func versionManagerShimsAreSearched() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let mise = try install("\(name)-mise", in: home.appending(path: ".local/share/mise/shims", directoryHint: .isDirectory))
        let asdf = try install("\(name)-asdf", in: home.appending(path: ".asdf/shims", directoryHint: .isDirectory))
        let nvm = try install("\(name)-nvm", in: home.appending(path: ".nvm/versions/node/v22.1.0/bin", directoryHint: .isDirectory))
        let locator = ExecutableLocator(environment: ["PATH": "/usr/bin:/bin"], home: home, runner: CountingRunner(output: ""))

        for cli in [mise, asdf, nvm] {
            #expect(await locator.locate(cli.lastPathComponent)?.resolvingSymlinksInPath() == cli.resolvingSymlinksInPath())
        }
    }

    /// Only then is the login shell asked for its `PATH`, once per launch.
    @Test func otherwiseTheLoginShellsPATHIsSearchedOnce() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let tools = home.appending(path: "tools/bin", directoryHint: .isDirectory)
        let cli = try install(name, in: tools)
        let printed = "Welcome!\n__UZZY_PATH__/usr/bin:\(tools.path(percentEncoded: false))__UZZY_PATH__\n"
        let runner = CountingRunner(output: printed)
        let locator = ExecutableLocator(environment: ["PATH": "/usr/bin:/bin", "SHELL": "/bin/zsh"], home: home, runner: runner)

        #expect(await locator.locate(name)?.resolvingSymlinksInPath() == cli.resolvingSymlinksInPath())
        #expect(await locator.locate("\(name)-missing") == nil)
        #expect(await runner.runs == 1)
        #expect(await locator.searchPath().contains(tools.path(percentEncoded: false)))
    }

    @Test func theShellsPATHIsReadBetweenTheMarkers() {
        #expect(ExecutableLocator.path(in: "noise\n__UZZY_PATH__/a/bin:/b/bin__UZZY_PATH__\n") == ["/a/bin", "/b/bin"])
        #expect(ExecutableLocator.path(in: "no markers") == [])
    }

    @Test func agyInGeminiBinAndCommonInterpreterPathsAreFoundWithoutTheShell() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let cli = try install(name, in: home.appending(path: ".gemini/bin", directoryHint: .isDirectory))
        let runner = CountingRunner(output: "__UZZY_PATH__/custom/bin__UZZY_PATH__\n")
        let locator = ExecutableLocator(environment: ["PATH": "/usr/bin:/bin", "SHELL": "/bin/zsh"], home: home, runner: runner)

        #expect(await locator.locate(name)?.resolvingSymlinksInPath() == cli.resolvingSymlinksInPath())
        let searchPath = await locator.searchPath()
        #expect(searchPath.contains(home.appending(path: ".gemini/bin", directoryHint: .isDirectory).path(percentEncoded: false)))
        #expect(searchPath.contains(home.appending(path: ".volta/bin", directoryHint: .isDirectory).path(percentEncoded: false)))
        #expect(searchPath.contains(home.appending(path: ".fnm/current/bin", directoryHint: .isDirectory).path(percentEncoded: false)))
        #expect(await runner.runs == 0)
    }
}

struct CLIQueryFailureTests {
    @Test func networkAndTLSErrorsMentioningAuthStillRetry() {
        #expect(CLIQueries.failure(in: "TLS certificate error during authentication") == .networkError)
        #expect(CLIQueries.failure(in: "Could not resolve host login.example.com") == .networkError)
        #expect(CLIQueries.failure(in: "Request timed out waiting for authentication") == .timeout)
        #expect(CLIQueries.failure(in: "Not logged in. Please sign in again.") == .failure(.noSession))
    }
}
