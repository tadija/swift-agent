import Foundation

/// The GitHub CLI supplies host selection and authentication independently of Git authorship.
struct PullRequests {
    var command: ([String], URL, TimeInterval) throws -> CommandResult = { arguments, directory, timeout in
        try CommandRunner().run("/usr/bin/env", ["gh"] + arguments, cwd: directory, timeout: timeout,
                                environment: ["GH_PROMPT_DISABLED": "1", "GIT_TERMINAL_PROMPT": "0"])
    }

    private func run(_ arguments: [String], repository: Repository, timeout: TimeInterval) throws -> String {
        if Cancellation.shouldStop { throw AgentError.message("cancelled") }
        guard timeout > 0 else { throw AgentError.message("timed_out") }
        let result = try command(arguments, repository.root, timeout)
        if result.timedOut { throw AgentError.message("timed_out") }
        guard result.status == 0, !result.timedOut, !result.outputTruncated, result.outputIsUTF8 else {
            throw AgentError.message("GitHub CLI failed: \(result.output)")
        }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func check(repository: Repository, timeout: TimeInterval) throws {
        _ = try run(["auth", "status"], repository: repository, timeout: timeout)
    }

    func publish(repository: Repository, branch: String, base: String, title: String, bodyFile: URL,
                 timeout: TimeInterval) throws -> String {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let output = try run(["pr", "list", "--state", "open", "--head", branch, "--base", base,
                              "--json", "url", "--limit", "1"], repository: repository, timeout: timeout)
        struct Existing: Decodable { let url: String }
        let existing = try JSONDecoder().decode([Existing].self, from: Data(output.utf8))
        let url: String
        if let existing = existing.first { url = existing.url }
        else {
            url = try run(["pr", "create", "--head", branch, "--base", base, "--title", title,
                           "--body-file", bodyFile.path], repository: repository, timeout: deadline - ProcessInfo.processInfo.systemUptime)
        }
        guard let parsed = URL(string: url), parsed.scheme == "https", parsed.host != nil else {
            throw AgentError.message("GitHub CLI did not return a pull request URL: \(url)")
        }
        return url
    }
}
