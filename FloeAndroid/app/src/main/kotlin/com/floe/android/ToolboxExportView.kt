// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalContext
import com.floe.android.design.FloeCapsuleButton
import kotlinx.coroutines.*
import java.io.File
import java.io.OutputStream

private class ToolCreate(mime: String) : ActivityResultContracts.CreateDocument(mime) {
    override fun createIntent(context: Context, input: String): Intent =
        super.createIntent(context, input).putExtra(Intent.EXTRA_LOCAL_ONLY, true)
}

private enum class SaveState { IDLE, STAGING, PICKING, WRITING, DONE, FAILED }

/** Prepare an immutable snapshot before presenting the user-selected destination. The cache
 * is private and transient. Never use the import URI as the write target. */
@Composable
internal fun ToolExport(
    title: String, mime: String, fileName: String, snapshot: Any, inputs: Set<Uri> = emptySet(),
    enabled: Boolean = true, write: (OutputStream) -> Unit,
) {
    val context = LocalContext.current.applicationContext
    val scope = rememberCoroutineScope()
    val run = rememberToolRun()
    var staged by remember { mutableStateOf<File?>(null) }
    var state by remember { mutableStateOf(SaveState.IDLE) }
    var exported by remember { mutableStateOf<Any?>(null) }
    val latest by rememberUpdatedState(snapshot)
    val picker = rememberLauncherForActivityResult(remember(mime) { ToolCreate(mime) }) { output ->
        val temp = staged
        if (state != SaveState.PICKING || temp == null) return@rememberLauncherForActivityResult
        staged = null
        when {
            output == null || exported != latest -> {
                temp.delete()
                state = SaveState.IDLE
            }
            output.scheme != ContentResolver.SCHEME_CONTENT || output in inputs -> {
                temp.delete()
                state = SaveState.FAILED
            }
            else -> {
                state = SaveState.WRITING
                val job = scope.launch {
                    try {
                        withContext(Dispatchers.IO) {
                            temp.inputStream().use { source ->
                                requireNotNull(context.contentResolver.openOutputStream(output,"wt")).use { dest ->
                                    check(source.copyTo(dest) == temp.length())
                                }
                            }
                        }
                        state = SaveState.DONE
                    } catch (e: CancellationException) {
                        throw e
                    } catch (_: Exception) {
                        state = SaveState.FAILED
                    }
                }
                job.invokeOnCompletion { temp.delete() }
            }
        }
    }
    DisposableEffect(Unit) { onDispose { staged?.delete() } }
    val pending = state == SaveState.PICKING || state == SaveState.STAGING || state == SaveState.WRITING
    FloeCapsuleButton(title, {
        if (!pending && enabled) {
            state = SaveState.STAGING
            exported = snapshot
            val render = write
            run.start(scope, {
                var temp: File? = null
                try {
                    withContext(Dispatchers.IO) {
                        val file = File.createTempFile("tool-", ".part", context.cacheDir)
                        temp = file
                        file.outputStream().use { out -> render(out) }
                        ensureActive()
                        require(file.length() in 1..(24L shl 20))
                        file
                    }
                } catch (failure: Throwable) {
                    temp?.delete()
                    if (failure is OutOfMemoryError) throw java.io.IOException()
                    throw failure
                }
            }, { state = SaveState.FAILED }) { file ->
                if (latest != exported) {
                    file.delete()
                    state = SaveState.IDLE
                } else {
                    staged = file
                    state = SaveState.PICKING
                    try { picker.launch(fileName) }
                    catch (_: Exception) {
                        file.delete()
                        staged = null
                        state = SaveState.FAILED
                    }
                }
            }
        }
    }, enabled = !pending && enabled, maxLines = 2)
    if (exported == snapshot) when (state) {
        SaveState.DONE -> ToolStatus(toolText("已保存","Saved"))
        SaveState.FAILED -> ToolStatus(toolText("保存失败，请重试。","Couldn’t save. Try again."))
        SaveState.STAGING, SaveState.WRITING -> ToolStatus(toolText("正在保存","Saving"))
        else -> Unit
    }
}
