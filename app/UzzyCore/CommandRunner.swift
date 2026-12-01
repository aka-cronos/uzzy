import Foundation
import Synchronization

/// A one-shot run of a provider's official CLI: Uzzy asks it for the usage
/// limits, reads what it prints and lets it exit.
public struct Command: Sendable {
    public let executable: URL
    public let arguments: [String]
    /// Written to the command's standard input as soon as it starts.
    public let input: Data
    /// Whether the output received so far holds everything the run is for.
    /// Once it does, standard input is closed, so a command that reads
    /// requests until its input ends exits on its own. `nil` closes standard
    /// input right after writing `input`.
    public let isComplete: (@Sendable (Data) -> Bool)?
    /// Whether standard error already says the command cannot continue (for
    /// example an interactive login prompt that would otherwise block until
    /// `timeout`). Once true, the command is stopped immediately and its
    /// output and error output are returned.
    public let stopsOnErrorOutput: (@Sendable (Data) -> Bool)?
    /// The longest the whole run may take before it is stopped.
    public let timeout: Duration
    /// Directories put first on the command's `PATH`, so a CLI installed as
    /// a script finds its interpreter, e.g. `node`.
    public let searchPath: [String]

    public init(
        executable: URL,
        arguments: [String],
        input: Data = Data(),
        isComplete: (@Sendable (Data) -> Bool)? = nil,
        stopsOnErrorOutput: (@Sendable (Data) -> Bool)? = nil,
        timeout: Duration,
        searchPath: [String] = []
    ) {
        self.executable = executable
        self.arguments = arguments
        self.input = input
        self.isComplete = isComplete
        self.stopsOnErrorOutput = stopsOnErrorOutput
        self.timeout = timeout
        self.searchPath = searchPath
    }
}

public enum CommandResult: Sendable, Equatable {
    /// The command exited with `status`, or was stopped after it gave its
    /// complete output. `output` is its standard output; `errorOutput` the
    /// start of its standard error.
    case finished(status: Int32, output: Data, errorOutput: Data)
    /// The command could not be started.
    case launchFailed
    /// The command did not finish within its timeout, so it was stopped.
    case timedOut
    /// The command printed more than any answer can be, so it was stopped
    /// and its output dropped.
    case outputTooLarge
    /// The task that ran the command was cancelled, so it was stopped.
    case cancelled
}

public protocol CommandRunning: Sendable {
    func run(_ command: Command) async -> CommandResult
}

/// Runs commands as child processes. Each run starts in a neutral working
/// directory, never the user's projects, so no project-local configuration
/// applies. It ends within the command's timeout, and whatever ends it (an
/// exit, the timeout, too much output or a cancelled task) leaves no process
/// behind: the command, and every process it started in its process group,
/// is terminated and then killed.
public struct ProcessRunner: CommandRunning {
    /// The most bytes a command's standard output may have: 4 MiB. Claude
    /// Code's control protocol answers with its command list too, which
    /// takes a few hundred kilobytes at most.
    static let outputBudget = 4 * 1_048_576
    /// Only the start of standard error is kept, to tell failures apart.
    static let errorOutputBudget = 65_536
    /// How long a command may take to exit once it gave its complete output
    /// and its input was closed, before it is stopped.
    static let exitGrace: Duration = .seconds(2)
    /// How long a command may take to stop after `SIGTERM` before it is killed.
    static let terminationGrace: Duration = .seconds(1)
    /// How long a command that exited may keep its output open, through a
    /// process it left behind, before what it printed is taken as complete.
    static let outputGrace: Duration = .seconds(1)

    private let workingDirectory: URL
    private let environment: [String: String]

    public init(
        workingDirectory: URL = FileManager.default.temporaryDirectory,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.workingDirectory = workingDirectory
        self.environment = environment
    }

