import Foundation

// Installed CLI workflows, using only Foundation and deterministic local harnesses.
let fm = FileManager.default
let cli = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL.path
let root = fm.temporaryDirectory.appendingPathComponent("swift-agent-workflows-" + UUID().uuidString)
try fm.createDirectory(at: root, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: root) }
let workspace = root.appendingPathComponent("workspace")
let bin = root.appendingPathComponent("bin")
for url in [workspace, bin] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
var environment = ProcessInfo.processInfo.environment
environment["XDG_CONFIG_HOME"] = root.appendingPathComponent("config").path
environment["XDG_DATA_HOME"] = root.appendingPathComponent("data").path
environment["PATH"] = bin.path + ":" + (environment["PATH"] ?? "")

func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    guard try condition() else {
        throw NSError(domain: "workflow-smoke", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
func write(_ text: String, to url: URL) throws { try Data(text.utf8).write(to: url) }
func script(_ name: String, _ text: String) throws -> URL {
    let url = bin.appendingPathComponent(name)
    try write(text, to: url)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url
}
func run(_ arguments: [String], status: Int32 = 0) throws -> (output: String, error: String) {
    let stdout = root.appendingPathComponent("stdout")
    let stderr = root.appendingPathComponent("stderr")
    try Data().write(to: stdout)
    try Data().write(to: stderr)
    let output = try FileHandle(forWritingTo: stdout)
    let error = try FileHandle(forWritingTo: stderr)
    defer {
        try? output.close();
        try? error.close()
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: cli)
    process.arguments = arguments
    process.currentDirectoryURL = workspace
    process.environment = environment
    process.standardOutput = output
    process.standardError = error
    try process.run()
    process.waitUntilExit()
    let result = (
        output: try String(contentsOf: stdout, encoding: .utf8), error: try String(contentsOf: stderr, encoding: .utf8)
    )
    try require(
        process.terminationStatus == status,
        "\(arguments): exit \(process.terminationStatus)\n\(result.output)\n\(result.error)")
    return result
}
func events(_ output: String) throws -> [[String: Any]] {
    try require(
        !["PRIVATE_HARNESS_LOG", "PRIVATE_PROJECT_GUIDANCE", "Reviewed deliverable", "Missing content"].contains(
            where: output.contains), "Private harness, configuration, or reviewer text leaked into structured output")
    return try output.split(separator: "\n").map { line in
        guard let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
            throw NSError(domain: "workflow-smoke", code: 2)
        }
        return object
    }
}
let executor = try script(
    "executor",
    """
    #!/bin/sh
    printf 'delivered\\n' > result.txt
    printf 'PRIVATE_HARNESS_LOG\\nSWIFT_AGENT_MISSION_COMPLETE\\n'

    """)
let acceptedReview =
    "#!/bin/sh\ntest -s result.txt || exit 1\nprintf '{\"accepted\":true,\"reason\":\"Reviewed deliverable\"}\\n'\n"
let reviewer = try script("reviewer", acceptedReview)
let local = workspace.appendingPathComponent("missions")
let user = root.appendingPathComponent("config/swift-agent/missions")
for url in [local, user] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
try write("User mission\n", to: user.appendingPathComponent("personal.md"))
try write("Workspace mission\n", to: local.appendingPathComponent("personal.md"))
try require(run(["mission", "list"]).output.contains("personal [workspace]"), "Mission origin missing")
let inspected = try run(["mission", "personal"])
try require(
    inspected.output == "Workspace mission\n\n" && inspected.error.contains("[workspace]"),
    "Inspection mixed metadata with Markdown")
var configuration: [String: Any] = [
    "layout": "tasks", "missionName": "personal", "maxIterations": 4, "instructions": "PRIVATE_PROJECT_GUIDANCE",
    "harness": "custom", "customCommand": [executor.path, "{prompt}"], "reviewerHarness": "custom",
    "reviewerCommand": [reviewer.path, "{prompt}"], "baseline": [String](), "verification": ["test -s result.txt"],
]
func saveConfiguration() throws {
    try JSONSerialization.data(withJSONObject: configuration).write(to: workspace.appendingPathComponent("swift-agent.json"))
}
try saveConfiguration()
let tasks = workspace.appendingPathComponent("tasks")
try fm.createDirectory(at: tasks, withIntermediateDirectories: true)
for name in ["002-second", "001-first"] { try write("Produce result.txt\n", to: tasks.appendingPathComponent(name + ".md")) }
let result = try run(["run", "--format", "jsonl"])
let stream = try events(result.output)
try require(
    stream.first?["type"] as? String == "run_started" && stream.last?["type"] as? String == "run_finished",
    "Missing run boundaries")
try require(stream.last?["outcome"] as? String == "tasks_empty", "Queue did not empty")
try require(Set(stream.compactMap { $0["sessionID"] as? String }).count == 1, "Session identifiers differ")
try require(stream.allSatisfy { $0["schemaVersion"] as? Int == 1 }, "Schema version missing")
try require(run(["status"]).output.contains("Reviewed deliverable"), "Review reason missing from status")
let claimed = stream.filter { $0["type"] as? String == "task_claimed" }.compactMap { $0["taskPath"] as? String }
try require(claimed == ["tasks/wip/001-first.md", "tasks/wip/002-second.md"], "Task order incorrect")
try require(
    stream.filter { $0["type"] as? String == "review_finished" && $0["outcome"] as? String == "accepted" }.count == 2,
    "Review events missing")
for name in ["001-first", "002-second"] {
    try require(fm.fileExists(atPath: tasks.appendingPathComponent("done/" + name + ".md").path), "Task not completed")
}
let empty = try events(run(["run", "--format", "jsonl"]).output)
try require(empty.last?["outcome"] as? String == "tasks_empty", "Empty queue failed")
try write("Produce result.txt\n", to: tasks.appendingPathComponent("003-third.md"))
try write("#!/bin/sh\nprintf '{\"accepted\":false,\"reason\":\"Missing content\"}\\n'\n", to: reviewer)
configuration["maxIterations"] = 1
try saveConfiguration()
let rejected = try events(run(["run", "--format", "jsonl"], status: 1).output)
try require(rejected.contains { $0["outcome"] as? String == "review_rejected" }, "Rejection missing")
try require(fm.fileExists(atPath: tasks.appendingPathComponent("wip/003-third.md").path), "Rejected task lost")
try write(acceptedReview, to: reviewer)
let resumed = try events(run(["run", "--format", "jsonl"]).output)
try require(resumed.contains { $0["type"] as? String == "task_resumed" }, "Task did not resume")
try require(fm.fileExists(atPath: tasks.appendingPathComponent("done/003-third.md").path), "Resumed task did not finish")
let failure = try events(run(["run", "--format", "jsonl", "--reviewer", "missing"], status: 1).output)
try require(failure.first?["type"] as? String == "failure", "Startup failure not structured")
print("Mission discovery, independent review, JSONL, and tasks CLI smoke checks passed")
