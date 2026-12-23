#if canImport(SwiftUI) && canImport(UIKit)
import Foundation
import SwiftUI
import Combine
import FloeCore
import FloeGit
import FloeSkills
import FloePersistence
import FloeSSH

/// Pure workspace-identity decision used by both the pinned source-control
/// pane (rendering/lock) and the mutation guard inside `perform(pinnedRoot:)`.
/// A nil pin means "follow the bound workspace" (the inspector behavior);
/// a non-nil pin matches only the exact standardized
/// workspace root — discovering a repository above the workspace does not
/// change which workspace owns the pane.
enum SourceControlRootIdentity {
    static func matches(current: URL?, pinned: URL?) -> Bool {
        guard let pinned else { return true }
        guard let current, current.isFileURL, pinned.isFileURL else { return false }
        // Resolving ".." can add a trailing slash. Both identities are directory URLs.
        return current.standardizedFileURL.appendingPathComponent("", isDirectory: true)
            == pinned.standardizedFileURL.appendingPathComponent("", isDirectory: true)
    }
}

/// Immutable anonymous transport for the trusted public curated Skill Hub
/// (`CuratedSkillHub.owner`/`repository`). When the connector is asked
/// WITHOUT a credential for exactly that repository, commit resolution and
/// pinned file reads move off the anonymous GitHub JSON API (HTTP 403 once
/// the shared per-IP quota is exhausted) onto the public immutable
/// equivalents: the repository's Atom commit feed resolves `main` to one
/// 40-hex commit, and pinned files are read from `raw.githubusercontent.com`
/// at that exact commit. Private, external and credential-connector
/// requests, other repositories, other mutable refs and every
/// package/feed/signature verification keep the caller's existing API
/// behavior. Only the byte source changes here: the published commit,
/// signature, digest and grant checks remain the authority, and no
/// credential is ever attached to these public endpoints.
enum SkillHubPublicTransport {
    static let commitTagPrefix = "tag:github.com,2008:Grit::Commit/"

