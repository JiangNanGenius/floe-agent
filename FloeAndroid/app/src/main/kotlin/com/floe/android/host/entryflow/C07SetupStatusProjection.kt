// SPDX-License-Identifier: MPL-2.0
//
// A01 pure setup-status projection. Android framework types, RuntimeHost,
// ContentResolver and Binder stay in C07EntryFlowHost; this file only maps
// already-observed facts onto bounded, secret-free presentation statuses.
package com.floe.android.host.entryflow

import com.floe.android.feature.entryflow.EntryDeviceSetupSnapshot
import com.floe.android.feature.entryflow.EntryDeviceSetupStatus
import com.floe.android.feature.entryflow.EntryFilesSetupStatus
import com.floe.android.feature.entryflow.EntryLinuxPhase
import com.floe.android.feature.entryflow.EntryLinuxSetupStatus
import com.floe.android.feature.entryflow.EntryLinuxStage
import com.floe.android.feature.entryflow.EntryModelSetupStatus
import com.floe.android.feature.entryflow.EntrySetupReadiness
import com.floe.android.feature.entryflow.EntryVoiceEngine
import com.floe.android.feature.entryflow.EntryVoiceSetupStatus

internal data class C07ProviderFact(
    val id: String,
    val name: String,
    val enabled: Boolean,
    val credentialConfigured: Boolean,
)

internal data class C07ModelFact(
    val id: String,
    val name: String,
    val providerId: String,
    val providerName: String,
    val usable: Boolean,
)

internal data class C07VoiceFacts(
    val inputCloud: Boolean,
    val outputCloud: Boolean,
    val recognizerAvailable: Boolean,
    val microphoneGranted: Boolean,
    val ttsReady: Boolean,
    val cloudReady: Boolean,
    val cloudInputConfigured: Boolean,
    val cloudInputCredentialReady: Boolean,
    val cloudOutputConfigured: Boolean,
    val cloudOutputCredentialReady: Boolean,
    val cloudInputProvider: String? = null,
    val cloudInputModel: String? = null,
    val cloudOutputProvider: String? = null,
    val cloudOutputModel: String? = null,
    val settingsUnreadable: Boolean = false,
)

internal data class C07FolderFact(
    val name: String,
    val read: Boolean,
    val write: Boolean,
)

internal object C07SetupStatusProjection {
    private const val MAX_REVOKED_NAMES = 3
    private const val MAX_LABEL_CHARS = 80

    fun models(
        hostAttached: Boolean,
        projectionLoaded: Boolean,
        providers: List<C07ProviderFact>,
        models: List<C07ModelFact>,
        selectedModelId: String?,
    ): EntryModelSetupStatus {
        val configured = providers.count { it.enabled && it.credentialConfigured }
        val usable = models.filter { it.usable }
        // Mirrors HomeLaunchpadHost.applyProjection: the user's explicit pick
        // when still usable, otherwise the first usable row (the saved default
        // agent model, which ConversationHostController sorts first).
        val selected = usable.firstOrNull { it.id.equals(selectedModelId, ignoreCase = true) }
            ?: usable.firstOrNull()
        val readiness = when {
            !hostAttached -> EntrySetupReadiness.UNAVAILABLE
            selected != null -> EntrySetupReadiness.READY
            projectionLoaded -> EntrySetupReadiness.NEEDS_SETUP
            else -> EntrySetupReadiness.UNKNOWN
        }
        return EntryModelSetupStatus(
            readiness = readiness,
            providerName = selected?.providerName?.cleanLabel(),
            selectedModelName = selected?.name?.cleanLabel(),
            usableModelCount = usable.size,
            totalModelCount = models.size,
            configuredProviderCount = configured,
            totalProviderCount = providers.size,
        )
    }

