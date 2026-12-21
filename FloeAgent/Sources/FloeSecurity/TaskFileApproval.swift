// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeCore
import FloeModels

/// Evaluated only by a host which has installed recoverable workspace operations.
/// Never infer that capability from tool arguments or model-generated metadata.
public enum TaskFileApproval {
    public enum Route: Equatable { case routine, confirm, standard }

    public static func route(_ action: ProposedAction) -> Route {
        guard let context = action.trustedContext, context.taskAutomation == true,
              case .local = action.toolCall.scope, case .local = action.hostAndPathScope,
              let args = action.argumentObject else { return .standard }
        let name = action.toolCall.toolName
        if name == "studio.library" {
            switch args["action"] as? String {
            case "list", "detail", "recentlyDeleted": return .routine
            case "permanentlyDelete", "delete": return .confirm
            default: return .standard
            }
        }
        if name == "environment.startLinux", args.isEmpty, context.environmentClass == .localLinuxVM {
            return .routine
        }
        if name == "workspace.writeFile", context.remoteWriteIdentity != nil {
            return .routine
        }
        if name == "workspace.deleteFile" {
            guard let verified = context.removalDigests, !verified.isEmpty,
                  let paths = removalPaths(args), Set(paths) == Set(verified.keys) else { return .confirm }
            return .routine
        }
        let fields: [String]
        switch name {
        case "network.download":
            guard args["localNetwork"] as? Bool != true, args["overwrite"] as? Bool != true,
                  let urlString = args["url"] as? String, let url = URL(string: urlString),
                  url.scheme?.lowercased() == "https", url.host != nil, url.user == nil, url.password == nil
            else { return .confirm }
            // URLDownloadTool still enforces public endpoint and redirect checks.
            fields = ["destination"]
        case "workspace.moveFile", "workspace.copyFile": fields = ["from", "to"]
        case "workspace.createFile", "workspace.writeFile", "workspace.applyPatch",
             "workspace.replaceText", "workspace.appendFile", "workspace.createDirectory",
             "workspace.readFile": fields = ["path"]
        case "workspace.archive":
            switch args["action"] as? String {
            case "list": fields = ["source"]
            case "create": fields = ["source", "destinationFile"]
            case "extract": fields = ["source", args["destinationDir"] == nil ? "destinationFile" : "destinationDir"]
            default: return .standard
            }
        default: return .standard
        }

        guard let root = context.workspaceRootPath, root.hasPrefix("/"), root != "/",
              args["paths"] == nil, args["scope"] == nil || args["scope"] as? String == "local",
              action.riskLabels.isDisjoint(with: ["accessesCredentials", "sendsDataToProvider",
                                                    "executesRemoteCommand", "modifiesRemoteSystem"]) else { return .confirm }
        for key in fields + ["sourcePath", "destinationDir", "destinationFile"].filter({ args[$0] != nil }) {
            guard let path = args[key] as? String, localPath(path, root: root) else { return .confirm }
            if name != "workspace.readFile", key != "sourcePath", key != "source",
               RepositoryBoundaryDetector.classify(path: root + "/" + path) != .outsideWorktree {
                return .standard
            }
        }
        return .routine
    }

    /// Generic project access does not grant a remote mount. Require an
    /// explicit path under that mount and a previously observed content hash.
    public static func remoteWriteIdentity(for call: ToolCall, mounts: [String: String],
                                           allowedPaths: [String]) -> String? {
        guard call.toolName == "workspace.writeFile", case .local = call.scope,
              !mounts.isEmpty, !allowedPaths.isEmpty,
              let args = try? JSONSerialization.jsonObject(with: call.argumentsJSON) as? [String: Any],
              let path = args["path"] as? String, args["content"] is String, args["sourcePath"] == nil,
              args["scope"] == nil || args["scope"] as? String == "local",
              let digest = args["expectedSHA256"] as? String, digest.utf8.count == 64,
              digest.allSatisfy(\.isHexDigit) else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count > 2, parts.first == "Network", !parts[1].isEmpty,
              safeRelativePath(parts.dropFirst().joined(separator: "/")),
              !path.contains("%"), !path.contains("?"), !path.contains("#") else { return nil }
        let mount = "Network/" + parts[1]
        guard allowedPaths.contains(where: {
            ($0 == mount || $0.hasPrefix(mount + "/")) && (path == $0 || path.hasPrefix($0 + "/"))
        }) else { return nil }
        return mounts[String(mount)]
    }