    /// Canonical immutable GitHub commit object ID: exactly 40 lowercase hex
    /// ASCII bytes, matching the production publication-commit gate.
    static func isCanonicalCommit(_ ref: String) -> Bool {
        ref.utf8.count == 40 && ref.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102)
        }
    }

    /// True only for the exact curated Hub identity WITHOUT a connector
    /// credential at a ref this route can serve immutably (`main` or a
    /// pinned commit). Everything else keeps the caller's existing path.
    static func isPublicHubRoute(owner: String, repository: String, ref: String, usesConnectorCredential: Bool) -> Bool {
        guard !usesConnectorCredential,
              owner == CuratedSkillHub.owner,
              repository == CuratedSkillHub.repository else { return false }
        return ref == "main" || isCanonicalCommit(ref)
    }

    /// The exact action of a selected public route. nil means the request is
    /// not on this route and keeps the caller's existing behavior;
    /// `.rejected` means it selected the official anonymous route but is not
    /// an immutable file request — it is refused here instead of falling
    /// back to any mutable or legacy byte source.
    enum PublicHubAction: Equatable {
        case localCommitResolution(Data)
        case atomFeed(URL)
        case pinnedFile(URL)
        case rejected(String)
    }

    static func action(owner: String, repository: String, ref: String, path: String?,
                       usesConnectorCredential: Bool) -> PublicHubAction? {
        guard isPublicHubRoute(owner: owner, repository: repository, ref: ref,
                               usesConnectorCredential: usesConnectorCredential) else { return nil }
        if let path {
            guard isCanonicalCommit(ref) else {
                return .rejected(
                    "GitHub skill source pins files to an immutable commit; a mutable ref is never read through this route")
            }
            guard let url = rawFileURL(owner: owner, repository: repository, commit: ref, path: path) else {
                return .rejected("GitHub skill source path is not a safe immutable repository file path")
            }
            return .pinnedFile(url)
        }
        if let data = localCommitResolutionData(ref: ref) { return .localCommitResolution(data) }
        guard let url = mainAtomURL(owner: owner, repository: repository) else {
            return .rejected("GitHub skill source has no public commit feed for this repository")
        }
        return .atomFeed(url)
    }

    /// `{"sha":"<pinned>"}` commit-resolution bytes for an already-pinned
    /// commit: resolving a pinned publication never needs the network.
    static func localCommitResolutionData(ref: String) -> Data? {
        guard isCanonicalCommit(ref) else { return nil }
        return commitResolutionData(sha: ref)
    }

    /// Separate from generic GitHub connectors. Only public, signed built-in
    /// skill updates may read these paths through anonymous mirror routes.
    static func builtinAction(owner: String, repository: String, ref: String, path: String?,
                              usesConnectorCredential: Bool) -> PublicHubAction? {
        guard !usesConnectorCredential, owner == OfficialSkillHub.owner,
              repository == OfficialSkillHub.repository else { return nil }
        if let path {
            guard SkillHubMirrorTransport.isBuiltinFile(path) else { return nil }
            guard isCanonicalCommit(ref),
                  let url = URL(string: "https://raw.githubusercontent.com/\(owner)/\(repository)/\(ref)/\(path)") else {
                return .rejected("Expected an immutable built-in catalog revision.")
            }
            return .pinnedFile(url)
        }
        if let data = localCommitResolutionData(ref: ref) { return .localCommitResolution(data) }
        guard ref == "main", let url = URL(string: "https://github.com/\(owner)/\(repository)/commits/main.atom") else { return nil }
        return .atomFeed(url)
    }

    /// The exact commit-resolution JSON shape the existing callers decode
    /// (`struct Commit: Decodable { let sha: String }`), centralized so the
    /// local and Atom paths stay byte-identical.
    static func commitResolutionData(sha: String) -> Data {
        (try? JSONSerialization.data(withJSONObject: ["sha": sha])) ?? Data("{\"sha\":\"\(sha)\"}".utf8)
    }

    /// The exact repository's Atom commit feed. Identity is not interpolated
    /// from caller input beyond the hub constants; `main` is the only ref
    /// this feed resolves.
    static func mainAtomURL(owner: String, repository: String) -> URL? {
        guard owner == CuratedSkillHub.owner, repository == CuratedSkillHub.repository else { return nil }
        return URL(string: "https://github.com/\(owner)/\(repository)/commits/main.atom")
    }

    /// Immutable raw-file URL at a pinned commit. Only safe relative paths
    /// are accepted: non-empty unreserved segments, no dot segments, no
    /// backslash, percent, query or fragment bytes, no leading slash. No
    /// `main`-branch file URL is ever constructed here.
    static func rawFileURL(owner: String, repository: String, commit: String, path: String) -> URL? {
        guard owner == CuratedSkillHub.owner, repository == CuratedSkillHub.repository,
              isCanonicalCommit(commit), !path.isEmpty, !path.hasPrefix("/"),
              !path.contains("\\"), !path.contains("%"), !path.contains("?"), !path.contains("#")
        else { return nil }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~+")
        for segment in segments {
            guard !segment.isEmpty, segment != ".", segment != "..",
                  segment.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        }
        let encoding = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")
        let encoded = segments.compactMap { String($0).addingPercentEncoding(withAllowedCharacters: encoding) }
        guard encoded.count == segments.count else { return nil }
        return URL(string: "https://raw.githubusercontent.com/\(owner)/\(repository)/\(commit)/"
            + encoded.joined(separator: "/"))
    }

    /// Anonymous request for one public Hub endpoint: fixed user agent,
    /// bounded timeout, and structurally no Authorization header.
    static func publicRequest(url: URL, accept: String?) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        if let accept { request.setValue(accept, forHTTPHeaderField: "Accept") }
        request.setValue("FloeAgent", forHTTPHeaderField: "User-Agent")
        return request
    }

    /// First Atom entry → canonical commit SHA, cross-checked against that
    /// entry's own commit link so the feed-level id, a different repository's
    /// entry or a mismatched link is never accepted as a commit. External
    /// entity declarations are rejected before parsing, and the parser never
    /// resolves external resources.
    static func commitSHA(fromAtom data: Data, owner: String, repository: String) throws -> String {
        let maximumBytes = SkillHubTransportBudget.maximumBytes(owner: owner, repository: repository, path: nil)
        guard !data.isEmpty, data.count <= maximumBytes else {
            throw FloeError.syncUnavailable(
                "GitHub skill source unavailable: the public Hub commit feed is empty or exceeds its byte bound.")
        }
        // The public feed is UTF-8: refuse NUL bytes and any non-UTF-8
        // encoding up front so an encoded DTD can never slip past the
        // declaration scan below. XMLParser also aborts on every DTD
        // declaration kind independently of this byte-level check.
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil else {
            throw FloeError.syncUnavailable(
                "GitHub skill source unavailable: the public Hub commit feed is not plain UTF-8.")
        }
        var lowered = [UInt8](data)
        for index in lowered.indices where (65...90).contains(lowered[index]) { lowered[index] += 32 }
        guard !containsSequence(lowered, Array("<!doctype".utf8)),
              !containsSequence(lowered, Array("<!entity".utf8)) else {
            throw FloeError.syncUnavailable(
                "GitHub skill source unavailable: the public Hub commit feed declares external entities.")
        }
        let collector = AtomCommitCollector()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = collector
        guard parser.parse(), !collector.sawDTDDeclaration, collector.rootIsFeed,
              let entryID = collector.firstEntryID?.trimmingCharacters(in: .whitespacesAndNewlines),
              let entryLink = collector.firstEntryLink,
              entryID.hasPrefix(commitTagPrefix) else {
            throw FloeError.syncUnavailable(
                "GitHub skill source unavailable: the public Hub commit feed did not yield one immutable commit.")
        }
        let sha = String(entryID.dropFirst(commitTagPrefix.count))
        guard isCanonicalCommit(sha),
              entryLink == "https://github.com/\(owner)/\(repository)/commit/\(sha)" else {
            throw FloeError.syncUnavailable(
                "GitHub skill source unavailable: the public Hub commit feed entry is not the trusted repository's commit.")
        }
        return sha
    }

    private static func containsSequence(_ haystack: [UInt8], _ needle: [UInt8]) -> Bool {
        guard needle.count <= haystack.count else { return false }
        var start = 0
        while start <= haystack.count - needle.count {
            var offset = 0
            while offset < needle.count, haystack[start + offset] == needle[offset] { offset += 1 }
            if offset == needle.count { return true }
            start += 1
        }
        return false
    }

    /// Minimal Atom delegate: root identity, the FIRST entry's id and link,
    /// and nothing else. Later entries can never override the first.
    private final class AtomCommitCollector: NSObject, XMLParserDelegate {
        var rootIsFeed = false
        var firstEntryID: String?
        var firstEntryLink: String?
        /// Set by any DTD declaration callback. Whatever the document
        /// encoding, XMLParser decodes before reporting these, so a DTD is
        /// refused here even if it evaded the raw byte scan.
        private(set) var sawDTDDeclaration = false
        private var depth = 0
        private var inFirstEntry = false
        private var sawFirstEntry = false
        private var capturingID = false
        private var idText = ""

        private func rejectDTD(_ parser: XMLParser) {
            sawDTDDeclaration = true
            parser.abortParsing()
        }

        func parser(_ parser: XMLParser, foundElementDeclarationWithName elementName: String, model: String) {
            rejectDTD(parser)
        }

        func parser(_ parser: XMLParser, foundAttributeDeclarationWithName attributeName: String,
                    forElement elementName: String, type: String?, defaultValue: String?) {
            rejectDTD(parser)
        }

        func parser(_ parser: XMLParser, foundNotationDeclarationWithName name: String,
                    publicID: String?, systemID: String?) {
            rejectDTD(parser)
        }

        func parser(_ parser: XMLParser, foundUnparsedEntityDeclarationWithName name: String,
                    publicID: String?, systemID: String?, notationName: String?) {
            rejectDTD(parser)
        }

        func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
            rejectDTD(parser)
        }

        func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String,
                    publicID: String?, systemID: String?) {
            rejectDTD(parser)
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String]) {
            let elementDepth = depth + 1
            if elementDepth == 1 { rootIsFeed = elementName == "feed" }
            if elementDepth == 2, elementName == "entry", !sawFirstEntry {
                sawFirstEntry = true
                inFirstEntry = true
            }
            if inFirstEntry, elementDepth == 3 {
                if elementName == "id", firstEntryID == nil {
                    capturingID = true
                    idText = ""
                } else if elementName == "link", firstEntryLink == nil {
                    firstEntryLink = attributeDict["href"]
                }
            }
            depth = elementDepth
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if capturingID { idText += string }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?) {
            if capturingID, depth == 3, elementName == "id" {
                firstEntryID = idText
                capturingID = false
            }
            if depth == 2, elementName == "entry" { inFirstEntry = false }
            depth -= 1
        }
    }
}

@MainActor
final class SourceControlCenter: ObservableObject {
    @Published private(set) var historyEntries: [GitCommitSummary] = []
    @Published private(set) var historyNextOffset: Int?
    @Published private(set) var historyBusy = false
    private var historyRequestID: UUID?
    private var historyHeadOID: String?
    private var historyWorkspaceRoot: URL?
    @Published private(set) var snapshot = GitRepositorySnapshot(isRepository: false)
    /// The discovered Git repository root (an ancestor of the workspace root
    /// when the workspace is nested inside a repository or a worktree). All
    /// stage/commit/diff operations target this root; nil when the workspace
    /// is not a repository.
    @Published private(set) var repositoryRoot: URL?
    @Published private(set) var account: GitHubAccount?
    @Published private(set) var repositories: [GitHubRepository] = []
    @Published private(set) var deviceAuthorization: GitHubDeviceAuthorization?
    @Published private(set) var isBusy = false
    @Published var errorMessage: String?
    @Published private(set) var transferProgress: GitRemoteProgress?
    @Published private(set) var remoteDescriptors: [GitRemoteDescriptor] = []
    @Published var selectedRemoteName = "origin"
    @Published private(set) var activeTrustID: String?
    @Published private(set) var lastCloneRecovery: URL?
    private var repositoryWorkspaceRoot: URL?
    private var workspaceObserver: AnyCancellable?
    private var operationLease: SourceControlOperationLease?
    private var operationTask: Task<Void, Error>?
    private var progressTask: Task<Void, Never>?
    var credentialResolver: GitRemoteCredentialResolver { environment.gitRemoteCredentials }