    public func run(_ command: Command) async -> CommandResult {
        _ = ProcessRun.ignoreBrokenPipes
        let run = ProcessRun(command: command, workingDirectory: workingDirectory, environment: environment(for: command))
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                run.start(continuation)
            }
        } onCancel: {
            run.finish(.cancelled)
        }
    }

    /// The app's environment with the command's search path first on `PATH`.
    private func environment(for command: Command) -> [String: String] {
        var environment = environment
        let current = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        environment["PATH"] = (command.searchPath + current).filter { !$0.isEmpty }.uniqued().joined(separator: ":")
        return environment
    }
}

/// One run of a command. Its mutable state is only touched under `state`'s
/// lock; the process and its pipes are only signalled, closed or given
/// handlers, which is safe from any thread.
private final class ProcessRun: @unchecked Sendable {
    /// A command that exits before reading its input would otherwise kill
    /// the app with `SIGPIPE` when Uzzy writes to it.
    static let ignoreBrokenPipes: Void = {
        _ = signal(SIGPIPE, SIG_IGN)
    }()

    private struct State {
        var continuation: CheckedContinuation<CommandResult, Never>?
        /// Set once, by whatever ends the run first.
        var result: CommandResult?
        var output = Data()
        var errorOutput = Data()
        var outputEnded = false
        var errorOutputEnded = false
        var exitStatus: Int32?
        var inputClosed = false
        var completed = false
        var launched = false
        /// The command leads its own process group, so the group can be
        /// stopped as a whole without touching the app's.
        var leadsProcessGroup = false
        var timers: [Task<Void, Never>] = []
    }

    private let state = Mutex(State())
    private let command: Command
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let errorOutput = Pipe()

    init(command: Command, workingDirectory: URL, environment: [String: String]) {
        self.command = command
        process.executableURL = command.executable
        process.arguments = command.arguments
        process.currentDirectoryURL = workingDirectory
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errorOutput
    }

    func start(_ continuation: CheckedContinuation<CommandResult, Never>) {
        // A cancellation may land before the run starts.
        let early: CommandResult? = state.withLock { state in
            if let result = state.result { return result }
            state.continuation = continuation
            return nil
        }
        if let early {
            continuation.resume(returning: early)
            return
        }
        output.fileHandleForReading.readabilityHandler = { [self] handle in
            received(handle.availableData, isError: false)
        }
        errorOutput.fileHandleForReading.readabilityHandler = { [self] handle in
            received(handle.availableData, isError: true)
        }
        process.terminationHandler = { [self] process in
            exited(with: process.terminationStatus)
        }
        do {
            try process.run()
        } catch {
            finish(.launchFailed)
            return
        }
        let pid = process.processIdentifier
        let leadsGroup = pid > 0 && getpgid(pid) == pid
        let timeout = command.timeout
        let timer = Task { [self] in
            guard (try? await Task.sleep(for: timeout)) != nil else { return }
            let complete = state.withLock { state in
                guard state.result == nil, let isComplete = command.isComplete else { return false }
                return isComplete(state.output)
            }
            if complete {
                finishWithOutput()
            } else {
                finish(.timedOut)
            }
        }
        let finishedEarly = state.withLock { state in
            state.launched = true
            state.leadsProcessGroup = leadsGroup
            state.timers.append(timer)
            return state.result != nil
        }
        if finishedEarly {
            // Cancelled or failed while launching: stop what was started.
            timer.cancel()
            stop()
            return
        }
        if !command.input.isEmpty {
            try? input.fileHandleForWriting.write(contentsOf: command.input)
        }
        if command.input.isEmpty || command.isComplete == nil {
            closeInput()
        }
    }

    /// Ends the run with `result`, unless something ended it already, and
    /// stops the command if it still runs.
    func finish(_ result: CommandResult) {
        let ended: (continuation: CheckedContinuation<CommandResult, Never>?, timers: [Task<Void, Never>])? = state.withLock { state in
            guard state.result == nil else { return nil }
            state.result = result
            defer {
                state.continuation = nil
                state.timers = []
            }
            return (state.continuation, state.timers)
        }
        guard let ended else { return }
        ended.timers.forEach { $0.cancel() }
        output.fileHandleForReading.readabilityHandler = nil
        errorOutput.fileHandleForReading.readabilityHandler = nil
        closeInput()
        stop()
        ended.continuation?.resume(returning: result)
    }

