// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import com.floe.android.design.*
import com.floe.android.feature.conversation.RunOutputCardUi
import com.floe.android.feature.conversation.RunOutputDisplayName
import com.floe.android.host.G04WorkspaceBridgeClient
import com.floe.android.host.RuntimeHost
import kotlinx.coroutines.*
import kotlinx.serialization.json.*

internal object ProjectImportPath {
    fun resolve(folder: String, name: String): String? {
        if (name.isEmpty() || '/' in name || name != name.trim() || folder != folder.trim()) return null
        val path = if (folder.isEmpty()) name else "$folder/$name"
        val parts = path.split('/')
        if (path.toByteArray().size > 4096 || path.startsWith('~') || '\\' in path ||
            path.any { it.isISOControl() } || parts.first().lowercase() in setOf("network", "mounts") ||
            parts.any { it.isBlank() || it == "." || it == ".." || it.equals(".git", true) ||
                it.startsWith(".floe-", true) || it.toByteArray().size > 255 }) return null
        return path
    }

    fun suggest(name: String, taken: Set<String>): String {
        if (name !in taken) return name
        val dot = name.lastIndexOf('.').takeIf { it > 0 } ?: name.length
        val suffix = name.substring(dot)
        return (2..taken.size + 2).asSequence().map { "${name.take(dot)} ($it)$suffix" }.first { it !in taken }
    }
}

@Composable
internal fun ProjectImportAction(host: RuntimeHost, task: String, card: RunOutputCardUi) {
    if (card.byteCount <= 0 || card.availabilityRaw != "available") return
    key(task, card.runId, card.outputId) {
        var expanded by remember { mutableStateOf(false) }
        FloeText(stringResource(R.string.project_add_output),
            modifier = Modifier.clickable { expanded = true }.padding(vertical = 10.dp),
            color = Floe.colors.accent, style = Floe.typography.evidence)
        if (expanded) ProjectImportDialog(host, task, card) { expanded = false }
    }
}

