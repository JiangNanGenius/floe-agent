// SPDX-License-Identifier: MPL-2.0
package com.floe.android.feature.entryflow

/**
 * C07 App-entry presentation models.
 *
 * These types carry display metadata only: file names, counts, byte sizes and
 * user-authored text previews. URIs, paths, grants, IDs and runtime handles
 * stay in the App-owned host and never cross into presentation or logs.
 */

public enum class EntrySharePhase { PREPARING, READY, WORKING, COMPLETE, FAILED }

public enum class EntryShareDestination { TASK, NOTES, REVIEW }

/**
 * Whether the EXISTING package inspection/review owner can be reached. A
 * package is never offered to the generic Task/Notes destinations; a missing
 * owner is missing wiring, not an unsupported file type.
 */
public enum class EntryReviewAvailability {
    NOT_APPLICABLE,
    AVAILABLE,
    MISSING_OWNER,
    DIRECTORY_UNAVAILABLE,
}

public enum class EntryShareError {
    EMPTY,
    STALE,
    BUSY,
    TEMP_REFUSED,
    GRANT_REVOKED,
    TOO_LARGE,
    ITEM_LIMIT,
    UNSUPPORTED,
    PACKAGE_MIXED,
    UNREADABLE,
    NOTES_UNAVAILABLE,
    STAGING_UNAVAILABLE,
    REVIEW_UNAVAILABLE,
    FOLDER_UNAVAILABLE,
    FAILED,
}

public data class EntryShareItemUi(
    val displayName: String,
    val byteCount: Long,
    val isText: Boolean,
)

public data class EntryShareUi(
    val items: List<EntryShareItemUi>,
    val textPreview: String?,
    val phase: EntrySharePhase,
    val checkedCount: Int = 0,
    val totalCount: Int = 0,
    val destination: EntryShareDestination? = null,
    val error: EntryShareError? = null,
    val savedNotes: Int = 0,
    val canOpenNotes: Boolean = false,
    /** Opaque live-intake identity; presentation forwards it back, never
     * treats it as a file/task/permission identity. */
    val intakeID: String? = null,
    /** Destination capability for exactly these admitted items. */
    val canChooseTask: Boolean = true,
    val canChooseNotes: Boolean = true,
    val reviewAvailability: EntryReviewAvailability = EntryReviewAvailability.NOT_APPLICABLE,
    /** True only after the existing review owner accepted the handoff. */
    val openReviewAvailable: Boolean = false,
) {
    val itemCount: Int get() = items.size
}

public enum class EntrySetupStep { WELCOME, MODELS, VOICE, FILES, NOTIFICATIONS, LINUX, DEVICE, DONE }

/** Observed readiness of one optional capability. READY is only derived from
 * real host/platform facts — never from a button tap or a page visit. */
public enum class EntrySetupReadiness { READY, IN_PROGRESS, NEEDS_SETUP, UNAVAILABLE, UNKNOWN }

public enum class EntryVoiceEngine { SYSTEM, CLOUD }

/** Current chat provider/model facts for the Models step and summary. */
public data class EntryModelSetupStatus(
    val readiness: EntrySetupReadiness = EntrySetupReadiness.UNKNOWN,
    val providerName: String? = null,
    val selectedModelName: String? = null,
    val usableModelCount: Int = 0,
    val totalModelCount: Int = 0,
    val configuredProviderCount: Int = 0,
    val totalProviderCount: Int = 0,
)

/** System vs cloud speech input/output facts. */
public data class EntryVoiceSetupStatus(
    val inputEngine: EntryVoiceEngine = EntryVoiceEngine.SYSTEM,
    val outputEngine: EntryVoiceEngine = EntryVoiceEngine.SYSTEM,
    val inputReadiness: EntrySetupReadiness = EntrySetupReadiness.UNKNOWN,
    val outputReadiness: EntrySetupReadiness = EntrySetupReadiness.UNKNOWN,
    val recognizerAvailable: Boolean = false,
    val microphoneGranted: Boolean = false,
    val systemTtsReady: Boolean = false,
    val cloudInputConfigured: Boolean = false,
    val cloudOutputConfigured: Boolean = false,
    val cloudInputLabel: String? = null,
    val cloudOutputLabel: String? = null,
    val settingsUnreadable: Boolean = false,
)

