// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host

import com.floe.android.feature.providers.SupplierChoice
import com.floe.android.feature.providers.ConnectionProbeUi
import com.floe.android.feature.providers.ConnectionTestUi
import com.floe.android.feature.providers.ModelCapabilityUi
import com.floe.android.feature.providers.ModelDraftRowUi
import com.floe.android.feature.providers.ModelSavedMetadataUi
import com.floe.android.feature.providers.OfficialMediaModelUi
import com.floe.android.feature.providers.OfficialSupplierUi
import com.floe.android.feature.providers.OfferConnectionUi
import com.floe.android.feature.providers.ProviderCredentialStateUi
import com.floe.android.feature.providers.ProviderDestinationState
import com.floe.android.feature.providers.ProviderDraftSnapshot
import com.floe.android.feature.providers.ProviderEditorIdentity
import com.floe.android.feature.providers.ProviderEditorSeedUi
import com.floe.android.feature.providers.ProviderEditorUiState
import com.floe.android.feature.providers.ProviderFlowHolder
import com.floe.android.feature.providers.ProviderFormLogic
import com.floe.android.feature.providers.ProviderListRowUi
import com.floe.android.feature.providers.ProviderListUiState
import com.floe.android.feature.providers.ProviderServiceRoleUi
import com.floe.android.feature.providers.ProviderUiCallbacks
import com.floe.android.feature.providers.ReasoningEffortUi
import com.floe.android.feature.providers.SaveFailurePhaseUi
import com.floe.android.feature.providers.SaveOutcomeUi
import com.floe.android.feature.providers.SeparateOfferSeedUi
import com.floe.android.feature.providers.ServiceOfferUi
import com.floe.android.feature.providers.SupplierCatalogUiState
import com.floe.android.feature.providers.SupplierPresetUi
import com.floe.android.feature.providers.WireProtocolUi
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.longOrNull

/**
 * App-host binding for the providers feature component.
 *
 * Implements [ProviderUiCallbacks] exactly and owns the immutable
 * [ProviderDestinationState] projection the settings destination renders.
 * Every callback maps to a canonical native operation through
 * [RuntimeHostCommandClient]; async outcomes are projected only to the
 * matching [ProviderEditorIdentity]/list epoch. Credentials travel through
 * the one-shot gateway save-intent (`int:v1:`) — never JSON, never logs;
 * RAM drafts are consumed once and dropped.
 *
 * Admission: provider configuration is usable once the owned store is ready
 * and the configuration domain handler exists — never gated on a synthetic
 * "AI ready" flag (first-provider rule).
 *
 * Save failures advance a per-identity+epoch monotonic
 * [ProviderEditorUiState.saveFailureSequence] — including two identical
 * failures in the same composition frame; polls, recompositions and
 * connection/discovery failures never advance it.
 */