@Composable
private fun ProjectImportDialog(host: RuntimeHost, task: String, card: RunOutputCardUi, close: () -> Unit) {
    val holder = remember { host.conversations.entryFor(task)?.takeUnless { it.isTemporary }?.holder } ?: return
    val session = remember { holder.session }
    val scope = rememberCoroutineScope()
    val current = remember {
        { scope.isActive && holder.session == session && host.conversations.currentVisibleConversationId() == task }
    }
    var folder by remember { mutableStateOf("") }
    var name by remember { mutableStateOf(RunOutputDisplayName.facts(card.displayName).transferName) }
    var workspace by remember { mutableStateOf<G04WorkspaceBridgeClient?>(null) }
    var problem by remember { mutableIntStateOf(0) }
    var busy by remember { mutableStateOf(false) }
    var saved by remember { mutableStateOf<String?>(null) }
    var recovered by remember { mutableStateOf(false) }
    var entries by remember { mutableStateOf<Map<String,Boolean>>(emptyMap()) }
    var page by remember { mutableStateOf<String?>(null) }
    var reload by remember { mutableIntStateOf(0) }
    LaunchedEffect(folder, reload) {
        val token = page
        val directory = folder
        problem = 0
        busy = true
        try {
            val client = workspace ?: withContext(host.ioDispatcher) {
                G04WorkspaceBridgeClient.bindExisting(host, task, current)
            }.also {
                if (!it.isManagedProject) throw G04WorkspaceBridgeClient.Failure("projectRequired")
                workspace = it
            }
            val response = withContext(host.ioDispatcher) {
                client.request("list", buildJsonObject {
                    put("path", directory.ifEmpty { "." })
                    if (token != null) put("pageToken", token)
                })
            }
            val seen = response.getValue("entries").jsonArray.associate { item ->
                val node = item.jsonObject
                node.getValue("name").jsonPrimitive.content to node.getValue("isDirectory").jsonPrimitive.boolean
            }
            entries = if (token == null) seen else entries + seen
            page = response["nextPageToken"]?.jsonPrimitive?.contentOrNull
        } catch (e: CancellationException) { throw e }
        catch (failure: Exception) {
            workspace = null
            entries = emptyMap()
            page = null
            problem = if ((failure as? G04WorkspaceBridgeClient.Failure)?.code in setOf("workspaceUnbound", "projectRequired"))
                R.string.project_output_required else R.string.project_output_unavailable
        }
        finally { busy = false }
    }
    fun select(path: String) {
        entries = emptyMap()
        page = null
        folder = path
    }
    val path = ProjectImportPath.resolve(folder, name)
    val client = workspace
    Dialog(onDismissRequest = { if (!busy) close() }) {
        Column(Modifier.fillMaxWidth().background(Floe.colors.sectionCardSurface, RoundedCornerShape(20.dp))
            .verticalScroll(rememberScrollState()).padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            FloeText(stringResource(R.string.project_add_output))
            val result = saved
            if (result != null) {
                FloeText(
                    stringResource(if (recovered) R.string.project_output_recovered else R.string.project_output_saved, result),
                    color = Floe.colors.success,
                )
                FloeCapsuleButton(stringResource(R.string.project_output_continue_editing), {
                    if (current() && host.conversations.openWorkspaceFile(session, result)) close()
                    else if (current()) { holder.requestWorkspaceFilesInspector(); close() }
                }, prominent = true)
                FloeCapsuleButton(stringResource(R.string.project_output_save_copy), {
                    name = ProjectImportPath.suggest(name, entries.keys)
                    recovered = false
                    saved = null
                    problem = 0
                }, enabled = !busy)
                FloeCapsuleButton(stringResource(R.string.project_output_locate), {
                    if (current() && host.conversations.openWorkspaceFile(session, result)) close()
                    else if (current()) { holder.requestWorkspaceFilesInspector(); close() }
                }, enabled = !busy)
            } else {
                FloeText("/$folder", color = Floe.colors.secondaryLabel)
                if (folder.isNotEmpty()) FloeCapsuleButton(stringResource(R.string.project_output_up),
                    { select(folder.substringBeforeLast('/', "")) }, enabled = !busy)
                Column(Modifier.heightIn(max = 164.dp).verticalScroll(rememberScrollState())) {
                    entries.filterValues { it }.keys.forEach { child ->
                        val next = ProjectImportPath.resolve(folder, child)
                        if (next != null) FloeText("$child  ›", modifier = Modifier.fillMaxWidth()
                            .clickable(enabled = !busy) { select(next) }.padding(vertical = 10.dp))
                    }
                    if (page != null) FloeCapsuleButton(stringResource(R.string.project_output_more),
                        { reload++ }, enabled = !busy)
                }
                FloePlainFormField(stringResource(R.string.project_output_name), name,
                    {
                        name = it
                        if (problem == R.string.project_output_failed || problem == R.string.project_output_exists ||
                            problem == R.string.project_output_replaced) problem = 0
                    }, enabled = !busy, isError = path == null)
                if (name in entries) {
                    val alternate = ProjectImportPath.suggest(name, entries.keys)
                    FloeCapsuleButton(stringResource(R.string.project_output_duplicate, alternate),
                        { name = alternate; problem = 0 }, enabled = !busy)
                }
                if (problem != 0) FloeText(stringResource(problem), color = Floe.colors.pending)
                if (busy) FloeText(stringResource(R.string.project_output_working))
                if (problem == R.string.project_output_unavailable || problem == R.string.project_output_required) {
                    FloeCapsuleButton(stringResource(R.string.project_output_reload), { reload++ }, enabled = !busy)
                } else FloeCapsuleButton(stringResource(R.string.project_output_add), {
                    if (client == null || path == null || busy || !current()) return@FloeCapsuleButton
                    busy = true
                    problem = 0
                    scope.launch {
                        try {
                            val reused = withContext(host.ioDispatcher) {
                                host.workspaceEditors.withExternalMutation(task) {
                                    check(current())
                                    val receipt = client.request("importOutput", buildJsonObject {
                                        put("runID", card.runId); put("outputID", card.outputId); put("path", path)
                                    })
                                    val recoveredImport = receipt["recovered"]?.jsonPrimitive?.booleanOrNull == true
                                    check(receipt["relativePath"]?.jsonPrimitive?.content == path)
                                    val actual = client.request("metadata", buildJsonObject { put("path", path) })
                                    check(actual["isSymlink"]?.jsonPrimitive?.booleanOrNull == false &&
                                        actual["isDirectory"]?.jsonPrimitive?.booleanOrNull == false &&
                                        actual.getValue("sha256") == receipt.getValue("currentSha256") &&
                                        (actual["size"]?.jsonPrimitive?.longOrNull ?: 0L) > 0L)
                                    if (!recoveredImport) {
                                        check(receipt["bytesWritten"]?.jsonPrimitive?.longOrNull == card.byteCount &&
                                            actual["size"]?.jsonPrimitive?.longOrNull == card.byteCount)
                                    }
                                    recoveredImport
                                }
                            }
                            if (current()) {
                                entries = entries + (name to false)
                                recovered = reused
                                saved = path
                            }
                        } catch (e: CancellationException) { throw e }
                        catch (failure: Exception) {
                            val code = (failure as? G04WorkspaceBridgeClient.Failure)?.code
                            problem = when {
                                code == "alreadyExists" -> R.string.project_output_exists
                                code == "conflict" && name in entries -> R.string.project_output_replaced
                                else -> R.string.project_output_failed
                            }
                        } finally { busy = false }
                    }
                }, enabled = !busy && path != null && client != null, prominent = true)
            }
            FloeCapsuleButton(stringResource(R.string.project_output_close), close, enabled = !busy)
        }
    }
}