/** Authorized SAF folder counts. URIs stay inside the Space Files owner. */
public data class EntryFilesSetupStatus(
    val catalogLoaded: Boolean = false,
    val totalCount: Int = 0,
    val readWriteCount: Int = 0,
    val readOnlyCount: Int = 0,
    val revokedCount: Int = 0,
    val revokedNames: List<String> = emptyList(),
) {
    val readiness: EntrySetupReadiness
        get() = when {
            !catalogLoaded -> EntrySetupReadiness.UNKNOWN
            totalCount == 0 || revokedCount > 0 || readWriteCount + readOnlyCount == 0 ->
                EntrySetupReadiness.NEEDS_SETUP
            else -> EntrySetupReadiness.READY
        }
}

public enum class EntryLinuxPhase {
    UNKNOWN,
    COMPONENT_REQUIRED,
    COMPONENT_INSTALLING,
    SETUP_REQUIRED,
    INSTALL_REQUIRED,
    INSTALLING,
    INSTALLED,
    STOPPING,
    FAILED,
}

public enum class EntryLinuxStage {
    NONE,
    COMPONENT_FILE,
    COMPONENT_INSTALL,
    PREFLIGHT,
    DOWNLOAD,
    VERIFY,
    EXTRACT,
    PUBLISH,
    CONFIGURE,
}

/** Real local Linux setup counters, failure category and local free space. */
public data class EntryLinuxSetupStatus(
    val phase: EntryLinuxPhase = EntryLinuxPhase.UNKNOWN,
    val stage: EntryLinuxStage = EntryLinuxStage.NONE,
    val progressPercent: Int? = null,
    val bytes: Long = 0L,
    val total: Long = -1L,
    val bytesPerSecond: Long? = null,
    val failureCategory: String? = null,
    val freeDiskBytes: Long = 0L,
    val requiredDiskBytes: Long = 0L,
) {
    val readiness: EntrySetupReadiness
        get() = when (phase) {
            EntryLinuxPhase.INSTALLED -> EntrySetupReadiness.READY
            EntryLinuxPhase.INSTALLING,
            EntryLinuxPhase.COMPONENT_INSTALLING,
            EntryLinuxPhase.STOPPING -> EntrySetupReadiness.IN_PROGRESS
            EntryLinuxPhase.COMPONENT_REQUIRED,
            EntryLinuxPhase.SETUP_REQUIRED,
            EntryLinuxPhase.INSTALL_REQUIRED,
            EntryLinuxPhase.FAILED -> EntrySetupReadiness.NEEDS_SETUP
            EntryLinuxPhase.UNKNOWN -> EntrySetupReadiness.UNKNOWN
        }
}

/** Channel-neutral snapshot published by the Full device-access owner. No
 * phone/ADB/Root class, URI, package or task identity crosses this boundary. */
public data class EntryDeviceSetupSnapshot(
    val available: Boolean = false,
    val accessibilityEnabled: Boolean = false,
    val accessibilityConnected: Boolean = false,
    val accessibilityRestricted: Boolean = false,
    val adbEnabled: Boolean = false,
    val adbPairingSupported: Boolean = false,
    val adbPaired: Boolean = false,
    val adbServiceRunning: Boolean = false,
    val adbFailed: Boolean = false,
    val rootGrantFound: Boolean = false,
    val rootActive: Boolean = false,
    val rootFailed: Boolean = false,
) {
    public companion object {
        public val UNAVAILABLE: EntryDeviceSetupSnapshot = EntryDeviceSetupSnapshot()
    }
}

public enum class EntryDeviceTierReadiness { OFF, NEEDS_SETUP, PAIRED_NOT_RUNNING, READY, RESTRICTED, FAILED, UNAVAILABLE }