class ProviderHostController internal constructor(
    private val host: RuntimeHost,
    routeAuthority: HostRouteAuthority = NativeHostRouteAuthority,
) : ProviderUiCallbacks {

    /** Trusted-host route authority (JVM fixtures inject a scripted double). */
    internal var routeAuthority: HostRouteAuthority = routeAuthority

    /**
     * Trusted-host DRAFT probe seam (production = JNI). JVM fixtures bind a
     * scripted double; no fake service is added to production.
     */
    internal var draftProbe: HostDraftProbe = NativeHostDraftProbe

    /** Active draft-probe handle per editor identity (RAM only). */
    private val draftProbeHandles = ConcurrentHashMap<String, String>()
    /** Monotonic attempt id per editor identity (fences late polls). */
    private val draftProbeAttempts = ConcurrentHashMap<String, Long>()
    /** Stable identity for a draft probe of a not-yet-saved editor. */
    private val draftProbeIDs = ConcurrentHashMap<String, String>()
    private val draftProbeSequencer = AtomicLong(0)

    /** Caller-retained across configuration changes; RAM only. */
    val flowHolder = ProviderFlowHolder(this)

    private val destinationState = MutableStateFlow(
        ProviderDestinationState(
            list = ProviderListUiState(isLoading = true, conversationProviders = emptyList()),
            catalog = SupplierCatalogUiState(
                builtInPresets = emptyList(),
                officialProviders = emptyList(),
                configuredPresetIds = emptySet(),
                footer = null,
                refreshAvailable = false,
                refreshInFlight = false,
                networkActionsAvailable = false,
            ),
            editor = null,
        ),
    )
    val destination: StateFlow<ProviderDestinationState> = destinationState

    /** Per identity+epoch save-failure sequence (finalized contract). */
    private val saveFailureSequencer = SaveFailureSequencer()

    /** New-provider editor → the ONE provider UUID minted for its save. */
    private val newProviderIDs = ConcurrentHashMap<String, String>()

    /** editorId → the provider CAS revision OBSERVED when this editor was
     * seeded. A frozen draft must present the token it actually saw, never
     * a later live-cache value: concurrent editors/list refreshes still
     * refuse with the original staleRevision CAS. Bound in [editorOpened]
     * from the seed's own row, released in [editorClosed]/[stop]. */
    private val editorBaselines = ConcurrentHashMap<String, HostRevision>()

    /** providerID|draftModelId → the stable ModelProfile UUID used on save. */
    private val modelProfileIDs = ConcurrentHashMap<String, String>()

    /** presetID → REAL ProviderKind raw from the catalog page only. */
    private val catalogKinds = ConcurrentHashMap<String, String>()

    /** Editor identity → the native-issued `rt:v1:` host route handle. */
    private val editorRouteTokens = ConcurrentHashMap<String, String>()

    /** Test seam for the trusted host ingress; production is the frozen seam. */
    internal var secureIngress: HostSecureIngressSubmitter = NativeHostSecureIngressSubmitter

    /**
     * Trusted-host large-profile MODEL-SET staging (JVM fixtures replace
     * the inner [HostModelSetStager] seam). Production routes through the
     * JNI seam only; nothing here is a public command.
     */
    internal var modelSets = ProviderModelSetStagingController()

    @Volatile internal var balances: com.floe.android.host.balance.ProviderBalanceStore? = null
        set(value) {
            field = value
            lastProviderPageValue?.let { value?.reconcile(com.floe.android.host.balance.BalanceAccount.from(it)) }
        }

    internal fun start() {
        if (!admitted()) return
        // The custom-endpoint preset is a REAL, secret-free host option:
        // first-provider configuration must never depend on the optional
        // provider catalog being injected.
        updateDestination { it.copy(catalog = catalogWithCustom(it.catalog)) }
        refreshProviders()
        refreshCatalog()
        // Row model counts come from the ACTUAL `config.models.list` page the
        // conversation host already reads (one reader, no second catalog).
        if (countObservation == null) {
            countObservation = host.scope.launch(host.ioDispatcher) {
                host.conversations.modelProjectionFlow.collect { projection ->
                    republishModelCounts()
                    // Targeted legacy capability-override repair: only a
                    // COMPLETE model sweep can carry the full rows + native
                    // CAS revisions, and the same projection event owns both
                    // the count join and this one bounded repair pass.
                    maybeRepairLegacyCapabilityOverrides(
                        loaded = projection.loaded,
                        sweep = projection.cacheGeneration,
                    )
                }
            }
        }
    }

    internal fun stop() {
        providerPageGeneration.incrementAndGet()
        lastProviderPageValue = null
        balances?.stop()
        // The native route/epoch fence retires any owned draft-probe work on
        // Root retirement; the App-side handles/attempts are cleared here so
        // a later start never resurrects stale polls.
        draftProbeAttempts.clear()
        catalogPageGeneration.incrementAndGet()
        draftProbeHandles.clear()
        draftProbeIDs.clear()
        editorBaselines.clear()
        // Un-consumed model-set stages are App-side records only; the
        // native epoch/route fences retire the real slots.
        modelSets.discardAll()
        listActionFailure = null
        // A stopped host retires no durable row; the next admitted root may
        // retry a refused exact revision from a fresh read.
        capabilityRepairInFlight.set(false)
        capabilityRepairProcessedGeneration.set(-1L)
        capabilityRepairPendingGeneration.set(-1L)
        capabilityRepairAttempted.clear()
        capabilityRepairModelAttempts.clear()
        countObservation?.cancel()
        countObservation = null
    }

    /** Last real `config.providers.list` page, kept for count re-projection. */
    private var lastProviderPageValue: JsonElement? = null
    private var lastModelCounts: Map<String, Int> = emptyMap()
    private var countObservation: kotlinx.coroutines.Job? = null
    /** One targeted legacy-override repair pass at a time. */
    private val capabilityRepairInFlight = java.util.concurrent.atomic.AtomicBoolean(false)
    /** Model-sweep generation already offered to the repair pass. */
    private val capabilityRepairProcessedGeneration =
        java.util.concurrent.atomic.AtomicLong(-1L)
    /** Newer sweep observed while a repair pass was running. */
    private val capabilityRepairPendingGeneration =
        java.util.concurrent.atomic.AtomicLong(-1L)
    /** Exact persisted row revisions already attempted in this process. */
    private val capabilityRepairAttempted: MutableSet<String> =
        java.util.concurrent.ConcurrentHashMap.newKeySet()
    /** Per-model attempt bound (a hostile/failing writer cannot loop a pass). */
    private val capabilityRepairModelAttempts = ConcurrentHashMap<String, Int>()
    /** Test seam: production reads the complete conversation model cache. */
    internal var repairProviders: () -> List<ProviderListRowUi> = { configuredProviders }
    internal var repairModelRows: (String) -> List<ProviderWire.ModelRow> =
        { host.conversations.modelRowsForProvider(it) }
    /** Last failed list action; read/count reconciliation must not erase it. */
    @Volatile private var listActionFailure: String? = null
    /** Fences provider/catalog page continuation chains (latest wins). */
    private val providerPageGeneration = java.util.concurrent.atomic.AtomicLong(0)
    private val catalogPageGeneration = java.util.concurrent.atomic.AtomicLong(0)

    private fun republishModelCounts() {
        val counts = host.conversations.modelCountsByProvider()
        if (counts == lastModelCounts) return
        lastModelCounts = counts
        val value = lastProviderPageValue ?: return
        val rows = ProviderWire.decodeProviderRows(value, counts) ?: return
        updateDestination { state ->
            state.copy(
                list = ProviderListUiState(
                    isLoading = false,
                    conversationProviders = rows.conversationProviders,
                    imageProviders = rows.imageProviders,
                    videoProviders = rows.videoProviders,
                    errorMessage = listActionFailure,
                ),
            )
        }
    }

    private fun admitted(): Boolean = host.readiness.value.providerConfigurationAdmitted

    private fun client() = host.commandClient

    private fun networkAvailable(): Boolean = admitted()

    // --------------------------------------------------------- projections

    /**
     * Bounded continuation read (Main decision
     * MAIN_CONFIG_READ_PAGING_DECISION_20261021): the provider page follows
     * the ACTUAL `ConfigPageComposer` nextCursor carried by the authorized
     * payload continuation field — strict progress (decimal index must
     * increase), page/row bounds, refresh generation fencing (a newer
     * refresh owns the surface; a late page never mixes into it), and error
     * ownership (a partial snapshot is NEVER published: the last real list
     * stays and an honest load failure is shown; malformed/foreign
     * continuations refuse rather than coerce to page 1).
     */
    internal fun refreshProviders(retainActionFailure: Boolean = false) {
        if (!admitted()) return
        if (!retainActionFailure) listActionFailure = null
        fetchProviderPage(providerPageGeneration.incrementAndGet(),
                          cursor = null, pages = 0, accumulated = ArrayList())
    }

    private fun fetchProviderPage(
        generation: Long,
        cursor: String?,
        pages: Int,
        accumulated: ArrayList<JsonElement>,
    ) {
        host.trackOperation(
            HostCommandRequest(
                command = "config.providers.list",
                scope = HostScope.ApplicationConfiguration("providers"),
                stateful = false,
                correlationID = client().correlationID("plist"),
                payload = ProviderWire.providerListPayload(cursor),
            ),
        ) { outcome ->
            if (providerPageGeneration.get() != generation) return@trackOperation
            when (outcome) {
                is HostOperationOutcome.Completed -> {
                    val value = outcome.value
                    val rows = value?.let { ProviderWire.pageRows(it) }
                    if (rows == null) {
                        publishProviderListFailure("list_page_unreadable")
                        return@trackOperation
                    }
                    accumulated.addAll(rows)
                    val meta = ProviderWire.pageMeta(value)
                    if (meta?.hasMore == true) {
                        val next = meta.nextCursor
                        if (!pageProgressed(cursor, next) ||
                            pages + 1 >= MAX_PAGE_CHAIN ||
                            accumulated.size >= MAX_PAGE_CHAIN_ROWS) {
                            publishProviderListFailure("list_page_continuation")
                            return@trackOperation
                        }
                        fetchProviderPage(generation, next, pages + 1, accumulated)
                        return@trackOperation
                    }
                    publishProviderPage(
                        JsonObject(mapOf("rows" to JsonArray(accumulated.toList()))))
                }
                is HostOperationOutcome.Rejected -> {
                    // Detailed typed code stays in diagnostics; the ordinary
                    // UI shows natural bilingual copy only.
                    runCatching {
                        android.util.Log.w("FloeProviders", "list_rejected:${outcome.code}")
                    }
                    publishProviderListFailure(outcome.code)
                }
                is HostOperationOutcome.Failed -> {
                    runCatching {
                        android.util.Log.w("FloeProviders", "list_failed:${outcome.code}")
                    }
                    publishProviderListFailure(outcome.code)
                }
                HostOperationOutcome.Cancelled,
                HostOperationOutcome.Superseded -> Unit
            }
        }
    }

    /** Composer cursor rule: an absent first continuation starts at 0+. */
    private fun pageProgressed(previous: String?, next: String?): Boolean {
        val nextValue = next?.toLongOrNull() ?: return false
        if (nextValue < 0) return false
        if (previous == null) return true
        val previousValue = previous.toLongOrNull() ?: return false
        return nextValue > previousValue
    }

    private fun loadFailureCopy(): String =
        runCatching {
            host.appContext.getString(com.floe.android.R.string.providers_load_failed)
        }.getOrElse { "Couldn't load your providers. Try again." }

    private fun publishProviderPage(value: JsonElement) {
        lastProviderPageValue = value
        balances?.reconcile(com.floe.android.host.balance.BalanceAccount.from(value))
        val counts = host.conversations.modelCountsByProvider()
        lastModelCounts = counts
        val rows = ProviderWire.decodeProviderRows(value, counts)
        updateDestination { state ->
            state.copy(
                list = ProviderListUiState(
                    isLoading = false,
                    conversationProviders = rows?.conversationProviders
                        ?: state.list.conversationProviders,
                    imageProviders = rows?.imageProviders
                        ?: state.list.imageProviders,
                    videoProviders = rows?.videoProviders
                        ?: state.list.videoProviders,
                    errorMessage = if (rows == null) loadFailureCopy() else listActionFailure,
                ),
            )
        }
        if (!host.conversations.modelsProjectionReadyForEditing()) {
            // Start after publishing the CURRENT provider set. A nonempty
            // old cache may belong to fewer providers after a save; reading
            // it before this page lands must not leave the new row stranded.
            host.conversations.refreshModels()
        }
        // The provider side of the model join just changed: republish the
        // composer projection AFTER the destination carries the new rows
        // (no second catalog read).
        host.conversations.republishModelProjection()
    }

    private fun publishProviderListFailure(code: String) {
        runCatching {
            android.util.Log.w("FloeProviders", "list_incomplete:$code")
        }
        updateDestination { it.copy(list = it.list.copy(isLoading = false,
            errorMessage = loadFailureCopy())) }
    }

    // ------------------------------------- legacy capability-override repair

    /**
     * ONE bounded, targeted repair pass for rows the OLD Android producer
     * persisted with a delta-only `explicitCapabilities` mask.
     *
     * The predicate is deliberately narrow (see
     * [ProviderFormLogic.isLegacyConversationCapabilityOverride]): the
     * complete base row owns the required text role AND the persisted
     * explicit is exactly a non-zero editable-only ownership signature
     * (2/4/6/8… of the editable mask 94). A reviewed zero, approval-only 32,
     * every media override (8 on base 24), any unknown non-editable mask and
     * nil provenance are NOT inferred and are never written here.
     *
     * The repair value comes from the COMPLETE base `capabilities` row (the
     * last selected value), never from the ownership mask. The write goes
     * through the EXISTING atomic single-row `config.model.save` full-snapshot
     * CAS: the exact persisted row (with its native revision) is sent with
     * ONLY explicitCapabilities replaced. A stale/refused CAS writes nothing,
     * the cached record is never mutated locally, and that exact revision is
     * not retried in this process.
     */
    internal fun maybeRepairLegacyCapabilityOverrides(loaded: Boolean, sweep: Long) {
        if (!loaded || !admitted() || sweep <= 0) return
        if (sweep <= capabilityRepairProcessedGeneration.get()) return
        if (!capabilityRepairInFlight.compareAndSet(false, true)) {
            capabilityRepairPendingGeneration.accumulateAndGet(sweep) { previous, next ->
                maxOf(previous, next)
            }
            return
        }
        capabilityRepairProcessedGeneration.set(sweep)
        dispatchCapabilityRepairPass()
    }

    internal fun dispatchCapabilityRepairPass() {
        val rootEpoch = host.nativeRootEpoch()
        val commands = capabilityRepairCommands()
        if (commands.isEmpty() || host.nativeRootEpoch() != rootEpoch) {
            finishCapabilityRepairPass()
            return
        }
        repairNextCapabilityOverride(commands, 0, rootEpoch)
    }

    /**
     * Current repair commands from the immutable complete model sweep. One
     * carrier per row; the model UUID is the dedupe identity and the exact
     * persisted row revision is the retry identity.
     */
    internal fun capabilityRepairCommands(): List<CapabilityRepairCommand> {
        val seen = HashSet<String>()
        val commands = ArrayList<CapabilityRepairCommand>()
        for (provider in repairProviders()) {
            val rows = repairModelRows(provider.providerId)
            for (row in rows) {
                if (!seen.add(row.id.uppercase())) continue
                val version = (row.originalProjection?.get("revision") as? JsonObject)
                    ?.let { (it["version"] as? JsonPrimitive)?.contentOrNull }
                    ?: continue
                val identity = "${row.id.uppercase()}|$version"
                if (identity in capabilityRepairAttempted) continue
                if ((capabilityRepairModelAttempts[row.id.uppercase()] ?: 0) >=
                    MAX_CAPABILITY_REPAIR_ATTEMPTS_PER_MODEL
                ) continue
                commands.add(capabilityRepairCommand(row, identity) ?: continue)
            }
        }
        return commands
    }

    /**
     * The closed carrier for one repaired row: the EXACT original saved
     * snapshot (unknown/extension members included) minus its native
     * `revision` member, with ONLY `explicitCapabilities` replaced. Missing
     * identity/revision or an over-bound row refuses (null) rather than
     * fabricating a CAS token or a partial profile.
     */
    internal fun capabilityRepairCommand(
        row: ProviderWire.ModelRow,
        identity: String,
    ): CapabilityRepairCommand? {
        val repaired = ProviderFormLogic.repairedLegacyExplicitCapabilities(
            baseCapabilities = row.capabilitiesRaw,
            explicitCapabilities = row.savedMetadata?.explicitCapabilitiesRaw,
        ) ?: return null
        val projection = row.originalProjection ?: return null
        val revisionObject = projection["revision"] as? JsonObject ?: return null
        val resourceID = (revisionObject["resourceID"] as? JsonPrimitive)
            ?.takeIf { it.isString }?.contentOrNull ?: return null
        val version = (revisionObject["version"] as? JsonPrimitive)
            ?.takeIf { it.isString }?.contentOrNull ?: return null
        if (!resourceID.equals("model.${row.id}", ignoreCase = true)) return null
        val persistedID = (projection["id"] as? JsonPrimitive)
            ?.takeIf { it.isString }?.contentOrNull ?: return null
        if (!persistedID.equals(row.id, ignoreCase = true)) return null
        val snapshot = JsonObject(LinkedHashMap(projection).apply {
            remove("revision")
            put("explicitCapabilities", JsonPrimitive(repaired))
        })
        if (snapshot.toString().encodeToByteArray().size > MODEL_ROW_MAXIMUM_BYTES) return null
        return CapabilityRepairCommand(
            identity = identity,
            request = HostCommandRequest(
                command = "config.model.save",
                scope = HostScope.ApplicationConfiguration("models"),
                stateful = true,
                correlationID = client().correlationID("capfix"),
                revision = HostRevision(resourceID, version),
                payload = snapshot,
            ),
        )
    }

    private fun repairNextCapabilityOverride(
        commands: List<CapabilityRepairCommand>,
        index: Int,
        rootEpoch: Long?,
    ) {
        if (index >= commands.size ||
            host.nativeRootEpoch() != rootEpoch ||
            !admitted()
        ) {
            finishCapabilityRepairPass()
            return
        }
        val command = commands[index]
        if (!capabilityRepairAttempted.add(command.identity)) {
            repairNextCapabilityOverride(commands, index + 1, rootEpoch)
            return
        }
        val modelID = command.identity.substringBefore('|')
        capabilityRepairModelAttempts.merge(modelID, 1) { previous, next -> previous + next }
        host.trackOperation(command.request) { outcome ->
            when (outcome) {
                is HostOperationOutcome.Completed -> {
                    // Canonical persisted truth changed: re-read so the
                    // composer/provider surfaces join the repaired value.
                    host.conversations.refreshModels()
                    repairNextCapabilityOverride(commands, index + 1, rootEpoch)
                }
                is HostOperationOutcome.Rejected -> {
                    // The native CAS wrote NOTHING. The original record is
                    // preserved, this exact revision is not retried, and the
                    // remaining independent rows still get their pass.
                    logCapabilityRepairFailure(outcome.code)
                    repairNextCapabilityOverride(commands, index + 1, rootEpoch)
                }
                is HostOperationOutcome.Failed -> {
                    logCapabilityRepairFailure(outcome.code)
                    repairNextCapabilityOverride(commands, index + 1, rootEpoch)
                }
                HostOperationOutcome.Cancelled,
                HostOperationOutcome.Superseded -> finishCapabilityRepairPass()
            }
        }
    }

    private fun finishCapabilityRepairPass() {
        capabilityRepairInFlight.set(false)
        val pending = capabilityRepairPendingGeneration.getAndSet(-1L)
        if (pending > capabilityRepairProcessedGeneration.get()) {
            val projection = host.conversations.modelProjectionFlow.value
            maybeRepairLegacyCapabilityOverrides(projection.loaded, projection.cacheGeneration)
        }
    }

    /** Closed diagnostic code only; never a row/payload/secret. */
    private fun logCapabilityRepairFailure(code: String) {
        val safe = code.take(64).filter { ch ->
            ch in 'A'..'Z' || ch in 'a'..'z' || ch in '0'..'9' || ch in "_.-[]"
        }
        runCatching { android.util.Log.w("FloeProviders", "capfix_refused:$safe") }
    }

    internal fun refreshCatalog() {
        if (!admitted()) return
        val generation = catalogPageGeneration.incrementAndGet()
        updateDestination {
            it.copy(catalog = catalogWithCustom(it.catalog).copy(
                refreshInFlight = true,
                loadFailed = false,
            ))
        }
        fetchCatalogPages(generation, filter = "all", cursor = null, pages = 0,
                          accumulated = ArrayList()) { rows ->
            val entries = rows?.mapNotNull(ProviderWire::catalogEntryOf)
            if (rows == null || entries == null || entries.size != rows.size) {
                publishCatalog(generation, null)
            } else if (rows.all(ProviderWire::hasCatalogConfigurationFlag)) {
                publishCatalog(generation, entries)
            } else {
                // Compatibility with bridges that predate the per-row flag.
                fetchCatalogPages(generation, filter = "configured", cursor = null,
                                  pages = 0, accumulated = ArrayList()) { configuredRows ->
                    val configured = configuredRows
                        ?.mapNotNull(ProviderWire::catalogEntryOf)?.map { it.catalogEntryId }?.toSet()
                    publishCatalog(generation, configured?.let { ids ->
                        entries.map { it.copy(isConfigured = it.catalogEntryId in ids) }
                    })
                }
            }
        }
    }

    private fun publishCatalog(generation: Long, entries: List<OfficialSupplierUi>?) {
        val configured = entries?.filter { it.isConfigured }?.map { it.catalogEntryId }?.toSet()
        updateDestination { state ->
            if (catalogPageGeneration.get() != generation) return@updateDestination state
            val catalog = catalogWithCustom(state.catalog).copy(
                officialProviders = entries ?: state.catalog.officialProviders,
                configuredPresetIds = configured ?: state.catalog.configuredPresetIds,
                refreshInFlight = false,
                refreshAvailable = true,
                networkActionsAvailable = networkAvailable(),
                loadFailed = entries == null,
            )
            // A catalog page may arrive after the user opened this editor.
            val editor = state.editor
            state.copy(catalog = catalog, editor = if (editor != null && editor.role != ProviderServiceRoleUi.CONVERSATION) {
                editor.copy(officialMediaModels = mediaOffers(editor.identity, catalog))
            } else editor)
        }
    }

    /** ONE bounded continuation chain for one closed catalog filter. */
    private fun fetchCatalogPages(
        generation: Long,
        filter: String,
        cursor: String?,
        pages: Int,
        accumulated: ArrayList<JsonElement>,
        onDone: (List<JsonElement>?) -> Unit,
    ) {
        host.trackOperation(
            HostCommandRequest(
                command = "config.catalog.search",
                scope = HostScope.ApplicationConfiguration("catalog"),
                stateful = false,
                correlationID = client().correlationID("cat"),
                payload = ProviderWire.catalogRequestPayload(filter, cursor, picker = true),
            ),
        ) { outcome ->
            if (catalogPageGeneration.get() != generation) return@trackOperation
            when (outcome) {
                is HostOperationOutcome.Completed -> {
                    val value = outcome.value
                    if (value != null) catalogKinds.putAll(ProviderWire.catalogKinds(value))
                    val rows = value?.let { ProviderWire.pageRows(it) }
                    // A typed domain refusal body (errorCode) is NOT a page.
                    if (rows == null) {
                        onDone(null)
                        return@trackOperation
                    }
                    accumulated.addAll(rows)
                    val meta = ProviderWire.pageMeta(value)
                    if (meta?.hasMore == true) {
                        val next = meta.nextCursor
                        if (!pageProgressed(cursor, next) ||
                            pages + 1 >= MAX_PAGE_CHAIN ||
                            accumulated.size >= MAX_PAGE_CHAIN_ROWS) {
                            onDone(null)
                            return@trackOperation
                        }
                        fetchCatalogPages(generation, filter, next, pages + 1,
                                          accumulated, onDone)
                        return@trackOperation
                    }
                    onDone(accumulated.toList())
                }
                else -> onDone(null)
            }
        }
    }

    /** The host-owned custom endpoint preset (always available, never fake
     *  catalog data — it is the documented compatible-endpoint path). */
    private fun customPreset(): SupplierPresetUi = SupplierPresetUi(
        presetId = CUSTOM_PRESET_ID,
        displayName = host.appContext.getString(com.floe.android.R.string.providers_custom_endpoint),
        defaultProtocol = WireProtocolUi.OPENAI_CHAT_COMPLETIONS,
        supportedProtocols = WireProtocolUi.entries.toList(),
        defaultEndpointHost = null,
        defaultEndpointAbsoluteString = "",
        defaultEndpointSchemeIsHttp = false,
        routeFamily = "",
        authStyle = "",
        isCustom = true,
    )

    private fun catalogWithCustom(catalog: SupplierCatalogUiState): SupplierCatalogUiState =
        catalog.copy(
            builtInPresets = listOf(customPreset()) +
                catalog.builtInPresets.filterNot { it.isCustom || it.presetId == CUSTOM_PRESET_ID },
        )

    private fun updateDestination(transform: (ProviderDestinationState) -> ProviderDestinationState) {
        destinationState.update(transform)
    }

    // ------------------------------------------------------ ProviderUiCallbacks

    override fun openExistingProvider(providerId: String) {
        // Holder-driven; the host revalidates the row exists on seed.
        refreshProviders()
    }

    override fun requestNewProvider(role: ProviderServiceRoleUi) {
        // Holder-driven (role chooser); nothing to admit yet.
    }

    override fun setProviderEnabled(providerId: String, enabled: Boolean): Boolean {
        if (!admitted()) return false
        val row = findProviderRow(providerId) ?: return false
        // Already at the requested persisted state: nothing to write.
        if (row.enabled == enabled) return true
        // COMPACT existing-row KEEP metadata variant of the same
        // `config.provider.save` command (Main decision
        // MAIN_PROVIDER_COMPACT_METADATA_DECISION_20261021). The toggle
        // flips ONLY the persisted provider row's enabled flag under the
        // SAME per-provider save ownership + durable writer CAS: every
        // model row (incl. disabled/hidden ones), capability override,
        // preference, preset sidecar and credential reference provably
        // stays byte-identical, because NOTHING model- or secret-side is
        // serialized or touched. No full-candidate reconstruction, so a
        // valid 512-model profile toggles without ANY byte-bound refusal
        // — the old ">16 KiB => can't" limitation is gone, not hidden.
        // The ACTUAL committed advanced revision is returned natively;
        // a pending physical reconciliation is rejected, never bypassed,
        // and the refreshed list (never an optimistic flip) is the only
        // success surface.
        val revision = ProviderHostControllerRevisions.revision(providerId) ?: return false
        host.trackOperation(
            HostCommandRequest(
                command = "config.provider.save",
                scope = HostScope.ApplicationConfiguration("providers"),
                stateful = true,
                correlationID = client().correlationID("ptoggle"),
                revision = revision,
                payload = JsonObject(
                    mapOf(
                        "secretIntent" to JsonPrimitive("keep"),
                        "metadata" to JsonObject(
                            mapOf(
                                "id" to JsonPrimitive(providerId),
                                "isEnabled" to JsonPrimitive(enabled),
                            ),
                        ),
                    ),
                ),
            ),
        ) { outcome ->
            // The refreshed list is the ONLY success surface: a completed
            // metadata keep publishes the real persisted row; a typed
            // refusal keeps the switch on the persisted value (never a
            // fabricated success).
            when (outcome) {
                is HostOperationOutcome.Completed -> {
                    balances?.invalidate(providerId)
                    refreshProviders()
                }
                is HostOperationOutcome.Rejected,
                is HostOperationOutcome.Failed -> {
                    // The row must NOT silently look successful: the switch
                    // keeps the persisted truth after the refresh, and the
                    // list carries an actionable bilingual message now.
                    val message = runCatching {
                        host.appContext.getString(com.floe.android.R.string.providers_toggle_failed)
                    }.getOrElse { "Couldn't update this provider. It stayed unchanged — try again." }
                    listActionFailure = message
                    updateDestination { it.copy(list = it.list.copy(errorMessage = message)) }
                    refreshProviders(retainActionFailure = true)
                }
                HostOperationOutcome.Cancelled,
                HostOperationOutcome.Superseded -> Unit
            }
        }
        return true
    }

    // (The list toggle's full-profile reconstruction helper path is gone:
    //  the compact metadata keep needs no role lookup, and the editor's
    //  initial role comes from the holder-supplied identity as before.)

    override fun deleteProvider(providerId: String): Boolean {
        if (!admitted()) return false
        val revision = ProviderHostControllerRevisions.revision(providerId) ?: return false
        host.trackOperation(
            HostCommandRequest(
                command = "config.provider.delete",
                scope = HostScope.ApplicationConfiguration("providers"),
                stateful = true,
                correlationID = client().correlationID("pdel"),
                revision = revision,
            ),
        ) { outcome ->
            if (outcome is HostOperationOutcome.Completed) balances?.invalidate(providerId, forget = true)
            refreshProviders()
            if (outcome is HostOperationOutcome.Completed) refreshCatalog()
        }
        return true
    }

    /**
     * Opens either a blank new-provider draft or a REAL reconstruction of an
     * existing provider from the frozen read surfaces (`config.providers.list`
     * summary — now carrying the bounded additive secret-free `presetID` /
     * `nonSecretHeaders` projection Main authorized — plus the actual
     * `config.models.list` rows). Nothing is invented: the identity, protocol,
     * endpoint, enablement, custom-endpoint flags, catalog preset, permitted
     * non-secret headers and the complete saved model set (including disabled
     * rows, with their canonical UUIDs) come from the persisted values, so a
     * Keep save from this editor preserves them instead of clearing them.
     */
    override fun seedEditorFor(
        role: ProviderServiceRoleUi,
        existingProviderId: String?,
    ): ProviderEditorSeedUi? {
        if (!admitted()) return null
        val providerID = existingProviderId?.takeIf { it.isNotBlank() }
        if (providerID == null) {
            val catalog = destinationState.value.catalog
            return ProviderEditorSeedUi(
                snapshot = ProviderDraftSnapshot(role = role),
                credentialState = ProviderCredentialStateUi.AWAITING_CONFIGURATION,
                availableProtocols = WireProtocolUi.entries.toList(),
                discoverySupported = role == ProviderServiceRoleUi.CONVERSATION,
                offers = emptyList(),
                officialMediaModels = ProviderWire.officialMediaModels(catalog, role),
            )
        }
        val row = findProviderRow(providerID) ?: return null
        // A saved profile is only edited from a COMPLETE real model read.
        // Seeding from a partial/empty cache would let a Keep save persist an
        // erased model set; refuse honestly and let the user retry once the
        // model projection lands.
        if (!host.conversations.modelsProjectionReadyForEditing()) {
            // The tap must explain why nothing opened; the message clears on
            // the next real list/count publication.
            updateDestination { state ->
                state.copy(list = state.list.copy(errorMessage = runCatching {
                    host.appContext.getString(
                        com.floe.android.R.string.providers_open_waiting_models)
                }.getOrElse {
                    "Models are still loading. Try again in a moment."
                }))
            }
            return null
        }
        val snapshot = snapshotForExistingProvider(row, role) ?: return null
        val catalog = destinationState.value.catalog
        return ProviderEditorSeedUi(
            snapshot = snapshot,
            credentialState = row.credentialState,
            availableProtocols = WireProtocolUi.entries.toList(),
            discoverySupported = role == ProviderServiceRoleUi.CONVERSATION,
            offers = ProviderWire.offersForRole(row, role),
            officialMediaModels = ProviderWire.officialMediaModels(catalog, role),
            providerRevisionVersion = row.revisionVersion,
        )
    }

    /**
     * The ONE secret-free reconstruction of a persisted provider, built from
     * the EXACT row object the caller captured (a background page publish
     * between row read and reconstruction must not mix two pages into one
     * draft). Every field comes from the actual persisted projection:
     * `config.providers.list` (identity/kind/protocol/endpoint/name/region/
     * enablement/plain-http/tool-name flags/presetID/non-secret headers) and
     * `config.models.list` (complete saved rows incl. disabled/hidden ones
     * with their canonical UUIDs); the default model comes from the real
     * `config.preferences.get` document. No field is guessed from the first
     * model or a role string.
     */
    private fun snapshotForExistingProvider(
        row: ProviderListRowUi,
        role: ProviderServiceRoleUi,
    ): ProviderDraftSnapshot? {
        val providerID = row.providerId
        val extras = ProviderWire.extrasFor(providerID)
        val protocol = WireProtocolUi.entries.firstOrNull {
            it.swiftRaw == extras?.wireProtocol
        } ?: WireProtocolUi.OPENAI_CHAT_COMPLETIONS
        val savedModels = host.conversations.modelRowsForProvider(providerID)
        val draftModels = savedModels.map(ProviderWire::savedModelDraft)
        val defaultModelID = host.conversations.defaultAgentModelIdFor(providerID)
            ?.takeIf { id -> draftModels.any { it.savedModelId == id } }
        val supplier = extras?.presetID?.let { presetID ->
            ProviderWire.supplierChoiceFor(
                presetID = presetID,
                displayName = destinationState.value.catalog.officialProviders
                    .firstOrNull { it.catalogEntryId == presetID }?.name ?: presetID,
                endpoint = row.endpointSummary,
            )
        }
        return ProviderDraftSnapshot(
            role = role,
            enabled = row.enabled,
            // A persisted NULL display name stays blank in the draft so the
            // ORIGINAL "blank means preset/kind fallback" rule is preserved
            // (never re-persist the UUID row fallback as a user name).
            displayName = extras?.displayName ?: "",
            supplier = supplier,
            protocol = protocol,
            baseUrl = row.endpointSummary,
            region = extras?.region,
            nonSecretHeaders = extras?.nonSecretHeaders ?: "",
            allowsPlainHttp = extras?.allowsPlainHTTP ?: false,
            toolNameCompatibility = extras?.toolNameCompatibility ?: false,
            models = draftModels,
            defaultModelDraftId = defaultModelID,
            offerDecisions = emptyMap(),
        )
    }

    private fun findProviderRow(providerID: String): ProviderListRowUi? =
        destinationState.value.list.conversationProviders
            .firstOrNull { it.providerId.equals(providerID, ignoreCase = true) }
            ?: destinationState.value.list.imageProviders
                .firstOrNull { it.providerId.equals(providerID, ignoreCase = true) }
            ?: destinationState.value.list.videoProviders
                .firstOrNull { it.providerId.equals(providerID, ignoreCase = true) }

    override fun seedSeparateOfferEditor(
        seed: SeparateOfferSeedUi,
        role: ProviderServiceRoleUi,
    ): ProviderEditorSeedUi? = seedEditorFor(role, null)?.let {
        it.copy(
            snapshot = it.snapshot.copy(
                supplier = com.floe.android.feature.providers.SupplierChoice(
                    presetId = seed.presetId,
                    displayName = seed.presetId,
                    catalogEntryId = seed.catalogEntryId,
                    absoluteEndpointDefault = seed.endpointAbsoluteString ?: "",
                    routeFamily = "",
                    authStyle = "",
                    supportsPlainHttpChoice = seed.endpointAbsoluteString
                        ?.startsWith("http://") == true,
                    suggestsToolNameCompatibility = false,
                ),
            ),
        )
    }

    private fun mediaOffers(
        identity: ProviderEditorIdentity,
        catalog: SupplierCatalogUiState,
    ): List<OfficialMediaModelUi> {
        val id = existingProviderID(identity)
        val kind = if (id == null) null else (ProviderWire.extrasFor(id)?.kind ?: return emptyList())
        return ProviderWire.mediaOffers(catalog, catalogKinds, kind, identity.role)
    }

    override fun editorOpened(identity: ProviderEditorIdentity) {
        editorOpened(identity, null)
    }

    override fun editorOpened(identity: ProviderEditorIdentity, seededFrom: ProviderEditorSeedUi?) {
        // Epoch fencing is holder-owned; the host resets attempt metadata.
        saveFailureSequencer.reset(identity.editorId, identity.epoch)
        if (identity.editorId.startsWith("new")) {
            // ONE stable provider identity for every save attempt of this
            // editor (the native candidate requires a real UUID).
            newProviderIDs.putIfAbsent(identity.editorId, UUID.randomUUID().toString())
        }
        // Use the holder's FIRST seed (the exact object already placed into
        // drafts.open) whenever one is supplied; only seed-less direct callers
        // recompute here. This keeps the draft fields and the CAS baseline on
        // the same row read even if a list refresh lands between seed and open.
        val seed = seededFrom ?: seedEditorFor(identity.role, existingProviderID(identity))
        // Bind this editor's FROZEN CAS baseline from that seed's own row:
        // the moving VERSION comes from the exact seeded row object, the
        // stable RESOURCE identity from the remembered token (same provider
        // identity either way). A later list refresh can never rebind a
        // newer version onto this draft, and Save never adopts a live-cache
        // token; the native durable CAS still arbitrates.
        existingProviderID(identity)?.let { providerID ->
            val version = seed?.providerRevisionVersion
            val remembered = ProviderHostControllerRevisions.revision(providerID)
            if (version != null) {
                editorBaselines[identity.editorId] = HostRevision(
                    remembered?.resourceID ?: "provider.${providerID.uppercase()}",
                    version,
                )
            } else if (seededFrom == null && remembered != null) {
                // Seed-less direct open (no holder-provided seed): freeze the
                // currently remembered token ONCE here. It is still presented
                // frozen at Save and CAS-arbitrated natively; production
                // editor opens always arrive with the holder's seed.
                editorBaselines[identity.editorId] = remembered
            } else {
                editorBaselines.remove(identity.editorId)
            }
        }
        // Publish the editor projection so the form leaves the
        // "Loading configuration…" placeholder. Values come from the REAL
        // seed (saved rows + catalog offers); mutations keep transforming
        // this projection through publishEditor().
        publishEditor(identity) { seeded ->
            seeded.copy(
                isEditingExisting = existingProviderID(identity) != null,
                role = identity.role,
                credentialState = seed?.credentialState ?: seeded.credentialState,
                availableProtocols = seed?.availableProtocols ?: seeded.availableProtocols,
                discoverySupported = seed?.discoverySupported ?: seeded.discoverySupported,
                offers = seed?.offers ?: seeded.offers,
                officialMediaModels = if (identity.role != ProviderServiceRoleUi.CONVERSATION) {
                    mediaOffers(identity, destinationState.value.catalog)
                } else seeded.officialMediaModels,
                networkActionsAvailable = networkAvailable(),
                networkActionsUnavailableReason = if (networkAvailable()) null else "unavailable",
            )
        }
        // Bind ONE native host route for this live editor sheet. The token is
        // minted by the accepted Root epoch; a missing handle simply leaves
        // the save path fail-closed with the honest ingress refusal.
        beginEditorRoute(identity)
    }

    override fun editorClosed(identity: ProviderEditorIdentity, discarded: Boolean) {
        // Draft disposal is holder-owned (RAM only). In-flight host probes
        // addressed to this identity are fenced by the identity epoch check;
        // trusted DRAFT probe work is cancelled for real and its native slot
        // retired with the route. A large-profile stage follows the SAME
        // rule: only the UN-CONSUMED record is cancelled (exact owner); an
        // accepted save already owns its typed values natively until its
        // real terminal, and the native route/epoch fence sweeps regardless.
        retireProbe(identity)
        draftProbeIDs.remove(identity.editorId)
        // Frozen baseline lives only as long as this editor incarnation.
        editorBaselines.remove(identity.editorId)
        modelSets.discardFor(identity.editorId)
        endEditorRoute(identity.editorId)
    }

    override fun saveProvider(
        identity: ProviderEditorIdentity,
        draft: ProviderDraftSnapshot,
        credentialDraft: String?,
    ): Boolean {
        if (!admitted()) return false
        publishEditor(identity) { it.copy(saveInFlight = true, saveError = null) }
        val providerID = providerIDForSave(identity) ?: return false
        // The candidate (stable provider + model UUIDs, createIntent) is
        // frozen BEFORE the secret submit: the one-shot lease must carry the
        // EXACT candidate/baseRevision the public command will commit.
        val candidate = ProviderWire.candidateJson(
            providerID = providerID,
            // Existing rows keep their PERSISTED ProviderKind; only a new
            // draft derives its kind from the chosen catalog preset.
            kind = ProviderWire.extrasFor(providerID)?.kind
                // Null-safe lookup: a new draft may have no chosen preset at
                // all. ConcurrentHashMap.get(null) threw (Main
                // MAIN_FORMAL_FIRST_SAVE_CRASH_20261020). Semantics are the
                // exact trivial equivalent: persisted-kind precedence first,
                // catalog preset lookup ONLY when presetId exists, then the
                // true custom fallback.
                ?: draft.supplier?.presetId?.let { catalogKinds[it] }
                ?: CUSTOM_PROVIDER_KIND,
            createIntent = existingProviderID(identity) == null,
            draft = draft,
            modelUUID = { draftModelID -> modelUUIDFor(providerID, draft, draftModelID) },
        )
        val isExistingProvider = existingProviderID(identity) != null
        // The intent branch is chosen from the provider IDENTITY plus this
        // editor's frozen baseline revision, never from a raw revision-memory
        // hit/miss. A miss on an existing row used to fall into the
        // new-provider create/clear branch and could drop the persisted
        // credential reference.
        val existingRevision =
            if (isExistingProvider) editorBaselines[identity.editorId] else null
        if (providerSaveIntentBranch(
                isExistingProvider, existingRevision, credentialDraft,
            ) == ProviderSaveIntentBranch.REFUSE_MISSING_BASELINE
        ) {
            // Fail closed BEFORE any ingress consumption or dispatch: an
            // existing provider whose CAS token this editor never observed
            // must not degrade into create/clear and must not blindly adopt
            // a newer live-cache revision. The draft (including any typed
            // credential) stays untouched; a re-open after a real list read
            // re-seeds the baseline.
            runCatching {
                android.util.Log.w("FloeProviders", "save_refused:saveBaselineUnavailable")
            }
            onSaveFailed(identity, SaveFailurePhaseUi.PREFLIGHT, reopenSettingsCopy())
            return true
        }
        // Large profile (Main direction B): an inline candidate over the
        // frozen 16,384-byte bound stages the FULL selected-model body
        // through the trusted host — ordered, idempotent chunks within the
        // PROVEN per-model payload class — and the candidate then carries
        // ONLY the sealed immutable reference (mutually exclusive with
        // selectedModels; the native Set/Keep/Clear chain resolves it back
        // into the same typed atomic request). Never a truncation, never
        // a budget raise, never a second business store. Staging failure
        // fails the save preflight honestly: no partial save, no
        // optimistic success, no secret touched.
        var effectiveCandidate = candidate
        if (candidate.toString().encodeToByteArray().size > CANDIDATE_MAXIMUM_BYTES) {
            val route = editorRoute(identity)
            if (route == null) {
                runCatching { android.util.Log.w("FloeProviders", "model_set_route_unavailable") }
                onSaveFailed(identity, SaveFailurePhaseUi.PREFLIGHT, stagingUnavailableCopy())
                return true
            }
            val rows = (candidate["selectedModels"] as? JsonArray)
                ?.mapNotNull { it as? JsonObject } ?: emptyList()
            if (rows.isEmpty()) {
                // Oversize WITHOUT models: staging cannot help (it only
                // carries model rows); the scalar payload itself exceeds
                // the frozen candidate class. Honest typed preflight,
                // never a silent field drop.
                runCatching {
                    android.util.Log.w("FloeProviders", "candidate_scalars_too_large")
                }
                onSaveFailed(identity, SaveFailurePhaseUi.PREFLIGHT, detailsTooLargeCopy())
                return true
            }
            val staged = modelSets.stage(
                editorID = identity.editorId,
                providerID = providerID,
                baseResourceID = existingRevision?.resourceID ?: "provider.$providerID",
                baseVersion = existingRevision?.version ?: "0",
                createIntent = existingRevision == null,
                routeToken = route,
                rows = rows,
            )
            val frozenRef = (staged as? StagedModelSet.Frozen)?.ref
            if (frozenRef == null) {
                val code = (staged as? StagedModelSet.Refused)?.code ?: "model_set_unavailable"
                runCatching { android.util.Log.w("FloeProviders", "model_set_refused:$code") }
                // The closed code stays in diagnostics; the ordinary UI
                // shows the natural bilingual copy (product copy rule).
                onSaveFailed(identity, SaveFailurePhaseUi.PREFLIGHT, stagingUnavailableCopy())
                return true
            }
            effectiveCandidate = ProviderWire.stagedCandidateJson(candidate, frozenRef)
            if (effectiveCandidate.toString().encodeToByteArray().size > CANDIDATE_MAXIMUM_BYTES) {
                // Scalar-only overflow (name/headers) beyond the staged set:
                // an honest typed preflight refusal, never a dropped field.
                runCatching {
                    android.util.Log.w("FloeProviders", "model_set_candidate_unsupported")
                }
                onSaveFailed(identity, SaveFailurePhaseUi.PREFLIGHT, detailsTooLargeCopy())
                return true
            }
        }
        // One-shot credential ingress; the RAM draft is consumed here and
        // never retained, logged or placed in any error or public JSON.
        var ingressToken: String? = null
        if (credentialDraft != null) {
            ingressToken = submitBoundProviderIntent(identity, providerID, effectiveCandidate,
                existingRevision, credentialDraft)
            if (ingressToken == null) {
                onSaveFailed(identity, SaveFailurePhaseUi.CREDENTIAL_COMMIT,
                    "credential_unavailable")
                return true // the attempt was published; outcome below is final
            }
        }
        val request = when {
            ingressToken != null -> HostCommandRequest(
                command = "config.provider.save",
                scope = HostScope.ApplicationConfiguration("providers"),
                stateful = true,
                correlationID = client().correlationID("psave"),
                revision = existingRevision,
                createIntent = existingRevision == null,
                // Set carries the opaque one-shot handle ONLY; the frozen
                // candidate lives in the lease (native providerSaveSetInputs
                // refuses a candidate here).
                payload = JsonObject(
                    mapOf(
                        "secretIntent" to JsonPrimitive("set"),
                        "ingressToken" to JsonPrimitive(ingressToken),
                    ),
                ),
            )
            existingRevision != null -> HostCommandRequest(
                command = "config.provider.save",
                scope = HostScope.ApplicationConfiguration("providers"),
                stateful = true,
                correlationID = client().correlationID("psave"),
                revision = existingRevision,
                payload = JsonObject(
                    mapOf(
                        "secretIntent" to JsonPrimitive("keep"),
                        "candidate" to effectiveCandidate,
                    ),
                ),
            )
            else -> HostCommandRequest(
                command = "config.provider.save",
                scope = HostScope.ApplicationConfiguration("providers"),
                stateful = true,
                correlationID = client().correlationID("psave"),
                createIntent = true,
                payload = JsonObject(
                    mapOf(
                        "secretIntent" to JsonPrimitive("clear"),
                        "candidate" to effectiveCandidate,
                    ),
                ),
            )
        }
        host.trackOperation(request) { outcome ->
            when (outcome) {
                is HostOperationOutcome.Completed -> {
                    val providerID = outcome.detailProviderID()
                        ?: existingRevision?.resourceID?.removePrefix("provider.")
                    providerID?.let { balances?.invalidate(it) }
                    onSaveSucceeded(identity)
                    refreshProviders()
                    refreshCatalog()
                    // The committed provider/model rows are the new truth:
                    // re-read the REAL models page so the list counts, the
                    // composer picker and a reopened editor see the saved
                    // set (a same-id edit does not change the provider
                    // signature, so no other collector triggers this).
                    host.conversations.refreshModels()
                    providerID?.let { id ->
                        flowHolder.currentEditorIdentity()?.takeIf { current ->
                            current.isCurrentFor(identity)
                        }
                    }
                }
                is HostOperationOutcome.Rejected -> {
                    logProviderRefusal(outcome.code, outcome.reason)
                    onSaveFailed(identity, SaveFailurePhaseUi.PREFLIGHT,
                        providerFailureCopy(outcome.code, outcome.reason))
                }
                is HostOperationOutcome.Failed -> {
                    // Closed parse/binding identifiers only; no draft or credential data.
                    val diagnosticReasons = setOf(
                        "revisionShape", "revisionPresentUnreadable", "revisionResourceMismatch",
                        "candidateParse", "candidateModelsMissing", "candidateModelFormMixed",
                        "saveIntentRouteMismatch", "saveIntentSubjectMismatch", "saveIntentDivergence",
                        "saveIntentCreateConflict", "saveIntentSchema", "createConflict",
                        "createIntentBaseRevisionDivergence", "createIntentRevisionNonZero",
                        "candidate.id", "candidate.kind", "candidate.wireProtocol", "candidate.baseURL",
                        "candidate.displayName", "candidate.presetID", "candidate.headerValue",
                        "candidate.nonSecretHeaders", "candidate.syncEnabled", "candidate.serviceRole",
                        "candidate.selectedModels", "candidate.modelSetRef", "candidate.defaultModelID",
                    )
                    logProviderRefusal(outcome.code, outcome.reason)
                    if (outcome.reason in diagnosticReasons) runCatching {
                        android.util.Log.w("FloeProviders", "save_refused:${outcome.reason}")
                    }
                    onSaveFailed(identity, SaveFailurePhaseUi.LOCAL_COMMIT,
                        providerFailureCopy(outcome.code, outcome.reason))
                }
                HostOperationOutcome.Cancelled ->
                    onSaveFailed(identity, SaveFailurePhaseUi.PREFLIGHT, "cancelled")
                HostOperationOutcome.Superseded -> Unit
            }
        }
        return true
    }

    private fun onSaveSucceeded(identity: ProviderEditorIdentity) {
        publishEditor(identity) {
            it.copy(
                saveInFlight = false,
                saveError = null,
                saveOutcome = SaveOutcomeUi.Succeeded,
                saveFailureSequence = saveFailureSequencer.current(identity.editorId, identity.epoch),
            )
        }
        flowHolder.applyHostSaveOutcome(identity, SaveOutcomeUi.Succeeded)
        flowHolder.finalizeSavedEditor(identity)
    }

    private fun onSaveFailed(identity: ProviderEditorIdentity, phase: SaveFailurePhaseUi, message: String) {
        val sequence = saveFailureSequencer.next(identity.editorId, identity.epoch)
        val displayMessage = if (message == "staleRevision") reopenSettingsCopy() else message
        publishEditor(identity) {
            it.copy(
                saveInFlight = false,
                saveError = displayMessage,
                saveOutcome = SaveOutcomeUi.Failed(phase, displayMessage),
                saveFailureSequence = sequence,
            )
        }
        flowHolder.applyHostSaveOutcome(identity, SaveOutcomeUi.Failed(phase, displayMessage))
        flowHolder.noteSaveAttemptFinished(identity)
    }

    /** Existing composer entry points use the SAME permission owner. The
     * provider row/endpoint and the caller's launch identity must still be
     * current when a system-dialog result arrives. */
    internal fun withLocalNetworkForProvider(
        providerID: String,
        isCurrent: () -> Boolean,
        onDenied: (String) -> Unit,
        dispatch: () -> Unit,
    ): Boolean {
        val row = findProviderRow(providerID) ?: return false
        val endpoint = row.endpointSummary
        val generation = client().generation()
        val rootEpoch = host.nativeRootEpoch()
        return host.integrations.localNetwork.runExplicitAction(
            ownerID = providerID,
            endpoint = endpoint,
            isCurrent = {
                isCurrent() && client().generation() == generation &&
                    host.nativeRootEpoch() == rootEpoch &&
                    findProviderRow(providerID)?.endpointSummary == endpoint
            },
            onDenied = onDenied,
            dispatch = dispatch,
        )
    }

    internal fun localNetworkDeniedCopy(code: String): String = try {
        host.appContext.getString(
            if (code == LocalNetworkAccessBroker.CODE_RECOVERY)
                com.floe.android.R.string.providers_local_network_settings
            else com.floe.android.R.string.providers_local_network_denied,
        )
    } catch (_: RuntimeException) { "Local network access is needed. Allow it in Settings and try again." }

    private fun startProbe(
        identity: ProviderEditorIdentity,
        probe: ConnectionProbeUi,
        discovery: Boolean,
    ): Boolean {
        if (!admitted() || currentEditor(identity) == null) return false
        val editorID = identity.editorId
        val attempt = draftProbeSequencer.incrementAndGet()
        if (draftProbeAttempts.putIfAbsent(editorID, attempt) != null) return false
        publishProbeState(identity, discovery, ConnectionTestUi.Testing)

        val target = probeTargetProviderID(identity, probe)
        val route = editorRoute(identity)
        val fromDraft = flowHolder.isCurrent(identity)
        val generation = client().generation()
        val rootEpoch = host.nativeRootEpoch()
        fun canDispatch(): Boolean = draftProbeAttempts[editorID] == attempt && admitted() &&
            client().generation() == generation && host.nativeRootEpoch() == rootEpoch &&
            editorRoute(identity) == route &&
            (!fromDraft || flowHolder.probeFor(identity) == probe)

        val broker = host.integrations.localNetwork
        val dispatch = {
            if (target != null && !discovery) {
                runSavedConnectionTest(identity, probe, target, attempt, fromDraft)
            } else {
                submitDraftProbe(identity, probe, target, discovery, attempt, fromDraft)
            }
        }
        if (!broker.isLocalLikely(probe.endpointAbsoluteString)) {
            dispatch()
            return true
        }
        val accepted = broker.runExplicitAction(
            ownerID = editorID,
            endpoint = probe.endpointAbsoluteString,
            isCurrent = {
                // A changed draft can retire its old permission request even
                // if no network request has started yet.
                val current = canDispatch()
                if (!current) finishProbe(identity, discovery, attempt, ConnectionTestUi.Idle)
                current
            },
            onDenied = { code ->
                finishProbe(identity, discovery, attempt,
                    ConnectionTestUi.Failed(localNetworkDeniedCopy(code)))
            },
            dispatch = dispatch,
        )
        if (!accepted) finishProbe(identity, discovery, attempt, ConnectionTestUi.Idle)
        return accepted
    }

    override fun testConnection(identity: ProviderEditorIdentity, probe: ConnectionProbeUi): Boolean =
        startProbe(identity, probe, discovery = false)

    private fun runSavedConnectionTest(
        identity: ProviderEditorIdentity,
        probe: ConnectionProbeUi,
        providerID: String,
        attempt: Long,
        fromDraft: Boolean,
    ) {
        host.trackOperation(
            HostCommandRequest(
                command = "config.provider.probe",
                scope = HostScope.ApplicationConfiguration("providers"),
                stateful = false,
                correlationID = client().correlationID("pprobe"),
                payload = JsonObject(mapOf(
                    "providerID" to JsonPrimitive(providerID),
                    "mode" to JsonPrimitive(HostProviderProbeMode.TEST.wire),
                )),
            ),
            beforeSubmit = {
                draftProbeAttempts[identity.editorId] == attempt &&
                    (!fromDraft || flowHolder.probeFor(identity) == probe)
            },
        ) { outcome ->
            when (outcome) {
                is HostOperationOutcome.Completed ->
                    settleProbe(identity, probe, false, attempt, fromDraft, outcome.value as? JsonObject)
                is HostOperationOutcome.Rejected ->
                    finishProbe(identity, false, attempt, probeFailure(false, outcome.code, outcome.reason))
                is HostOperationOutcome.Failed ->
                    finishProbe(identity, false, attempt, probeFailure(false, outcome.code, outcome.reason))
                HostOperationOutcome.Cancelled, HostOperationOutcome.Superseded ->
                    finishProbe(identity, false, attempt, ConnectionTestUi.Idle)
            }
        }
    }

    /**
     * A bounded native probe owns both draft and saved discovery results.
     * The larger result buffer lets a full provider list reach the editor.
     */
    private fun submitDraftProbe(
        identity: ProviderEditorIdentity,
        probe: ConnectionProbeUi,
        savedTarget: String?,
        discovery: Boolean,
        attempt: Long,
        fromDraft: Boolean,
    ) {
        val route = editorRoute(identity)
        if (route == null) {
            finishProbe(identity, discovery, attempt, probeFailure(discovery))
            return
        }
        val editorID = identity.editorId
        val providerID = savedTarget ?: existingProviderID(identity)
            ?: draftProbeIDs.computeIfAbsent(editorID) { UUID.randomUUID().toString() }
        val extras = ProviderWire.extrasFor(providerID)
        val preset = probe.supplierPresetId ?: extras?.presetID
        val candidate = ProviderWire.draftProbeCandidate(
            providerID = providerID,
            kind = preset?.let(catalogKinds::get) ?: extras?.kind ?: CUSTOM_PROVIDER_KIND,
            role = identity.role,
            displayName = extras?.displayName,
            presetID = preset,
            probe = probe,
        )
        val mode = when {
            savedTarget != null -> HostProviderProbeMode.SAVED_DISCOVERY
            discovery -> HostProviderProbeMode.DISCOVERY
            else -> HostProviderProbeMode.TEST
        }
        val handle = draftProbe.submit(candidate.toString(), probe.credentialDraft, route, mode)
        if (handle == null) {
            finishProbe(identity, discovery, attempt, probeFailure(discovery))
            return
        }
        draftProbeHandles[editorID] = handle
        host.scope.launch(host.ioDispatcher) {
            val deadline = System.nanoTime() + DRAFT_PROBE_BUDGET_NANOS
            try {
                while (System.nanoTime() < deadline && draftProbeAttempts[editorID] == attempt) {
                    val envelope = draftProbe.poll(handle, route)
                    if (envelope == "P") {
                        kotlinx.coroutines.delay(DRAFT_PROBE_POLL_MILLIS)
                        continue
                    }
                    val payload = if (envelope.startsWith("S")) {
                        runCatching {
                            Json.parseToJsonElement(envelope.substring(1)) as? JsonObject
                        }.getOrNull()
                    } else null
                    draftProbeHandles.remove(editorID, handle)
                    settleProbe(identity, probe, discovery, attempt, fromDraft, payload)
                    return@launch
                }
                finishProbe(identity, discovery, attempt, probeFailure(discovery))
            } finally {
                if (draftProbeHandles.remove(editorID, handle)) draftProbe.cancel(handle, route)
            }
        }
    }

    private fun settleProbe(
        identity: ProviderEditorIdentity,
        probe: ConnectionProbeUi,
        discovery: Boolean,
        attempt: Long,
        fromDraft: Boolean,
        payload: JsonObject?,
    ) {
        if (draftProbeAttempts[identity.editorId] != attempt) return
        if (fromDraft && flowHolder.probeFor(identity) != probe) {
            finishProbe(identity, discovery, attempt, ConnectionTestUi.Idle)
            return
        }
        val status = payload?.let(ProviderWire::statusOf)
        val state = when {
            status == "cancelled" -> ConnectionTestUi.Idle
            payload != null && (status == "connected" || (discovery && status == "catalog")) -> {
                if (discovery) {
                    val models = ProviderWire.conversationSuggestions(payload)
                    flowHolder.mergeHostCandidateModels(identity, models)
                    ConnectionTestUi.Succeeded(models.size, fromCatalog = status == "catalog")
                } else {
                    ConnectionTestUi.Succeeded(ProviderWire.discoveredCount(payload))
                }
            }
            else -> probeFailure(discovery, payload?.let(ProviderWire::failureOf),
                payload?.let(ProviderWire::reasonOf))
        }
        finishProbe(identity, discovery, attempt, state)
    }

    private fun finishProbe(
        identity: ProviderEditorIdentity,
        discovery: Boolean,
        attempt: Long,
        result: ConnectionTestUi,
    ) {
        if (draftProbeAttempts.remove(identity.editorId, attempt)) {
            publishProbeState(identity, discovery, result)
        }
    }

    private fun publishProbeState(
        identity: ProviderEditorIdentity,
        discovery: Boolean,
        result: ConnectionTestUi,
    ) {
        updateDestination { state ->
            val editor = state.editor?.takeIf { it.identity.isCurrentFor(identity) }
                ?: return@updateDestination state
            state.copy(editor = if (discovery) editor.copy(discoveryState = result)
                else editor.copy(testState = result))
        }
    }

    private fun probeFailure(
        discovery: Boolean,
        code: String? = null,
        reason: String? = null,
    ): ConnectionTestUi.Failed {
        val (resource, fallback) = when {
            reason == "subscriptionCatalogOnly" ->
                com.floe.android.R.string.providers_probe_subscription_catalog to
                    "Use the subscription catalog to add models, then try a chat to verify access."
            reason == "subscriptionCatalogUnavailable" ->
                com.floe.android.R.string.providers_probe_subscription_unavailable to
                    "The subscription model catalog is unavailable."
            code == "credentialUnavailable" || reason == "draftValidation.connectionChangedRequiresNewCredential" ->
                com.floe.android.R.string.providers_probe_credential to
                    "Enter the API key for these connection settings and try again."
            code == "invalidEnvelope" ->
                return ConnectionTestUi.Failed(providerFailureCopy(code, reason))
            discovery ->
                com.floe.android.R.string.providers_discovery_failed to
                    "Couldn't load models. Check the endpoint, API key and network, or add a model manually."
            else ->
                com.floe.android.R.string.providers_probe_unavailable to
                    "Couldn't verify the connection. Check the endpoint, API key and network."
        }
        return ConnectionTestUi.Failed(
            runCatching { host.appContext.getString(resource) }.getOrDefault(fallback),
        )
    }

    private fun reopenSettingsCopy(): String =
        runCatching {
            host.appContext.getString(com.floe.android.R.string.providers_save_reopen_required)
        }.getOrElse { "Reopen these settings and try again." }

    private fun stagingUnavailableCopy(): String =
        runCatching {
            host.appContext.getString(com.floe.android.R.string.providers_staging_unavailable)
        }.getOrElse { "Couldn't prepare this provider's model list for saving. Try again." }

    private fun detailsTooLargeCopy(): String =
        runCatching {
            host.appContext.getString(com.floe.android.R.string.providers_save_details_too_large)
        }.getOrElse { "This provider's name or headers are too large to save. Shorten them and try again." }

    /**
     * Maps a CLOSED native probe/save refusal into actionable ordinary-UI
     * copy. Today only the observed envelope-refusal family is remapped:
     * plain-HTTP endpoints require the local/private opt-in, and native
     * refuses them typed BEFORE any request (Main G04-R2 actual-UI proof:
     * the raw closed identifier `invalidEnvelope` surfaced while the opt-in
     * switch was off; turning the switch on connected and saved unchanged).
     * Other codes retain their existing behavior. Diagnostic logs contain
     * only the code and a constant category, never arbitrary reason text.
     */
    internal fun providerFailureCopy(code: String, reason: String?): String = when {
        code != "invalidEnvelope" -> code
        reason?.contains("plainHTTPRequiresAcknowledgement") == true -> plainHttpAckCopy()
        reason?.contains("plainHTTPRequiresPrivateNetwork") == true -> plainHttpPrivateCopy()
        else -> settingsInvalidCopy()
    }

    private fun plainHttpAckCopy(): String = runCatching {
        host.appContext.getString(
            com.floe.android.feature.providers.R.string.providers_error_plain_http_ack,
        )
    }.getOrElse {
        "This endpoint uses plain HTTP. Turn on Allow plain HTTP " +
            "(local/private only), or use an HTTPS address."
    }

    private fun plainHttpPrivateCopy(): String = runCatching {
        host.appContext.getString(
            com.floe.android.feature.providers.R.string.providers_error_plain_http_private,
        )
    }.getOrElse {
        "Plain HTTP is only allowed for localhost or private-network addresses. " +
            "Use a local or private address, or switch to HTTPS."
    }

    private fun settingsInvalidCopy(): String = runCatching {
        host.appContext.getString(
            com.floe.android.feature.providers.R.string.providers_error_settings_invalid,
        )
    }.getOrElse {
        "Couldn't use these provider settings. Check the endpoint, protocol, " +
            "name and headers, then try again."
    }

    /** A matching prefix cannot prove that the remaining text is safe to log. */
    private fun logProviderRefusal(code: String, reason: String?) {
        if (code != "invalidEnvelope") return
        val category = when {
            reason?.contains("plainHTTPRequiresAcknowledgement") == true ->
                "plainHTTPRequiresAcknowledgement"
            reason?.contains("plainHTTPRequiresPrivateNetwork") == true ->
                "plainHTTPRequiresPrivateNetwork"
            else -> "invalidProviderSettings"
        }
        runCatching {
            android.util.Log.w("FloeProviders", "provider_refused:$code:$category")
        }
    }

    private fun retireProbe(identity: ProviderEditorIdentity) {
        draftProbeAttempts.remove(identity.editorId)
        draftProbeHandles.remove(identity.editorId)?.let { handle ->
            editorRoute(identity)?.let { route -> draftProbe.cancel(handle, route) }
        }
    }

    override fun cancelConnectionTest(identity: ProviderEditorIdentity) {
        if (currentEditor(identity)?.testState != ConnectionTestUi.Testing) return
        retireProbe(identity)
        publishProbeState(identity, discovery = false, ConnectionTestUi.Idle)
    }

    override fun discoverModels(identity: ProviderEditorIdentity, probe: ConnectionProbeUi): Boolean =
        startProbe(identity, probe, discovery = true)

    override fun cancelModelDiscovery(identity: ProviderEditorIdentity) {
        if (currentEditor(identity)?.discoveryState != ConnectionTestUi.Testing) return
        retireProbe(identity)
        publishProbeState(identity, discovery = true, ConnectionTestUi.Idle)
    }

    /** Only a matching live draft may reuse the saved profile and its key. */
    private fun probeTargetProviderID(
        identity: ProviderEditorIdentity,
        probe: ConnectionProbeUi,
    ): String? {
        val existing = existingProviderID(identity) ?: return null
        if (probe.credentialDraft != null) return null
        val row = findProviderRow(existing) ?: return null
        val extras = ProviderWire.extrasFor(existing) ?: return null
        val draftEndpoint = probe.endpointAbsoluteString.trim().trimEnd('/')
        val savedEndpoint = row.endpointSummary.trim().trimEnd('/')
        if (draftEndpoint.isEmpty() || draftEndpoint != savedEndpoint ||
            probe.wireProtocol.swiftRaw != extras.wireProtocol ||
            probe.allowsPlainHttp != extras.allowsPlainHTTP ||
            probe.toolNameCompatibility != extras.toolNameCompatibility ||
            (probe.supplierPresetId != null && probe.supplierPresetId != extras.presetID) ||
            probe.nonSecretHeaders != ProviderFormLogic.parseNonSecretHeaderLines(extras.nonSecretHeaders)
        ) return null
        return existing
    }

    override fun supplierPresetChosen(preset: SupplierPresetUi) {
        // Holder-owned draft application; nothing host-side to persist.
    }

    override fun supplierCatalogEntryChosen(entry: OfficialSupplierUi) {
        // Holder-owned draft application; nothing host-side to persist.
    }

    override fun requestCatalogRefresh(): Boolean {
        if (!admitted()) return false
        refreshCatalog()
        return true
    }

    override fun serviceOfferRequiresDiscovery(
        identity: ProviderEditorIdentity,
        role: ProviderServiceRoleUi,
    ): Boolean = currentEditor(identity)?.offers
        ?.firstOrNull { it.role == role }?.requiresDiscovery
        ?: destinationState.value.editor?.offers
            ?.firstOrNull { it.role == role }?.requiresDiscovery
        ?: false

    override fun requestOfferDiscovery(identity: ProviderEditorIdentity, role: ProviderServiceRoleUi): Boolean {
        val editor = currentEditor(identity) ?: return false
        if (editor.offers.none { it.role == role }) return false
        val probe = flowHolder.probeFor(identity) ?: return false
        return discoverModels(identity, probe)
    }

    override fun offerDecisionChanged(
        identity: ProviderEditorIdentity,
        role: ProviderServiceRoleUi,
        enabled: Boolean,
    ) {
        // Draft decision is holder-owned; the save candidate carries it.
    }

    override fun offerPromptConfirmed(identity: ProviderEditorIdentity, roles: Set<ProviderServiceRoleUi>) {
        // Local prompt resolution; separate-offer editors open via the holder.
    }

    override fun offerPromptDeclined(identity: ProviderEditorIdentity) {
        // Local prompt resolution.
    }

    // -------------------------------------------------------------- internals

    private fun currentEditor(identity: ProviderEditorIdentity): ProviderEditorUiState? =
        destinationState.value.editor?.takeIf { it.identity.isCurrentFor(identity) }

    private fun publishEditor(
        identity: ProviderEditorIdentity,
        transform: (ProviderEditorUiState) -> ProviderEditorUiState,
    ) {
        updateDestination { state ->
            val editor = state.editor
            if (editor == null || !editor.identity.isCurrentFor(identity)) {
                // Seed a minimal editor projection for this identity so the
                // outcome has a truthful landing spot; the destination only
                // renders it when the holder's current identity matches.
                val seeded = ProviderEditorUiState(
                    identity = identity,
                    isEditingExisting = existingProviderID(identity) != null,
                    role = identity.role,
                    credentialState = ProviderCredentialStateUi.AWAITING_CONFIGURATION,
                    credentialRequirementMessage = null,
                    availableProtocols = WireProtocolUi.entries.toList(),
                    testState = ConnectionTestUi.Idle,
                    discoverySupported = identity.role == ProviderServiceRoleUi.CONVERSATION,
                    offers = emptyList(),
                    networkActionsAvailable = networkAvailable(),
                    networkActionsUnavailableReason = if (networkAvailable()) null else "unavailable",
                )
                state.copy(editor = transform(seeded))
            } else {
                state.copy(editor = transform(editor))
            }
        }
    }

    /** Existing saved provider id (UUID prefix of the identity), or null. */
    private fun existingProviderID(identity: ProviderEditorIdentity): String? {
        val match = EXISTING_EDITOR_ID.matchEntire(identity.editorId) ?: return null
        return runCatching { UUID.fromString(match.groupValues[1]) }.getOrNull()?.toString()
    }

    /** The REAL provider identity this editor saves into: an existing row's
     *  UUID or the one UUID minted for a new provider (never a role string). */
    private fun providerIDForSave(identity: ProviderEditorIdentity): String? =
        existingProviderID(identity) ?: newProviderIDs[identity.editorId]

    /** One stable ModelProfile UUID per provider+staged row. */
    private fun modelProfileUUID(providerID: String, draftModelID: String): String =
        modelProfileIDs.computeIfAbsent("$providerID|$draftModelID") {
            UUID.randomUUID().toString()
        }

    /**
     * A SAVED model row keeps its canonical ModelProfile UUID (never a freshly
     * minted one): rewriting identities would orphan the preferences default
     * and every historical run's model reference. Only a genuinely new
     * (manual/discovered) row receives a minted identity.
     */
    private fun modelUUIDFor(
        providerID: String,
        draft: ProviderDraftSnapshot,
        draftModelID: String,
    ): String {
        val saved = draft.models.firstOrNull { it.draftModelId == draftModelID }
            ?.savedModelId
        return saved ?: modelProfileUUID(providerID, draftModelID)
    }

    /**
     * Admit ONE live editor incarnation and bind its native host route. The
     * shared UI generation is allocated exactly once per editor creation;
     * the native Root epoch is captured NOW (the actual accepted bootstrap
     * generation) and asserted by the native admission.
     */
    private fun beginEditorRoute(identity: ProviderEditorIdentity) {
        val uiGeneration = HostUiAdmission.nextGeneration()
        val nativeEpoch = host.nativeRootEpoch()
        val token = if (nativeEpoch != null) {
            routeAuthority.open(
                HostEditorKind.PROVIDER, identity.editorId, uiGeneration, nativeEpoch)
        } else {
            null
        }
        if (token != null && isOpaqueHostRouteToken(token)) {
            editorRouteTokens[identity.editorId] = token
        } else {
            editorRouteTokens.remove(identity.editorId)
        }
    }

    /** Exact-ownership close; a stale handle can never clear a newer route. */
    private fun endEditorRoute(editorId: String) {
        editorRouteTokens.remove(editorId)?.let(routeAuthority::clear)
    }

    /**
     * This editor incarnation's own route handle. A missing handle is NOT
     * re-minted here: a late save from an old editor must fail closed rather
     * than mint a newer incarnation that could evict a newer editor.
     */
    private fun editorRoute(identity: ProviderEditorIdentity): String? =
        editorRouteTokens[identity.editorId]?.takeIf(::isOpaqueHostRouteToken)

    /**
     * Freeze the closed Set intent (subject + same candidate + baseRevision)
     * and hand it to the trusted native seam with this editor's route handle
     * and the bounded secret bytes. Returns the one-shot `int:v1:` handle or
     * null; the secret never enters any command, log or state.
     */
    private fun submitBoundProviderIntent(
        identity: ProviderEditorIdentity,
        providerID: String,
        candidate: JsonObject,
        existingRevision: HostRevision?,
        secret: String,
    ): String? {
        val route = editorRoute(identity) ?: return null
        val baseRevision = existingRevision?.let {
            JsonObject(
                mapOf(
                    "resourceID" to JsonPrimitive(it.resourceID),
                    "version" to JsonPrimitive(it.version),
                ),
            )
        } ?: JsonObject(
            mapOf(
                "resourceID" to JsonPrimitive("provider.$providerID"),
                // Expected-absent marker only for a real create intent.
                "version" to JsonPrimitive("0"),
            ),
        )
        val intentCore = JsonObject(
            mapOf(
                "subject" to JsonObject(
                    mapOf(
                        "kind" to JsonPrimitive("providerSave"),
                        "id" to JsonPrimitive(providerID),
                    ),
                ),
                "intent" to JsonPrimitive("set"),
                "baseRevision" to baseRevision,
                "candidate" to candidate,
            ),
        ).toString()
        val bytes = secret.toByteArray(Charsets.UTF_8)
        return try {
            val token = secureIngress.submit(intentCore, route, bytes)
            token?.takeIf(::isOpaqueIngressToken)
        } finally {
            bytes.fill(0)
        }
    }

    private fun HostOperationOutcome.Completed.detailProviderID(): String? = null

    /** Current list rows for composer wiring. */
    val configuredProviders: List<ProviderListRowUi>
        get() = destinationState.value.list.let {
            it.conversationProviders + it.imageProviders + it.videoProviders
        }

    private companion object {
        const val CUSTOM_PRESET_ID = "custom"
        const val CUSTOM_PROVIDER_KIND = "custom"
        /** Frozen native `ProviderSaveCandidate` byte bound (16 KiB). */
        const val CANDIDATE_MAXIMUM_BYTES = 16_384
        /** Frozen `config.model.save` full-snapshot payload bound. */
        const val MODEL_ROW_MAXIMUM_BYTES = 61_440
        /** Maximum legacy-repair writes one model may receive per process. */
        const val MAX_CAPABILITY_REPAIR_ATTEMPTS_PER_MODEL = 2
        /** Continuation bounds for one read chain (composer page budget). */
        const val MAX_PAGE_CHAIN = 8
        const val MAX_PAGE_CHAIN_ROWS = 256
        /** Bounded draft-probe poll budget (adapter transport has its own
         *  timeouts; this only stops a UI poller from running forever). */
        const val DRAFT_PROBE_BUDGET_NANOS = 120_000_000_000L
        const val DRAFT_PROBE_POLL_MILLIS = 150L
        /**
         * The ACTUAL holder identity for an existing provider is
         * `"<providerUUID>-<role>-<openCounter>"` (ProviderFlowHolder). The
         * previous pattern required the string to END right after the UUID's
         * hyphen (`matchEntire`), so every real existing editor was
         * misclassified as new and reopened blank. A UUID prefix followed by
         * the role/counter suffix is the exact existing shape; `new-…` and
         * `separate-…` identities keep their own prefixes and never match.
         */
        val EXISTING_EDITOR_ID = Regex(
            "^([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})(?:-[A-Za-z0-9_.-]*)?$")
    }
}

