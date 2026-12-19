// FloeApp — Per-conversation composer draft store.
//
// SPDX-License-Identifier: MPL-2.0
//
// The shared composer's draft lives in the view model while a page is open,
// but switching tasks, backgrounding or quitting the app must not lose an
// unsent prompt. This store is the app-owned persistence seam behind that
// guarantee:
//
// - One entry per conversation (plus one stable entry for the Home
//   launchpad draft), holding the full text, staged attachments, the last
//   selection and a monotonically increasing revision.
// - Every mutation runs on the main actor and stamps the next revision;
//   callers that captured an older revision (voice-merge, editor commit)
//   pass it back as `expectedRevision` and a stale write is rejected
//   instead of overwriting newer text. `clear` keeps a revision floor per
//   conversation so a stale writer can never match a restarted sequence.
// - Disk writes are debounced per keystroke. Serialization and the atomic
//   write run on a serial background queue against a snapshot captured on
//   the main actor (a 100k-character, many-conversation store must not
//   block a keystroke); snapshots carry a monotonic revision and a
//   superseded snapshot is skipped. Lifecycle transitions flush the newest
//   snapshot with a bounded wait, and a failed or corrupt write is
//   reported (`lastWriteState`) instead of being swallowed.
// - An EXTERNAL import into an already-open task composer lands through the
//   bounded live/durable synchronization contract (`ImportedDraftLanding`):
//   the proven-landing delta (stable receipt + item ids, never a content
//   match) is published and synchronously absorbed by every live owner of
//   exactly that conversation, and a live save whose revision was superseded
//   rebases onto the durable entry instead of blind-overwriting it, so the
//   next keystroke can never drop landed refs. A failed durable commit
//   publishes nothing, so no source is ever acknowledged for bytes the disk
//   does not hold. `.landed` requires the NEWEST reconciled snapshot to be
//   verified on the serial writer: if a human edit interleaves during a
//   placement's disk wait, the proven delta is re-applied onto the newer
//   slot and THAT write is awaited and verified too (bounded attempts) —
//   a mere `flush()` of the reconciliation is never accepted as proof, so
//   the source can never be acknowledged ahead of the durable result. The
//   durable snapshot also carries an `ImportedDraftProof` of the landed
//   delta, which makes the disk receipt check content-aware: an earlier
//   placement's receipt can no longer prove an ack after a later persisted
//   human snapshot dropped the imported bytes (the source then re-lands).
// - A Shortcuts inbox handoff is proven by an exact `ShortcutHandoffReceipt`
//   (destination + entry id + claim token) serialized in the SAME snapshot
//   as the placed text. The claim is acknowledged only against a receipt the
//   write pipeline verified on disk — never inferred from text content,
//   never from in-memory state. Ordinary edits, clears and sends preserve
//   unsettled receipts until the source acknowledges them; a failed durable
//   write rolls back its own unverified placement (without touching newer
//   human content) so the slot stays retryable and no receipt ever proves
//   something the disk does not hold.
//
// Storage is a single JSON document in Application Support. Each draft key,
// handoff receipt and landing proof decodes independently: one bad key or
// invalid value is isolated without discarding the other conversations'
// drafts. Original bytes are preserved beside the live file before any
// recovery write may replace them — if no backup can be created, `fileURL`
// is never overwritten. A failed READ is not treated as corruption: it stays
// retryable (`retryPendingLoad`, also attempted before a flush) and blocks
// overwriting until the read succeeds or the file is proven absent. A late
// read merges under newer local input and explicit local deletions. A future
// consolidation into FloePersistence would move the file, not the contract.

#if canImport(UIKit)
import Combine
import Foundation
import UIKit
import FloeCore
import FloeModels

@MainActor
final class ComposerDraftStore: ObservableObject {

    typealias Entry = ComposerDraftEntry

    enum TransferResult: Equatable { case moved, sourceRetained, unavailable }

    /// The user saw both revisions in the transfer preview. Never merge into
    /// a changed destination, overwrite a live editor, or clear the source
    /// before the destination is durable. A racing edit always wins.
    func moveDraft(
        from sourceID: UUID, source: Entry, to targetID: UUID, target: Entry?,
        stillCurrent: @MainActor () -> Bool
    ) async -> TransferResult {
        let ids: Set<UUID> = [sourceID, targetID]
        func ready() -> Bool {
            ids.count == 2 && !ids.contains(Self.homeDraftID)
                && temporaryExcludedIDs.isDisjoint(with: ids)
                && !pendingSends.values.contains { ids.contains($0.conversationID) }
                && !handoffs.values.contains { receipt in
                    ids.contains { $0.uuidString.lowercased() == receipt.destinationID.lowercased() }
                }
                && pendingImportedCommit == nil && !Task.isCancelled
                && !hasLiveDraftOwner(for: targetID) && entries[sourceID] == source
                && stillCurrent()
        }
        guard ready(), entries[targetID] == target,
              !source.text.isEmpty || !source.attachments.isEmpty,
              source.attachments.allSatisfy({ ref in
                  ref.conversationID == nil && ref.messageID == nil && ref.storage != .none
              }) else { return .unavailable }
        let text = ShareDraftMerger.mergedText(existing: target?.text ?? "", incoming: source.text)
        let refs = ShareDraftMerger.mergedAttachments(existing: target?.attachments ?? [], incoming: source.attachments)
        guard refs.count == (target?.attachments.count ?? 0) + source.attachments.count,
              !source.text.allSatisfy(\.isWhitespace) || source.text.isEmpty else { return .unavailable }
        var landedRevision: Int?
        guard await commitDurable(text: text, attachments: refs, conversationID: targetID,
                                  expectedRevision: target?.revision,
                                  onPlacement: { landedRevision = $0 }) else { return .unavailable }
        guard ready(), let landedRevision, entries[targetID]?.revision == landedRevision,
              entries[targetID]?.text == text, entries[targetID]?.attachments == refs else {
            return .sourceRetained
        }
        clear(conversationID: sourceID)
        flush()
        return .moved
    }

    /// Identity of the draft text at the moment a send consumed it.
    ///
    /// String equality is not identity: while a send is awaiting its run the
    /// user can edit A → B → A, and the stored text compares equal to the
    /// sent one again even though it is a brand-new draft. A token captured
    /// with `sendCommitToken(for:)` pins the exact text generation, and a
    /// commit may clear the stored text only while that generation is
    /// unchanged. Attachment-only and selection-only updates never advance
    /// the text generation, so staging a file during a send never keeps the
    /// sent prompt alive.
    typealias SendCommitToken = ComposerDraftTextRevisions.Token

    struct SendHandoffUpdate {
        enum Phase { case began, accepted, failed }
        var conversationID: UUID
        var phase: Phase
        var entry: Entry?
    }
    @Published private(set) var sendHandoffUpdate: SendHandoffUpdate?
    private struct PendingSend {
        var conversationID: UUID
        var token: SendCommitToken
        var text: String
        var attachments: [AttachmentRef]
    }
    /// A projection over the SAME durable draft, not another draft store.
    /// While launch is pending the underlying bytes remain recoverable after
    /// process death, but reconstructed editors cannot present sent content.
    private var pendingSends: [UUID: PendingSend] = [:]

    private func pendingSend(for id: UUID) -> PendingSend? {
        pendingSends.values.first { pending in
            pending.conversationID == id && textRevisions.matches(pending.token, for: id)
        }
    }

    func beginSendHandoff(id: UUID, conversationID: UUID, text: String, attachments: [AttachmentRef]) {
        if pendingSends[id] != nil { return }
        // Called before the first await, while the live editor is authoritative.
        // Flush a final keystroke whose SwiftUI onChange has not run yet.
        // Read the proven slot state: an import placement that is still
        // awaiting disk verification must not be pulled into this send's
        // content (the launch itself never carries it — the live field has
        // not absorbed an unproven landing).
        let current = provenStoredEntry(for: conversationID)
        let sentIDs = Set(attachments.map(\.id))
        if current?.text != text || !sentIDs.isSubset(of: Set(current?.attachments.map(\.id) ?? [])) {
            let existing = current?.attachments ?? []
            let merged = existing + attachments.filter { value in !existing.contains(where: { $0.id == value.id }) }
            save(text: text, attachments: merged, conversationID: conversationID)
        }
        pendingSends[id] = PendingSend(conversationID: conversationID,
                                      token: sendCommitToken(for: conversationID), text: text, attachments: attachments)
        sendHandoffUpdate = .init(conversationID: conversationID, phase: .began, entry: entry(for: conversationID))
    }

    @discardableResult
    func acceptSendHandoff(id: UUID) -> Bool {
        guard let pending = pendingSends.removeValue(forKey: id) else { return false }
        clearAfterSend(conversationID: pending.conversationID, sentText: pending.text,
                       sentAttachments: pending.attachments, sendToken: pending.token)
        sendHandoffUpdate = .init(conversationID: pending.conversationID, phase: .accepted, entry: entry(for: pending.conversationID))
        return true
    }

    @discardableResult
    func failSendHandoff(id: UUID, allowTextRecovery: Bool) -> Bool {
        guard let pending = pendingSends.removeValue(forKey: id) else { return false }
        let matches = textRevisions.matches(pending.token, for: pending.conversationID)
        if !allowTextRecovery && matches {
            clearAfterSend(conversationID: pending.conversationID, sentText: pending.text,
                           sentAttachments: pending.attachments, sendToken: pending.token)
        }
        sendHandoffUpdate = .init(conversationID: pending.conversationID, phase: .failed, entry: entry(for: pending.conversationID))
        return matches && allowTextRecovery
    }

    /// Durable proof that ONE exact Shortcuts inbox entry was placed into
    /// ONE destination composer slot.
    ///
    /// A receipt is serialized inside the same snapshot as the placed text,
    /// so a snapshot that reaches disk carries the text and its receipt
    /// atomically. A claim may be acknowledged only while this exact receipt
    /// is verified ON DISK — never inferred from text content (unrelated
    /// human prose can contain the same phrase; distinct queue entries can
    /// carry identical payloads) and never from in-memory state alone (a
    /// failed write proves nothing). The claim token is part of the
    /// identity: releasing a claim rotates it in the source store, so a
    /// receipt from an abandoned delivery can never settle a newer handoff.
    /// OWNERSHIP INVARIANT: a receipt may only be staged in the SAME
    /// main-actor turn in which the destination composer synchronously
    /// accepted the text (render-before-persist). A landed receipt therefore
    /// always proves a placement that actually reached the visible composer;
    /// there is no durable state for "placed but unrendered", and a crash
    /// before a later ack can only settle a real acceptance.
    struct ShortcutHandoffReceipt: Codable, Equatable, Hashable {
        let destinationID: String
        let entryID: UUID
        let claimToken: String

        init(destinationID: String, entryID: UUID, claimToken: String) {
            self.destinationID = destinationID
            self.entryID = entryID
            self.claimToken = claimToken
        }
    }

    /// Outcome of the durable write pipeline. The composer surfaces
    /// `.failed` so a save problem is visible; nothing is silently dropped.
    enum WriteState: Equatable {
        case idle
        case pending
        case failed(message: String)

        var failureMessage: String? {
            if case .failed(let message) = self { return message }
            return nil
        }
    }

    // MARK: - External import live/durable synchronization

