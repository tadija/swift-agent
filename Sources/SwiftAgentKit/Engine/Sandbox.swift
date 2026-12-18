import Foundation
#if os(Linux)
    import Glibc
#else
    import Darwin
#endif

public enum SandboxMode: String, Codable, Sendable, CaseIterable {
    case off
    case workspace
    case strict
    case container
}

/// Optional OS-level filesystem/network sandboxing and container wrapping for harness and check subprocesses.
enum Sandbox {
    static let defaultDeniedHomeEntries = [
        ".ssh", ".aws", ".gnupg", ".kube", ".netrc", ".config/gh", ".config/glab-cli", ".config/gcloud", ".azure", ".npmrc",
        ".pypirc", ".docker/config.json",
    ]

    private static let sensitiveKeySuffixes = [
        "_API_KEY", "_TOKEN", "_SECRET", "_SECRET_KEY", "_PASSWORD", "_PASSWD", "_CREDENTIALS", "_PRIVATE_KEY", "_ACCESS_KEY",
    ]
    private static let sensitiveKeyPrefixes = [
        "AWS_", "OPENAI_", "ANTHROPIC_", "GEMINI_", "GOOGLE_API_", "GH_TOKEN", "GITHUB_TOKEN", "GITLAB_TOKEN", "GLAB_TOKEN",
        "NPM_TOKEN", "PYPI_TOKEN", "SLACK_TOKEN", "STRIPE_",
    ]
    private static let sensitiveExactKeys: Set<String> = ["API_KEY", "AUTH_TOKEN", "SECRET_KEY", "DATABASE_URL"]

    static func isSensitiveEnvironmentKey(_ key: String) -> Bool {
        let upper = key.uppercased()
        if sensitiveExactKeys.contains(upper) { return true }
        if sensitiveKeySuffixes.contains(where: { upper.hasSuffix($0) }) { return true }
        if sensitiveKeyPrefixes.contains(where: { upper.hasPrefix($0) }) { return true }
        return false
    }

    /// Remove sensitive environment variables unless explicitly allowlisted via `workspace.sandboxEnv`.
    static func scrubbedEnvironment(
        from base: [String: String] = ProcessInfo.processInfo.environment, allowlist: [String] = []
    ) -> [String: String] {
        let allowed = Set(allowlist)
        return base.filter { key, _ in allowed.contains(key) || !isSensitiveEnvironmentKey(key) }
    }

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

    static func defaultDeniedReadPaths(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        defaultDeniedHomeEntries.map { home.appendingPathComponent($0) }
    }