/**
 * Strict-tolerant wire decoders for the providers/models/catalogue owner
 * pages. Required fields decode exactly; unknown fields are ignored by the
 * pinned JSON library. Where the owner wire schema is still source-pending,
 * the decoder reads only the documented closed keys and the HANDOFF records
 * the typed adaptation delta — no alternate schema is invented here.
 */
internal object ProviderWire {

    data class ProviderRows(
        val conversationProviders: List<ProviderListRowUi>,
        val imageProviders: List<ProviderListRowUi>,
        val videoProviders: List<ProviderListRowUi>,
    )

    /**
     * One REAL `config.models.list` row: the ORIGINAL `ModelProfile` JSON plus
     * its `revision {resourceID:"model.<uuid>",version:<digest>}`. This is the
     * same row shape the conversation model projection consumes; the provider
     * row count is derived from these rows (ConfigProviderSummary has no
     * `modelCount` member — the previous decoder invented a default of 0).
     */
    data class ModelRow(
        val id: String,
        val providerId: String,
        val remoteModelId: String,
        val displayName: String,
        val isEnabled: Boolean,
        val isHiddenFromPrimaryPicker: Boolean,
        val capabilitiesRaw: Int?,
        val contextTokens: Int,
        val maxOutputTokens: Int,
        val reasoningEffort: String?,
        val savedMetadata: ModelSavedMetadataUi? = null,
        /** Exact immutable owned read (incl. opaque revision) for narrow
         * full-snapshot model edits such as the reasoning shortcut. */
        val originalProjection: JsonObject? = null,
    ) {
        /** Text-capable for the ordinary conversation composer. The run
         * admission uses the EFFECTIVE mask (`explicit ?? capabilities`), so
         * the picker must use the same field or it offers a model the run
         * will refuse. This deliberately does NOT apply the editor's narrow
         * legacy inference: until the atomic repair lands, run admission
         * really does refuse such a row and the composer must not offer it. */
        val supportsText: Boolean
            get() {
                val bits = savedMetadata?.explicitCapabilitiesRaw
                    ?: capabilitiesRaw ?: return true
                return (bits and TEXT_CAPABILITY_BIT) != 0
            }

        companion object {
            const val TEXT_CAPABILITY_BIT = 1
        }
    }

