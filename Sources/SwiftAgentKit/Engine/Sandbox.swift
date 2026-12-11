import Foundation
#if os(Linux)
    import Glibc
#else
    import Darwin
#endif

public enum SandboxMode: String, Codable, Sendable, CaseIterable {
    case off
    case workspace
}

/// Optional OS-level filesystem write sandboxing for harness and check subprocesses.
enum Sandbox {
    private static func escapeSBPL(_ path: String) -> String {
        path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func canonicalKernelPath(for url: URL) -> String {
        let raw = url.standardizedFileURL.path
        if let resolved = realpath(raw, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        return url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func macOSProfile(workspace: URL, extraWritablePaths: [URL] = [], allowTempDirectory: Bool = true) -> String {
        var allowedSubpaths: [String] = []
        func addSubpath(_ url: URL) {
            for path in [
                url.standardizedFileURL.path, url.standardizedFileURL.resolvingSymlinksInPath().path,
                canonicalKernelPath(for: url),
            ] where !allowedSubpaths.contains(path) { allowedSubpaths.append(path) }
        }
        addSubpath(workspace)
        for extra in extraWritablePaths { addSubpath(extra) }
        if allowTempDirectory {
            addSubpath(FileManager.default.temporaryDirectory)
            addSubpath(URL(fileURLWithPath: "/private/tmp"))
            addSubpath(URL(fileURLWithPath: "/tmp"))
        }
        let subpathRules = allowedSubpaths.map { "(subpath \"\(escapeSBPL($0))\")" }.joined(separator: " ")
        let deviceRules = ["/dev/null", "/dev/zero", "/dev/urandom", "/dev/tty", "/dev/dtracehelper"].map {
            "(literal \"\($0)\")"
        }.joined(separator: " ")
        return "(version 1)(allow default)(deny file-write*)(allow file-write* \(subpathRules) \(deviceRules))"
    }

    static func linuxArguments(
        executable: String, arguments: [String], workspace: URL, extraWritablePaths: [URL] = [], allowTempDirectory: Bool = true
    ) -> [String] {
        let resolvedWorkspace = workspace.standardizedFileURL.resolvingSymlinksInPath().path
        var args = [
            "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc", "--bind", resolvedWorkspace, resolvedWorkspace,
            "--die-with-parent",
        ]
        var bound: Set<String> = [resolvedWorkspace]
        for extra in extraWritablePaths {
            let path = extra.standardizedFileURL.resolvingSymlinksInPath().path
            if bound.insert(path).inserted, FileManager.default.fileExists(atPath: path) { args += ["--bind", path, path] }
        }
        if allowTempDirectory, bound.insert("/tmp").inserted { args += ["--bind", "/tmp", "/tmp"] }
        args.append("--")
        args.append(executable)
        args.append(contentsOf: arguments)
        return args
    }

    static func findExecutable(named name: String) -> String? {
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/local/bin").split(separator: ":")
        for dir in paths {
            let candidate = String(dir) + "/" + name
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    static func wrap(
        executable: String, arguments: [String], mode: SandboxMode, workspace: URL, extraWritablePaths: [URL] = [],
        allowTempDirectory: Bool = true
    ) throws -> (executable: String, arguments: [String]) {
        guard mode == .workspace else { return (executable, arguments) }
        #if os(macOS)
            let sandboxExec = "/usr/bin/sandbox-exec"
            guard FileManager.default.isExecutableFile(atPath: sandboxExec) else {
                throw AgentError.message("Workspace sandbox requires /usr/bin/sandbox-exec on macOS")
            }
            let profile = macOSProfile(
                workspace: workspace, extraWritablePaths: extraWritablePaths, allowTempDirectory: allowTempDirectory)
            return (sandboxExec, ["-p", profile, executable] + arguments)
        #elseif os(Linux)
            guard let bwrap = findExecutable(named: "bwrap") else {
                throw AgentError.message("Workspace sandbox requires bubblewrap (bwrap) on Linux")
            }
            return (
                bwrap,
                linuxArguments(
                    executable: executable, arguments: arguments, workspace: workspace, extraWritablePaths: extraWritablePaths,
                    allowTempDirectory: allowTempDirectory)
            )
        #else
            throw AgentError.message("Workspace sandbox is not supported on this platform")
        #endif
    }
}
