// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.delivery

import android.content.Context
import com.floe.android.host.PlatformLaunchOwnership
import com.floe.android.host.SharedUriGrantAuthority
import com.floe.android.safgateway.AndroidSafBackend
import com.floe.android.safgateway.SafGatewayService
import java.io.File
import java.nio.file.Files
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob

/**
 * Optional host seam owned by Main (Agent Linux commands & project import are
 * outside P04's scope). Bound in the runtime/shell layer when Main provides a
 * target task/workspace chooser backed by an admitted `G04WorkspaceBridgeClient`:
 *
 *  - The host owns target task/workspace selection and live admission
 *    (`G04WorkspaceBridgeClient.beginAttachment(..., createIfMissing = false)`).
 *    P04 never guesses or fabricates a `taskId` / `workspaceId`.
 *  - [relativePath] is a safe single path inside the restored snapshot tree.
 *  - [verifiedFile] is an app-private verified copy already hash-checked by
 *    [StudioDeliveryStore]. The importer re-checks bytes/SHA-256 before
 *    committing via `createFile` or `beginEditUpload`/`appendEditUpload`/
 *    `commitEditUpload`, and returns `true` only on a real committed receipt.
 *
 * Until Main binds this seam, the UI hides the workspace-import action instead
 * of rendering an unwired button.
 */
internal fun interface StudioDeliveryWorkspaceImporter {
    suspend fun importRestoredFile(
        copy: StudioDeliveryRestoredCopy,
        relativePath: String,
        verifiedFile: File,
        expectedBytes: Long,
        expectedSha256: String,
    ): Boolean
}

/**
 * App wiring for Space → Engineering Deliveries.
 *
 * Sharing reuses the existing `${applicationId}.externaledits` FileProvider
 * (`<files-path name="versions" path="ExternalEdits/versions/" />`): a verified
 * read-only copy is staged under `ExternalEdits/versions/studio-delivery/`,
 * granted per-URI by the composition's share/view Intent, and expired staging
 * copies are pruned after 24h. No manifest or xml resource change is needed.
 */
internal object StudioDeliveryHost {
    private val lock = Any()

    @Volatile
    private var instance: StudioDeliveryController? = null

    @Volatile
    var workspaceImporter: StudioDeliveryWorkspaceImporter? = null

    fun controller(context: Context): StudioDeliveryController {
        instance?.let { return it }
        return synchronized(lock) {
            instance ?: build(context.applicationContext).also { instance = it }
        }
    }

    /** Verified read-only copy served through the existing `.externaledits` FileProvider. */
    fun stageForSharing(context: Context, verifiedFile: File, displayName: String): File {
        val app = context.applicationContext
        val safeName = displayName.substringAfterLast('/').takeIf {
            StudioDeliveryNames.isValidDisplayName(it) && !it.contains(':')
        } ?: "delivery-file.bin"
        val base = File(app.filesDir, "ExternalEdits/versions/studio-delivery")
        pruneExpiredShareCopies(base)
        val folder = File(base, UUID.randomUUID().toString())
        if (!folder.mkdirs() && !folder.isDirectory) {
            throw StudioDeliveryException(StudioDeliveryProblem.STORAGE_UNAVAILABLE, "share staging")
        }
        val target = File(folder, safeName)
        try {
            verifiedFile.inputStream().buffered(64 * 1024).use { input ->
                java.io.FileOutputStream(target).use { output ->
                    input.copyTo(output, 64 * 1024)
                    output.fd.sync()
                }
            }
            if (target.length() != verifiedFile.length()) {
                throw StudioDeliveryException(StudioDeliveryProblem.SOURCE_CHANGED, safeName)
            }
            return target
        } catch (e: Throwable) {
            folder.deleteRecursively()
            throw e
        }
    }

    fun revokeShareStaging(context: Context, staged: File) {
        val root = File(context.applicationContext.filesDir, "ExternalEdits/versions/studio-delivery").canonicalFile
        val candidate = runCatching { staged.canonicalFile }.getOrNull() ?: return
        if (candidate.path.startsWith(root.path + File.separator)) {
            candidate.delete()
            candidate.parentFile?.takeIf { it != root }?.delete()
        }
    }

    private fun build(appContext: Context): StudioDeliveryController {
        val backend = AndroidSafBackend(appContext)
        val service = SafGatewayService(
            backend = backend,
            releaseBroker = SharedUriGrantAuthority.broker,
        )
        return StudioDeliveryController(
            service = service,
            backend = backend,
            store = StudioDeliveryStore(File(appContext.filesDir, "studio-deliveries")),
            scope = CoroutineScope(SupervisorJob() + Dispatchers.IO),
            ioDispatcher = Dispatchers.IO,
            stagingRoot = File(appContext.cacheDir, "studio-delivery-staging"),
            launchNamespace = PlatformLaunchOwnership.mintNamespace(),
        )
    }

    private fun pruneExpiredShareCopies(base: File) {
        val cutoff = System.currentTimeMillis() - SHARE_STAGING_TTL_MILLIS
        base.listFiles { f -> f.isDirectory }?.forEach { dir ->
            if (dir.lastModified() < cutoff) dir.deleteRecursively()
        }
    }

    private const val SHARE_STAGING_TTL_MILLIS = 24L * 60 * 60 * 1000
}