    /**
     * ConfigProviderSummary members the App needs but the list row UI omits.
     * `displayName` is the PERSISTED value (null = the original
     * blank-means-preset/kind fallback), `presetID` and `nonSecretHeaders`
     * come from the bounded additive secret-free read projection (Main
     * authorization 2026-10-20) so an existing provider can be reopened and
     * Keep-saved losslessly.
     */
    data class ProviderExtras(
        val kind: String,
        val wireProtocol: String,
        val allowsPlainHTTP: Boolean,
        val toolNameCompatibility: Boolean,
        val displayName: String?,
        val presetID: String? = null,
        val nonSecretHeaders: String = "",
        /** Persisted `region` column (ConfigProviderSummary). Carried back into
         * the editor draft so a name-only endpoint edit re-emits the exact
         * value; it is never derived from the endpoint or a preset. */
        val region: String? = null,
    )

    /** Persisted preset → supplier selection (display only; an explicit
     *  preset choice still owns endpoint-default application). */
    fun supplierChoiceFor(
        presetID: String,
        displayName: String,
        endpoint: String,
    ): SupplierChoice = SupplierChoice(
        presetId = presetID,
        displayName = displayName,
        catalogEntryId = presetID,
        absoluteEndpointDefault = endpoint,
        routeFamily = "",
        authStyle = "",
        supportsPlainHttpChoice = endpoint.startsWith("http://"),
        suggestsToolNameCompatibility = false,
    )