    /// One PROVEN-durable external import landing for one conversation slot.
    ///
    /// `incomingText` and `addedAttachments` are the exact delta the intake
    /// pipeline appended (stable receipt/item ids — never a text-containment
    /// guess), so a live editor can fold the import into whatever the human
    /// typed meanwhile without duplicating it or losing either side.
    /// `landedRevision` is the durable revision the landing wrote: a live
    /// owner compares its own adopted revision instead of guessing whether
    /// its field already contains the import, and a reconstructed editor
    /// (which read the durable entry at init) fences the same landing out.
    /// A landing is published ONLY after `commitDurable` verified the bytes
    /// on disk — a failed commit publishes nothing and the source is never
    /// acknowledged. `landingID` is stable per receipt AND claim token, so a
    /// retry after a disk failure is a fresh landing while an already
    /// settled receipt can never fold twice.
    struct ImportedDraftLanding: Equatable {
        let landingID: String
        let conversationID: UUID
        /// Durable revision the landing replaced (nil: the slot was empty).
        let baseRevision: Int?
        /// Durable revision immediately after the verified commit.
        let landedRevision: Int
        /// Full merged text as committed durably.
        let landedText: String
        /// Full merged attachment list as committed durably.
        let landedAttachments: [AttachmentRef]
        /// Raw external text delta (may be empty for a files-only share).
        let incomingText: String
        /// Incoming refs that were NOT already durable at `baseRevision`.
        let addedAttachments: [AttachmentRef]
        let receipt: ShortcutHandoffReceipt
    }

    /// The exact landed delta of one external import, serialized in the
    /// SAME snapshot as the placement it proves.
    ///
    /// `handoffReceiptOnDisk` is deliberately content-aware for a receipt
    /// that has a proof: the receipt alone may only acknowledge an import
    /// while the most recent snapshot that actually reached disk still
    /// carries the incoming text and every incoming item id. A later
    /// persisted human snapshot that dropped the imported bytes therefore
    /// cannot acknowledge on an earlier placement's receipt — the intake
    /// re-lands the envelope instead. Ordinary (non-import) handoff receipts
    /// have no proof and keep their existing pure ledger semantics.
    struct ImportedDraftProof: Codable, Equatable, Hashable {
        let landingID: String
        let conversationID: UUID
        let receipt: ShortcutHandoffReceipt
        let incomingText: String
        let incomingAttachmentIDs: [UUID]
    }

    /// Outcome of `acceptImportedDraft`. `.landed` is the ONLY result that
    /// may acknowledge the source envelope, and it is returned only after
    /// the NEWEST reconciled snapshot — interleaved human content plus the
    /// proven imported delta plus the receipt — is verified on the serial
    /// writer (see `acceptImportedDraft`). `.deferredBusy` is a normal busy
    /// deferral (never a user error): the slot is mid-send or a send
    /// handoff is in flight, the source stays pending and recoverable.
    /// `.rejectedTarget` refuses a non-durable destination (a temporary
    /// chat); a failed durable write returns `.failed` with THIS attempt's
    /// unverified placement rolled back (nothing of it staged as proven),
    /// so the placement stays retryable. When the failure follows an
    /// EARLIER verified placement in the same loop, that earlier landing
    /// stays honestly proven: the intake must then retain the staged files
    /// its durable snapshot references (ShareIntakeCenter's durable-proof
    /// rule) instead of creating dangling refs.
    enum ImportedDraftLandingResult: Equatable {
        case landed(revision: Int)
        case deferredBusy
        case rejectedTarget
        case failed
    }

    /// A live composer that can synchronously absorb an import landing in
    /// the landing's own main-actor turn (render-before-ack). Implemented by
    /// `ThreadDetailViewModel`; the weak owner registry below is also the
    /// exact `hasLiveOwner` answer the import destination seam needs, so a
    /// replaced view can neither be addressed nor clobber a landed import.
    @MainActor
    protocol ImportedDraftLiveAccepting: AnyObject {
        func acceptImportedDraftLanding(_ landing: ComposerDraftStore.ImportedDraftLanding)
    }

    /// Stable identity of one landing: the destination slot plus the exact
    /// envelope receipt. Two different envelopes never collapse, and a
    /// re-claimed envelope after a failed commit carries a new claim token.
    static func importedDraftLandingID(
        conversationID: UUID, receipt: ShortcutHandoffReceipt
    ) -> String {
        "slot=\(conversationID.uuidString.lowercased())"
            + "/dest=\(receipt.destinationID)"
            + "/entry=\(receipt.entryID.uuidString)"
            + "/token=\(receipt.claimToken)"
    }

    /// The most recent proven import landing across all slots. Published on
    /// the main actor; readers MUST fence by `conversationID` (and by their
    /// own adopted revision) so a landing for another task — or one a
    /// reconstructed editor already restored from disk — is never folded.
    @Published private(set) var latestImportedDraftLanding: ImportedDraftLanding?

    @MainActor
    private final class WeakLiveDraftOwner {
        weak var owner: (any ImportedDraftLiveAccepting)?
        init(_ owner: any ImportedDraftLiveAccepting) { self.owner = owner }
    }

    /// Weak registry of the composers currently open per conversation. A
    /// released view model disappears without any explicit teardown, so a
    /// replaced view cannot be addressed, and `hasLiveDraftOwner` stays
    /// honest for the import destination's deferral decision.
    private var liveDraftOwners: [UUID: [WeakLiveDraftOwner]] = [:]
    /// Landing ids already folded into a live editor or a rebased live save.
    /// Bounded FIFO: it only ever guards the small window between a durable
    /// landing and the live fold that consumes it.
    private var absorbedImportLandingIDs: Set<String> = []
    private var absorbedImportLandingOrder: [String] = []
    private static let absorbedImportLandingLimit = 64

    /// Registers the composer currently open for a conversation. Ordinary
    /// durable slots only; a temporary chat is never an import destination.
    func registerLiveDraftOwner(
        _ owner: any ImportedDraftLiveAccepting, for conversationID: UUID
    ) {
        guard !temporaryExcludedIDs.contains(conversationID) else { return }
        var boxes = liveDraftOwners[conversationID] ?? []
        boxes.removeAll { $0.owner == nil }
        guard !boxes.contains(where: { $0.owner === owner }) else { return }
        boxes.append(WeakLiveDraftOwner(owner))
        liveDraftOwners[conversationID] = boxes
    }

    /// True while at least one live composer owns this conversation's draft.
    func hasLiveDraftOwner(for conversationID: UUID) -> Bool {
        guard var boxes = liveDraftOwners[conversationID] else { return false }
        boxes.removeAll { $0.owner == nil }
        liveDraftOwners[conversationID] = boxes.isEmpty ? nil : boxes
        return !boxes.isEmpty
    }

    /// A durable import placement whose bytes are NOT yet verified on disk.
    ///
    /// `commitDurable` must write the merged text into the shared slot before
    /// awaiting the serial write queue, because the receipt and its placed
    /// text have to reach disk as ONE atomic snapshot. That creates a real
    /// window in which the placement exists in memory but proves nothing yet,
    /// so every external READ path treats the slot as its proven pre-placement
    /// state while the commit is in flight: a live rebased save (which unions
    /// durable refs), a reconstructed editor, `refreshDraftFromDurableStore`
    /// and the destination snapshot can never absorb or union an unproven
    /// imported ref — otherwise a failed write plus the source's staged-file
    /// discard would leave the draft pointing at deleted bytes. The fence is
    /// armed per placement attempt: once one snapshot's bytes are verified
    /// the fence drops for it, and if a human edit during the suspension had
    /// already replaced the slot, `acceptImportedDraft` re-applies the PROVEN
    /// delta onto that newer content as a NEW placement — fenced and
    /// disk-verified again — before it may report `.landed`.
    private struct PendingImportedCommit {
        let conversationID: UUID
        /// The proven slot state before this placement (what readers see).
        let baseEntry: Entry?
        /// Revision the placement wrote; set synchronously by `commitDurable`.
        var placementRevision: Int?
        let incomingText: String
        let incomingAttachments: [AttachmentRef]
    }

    private var pendingImportedCommit: PendingImportedCommit?

    /// True while a durable import placement for this slot is still awaiting
    /// disk verification. This is real in-flight import ownership (the answer
    /// an import destination must treat as busy), NOT mere live-editor
    /// presence: an open composer alone never blocks an import landing.
    func isImportedDraftCommitInFlight(for conversationID: UUID) -> Bool {
        guard let pending = pendingImportedCommit else { return false }
        guard pending.conversationID == conversationID else { return false }
        // Only the placement's own revision is unproven content; once any
        // later writer moved the slot the fence no longer describes it.
        return bucket(for: conversationID)[conversationID]?.revision == pending.placementRevision
    }

    /// Bounded reconciliation attempts. Every attempt is a full fenced,
    /// disk-verified placement; exhaustion means the human writer keeps
    /// moving the slot faster than the serial queue lands snapshots — a
    /// normal busy deferral, never a false `.landed`.
    private static let importLandingAttemptLimit = 4