    private func received(_ data: Data, isError: Bool) {
        if data.isEmpty {
            // The end of the stream.
            (isError ? errorOutput : output).fileHandleForReading.readabilityHandler = nil
            state.withLock { state in
                if isError { state.errorOutputEnded = true } else { state.outputEnded = true }
            }
            finishIfDone()
            return
        }
        enum Outcome { case more, complete, stopNow, tooLarge }
        let outcome: Outcome = state.withLock { state in
            guard state.result == nil else { return .more }
            if isError {
                let room = ProcessRunner.errorOutputBudget - state.errorOutput.count
                if room > 0 { state.errorOutput.append(data.prefix(room)) }
                guard !state.completed, let stops = command.stopsOnErrorOutput, stops(state.errorOutput) else { return .more }
                state.completed = true
                return .stopNow
            }
            state.output.append(data)
            if state.output.count > ProcessRunner.outputBudget { return .tooLarge }
            guard !state.completed, let isComplete = command.isComplete, isComplete(state.output) else { return .more }
            state.completed = true
            return .complete
        }
        switch outcome {
        case .more: break
        case .tooLarge: finish(.outputTooLarge)
        case .stopNow: finishWithOutput()
        case .complete:
            closeInput()
            // The command should exit now that its input ended; if it
            // lingers, it is stopped and its complete output kept.
            schedule(after: ProcessRunner.exitGrace) { [self] in finishWithOutput() }
        }
    }

    private func exited(with status: Int32) {
        state.withLock { $0.exitStatus = status }
        // A process the command left behind in its group is stopped too,
        // which also closes any output it kept open.
        stopProcessGroup(signal: SIGTERM)
        finishIfDone()
        schedule(after: ProcessRunner.outputGrace) { [self] in finishWithOutput() }
    }

    /// Once the command exited and both its outputs ended.
    private func finishIfDone() {
        let done: CommandResult? = state.withLock { state in
            guard let status = state.exitStatus, state.outputEnded, state.errorOutputEnded else { return nil }
            return .finished(status: status, output: state.output, errorOutput: state.errorOutput)
        }
        if let done { finish(done) }
    }

    /// Ends the run with the output received so far, as if it had exited
    /// with its status, or `SIGTERM`'s if it still runs.
    private func finishWithOutput() {
        let result: CommandResult = state.withLock { state in
            .finished(status: state.exitStatus ?? SIGTERM, output: state.output, errorOutput: state.errorOutput)
        }
        finish(result)
    }

    private func schedule(after delay: Duration, _ action: @escaping @Sendable () -> Void) {
        let timer = Task {
            guard (try? await Task.sleep(for: delay)) != nil else { return }
            action()
        }
        let ended = state.withLock { state in
            if state.result == nil { state.timers.append(timer) }
            return state.result != nil
        }
        if ended { timer.cancel() }
    }

    private func closeInput() {
        let shouldClose = state.withLock { state in
            defer { state.inputClosed = true }
            return !state.inputClosed
        }
        if shouldClose {
            try? input.fileHandleForWriting.close()
        }
    }

    /// Terminates the command and its process group, then kills whatever
    /// is left after `ProcessRunner.terminationGrace`.
    private func stop() {
        let launched = state.withLock { $0.launched }
        guard launched else { return }
        if process.isRunning { process.terminate() }
        stopProcessGroup(signal: SIGTERM)
        let group = state.withLock { $0.leadsProcessGroup } ? process.processIdentifier : nil
        Task.detached { [self] in
            try? await Task.sleep(for: ProcessRunner.terminationGrace)
            if let group { kill(-group, SIGKILL) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    /// Only when the command leads its own group: the app's group is never
    /// signalled.
    private func stopProcessGroup(signal: Int32) {
        let pid = process.processIdentifier
        guard state.withLock({ $0.launched && $0.leadsProcessGroup }), pid > 0 else { return }
        kill(-pid, signal)
    }
}