    /** Capability bits → the editor's typed capability set. */
    fun capabilitiesOf(raw: Int?): Set<ModelCapabilityUi> {
        if (raw == null) return emptySet()
        return ModelCapabilityUi.entries.filter { (raw and it.swiftBit) != 0 }.toSet()
    }

    /** App-scope registry of the real summary fields (never invented). */
    private val providerExtras = java.util.concurrent.ConcurrentHashMap<String, ProviderExtras>()

    fun extrasFor(providerId: String): ProviderExtras? =
        providerExtras[providerId.uppercase()]

    /**
     * Decodes one `config.models.list` page (`{"rows":[ModelProfile…]}`).
     * Unknown fields are ignored; a row without its real id/provider identity
     * is skipped (never fabricated).
     *
     * FULL-ROW READ FIDELITY (job-7d4d4e41017f4391): an unprocessed chunk
     * marker (the additive closed `modelRead` transport row streamed by
     * ModelPageReadController) is NEVER a model row and NEVER silently
     * skipped — a page that still carries one means the reader did not
     * complete the reconstruction, so the whole page fails to decode and
     * the consumer keeps its last real projection instead of losing a
     * saved model. Pages consumed here are ordinary complete ORIGINAL
     * pages (the reader replaces marker pages with reconstructed rows).
     */
    fun decodeModelRows(value: JsonElement): List<ModelRow>? {
        val rows = (value as? JsonObject)?.get("rows") as? JsonArray ?: return null
        if (rows.any { ModelPageReadController.isChunkRow(it) }) return null
        return rows.mapNotNull { element ->
            val obj = element as? JsonObject ?: return@mapNotNull null
            val id = obj.string("id") ?: return@mapNotNull null
            val providerID = obj.string("providerID") ?: return@mapNotNull null
            val remote = obj.string("remoteModelID") ?: return@mapNotNull null
            val capabilities = (obj["capabilities"] as? JsonObject)
                ?.long("rawValue")?.toInt()
                ?: (obj["capabilities"] as? JsonPrimitive)?.longOrNull?.toInt()
                ?: (obj["capabilities"] as? JsonArray)
                    ?.mapNotNull { (it as? JsonPrimitive)?.longOrNull?.toInt() }
                    ?.fold(0) { bits, bit -> bits or bit }
            val limits = obj["limits"] as? JsonObject
            ModelRow(
                id = id,
                providerId = providerID,
                remoteModelId = remote,
                displayName = obj.string("displayName") ?: remote,
                isEnabled = obj.bool("isEnabled") ?: true,
                isHiddenFromPrimaryPicker = obj.bool("isHiddenFromPrimaryPicker") ?: false,
                capabilitiesRaw = capabilities,
                contextTokens = limits?.long("contextTokens")?.toInt() ?: 0,
                maxOutputTokens = limits?.long("maxOutputTokens")?.toInt() ?: 0,
                reasoningEffort = obj.string("reasoningEffort"),
                originalProjection = obj,
                savedMetadata = ModelSavedMetadataUi(
                    pricingJSON = obj["pricing"]?.takeUnless { it is kotlinx.serialization.json.JsonNull }?.toString(),
                    useSurfacesJSON = obj["useSurfaces"]?.takeUnless { it is kotlinx.serialization.json.JsonNull }?.toString(),
                    explicitCapabilitiesJSON = obj["explicitCapabilities"]?.takeUnless { it is kotlinx.serialization.json.JsonNull }?.toString(),
                    explicitCapabilitiesRaw = optionBits(obj["explicitCapabilities"]),
                    capabilitiesRaw = capabilities,
                    reasoningEffortRaw = obj.string("reasoningEffort"),
                ),
            )
        }
    }