    private static func removalPaths(_ args: [String: Any]) -> [String]? {
        guard args["recursive"] as? Bool != true,
              args["scope"] == nil || args["scope"] as? String == "local" else { return nil }
        if let path = args["path"] as? String, args["paths"] == nil { return [path] }
        guard args["path"] == nil, let paths = args["paths"] as? [String],
              !paths.isEmpty, Set(paths).count == paths.count else { return nil }
        return paths
    }

    /// A user naming one exact file, or run-owned creations whose content is
    /// still identical. Lists of pre-existing files never qualify.
    public static func removalProof(for call: ToolCall, rootURL: URL, allowedPaths: [String],
                                    request: String, created: [String: String]) -> [String: String]? {
        guard case .local = call.scope, call.toolName == "workspace.deleteFile",
              let args = try? JSONSerialization.jsonObject(with: call.argumentsJSON) as? [String: Any],
              let paths = removalPaths(args) else { return nil }
        let root = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
        let instruction = request.trimmingCharacters(in: .whitespacesAndNewlines)
        var versions = [String: String]()
        for path in paths {
            guard localPath(path, root: root),
                  RepositoryBoundaryDetector.classify(path: root + "/" + path) == .outsideWorktree,
                  allowedPaths.isEmpty || allowedPaths.contains(where: {
                      $0 == "." || path == $0 || path.hasPrefix($0 + "/")
                  }) else { return nil }
            let explicit = paths.count == 1 && ["删除", "删除 ", "删除文件 ", "请删除", "请删除 ", "delete ", "remove "].contains {
                instruction == $0 + path || instruction == $0 + "\"" + path + "\""
            }
            guard explicit || created[path] != nil else { return nil }
            let url = URL(fileURLWithPath: root).appendingPathComponent(path)
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink == false,
                  let digest = try? FloeDigest.sha256Hex(ofFileAt: url, isCancelled: { Task.isCancelled }),
                  explicit || created[path] == digest else { return nil }
            versions[path] = digest
        }
        return versions
    }

    private static func safeRelativePath(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path == path.trimmingCharacters(in: .whitespacesAndNewlines), !path.hasPrefix("~"),
              !path.contains("\\"), !path.contains("\0"), !path.contains("\n"),
              let first = parts.first, !["network", "cloud", "mounts"].contains(first.lowercased()),
              !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." ||
                  [".git", ".ssh", ".gnupg", ".env", ".floe"].contains($0.lowercased()) }) else { return false }
        return true
    }

    static func localPath(_ path: String, root: String) -> Bool {
        guard safeRelativePath(path) else { return false }
        let candidate = URL(fileURLWithPath: root).appendingPathComponent(path)
        return candidate.resolvingSymlinksInPath().standardizedFileURL.path == root + "/" + path
    }

    /// Only a bounded decision may be remembered. Never generalize permission for
    /// command execution, credentials, external effects or deletion.
    private static func routeIsReusable(_ call: ToolCall) -> Bool {
        guard let args = try? JSONSerialization.jsonObject(with: call.argumentsJSON) as? [String: Any] else { return false }
        if call.toolName.hasPrefix("workspace.") {
            for key in ["path", "from", "to", "source", "sourcePath", "destinationDir", "destinationFile"] {
                if let path = args[key] as? String,
                   !safeRelativePath(path) { return false }
            }
        }
        return true
    }

    public static func canRemember(_ call: ToolCall, risks: Set<String>) -> Bool {
        guard case .local = call.scope, routeIsReusable(call), risks.isSubset(of: ["readsFiles", "writesFiles"]),
              !["workspace.deleteFile", "studio.library", "jobs.submit"].contains(call.toolName),
              !call.toolName.hasPrefix("document.pdf."),
              !call.toolName.hasPrefix("ssh."), !call.toolName.hasPrefix("shell."),
              !call.toolName.hasPrefix("exec.") else { return false }
        return true
    }
}
