// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.linux

import com.floe.android.bridge.LinuxWorkspaceNative
import com.floe.android.workspacebridge.WorkspaceNativeAuthority
import com.floe.android.workspacebridge.WorkspaceBridgeException

/** Core-only adapter. The captured call identity comes from the original native context. */
internal class CoreWorkspaceNativeAuthority : WorkspaceNativeAuthority {
    override fun binding(rootEpoch: Long, runID: String, grantID: String): ByteArray? =
        LinuxWorkspaceNative.binding(rootEpoch, runID, grantID)
    override fun bindingForCall(rootEpoch: Long, runID: String, toolCallID: String?, grantID: String): ByteArray? =
        if (toolCallID == null) LinuxWorkspaceNative.binding(rootEpoch, runID, grantID)
        else LinuxWorkspaceNative.bindingForCall(rootEpoch, runID, toolCallID, grantID)

    // G04-R2 UI operation lease: nullable native reply pass-through, same rule
    // as binding/bindingForCall. A null/uncertain reply never replays.
    override fun bindingForOperation(rootEpoch: Long, operationID: String, runID: String, grantID: String): ByteArray? =
        LinuxWorkspaceNative.bindingForOperation(rootEpoch, operationID, runID, grantID)

    private fun known(value: ByteArray?): ByteArray = value ?: throw WorkspaceBridgeException("nativeReplyUnknown")
    override fun openSession(bindingJson: ByteArray): ByteArray = known(LinuxWorkspaceNative.openSession(bindingJson))
    override fun baselineBegin(sessionKey: String): ByteArray = known(LinuxWorkspaceNative.baselineBegin(sessionKey))
    override fun baselineHeader(sessionKey: String, index: Long): ByteArray = known(LinuxWorkspaceNative.baselineHeader(sessionKey, index))
    override fun baselineFinish(sessionKey: String, appliedCount: Long, appliedBytes: Long): ByteArray = known(LinuxWorkspaceNative.baselineFinish(sessionKey, appliedCount, appliedBytes))
    override fun adoptInput(sessionKey: String, sourceSessionKey: String, index: Long): ByteArray = known(LinuxWorkspaceNative.adoptInput(sessionKey, sourceSessionKey, index))
    private fun live(sessionKey: String, operation: String, control: ByteArray, dataFd: Int = -1) =
        known(LinuxWorkspaceNative.live(sessionKey, operation, control, dataFd))

    override fun liveExportBegin(sessionKey: String) = live(sessionKey, "exportBegin", "{}".encodeToByteArray())
    override fun liveExportStage(sessionKey: String, headerJson: ByteArray, dataFd: Int) =
        live(sessionKey, "exportStage", headerJson, dataFd)
    override fun liveExportCommit(sessionKey: String, requestJson: ByteArray) =
        live(sessionKey, "exportCommit", requestJson)
    override fun liveImportBegin(sessionKey: String, requestJson: ByteArray) =
        live(sessionKey, "importBegin", requestJson)
    override fun liveImportOpenData(sessionKey: String, token: String, index: Long) =
        LinuxWorkspaceNative.liveOpenData(sessionKey, token, index)
    override fun liveImportHeader(sessionKey: String, token: String, index: Long) =
        live(sessionKey, "importHeader", org.json.JSONObject().put("token", token).put("index", index)
            .toString().encodeToByteArray())
    override fun liveImportCommit(sessionKey: String, requestJson: ByteArray) =
        live(sessionKey, "importCommit", requestJson)
    override fun trashControl(sessionKey: String, requestJson: ByteArray, dataFd: Int) =
        live(sessionKey, "trashControl", requestJson, dataFd)

    override fun exportBegin(sessionKey: String): ByteArray = known(LinuxWorkspaceNative.exportBegin(sessionKey))
    override fun exportStage(sessionKey: String, headerJson: ByteArray, dataFd: Int): ByteArray = known(LinuxWorkspaceNative.exportStage(sessionKey, headerJson, dataFd))
    override fun exportFinish(sessionKey: String): ByteArray = known(LinuxWorkspaceNative.exportFinish(sessionKey))
    override fun abort(sessionKey: String, reason: String): ByteArray = known(LinuxWorkspaceNative.abort(sessionKey, reason))
    override fun stats(): ByteArray = known(LinuxWorkspaceNative.stats())
    override fun sweep(nowSeconds: Long, graceSeconds: Long): ByteArray = known(LinuxWorkspaceNative.sweep(nowSeconds, graceSeconds))
    override fun baselineOpenData(sessionKey: String, index: Long): Int = LinuxWorkspaceNative.baselineOpenData(sessionKey, index)
    override fun closeSession(sessionKey: String): Int = LinuxWorkspaceNative.closeSession(sessionKey)
}