public data class EntryDeviceSetupStatus(
    val wired: Boolean = false,
    val snapshot: EntryDeviceSetupSnapshot = EntryDeviceSetupSnapshot.UNAVAILABLE,
) {
    public val accessibility: EntryDeviceTierReadiness
        get() = when {
            !wired || !snapshot.available -> EntryDeviceTierReadiness.UNAVAILABLE
            snapshot.accessibilityEnabled && snapshot.accessibilityConnected -> EntryDeviceTierReadiness.READY
            snapshot.accessibilityEnabled || snapshot.accessibilityRestricted -> EntryDeviceTierReadiness.RESTRICTED
            else -> EntryDeviceTierReadiness.OFF
        }

    public val adb: EntryDeviceTierReadiness
        get() = when {
            !wired || !snapshot.available -> EntryDeviceTierReadiness.UNAVAILABLE
            !snapshot.adbEnabled -> EntryDeviceTierReadiness.OFF
            snapshot.adbServiceRunning -> EntryDeviceTierReadiness.READY
            snapshot.adbFailed -> EntryDeviceTierReadiness.FAILED
            snapshot.adbPaired -> EntryDeviceTierReadiness.PAIRED_NOT_RUNNING
            !snapshot.adbPairingSupported -> EntryDeviceTierReadiness.NEEDS_SETUP
            else -> EntryDeviceTierReadiness.NEEDS_SETUP
        }

    public val root: EntryDeviceTierReadiness
        get() = when {
            !wired || !snapshot.available -> EntryDeviceTierReadiness.UNAVAILABLE
            snapshot.rootActive -> EntryDeviceTierReadiness.READY
            snapshot.rootFailed -> EntryDeviceTierReadiness.FAILED
            snapshot.rootGrantFound -> EntryDeviceTierReadiness.NEEDS_SETUP
            else -> EntryDeviceTierReadiness.OFF
        }

    /** True when at least one real control path (accessibility or ADB service)
     * is live; Root alone is reported separately. */
    public val anyControlReady: Boolean
        get() = accessibility == EntryDeviceTierReadiness.READY || adb == EntryDeviceTierReadiness.READY
}

/** Real notification access as last read by the App host. UNKNOWN is an
 * honest "couldn't read it", never a guessed default. */
public enum class EntryNotificationStatus { UNKNOWN, ENABLED, DISABLED }

/** What the notifications step action does on THIS device: ask the Android
 * 13+ runtime permission, or open the real system notification settings
 * (the only control before Android 13 and the fallback after a refusal). */
public enum class EntryNotificationAction { OPEN_SETTINGS, REQUEST_PERMISSION }

public data class EntrySetupUi(
    val step: EntrySetupStep,
    val index: Int,
    val total: Int,
    val visible: Boolean,
    /** Live platform notification state; refreshed when the guide is shown
     * and when the person returns from system settings or a permission dialog. */
    val notificationStatus: EntryNotificationStatus = EntryNotificationStatus.UNKNOWN,
    val models: EntryModelSetupStatus = EntryModelSetupStatus(),
    val voice: EntryVoiceSetupStatus = EntryVoiceSetupStatus(),
    val files: EntryFilesSetupStatus = EntryFilesSetupStatus(),
    val linux: EntryLinuxSetupStatus = EntryLinuxSetupStatus(),
    val device: EntryDeviceSetupStatus = EntryDeviceSetupStatus(),
    /** True on distributions whose walk includes the Full device step, even
     * while its host is still starting (the row then reads unavailable). */
    val deviceStepVisible: Boolean = device.wired,
) {
    val canGoBack: Boolean get() = index > 0
    val isLast: Boolean get() = step == EntrySetupStep.DONE
}

public enum class EntryFeedbackPhase { IDLE, PREPARING, WRITING, COMPLETE, FAILED, CANCELLED }

public enum class EntryFeedbackError { EMPTY_PROBLEM, TOO_LONG, WRITE_FAILED, UNAVAILABLE, CANCELLED }

public data class EntryExportReceiptUi(
    val byteCount: Long,
    val sha256Prefix: String,
)

public data class EntryFeedbackUi(
    val problem: String = "",
    val includeDiagnostics: Boolean = true,
    val phase: EntryFeedbackPhase = EntryFeedbackPhase.IDLE,
    val receipt: EntryExportReceiptUi? = null,
    val error: EntryFeedbackError? = null,
) {
    val busy: Boolean
        get() = phase == EntryFeedbackPhase.PREPARING || phase == EntryFeedbackPhase.WRITING
}

public enum class EntryNoticeKind {
    INVALID_LINK,
    TASK_UNAVAILABLE,
    SCHEDULE_UNAVAILABLE,
    SHARE_UNAVAILABLE,
    BUSY,
    ALREADY_HANDLED,
    DISCARDED,
    OPEN_FAILED,
    TEMP_REFUSED,
    TOO_LARGE,
    ITEM_LIMIT,
    UNSUPPORTED,
    CONTENT_MISMATCH,
    PACKAGE_MIXED,
    GRANT_REVOKED,
    UNREADABLE,
    NOTES_UNAVAILABLE,
    STAGING_UNAVAILABLE,
    UNAVAILABLE,
}