    /// The bounded live/durable landing entrypoint for ONE confirmed external
    /// import into an existing durable task draft. It reuses the exact
    /// `ShareDraftMerger` rules and the `commitDurable` receipt/CAS pipeline,
    /// then — only on verified disk success — publishes the landing and
    /// synchronously folds it into EVERY live owner of exactly this
    /// conversation in the same main-actor turn (render-before-ack: the
    /// source may be acknowledged only once the visible composer accepted
    /// the placement). A human edit made while bytes staged or the durable
    /// write ran is preserved: the merge base is the durable entry the live
    /// editor itself last saved, and a landing the view has not absorbed is
    /// re-applied by `liveRebasedDraft` on that editor's next save rather
    /// than being silently overwritten.
    ///
    /// The ack guarantee: a verified placement whose slot was replaced by a
    /// newer interleaved human write is NOT acked on its earlier receipt.
    /// The proven delta is re-applied onto the newer slot content as a new
    /// placement and THAT snapshot is awaited and disk-verified too, so
    /// `.landed` means the most recent durable snapshot carries the human
    /// content, the imported delta exactly once, and the receipt — a store
    /// reconstructed from disk at that instant proves all of it. Ownership
    /// while unresolved: every awaited placement suspends this call on the
    /// serial writer's ACTUAL verdict — there is no wall-clock timeout that
    /// could return a failure while the submitted write can still publish
    /// imported refs to disk. Until that verdict arrives nothing is
    /// published, no result reaches the intake, and therefore no source ack
    /// or staged-file discard can race an in-flight placement; only the
    /// bounded attempt loop can extend the deferral, and it never reports a
    /// false `.landed`. It suspends instead of parking the main actor.
    func acceptImportedDraft(
        conversationID: UUID,
        incomingText: String,
        incomingAttachments: [AttachmentRef],
        receipt: ShortcutHandoffReceipt
    ) async -> ImportedDraftLandingResult {
        // Imports are durable task drafts only: the ephemeral RAM bucket is
        // never a durable destination, and a mid-send slot is owned by that
        // send until its outcome is known (a normal busy deferral).
        guard !temporaryExcludedIDs.contains(conversationID) else { return .rejectedTarget }
        if let handoff = sendHandoffUpdate, handoff.conversationID == conversationID,
           handoff.phase == .began {
            return .deferredBusy
        }
        // One unverified placement per process: a second concurrent apply for
        // any slot must wait for the first verdict (normal busy deferral).
        guard pendingImportedCommit == nil else { return .deferredBusy }
        guard !Task.isCancelled else { return .deferredBusy }
        let base = bucket(for: conversationID)[conversationID]
        let durableIDs = Set(base?.attachments.map(\.id) ?? [])
        let landingID = Self.importedDraftLandingID(conversationID: conversationID, receipt: receipt)
        let proof = ImportedDraftProof(
            landingID: landingID,
            conversationID: conversationID,
            receipt: receipt,
            incomingText: incomingText,
            incomingAttachmentIDs: incomingAttachments.map(\.id)
        )
        var previous = base
        for _ in 0..<Self.importLandingAttemptLimit {
            if Task.isCancelled {
                pendingImportedCommit = nil
                return .deferredBusy
            }
            let mergedText = ShareDraftMerger.mergedText(
                existing: previous?.text ?? "", incoming: incomingText
            )
            let mergedAttachments = ShareDraftMerger.mergedAttachments(
                existing: previous?.attachments ?? [], incoming: incomingAttachments
            )
            pendingImportedCommit = PendingImportedCommit(
                conversationID: conversationID,
                baseEntry: previous,
                placementRevision: nil,
                incomingText: incomingText,
                incomingAttachments: incomingAttachments
            )
            let committed = await commitDurable(
                text: mergedText,
                attachments: mergedAttachments,
                conversationID: conversationID,
                expectedRevision: previous?.revision,
                handoff: receipt,
                landingProof: proof,
                onPlacement: { [weak self] revision in
                    guard let self, self.pendingImportedCommit?.conversationID == conversationID else { return }
                    self.pendingImportedCommit?.placementRevision = revision
                }
            )
            let placementRevision = pendingImportedCommit?.placementRevision
            pendingImportedCommit = nil
            let slot = bucket(for: conversationID)[conversationID]
            guard committed else {
                // No bytes verified for this attempt: nothing published,
                // nothing acked, and `commitDurable` rolled back this
                // attempt's unverified placement, receipt AND proof. The
                // unproven placement was never visible to a live rebased
                // save, a reconstructed editor or a refresh (see
                // `PendingImportedCommit`), so no draft can be holding a ref
                // whose staged file the intake may now discard — unless an
                // EARLIER attempt in this loop verified a placement that the
                // disk still carries, which keeps the receipt proven and
                // forces the intake side to retain the staged copies.
                return .failed
            }
            if Task.isCancelled, slot?.revision == placementRevision {
                // A cancel after the bytes landed but before the fold must
                // not publish or ack: the envelope stays pending, and the
                // next pass settles it against the proven, content-satisfied
                // receipt (or re-lands it when the disk moved on).
                return .deferredBusy
            }
            if let slot, slot.revision == placementRevision {
                // Verified AND still authoritative: this snapshot is the
                // newest durable state, so an immediate reconstruction from
                // disk proves human content + imported delta + receipt.
                let landing = ImportedDraftLanding(
                    landingID: landingID,
                    conversationID: conversationID,
                    baseRevision: base?.revision,
                    landedRevision: slot.revision,
                    landedText: slot.text,
                    landedAttachments: slot.attachments,
                    incomingText: incomingText,
                    addedAttachments: incomingAttachments.filter { !durableIDs.contains($0.id) },
                    receipt: receipt
                )
                latestImportedDraftLanding = landing
                let owners = (liveDraftOwners[conversationID] ?? []).compactMap { $0.owner }
                for owner in owners {
                    owner.acceptImportedDraftLanding(landing)
                }
                return .landed(revision: landing.landedRevision)
            }
            // Verified, but a newer human write (or a clear) replaced the
            // slot during the disk wait. The human content is never rolled
            // back; the proven delta is re-applied onto it as a fresh
            // fenced placement that must itself reach disk before any ack.
            previous = slot
        }
        // The human writer kept racing the serial queue through every
        // bounded attempt: nothing published, nothing acked. The envelope
        // stays pending and recoverable; a later retry merges onto the
        // (now quiesced) slot exactly once through the same pipeline.
        return .deferredBusy
    }

    /// True once a landing was folded into a live editor or a rebased live
    /// save: the exact-delta fold must run at most once per landing, and
    /// every later writer keeps whatever the durable entry already holds.
    func isImportLandingAbsorbed(_ landingID: String) -> Bool {
        absorbedImportLandingIDs.contains(landingID)
    }

    /// Called by the live owner after it absorbed the landing (or by a
    /// rebased save that folded it), so no second writer appends the same
    /// imported delta again.
    func markImportLandingAbsorbed(_ landingID: String) {
        guard absorbedImportLandingIDs.insert(landingID).inserted else { return }
        absorbedImportLandingOrder.append(landingID)
        while absorbedImportLandingOrder.count > Self.absorbedImportLandingLimit {
            let retired = absorbedImportLandingOrder.removeFirst()
            absorbedImportLandingIDs.remove(retired)
        }
    }

    /// Rebase a live editor's save after its CAS was rejected — an external
    /// landing (or another writer) advanced the durable entry while this
    /// keystroke was in flight. The field stays the human truth for its own
    /// text, but durable refs are unioned by stable id, so a landed import
    /// can never be dropped by a stale live list, and the newest proven
    /// landing THIS slot has not absorbed yet is folded in exactly once.
    /// Ordinary multiwindow text last-writer behavior is deliberately
    /// unchanged: only imported deltas get the fold fence.
    func liveRebasedDraft(
        text: String,
        attachments: [AttachmentRef],
        conversationID: UUID,
        knownRevision: Int?
    ) -> (text: String, attachments: [AttachmentRef]) {
        // Read the PROVEN durable state: an import placement still awaiting
        // disk verification is not unioned in (see `PendingImportedCommit`),
        // so a failed write plus the source's staged-file discard can never
        // leave a newer human revision pointing at deleted bytes.
        let durable = entry(for: conversationID)
        var mergedText = text
        var mergedAttachments = ShareDraftMerger.mergedAttachments(
            existing: durable?.attachments ?? [], incoming: attachments
        )
        if let landing = latestImportedDraftLanding,
           landing.conversationID == conversationID,
           (knownRevision ?? 0) < landing.landedRevision,
           !isImportLandingAbsorbed(landing.landingID) {
            mergedText = ShareDraftMerger.mergedText(
                existing: mergedText, incoming: landing.incomingText
            )
            mergedAttachments = ShareDraftMerger.mergedAttachments(
                existing: mergedAttachments, incoming: landing.addedAttachments
            )
            markImportLandingAbsorbed(landing.landingID)
        }
        return (mergedText, mergedAttachments)
    }

    /// Stable identity for the Home launchpad draft. Independent of the
    /// per-launch draft conversation UUID that Home rotates after each send.
    nonisolated static var homeDraftID: UUID {
        if isHomeComposerUITestEnabled {
            return UUID(uuidString: "B8C9FB32-82EC-4D16-BEA3-29DA33B18302")!
        }
        return PersistedDocument.homeDraftID
    }

    /// A separate DEBUG-only draft identity protects the reused simulator's
    /// unsent Home draft; no qualification text can overwrite that slot.
    nonisolated static var isHomeComposerUITestEnabled: Bool {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        return args.contains("-ui-testing") && args.contains("--ui-test-home-composer")
        #else
        return false
        #endif
    }

    static let shared = ComposerDraftStore()

    /// Debounce window for persisting typing bursts.
    static let writeDebounce: DispatchTimeInterval = .milliseconds(300)

    /// Visible result of the most recent save attempt.
    @Published private(set) var lastWriteState: WriteState = .idle

    private var entries: [UUID: Entry]
    /// Unsettled handoff receipts keyed by inbox entry id, so distinct
    /// entries with identical payloads stay distinct. Serialized with every
    /// snapshot (never with drafts alone) and deliberately NOT bucketed:
    /// temporary-chat ids never receive inbox handoffs, and the receipt
    /// survives ordinary edits, clears and sends until its source settles.
    private var handoffs: [UUID: ShortcutHandoffReceipt] = [:]
    /// Landed external-import deltas keyed by stable landing id. Serialized
    /// with every snapshot (like the receipt ledger) so a placement's exact
    /// delta reaches disk ATOMICALLY with its receipt, and `settleHandoff`
    /// (after the source ack) retires both together.
    private var landingProofs: [String: ImportedDraftProof] = [:]
    /// Temporary-chat drafts live in a RAM-only bucket: `submitSnapshot`
    /// serializes `entries` alone (plus the durable receipt ledger), so
    /// lifecycle flushes can never persist an ephemeral draft, regardless
    /// of when the exclusion flag changes.
    private var ephemeralEntries: [UUID: Entry] = [:]
    /// Conversation ids whose drafts must stay in `ephemeralEntries`.
    private var temporaryExcludedIDs: Set<UUID> = []
    /// A load failure stays visible until one healthy snapshot is written, so
    /// the notice cannot disappear on the first flush before anything new was
    /// actually persisted.
    private var pendingLoadFailure: String?
    /// Why the on-disk baseline is not yet established. While non-nil, the
    /// write pipeline MUST NOT overwrite `fileURL`: either its bytes were
    /// never read (`unreadableRead`) or a corrupt original could not be
    /// backed up (`unpreservedOriginal`).
    private var pendingLoadRecovery: PendingLoadRecovery?
    /// Slots written while the disk baseline was unresolved. Their local
    /// edits are newer human input and win over a late-arriving disk read.
    private var locallyWrittenDuringRecovery: Set<UUID> = []
    /// Slots explicitly cleared while the disk baseline was unresolved. A
    /// late-arriving disk read must never resurrect them.
    private var locallyDeletedDuringRecovery: Set<UUID> = []
    /// Highest revision ever issued per conversation. `clear` removes the
    /// entry but keeps this floor, so a stale async writer holding an older
    /// revision is still rejected after the sequence would have restarted.
    private var revisionFloor: [UUID: Int] = [:]
    /// Monotonic identity of each conversation's *text* alone: every real
    /// text change advances it (even one that returns to an earlier string),
    /// while attachment-only and selection-only updates do not. Send commits
    /// compare it instead of string equality. Deliberately in-memory: a token
    /// only has to outlive one in-flight send, and a relaunch starts a new
    /// draft epoch anyway.
    private var textRevisions = ComposerDraftTextRevisions()
    private let fileURL: URL
    private let writeQueue: DispatchQueue
    private let readDataOverride: (@Sendable (URL) throws -> Data)?
    private let preserveFileOverride: (@Sendable (URL) -> URL?)?
    /// Monotonic revision of the in-memory snapshot, bumped by every
    /// mutation. Snapshots are submitted with it; an older snapshot that is
    /// still queued when a newer one arrives is skipped.
    private var snapshotVersion: UInt64 = 0
    private var submittedVersion: UInt64 = 0
    private let writer = DraftWriteTracker()
    private var pendingWrite: DispatchWorkItem?
    private var cancellables: [NSObjectProtocol] = []

    /// An unresolved initial load. Neither case may overwrite `fileURL`
    /// until the read is retried or the original bytes are safely preserved.
    private enum PendingLoadRecovery: Equatable {
        /// `fileURL` could not be read (transient I/O, data protection or
        /// permission). Its bytes were never seen: never quarantine or
        /// overwrite it; retry the read and merge instead.
        case unreadableRead(message: String)
        /// `fileURL` was read but held corrupt entries (or was wholly
        /// undecodable), and moving/copying it aside failed. Recovered good
        /// drafts stay editable in memory, but `fileURL` stays untouched
        /// until a backup succeeds.
        case unpreservedOriginal(message: String)
    }

