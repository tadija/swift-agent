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

    var isolationRank: Int {
        switch self {
        case .off: 0
        case .workspace: 1
        case .strict: 2
        case .container: 3
        }
    }
}

/// Optional OS-level filesystem/network sandboxing and container wrapping for harness and check subprocesses.
enum Sandbox {
    static let defaultDeniedHomeEntries = [
        ".ssh", ".aws", ".gnupg", ".kube", ".netrc", ".git-credentials", ".config/gh", ".config/glab-cli", ".config/gcloud",
        ".azure", ".npmrc", ".pypirc", ".docker/config.json", "Library/Keychains",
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

    private static func trimTrailingSlashes(_ path: String) -> String {
        var result = path
        while result.count > 1 && result.hasSuffix("/") { result.removeLast() }
        return result
    }

    private static func canonicalKernelPath(for url: URL, maxSymlinkDepth: Int = 16) -> String {
        var current = url.standardizedFileURL
        var trailingComponents: [String] = []
        var remainingHops = maxSymlinkDepth
        while true {
            let path = current.path
            if let resolved = realpath(path, nil) {
                defer { free(resolved) }
                var resolvedPath = trimTrailingSlashes(String(cString: resolved))
                for component in trailingComponents.reversed() {
                    resolvedPath = resolvedPath == "/" ? "/\(component)" : "\(resolvedPath)/\(component)"
                }
                return resolvedPath
            }
            if remainingHops > 0, let linkTarget = try? FileManager.default.destinationOfSymbolicLink(atPath: path) {
                remainingHops -= 1
                let targetURL =
                    linkTarget.hasPrefix("/")
                    ? URL(fileURLWithPath: linkTarget) : current.deletingLastPathComponent().appendingPathComponent(linkTarget)
                var expanded = targetURL.standardizedFileURL
                for component in trailingComponents.reversed() { expanded.appendPathComponent(component) }
                current = expanded.standardizedFileURL
                trailingComponents.removeAll()
                continue
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { return trimTrailingSlashes(url.standardizedFileURL.path) }
            trailingComponents.append(current.lastPathComponent)
            current = parent
        }
    }

    private static func comparablePath(_ path: String) -> String {
        let normalized = trimTrailingSlashes(path)
        #if os(macOS)
            return normalized.lowercased()
        #else
            return normalized
        #endif
    }

    private static func pathVariants(for url: URL) -> [String] {
        let raw = comparablePath(url.standardizedFileURL.path)
        let canonical = comparablePath(canonicalKernelPath(for: url))
        return raw == canonical ? [raw] : [raw, canonical]
    }

    static func defaultDeniedReadPaths(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        defaultDeniedHomeEntries.map { home.appendingPathComponent($0) }
    }

    static func isDeniedWritablePath(_ url: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        let candidates = pathVariants(for: url)
        let homePaths = pathVariants(for: home)
        let deniedPaths = defaultDeniedReadPaths(home: home).flatMap { pathVariants(for: $0) }

        for candidate in candidates {
            if candidate == "/" { return true }
            for homePath in homePaths where candidate == homePath || homePath.hasPrefix(candidate + "/") { return true }
            for denied in deniedPaths
            where candidate == denied || candidate.hasPrefix(denied + "/") || denied.hasPrefix(candidate + "/") { return true }
        }
        return false
    }

    @discardableResult static func validateWritablePath(
        _ raw: String, home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws -> URL {
        guard !raw.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw AgentError.message("workspace.sandboxWritablePaths entries must be absolute or ~/ paths")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") else {
            throw AgentError.message("workspace.sandboxWritablePaths entries must be absolute or ~/ paths")
        }
        let resolved: URL
        if trimmed.hasPrefix("~/") {
            resolved = home.appendingPathComponent(String(trimmed.dropFirst(2))).standardizedFileURL
        } else {
            resolved = URL(fileURLWithPath: trimmed).standardizedFileURL
        }
        if isDeniedWritablePath(resolved, home: home) {
            throw AgentError.message(
                "workspace.sandboxWritablePaths entry '\(trimmed)' is not allowed (root, home directory, and credential paths are denied)"
            )
        }
        return resolved
    }

    static func validateWritablePaths(
        _ paths: [String], home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws -> [URL] { try paths.map { try validateWritablePath($0, home: home) } }

    static func resolveWritablePaths(_ paths: [String], home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        paths.compactMap { try? validateWritablePath($0, home: home) }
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
        executable: String, arguments: [String], workspace: URL, extraWritablePaths: [URL] = [], extraReadablePaths: [URL] = [],
        allowTempDirectory: Bool = true, deniedReadPaths: [URL] = [], denyNetwork: Bool = false
    ) -> [String] {
        let resolvedWorkspace = workspace.standardizedFileURL.resolvingSymlinksInPath().path
        var args = ["--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc"]
        if allowTempDirectory { args += ["--tmpfs", "/tmp", "--setenv", "TMPDIR", "/tmp"] }
        args += ["--bind", resolvedWorkspace, resolvedWorkspace, "--die-with-parent"]
        var bound: Set<String> = [resolvedWorkspace]
        for extra in extraWritablePaths {
            let path = extra.standardizedFileURL.resolvingSymlinksInPath().path
            if bound.insert(path).inserted, FileManager.default.fileExists(atPath: path) { args += ["--bind", path, path] }
        }
        var readBound: Set<String> = bound
        for extra in extraReadablePaths {
            let path = extra.standardizedFileURL.resolvingSymlinksInPath().path
            if readBound.insert(path).inserted, FileManager.default.fileExists(atPath: path) {
                args += ["--ro-bind", path, path]
            }
        }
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
        let gitDir = workspace.resolvingPath(target).resolvingSymlinksInPath()
        var mounts: [URL] = []
        let commondirFile = gitDir.appendingPathComponent("commondir")
        if let rel = try? String(contentsOf: commondirFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
            !rel.isEmpty
        {
            let commonDir = gitDir.resolvingPath(rel).resolvingSymlinksInPath()
            mounts.append(commonDir)
            if !gitDir.path.hasPrefix(commonDir.path + "/") && gitDir.path != commonDir.path { mounts.append(gitDir) }
        } else {
            mounts.append(gitDir)
        }
        return mounts
    }

    static func containerUser(forUID uid: UInt32, gid: UInt32) -> String? { uid == 0 ? nil : "\(uid):\(gid)" }

    static func defaultContainerUser() -> String? {
        #if os(Linux)
            return containerUser(forUID: UInt32(getuid()), gid: UInt32(getgid()))
        #else
            return nil
        #endif
    }

    static func containerArguments(
        executable: String, arguments: [String], workspace: URL, image: String, denyNetwork: Bool = false,
        extraMounts: [(host: URL, container: String)] = [], forwardedEnv: [String] = [], pidsLimit: Int? = 256,
        memory: String? = nil, cpus: String? = nil, user: String? = defaultContainerUser()
    ) -> [String] {
        let resolvedWorkspace = workspace.standardizedFileURL.resolvingSymlinksInPath().path
        var args = [
            "run", "--rm", "-i", "--cap-drop=ALL", "--security-opt=no-new-privileges", "--read-only", "--tmpfs", "/tmp", "-v",
            "\(resolvedWorkspace):/workspace", "-w", "/workspace",
        ]
        if let user, !user.isEmpty { args += ["--user", user] }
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

    static var isLocalSandboxAvailable: Bool {
        #if os(macOS)
            return FileManager.default.isExecutableFile(atPath: "/usr/bin/sandbox-exec")
        #elseif os(Linux)
            return findExecutable(named: "bwrap") != nil
        #else
            return false
        #endif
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
        extraReadablePaths: [URL] = [], allowTempDirectory: Bool = true, deniedReadPaths: [URL]? = nil,
        denyNetwork: Bool = false, containerImage: String? = nil, containerMounts: [(host: URL, container: String)] = [],
        forwardedEnv: [String]? = nil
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
            let configuredWritable = try validateWritablePaths(ExecutionContext.sandboxWritablePaths)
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
                        extraReadablePaths: extraReadablePaths, allowTempDirectory: allowTempDirectory,
                        deniedReadPaths: readDenylist, denyNetwork: blockNetwork)
                )
            #else
                throw AgentError.message("Workspace sandbox is not supported on this platform")
            #endif
        }
    }
}