    private fun optionBits(value: JsonElement?): Int? =
        (value as? JsonObject)?.long("rawValue")?.toInt()
            ?: (value as? JsonPrimitive)?.longOrNull?.toInt()
            ?: (value as? JsonArray)?.mapNotNull { (it as? JsonPrimitive)?.longOrNull?.toInt() }
                ?.fold(0) { bits, bit -> bits or bit }

    /** One production seed path, retaining metadata with the row instead
     * of a mutable global model-ID registry or a later unrelated read. */
    internal fun savedModelDraft(model: ModelRow): ModelDraftRowUi {
        // The editor shows the row's real selected state, never a fabricated
        // one: a proven legacy ownership mask derives its values from the
        // complete base row (see ProviderFormLogic), while a reviewed zero,
        // approval-only 32 or media 8 override stays exactly authoritative.
        // Role bits are not forced here — a deliberately reviewed empty row
        // must not regain TEXT just by opening the editor.
        val selectedBits = ProviderFormLogic.effectiveSelectedCapabilities(
            baseCapabilities = model.capabilitiesRaw,
            explicitCapabilities = model.savedMetadata?.explicitCapabilitiesRaw,
        )
        return ModelDraftRowUi(
            draftModelId = model.id, savedModelId = model.id,
            remoteModelID = model.remoteModelId, displayName = model.displayName,
            enabled = model.isEnabled, hiddenFromPrimaryPicker = model.isHiddenFromPrimaryPicker,
            capabilities = capabilitiesOf(selectedBits),
            reasoningEffort = ReasoningEffortUi.entries.firstOrNull {
                it.swiftRaw == model.reasoningEffort
            } ?: ReasoningEffortUi.AUTOMATIC,
            contextTokens = model.contextTokens, maxOutputTokens = model.maxOutputTokens,
            source = com.floe.android.feature.providers.ModelSourceUi.SAVED,
            selectedForSave = true, savedMetadata = model.savedMetadata,
        )
    }

    /**
     * Reads the persisted default agent model id from
     * `config.preferences.get` (`{"preferences":{"defaultAgentModelID":…}}`).
     */
    fun decodeDefaultAgentModel(value: JsonElement?): String? {
        val root = value as? JsonObject ?: return null
        val preferences = root["preferences"] as? JsonObject ?: return null
        return preferences.string("defaultAgentModelID")
    }

    /**
     * Decodes the ACTUAL `config.providers.list` effect value.
     *
     * Main decision 2026-10-20 (OBJECT-only carrier): the domain page is the
     * `ConfigPageComposer` document — `ConfigProviderSummary` objects
     * (`id, kind, wireProtocol, baseURL, displayName, region, isEnabled,
     * allowsPlainHTTP, toolNameCompatibility, createdAt, updatedAt,
     * syncRevision, secret{configured, opaqueReference, synchronizable}`) —
     * and the G02 domain-to-carrier binder composes that LIST into the
     * frozen effect carrier as the explicit OBJECT `{"rows":[...]}`. This
     * reader consumes EXACTLY that rows shape: the carrier never delivers a
     * top-level array (accepting one here could only mask a regression or an
     * unfixed carrier), so any other document is a decode failure (the
     * caller shows the load error); no empty-list substitute is invented.
     * There is no per-row `revision` object; the provider CAS revision is
     * the canonical `provider.<uuid>` / `<syncRevision>` mapping
     * (`ConfigRevision.provider`), derived here from the REAL persisted
     * value so a subsequent save/delete uses the actual revision.
     *
     * ADDITIVE ROLE PROJECTION: the secret-free `serviceRoles` string array
     * (conversation/image/video, emitted by newer native builds from the
     * persisted model surface bits) buckets the row into EVERY section it
     * serves. Absent on older native builds: the conversation-only default
     * keeps the previous behavior byte-identical.
     */
    fun decodeProviderRows(
        value: JsonElement,
        modelCounts: Map<String, Int> = emptyMap(),
    ): ProviderRows? {
        val rows = (value as? JsonObject)?.get("rows") as? JsonArray ?: return null
        val conversation = ArrayList<ProviderListRowUi>()
        val image = ArrayList<ProviderListRowUi>()
        val video = ArrayList<ProviderListRowUi>()
        for (element in rows) {
            val obj = element as? JsonObject ?: continue
            val id = obj.string("providerID") ?: obj.string("id") ?: continue
            val persistedName = obj.string("displayName")
            val displayName = persistedName ?: id
            val enabled = obj.bool("enabled") ?: obj.bool("isEnabled") ?: true
            // The real count comes ONLY from the `config.models.list` page for
            // this provider (ConfigProviderSummary has no modelCount member;
            // the previous default-0 was an invented value). An unloaded page
            // honestly reports 0 until the models read lands.
            val modelCount = modelCounts[id.uppercase()] ?: 0
            obj.string("kind")?.let { kind ->
                providerExtras[id.uppercase()] = ProviderExtras(
                    kind = kind,
                    wireProtocol = obj.string("wireProtocol") ?: "",
                    allowsPlainHTTP = obj.bool("allowsPlainHTTP") ?: false,
                    toolNameCompatibility = obj.bool("toolNameCompatibility") ?: false,
                    displayName = persistedName,
                    // Bounded additive secret-free projection (Main
                    // authorization 2026-10-20): persisted catalog preset and
                    // the ORIGINAL vetted non-secret header map. Unknown to
                    // older producers (absent = nil/empty).
                    presetID = obj.string("presetID"),
                    nonSecretHeaders = headerLines(obj["nonSecretHeaders"] as? JsonObject),
                    region = obj.string("region"),
                )
            }
            val secret = obj["secret"] as? JsonObject
            val credential = if (obj.bool("credentialConfigured") == true ||
                secret?.bool("configured") == true
            ) {
                ProviderCredentialStateUi.CONFIGURED
            } else {
                ProviderCredentialStateUi.AWAITING_CONFIGURATION
            }
            // The ACTUAL roles this provider serves, emitted by the native
            // `config.providers.list` projection as the additive secret-free
            // `serviceRoles` array (derived there from the persisted model
            // surface bits — FloeModels ProviderServiceRoles — never from
            // names/presets/kinds). Older native builds omit the field:
            // the conversation-only default below is the documented backward
            // compatibility behavior, NOT an inference. Unknown entries and
            // an empty array are sanitized to the same default so a row can
            // never vanish from every section.
            val roles = decodeServiceRoles(obj["serviceRoles"])
            val revision = (obj["revision"] as? JsonObject)?.let {
                val resourceID = it.string("resourceID")
                val version = it.string("version")
                if (resourceID != null && version != null) {
                    HostRevision(resourceID, version)
                } else null
            } ?: obj.long("syncRevision")?.let { syncRevision ->
                // Canonical persisted provider revision (ConfigRevision.provider):
                // resourceID "provider.<uuid>", version "<syncRevision>".
                HostRevision("provider.$id", syncRevision.toString())
            }
            revision?.let { ProviderHostControllerRevisions.remember(id, it) }
            val endpoint = obj.string("endpointSummary")
                ?: obj.string("baseURL") ?: ""
            val row = ProviderListRowUi(
                providerId = id,
                displayName = displayName,
                endpointSummary = endpoint,
                modelCount = modelCount,
                enabled = enabled,
                credentialState = credential,
                revisionVersion = revision?.version,
            )
            // A provider serves EVERY role the projection reports (iOS list
            // parity: one provider can appear in the conversation, image and
            // video sections at once). A first-match `when` would pin a
            // multi-role provider to the conversation section only and the
            // reopened editor would seed the wrong purpose again.
            if ("conversation" in roles) conversation.add(row)
            if ("image" in roles) image.add(row)
            if ("video" in roles) video.add(row)
        }
        return ProviderRows(conversation, image, video)
    }

    /**
     * Decodes ONE real `config.catalog.search` completed page.
     *
     * The native domain returns ConfigPageComposer rows of the ORIGINAL
     * `ProviderCatalogEntry` Codable shape (`presetID, name, aliases, kind,
     * defaultProtocol, baseURL, domains, models, availability,
     * unsupportedReason, upstreamID, authStyle, toolNameCompatibility,
     * serviceOffers, modelMetadata`) and the G02 binder delivers that LIST as
     * the frozen OBJECT `{"rows":[...]}`. Anything else (including the old
     * authored `officialProviders/presets` document and a bare array) is a
     * decode failure — never an empty-success substitute.
     */
    fun decodeCatalogRows(value: JsonElement): List<OfficialSupplierUi>? {
        val rows = (value as? JsonObject)?.get("rows") as? JsonArray ?: return null
        return rows.mapNotNull { element ->
            (element as? JsonObject)?.let { decodeCatalogEntry(it) }
        }
    }

    /** Closed catalog payload: the native router allows exactly these keys
     *  (plus the authorized OPTIONAL continuation for paging). */
    fun catalogRequestPayload(filter: String, cursor: String? = null, picker: Boolean = false): JsonObject =
        JsonObject(buildMap {
            put("query", JsonPrimitive(""))
            put("filter", JsonPrimitive(filter))
            if (picker) put("projection", JsonPrimitive("picker"))
            if (cursor != null) put("cursor", JsonPrimitive(cursor))
        })