    convenience init() {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        )[0].appendingPathComponent("ComposerDrafts", isDirectory: true)
        self.init(fileURL: base.appendingPathComponent("drafts.json"))
    }

    init(
        fileURL: URL,
        writeQueue: DispatchQueue? = nil,
        readData: (@Sendable (URL) throws -> Data)? = nil,
        preserveFile: (@Sendable (URL) -> URL?)? = nil
    ) {
        self.fileURL = fileURL
        self.readDataOverride = readData
        self.preserveFileOverride = preserveFile
        // Deliberately no explicit QoS class: an item submitted from the main
        // actor runs at that thread's class. `flushAndWait` PARKS the main
        // thread while it waits for this queue, so a queue pinned to a lower
        // class inverts the dependency and the write attempt can miss the
        // deadline even though nothing is wrong on disk (canonical-iPad native
        // run: a blocked durable path plus a 1 s bounded flush left
        // `lastWriteState` `.pending` because the utility work item had not
        // run yet). Serialization still never runs on the main thread, so
        // keystrokes are not delayed; only the awaited durability work
        // inherits the class of the thread waiting for it.
        self.writeQueue = writeQueue ?? DispatchQueue(
            label: "app.floe.composer-drafts.write"
        )
        var loaded: [UUID: Entry] = [:]
        var loadedHandoffs: [UUID: ShortcutHandoffReceipt] = [:]
        var loadedLandingProofs: [String: ImportedDraftProof] = [:]
        var loadFailure: String?
        var recovery: PendingLoadRecovery?
        var decodedBaseline: DecodedDraftDocument?
        var scheduleRecoveredRewrite = false
        let reader = readData ?? Self.readData(from:)
        switch Self.readDiskDocument(at: fileURL, readData: reader) {
        case .absent:
            break
        case .unreadable(let error):
            // A READ failure is not evidence of corruption: never move the
            // file aside or overwrite it. Keep it retryable instead.
            let message = Self.readFailureMessage(error)
            loadFailure = message
            recovery = .unreadableRead(message: message)
            FloeLogger(category: .app).error(
                "composerDraftStoreReadFailed error=\(error.localizedDescription)"
            )
        case .read(let data):
            do {
                let decoded = try Self.decodeDocument(data)
                decodedBaseline = decoded
                loaded = decoded.drafts
                loadedHandoffs = decoded.handoffs
                loadedLandingProofs = decoded.landingProofs
                if decoded.hasCorruption {
                    let recoveredAny = !loaded.isEmpty || !loadedHandoffs.isEmpty
                        || !loadedLandingProofs.isEmpty
                    switch Self.preserveOriginal(at: fileURL, preserve: preserveFile) {
                    case .absent:
                        loadFailure = FloeL10n.l(
                            "chat.composer_draft_store.the_draft_file_could_not_be",
                            FloeL10n.l("chat.composer_draft_store.not_kept"),
                            decoded.corruptionDescription
                        )
                        scheduleRecoveredRewrite = recoveredAny
                    case .preserved(let preserved):
                        loadFailure = FloeL10n.l(
                            "chat.composer_draft_store.the_draft_file_could_not_be",
                            preserved.lastPathComponent,
                            decoded.corruptionDescription
                        )
                        scheduleRecoveredRewrite = recoveredAny
                    case .unavailable:
                        // Backup impossible: keep recovered good drafts in
                        // memory, but never overwrite the original on disk.
                        let message = Self.unpreservedOriginalMessage(
                            detail: decoded.corruptionDescription
                        )
                        loadFailure = message
                        recovery = .unpreservedOriginal(message: message)
                    }
                    FloeLogger(category: .app).error(
                        "composerDraftStoreEntriesIsolated recovered=\(loaded.count) skipped=\(decoded.skippedCount) blocked=\(recovery != nil)"
                    )
                }
            } catch {
                // Wholly undecodable document: no entry could be isolated.
                switch Self.preserveOriginal(at: fileURL, preserve: preserveFile) {
                case .absent:
                    loadFailure = FloeL10n.l(
                        "chat.composer_draft_store.the_draft_file_could_not_be",
                        FloeL10n.l("chat.composer_draft_store.not_kept"),
                        error.localizedDescription
                    )
                case .preserved(let preserved):
                    loadFailure = FloeL10n.l(
                        "chat.composer_draft_store.the_draft_file_could_not_be",
                        preserved.lastPathComponent,
                        error.localizedDescription
                    )
                case .unavailable:
                    let message = Self.unpreservedOriginalMessage(
                        detail: error.localizedDescription
                    )
                    loadFailure = message
                    recovery = .unpreservedOriginal(message: message)
                }
                FloeLogger(category: .app).error(
                    "composerDraftStoreDecodeFailed blocked=\(recovery != nil) error=\(error.localizedDescription)"
                )
            }
        }
        self.entries = loaded
        self.handoffs = loadedHandoffs
        self.landingProofs = loadedLandingProofs
        // A successfully read document IS the disk state: its receipts are
        // proven on disk (this is the crash-between-durable-write-and-ack
        // recovery path), and its draft map is the baseline the content-aware
        // import proof reads. A missing file proves nothing; a failed read or
        // wholly undecodable file seeds nothing, so no claim can be
        // acknowledged until a future write lands.
        if let decodedBaseline {
            writer.seedPersisted(
                receipts: Set(decodedBaseline.handoffs.values),
                drafts: decodedBaseline.drafts
            )
        }
        self.pendingLoadRecovery = recovery
        switch recovery {
        case .unreadableRead(let message):
            writer.setWriteBlock(.unresolvedRead(message))
        case .unpreservedOriginal(let message):
            writer.setWriteBlock(.unpreservedOriginal(message))
        case .none:
            break
        }
        if let loadFailure {
            self.pendingLoadFailure = loadFailure
            self.lastWriteState = .failed(message: loadFailure)
        }
        if scheduleRecoveredRewrite {
            // Persist the recovered good entries into a clean document so a
            // relaunch restores them from `fileURL` (the original bytes are
            // already safe in the preserved sidecar). The load notice stays
            // visible until this snapshot is verified on disk.
            markDirty()
        }
        // Flushing on lifecycle transitions keeps "switch task / background
        // / quit" lossless even when the debounce window has not elapsed.
        // Backgrounding and termination wait (bounded) for the newest
        // snapshot; resigning active is a quick non-blocking flush.
        let center = NotificationCenter.default
        cancellables = [
            center.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil, queue: nil
            ) { [weak self] _ in
                Task { @MainActor in self?.flushForLifecycle(timeout: 2) }
            },
            center.addObserver(
                forName: UIApplication.willResignActiveNotification,
                object: nil, queue: nil
            ) { [weak self] _ in Task { @MainActor in self?.flush() } },
            center.addObserver(
                forName: UIApplication.willTerminateNotification,
                object: nil, queue: nil
            ) { [weak self] _ in
                Task { @MainActor in self?.flushForLifecycle(timeout: 2) }
            },
        ]
    }

    // MARK: - Reads

    /// Slot state with any unverified in-flight import placement hidden, but
    /// WITHOUT the pending-send projection. Send bookkeeping must keep its
    /// own raw comparison semantics, yet it may never carry an unproven
    /// imported ref into a newer revision: if the write then fails, the source
    /// discards those staged bytes and the draft would point at deleted files.
    /// A later successful landing re-applies the proven delta onto whatever
    /// the send produced (see `acceptImportedDraft`).
    private func provenStoredEntry(for conversationID: UUID) -> Entry? {
        if let pending = pendingImportedCommit, pending.conversationID == conversationID,
           bucket(for: conversationID)[conversationID]?.revision == pending.placementRevision {
            return pending.baseEntry
        }
        return bucket(for: conversationID)[conversationID]
    }

    /// Public read surface. Live rebased saves, reconstructed editors,
    /// `ThreadDetailViewModel.refreshDraftFromDurableStore` and the import
    /// destination snapshot all read through here, so an unproven imported
    /// ref is never unioned into a newer human revision or rendered as if it
    /// were durable. The write pipeline itself uses `bucket(for:)`, so the
    /// receipt and its placed text still reach disk as ONE snapshot.
    func entry(for conversationID: UUID) -> Entry? {
        guard var value = provenStoredEntry(for: conversationID) else { return nil }
        if let pending = pendingSend(for: conversationID), value.text == pending.text {
            value.text = ""
            let sentIDs = Set(pending.attachments.map(\.id))
            value.attachments.removeAll { sentIDs.contains($0.id) }
            value.selectionLocation = nil; value.selectionLength = nil
        }
        return value
    }

    func text(for conversationID: UUID) -> String {
        entry(for: conversationID)?.text ?? ""
    }

    func attachments(for conversationID: UUID) -> [AttachmentRef] {
        entry(for: conversationID)?.attachments ?? []
    }

    // MARK: - Load recovery

    /// True while a failed initial read or an unbacked-up corrupt original
    /// still blocks overwriting the on-disk draft document.
    var hasPendingLoadRecovery: Bool {
        pendingLoadRecovery != nil
    }

    /// Retries a failed initial read, or backs up a corrupt original that
    /// could not be preserved earlier. Also invoked automatically before a
    /// snapshot flush. A late read merges UNDER newer local input and keeps
    /// explicit local deletions deleted; `fileURL` is only writable once a
    /// baseline is established or the original bytes are provably backed up.
    /// Returns true when `fileURL` is safe to write.
    @discardableResult
    func retryPendingLoad() -> Bool {
        guard let recovery = pendingLoadRecovery else { return true }
        switch recovery {
        case .unpreservedOriginal(let message):
            switch Self.preserveOriginal(at: fileURL, preserve: preserveFileOverride) {
            case .absent, .preserved:
                pendingLoadRecovery = nil
                writer.clearWriteBlockAndFailure()
                if snapshotVersion == 0, !entries.isEmpty || !handoffs.isEmpty || !landingProofs.isEmpty {
                    // Recovered good entries from a corrupt original still
                    // need a clean rewrite now that the original is backed up.
                    markDirty()
                }
                syncWriteState()
                return true
            case .unavailable:
                pendingLoadFailure = message
                writer.setWriteBlock(.unpreservedOriginal(message))
                syncWriteState()
                return false
            }
        case .unreadableRead:
            switch Self.readDiskDocument(
                at: fileURL,
                readData: readDataOverride ?? Self.readData(from:)
            ) {
            case .unreadable(let error):
                let message = Self.readFailureMessage(error)
                pendingLoadFailure = message
                pendingLoadRecovery = .unreadableRead(message: message)
                writer.setWriteBlock(.unresolvedRead(message))
                syncWriteState()
                return false
            case .absent:
                pendingLoadRecovery = nil
                writer.clearWriteBlockAndFailure()
                pendingLoadFailure = nil
                if !locallyWrittenDuringRecovery.isEmpty || !locallyDeletedDuringRecovery.isEmpty {
                    markDirty()
                }
                syncWriteState()
                return true
            case .read(let data):
                do {
                    let decoded = try Self.decodeDocument(data)
                    return mergeRecoveredDocument(decoded)
                } catch {
                    let preservedName: String
                    switch Self.preserveOriginal(at: fileURL, preserve: preserveFileOverride) {
                    case .absent:
                        preservedName = FloeL10n.l("chat.composer_draft_store.not_kept")
                    case .preserved(let url):
                        preservedName = url.lastPathComponent
                    case .unavailable:
                        let message = Self.unpreservedOriginalMessage(
                            detail: error.localizedDescription
                        )
                        pendingLoadFailure = message
                        pendingLoadRecovery = .unpreservedOriginal(message: message)
                        writer.setWriteBlock(.unpreservedOriginal(message))
                        syncWriteState()
                        return false
                    }
                    pendingLoadRecovery = nil
                    writer.clearWriteBlockAndFailure()
                    pendingLoadFailure = FloeL10n.l(
                        "chat.composer_draft_store.the_draft_file_could_not_be",
                        preservedName,
                        error.localizedDescription
                    )
                    if !locallyWrittenDuringRecovery.isEmpty || !locallyDeletedDuringRecovery.isEmpty {
                        markDirty()
                    }
                    syncWriteState()
                    return true
                }
            }
        }
    }

    /// Merges a successfully retried read into the live store, preserving
    /// local writes and explicit local deletions made while the read failed.
    private func mergeRecoveredDocument(_ decoded: DecodedDraftDocument) -> Bool {
        var preservedName: String?
        if decoded.hasCorruption {
            switch Self.preserveOriginal(at: fileURL, preserve: preserveFileOverride) {
            case .absent:
                preservedName = FloeL10n.l("chat.composer_draft_store.not_kept")
            case .preserved(let url):
                preservedName = url.lastPathComponent
            case .unavailable:
                let message = Self.unpreservedOriginalMessage(
                    detail: decoded.corruptionDescription
                )
                applyRecoveredEntries(decoded)
                pendingLoadFailure = message
                pendingLoadRecovery = .unpreservedOriginal(message: message)
                writer.setWriteBlock(.unpreservedOriginal(message))
                syncWriteState()
                return false
            }
        }
        let needsPersistence = applyRecoveredEntries(decoded)
        pendingLoadRecovery = nil
        writer.clearWriteBlockAndFailure()
        pendingLoadFailure = decoded.hasCorruption
            ? FloeL10n.l(
                "chat.composer_draft_store.the_draft_file_could_not_be",
                preservedName ?? FloeL10n.l("chat.composer_draft_store.not_kept"),
                decoded.corruptionDescription
            )
            : nil
        if needsPersistence { markDirty() }
        syncWriteState()
        return true
    }

    /// Applies a disk snapshot read after an unresolved load. Untouched slots
    /// adopt the recovered disk entry; locally written slots keep their newer
    /// input and raise `revisionFloor` above the disk revision; locally
    /// deleted slots stay absent and keep a floor above the disk revision so
    /// stale async writers are still rejected. Returns true when the merged
    /// state differs from disk and needs to be persisted.
    @discardableResult
    private func applyRecoveredEntries(_ decoded: DecodedDraftDocument) -> Bool {
        // The tracker mirrors what is ACTUALLY on disk right now (before any
        // merged write lands), never unwritten local edits.
        writer.seedPersisted(
            receipts: Set(decoded.handoffs.values),
            drafts: decoded.drafts
        )
        var needsPersistence = decoded.hasCorruption
        for id in locallyDeletedDuringRecovery {
            entries.removeValue(forKey: id)
            if let diskEntry = decoded.drafts[id] {
                revisionFloor[id] = max(revisionFloor[id] ?? 0, diskEntry.revision)
                needsPersistence = true
            }
        }
        for (id, diskEntry) in decoded.drafts where !locallyDeletedDuringRecovery.contains(id) {
            revisionFloor[id] = max(revisionFloor[id] ?? 0, diskEntry.revision)
            if temporaryExcludedIDs.contains(id) {
                // Temporary chats never adopt a durable draft.
                continue
            }
            if locallyWrittenDuringRecovery.contains(id) {
                // New human input typed while the read was failing wins as a
                // whole slot; keeping its local revision lets the live editor's
                // next CAS match, while the raised floor keeps the next issued
                // revision strictly above anything seen on disk.
                needsPersistence = true
            } else {
                entries[id] = diskEntry
            }
        }
        for (entryID, receipt) in decoded.handoffs where handoffs[entryID] == nil {
            handoffs[entryID] = receipt
        }
        for (landingID, proof) in decoded.landingProofs where landingProofs[landingID] == nil {
            landingProofs[landingID] = proof
        }
        return needsPersistence
    }

    private func bucket(for conversationID: UUID) -> [UUID: Entry] {
        temporaryExcludedIDs.contains(conversationID) ? ephemeralEntries : entries
    }

    private func setEntry(_ entry: Entry?, for conversationID: UUID) {
        if temporaryExcludedIDs.contains(conversationID) {
            ephemeralEntries[conversationID] = entry
        } else {
            entries[conversationID] = entry
        }
    }

    /// Installed by ConversationCenter when a conversation enters or leaves
    /// temporary mode. Excluded ids never touch the serialized bucket; the
    /// RAM copy is dropped on unexclude so no ephemeral text can flush late.
    func setTemporaryDraftExcluded(_ conversationID: UUID, _ excluded: Bool) {
        if excluded {
            temporaryExcludedIDs.insert(conversationID)
        } else {
            temporaryExcludedIDs.remove(conversationID)
            ephemeralEntries.removeValue(forKey: conversationID)
        }
    }

    /// Moves the RAM-only ephemeral draft into the durable bucket, keeping
    /// the text and staged attachments and preserving revision monotonicity
    /// (the entry continues above both the old ephemeral revision and the
    /// durable floor, so an async A→B→A merge can never resurrect a stale
    /// generation). Called by ConversationCenter ONLY on a successful
    /// Keep-as-saved promotion; End keeps dropping.
    @discardableResult
    func moveEphemeralEntryToDurable(for conversationID: UUID) -> Entry? {
        guard temporaryExcludedIDs.contains(conversationID),
              let ephemeral = ephemeralEntries[conversationID] else { return nil }
        var migrated = ephemeral
        migrated.revision = max(
            ephemeral.revision,
            entries[conversationID]?.revision ?? 0,
            revisionFloor[conversationID] ?? 0
        ) + 1
        migrated.updatedAt = Date()
        temporaryExcludedIDs.remove(conversationID)
        ephemeralEntries.removeValue(forKey: conversationID)
        entries[conversationID] = migrated
        if pendingLoadRecovery != nil {
            locallyWrittenDuringRecovery.insert(conversationID)
            locallyDeletedDuringRecovery.remove(conversationID)
        }
        markDirty()
        return migrated
    }

    /// Captures the identity of a conversation's text right now; pass the
    /// token to `clearAfterSend` so only that exact text can be committed
    /// away. A send that starts before any edit and commits after the user
    /// retyped the same string gets a mismatched token and keeps the draft.
    func sendCommitToken(for conversationID: UUID) -> SendCommitToken {
        textRevisions.token(for: conversationID)
    }

    // MARK: - Writes

    /// Stores the draft and returns the new revision. When `expectedRevision`
    /// is supplied it must match the stored one, otherwise the write is
    /// rejected as stale (returns nil) and newer text survives.
    @discardableResult
    func save(
        text: String,
        attachments: [AttachmentRef] = [],
        conversationID: UUID,
        selection: NSRange? = nil,
        expectedRevision: Int? = nil
    ) -> Int? {
        // Read the ROUTED bucket: for temporary ids the ephemeral entry holds
        // the current revision, so the guard below actually matches and the
        // fallback unguarded save stops running on every temp keystroke.
        let current = bucket(for: conversationID)[conversationID]
        if let expectedRevision, current?.revision != expectedRevision {
            return nil
        }
        let base = max(current?.revision ?? 0, revisionFloor[conversationID] ?? 0)
        let next = base + 1
        var entry = current ?? Entry(
            text: "", attachments: [], revision: 0,
            updatedAt: Date(), selectionLocation: nil, selectionLength: nil
        )
        // The text generation tracks the *text*: a real change always
        // advances it (A → B → A is two changes, never zero), while an
        // attachment-only update leaves it where it was.
        let pending = pendingSend(for: conversationID)
        let maskedEmpty = pending != nil && text.isEmpty && entry.text == pending?.text
        let storedText = maskedEmpty ? entry.text : text
        let textChanged = pending != nil ? (!maskedEmpty && !text.isEmpty) : storedText != entry.text
        if textChanged {
            textRevisions.advance(for: conversationID)
        }
        entry.text = storedText
        if maskedEmpty, let pending {
            let sentIDs = Set(pending.attachments.map(\.id))
            let preserved = current?.attachments.filter { sentIDs.contains($0.id) } ?? []
            entry.attachments = preserved + attachments.filter { value in !preserved.contains(where: { $0.id == value.id }) }
        } else { entry.attachments = attachments }
        entry.revision = next
        entry.updatedAt = Date()
        if let selection {
            entry.selectionLocation = selection.location
            entry.selectionLength = selection.length
        }
        setEntry(entry, for: conversationID)
        if pendingLoadRecovery != nil {
            locallyWrittenDuringRecovery.insert(conversationID)
            locallyDeletedDuringRecovery.remove(conversationID)
        }
        markDirty()
        return next
    }

    /// Selection-only updates never bump the revision: caret moves are not
    /// draft edits and must not invalidate in-flight merge revisions.
    func updateSelection(_ selection: NSRange?, conversationID: UUID) {
        guard var entry = bucket(for: conversationID)[conversationID] else { return }
        entry.selectionLocation = selection?.location
        entry.selectionLength = selection?.length
        entry.updatedAt = Date()
        setEntry(entry, for: conversationID)
        markDirty()
    }

    /// Removes the draft after a successful send (or a deleted conversation).
    /// The revision floor stays behind, so a stale async writer holding an
    /// older revision is rejected instead of matching a fresh entry. The
    /// text generation advances too: text saved after a clear is a new draft,
    /// never the one a pre-clear send token captured.
    func clear(conversationID: UUID) {
        pendingSends = pendingSends.filter { $0.value.conversationID != conversationID }
        if sendHandoffUpdate?.conversationID == conversationID { sendHandoffUpdate = nil }
        // Always drop both buckets: exclusion state must never resurrect a
        // stale durable draft for a converted temporary id.
        var removed = entries.removeValue(forKey: conversationID)
        if let ephemeral = ephemeralEntries.removeValue(forKey: conversationID) {
            removed = removed ?? ephemeral
        }
        if pendingLoadRecovery != nil {
            // Explicit deletion while the disk baseline is unresolved: record
            // a tombstone even when the entry has not been read into memory,
            // so a late recovery merge can never resurrect this draft.
            locallyDeletedDuringRecovery.insert(conversationID)
            locallyWrittenDuringRecovery.remove(conversationID)
        }
        guard let removed else {
            if pendingLoadRecovery != nil {
                textRevisions.advance(for: conversationID)
                markDirty()
            }
            return
        }
        revisionFloor[conversationID] = max(
            revisionFloor[conversationID] ?? 0, removed.revision
        )
        textRevisions.advance(for: conversationID)
        markDirty()
    }

    /// Commits a successful send without erasing work started while the send
    /// was in flight:
    /// - the sent text is dropped only while the store still holds the exact
    ///   text generation the send started from (`sendToken`) and that text is
    ///   still the sent one (or the field was emptied as part of the send);
    ///   newer text — including a retyped A → B → A — survives,
    /// - only the attachment refs that were part of the send are dropped;
    ///   attachments staged during the send keep their own identity.
    /// A nil `sendToken` keeps the pre-identity text comparison for callers
    /// that do not capture a generation.
    /// Returns true when the entry existed and was reconciled.
    @discardableResult
    func clearAfterSend(
        conversationID: UUID,
        sentText: String,
        sentAttachments: [AttachmentRef] = [],
        sendToken: SendCommitToken? = nil
    ) -> Bool {
        guard let current = provenStoredEntry(for: conversationID) else { return false }
        let sentIDs = Set(sentAttachments.map(\.id))
        let remaining = current.attachments.filter { !sentIDs.contains($0.id) }
        let identityMatches = sendToken.map { textRevisions.matches($0, for: conversationID) } ?? true
        let consumedText = identityMatches
            && (current.text == sentText || current.text.isEmpty)
        if consumedText, remaining.isEmpty {
            clear(conversationID: conversationID)
            return true
        }
        var entry = current
        if consumedText { entry.text = "" }
        entry.attachments = remaining
        entry.revision = max(current.revision, revisionFloor[conversationID] ?? 0) + 1
        entry.updatedAt = Date()
        setEntry(entry, for: conversationID)
        markDirty()
        return true
    }

    // MARK: - Persistence

    /// Writes the latest in-memory state immediately, cancelling any
    /// debounced write. The snapshot is captured on the main actor; encoding
    /// and the atomic write happen on the serial background queue.
    func flush() {
        pendingWrite?.cancel()
        pendingWrite = nil
        submitSnapshot()
        syncWriteState()
    }

    /// Verified durable commit for ONE destination-checked handoff (the
    /// Shortcuts draft inbox). The debounced typing path acknowledges only an
    /// in-memory assignment; this primitive is the durable counterpart: it
    /// applies the exact write (rejected when `expectedRevision` no longer
    /// matches, so newer human content is never overwritten), stages the
    /// handoff receipt in the SAME snapshot as the placed text, cancels the
    /// pending debounce, submits immediately with a must-land guarantee (a
    /// placement snapshot is never skipped as "superseded" while its receipt
    /// would move on to a later snapshot — later snapshots may still carry
    /// the receipt, but the placed text itself is guaranteed to have reached
    /// disk), and suspends — without blocking the main thread — until the
    /// newest snapshot is on disk.
    ///
    /// Returns true ONLY when the bytes (text, receipt AND landing proof)
    /// are verified durable; callers may acknowledge their source record
    /// with that result and nothing less. The wait resolves exactly on the
    /// serial writer's ACTUAL completion of THIS snapshot — never a
    /// fire-and-forget flush presented as proof, and never a wall-clock
    /// timeout that could report failure while the submitted write can
    /// still land later and publish imported refs (the ownership invariant
    /// that makes the caller-side deferral safe: while this call is
    /// suspended nothing is published, no result reaches the intake, and no
    /// ack or staged-file discard can race an in-flight placement). It
    /// suspends instead of parking the main actor; boundedness comes from
    /// the serial pipeline itself (the must-land block runs exactly once)
    /// and from the caller's attempt loop. On a failed write the method
    /// rolls back exactly its own mutation: the shared slot is restored (so
    /// the handoff stays retryable and the failure does not leave an
    /// occupied slot that would block every later delivery) ONLY while the
    /// slot still holds this commit's content — a newer human edit, clear,
    /// or send during the suspension always wins and is never rolled back —
    /// and the unverified receipt and landing proof are removed (back to
    /// whatever a previous verified placement left), so a disk failure can
    /// never produce a receipt-backed ack of bytes the disk does not hold.
    func commitDurable(
        text: String,
        attachments: [AttachmentRef] = [],
        conversationID: UUID,
        expectedRevision: Int?,
        handoff: ShortcutHandoffReceipt? = nil,
        landingProof: ImportedDraftProof? = nil,
        onPlacement: (@MainActor (Int) -> Void)? = nil
    ) async -> Bool {
        let previous = bucket(for: conversationID)[conversationID]
        let previousReceipt = handoff.flatMap { handoffs[$0.entryID] }
        let previousProof = landingProof.flatMap { landingProofs[$0.landingID] }
        guard save(
            text: text, attachments: attachments,
            conversationID: conversationID, expectedRevision: expectedRevision
        ) != nil else { return false }
        let commitRevision = bucket(for: conversationID)[conversationID]?.revision
        if let commitRevision {
            // Synchronous placement report BEFORE the disk wait: the import
            // landing fence records exactly which revision is unproven, so no
            // reader or rebased live save can treat the placement as durable
            // while this call is suspended.
            onPlacement?(commitRevision)
        }
        if let handoff {
            // Same main-actor turn as the save above: the snapshot submitted
            // below serializes text, receipt and landing proof as ONE atomic
            // document version. Distinct entry ids never collapse.
            handoffs[handoff.entryID] = handoff
        }
        if let landingProof {
            landingProofs[landingProof.landingID] = landingProof
        }
        pendingWrite?.cancel()
        pendingWrite = nil
        let version = snapshotVersion
        submitSnapshot(requiringLanding: handoff != nil)
        let tracker = self.writer
        let placed = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            // The write queue is serial and the snapshot closure was enqueued
            // synchronously above: this closure runs directly after it, so
            // the bookkeeping it reads reflects exactly this snapshot's own
            // must-land attempt. There is deliberately NO timeout resume
            // here: resolving early while this write could still land would
            // hand the caller a failure verdict for bytes that may yet
            // publish imported refs — the intake would discard staged files
            // the disk then references. The await ends only on the writer's
            // actual completion.
            writeQueue.async {
                continuation.resume(
                    returning: tracker.persistedVersion >= version && tracker.lastFailure == nil
                )
            }
        }
        if placed { return true }
        // The bytes never reached disk. Undo this commit's own mutation so
        // the shared slot does not stay occupied while the VM field is empty
        // (that asymmetry is what made failed writes permanently retry-
        // blocking). Never roll back newer human content: restore only while
        // the slot still holds exactly what this commit wrote.
        let current = bucket(for: conversationID)[conversationID]
        if current?.revision == commitRevision, current?.text == text {
            setEntry(previous, for: conversationID)
            if previous == nil {
                locallyWrittenDuringRecovery.remove(conversationID)
            }
            // The rollback is itself a text change: the generation advances
            // so a token captured against the failed placement can never be
            // mistaken for the restored draft.
            textRevisions.advance(for: conversationID)
        }
        if let handoff, handoffs[handoff.entryID] == handoff {
            handoffs[handoff.entryID] = previousReceipt
        }
        if let landingProof, landingProofs[landingProof.landingID] == landingProof {
            landingProofs[landingProof.landingID] = previousProof
        }
        markDirty()
        return false
    }

    /// True only when the most recent write pipeline VERIFIED this exact
    /// receipt on disk: the same snapshot carried it, its bytes landed, and
    /// (for a fresh process) it came out of the readable draft document.
    /// In-memory staging and equality inference are NOT proof — a settle
    /// that acknowledges on anything less would credit an undelivered or
    /// unrelated entry. Callers must ALSO hold the ownership invariant that
    /// a receipt is only ever staged in the same main-actor turn in which
    /// the live composer synchronously accepted the text; disk proof then
    /// means a VISIBLE acceptance already happened.
    ///
    /// For an EXTERNAL import landing (one with an `ImportedDraftProof`)
    /// the check is deliberately content-aware: the most recent snapshot
    /// that actually reached disk must still carry the landed delta (the
    /// incoming text — a PRESENCE gate for an already-acked envelope, never
    /// a merge/idempotence guess — and every incoming item id). A later
    /// persisted human snapshot that dropped the imported bytes therefore
    /// can no longer acknowledge on the earlier placement's receipt; the
    /// intake re-lands instead, which is what closes the post-ack loss
    /// window. Ordinary handoff receipts (Shortcuts inbox placements without
    /// a landing proof) keep the pure ledger semantics.
    func handoffReceiptOnDisk(_ receipt: ShortcutHandoffReceipt) -> Bool {
        guard writer.persistedReceipts.contains(receipt) else { return false }
        guard let proof = landingProofs.values.first(where: { $0.receipt == receipt }) else {
            return true
        }
        let landed = writer.lastLandedDrafts[proof.conversationID]
        let trimmed = proof.incomingText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, landed?.text.contains(proof.incomingText) != true {
            return false
        }
        let landedIDs = Set(landed?.attachments.map(\.id) ?? [])
        return proof.incomingAttachmentIDs.allSatisfy { landedIDs.contains($0) }
    }

    /// Receipts still awaiting their source ack, in memory. The ledger is
    /// the unsettled-evidence surface: a staged receipt means the composer
    /// already accepted that draft, and it survives ordinary edits, clears
    /// and sends until `settleHandoff` (after ack) retires it. There is
    /// deliberately NO withdrawal primitive: with render-before-persist, a
    /// failure to durable-verify rolls back inside `commitDurable` itself
    /// (never reaching disk), and a landed receipt always follows a real
    /// acceptance, so no "unrendered success" state exists to retract.
    var unsettledHandoffReceipts: [ShortcutHandoffReceipt] {
        handoffs.values.sorted { $0.entryID.uuidString < $1.entryID.uuidString }
    }

    /// Post-ack housekeeping: the source record is settled, so the receipt
    /// evidence retires. Ordinary debounced persistence follows; the ack
    /// itself is already durable in the source store either way. A receipt
    /// that lingers on disk after its row was acknowledged or tombstoned is
    /// INERT forever: `ack` requires the row to still be `claimed` with
    /// exactly this token, and an acknowledged row is gone (or a delivered
    /// tombstone that can never be re-claimed), so nothing can settle on the
    /// stale bytes a second time.
    func settleHandoff(entryID: UUID, claimToken: String) {
        guard let receipt = handoffs[entryID], receipt.claimToken == claimToken else { return }
        handoffs[entryID] = nil
        // Retire the import landing proof together with its receipt: once
        // the source is acknowledged, later human edits own the draft and
        // no recovery pass may still consult this landing's disk proof.
        if landingProofs.first(where: { $0.value.receipt == receipt }) != nil {
            landingProofs = landingProofs.filter { $0.value.receipt != receipt }
        }
        markDirty()
    }

    /// Bounded flush for lifecycle transitions: waits up to `timeout` for the
    /// newest snapshot to reach disk and returns whether it did. The main
    /// thread is only parked during a background/terminate transition.
    @discardableResult
    func flushAndWait(timeout: TimeInterval = 2) -> Bool {
        pendingWrite?.cancel()
        pendingWrite = nil
        let version = snapshotVersion
        submitSnapshot()
        // The signal is enqueued behind the submitted snapshot on the serial
        // queue, so a completed wait means exactly this attempt finished (and
        // a failed attempt already published its failure). The writer runs at
        // this parked thread's class (see init): if the deadline expires
        // before the attempt was scheduled, nothing has failed yet and
        // `syncWriteState` honestly stays `.pending`.
        let semaphore = DispatchSemaphore(value: 0)
        writeQueue.async { semaphore.signal() }
        let finished = semaphore.wait(timeout: .now() + timeout) == .success
        clearResolvedLoadFailureIfPersisted()
        syncWriteState()
        return finished && writer.persistedVersion >= version && writer.lastFailure == nil
    }

    private func flushForLifecycle(timeout: TimeInterval) {
        if !flushAndWait(timeout: timeout) {
            FloeLogger(category: .app).error(
                "composerDraftFlushIncomplete timeout=\(timeout) failure=\(writer.lastFailure ?? "none")"
            )
        }
    }

    private func markDirty() {
        snapshotVersion += 1
        scheduleWrite()
    }

    private func scheduleWrite() {
        pendingWrite?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.flush()
        }
        pendingWrite = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.writeDebounce, execute: work)
    }

    /// Submits the current snapshot for background serialization. A snapshot
    /// older than one already submitted is skipped; a pending debounce for
    /// the same version is not resubmitted. A `requiringLanding` snapshot (a
    /// handoff placement being durably verified) is NEVER skipped: its exact
    /// bytes must reach disk once, even when a newer human-edit snapshot is
    /// already queued behind it. That ordering guarantee is what makes a
    /// landed receipt mean "the accepted text was on disk" — a later snapshot
    /// may carry the receipt forward while a human edit extends or replaces
    /// the draft text after acceptance, but the accepted placement itself is
    /// proven by the snapshot that had to land.
    private func submitSnapshot(requiringLanding: Bool = false) {
        if pendingLoadRecovery != nil {
            // Retry a failed initial read BEFORE capturing the snapshot so
            // recovered entries merge under (never over) newer local edits
            // and explicit local deletions.
            _ = retryPendingLoad()
        }
        pendingWrite?.cancel()
        pendingWrite = nil
        let version = snapshotVersion
        if version == submittedVersion,
           writer.persistedVersion >= version,
           writer.lastFailure == nil,
           !writer.hasWriteBlock {
            return
        }
        submittedVersion = version
        let snapshot = entries
        let receiptSnapshot = handoffs
        let proofSnapshot = landingProofs
        let verifiedReceipts = Set(receiptSnapshot.values)
        let url = fileURL
        let preserveFile = preserveFileOverride
        let writer = self.writer
        writer.begin(version: version, mustLand: requiringLanding)
        lastWriteState = .pending
        writeQueue.async { [weak self] in
            // A newer snapshot was requested while this one waited. Writing
            // this older state would only be overwritten — skip it, unless
            // this version is a handoff placement that must land.
            guard writer.latestRequested <= version || writer.requiresLanding(version) else {
                Task { @MainActor [weak self] in self?.syncWriteState() }
                return
            }
            do {
                switch writer.currentWriteBlock {
                case .none:
                    break
                case .unresolvedRead(let message):
                    // Never overwrite a file whose bytes we failed to read.
                    throw DraftWriteBlockedError(message: message)
                case .unpreservedOriginal(let message):
                    // Never overwrite an unbacked-up original: a backup must
                    // succeed first, even if the file itself is writable.
                    guard Self.preserveOriginal(at: url, preserve: preserveFile).allowsOverwrite else {
                        throw DraftWriteBlockedError(message: message)
                    }
                    writer.clearWriteBlockAfterPreservation()
                }
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let data = try Self.encodeDocument(
                    drafts: snapshot,
                    handoffs: receiptSnapshot,
                    landingProofs: proofSnapshot
                )
                try data.write(to: url, options: .atomic)
                // The tracker remembers the FULLY landed document state:
                // drafts (for the content-aware disk proof of import
                // landings) and receipts. A failed write leaves it at the
                // last snapshot that really reached disk.
                writer.complete(
                    version: version,
                    receipts: verifiedReceipts,
                    drafts: snapshot
                )
            } catch {
                writer.fail(version: version, message: error.localizedDescription)
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.clearResolvedLoadFailureIfPersisted()
                self.syncWriteState()
                if let failure = writer.lastFailure {
                    FloeLogger(category: .app).error("composerDraftPersistFailed error=\(failure)")
                }
            }
        }
    }

    /// One healthy snapshot verified on disk clears a stale load failure.
    /// Called both from the serial writer's main-actor completion and
    /// synchronously after `flushAndWait` wakes, because a parked main thread
    /// resumes before the queued completion task can run.
    private func clearResolvedLoadFailureIfPersisted() {
        guard pendingLoadFailure != nil || pendingLoadRecovery != nil else { return }
        guard writer.lastFailure == nil,
              writer.persistedVersion >= submittedVersion else { return }
        pendingLoadFailure = nil
        if case .unpreservedOriginal = pendingLoadRecovery {
            pendingLoadRecovery = nil
        }
    }

    private func syncWriteState() {
        if let failure = writer.lastFailure ?? pendingLoadFailure {
            if lastWriteState != .failed(message: failure) {
                lastWriteState = .failed(message: failure)
            }
        } else if writer.persistedVersion >= submittedVersion {
            // Nothing to flush (or the newest snapshot is on disk): idle.
            if lastWriteState != .idle { lastWriteState = .idle }
        } else if lastWriteState != .pending {
            lastWriteState = .pending
        }
    }

    private nonisolated static func readData(from url: URL) throws -> Data {
        try Data(contentsOf: url)
    }

    private enum DiskReadResult {
        case absent
        case unreadable(Error)
        case read(Data)
    }

    /// Reads the on-disk document while distinguishing a genuinely absent
    /// file from a transient/unreadable read (data protection, permission,
    /// I/O). Only a proven-missing path is `.absent`; every other read error
    /// stays retryable and must never be quarantined or overwritten.
    private nonisolated static func readDiskDocument(
        at url: URL,
        readData: (URL) throws -> Data
    ) -> DiskReadResult {
        do {
            return .read(try readData(url))
        } catch {
            return isMissingFileError(error) ? .absent : .unreadable(error)
        }
    }

    private nonisolated static func isMissingFileError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain {
            switch nsError.code {
            case CocoaError.fileReadNoSuchFile.rawValue, CocoaError.fileNoSuchFile.rawValue:
                return true
            default:
                break
            }
        }
        if nsError.domain == NSPOSIXErrorDomain {
            return nsError.code == POSIXError.ENOENT.rawValue
                || nsError.code == POSIXError.ENOTDIR.rawValue
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isMissingFileError(underlying)
        }
        return false
    }

    // MARK: - Lenient per-entry document decoding

    /// Dynamic coding key for per-key draft/ledger maps and entry fields.
    private struct DraftCodingKey: CodingKey {
        let stringValue: String
        let intValue: Int?
        init(_ string: String) {
            self.stringValue = string
            self.intValue = nil
        }
        init?(stringValue: String) { self.init(stringValue) }
        init?(intValue: Int) { return nil }
    }

    /// Decodes a `[String: Value]` JSON object one key at a time via
    /// `superDecoder(forKey:)`: a single invalid value throws only inside its
    /// own sub-decoder, so sibling entries always survive.
    private struct LossyDraftMap<Value: Decodable>: Decodable {
        var values: [String: Value] = [:]
        var failedKeys: [String] = []

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: DraftCodingKey.self)
            for key in container.allKeys {
                do {
                    let nested = try container.superDecoder(forKey: key)
                    values[key.stringValue] = try Value(from: nested)
                } catch {
                    failedKeys.append(key.stringValue)
                }
            }
        }
    }

    /// Decodes one draft entry strictly; if only an optional caret field is
    /// invalid, recovers the prompt/attachments/revision with a nil caret and
    /// flags the repair so the original bytes are still backed up.
    private struct LenientDraftEntry: Decodable {
        let entry: Entry
        let repairedSelection: Bool

        init(from decoder: Decoder) throws {
            if let strict = try? Entry(from: decoder) {
                self.entry = strict
                self.repairedSelection = false
                return
            }
            let container = try decoder.container(keyedBy: DraftCodingKey.self)
            let text = try container.decode(String.self, forKey: DraftCodingKey("text"))
            let attachments = try container.decode(
                [AttachmentRef].self, forKey: DraftCodingKey("attachments")
            )
            let revision = try container.decode(Int.self, forKey: DraftCodingKey("revision"))
            let updatedAt = try container.decode(Date.self, forKey: DraftCodingKey("updatedAt"))
            let rawLocation = try? container.decodeIfPresent(
                Int.self, forKey: DraftCodingKey("selectionLocation")
            )
            let rawLength = try? container.decodeIfPresent(
                Int.self, forKey: DraftCodingKey("selectionLength")
            )
            let location = rawLocation ?? nil
            let length = rawLength ?? nil
            let validLocation = location.flatMap { $0 >= 0 ? $0 : nil }
            let validLength = length.flatMap { $0 >= 0 ? $0 : nil }
            self.repairedSelection = validLocation != location || validLength != length
            self.entry = Entry(
                text: text,
                attachments: attachments,
                revision: revision,
                updatedAt: updatedAt,
                selectionLocation: validLocation,
                selectionLength: validLength
            )
        }
    }

    /// Version 2 envelope. `drafts` must be a keyed map; a missing or invalid
    /// `drafts` map falls through to the v1 probe (or fails wholly). Ledger
    /// maps tolerate a missing/`null` value, and isolate a malformed ledger
    /// without discarding valid drafts.
    private struct RawDraftEnvelope: Decodable {
        let drafts: LossyDraftMap<LenientDraftEntry>
        let handoffs: LossyDraftMap<ShortcutHandoffReceipt>?
        let landingProofs: LossyDraftMap<ImportedDraftProof>?
        let handoffsCorrupt: Bool
        let landingProofsCorrupt: Bool

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: DraftCodingKey.self)
            self.drafts = try container.decode(
                LossyDraftMap<LenientDraftEntry>.self, forKey: DraftCodingKey("drafts")
            )
            if container.contains(DraftCodingKey("handoffs")) {
                do {
                    self.handoffs = try container.decodeIfPresent(
                        LossyDraftMap<ShortcutHandoffReceipt>.self,
                        forKey: DraftCodingKey("handoffs")
                    )
                    self.handoffsCorrupt = false
                } catch {
                    self.handoffs = nil
                    self.handoffsCorrupt = true
                }
            } else {
                self.handoffs = nil
                self.handoffsCorrupt = false
            }
            if container.contains(DraftCodingKey("landingProofs")) {
                do {
                    self.landingProofs = try container.decodeIfPresent(
                        LossyDraftMap<ImportedDraftProof>.self,
                        forKey: DraftCodingKey("landingProofs")
                    )
                    self.landingProofsCorrupt = false
                } catch {
                    self.landingProofs = nil
                    self.landingProofsCorrupt = true
                }
            } else {
                self.landingProofs = nil
                self.landingProofsCorrupt = false
            }
        }
    }

    private struct DecodedDraftDocument {
        var drafts: [UUID: Entry] = [:]
        var handoffs: [UUID: ShortcutHandoffReceipt] = [:]
        var landingProofs: [String: ImportedDraftProof] = [:]
        var skippedCount = 0
        var repairedCount = 0
        var firstIssue: String?

        var hasCorruption: Bool { skippedCount > 0 || repairedCount > 0 }

        var corruptionDescription: String {
            if let firstIssue { return firstIssue }
            return FloeL10n.bilingual(
                chinese: "已隔离 \(repairedCount) 个选区无效的草稿条目",
                english: "\(repairedCount) draft entr\(repairedCount == 1 ? "y" : "ies") had an invalid selection and were recovered"
            )
        }

        mutating func recordSkip(_ issue: String) {
            skippedCount += 1
            if firstIssue == nil { firstIssue = issue }
        }
    }

    /// The on-disk document. Version 2 wraps the draft map so a handoff
    /// receipt serializes atomically with the text it proves (and, for an
    /// external import landing, with the `ImportedDraftProof` delta that
    /// makes the disk receipt check content-aware). A version 1 document (a
    /// bare `[uuid: Entry]` JSON object — every file written before this
    /// protocol existed) still loads, so a failed or never-attempted v2
    /// write leaves the recoverable bytes readable: each entry survives a
    /// process restart and the missing receipt/proof ledgers simply prove
    /// nothing, which is exactly the honest default.
    ///
    /// Every draft key, receipt and landing proof is validated independently:
    /// a bad key or invalid value isolates ONLY that entry and reports
    /// `hasCorruption`, so the caller preserves the original bytes before any
    /// clean rewrite instead of losing every other conversation's draft.
    /// Throws only when the root JSON is not a decodable draft document at
    /// all (malformed JSON syntax or a non-object root).
    private typealias PersistedDocument = ComposerDraftDocument<ShortcutHandoffReceipt, ImportedDraftProof>

    private nonisolated static func decodeDocument(_ data: Data) throws -> DecodedDraftDocument {
        let decoder = JSONDecoder()
        if let envelope = try? decoder.decode(RawDraftEnvelope.self, from: data) {
            var result = DecodedDraftDocument()
            collectDrafts(envelope.drafts, into: &result)
            if let rawHandoffs = envelope.handoffs {
                for (key, receipt) in rawHandoffs.values {
                    guard let id = UUID(uuidString: key), receipt.entryID == id else {
                        result.recordSkip(FloeL10n.bilingual(
                            chinese: "交接回执 \(key) 的键与条目标识不一致，已单独隔离",
                            english: "Handoff receipt \(key) has a mismatched key and entry id and was isolated"
                        ))
                        continue
                    }
                    result.handoffs[id] = receipt
                }
                for key in rawHandoffs.failedKeys {
                    result.recordSkip(FloeL10n.bilingual(
                        chinese: "交接回执 \(key) 的值无效，已单独隔离",
                        english: "Handoff receipt \(key) has an invalid value and was isolated"
                    ))
                }
            } else if envelope.handoffsCorrupt {
                result.recordSkip(FloeL10n.bilingual(
                    chinese: "草稿交接记录不是有效对象，已单独隔离",
                    english: "The draft handoff ledger is not a valid object and was isolated"
                ))
            }
            if let rawProofs = envelope.landingProofs {
                for (key, proof) in rawProofs.values where key == proof.landingID {
                    result.landingProofs[key] = proof
                }
                for (key, proof) in rawProofs.values where key != proof.landingID {
                    result.recordSkip(FloeL10n.bilingual(
                        chinese: "导入凭证 \(key) 与落地标识不一致，已单独隔离",
                        english: "Import proof \(key) does not match its landing id and was isolated"
                    ))
                }
                for key in rawProofs.failedKeys {
                    result.recordSkip(FloeL10n.bilingual(
                        chinese: "导入凭证 \(key) 的值无效，已单独隔离",
                        english: "Import proof \(key) has an invalid value and was isolated"
                    ))
                }
            } else if envelope.landingProofsCorrupt {
                result.recordSkip(FloeL10n.bilingual(
                    chinese: "草稿导入凭证不是有效对象，已单独隔离",
                    english: "The draft import proof ledger is not a valid object and was isolated"
                ))
            }
            return result
        }
        // v1: the whole root object is the draft map; no ledgers existed.
        let raw = try decoder.decode(LossyDraftMap<LenientDraftEntry>.self, from: data)
        var result = DecodedDraftDocument()
        collectDrafts(raw, into: &result)
        return result
    }

    private nonisolated static func collectDrafts(
        _ raw: LossyDraftMap<LenientDraftEntry>,
        into result: inout DecodedDraftDocument
    ) {
        for (key, wrapped) in raw.values {
            guard let id = UUID(uuidString: key) else {
                result.recordSkip(FloeL10n.l(
                    "chat.composer_draft_store.the_draft_key_is_not_a", key
                ))
                continue
            }
            guard wrapped.entry.revision >= 0 else {
                result.recordSkip(FloeL10n.bilingual(
                    chinese: "草稿 \(key) 的修订号无效，已单独隔离",
                    english: "Draft \(key) has an invalid revision and was isolated"
                ))
                continue
            }
            result.drafts[id] = wrapped.entry
            if wrapped.repairedSelection { result.repairedCount += 1 }
        }
        for key in raw.failedKeys {
            result.recordSkip(FloeL10n.bilingual(
                chinese: "草稿条目 \(key) 的值无效，已单独隔离",
                english: "Draft entry \(key) has an invalid value and was isolated"
            ))
        }
    }

    private nonisolated static func encodeDocument(
        drafts: [UUID: Entry],
        handoffs: [UUID: ShortcutHandoffReceipt],
        landingProofs: [String: ImportedDraftProof] = [:]
    ) throws -> Data {
        var rawDrafts: [String: Entry] = [:]
        for (key, value) in drafts {
            rawDrafts[key.uuidString] = value
        }
        var rawHandoffs: [String: ShortcutHandoffReceipt] = [:]
        for (key, value) in handoffs {
            rawHandoffs[key.uuidString] = value
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(
            PersistedDocument(
                drafts: rawDrafts,
                handoffs: rawHandoffs,
                landingProofs: landingProofs
            )
        )
    }

    /// Moves an unreadable draft document aside (copy as a fallback) so the
    /// corrupt input survives the next healthy write.
    private nonisolated static func preserveCorruptFile(at url: URL) -> URL? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withTime, .withColonSeparatorInTime]
        let stamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let preserved = url.deletingPathExtension()
            .appendingPathExtension("corrupt-\(stamp)-\(UUID().uuidString.prefix(8))")
            .appendingPathExtension("json")
        let fileManager = FileManager.default
        do {
            try fileManager.moveItem(at: url, to: preserved)
            return preserved
        } catch {
            do {
                try fileManager.copyItem(at: url, to: preserved)
                return preserved
            } catch {
                FloeLogger(category: .app).error(
                    "composerDraftCorruptPreserveFailed error=\(error.localizedDescription)"
                )
                return nil
            }
        }
    }

    private enum OriginalPreservation: Equatable {
        /// No file exists at `fileURL`: there is no original to overwrite.
        case absent
        /// The original bytes were moved or copied to this sidecar URL.
        case preserved(URL)
        /// A file still exists at `fileURL` and no backup could be created:
        /// overwriting it is forbidden.
        case unavailable

        var allowsOverwrite: Bool { self != .unavailable }
    }

    /// Backs up the original bytes at `fileURL` BEFORE any recovery write may
    /// replace them. `.unavailable` is returned ONLY while a file still
    /// exists at `fileURL` and neither move nor copy succeeded.
    private nonisolated static func preserveOriginal(
        at url: URL,
        preserve: ((URL) -> URL?)? = nil
    ) -> OriginalPreservation {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else { return .absent }
        if let preserved = (preserve ?? Self.preserveCorruptFile)(url) {
            return .preserved(preserved)
        }
        // A concurrent external delete between the check and the failed
        // move/copy leaves no original at `url` to overwrite.
        return fileManager.fileExists(atPath: url.path) ? .unavailable : .absent
    }

    private nonisolated static func readFailureMessage(_ error: Error) -> String {
        let detail = error.localizedDescription
        return FloeL10n.bilingual(
            chinese: "暂时无法读取草稿（\(detail)）。原文件未被改动，将在重试读取成功后再保存。",
            english: "Drafts could not be read yet (\(detail)). The original file is untouched and saving will retry after a successful read."
        )
    }

    private nonisolated static func unpreservedOriginalMessage(detail: String) -> String {
        FloeL10n.bilingual(
            chinese: "已隔离无法读取的草稿（\(detail)），但原文件备份失败。为保护原始内容已暂停覆盖，备份成功前不会写入。",
            english: "Unreadable drafts were isolated (\(detail)), but the original file could not be backed up. Overwriting is paused so the original stays untouched until a backup succeeds."
        )
    }

    private struct DraftWriteBlockedError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Gate enforced on the serial write queue so no snapshot can overwrite
    /// `fileURL` while its original bytes are unread or unbacked-up.
    private enum DraftWriteBlock: Equatable {
        case unresolvedRead(String)
        case unpreservedOriginal(String)
    }

    /// Lock-protected write bookkeeping shared between the main actor and the
    /// serial write queue. Also the single authority on what is PROVEN ON
    /// DISK: the receipt set AND the draft map of the most recent snapshot
    /// whose bytes actually landed (seeded from the loaded document at
    /// init), plus the must-land obligations that keep a handoff placement
    /// from being skipped as "superseded" before it ever reached disk. The
    /// landed draft map is what the content-aware import-receipt proof reads
    /// — in-memory staging never substitutes for it.
    private final class DraftWriteTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var requested: UInt64 = 0
        private var persisted: UInt64 = 0
        private var failure: String?
        private var writeBlock: DraftWriteBlock?
        private var landingObligations: Set<UInt64> = []
        private var landedReceipts: Set<ComposerDraftStore.ShortcutHandoffReceipt> = []
        private var landedDrafts: [UUID: Entry] = [:]

        func begin(version: UInt64, mustLand: Bool = false) {
            lock.lock()
            requested = max(requested, version)
            if mustLand { landingObligations.insert(version) }
            lock.unlock()
        }

        var hasWriteBlock: Bool {
            lock.lock()
            defer { lock.unlock() }
            return writeBlock != nil
        }

        var currentWriteBlock: DraftWriteBlock? {
            lock.lock()
            defer { lock.unlock() }
            return writeBlock
        }

        func setWriteBlock(_ block: DraftWriteBlock?) {
            lock.lock()
            writeBlock = block
            lock.unlock()
        }

        /// Clears the gate once the original is backed up on the serial queue
        /// immediately before the recovery write.
        func clearWriteBlockAfterPreservation() {
            lock.lock()
            if case .unpreservedOriginal = writeBlock { writeBlock = nil }
            lock.unlock()
        }

        /// Called on the main actor when a retry resolves the pending load:
        /// any earlier gate failure no longer describes the store, and a
        /// healthy snapshot (if needed) is submitted right after.
        func clearWriteBlockAndFailure() {
            lock.lock()
            writeBlock = nil
            failure = nil
            lock.unlock()
        }

        var latestRequested: UInt64 {
            lock.lock()
            defer { lock.unlock() }
            return requested
        }

        var persistedVersion: UInt64 {
            lock.lock()
            defer { lock.unlock() }
            return persisted
        }

        var lastFailure: String? {
            lock.lock()
            defer { lock.unlock() }
            return failure
        }

        func requiresLanding(_ version: UInt64) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return landingObligations.contains(version)
        }

        var persistedReceipts: Set<ComposerDraftStore.ShortcutHandoffReceipt> {
            lock.lock()
            defer { lock.unlock() }
            return landedReceipts
        }

        /// The draft map of the most recent snapshot that ACTUALLY landed
        /// (or the document loaded at init — which IS disk state). The
        /// content-aware import proof reads exactly this map, so an in-
        /// memory newer-but-unlanded revision can never fake disk durability.
        var lastLandedDrafts: [UUID: Entry] {
            lock.lock()
            defer { lock.unlock() }
            return landedDrafts
        }

        /// A successfully loaded document IS disk state: seed the verified
        /// receipts AND the landed draft map from it (crash-after-write-
        /// before-ack recovery, and the import proof's disk baseline).
        func seedPersisted(
            receipts: Set<ComposerDraftStore.ShortcutHandoffReceipt>,
            drafts: [UUID: Entry]
        ) {
            lock.lock()
            landedReceipts = receipts
            landedDrafts = drafts
            lock.unlock()
        }

        func complete(
            version: UInt64,
            receipts: Set<ComposerDraftStore.ShortcutHandoffReceipt>,
            drafts: [UUID: Entry]
        ) {
            lock.lock()
            persisted = max(persisted, version)
            failure = nil
            landingObligations.remove(version)
            landedReceipts = receipts
            landedDrafts = drafts
            lock.unlock()
        }

        func fail(version: UInt64, message: String) {
            lock.lock()
            failure = message
            landingObligations.remove(version)
            // `landedReceipts` and `landedDrafts` deliberately stay at the
            // last snapshot that ACTUALLY landed: a failed write changes
            // nothing on disk, so receipts and drafts proven before the
            // failure remain proven and the receipt the failed commit had
            // staged proves nothing.
            lock.unlock()
        }
    }
}

/// Pure fold rules for a live editor absorbing one proven import landing.
/// Shared verbatim with the durable commit path (`ShareDraftMerger`), so the
/// visible field and the durable entry apply the identical non-destructive
/// merge. Returns nil when the landing is not newer than the content this
/// owner already adopted: applying it again could only duplicate the exact
/// imported delta, which is what the revision fence exists to refuse —
/// never a text-containment guess.
enum ImportedDraftLiveFold {
    struct Folded {
        let text: String
        let attachments: [AttachmentRef]
    }

    static func fold(
        _ landing: ComposerDraftStore.ImportedDraftLanding,
        intoText existingText: String,
        attachments existingAttachments: [AttachmentRef],
        adoptedRevision: Int?
    ) -> Folded? {
        guard (adoptedRevision ?? 0) < landing.landedRevision else { return nil }
        return Folded(
            text: ShareDraftMerger.mergedText(
                existing: existingText, incoming: landing.incomingText
            ),
            attachments: ShareDraftMerger.mergedAttachments(
                existing: existingAttachments, incoming: landing.addedAttachments
            )
        )
    }
}

#endif
