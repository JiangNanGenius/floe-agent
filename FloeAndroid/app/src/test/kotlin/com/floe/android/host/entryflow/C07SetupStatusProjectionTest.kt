// SPDX-License-Identifier: MPL-2.0
//
// A01 setup-status projection regressions: real provider/model selection,
// system vs cloud voice readiness, valid/read-only/revoked SAF folders,
// Linux progress/speed/failure/disk facts, and the Full-only device bridge.
//
// Pure JVM: no Android runtime, Binder, store, network or credential is read.
package com.floe.android.host.entryflow

import com.floe.android.feature.entryflow.EntryDeviceSetupSnapshot
import com.floe.android.feature.entryflow.EntryDeviceTierReadiness
import com.floe.android.feature.entryflow.EntryLinuxPhase
import com.floe.android.feature.entryflow.EntryLinuxStage
import com.floe.android.feature.entryflow.EntrySetupReadiness
import com.floe.android.feature.entryflow.EntrySetupStep
import com.floe.android.feature.entryflow.EntryVoiceEngine
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class C07SetupStatusProjectionTest {
    private val providers = listOf(
        C07ProviderFact("p1", "OpenAI", enabled = true, credentialConfigured = true),
        C07ProviderFact("p2", "Local", enabled = false, credentialConfigured = true),
        C07ProviderFact("p3", "Anthropic", enabled = true, credentialConfigured = false),
    )
    private val models = listOf(
        C07ModelFact("m1", "gpt-4o", "p1", "OpenAI", usable = true),
        C07ModelFact("m2", "llama3", "p2", "Local", usable = false),
        C07ModelFact("m3", "claude", "p3", "Anthropic", usable = false),
    )

    @Test
    fun modelsReportSelectedProviderAndUsableCounts() {
        val ready = C07SetupStatusProjection.models(
            hostAttached = true,
            projectionLoaded = true,
            providers = providers,
            models = models,
            selectedModelId = "M1",
        )
        assertEquals(EntrySetupReadiness.READY, ready.readiness)
        assertEquals("OpenAI", ready.providerName)
        assertEquals("gpt-4o", ready.selectedModelName)
        assertEquals(1, ready.usableModelCount)
        assertEquals(3, ready.totalModelCount)
        assertEquals(1, ready.configuredProviderCount)
        assertEquals(3, ready.totalProviderCount)

        // An explicit pick that lost its credential falls back to the real
        // first usable row, exactly like the New Task composer.
        val fallback = C07SetupStatusProjection.models(true, true, providers, models, "m2")
        assertEquals("gpt-4o", fallback.selectedModelName)
        assertEquals(EntrySetupReadiness.READY, fallback.readiness)
    }

    @Test
    fun modelsNeverTurnUnloadedOrMissingConfigurationIntoReady() {
        assertEquals(
            EntrySetupReadiness.UNAVAILABLE,
            C07SetupStatusProjection.models(false, false, emptyList(), emptyList(), null).readiness,
        )
        assertEquals(
            EntrySetupReadiness.UNKNOWN,
            C07SetupStatusProjection.models(true, false, emptyList(), emptyList(), null).readiness,
        )
        val empty = C07SetupStatusProjection.models(true, true, providers, listOf(models[2]), null)
        assertEquals(EntrySetupReadiness.NEEDS_SETUP, empty.readiness)
        assertEquals(0, empty.usableModelCount)
        assertNull(empty.selectedModelName)
    }

    @Test
    fun systemVoiceSeparatesRecognizerMicrophoneAndTtsFacts() {
        val base = C07VoiceFacts(
            inputCloud = false,
            outputCloud = false,
            recognizerAvailable = true,
            microphoneGranted = true,
            ttsReady = true,
            cloudReady = false,
            cloudInputConfigured = false,
            cloudInputCredentialReady = false,
            cloudOutputConfigured = false,
            cloudOutputCredentialReady = false,
        )
        val ready = C07SetupStatusProjection.voice(true, base)
        assertEquals(EntryVoiceEngine.SYSTEM, ready.inputEngine)
        assertEquals(EntrySetupReadiness.READY, ready.inputReadiness)
        assertEquals(EntrySetupReadiness.READY, ready.outputReadiness)

        val noMic = C07SetupStatusProjection.voice(true, base.copy(microphoneGranted = false))
        assertEquals(EntrySetupReadiness.NEEDS_SETUP, noMic.inputReadiness)
        assertEquals(EntrySetupReadiness.READY, noMic.outputReadiness)

        val noRecognizer = C07SetupStatusProjection.voice(true, base.copy(recognizerAvailable = false))
        assertEquals(EntrySetupReadiness.NEEDS_SETUP, noRecognizer.inputReadiness)

        val noTts = C07SetupStatusProjection.voice(true, base.copy(ttsReady = false))
        assertEquals(EntrySetupReadiness.READY, noTts.inputReadiness)
        assertEquals(EntrySetupReadiness.NEEDS_SETUP, noTts.outputReadiness)

        assertEquals(
            EntrySetupReadiness.UNAVAILABLE,
            C07SetupStatusProjection.voice(false, null).inputReadiness,
        )
        assertEquals(
            EntrySetupReadiness.UNKNOWN,
            C07SetupStatusProjection.voice(true, null).outputReadiness,
        )
    }

    @Test
    fun cloudVoiceRequiresSelectionCredentialAndRuntime() {
        val cloud = C07VoiceFacts(
            inputCloud = true,
            outputCloud = true,
            recognizerAvailable = true,
            microphoneGranted = true,
            ttsReady = false,
            cloudReady = true,
            cloudInputConfigured = true,
            cloudInputCredentialReady = true,
            cloudOutputConfigured = true,
            cloudOutputCredentialReady = true,
            cloudInputProvider = "OpenAI",
            cloudInputModel = "whisper-1",
            cloudOutputProvider = "OpenAI",
            cloudOutputModel = "tts-1",
        )
        val ready = C07SetupStatusProjection.voice(true, cloud)
        assertEquals(EntrySetupReadiness.READY, ready.inputReadiness)
        assertEquals(EntrySetupReadiness.READY, ready.outputReadiness)
        assertEquals("OpenAI · whisper-1", ready.cloudInputLabel)
        assertEquals("OpenAI · tts-1", ready.cloudOutputLabel)

        val missingKey = C07SetupStatusProjection.voice(
            true,
            cloud.copy(cloudOutputCredentialReady = false),
        )
        assertEquals(EntrySetupReadiness.READY, missingKey.inputReadiness)
        assertEquals(EntrySetupReadiness.NEEDS_SETUP, missingKey.outputReadiness)

        val runtimeDown = C07SetupStatusProjection.voice(true, cloud.copy(cloudReady = false))
        assertEquals(EntrySetupReadiness.NEEDS_SETUP, runtimeDown.inputReadiness)
        assertEquals(EntrySetupReadiness.NEEDS_SETUP, runtimeDown.outputReadiness)

        val micRevoked = C07SetupStatusProjection.voice(true, cloud.copy(microphoneGranted = false))
        assertEquals(EntrySetupReadiness.NEEDS_SETUP, micRevoked.inputReadiness)
        assertEquals(EntrySetupReadiness.READY, micRevoked.outputReadiness)
    }

    @Test
    fun safFoldersSeparateReadWriteReadOnlyAndRevoked() {
        assertEquals(EntrySetupReadiness.UNKNOWN, C07SetupStatusProjection.files(false, emptyList()).readiness)
        assertEquals(EntrySetupReadiness.NEEDS_SETUP, C07SetupStatusProjection.files(true, emptyList()).readiness)

        val healthy = C07SetupStatusProjection.files(
            true,
            listOf(C07FolderFact("Docs", true, true), C07FolderFact("Ref", true, false)),
        )
        assertEquals(EntrySetupReadiness.READY, healthy.readiness)
        assertEquals(1, healthy.readWriteCount)
        assertEquals(1, healthy.readOnlyCount)
        assertEquals(0, healthy.revokedCount)

        val revoked = C07SetupStatusProjection.files(
            true,
            listOf(
                C07FolderFact("Docs", true, true),
                C07FolderFact("Old", false, false),
                C07FolderFact("Gone", false, false),
                C07FolderFact("Archive", false, false),
                C07FolderFact("Extra", false, false),
            ),
        )
        assertEquals(EntrySetupReadiness.NEEDS_SETUP, revoked.readiness)
        assertEquals(1, revoked.readWriteCount)
        assertEquals(4, revoked.revokedCount)
        assertEquals(listOf("Old", "Gone", "Archive"), revoked.revokedNames)
    }

    @Test
    fun linuxReportsRealTransferSpeedProgressFailureAndDisk() {
        val installing = C07SetupStatusProjection.linux(
            phase = EntryLinuxPhase.INSTALLING,
            stage = EntryLinuxStage.DOWNLOAD,
            bytes = 20_000_000L,
            total = 42_894_344L,
            percent = 46,
            bytesPerSecond = 2_500_000L,
            failureCategory = null,
            freeDiskBytes = 3_000_000_000L,
            requiredDiskBytes = 96L * 1024 * 1024,
        )
        assertEquals(EntrySetupReadiness.IN_PROGRESS, installing.readiness)
        assertEquals(46, installing.progressPercent)
        assertEquals(2_500_000L, installing.bytesPerSecond)
        assertEquals(42_894_344L, installing.total)

        val verifying = C07SetupStatusProjection.linux(
            phase = EntryLinuxPhase.INSTALLING,
            stage = EntryLinuxStage.VERIFY,
            bytes = 42_894_344L,
            total = 42_894_344L,
            percent = 100,
            bytesPerSecond = 2_500_000L,
            failureCategory = null,
            freeDiskBytes = 3_000_000_000L,
            requiredDiskBytes = 96L * 1024 * 1024,
        )
        assertNull(verifying.progressPercent)
        assertNull(verifying.bytesPerSecond)

        val failed = C07SetupStatusProjection.linux(
            phase = EntryLinuxPhase.FAILED,
            stage = EntryLinuxStage.DOWNLOAD,
            bytes = 10L,
            total = -1L,
            percent = 0,
            bytesPerSecond = 999L,
            failureCategory = "storage",
            freeDiskBytes = 10L,
            requiredDiskBytes = 96L * 1024 * 1024,
        )
        assertEquals(EntrySetupReadiness.NEEDS_SETUP, failed.readiness)
        assertEquals("storage", failed.failureCategory)
        assertNull(failed.bytesPerSecond)
        assertEquals(-1L, failed.total)

        val untrustedCategory = C07SetupStatusProjection.linux(
            phase = EntryLinuxPhase.FAILED,
            stage = EntryLinuxStage.NONE,
            bytes = 0L,
            total = -1L,
            percent = null,
            bytesPerSecond = null,
            failureCategory = "path:/sdcard/secret",
            freeDiskBytes = 0L,
            requiredDiskBytes = 0L,
        )
        assertNull(untrustedCategory.failureCategory)
        assertEquals(EntrySetupReadiness.READY, C07SetupStatusProjection.linux(
            EntryLinuxPhase.INSTALLED, EntryLinuxStage.NONE, 0L, -1L, null, null, null, 1_000L, 0L,
        ).readiness)
        assertEquals(EntrySetupReadiness.UNKNOWN, C07SetupStatusProjection.linux(
            EntryLinuxPhase.UNKNOWN, EntryLinuxStage.NONE, 0L, -1L, null, null, null, 1_000L, 0L,
        ).readiness)
    }

    @Test
    fun fullDeviceBridgeDistinguishesAccessibilityAdbAndRoot() {
        val unwired = C07SetupStatusProjection.device(false, EntryDeviceSetupSnapshot.UNAVAILABLE)
        assertEquals(EntryDeviceTierReadiness.UNAVAILABLE, unwired.accessibility)
        assertEquals(EntryDeviceTierReadiness.UNAVAILABLE, unwired.adb)
        assertEquals(EntryDeviceTierReadiness.UNAVAILABLE, unwired.root)
        assertFalse(unwired.anyControlReady)

        val attachedNotReady = C07SetupStatusProjection.device(true, EntryDeviceSetupSnapshot.UNAVAILABLE)
        assertFalse(attachedNotReady.wired)
        assertEquals(EntryDeviceTierReadiness.UNAVAILABLE, attachedNotReady.adb)

        val pairedOnly = C07SetupStatusProjection.device(
            true,
            EntryDeviceSetupSnapshot(
                available = true,
                adbEnabled = true,
                adbPairingSupported = true,
                adbPaired = true,
                adbServiceRunning = false,
                rootGrantFound = true,
                rootActive = false,
            ),
        )
        assertEquals(EntryDeviceTierReadiness.PAIRED_NOT_RUNNING, pairedOnly.adb)
        assertEquals(EntryDeviceTierReadiness.NEEDS_SETUP, pairedOnly.root)
        assertFalse(pairedOnly.anyControlReady)

        val accessibilityLive = C07SetupStatusProjection.device(
            true,
            EntryDeviceSetupSnapshot(
                available = true,
                accessibilityEnabled = true,
                accessibilityConnected = true,
            ),
        )
        assertEquals(EntryDeviceTierReadiness.READY, accessibilityLive.accessibility)
        assertTrue(accessibilityLive.anyControlReady)

        val accessibilityDisconnected = C07SetupStatusProjection.device(
            true,
            EntryDeviceSetupSnapshot(
                available = true,
                accessibilityEnabled = true,
                accessibilityConnected = false,
                accessibilityRestricted = true,
            ),
        )
        assertEquals(EntryDeviceTierReadiness.RESTRICTED, accessibilityDisconnected.accessibility)

        val adbLiveRootActive = C07SetupStatusProjection.device(
            true,
            EntryDeviceSetupSnapshot(
                available = true,
                adbEnabled = true,
                adbPaired = true,
                adbServiceRunning = true,
                rootGrantFound = true,
                rootActive = true,
            ),
        )
        assertEquals(EntryDeviceTierReadiness.READY, adbLiveRootActive.adb)
        assertEquals(EntryDeviceTierReadiness.READY, adbLiveRootActive.root)
        assertTrue(adbLiveRootActive.anyControlReady)
    }

    @Test
    fun jumpToAndSummaryRoutingRespectChannelVisibility() {
        val now = 9_000L
        val full = C07SetupMachine.visibleSteps(deviceAvailable = true)
        val play = C07SetupMachine.visibleSteps(deviceAvailable = false)
        val onDone = C07SetupState(step = C07SetupStep.DONE, seen = true)

        val jumped = C07SetupMachine.jumpTo(onDone, C07SetupStep.MODELS, full, now)
        assertEquals(C07SetupStep.MODELS, jumped.step)
        assertTrue(jumped.seen)
        assertFalse(jumped.finished)
        assertFalse(jumped.skipped)

        // Play never jumps onto the hidden Full-only device step.
        assertEquals(
            onDone,
            C07SetupMachine.jumpTo(onDone, C07SetupStep.DEVICE, play, now),
        )
        assertEquals(
            listOf(
                C07SetupStep.MODELS,
                C07SetupStep.VOICE,
                C07SetupStep.FILES,
                C07SetupStep.NOTIFICATIONS,
                C07SetupStep.LINUX,
            ),
            C07SetupActionRouting.summarySteps(play),
        )
        assertEquals(C07SetupDestination.DEVICE_CONTROL, C07SetupActionRouting.destinationFor(C07SetupStep.DEVICE))
        assertEquals(C07SetupDestination.NONE, C07SetupActionRouting.destinationFor(C07SetupStep.DONE))
        assertEquals(C07SetupDestination.VOICE_OUTPUT, C07SetupActionRouting.secondaryDestinationFor(C07SetupStep.VOICE))

        val firstTask = C07EntryNavigation.OpenNewTask(intakeID = null, fromSetup = true)
        assertNull(firstTask.intakeID)
        assertTrue(firstTask.fromSetup)
        assertFalse(C07EntryNavigation.OpenNewTask(null).fromSetup)
        assertEquals(EntrySetupStep.DONE, EntrySetupStep.valueOf("DONE"))
    }
}