    unowned let environment: AppEnvironment
    /// The workspace that owns this source-control surface. Settings file
    /// browsing uses an isolated WorkspaceCenter, while chat uses the global
    /// center; resolving Git against a different center falsely locks a valid
    /// pinned IDE and could otherwise target the wrong repository.
    private unowned let workspaceCenter: WorkspaceCenter
    let git = LocalGitService.shared
    let github = GitHubService()
    let credentials = GitHubCredentialStore()
    private var deviceLoginTask: Task<Void, Never>?
    /// NotificationCenter's opaque token is non-Sendable. Its wrapper owns
    /// removal on deallocation without reading actor state from `deinit`.
    private final class RepositoryObserverToken: @unchecked Sendable {
        let value: NSObjectProtocol
        init(_ value: NSObjectProtocol) { self.value = value }
        deinit { NotificationCenter.default.removeObserver(value) }
    }
    private var repositoryChangeObserver: RepositoryObserverToken?

    init(environment: AppEnvironment, workspaceCenter: WorkspaceCenter? = nil) {
        self.environment = environment
        self.workspaceCenter = workspaceCenter ?? environment.workspaceCenter
        observeRepositoryChanges()
        workspaceObserver = self.workspaceCenter.$currentWorkspace.map { $0?.id }.removeDuplicates().dropFirst().sink { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.cancelOperation()
                self.refreshGeneration &+= 1
                self.clearRepositoryState()
                await self.refreshRepository()
            }
        }
    }

    /// Every host-side Git mutation (agent `git.*` tools, guest-triggered
    /// changes recorded by the host service, this center's own buttons) posts
    /// `floeGitRepositoryDidChange`; a mounted source-control pane therefore
    /// shows a newly initialized repository, new staged files and new commits
    /// immediately instead of waiting for a manual refresh or a remount.
    private func observeRepositoryChanges() {
        repositoryChangeObserver = RepositoryObserverToken(NotificationCenter.default.addObserver(
            forName: .floeGitRepositoryDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let root = notification.userInfo?[GitRepositoryChange.rootKey] as? URL else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.changedRootAffectsActiveWorkspace(root) else { return }
                await self.refreshRepository()
            }
        })
    }

    /// True when a mutation under `changed` can change what the active
    /// workspace's source-control pane shows: the changed tree is the active
    /// workspace root, contains it (repository root above the workspace), is
    /// inside it, or is the repository root currently displayed.
    private func changedRootAffectsActiveWorkspace(_ changed: URL) -> Bool {
        let changedPath = changed.standardizedFileURL.path
        if let repositoryRoot, repositoryRoot.standardizedFileURL.path == changedPath { return true }
        guard let active = workspaceCenter.currentRootURL?.standardizedFileURL.path else {
            return false
        }
        if changedPath == active { return true }
        if active.hasPrefix(changedPath + "/") { return true }
        if changedPath.hasPrefix(active + "/") { return true }
        return false
    }

    /// Re-reads the repository state when the app becomes active again: guest
    /// git (apt-installed inside Linux) writes through 9p and cannot post a
    /// host notification, so returning to the app is the bounded moment to
    /// pick those changes up.
    func refreshOnForeground() async {
        await refreshRepository()
    }

    var isGitHubConnected: Bool { account != nil }
    var isDeviceLoginPending: Bool { deviceAuthorization != nil }

    /// The workspace root this center currently resolves its
    /// repository operations to. A host that pins a pane to a specific
    /// workspace compares this to its pinned root before allowing writes.
    var currentWorkspaceRoot: URL? { workspaceCenter.currentRootURL }

    /// The observed workspace center a pinned pane needs to redraw on an
    /// A→B workspace switch.
    var boundWorkspaceCenter: WorkspaceCenter { workspaceCenter }
    /// True when the discovered repository root is an ancestor of the
    /// workspace root (a workspace nested inside a repository, or a linked
    /// worktree). The view surfaces the real root in that case.
    var isNestedRepository: Bool {
        guard let repositoryRoot else { return false }
        return repositoryRoot.standardizedFileURL
            != workspaceCenter.currentRootURL?.standardizedFileURL
    }

    /// Skill updates use the existing connector credential without exposing it
    /// to the model, package, upgrade journal, or redirect destination.
    ///
    /// The anonymous route for the trusted curated Hub never touches the
    /// shared-quota JSON API: `main` resolves through the repository's Atom
    /// commit feed, an already-pinned 40-hex commit resolves locally, and
    /// pinned files read from `raw.githubusercontent.com` at that exact
    /// commit. Credentialed, private, external and other-ref requests keep
    /// the original API behavior below.
    func skillRepositoryData(owner: String, repository: String, ref: String, path: String?, usesConnectorCredential: Bool = true,
        verifiedPackage: CuratedSkillHub.PackageDownloadAuthorization? = nil) async throws -> Data {
        try Task.checkCancellation()
        let byteBudget = try SkillHubTransportBudget.maximumBytes(owner: owner, repository: repository,
            ref: ref, path: path, verifiedPackage: verifiedPackage)
        let route = SkillHubPublicTransport.action(owner: owner, repository: repository, ref: ref, path: path,
                                                    usesConnectorCredential: usesConnectorCredential)
            ?? SkillHubPublicTransport.builtinAction(owner: owner, repository: repository, ref: ref, path: path,
                                                     usesConnectorCredential: usesConnectorCredential)
        switch route {
        case .localCommitResolution(let data):
            return data
        case .atomFeed(let url):
            let atom = try await fetchPublicHubBounded(
                url: url, accept: "application/atom+xml", policyStore: environment.githubTransportMirrors,
                maximumBytes: SkillHubTransportBudget.maximumBytes(owner: owner, repository: repository, path: nil),
                diagnostic: "GitHub skill source unavailable for the public curated Hub commit feed")
            try Task.checkCancellation()
            let commit = try SkillHubPublicTransport.commitSHA(fromAtom: atom, owner: owner, repository: repository)
            return SkillHubPublicTransport.commitResolutionData(sha: commit)
        case .pinnedFile(let url):
            return try await fetchPublicHubBounded(
                url: url, accept: nil, policyStore: environment.githubTransportMirrors,
                maximumBytes: byteBudget,
                diagnostic: "GitHub skill source unavailable for the public curated Hub pinned file")
        case .rejected(let reason):
            throw FloeError.validationFailed(reason)
        case nil:
            break
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.~"))
        func encoded(_ value: String) -> String { value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }
        var components = URLComponents(string: "https://api.github.com")!
        if let path {
            components.percentEncodedPath = "/repos/\(encoded(owner))/\(encoded(repository))/contents/" + path.split(separator: "/").map { encoded(String($0)) }.joined(separator: "/")
            components.queryItems = [URLQueryItem(name: "ref", value: ref)]
        } else {
            components.percentEncodedPath = "/repos/\(encoded(owner))/\(encoded(repository))/commits/\(encoded(ref))"
        }
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 30
        request.setValue(path == nil ? "application/vnd.github+json" : "application/vnd.github.raw+json", forHTTPHeaderField: "Accept")
        request.setValue("FloeAgent", forHTTPHeaderField: "User-Agent")
        if usesConnectorCredential, let token = try credentials.token() { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return try await fetchBounded(
            request: request,
            maximumBytes: byteBudget,
            diagnostic: "GitHub skill source unavailable. Check the repository, ref, path and connector access")
    }

    /// Anonymous official Hub only. Signed bytes are returned to the existing
    /// verification chain; a content failure never initiates another route.
    private nonisolated func fetchPublicHubBounded(
        url: URL, accept: String?, policyStore: GitHubTransportMirrorPolicyStore,
        maximumBytes: Int, diagnostic: String
    ) async throws -> Data {
        let policy = await policyStore.policyRefreshingIfNeeded {
            try await Self.downloadGitHubTransportManifest()
        }
        return try await SkillHubMirrorTransport.load(url, roles: policy.roles) { target in
            try await SkillGitHubDataRequest(
                maximumBytes: maximumBytes, diagnostic: diagnostic,
                classifyAvailability: true
            ).load(SkillHubPublicTransport.publicRequest(url: target, accept: accept))
        }
    }

    /// One immutable discovery snapshot, using compiled routes only. It
    /// never calls the policy store and cannot recursively trust a mirror.
    nonisolated static func downloadGitHubTransportManifest() async throws
        -> GitHubTransportMirrorPolicyStore.Downloaded {
        guard let atomURL = SkillHubPublicTransport.mainAtomURL(
            owner: CuratedSkillHub.owner, repository: CuratedSkillHub.repository) else {
            throw GitHubTransportManifestFailure.unavailable
        }
        let atom = try await SkillHubMirrorTransport.load(atomURL) { target in
            try await SkillGitHubDataRequest(maximumBytes: 2_097_152,
                diagnostic: "Skill Hub transport list unavailable", classifyAvailability: true)
                .load(SkillHubPublicTransport.publicRequest(url: target, accept: "application/atom+xml"))
        }
        try Task.checkCancellation()
        let commit = try SkillHubPublicTransport.commitSHA(fromAtom: atom,
            owner: CuratedSkillHub.owner, repository: CuratedSkillHub.repository)
        func fetch(_ path: String, maximumBytes: Int) async throws -> Data {
            guard let url = SkillHubPublicTransport.rawFileURL(owner: CuratedSkillHub.owner,
                repository: CuratedSkillHub.repository, commit: commit, path: path) else {
                throw GitHubTransportManifestFailure.unavailable
            }
            return try await SkillHubMirrorTransport.load(url) { target in
                try await SkillGitHubDataRequest(maximumBytes: maximumBytes,
                    diagnostic: "Skill Hub transport list unavailable", classifyAvailability: true)
                    .load(SkillHubPublicTransport.publicRequest(url: target, accept: nil))
            }
        }
        async let payload = fetch(GitHubTransportMirrorManifest.payloadPath,
                                  maximumBytes: GitHubTransportMirrorManifest.maximumPayloadBytes)
        async let signature = fetch(GitHubTransportMirrorManifest.signaturePath,
                                    maximumBytes: GitHubTransportMirrorManifest.maximumSignatureBytes)
        return try await .init(payload: payload, signature: signature)
    }

    /// The delegate appends network chunks off the main actor. Iterating
    /// AsyncBytes here used to hop actors for every byte of multi-MiB engines,
    /// allowing a healthy transfer to exceed its request timeout.
    private nonisolated func fetchBounded(request: URLRequest, maximumBytes: Int, diagnostic: String) async throws -> Data {
        try await SkillGitHubDataRequest(maximumBytes: maximumBytes, diagnostic: diagnostic).load(request)
    }

    private var githubOAuthClientID: String? {
        guard let value = Bundle.main.object(
            forInfoDictionaryKey: "FLOEGitHubOAuthClientID"
        ) as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.hasPrefix("$(") ? nil : trimmed
    }

    func perform(_ operation: @escaping @MainActor () async throws -> Void) async {
        await perform(pinnedRoot: nil, operation)
    }

    /// Runs a UI mutation with a workspace-identity guard. A pane that is
    /// pinned to the workspace it was opened for passes that root; if the
    /// global current workspace has since switched (an async A→B change the
    /// disabled button alone cannot cover), the operation is refused before
    /// any Git service call and a bilingual error is recorded.
    func perform(
        pinnedRoot: URL?,
        _ operation: @escaping @MainActor () async throws -> Void
    ) async {
        guard SourceControlRootIdentity.matches(current: currentWorkspaceRoot, pinned: pinnedRoot) else {
            errorMessage = IDELanguageRunText.t("工作区已切换，请重新打开源码管理。", "The workspace switched. Reopen source control.")
            return
        }
        guard !isBusy, operationTask == nil else { return }
        if snapshot.isRepository && repositoryWorkspaceRoot?.standardizedFileURL != currentWorkspaceRoot?.standardizedFileURL {
            await refreshRepository(); return
        }
        let lease = SourceControlOperationLease(workspaceRoot: currentWorkspaceRoot,
            repositoryRoot: repositoryWorkspaceRoot == currentWorkspaceRoot ? repositoryRoot : nil, workspaceID: workspaceCenter.currentWorkspace?.id)
        operationLease = lease; isBusy = true; transferProgress = nil
        // Admission and identity are installed before the first await.
        let worker = Task { @MainActor in try lease.check(); try await operation() }
        operationTask = worker
        progressTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                if let value = lease.takeProgress(), self?.operationLease?.id == lease.id {
                    self?.transferProgress = value
                }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
        }
        defer {
            // Keep the security scope until the actual native worker unwinds.
            if operationLease?.id == lease.id {
                progressTask?.cancel(); progressTask = nil
                operationTask = nil; operationLease = nil; transferProgress = nil; isBusy = false
            }
        }
        do {
            try await withTaskCancellationHandler { try await worker.value } onCancel: { lease.cancel(); worker.cancel() }
            guard lease.matches(root: currentWorkspaceRoot, workspaceID: workspaceCenter.currentWorkspace?.id) else { return }
            errorMessage = nil
        } catch {
            guard lease.matches(root: currentWorkspaceRoot, workspaceID: workspaceCenter.currentWorkspace?.id) else { return }
            if error is CancellationError || (error as? GitRemoteFailure) == .cancelled { return }
            if let recovery = error as? GitCloneRecoveryError { lastCloneRecovery = recovery.recoveryDirectory }
            errorMessage = SecretRedactor.redact(error.localizedDescription)
        }
    }
    func cancelOperation() {
        operationLease?.cancel(); operationTask?.cancel()
    }
    private func checkOperationOrigin(_ lease: SourceControlOperationLease) throws {
        try lease.check()
        guard lease.matches(root: currentWorkspaceRoot, workspaceID: workspaceCenter.currentWorkspace?.id) else {
            lease.cancel(); throw CancellationError()
        }
    }
    private func currentLease() throws -> SourceControlOperationLease {
        if let operationLease { try checkOperationOrigin(operationLease); return operationLease }
        return SourceControlOperationLease(workspaceRoot: currentWorkspaceRoot, repositoryRoot: repositoryWorkspaceRoot == currentWorkspaceRoot ? repositoryRoot : nil,
            workspaceID: workspaceCenter.currentWorkspace?.id)
    }

    /// Exact-identity check used both by the pinned pane's rendering and by
    /// the mutation guard: only the standardized workspace root itself
    /// matches (a nested repository's discovered root is handled by the
    /// mutation methods, never by weakening which workspace owns the pane).
    func rootMatchesPinned(_ root: URL) -> Bool {
        SourceControlRootIdentity.matches(current: currentWorkspaceRoot, pinned: root)
    }

    func loadConnection(reportErrors: Bool = true) async {
        do {
            guard let token = try credentials.token() else {
                account = nil
                repositories = []
                return
            }
            let loadedAccount = try await github.account(token: token)
            account = loadedAccount
            repositories = try await github.repositories(token: token)
            errorMessage = nil
        } catch {
            account = nil
            repositories = []
            // Source control must remain usable as a local Git client when a
            // simulator or device cannot read its optional GitHub credential.
            // The dedicated account settings screen still reports the error.
            if reportErrors { errorMessage = SecretRedactor.redact(error.localizedDescription) }
        }
    }

    func connect(token: String) async throws {
        isBusy = true
        defer { isBusy = false }
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let loadedAccount = try await github.account(token: value)
        let loadedRepositories = try await github.repositories(token: value)
        try credentials.save(token: value)
        account = loadedAccount
        repositories = loadedRepositories
        errorMessage = nil
    }

    /// Starts the OAuth device flow. `includeWorkflows` is an explicit opt-in
    /// for the `workflow` scope needed to install build templates; it defaults
    /// to `false`, and an existing credential is never upgraded silently — only
    /// a fresh sign-in can widen the granted scopes.
    func startDeviceLogin(includeWorkflows: Bool = false) async {
        guard !isBusy, deviceLoginTask == nil else { return }
        guard let clientID = githubOAuthClientID else {
            errorMessage = FloeL10n.l("workspace.source_control_center.this_build_has_no_github_oauth")
            return
        }
        isBusy = true
        do {
            let authorization = try await github.beginDeviceAuthorization(
                clientID: clientID,
                includeWorkflows: includeWorkflows
            )
            deviceAuthorization = authorization
            errorMessage = nil
            isBusy = false
            deviceLoginTask = Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let token = try await self.github.completeDeviceAuthorization(
                        authorization,
                        clientID: clientID
                    )
                    try Task.checkCancellation()
                    // GitHub requires identity to be revalidated for every new
                    // token before it can become the active local account.
                    let loadedAccount = try await self.github.account(token: token)
                    let loadedRepositories = try await self.github.repositories(token: token)
                    try self.credentials.save(token: token)
                    self.account = loadedAccount
                    self.repositories = loadedRepositories
                    self.deviceAuthorization = nil
                    self.errorMessage = nil
                } catch is CancellationError {
                    self.deviceAuthorization = nil
                } catch let error as FloeError where error == .cancelled {
                    self.deviceAuthorization = nil
                } catch {
                    self.deviceAuthorization = nil
                    self.errorMessage = SecretRedactor.redact(error.localizedDescription)
                }
                self.deviceLoginTask = nil
            }
        } catch {
            isBusy = false
            errorMessage = SecretRedactor.redact(error.localizedDescription)
        }
    }

    func cancelDeviceLogin() {
        deviceLoginTask?.cancel()
        deviceLoginTask = nil
        deviceAuthorization = nil
        isBusy = false
    }

    func disconnect() throws {
        cancelDeviceLogin()
        try credentials.delete()
        account = nil
        repositories = []
        errorMessage = nil
    }

    /// Monotonic refresh generation. Every call to `refreshRepository`
    /// captures the current workspace root and this generation; only the
    /// latest generation may publish. An earlier refresh (A) that finishes
    /// after a workspace switch to B is discarded instead of overwriting B's
    /// state — each call schedules its own snapshot rather than joining a
    /// stale in-flight task, so switching workspaces always schedules B.
    private var refreshGeneration: UInt64 = 0

    private func clearRepositoryState() {
        snapshot = .init(isRepository: false)
        repositoryRoot = nil
        repositoryWorkspaceRoot = nil
        remoteDescriptors = []
        selectedRemoteName = "origin"
        historyRequestID = nil
        historyBusy = false
        historyEntries = []
        historyNextOffset = nil
        historyHeadOID = nil
        historyWorkspaceRoot = nil
        errorMessage = nil
    }

    func refreshRepository() async {
        refreshGeneration &+= 1
        let generation = refreshGeneration
        guard let root = workspaceCenter.currentRootURL else {
            clearRepositoryState()
            return
        }
        do {
            let updated = try await git.snapshot(at: root)
            guard isCurrentRefresh(generation, root: root) else { return }
            guard updated.isRepository else {
                clearRepositoryState()
                return
            }
            snapshot = updated
            repositoryRoot = updated.repositoryRoot
            repositoryWorkspaceRoot = root
            let remotes = try await git.remotes(at: updated.repositoryRoot ?? root)
            guard isCurrentRefresh(generation, root: root) else { return }
            remoteDescriptors = remotes
            if !remotes.contains(where: { $0.name == selectedRemoteName }) {
                let upstream = try? await git.upstreamRemote(at: updated.repositoryRoot ?? root)
                guard isCurrentRefresh(generation, root: root) else { return }
                selectedRemoteName = upstream ?? remotes.first?.name ?? "origin"
            }
            errorMessage = nil
            if historyWorkspaceRoot != root || historyHeadOID != updated.headOID { await loadHistory(reset: true) }
        } catch {
            guard isCurrentRefresh(generation, root: root) else { return }
            errorMessage = SecretRedactor.redact(error.localizedDescription)
        }
    }

    /// True while `generation` is still the newest refresh and the workspace
    /// still resolves to the same root the snapshot was taken for.
    private func isCurrentRefresh(_ generation: UInt64, root: URL) -> Bool {
        generation == refreshGeneration && workspaceCenter.currentRootURL == root
    }

    /// Refreshes the published snapshot only while the workspace the mutation
    /// started for is still the current one. If the workspace switched A→B
    /// while a Git call was in flight, A's result is dropped and B gets its
    /// own refresh instead, so B's pane never renders A's state. The Git
    /// operation itself is neither retargeted nor reverted (it already ran).
    private func republishAfterMutation(workspaceRoot: URL) async throws {
        guard SourceControlRootIdentity.matches(current: currentWorkspaceRoot, pinned: workspaceRoot) else {
            await refreshRepository()
            return
        }
        let repoRoot = repositoryRoot ?? workspaceRoot
        let updated = try await git.snapshot(at: repoRoot)
        // Re-check after the snapshot await too: the switch may have landed
        // during this second round trip.
        guard SourceControlRootIdentity.matches(current: currentWorkspaceRoot, pinned: workspaceRoot) else {
            await refreshRepository()
            return
        }
        guard updated.isRepository else {
            clearRepositoryState()
            return
        }
        snapshot = updated
        repositoryRoot = updated.repositoryRoot
        repositoryWorkspaceRoot = workspaceRoot
        if historyWorkspaceRoot != workspaceRoot || historyHeadOID != updated.headOID { await loadHistory(reset: true) }
    }

    /// Local init stands alone: no GitHub sign-in is required and no remote
    /// identity is consulted. The author identity is configured per commit —
    /// the connected GitHub identity when present, otherwise a local default.
    func initializeRepository() async throws {
        let wsRoot = try requiredWorkspaceRoot()
        let initialized = try await git.initialize(at: wsRoot)
        guard SourceControlRootIdentity.matches(current: currentWorkspaceRoot, pinned: wsRoot) else {
            await refreshRepository()
            return
        }
        snapshot = initialized
        repositoryRoot = snapshot.repositoryRoot
        repositoryWorkspaceRoot = wsRoot
    }

    func stageAll() async throws {
        let wsRoot = try requiredWorkspaceRoot()
        let repoRoot = try workspaceRoot()
        try await git.stageAll(at: repoRoot)
        try await republishAfterMutation(workspaceRoot: wsRoot)
    }

    func stage(paths: [String]) async throws {
        let wsRoot = try requiredWorkspaceRoot()
        let repoRoot = try workspaceRoot()
        try await git.stage(paths: paths, at: repoRoot)
        try await republishAfterMutation(workspaceRoot: wsRoot)
    }

    func unstage(paths: [String]) async throws {
        let wsRoot = try requiredWorkspaceRoot()
        let repoRoot = try workspaceRoot()
        try await git.unstage(paths: paths, at: repoRoot)
        try await republishAfterMutation(workspaceRoot: wsRoot)
    }

    /// Discards the selected file's changes after writing a private recovery
    /// copy (working tree plus staged bytes when `includeStaged`). The returned
    /// outcome carries the recovery path so the UI can offer it.
    func discard(paths: [String], includeStaged: Bool = false) async throws -> GitDiscardOutcome {
        let wsRoot = try requiredWorkspaceRoot()
        let repoRoot = try workspaceRoot()
        let outcome = try await git.discard(paths: paths, at: repoRoot, includeStaged: includeStaged)
        try await republishAfterMutation(workspaceRoot: wsRoot)
        return outcome
    }

    /// Staged-vs-HEAD diff (`git diff --cached`).
    func diffStaged(path: String?) async throws -> String {
        try await git.diffStaged(at: workspaceRoot(), path: path)
    }

    func merge(branch: String) async throws -> GitMergeOutcome {
        let wsRoot = try requiredWorkspaceRoot()
        let root = try workspaceRoot()
        let identity = try await gitIdentity()
        let outcome = try await git.mergeRef(
            at: root, refName: "refs/heads/\(branch)",
            authorName: identity.name, authorEmail: identity.email
        )
        try await republishAfterMutation(workspaceRoot: wsRoot)
        return outcome
    }

    /// Fetches then merges the upstream (ordinary pull with merge fallback).
    func pullMerge() async throws -> GitMergeOutcome { try await pull(merge: true) }

    func resolveConflict(path: String, content: String) async throws -> GitMergeOutcome {
        let wsRoot = try requiredWorkspaceRoot()
        let root = try workspaceRoot()
        let identity = try await gitIdentity()
        let outcome = try await git.resolveConflict(
            at: root, path: path, content: content,
            authorName: identity.name, authorEmail: identity.email
        )
        try await republishAfterMutation(workspaceRoot: wsRoot)
        return outcome
    }

    func abortMerge() async throws {
        let wsRoot = try requiredWorkspaceRoot()
        let root = try workspaceRoot()
        try await git.abortMerge(at: root)
        try await republishAfterMutation(workspaceRoot: wsRoot)
    }

    func isMerging() async throws -> Bool {
        try await git.isMerging(at: workspaceRoot())
    }

    /// Reads one conflicted file for the resolution editor. Path validation
    /// keeps the read inside the workspace root.
    func conflictFileContents(path: String) async throws -> String {
        let root = try workspaceRoot()
        guard !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else {
            throw FloeError.validationFailed("Git path must stay inside the workspace")
        }
        let url = root.appendingPathComponent(path).standardizedFileURL
        guard url.path.hasPrefix(root.standardizedFileURL.path + "/") else {
            throw FloeError.validationFailed("Git path must stay inside the workspace")
        }
        let data = try Data(contentsOf: url)
        guard data.count <= 4 * 1024 * 1024, let text = String(data: data, encoding: .utf8) else {
            throw FloeError.validationFailed(FloeL10n.l("workspace.source_control_center.the_conflict_file_is_not_editable"))
        }
        return text
    }

    func commit(message: String) async throws {
        let wsRoot = try requiredWorkspaceRoot()
        let root = try workspaceRoot()
        let identity = try await gitIdentity()
        guard let revision = snapshot.indexRevision else { throw FloeError.validationFailed(IDELanguageRunText.t("请先刷新暂存内容。", "Refresh the staged changes first.")) }
        let paths = snapshot.changes.filter(\.staged).flatMap { [$0.path] + ($0.oldPath.map { [$0] } ?? []) }
        _ = try await git.commitChecked(at: root, paths: Array(Set(paths)), expectedIndexRevision: revision,
            expectedHeadOID: snapshot.headOID, message: message, authorName: identity.name, authorEmail: identity.email)
        try await republishAfterMutation(workspaceRoot: wsRoot)
    }

    private func decideGitHostKey(_ challenge: HostKeyChallenge) async -> Bool {
        guard !Task.isCancelled else { return false }
        activeTrustID = challenge.id
        defer { if activeTrustID == challenge.id { activeTrustID = nil } }
        return await environment.remoteSessionCenter.decideToolboxHostKey(challenge)
    }
    private func remoteOperation<Result: Sendable>(pushing: Bool = false,
        _ body: @escaping @Sendable (URL, String, GitRemoteAuthentication, SourceControlOperationLease) async throws -> Result
    ) async throws -> Result {
        let lease = try currentLease(), root = try workspaceRoot(), name = selectedRemoteName
        let endpoint = try await git.remoteEndpoint(at: root, name: name, pushing: pushing)
        try checkOperationOrigin(lease)
        guard let workspaceRoot = lease.workspaceRoot else { throw FloeError.notFound("workspace") }
        let scope = GitCredentialScope(workspaceRoot: workspaceRoot, workspaceID: lease.workspaceID, conversationID: nil)
        return try await credentialResolver.withAuthentication(endpoint: endpoint, scope: scope,
            authorize: { @Sendable [weak self] in
                try lease.check()
                try await MainActor.run { guard let self else { throw CancellationError() }; try self.checkOperationOrigin(lease) }
            }, trust: { [weak self] challenge in guard let self else { return false }; return await self.decideGitHostKey(challenge) },
            operation: { authentication in try await body(root, name, authentication, lease) })
    }
    func fetch() async throws {
        let origin = try requiredWorkspaceRoot(), service = git
        try await remoteOperation { root, name, authentication, lease in
            try await service.fetch(at: root, remoteName: name, authentication: authentication, progress: { lease.report($0) })
        }
        try await republishAfterMutation(workspaceRoot: origin)
    }
    func pull() async throws { _ = try await pull(merge: false) }
    private func pull(merge: Bool) async throws -> GitMergeOutcome {
        let origin = try requiredWorkspaceRoot(), service = git, identity = try await gitIdentity()
        let result = try await remoteOperation { root, name, authentication, lease in
            try await service.pull(at: root, remoteName: name, authentication: authentication, merge: merge,
                authorName: identity.name, authorEmail: identity.email, progress: { lease.report($0) })
        }
        try await republishAfterMutation(workspaceRoot: origin); return result
    }
    func push() async throws {
        let origin = try requiredWorkspaceRoot(), service = git
        try await remoteOperation(pushing: true) { root, name, authentication, lease in
            try await service.push(at: root, remoteName: name, authentication: authentication, progress: { lease.report($0) })
        }
        try await republishAfterMutation(workspaceRoot: origin)
    }

    func createBranch(name: String) async throws {
        let wsRoot = try requiredWorkspaceRoot()
        let root = try workspaceRoot()
        try await git.createBranch(at: root, name: name)
        try await republishAfterMutation(workspaceRoot: wsRoot)
    }

    func switchBranch(name: String) async throws {
        let wsRoot = try requiredWorkspaceRoot()
        let root = try workspaceRoot()
        try await git.switchBranch(at: root, name: name)
        try await republishAfterMutation(workspaceRoot: wsRoot)
    }

    func diff(path: String?) async throws -> String {
        try await git.diff(at: workspaceRoot(), path: path)
    }

    func clone(_ repository: GitHubRepository, destinationName: String? = nil) async throws {
        _ = try await clone(address: repository.cloneURL.absoluteString, folder: destinationName ?? repository.name, openProject: true)
    }
    @discardableResult
    func clone(address: String, folder: String, openProject: Bool) async throws -> UUID {
        let endpoint = try GitRemoteEndpoint(address), lease = try currentLease()
        let root = try requiredWorkspaceRoot()
        let name = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 120, name != ".", name != "..", !name.contains("/"), !name.contains("\\"), !name.contains("\0") else {
            throw FloeError.validationFailed(IDELanguageRunText.t("请输入一个有效的文件夹名称。", "Enter a valid folder name."))
        }
        let destination = root.appendingPathComponent(name, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw FloeError.validationFailed(IDELanguageRunText.t("此文件夹已存在，请更换名称。", "This folder already exists. Choose another name."))
        }
        let scope = GitCredentialScope(workspaceRoot: root, workspaceID: lease.workspaceID, conversationID: nil)
        let service = git
        _ = try await credentialResolver.withAuthentication(endpoint: endpoint, scope: scope,
            authorize: { @Sendable [weak self] in
                try lease.check()
                try await MainActor.run { guard let self else { throw CancellationError() }; try self.checkOperationOrigin(lease) }
            }, trust: { [weak self] challenge in guard let self else { return false }; return await self.decideGitHostKey(challenge) }, operation: { authentication in
                try await service.clone(to: destination, authentication: authentication, progress: { lease.report($0) })
            })
        try checkOperationOrigin(lease)
        // Register the actual finished directory through the existing bookmark
        // store. Never copy the repository or switch a task's live workspace.
        let project = try await workspaceCenter.ensureWorkspaceRecord(forDirectory: destination, name: name)
        try checkOperationOrigin(lease)
        if openProject { try await workspaceCenter.openWorkspace(id: project.id) }
        return project.id
    }
    func loadHistory(reset: Bool = false) async {
        guard snapshot.isRepository, (reset || !historyBusy), let origin = currentWorkspaceRoot else { return }
        let expected = reset ? nil : historyHeadOID, offset = reset ? 0 : historyNextOffset
        guard reset || offset != nil else { return }
        let requestID = UUID(); historyRequestID = requestID; historyBusy = true
        if reset { historyEntries = []; historyNextOffset = nil }
        defer { if historyRequestID == requestID { historyBusy = false; historyRequestID = nil } }
        do {
            let page = try await git.history(at: workspaceRoot(), offset: offset ?? 0, limit: 20, expectedHeadOID: expected)
            guard historyRequestID == requestID, currentWorkspaceRoot == origin, snapshot.headOID == page.headOID else { return }
            if reset { historyEntries = page.items } else { historyEntries.append(contentsOf: page.items) }
            historyHeadOID = page.headOID; historyNextOffset = page.nextOffset; historyWorkspaceRoot = origin
        } catch {
            if historyRequestID == requestID, currentWorkspaceRoot == origin { errorMessage = SecretRedactor.redact(error.localizedDescription) }
        }
    }
    func checkoutRemote(remote: String, branch: String, localName: String) async throws {
        let origin = try requiredWorkspaceRoot()
        _ = try await git.checkoutRemote(at: workspaceRoot(), remote: remote, remoteBranch: branch, localBranch: localName)
        try await republishAfterMutation(workspaceRoot: origin)
    }
    func commitDetails(oid: String) async throws -> GitCommitDetails { try await git.commitDetails(at: workspaceRoot(), oid: oid) }
    func remoteBranches() async throws -> [String] { try await git.remoteBranches(at: workspaceRoot(), remote: selectedRemoteName) }
    func collaborationTaskID(candidate: UUID?, workspaceID: UUID?) async throws -> UUID? {
        guard let candidate, let workspaceID,
              !environment.conversationCenter.isTemporaryConversation(candidate) else { return nil }
        let bound = try await SQLiteWorkspaceStore(database: environment.database).workspaceID(conversationID: candidate)
        return bound == workspaceID ? candidate : nil
    }
    func workOnIssue(_ url: URL, workspaceID: UUID?, originRoot: URL) async throws -> UUID {
        let link = try GitHubLinkParser.parse(url.absoluteString)
        guard link.kind == .issue || link.kind == .pullRequest, let workspaceID,
              workspaceCenter.currentWorkspace?.id == workspaceID,
              SourceControlRootIdentity.matches(current: currentWorkspaceRoot, pinned: originRoot) else {
            throw FloeError.validationFailed(IDELanguageRunText.t("请在原项目中打开此问题。", "Open this issue in its original project."))
        }
        let conversations = environment.conversationCenter
        guard let (provider, model) = conversations.providerAndModel(modelID: nil) else {
            throw FloeError.invalidConfiguration(IDELanguageRunText.t("请先选择一个可用的助手模型。", "Choose an available assistant model first."))
        }
        let title = link.repository.fullName + " #" + String(link.number ?? 0)
        let record = try await conversations.createConversation(title: title)
        let bound = try await workspaceCenter.ensureReviewConversationWorkspace(conversationID: record.id, workspaceID: workspaceID, title: title)
        guard workspaceCenter.currentWorkspace?.id == workspaceID,
              SourceControlRootIdentity.matches(current: currentWorkspaceRoot, pinned: originRoot) else { throw CancellationError() }
        let goal = IDELanguageRunText.t("请研究并处理这个问题：", "Investigate and work on this issue: ") + link.url.absoluteString
            + IDELanguageRunText.t("。先读取当前项目的相关源码，保留现有改动，说明处理结果并引用原问题。", ". Read the relevant project source first, preserve existing changes, and report the result with a link to the original issue.")
        _ = try await conversations.startRun(goal: goal, in: record.id, provider: provider, model: model,
            workspaceID: bound, startOrigin: .explicitUserAction)
        return record.id
    }
    func credentialScope(conversationID: UUID? = nil) throws -> GitCredentialScope {
        let lease = try currentLease()
        guard let root = lease.workspaceRoot else { throw FloeError.notFound("workspace") }
        return .init(workspaceRoot: root, workspaceID: lease.workspaceID, conversationID: conversationID)
    }
    func conflictSnapshot(path: String) async throws -> GitConflictSnapshot {
        try await git.conflict(at: workspaceRoot(), path: path)
    }
    func resolveConflict(expected: GitConflictSnapshot, content: String?) async throws -> GitMergeOutcome {
        let origin = try requiredWorkspaceRoot(), root = try workspaceRoot(), identity = try await gitIdentity()
        let result = try await git.resolveConflict(at: root, expected: expected, content: content,
            authorName: identity.name, authorEmail: identity.email)
        try await republishAfterMutation(workspaceRoot: origin); return result
    }
    func recoveries() async throws -> [GitRecoveryRecord] { try await git.recoveries(at: workspaceRoot()) }
    func restoreRecovery(id: String, path: String, layer: GitRecoveryLayer) async throws {
        let origin = try requiredWorkspaceRoot()
        try await git.restoreRecovery(at: workspaceRoot(), id: id, path: path, layer: layer)
        try await republishAfterMutation(workspaceRoot: origin)
    }
    func configureRemote(name: String, fetch: String, push: String?) async throws {
        let origin = try requiredWorkspaceRoot(), root = try workspaceRoot()
        let fetchEndpoint = try GitRemoteEndpoint(fetch)
        let pushEndpoint = try push.flatMap { $0.isEmpty ? nil : try GitRemoteEndpoint($0) }
        try await git.setRemote(at: root, name: name, fetch: fetchEndpoint, push: pushEndpoint)
        selectedRemoteName = name; try await republishAfterMutation(workspaceRoot: origin)
        await refreshRepository()
    }
    func setUpstream(remoteBranch: String) async throws {
        guard let branch = snapshot.branch else { throw FloeError.notFound("branch") }
        let origin = try requiredWorkspaceRoot()
        try await git.setUpstream(at: workspaceRoot(), branch: branch, remote: selectedRemoteName, remoteBranch: remoteBranch)
        try await republishAfterMutation(workspaceRoot: origin)
    }

    func createGitHubRepository(name: String, isPrivate: Bool, description: String?) async throws {
        guard let token = try credentials.token() else {
            throw FloeError.invalidConfiguration("Connect GitHub before creating a repository")
        }
        _ = try await github.createRepository(
            token: token, name: name, isPrivate: isPrivate, description: description
        )
        repositories = try await github.repositories(token: token)
    }

    /// The workspace root itself (not the discovered repository root above
    /// it): the identity a pinned pane compares against after an await.
    private func requiredWorkspaceRoot() throws -> URL {
        let lease = try currentLease()
        guard let root = lease.workspaceRoot else {
            throw FloeError.notFound("workspace")
        }
        return root
    }

    /// Operations stage/commit/diff against the discovered repository root so
    /// a workspace nested inside a repository (or a worktree) acts on the real
    /// repository; before the first refresh (or when not a repository) this is
    /// the workspace root itself.
    private func workspaceRoot() throws -> URL {
        let lease = try currentLease()
        guard let root = lease.workspaceRoot else { throw FloeError.notFound("workspace") }
        return lease.repositoryRoot ?? root
    }

    /// Commit identity: the connected GitHub account when one exists, else a
    /// local default (`Floe <floe@local.floeagent>`) so local commits never
    /// depend on a remote account. Every commit still (re)configures the
    /// repository identity, so connecting GitHub later takes over from the
    /// next commit onward.
    static let localGitIdentity = (name: "Floe", email: "floe@local.floeagent")

    private func gitIdentity() async throws -> (name: String, email: String) {
        if let account { return (account.name ?? account.login, "\(account.login)@users.noreply.github.com") }
        return Self.localGitIdentity
    }
}
#endif