    fun voice(hostAttached: Boolean, facts: C07VoiceFacts?): EntryVoiceSetupStatus {
        if (!hostAttached || facts == null) {
            return EntryVoiceSetupStatus(
                inputReadiness = if (hostAttached) EntrySetupReadiness.UNKNOWN else EntrySetupReadiness.UNAVAILABLE,
                outputReadiness = if (hostAttached) EntrySetupReadiness.UNKNOWN else EntrySetupReadiness.UNAVAILABLE,
            )
        }
        val inputReadiness = when {
            !facts.inputCloud -> when {
                !facts.recognizerAvailable -> EntrySetupReadiness.NEEDS_SETUP
                !facts.microphoneGranted -> EntrySetupReadiness.NEEDS_SETUP
                else -> EntrySetupReadiness.READY
            }
            facts.cloudReady && facts.cloudInputConfigured &&
                facts.cloudInputCredentialReady && facts.microphoneGranted -> EntrySetupReadiness.READY
            else -> EntrySetupReadiness.NEEDS_SETUP
        }
        val outputReadiness = when {
            !facts.outputCloud ->
                if (facts.ttsReady) EntrySetupReadiness.READY else EntrySetupReadiness.NEEDS_SETUP
            facts.cloudReady && facts.cloudOutputConfigured && facts.cloudOutputCredentialReady ->
                EntrySetupReadiness.READY
            else -> EntrySetupReadiness.NEEDS_SETUP
        }
        return EntryVoiceSetupStatus(
            inputEngine = if (facts.inputCloud) EntryVoiceEngine.CLOUD else EntryVoiceEngine.SYSTEM,
            outputEngine = if (facts.outputCloud) EntryVoiceEngine.CLOUD else EntryVoiceEngine.SYSTEM,
            inputReadiness = inputReadiness,
            outputReadiness = outputReadiness,
            recognizerAvailable = facts.recognizerAvailable,
            microphoneGranted = facts.microphoneGranted,
            systemTtsReady = facts.ttsReady,
            cloudInputConfigured = facts.cloudInputConfigured,
            cloudOutputConfigured = facts.cloudOutputConfigured,
            cloudInputLabel = cloudLabel(facts.cloudInputProvider, facts.cloudInputModel),
            cloudOutputLabel = cloudLabel(facts.cloudOutputProvider, facts.cloudOutputModel),
            settingsUnreadable = facts.settingsUnreadable,
        )
    }

    fun files(catalogLoaded: Boolean, roots: List<C07FolderFact>): EntryFilesSetupStatus {
        val readWrite = roots.count { it.read && it.write }
        val readOnly = roots.count { it.read && !it.write }
        val revoked = roots.filter { !it.read }
        return EntryFilesSetupStatus(
            catalogLoaded = catalogLoaded,
            totalCount = roots.size,
            readWriteCount = readWrite,
            readOnlyCount = readOnly,
            revokedCount = revoked.size,
            revokedNames = revoked.mapNotNull { it.name.cleanLabel()?.take(48) }.take(MAX_REVOKED_NAMES),
        )
    }

    fun linux(
        phase: EntryLinuxPhase,
        stage: EntryLinuxStage,
        bytes: Long,
        total: Long,
        percent: Int?,
        bytesPerSecond: Long?,
        failureCategory: String?,
        freeDiskBytes: Long,
        requiredDiskBytes: Long,
    ): EntryLinuxSetupStatus {
        val transferring = stage == EntryLinuxStage.DOWNLOAD || stage == EntryLinuxStage.COMPONENT_FILE
        val installing = phase == EntryLinuxPhase.INSTALLING || phase == EntryLinuxPhase.COMPONENT_INSTALLING
        return EntryLinuxSetupStatus(
            phase = phase,
            stage = stage,
            progressPercent = if (transferring) percent?.coerceIn(0, 100) else null,
            bytes = bytes.coerceAtLeast(0L),
            total = total.takeIf { it > 0L } ?: -1L,
            bytesPerSecond = if (transferring && installing) {
                bytesPerSecond?.takeIf { it >= 0L }
            } else {
                null
            },
            failureCategory = failureCategory?.takeIf { it.matches(CATEGORY_TOKEN) },
            freeDiskBytes = freeDiskBytes.coerceAtLeast(0L),
            requiredDiskBytes = requiredDiskBytes.coerceAtLeast(0L),
        )
    }

    fun device(wired: Boolean, snapshot: EntryDeviceSetupSnapshot): EntryDeviceSetupStatus =
        EntryDeviceSetupStatus(
            wired = wired && snapshot.available,
            snapshot = if (wired) snapshot else EntryDeviceSetupSnapshot.UNAVAILABLE,
        )

    private val CATEGORY_TOKEN = Regex("[a-z]{1,32}")

    private fun String.cleanLabel(): String? =
        filter { it.code >= 0x20 && it.code != 0x7F }
            .trim()
            .take(MAX_LABEL_CHARS)
            .takeIf { it.isNotEmpty() }

    private fun cloudLabel(provider: String?, model: String?): String? {
        val p = provider?.cleanLabel()
        val m = model?.cleanLabel()
        return when {
            p != null && m != null -> "$p · $m"
            p != null -> p
            else -> m
        }
    }
}