    /** Closed providers-list payload (original snapshot operation + the
     *  authorized OPTIONAL bounded continuation cursor). */
    fun providerListPayload(cursor: String? = null): JsonObject = JsonObject(buildMap {
        put("operation", JsonPrimitive("snapshot"))
        if (cursor != null) put("cursor", JsonPrimitive(cursor))
    })

    /**
     * Sanitizes the additive native `serviceRoles` projection member into
     * the canonical role set. Absent/malformed/empty input, and any entry
     * that is not one of the three closed wire roles, falls back to the
     * conversation-only default (older native builds and the empty-provider
     * visibility contract); a provider row therefore never disappears from
     * every list section. The canonical conversation/image/video order is
     * preserved regardless of the emitted order.
     */
    fun decodeServiceRoles(value: JsonElement?): List<String> {
        val known = linkedSetOf("conversation", "image", "video")
        val emitted = (value as? JsonArray)
            ?.mapNotNull { (it as? JsonPrimitive)?.contentOrNull }
            ?.filter { it in known }
            ?.toSet()
            ?: emptySet()
        val roles = known.filter { it in emitted }
        return roles.ifEmpty { listOf("conversation") }
    }

    /** Legacy closed models-list payload (UNCHANGED behavior): first page
     *  carries NO payload; a continuation carries ONLY the composer cursor
     *  member. The additive full-row `modelRead` opt-in grammar is owned
     *  by ModelPageReadController (the only upgraded models reader), so
     *  this helper intentionally does not grow a second wire shape. */
    fun modelsListPayload(cursor: String?): JsonObject? = cursor?.let {
        JsonObject(mapOf("cursor" to JsonPrimitive(it)))
    }

    /** Rows member of one projected page document (absent = not a page). */
    fun pageRows(value: JsonElement): List<JsonElement>? =
        ((value as? JsonObject)?.get("rows") as? JsonArray)?.toList()
        // A bare ARRAY carrier (pre-projection bytes at the facade boundary)
        // is also a complete row list for in-process readers.
            ?: (value as? JsonArray)?.toList()

    /** One projected page's continuation metadata. Absent keys read as a
     *  single complete page (never an invented continuation). */
    data class PageMeta(val nextCursor: String?, val hasMore: Boolean)

