import Foundation
import Crypto

// Shared by the Apple and Android FloeSkills targets. Both inject their existing transports.
extension CuratedSkillHub {
    // MARK: Publication (resolve Y once, fetch everything at Y)

    /// One immutable publication of one channel: the ref resolution result Y
    /// plus the exact-bytes-verified feed. The audited source X stays visible
    /// as provenance only (`feed.sourceCommit`) and is never a fetch pin.
    public struct Publication: Sendable {
        public let source: GitHubSkillSource
        /// Fixed catalog layout this publication was fetched from.
        public let layout: CuratedSkillCatalogLayout
        /// Y — the resolved immutable commit whose tree carries every artifact.
        public let publicationCommit: String
        public let verifiedFeed: VerifiedFeed
        public let mode: CuratedSkillTrustMode
        /// X — signed provenance (nil only in fixture feeds). Never used to
        /// locate artifacts and never required to equal Y.
        public var auditedSourceCommit: String? { verifiedFeed.feed.sourceCommit }
        public var feed: CuratedSkillFeed { verifiedFeed.feed }
    }

    /// Resolves the pinned ref exactly once to Y, fetches the channel feed
    /// and its signature at Y, and verifies them under the given trust mode.
    /// A failed fetch or missing signature is an `.unavailable`/`.signature`
    /// error — never a fabricated valid empty feed and never a silent trust
    /// of the unsigned registry.
    public static func loadPublication(
        channel: CuratedSkillChannel,
        mode: CuratedSkillTrustMode,
        ref: String = "main",
        layout: CuratedSkillCatalogLayout = .legacy,
        requiredProjectionIDs: Set<String> = [],
        resolve: GitHubSkillDownload.ResolveCommit,
        fetch: GitHubSkillDownload.FetchFile
    ) async throws -> Publication {
        let source = try source(channel: channel, ref: ref, layout: layout)
        try validateSource(source, for: channel, layout: layout)
        let commit: String
        do {
            commit = try await resolve(source)
        } catch {
            throw CuratedSkillHubFailure.unavailable(
                "publication ref could not be resolved: \(error.localizedDescription)")
        }
        guard commit.count == 40, commit.allSatisfy(\.isHexDigit) else {
            throw CuratedSkillHubFailure.source("resolve did not return an immutable 40-hex commit")
        }
        // The paths are independent once the publication commit is pinned.
        // Only speculate the first sidecar read. No directory probes or
        // retries until the feed has arrived at this exact commit.
        try Task.checkCancellation()
        let sidecar = signaturePath(for: channel, layout: layout)
        async let directSignature = try? fetch(source, commit, sidecar)
        let catalogBytes: Data
        do {
            catalogBytes = try await fetch(source, commit, catalogPath(for: channel, layout: layout))
        } catch {
            throw CuratedSkillHubFailure.unavailable(
                "channel feed is not present at the pinned publication: \(error.localizedDescription)")
        }
        let signatureBytes: Data
        do {
            signatureBytes = try await resolveSignatureBytes(
                direct: directSignature, source: source, commit: commit,
                signaturePath: sidecar, fetch: fetch)
        } catch let failure as CuratedSkillHubFailure {
            throw failure
        } catch {
            throw CuratedSkillHubFailure.unavailable(
                "channel signature is not present at the pinned publication: \(error.localizedDescription)")
        }
        try Task.checkCancellation()
        let verified = try verifiedFeed(
            bytes: catalogBytes, signature: signatureBytes, channel: channel, mode: mode)
        guard layout == .largeSourceV1 || verified.feed.entries.allSatisfy({ $0.package?.profile != .largeSourceV1 }) else {
            throw CuratedSkillHubFailure.feed("large source entries require the capability catalog layout")
        }
        guard requiredProjectionIDs.isSubset(of: Set(verified.feed.entries.map(\.id))) else {
            throw CuratedSkillHubFailure.feed("capability projection omitted standard catalog entries")
        }
        return Publication(source: source, layout: layout, publicationCommit: commit,
                           verifiedFeed: verified, mode: mode)
    }

    /// Fetches the exact sidecar path declared by the catalog/review contract. When the transport returns content that is
    /// not a signature envelope for that guess (some proxies answer missing
    /// raw files with a JSON 404 body), the client discovers the real entry
    /// through the pinned GitHub directory listing at the SAME commit Y and
    /// verifies the blob integrity, mirroring the existing read-pin flow.
    static func fetchSignatureBytes(
        source: GitHubSkillSource,
        commit: String,
        signaturePath: String,
        fetch: GitHubSkillDownload.FetchFile
    ) async throws -> Data {
        let direct = try? await fetch(source, commit, signaturePath)
        return try await resolveSignatureBytes(direct: direct, source: source, commit: commit,
                                               signaturePath: signaturePath, fetch: fetch)
    }

    private static func resolveSignatureBytes(
        direct: Data?,
        source: GitHubSkillSource,
        commit: String,
        signaturePath: String,
        fetch: GitHubSkillDownload.FetchFile
    ) async throws -> Data {
        try Task.checkCancellation()
        if let direct, (try? CuratedSkillEnvelope.decode(direct)) != nil {
            return direct
        }
        let directory = signaturePath.split(separator: "/", omittingEmptySubsequences: false)
            .dropLast().map(String.init).joined(separator: "/")
        guard !directory.isEmpty else {
            if let direct = try? await fetch(source, commit, signaturePath) { return direct }
            throw CuratedSkillHubFailure.unavailable("signature is not present at the pinned publication: \(signaturePath)")
        }
        let listingBytes: Data
        do {
            listingBytes = try await fetch(source, commit, directory)
        } catch {
            if let direct = try? await fetch(source, commit, signaturePath) { return direct }
            throw CuratedSkillHubFailure.unavailable(
                "signature directory is unavailable: \(error.localizedDescription)")
        }
        struct ListingEntry: Decodable {
            let name: String
            let path: String
            let type: String
            let sha: String?
            let target: String?
        }
        guard listingBytes.count <= maximumDirectoryListingBytes,
              let entries = try? JSONDecoder().decode([ListingEntry].self, from: listingBytes) else {
            if let direct = try? await fetch(source, commit, signaturePath) { return direct }
            throw CuratedSkillHubFailure.unavailable("signature directory listing is invalid")
        }
        let expectedName = signaturePath.split(separator: "/").last.map(String.init) ?? signaturePath
        guard let entry = entries.first(where: { $0.name == expectedName && $0.type == "file" }),
              entry.target == nil,
              entry.path == directory + "/" + entry.name else {
            if let direct = try? await fetch(source, commit, signaturePath) { return direct }
            throw CuratedSkillHubFailure.unavailable("signature entry is absent from the pinned listing: \(signaturePath)")
        }
        let bytes: Data
        do {
            bytes = try await fetch(source, commit, entry.path)
        } catch {
            throw CuratedSkillHubFailure.unavailable(
                "signature fetch failed at the pinned publication: \(error.localizedDescription)")
        }
        if let blobSHA = entry.sha, blobSHA.count == 40, blobSHA.allSatisfy(\.isHexDigit) {
            var blob = Insecure.SHA1()
            blob.update(data: Data("blob \(bytes.count)\u{00}".utf8))
            blob.update(data: bytes)
            guard blob.finalize().map({ String(format: "%02x", $0) }).joined() == blobSHA.lowercased() else {
                throw CuratedSkillHubFailure.digest("signature blob failed the pinned Git integrity check")
            }
        }
        return bytes
    }
}