    static func resolveWritablePaths(_ paths: [String], home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        paths.compactMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("~/") { return home.appendingPathComponent(String(trimmed.dropFirst(2))).standardizedFileURL }
            if trimmed.hasPrefix("/") { return URL(fileURLWithPath: trimmed).standardizedFileURL }
            return nil
        }
    }

    static func macOSProfile(
        workspace: URL, extraWritablePaths: [URL] = [], allowTempDirectory: Bool = true, deniedReadPaths: [URL] = [],
        denyNetwork: Bool = false
    ) -> String {
        var allowedSubpaths: [String] = []
        func addPaths(_ url: URL, into list: inout [String]) {
            for path in [
                url.standardizedFileURL.path, url.standardizedFileURL.resolvingSymlinksInPath().path,
                canonicalKernelPath(for: url),
            ] where !list.contains(path) { list.append(path) }
        }
        addPaths(workspace, into: &allowedSubpaths)
        for extra in extraWritablePaths { addPaths(extra, into: &allowedSubpaths) }
        if allowTempDirectory {
            addPaths(FileManager.default.temporaryDirectory, into: &allowedSubpaths)
            addPaths(URL(fileURLWithPath: "/private/tmp"), into: &allowedSubpaths)
            addPaths(URL(fileURLWithPath: "/tmp"), into: &allowedSubpaths)
        }
        let subpathRules = allowedSubpaths.map { "(subpath \"\(escapeSBPL($0))\")" }.joined(separator: " ")
        let deviceRules = ["/dev/null", "/dev/zero", "/dev/urandom", "/dev/tty", "/dev/dtracehelper"].map {
            "(literal \"\($0)\")"
        }.joined(separator: " ")
        var profile = "(version 1)(allow default)(deny file-write*)(allow file-write* \(subpathRules) \(deviceRules))"
        if !deniedReadPaths.isEmpty {
            var denied: [String] = []
            for url in deniedReadPaths { addPaths(url, into: &denied) }
            let readRules = denied.map { "(subpath \"\(escapeSBPL($0))\")" }.joined(separator: " ")
            profile += "(deny file-read* \(readRules))"
        }
        if denyNetwork { profile += "(deny network*)" }
        return profile
    }

    static func linuxArguments(
        executable: String, arguments: [String], workspace: URL, extraWritablePaths: [URL] = [],
        allowTempDirectory: Bool = true, deniedReadPaths: [URL] = [], denyNetwork: Bool = false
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
        var masked: Set<String> = []
        for denied in deniedReadPaths {
            let path = denied.standardizedFileURL.resolvingSymlinksInPath().path
            guard !path.hasPrefix(resolvedWorkspace + "/"), path != resolvedWorkspace, masked.insert(path).inserted else {
                continue
            }
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDir) {
                if isDir.boolValue { args += ["--tmpfs", path] } else { args += ["--ro-bind", "/dev/null", path] }
            }
        }
        if denyNetwork { args.append("--unshare-net") }
        args.append("--")
        args.append(executable)
        args.append(contentsOf: arguments)
        return args
    }

    /// Resolve host Git metadata directories referenced by a linked worktree `.git` file so `git` works inside containers.
    static func linkedGitDirectories(for workspace: URL) -> [URL] {
        let dotGit = workspace.appendingPathComponent(".git")
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit.path, isDirectory: &isDir), !isDir.boolValue,
            let raw = try? String(contentsOf: dotGit, encoding: .utf8)
        else { return [] }
        guard let line = raw.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") }) else { return [] }
        let target = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return [] }
        let gitDir = URL(fileURLWithPath: target, relativeTo: workspace).standardizedFileURL.resolvingSymlinksInPath()
        var mounts: [URL] = []
        let commondirFile = gitDir.appendingPathComponent("commondir")
        if let rel = try? String(contentsOf: commondirFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
            !rel.isEmpty
        {
            let commonDir = URL(fileURLWithPath: rel, relativeTo: gitDir).standardizedFileURL.resolvingSymlinksInPath()
            mounts.append(commonDir)
            if !gitDir.path.hasPrefix(commonDir.path + "/") && gitDir.path != commonDir.path { mounts.append(gitDir) }
        } else {
            mounts.append(gitDir)
        }
        return mounts
    }

    static func containerArguments(
        executable: String, arguments: [String], workspace: URL, image: String, denyNetwork: Bool = false,
        extraMounts: [(host: URL, container: String)] = [], forwardedEnv: [String] = [], pidsLimit: Int? = 256,
        memory: String? = nil, cpus: String? = nil
    ) -> [String] {
        let resolvedWorkspace = workspace.standardizedFileURL.resolvingSymlinksInPath().path
        var args = [
            "run", "--rm", "-i", "--cap-drop=ALL", "--security-opt=no-new-privileges", "-v", "\(resolvedWorkspace):/workspace",
            "-w", "/workspace",
        ]
        if let pidsLimit, pidsLimit > 0 { args += ["--pids-limit", String(pidsLimit)] }
        if let memory, !memory.isEmpty { args += ["--memory", memory] }
        if let cpus, !cpus.isEmpty { args += ["--cpus", cpus] }
        var mountedPaths: Set<String> = [resolvedWorkspace]
        for gitMount in linkedGitDirectories(for: workspace) {
            let path = gitMount.path
            // Mount host Git metadata read-only so containerized code can inspect history/diffs without mutating hooks or refs.
            if mountedPaths.insert(path).inserted { args += ["-v", "\(path):\(path):ro"] }
        }
        for mount in extraMounts {
            let hostPath = mount.host.standardizedFileURL.resolvingSymlinksInPath().path
            args += ["-v", "\(hostPath):\(mount.container)"]
        }
        for name in forwardedEnv where ProcessInfo.processInfo.environment[name] != nil { args += ["-e", name] }
        if denyNetwork { args += ["--network", "none"] }
        args.append(image)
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
        allowTempDirectory: Bool = true, deniedReadPaths: [URL]? = nil, denyNetwork: Bool = false,
        containerImage: String? = nil, containerMounts: [(host: URL, container: String)] = [], forwardedEnv: [String]? = nil
    ) throws -> (executable: String, arguments: [String]) {
        switch mode {
        case .off: return (executable, arguments)
        case .container:
            let image = containerImage ?? ExecutionContext.sandboxImage
            guard let image, !image.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AgentError.message("Container sandbox requires workspace.sandboxImage to be configured")
            }
            guard let runtime = ["docker", "podman", "container"].compactMap(findExecutable(named:)).first else {
                throw AgentError.message("Container sandbox requires docker, podman, or container on PATH")
            }
            return (
                runtime,
                containerArguments(
                    executable: executable, arguments: arguments, workspace: workspace, image: image, denyNetwork: denyNetwork,
                    extraMounts: containerMounts, forwardedEnv: forwardedEnv ?? ExecutionContext.sandboxEnv,
                    memory: ExecutionContext.sandboxMemory, cpus: ExecutionContext.sandboxCPUs)
            )
        case .workspace, .strict:
            let readDenylist = deniedReadPaths ?? (mode == .strict ? defaultDeniedReadPaths() : [])
            let blockNetwork = denyNetwork && mode == .strict
            let configuredWritable = resolveWritablePaths(ExecutionContext.sandboxWritablePaths)
            let writable = extraWritablePaths + configuredWritable
            #if os(macOS)
                let sandboxExec = "/usr/bin/sandbox-exec"
                guard FileManager.default.isExecutableFile(atPath: sandboxExec) else {
                    throw AgentError.message("Workspace sandbox requires /usr/bin/sandbox-exec on macOS")
                }
                let profile = macOSProfile(
                    workspace: workspace, extraWritablePaths: writable, allowTempDirectory: allowTempDirectory,
                    deniedReadPaths: readDenylist, denyNetwork: blockNetwork)
                return (sandboxExec, ["-p", profile, executable] + arguments)
            #elseif os(Linux)
                guard let bwrap = findExecutable(named: "bwrap") else {
                    throw AgentError.message("Workspace sandbox requires bubblewrap (bwrap) on Linux")
                }
                return (
                    bwrap,
                    linuxArguments(
                        executable: executable, arguments: arguments, workspace: workspace, extraWritablePaths: writable,
                        allowTempDirectory: allowTempDirectory, deniedReadPaths: readDenylist, denyNetwork: blockNetwork)
                )
            #else
                throw AgentError.message("Workspace sandbox is not supported on this platform")
            #endif
        }
    }
}
