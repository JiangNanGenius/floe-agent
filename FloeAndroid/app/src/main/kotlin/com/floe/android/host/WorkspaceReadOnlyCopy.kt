// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host

import com.floe.android.host.cad.C04CadFormat
import com.floe.android.host.externaledit.ArtifactHandoffPolicy
import com.floe.android.host.spacefiles.SpaceFilesNames
import java.io.File

/** One manual tree selection. Owns only a verified, private export, never an editor session. */
internal class WorkspaceReadOnlyCopy(
    val owner: WorkspaceOfficeSnapshotStager.Owner,
    val path: String,
) {
    val name = ArtifactHandoffPolicy.displayNameFor(path)?.takeIf(SpaceFilesNames::isSafeSegment)
    private val pdf = WorkspaceDocumentPreviewPolicy.kindForPath(path) == WorkspacePreviewKind.PDF
    private val cad = C04CadFormat.fromPath(path)?.takeUnless { it == C04CadFormat.FLOECAD }
    val supported = name != null && ArtifactHandoffPolicy.validPath(path) && (pdf || cad != null)

    private var snapshot: WorkspaceOfficeSnapshotStager.Snapshot? = null
    private var launched = false
    private var attempted = false

    // A single IO producer. The owner coroutine always releases after the producer settles.
    fun prepare(stager: WorkspaceOfficeSnapshotStager, current: () -> Boolean) {
        check(supported && snapshot == null && !attempted)
        val formats = cad?.workspaceExtensions ?: WorkspaceDocumentPreviewPolicy.PDF_FORMAT_EXTENSIONS
        val limit = cad?.maxSourceBytes ?: WorkspaceDocumentPreviewPolicy.maxBytesFor(WorkspacePreviewKind.PDF)
        val copy = stager.stage(owner, path, formats, limit, current)
        try {
            if (pdf && !WorkspaceDocumentPreviewPolicy.hasPdfMagic(copy.file)) {
                throw WorkspaceOfficeSnapshotStager.Failure("invalidPDF")
            }
            if (!current()) throw WorkspaceOfficeSnapshotStager.Failure("ownerChanged")
            snapshot = copy
        } catch (error: Throwable) {
            discard(copy.file)
            throw error
        }
    }

    // Called directly from the confirmation button. A successful return means
    // only that Android accepted the chooser. Never retry on resume.
    @Synchronized
    fun requestViewer(current: () -> Boolean, show: (File, String, String) -> Unit): Boolean {
        val copy = snapshot ?: return false
        val label = name ?: return false
        if (attempted) return false
        attempted = true
        if (!current()) return false
        check(copy.file.isFile && copy.file.length() == copy.bytes)
        val mime = cad?.mimeType ?: "application/pdf"
        show(copy.file, label, mime)
        launched = true
        return true
    }

    @Synchronized
    fun release() {
        if (!launched) snapshot?.file?.let(::discard)
        snapshot = null
        attempted = true
    }

    private fun discard(file: File) {
        file.delete()
        file.parentFile?.delete()
    }
}