    fun pageMeta(value: JsonElement?): PageMeta? {
        val obj = value as? JsonObject ?: return null
        val next = (obj["nextCursor"] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
        val hasMore = (obj["hasMore"] as? JsonPrimitive)?.booleanOrNull ?: false
        return PageMeta(next, hasMore)
    }

    /** One catalog row -> the presentation entry (null when malformed). */
    fun catalogEntryOf(element: JsonElement): OfficialSupplierUi? =
        (element as? JsonObject)?.let { decodeCatalogEntry(it) }

    fun hasCatalogConfigurationFlag(element: JsonElement): Boolean =
        (element as? JsonObject)?.bool("isConfigured") != null

    /** presetID -> REAL ProviderKind raw, straight from one catalog page. */
    fun catalogKinds(value: JsonElement): Map<String, String> {
        val rows = (value as? JsonObject)?.get("rows") as? JsonArray ?: return emptyMap()
        val kinds = LinkedHashMap<String, String>()
        for (element in rows) {
            val obj = element as? JsonObject ?: continue
            val presetID = obj.string("presetID") ?: continue
            val kind = obj.string("kind") ?: continue
            kinds[presetID] = kind
        }
        return kinds
    }

    private fun decodeCatalogEntry(obj: JsonObject): OfficialSupplierUi? {
        val presetID = obj.string("presetID") ?: return null
        val name = obj.string("name") ?: return null
        val protocol = WireProtocolUi.entries
            .firstOrNull { it.swiftRaw == obj.string("defaultProtocol") }
            ?: WireProtocolUi.OPENAI_CHAT_COMPLETIONS
        val baseURL = obj.string("baseURL")
        val endpointHost = runCatching { java.net.URI(baseURL ?: "") }.getOrNull()?.host
        val kind = obj.string("kind") ?: "custom"
        val offerModels = LinkedHashMap<ProviderServiceRoleUi, List<String>>()
        val offered = (obj["serviceOffers"] as? JsonArray).orEmpty().mapNotNull { element ->
            val offer = element as? JsonObject ?: return@mapNotNull null
            val role = offer.string("role")?.let { raw ->
                ProviderServiceRoleUi.entries.firstOrNull { it.swiftRaw == raw }
            } ?: return@mapNotNull null
            // A distinct connection cannot reuse this editor's credentials.
            if (offer.string("baseURL")?.let { it != baseURL } == true ||
                offer.string("authStyle")?.let { it != obj.string("authStyle") } == true
            ) return@mapNotNull null
            val offerIDs = (offer["models"] as? JsonArray).orEmpty()
                .mapNotNull { (it as? JsonPrimitive)?.contentOrNull }
                .filter { it.isNotBlank() }
            if (offerIDs.isNotEmpty()) offerModels[role] = offerIDs
            role
        }
        val roles = LinkedHashSet<ProviderServiceRoleUi>()
        // Native Gemini uses x-goog-api-key. The bearer chat connection
        // has its own catalog identity, endpoint and saved account.
        if (kind == "googleGemini") {
            roles.add(ProviderServiceRoleUi.IMAGE)
            roles.addAll(offered.filterNot { it == ProviderServiceRoleUi.CONVERSATION })
        } else {
            roles.add(ProviderServiceRoleUi.CONVERSATION)
            roles.addAll(offered)
        }
        val models = (obj["models"] as? JsonArray).orEmpty()
            .mapNotNull { (it as? JsonPrimitive)?.contentOrNull }
        return OfficialSupplierUi(
            catalogEntryId = presetID,
            name = name,
            aliases = (obj["aliases"] as? JsonArray).orEmpty()
                .mapNotNull { (it as? JsonPrimitive)?.contentOrNull },
            defaultProtocol = protocol,
            kindPresetName = name,
            endpointHost = endpointHost,
            endpointAbsoluteString = baseURL,
            routeFamily = "",
            authStyle = obj.string("authStyle") ?: "",
            modelCount = models.size,
            modelKeywords = models,
            searchDomains = (obj["domains"] as? JsonArray).orEmpty()
                .mapNotNull { (it as? JsonPrimitive)?.contentOrNull },
            availability = if (obj.string("availability") == "unsupported") {
                com.floe.android.feature.providers.SupplierAvailabilityUi.UNSUPPORTED
            } else {
                com.floe.android.feature.providers.SupplierAvailabilityUi.SUPPORTED
            },
            unsupportedReason = obj.string("unsupportedReason"),
            servedRoles = roles.toList(),
            serviceOfferModels = offerModels,
            isLocalEndpoint = kind == "local",
            isConfigured = obj.bool("isConfigured") ?: false,
            suggestsToolNameCompatibility = obj.bool("toolNameCompatibility") ?: false,
        )
    }

    private fun decodeOfficialSupplier(obj: JsonObject): OfficialSupplierUi? {
        val id = obj.string("catalogEntryId") ?: obj.string("id") ?: return null
        val name = obj.string("name") ?: return null
        val protocols = (obj["supportedProtocols"] as? JsonArray)
            ?.mapNotNull { proto ->
                val raw = (proto as? JsonPrimitive)?.contentOrNull ?: return@mapNotNull null
                WireProtocolUi.entries.firstOrNull { it.swiftRaw == raw }
            }
            ?: WireProtocolUi.entries.toList()
        val defaultProtocol = WireProtocolUi.entries
            .firstOrNull { it.swiftRaw == obj.string("defaultProtocol") }
            ?: protocols.firstOrNull()
            ?: WireProtocolUi.OPENAI_CHAT_COMPLETIONS
        return OfficialSupplierUi(
            catalogEntryId = id,
            name = name,
            aliases = (obj["aliases"] as? JsonArray)
                ?.mapNotNull { (it as? JsonPrimitive)?.contentOrNull } ?: emptyList(),
            defaultProtocol = defaultProtocol,
            kindPresetName = obj.string("kindPresetName") ?: name,
            endpointHost = obj.string("endpointHost"),
            endpointAbsoluteString = obj.string("endpointAbsoluteString"),
            routeFamily = obj.string("routeFamily") ?: "",
            authStyle = obj.string("authStyle") ?: "",
            modelCount = obj.long("modelCount")?.toInt() ?: 0,
            modelKeywords = (obj["modelKeywords"] as? JsonArray)
                ?.mapNotNull { (it as? JsonPrimitive)?.contentOrNull } ?: emptyList(),
            availability = if (obj.string("availability") == "unsupported") {
                com.floe.android.feature.providers.SupplierAvailabilityUi.UNSUPPORTED
            } else {
                com.floe.android.feature.providers.SupplierAvailabilityUi.SUPPORTED
            },
            unsupportedReason = obj.string("unsupportedReason"),
            servedRoles = (obj["servedRoles"] as? JsonArray)
                ?.mapNotNull { role ->
                    val raw = (role as? JsonPrimitive)?.contentOrNull ?: return@mapNotNull null
                    ProviderServiceRoleUi.entries.firstOrNull { it.swiftRaw == raw }
                } ?: listOf(ProviderServiceRoleUi.CONVERSATION),
            isLocalEndpoint = obj.bool("isLocalEndpoint") ?: false,
            isConfigured = obj.bool("isConfigured") ?: false,
            suggestsToolNameCompatibility = obj.bool("suggestsToolNameCompatibility") ?: false,
        )
    }

    private fun decodePreset(obj: JsonObject): SupplierPresetUi? {
        val id = obj.string("presetId") ?: return null
        val protocols = (obj["supportedProtocols"] as? JsonArray)
            ?.mapNotNull { proto ->
                val raw = (proto as? JsonPrimitive)?.contentOrNull ?: return@mapNotNull null
                WireProtocolUi.entries.firstOrNull { it.swiftRaw == raw }
            }
            ?: WireProtocolUi.entries.toList()
        return SupplierPresetUi(
            presetId = id,
            displayName = obj.string("displayName") ?: id,
            defaultProtocol = WireProtocolUi.entries
                .firstOrNull { it.swiftRaw == obj.string("defaultProtocol") }
                ?: protocols.firstOrNull() ?: WireProtocolUi.OPENAI_CHAT_COMPLETIONS,
            supportedProtocols = protocols,
            defaultEndpointHost = obj.string("defaultEndpointHost"),
            defaultEndpointAbsoluteString = obj.string("defaultEndpointAbsoluteString") ?: "",
            defaultEndpointSchemeIsHttp = obj.bool("defaultEndpointSchemeIsHttp") ?: false,
            routeFamily = obj.string("routeFamily") ?: "",
            authStyle = obj.string("authStyle") ?: "",
            isCustom = obj.bool("isCustom") ?: false,
        )
    }

    fun offersForRole(row: ProviderListRowUi, role: ProviderServiceRoleUi): List<ServiceOfferUi> =
        // The saved row carries its enabled roles; separate-offer wiring is
        // holder-driven. Media roles only appear when the provider serves
        // them (wire `serviceRoles`, decoded above).
        emptyList()

    fun mediaOffers(
        catalog: SupplierCatalogUiState,
        catalogKinds: Map<String, String>,
        kind: String?,
        role: ProviderServiceRoleUi,
    ): List<OfficialMediaModelUi> {
        // Match the same persisted ProviderKind that saveProvider will keep.
        val compatible = catalog.officialProviders.filter { entry ->
            val declared = catalogKinds[entry.catalogEntryId] ?: return@filter false
            kind == null || kind == declared ||
                (kind == "volcengineArk" && entry.catalogEntryId == "volcengine-agent-plan") ||
                (kind == "alibabaStudio" && entry.catalogEntryId == "alibaba-token-plan") ||
                (kind == "custom" && entry.catalogEntryId == "alibaba")
        }
        return officialMediaModels(
            catalog.copy(officialProviders = compatible), role,
        )
    }

    fun officialMediaModels(
        catalog: SupplierCatalogUiState,
        role: ProviderServiceRoleUi,
    ): List<OfficialMediaModelUi> = if (role != ProviderServiceRoleUi.CONVERSATION) {
        catalog.officialProviders
            .filter { it.servedRoles.contains(role) &&
                it.availability == com.floe.android.feature.providers.SupplierAvailabilityUi.SUPPORTED
            }
            .flatMap { supplier ->
                supplier.serviceOfferModels[role].orEmpty().map { keyword ->
                    OfficialMediaModelUi(
                        displayName = keyword,
                        remoteModelID = keyword,
                        presetId = supplier.catalogEntryId,
                        endpoint = supplier.endpointAbsoluteString,
                        template = ModelDraftRowUi(
                            draftModelId = "official-${supplier.catalogEntryId}-$keyword",
                            savedModelId = null,
                            remoteModelID = keyword,
                            displayName = keyword,
                            enabled = true,
                            hiddenFromPrimaryPicker = role == ProviderServiceRoleUi.VIDEO,
                            capabilities = when (role) {
                                ProviderServiceRoleUi.CONVERSATION ->
                                    setOf(ModelCapabilityUi.TEXT, ModelCapabilityUi.TOOLS)
                                ProviderServiceRoleUi.IMAGE ->
                                    setOf(ModelCapabilityUi.IMAGE_GENERATION)
                                ProviderServiceRoleUi.VIDEO ->
                                    setOf(ModelCapabilityUi.VIDEO_GENERATION)
                            },
                            verifiedVision = role != ProviderServiceRoleUi.CONVERSATION,
                            // Same generic limits as every staged row: the
                            // closed native save validation requires
                            // contextTokens > 0 for ALL selected models, so
                            // the data-class 0 default refused every staged
                            // official media save as invalidEnvelope
                            // (modelLimitsInvalid) before any effect.
                            contextTokens = 128_000,
                            maxOutputTokens = 8_192,
                        ),
                    )
                }
            }
    } else {
        emptyList()
    }

    /**
     * The EXACT native `ProviderSaveCandidate` JSON (RuntimeFacadeConfigIngress
     * .ProviderSaveCandidate.allowedKeys). The previous payload used a role
     * string as `kind`, a STRING for `nonSecretHeaders`, an ARRAY for
     * `managedCapabilities`, partial model rows and a non-UUID id — every one
     * of which the closed native parser refuses. The candidate stays
     * secret-free (the credential travels only through the one-shot ingress
     * token in `secretIntent:"set"`).
     */
    /**
     * The EXACT native `ProviderSaveCandidate` JSON
     * (RuntimeFacadeConfigIngress.ProviderSaveCandidate.allowedKeys). The
     * previous payload used a role string as `kind`, a STRING for
     * `nonSecretHeaders`, an ARRAY for `managedCapabilities`, partial model
     * rows and a non-UUID id — every one of which the closed native parser
     * refuses. The candidate stays secret-free (the credential travels only
     * through the one-shot ingress token in `secretIntent:"set"`).
     *
     * [providerID]/[kind]/[createIntent] are the controller's REAL resolved
     * identity (existing row UUID or the one minted per new editor; the
     * catalog entry's ProviderKind, else the custom compatible-endpoint kind).
     */
    fun candidateJson(
        providerID: String,
        kind: String,
        createIntent: Boolean,
        draft: ProviderDraftSnapshot,
        modelUUID: (String) -> String,
    ): JsonObject {
        val selected = draft.models.filter { it.selectedForSave }
        val defaultDraftID = draft.defaultModelDraftId
            ?.takeIf { id -> selected.any { it.draftModelId == id } }
        val members = mutableMapOf<String, JsonElement>(
            "id" to JsonPrimitive(providerID),
            "kind" to JsonPrimitive(kind),
            "wireProtocol" to JsonPrimitive(draft.protocol.swiftRaw),
            "baseURL" to JsonPrimitive(draft.baseUrl),
            "displayName" to JsonPrimitive(draft.displayName),
            "isEnabled" to JsonPrimitive(draft.enabled),
            "allowsPlainHTTP" to JsonPrimitive(draft.allowsPlainHttp),
            "toolNameCompatibility" to JsonPrimitive(draft.toolNameCompatibility),
            // Local-sync is refused typed by the native contract; ordinary
            // Android saves are local-only truth.
            "syncEnabled" to JsonPrimitive(false),
            "serviceRoleIsConversation" to JsonPrimitive(
                draft.role == ProviderServiceRoleUi.CONVERSATION),
            "selectedModels" to JsonArray(
                selected.map { modelProfileJson(providerID, it, modelUUID) }),
            "managedCapabilities" to JsonPrimitive(managedCapabilityBits(selected)),
            "createIntent" to JsonPrimitive(createIntent),
        )
        draft.supplier?.let { members["presetID"] = JsonPrimitive(it.presetId) }
        // Optional durable region, carried from the SEEDED persisted row.
        // The current form exposes no region picker, so a name-only or
        // endpoint edit re-emits the exact value it opened with; an absent
        // key (new provider / older caller) lets the native draft preserve
        // the persisted column instead of choosing a default.
        draft.region?.takeIf { it.isNotEmpty() }?.let { members["region"] = JsonPrimitive(it) }
        members["nonSecretHeaders"] = nonSecretHeadersJson(draft.nonSecretHeaders)
        if (defaultDraftID != null) {
            members["defaultModelID"] = JsonPrimitive(modelUUID(defaultDraftID))
        }
        return JsonObject(members)
    }

    /** Closed persisted header OBJECT -> "Header: value" editor lines. */
    fun headerLines(headers: JsonObject?): String =
        headers.orEmpty().entries.joinToString("\n") { (name, value) ->
            val text = (value as? JsonPrimitive)?.contentOrNull ?: ""
            "$name: $text"
        }

    /**
     * The exact closed save candidate for a trusted-host DRAFT probe: the
     * SAME builder (`candidateJson`) and the SAME closed grammar a real save
     * uses, built from the live editor probe fields (endpoint, protocol,
     * permitted headers, plain-http/tool-name flags) plus the persisted
     * identity/preset/kind context. Nothing is persisted by the probe; the
     * candidate only carries the protocol/auth/model mapping native must
     * validate and dispatch.
     */
    fun draftProbeCandidate(
        providerID: String,
        kind: String,
        role: ProviderServiceRoleUi,
        displayName: String?,
        presetID: String?,
        probe: ConnectionProbeUi,
    ): JsonObject {
        val headers = probe.nonSecretHeaders.entries.joinToString("\n") {
            "${it.key}: ${it.value}"
        }
        val draft = ProviderDraftSnapshot(
            role = role,
            enabled = true,
            displayName = displayName ?: "",
            supplier = presetID?.let {
                supplierChoiceFor(
                    presetID = it,
                    displayName = it,
                    endpoint = probe.endpointAbsoluteString,
                )
            },
            protocol = probe.wireProtocol,
            baseUrl = probe.endpointAbsoluteString,
            nonSecretHeaders = headers,
            allowsPlainHttp = probe.allowsPlainHttp,
            toolNameCompatibility = probe.toolNameCompatibility,
            models = emptyList(),
            defaultModelDraftId = null,
        )
        return candidateJson(
            providerID = providerID,
            kind = kind,
            createIntent = false,
            draft = draft,
            modelUUID = { UUID.randomUUID().toString() },
        )
    }

    /**
     * The closed save-candidate form for a STAGED large profile: the
     * EXACT scalar fields of [candidateJson] (same builder output — same
     * managedCapabilities fold, same defaultModelID identity), with
     * `selectedModels` replaced by the frozen immutable staged-set
     * reference. Exactly one representation — the native parser refuses
     * both forms or neither, before any effect. Row-level codec
     * equivalence is guaranteed because the staged rows ARE the same
     * JSON objects a small profile would have inlined (the caller passes
     * the built candidate), and the reference itself is an opaque ASCII
     * identity + canonical digest produced by the trusted host seam.
     */
    fun stagedCandidateJson(candidate: JsonObject, modelSetRef: String): JsonObject =
        JsonObject(candidate.toMutableMap().apply {
            remove("selectedModels")
            put("modelSetRef", JsonPrimitive(modelSetRef))
        })

    /** "Header: value" lines -> the closed OBJECT the native parser accepts. */
    private fun nonSecretHeadersJson(raw: String): JsonObject {
        val headers = LinkedHashMap<String, JsonElement>()
        raw.lineSequence().forEach { line ->
            val trimmed = line.trim()
            if (trimmed.isEmpty()) return@forEach
            val separator = trimmed.indexOf(':')
            if (separator <= 0) return@forEach
            val name = trimmed.substring(0, separator).trim()
            val value = trimmed.substring(separator + 1).trim()
            if (name.isNotEmpty()) headers[name] = JsonPrimitive(value)
        }
        return JsonObject(headers)
    }

    /**
     * Full ORIGINAL `ModelProfile` JSON for the candidate (the native parser
     * decodes it through ConfigModelSnapshot). Capability bits, limits and
     * reasoning effort map onto their exact Swift raw values; nothing is
     * invented for a model the user did not stage.
     */
    private fun modelProfileJson(
        providerID: String,
        model: ModelDraftRowUi,
        modelUUID: (String) -> String,
    ): JsonObject {
        val saved = model.savedMetadata
        val draftBits = capabilityBits(effectiveCapabilities(model))
        val baseBits = saved?.capabilitiesRaw
        val explicit = saved?.explicitCapabilitiesRaw
        // Only bits the pinned presentation does not expose are carried
        // verbatim; every represented bit comes from the draft's real
        // selection.
        val unknownBits = ((baseBits ?: 0) or (explicit ?: 0)) and
            ProviderFormLogic.knownCapabilityBits.inv()
        val completeDraft = draftBits or unknownBits
        // `explicitCapabilities` is a COMPLETE authoritative override for run
        // admission. An unedited saved row therefore re-emits its persisted
        // fields exactly: the base `capabilities` row is kept, and only a
        // PROVEN legacy ownership mask is healed from that complete base. A
        // reviewed zero, approval-only 32, media 8 and valid text 35 are
        // authoritative and pass through unchanged. A real model-editor Save
        // writes the draft's complete selection.
        val selected = ProviderFormLogic.effectiveSelectedCapabilities(baseBits, explicit)
        val selectedKnown = selected?.let { it and ProviderFormLogic.knownCapabilityBits }
        val unmodified = saved != null && draftBits == (selectedKnown ?: draftBits)
        val repaired = ProviderFormLogic.repairedLegacyExplicitCapabilities(
            baseCapabilities = baseBits ?: draftBits,
            explicitCapabilities = explicit,
        )
        val capabilities = if (unmodified) baseBits ?: completeDraft else completeDraft
        val changed = ((baseBits ?: 0) xor draftBits) and
            ProviderFormLogic.editableCapabilityBits
        val emitted = when {
            unmodified -> repaired ?: explicit
            explicit != null || changed != 0 -> completeDraft
            else -> null
        }
        val fields = mutableMapOf<String, JsonElement>(
            "id" to JsonPrimitive(modelUUID(model.draftModelId)),
            "providerID" to JsonPrimitive(providerID),
            "remoteModelID" to JsonPrimitive(model.remoteModelID),
            "displayName" to JsonPrimitive(model.displayName.ifBlank { model.remoteModelID }),
            "limits" to JsonObject(mapOf(
                "contextTokens" to JsonPrimitive(model.contextTokens),
                "maxOutputTokens" to JsonPrimitive(model.maxOutputTokens),
            )),
            "capabilities" to JsonPrimitive(capabilities),
            "isEnabled" to JsonPrimitive(model.enabled),
            "isHiddenFromPrimaryPicker" to JsonPrimitive(model.hiddenFromPrimaryPicker),
        )
        val oldReasoning = ReasoningEffortUi.entries.firstOrNull {
            it.swiftRaw == saved?.reasoningEffortRaw
        } ?: ReasoningEffortUi.AUTOMATIC
        if (saved == null || model.reasoningEffort != oldReasoning) {
            fields["reasoningEffort"] = JsonPrimitive(model.reasoningEffort.swiftRaw)
        } else {
            saved.reasoningEffortRaw?.let { fields["reasoningEffort"] = JsonPrimitive(it) }
        }
        // Values originate from JsonElement.toString() on the real saved
        // projection. Preserve exact decimal JSON and optional-zero intent.
        saved?.pricingJSON?.let { fields["pricing"] = Json.parseToJsonElement(it) }
        saved?.useSurfacesJSON?.let { fields["useSurfaces"] = Json.parseToJsonElement(it) }
        emitted?.let { fields["explicitCapabilities"] = JsonPrimitive(it) }
        return JsonObject(fields)
    }

    private fun effectiveCapabilities(model: ModelDraftRowUi): Set<ModelCapabilityUi> =
        if (model.capabilities.isEmpty() && model.savedModelId == null && model.savedMetadata == null) {
            setOf(ModelCapabilityUi.TEXT, ModelCapabilityUi.TOOLS, ModelCapabilityUi.APPROVAL)
        } else model.capabilities

    private fun capabilityBits(capabilities: Set<ModelCapabilityUi>): Int =
        capabilities.fold(0) { bits, capability -> bits or capability.swiftBit }

    private fun managedCapabilityBits(models: List<ModelDraftRowUi>): Int =
        models.fold(0) { bits, model -> bits or capabilityBits(effectiveCapabilities(model)) }

    fun probePayload(probe: ConnectionProbeUi, token: String, discovery: Boolean = false): JsonObject {
        val members = mutableMapOf<String, JsonElement>(
            "operation" to JsonPrimitive(if (discovery) "discover" else "probe"),
            "endpoint" to JsonPrimitive(probe.endpointAbsoluteString),
            "wireProtocol" to JsonPrimitive(probe.wireProtocol.swiftRaw),
            "allowsPlainHTTP" to JsonPrimitive(probe.allowsPlainHttp),
            "toolNameCompatibility" to JsonPrimitive(probe.toolNameCompatibility),
            "nonSecretHeaders" to JsonPrimitive(
                probe.nonSecretHeaders.entries.joinToString("\n") { "${it.key}: ${it.value}" }),
        )
        if (token != "no-credential") {
            members["ingressToken"] = JsonPrimitive(token)
        }
        return JsonObject(members)
    }

    fun discoveredCount(value: JsonElement): Int =
        ((value as? JsonObject)?.get("discoveredModels") as? JsonArray)?.size ?: 0

    /** Terminal status of a settled draft-probe payload. */
    fun statusOf(payload: JsonObject): String? = payload.string("status")

    /** Redacted typed failure identifier (never a raw provider body or key). */
    fun failureOf(payload: JsonObject): String? =
        payload.string("errorCode") ?: payload.string("failureReason")?.substringBefore(':')

    /** Closed native diagnostic reason for a settled draft-probe refusal
     * (`draftValidation.<problem>` / `candidate.<field>` / …). Diagnostic
     * only: identifiers minted from closed enums, never secret material. */
    fun reasonOf(payload: JsonObject): String? =
        payload.string("reason") ?: payload.string("failureReason")?.substringAfter(':', "")

    // Raw account rows remain available. Filter before de-duplication so
    // a text-capable duplicate can still be staged.
    fun conversationSuggestions(value: JsonElement): List<ModelDraftRowUi> =
        decodeDiscoveredModels(value)
            .filter { ModelCapabilityUi.TEXT in it.capabilities }
            .distinctBy { it.remoteModelID }

    fun decodeDiscoveredModels(value: JsonElement): List<ModelDraftRowUi> {
        val array = (value as? JsonObject)?.get("discoveredModels") as? JsonArray
            ?: return emptyList()
        return array.mapNotNull { element ->
            val obj = element as? JsonObject ?: return@mapNotNull null
            val remote = (obj.string("remoteModelID") ?: obj.string("id"))
                ?.takeIf { it.isNotBlank() } ?: return@mapNotNull null
            // Native discovery returns ModelProfile: nested limits and a
            // scalar OptionSet. Retain legacy flat/array discovery replies.
            val limits = obj["limits"] as? JsonObject
            val capabilities = when (val raw = obj["capabilities"]) {
                is JsonPrimitive -> raw.longOrNull?.let { bits ->
                    ModelCapabilityUi.entries.filter { bits and it.swiftBit.toLong() != 0L }.toSet()
                }
                is JsonArray -> raw.mapNotNull { bit ->
                    ModelCapabilityUi.entries.firstOrNull { it.swiftBit == bit.intValue() }
                }.toSet()
                else -> null
            } ?: setOf(ModelCapabilityUi.TEXT, ModelCapabilityUi.TOOLS)
            ModelDraftRowUi(
                draftModelId = "discovered-$remote",
                savedModelId = null,
                remoteModelID = remote,
                displayName = obj.string("displayName") ?: remote,
                enabled = obj.bool("enabled") ?: true,
                capabilities = capabilities,
                contextTokens = (limits?.long("contextTokens") ?: obj.long("contextTokens"))
                    ?.toInt() ?: 128_000,
                maxOutputTokens = (limits?.long("maxOutputTokens") ?: obj.long("maxOutputTokens"))
                    ?.toInt() ?: 0,
                source = com.floe.android.feature.providers.ModelSourceUi.DISCOVERED,
                selectedForSave = true,
            )
        }
    }

    private fun JsonObject.string(key: String): String? =
        (this[key] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull

    private fun JsonObject.bool(key: String): Boolean? =
        (this[key] as? JsonPrimitive)?.booleanOrNull

    private fun JsonObject.long(key: String): Long? =
        (this[key] as? JsonPrimitive)?.longOrNull

    private fun JsonElement.intValue(): Int? = (this as? JsonPrimitive)?.longOrNull?.toInt()
}

/** One targeted legacy-override repair carrier. [identity] is the exact
 * persisted model UUID + native revision version, so a refused CAS is never
 * retried blindly in the same process. */
internal data class CapabilityRepairCommand(
    val identity: String,
    val request: HostCommandRequest,
)

/** Process-wide revision memory for provider rows (identity-only).
 *
 * The native `config.providers.list` projection carries Foundation's
 * UPPERCASE `uuidString` ids, while `existingProviderID` normalizes through
 * `java.util.UUID.toString()` (LOWERCASE). UUID identity is case-insensitive,
 * so the map keys canonicalize to the uppercase form: a case-sensitive miss
 * here made every existing-provider Save fall into the new-provider
 * create/clear branch (the branch is keyed on this lookup). No wire shape,
 * CAS rule or credential authority changed. */
internal object ProviderHostControllerRevisions {
    private val revisions = ConcurrentHashMap<String, HostRevision>()

    private fun key(providerID: String): String = providerID.uppercase()

    fun remember(providerID: String, revision: HostRevision) {
        revisions[key(providerID)] = revision
    }

    fun revision(providerID: String): HostRevision? = revisions[key(providerID)]

}

/** Closed save-intent decision: the branch is chosen from the provider
 * IDENTITY (is this editor editing a persisted row?) plus this editor's
 * frozen baseline revision — never from a live-cache adoption or a
 * missing-lookup fallback. An existing provider whose baseline is
 * unavailable REFUSES fail-closed; it must never degrade into the
 * create/clear branch, and only a genuinely new provider may create. */
internal enum class ProviderSaveIntentBranch {
    SET_EXISTING,
    SET_CREATE,
    KEEP_EXISTING,
    CREATE_WITHOUT_SECRET,
    REFUSE_MISSING_BASELINE,
}

internal fun providerSaveIntentBranch(
    isExistingProvider: Boolean,
    saveBaseline: HostRevision?,
    credentialDraft: String?,
): ProviderSaveIntentBranch = when {
    credentialDraft != null -> when {
        !isExistingProvider -> ProviderSaveIntentBranch.SET_CREATE
        saveBaseline != null -> ProviderSaveIntentBranch.SET_EXISTING
        else -> ProviderSaveIntentBranch.REFUSE_MISSING_BASELINE
    }
    isExistingProvider ->
        if (saveBaseline != null) ProviderSaveIntentBranch.KEEP_EXISTING
        else ProviderSaveIntentBranch.REFUSE_MISSING_BASELINE
    else -> ProviderSaveIntentBranch.CREATE_WITHOUT_SECRET
}
