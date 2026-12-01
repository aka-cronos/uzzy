import Foundation
import Testing
@testable import UzzyCore

/// Claude Code's control protocol: what Uzzy sends `claude -p`, and what its
/// answers mean.
struct ClaudeCLITests {
    func finished(_ lines: [String], status: Int32 = 0, errorOutput: String = "") -> CommandResult {
        .finished(status: status, output: Data(lines.joined(separator: "\n").utf8), errorOutput: Data(errorOutput.utf8))
    }

    func initialized(apiProvider: String = "firstParty") -> String {
        #"{"type": "control_response", "response": {"subtype": "success", "request_id": "uzzy-initialize", "response": {"commands": [{"name": "login", "description": "Sign in"}], "account": {"email": "sample@example.com", "subscriptionType": "Claude Max", "apiProvider": "\#(apiProvider)"}}}}"#
    }

    func usage(_ response: String) -> String {
        #"{"type": "control_response", "response": {"subtype": "success", "request_id": "uzzy-usage", "response": \#(response)}}"#
    }

    let system = #"{"type": "system", "subtype": "commands_changed", "commands": []}"#

    @Test func theCommandAsksForTheAccountAndItsUsageWithoutASession() throws {
        let command = Claude.command(executable: URL(filePath: "/usr/local/bin/claude"), searchPath: [])
        let requests = command.input.split(separator: UInt8(ascii: "\n")).compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0))) as? [String: Any]
        }

        #expect(command.arguments == [
            "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--no-session-persistence",
        ])
        #expect(requests.map { $0["type"] as? String } == ["control_request", "control_request"])
        #expect(requests.map { ($0["request"] as? [String: Any])?["subtype"] as? String } == ["initialize", "get_usage"])
        let isComplete = try #require(command.isComplete)
        #expect(!isComplete(Data((initialized() + "\n" + system).utf8)))
        #expect(isComplete(Data(usage("{}").utf8)))
    }

    /// The rate limits are the answer, with the report's plan beside them.
    @Test func theRateLimitsAreTheAnswer() throws {
        let limits = String(decoding: Samples.claudeUsageResponse, as: UTF8.self)
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: #""subscription_type": "max","#, with: "")
        let report = #"{"session": {"total_cost_usd": 0}, "subscription_type": "pro", "rate_limits_available": true, "rate_limits": \#(limits)}"#

        let answer = Claude.answer(to: finished([initialized(), system, usage(report)]))

        guard case .response(let response) = answer else {
            Issue.record("No response: \(answer)")
            return
        }
        let quotas = try Claude.quotas(from: response.body, metadata: nil, readAt: Samples.readingMoment).get()
        #expect(quotas.map(\.period) == [.fiveHours, .weekly])
        #expect(Claude.plan(of: Samples.session, response: response.body) == "Pro")
    }

    @Test(arguments: ["bedrock", "vertex", "foundry"])
    func anAccountOfACloudProviderHasNoSubscriptionQuotas(apiProvider: String) {
        let answer = Claude.answer(to: finished([initialized(apiProvider: apiProvider), usage(#"{"rate_limits_available": false}"#)]))

        #expect(answer == .failure(.sessionWithoutSubscriptionQuotas))
    }

    @Test func aReportWithoutRateLimitsHasNoSubscriptionQuotas() {
        let answer = Claude.answer(to: finished([initialized(), usage(#"{"subscription_type": null, "rate_limits_available": false}"#)]))

        #expect(answer == .failure(.sessionWithoutSubscriptionQuotas))
    }

    @Test(arguments: [
        ("Not logged in · Please run /login", HTTPResult.failure(.noSession)),
        ("Unable to connect to API (ECONNREFUSED)", .networkError),
        ("Unexpected failure", .failure(.cliFailed)),
    ])
    func aUsageErrorSaysWhy(message: String, expected: HTTPResult) {
        let error = #"{"type": "control_response", "response": {"subtype": "error", "request_id": "uzzy-usage", "error": "\#(message)"}}"#

        #expect(Claude.answer(to: finished([initialized(), error])) == expected)
    }

    /// The command list names `/login`, which says nothing about a failure:
    /// only Claude Code's result and error output are read.
    @Test func withoutAUsageAnswerOnlyTheReportedFailureIsRead() {
        let result = #"{"type": "result", "subtype": "error_during_execution", "is_error": true, "result": "Request timed out"}"#

        #expect(Claude.answer(to: finished([initialized(), result], status: 1)) == .timeout)
        #expect(Claude.answer(to: finished([initialized()], status: 1)) == .failure(.cliFailed))
        #expect(Claude.answer(to: finished([], status: 1, errorOutput: "Invalid API key · Please run /login")) == .failure(.noSession))
    }

    @Test(arguments: [
        (CommandResult.launchFailed, HTTPResult.failure(.cliFailed)),
        (.timedOut, .timeout),
        (.outputTooLarge, .responseTooLarge),
    ])
    func aRunThatDidNotFinishSaysWhy(result: CommandResult, expected: HTTPResult) {
        #expect(Claude.answer(to: result) == expected)
    }
}