// One existing GitHub transport request, with bounded chunks and no redirects.
// No credentials, bodies or redirect destinations enter diagnostic messages.
final class SkillGitHubDataRequest: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maximumBytes: Int
    private let diagnostic: String
    private let configuration: URLSessionConfiguration
    private let classifyAvailability: Bool
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, Error>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var body = Data()
    private var finished = false
    private var acceptedResponse = false

    init(maximumBytes: Int, diagnostic: String, configuration: URLSessionConfiguration = .ephemeral,
         classifyAvailability: Bool = false) {
        self.maximumBytes = max(1, maximumBytes)
        self.diagnostic = diagnostic
        self.configuration = configuration
        self.classifyAvailability = classifyAvailability
        super.init()
    }

    func load(_ request: URLRequest) async throws -> Data {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                configuration.urlCache = nil
                configuration.httpCookieStorage = nil
                configuration.urlCredentialStorage = nil
                configuration.httpShouldSetCookies = false
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                let task = session.dataTask(with: request)
                lock.lock()
                guard !finished else {
                    lock.unlock(); session.invalidateAndCancel()
                    continuation.resume(throwing: CancellationError()); return
                }
                self.continuation = continuation; self.session = session; self.task = task
                lock.unlock()
                task.resume()
            }
        } onCancel: { self.complete(.failure(CancellationError())) }
    }

    private func complete(_ result: Result<Data, Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = self.continuation, task = self.task, session = self.session
        self.continuation = nil; self.task = nil; self.session = nil; body = Data()
        lock.unlock()
        task?.cancel(); session?.invalidateAndCancel()
        continuation?.resume(with: result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
        didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            let error: Error = classifyAvailability
                ? (status == -1 ? SkillHubMirrorTransport.Failure.invalidResponse
                                : SkillHubMirrorTransport.Failure.httpStatus(status))
                : FloeError.syncUnavailable("\(diagnostic). GitHub HTTP status \(status).")
            complete(.failure(error))
            completionHandler(.cancel); return
        }
        guard http.expectedContentLength <= Int64(maximumBytes) else {
            complete(.failure(FloeError.validationFailed("GitHub skill download exceeds its size limit")))
            completionHandler(.cancel); return
        }
        lock.lock(); acceptedResponse = true; lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        let overflow = data.count > maximumBytes || body.count > maximumBytes - data.count
        if !overflow { body.append(data) }
        lock.unlock()
        if overflow { complete(.failure(FloeError.validationFailed("GitHub skill download exceeds its size limit"))) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { complete(.failure(error)); return }
        lock.lock(); let received = body, accepted = acceptedResponse; lock.unlock()
        if accepted { complete(.success(received)) }
        else { complete(.failure(FloeError.syncUnavailable(diagnostic))) }
    }
}
