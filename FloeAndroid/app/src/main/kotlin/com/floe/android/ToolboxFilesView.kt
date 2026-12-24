// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.net.Uri
import android.provider.OpenableColumns
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import com.floe.android.design.FloeCapsuleButton
import com.floe.android.design.FloeText
import java.io.ByteArrayOutputStream
import kotlinx.coroutines.*

private class LocalFile : ActivityResultContracts.OpenDocument() {
    override fun createIntent(context: Context, input: Array<String>): Intent =
        super.createIntent(context, input).putExtra(Intent.EXTRA_LOCAL_ONLY, true)
}

private class LocalPng : ActivityResultContracts.CreateDocument("image/png") {
    override fun createIntent(context: Context, input: String): Intent =
        super.createIntent(context, input).putExtra(Intent.EXTRA_LOCAL_ONLY, true)
}

private data class FileResult(val name: String?, val digest: String, val size: Long)

private suspend fun readChecksum(resolver: ContentResolver, uri: Uri, progress: (Long) -> Unit): FileResult {
    require(uri.scheme == ContentResolver.SCHEME_CONTENT)
    var name: String? = null
    var size: Long? = null
    resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use {
        if (it.moveToFirst()) {
            val title = it.getColumnIndex(OpenableColumns.DISPLAY_NAME)
            val length = it.getColumnIndex(OpenableColumns.SIZE)
            if (title >= 0) name = it.getString(title)?.takeIf { s ->
                s.length in 1..512 && s.none { c -> c.isISOControl() || c == '/' || c == '\\' }
            }
            if (length >= 0 && !it.isNull(length)) size = it.getLong(length).takeIf { n -> n >= 0 }
        }
    }
    val context = currentCoroutineContext()
    context.ensureActive()
    var count = 0L
    val digest = requireNotNull(resolver.openInputStream(uri)).use { stream ->
        ToolboxChecksum.digest(stream, size, { context.ensureActive() }) {
            count = it
            progress(it)
        }
    }
    return FileResult(name, digest, count)
}

@Composable
internal fun ChecksumPanel() {
    val resolver = LocalContext.current.contentResolver
    val scope = rememberCoroutineScope()
    val run = rememberToolRun()
    var choosing by remember { mutableStateOf(false) }
    var busy by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    var count by remember { mutableLongStateOf(0) }
    var result by remember { mutableStateOf<FileResult?>(null) }
    var comparison by remember { mutableStateOf("") }
    val launcher = rememberLauncherForActivityResult(remember { LocalFile() }) { uri ->
        if (!choosing) return@rememberLauncherForActivityResult
        choosing = false
        if (uri == null) return@rememberLauncherForActivityResult
        result = null
        comparison = ""
        count = 0
        busy = true
        run.start(scope, {
            withContext(Dispatchers.IO) {
                val worker = this
                readChecksum(resolver, uri) { value ->
                    worker.launch(Dispatchers.Main.immediate) { count = value }
                }
            }
        }, { failed = true; busy = false }) {
            result = it
            busy = false
        }
    }
    if (busy) {
        ToolStatus(toolText("正在校验","Calculating") + " · " + count / 1048576 + " MiB")
        FloeCapsuleButton(toolText("停止校验","Stop checksum"), { run.cancel(); busy = false })
    } else {
        FloeCapsuleButton(toolText("选择文件并计算","Choose file and calculate"), {
            if (!choosing && !busy) {
                choosing = true
                failed = false
                try { launcher.launch(arrayOf("*/*")) }
                catch (_: Exception) { choosing = false; failed = true }
            }
        }, enabled = !choosing, prominent = true)
    }
    if (failed) ToolStatus(toolText("无法完成校验，请重新选择文件。","Couldn’t verify the file. Choose it again."))
    result?.let { file ->
        FloeText((file.name ?: toolText("所选文件","Selected file")) + " · " + file.size + " B")
        ToolOutput(file.digest)
        ToolInput(toolText("粘贴 SHA-256 或校验清单","Paste SHA-256 or checksum list"),
            comparison, { comparison = it }, lines = 5, monospaced = true)
        val text = comparison
        if (text.isNotBlank()) key(text, file) {
            val match by produceState<ChecksumMatch?>(null) {
                delay(120)
                value = withContext(Dispatchers.Default) { ToolboxChecksum.compare(text, file.name, file.digest) }
            }
            ToolStatus(when (match) {
                ChecksumMatch.MATCH -> toolText("校验值一致","Checksums match")
                ChecksumMatch.DIFFERENT -> toolText("校验值不一致","Checksums differ")
                ChecksumMatch.INVALID -> toolText("校验值或清单格式无效","Invalid checksum or list")
                ChecksumMatch.AMBIGUOUS -> toolText("有同名条目，请粘贴单个校验值。","Duplicate file name. Paste one checksum.")
                ChecksumMatch.NOT_LISTED -> toolText("清单中没有此文件","File not listed")
                null -> toolText("正在比较","Comparing")
            })
        }
    }
}

private data class QrImage(val bitmap: Bitmap, val png: ByteArray)
private enum class QrState { READY, GENERATING, FAILED, LIMIT, PICKING, SAVING, SAVED, WRITE_FAILED }

@Composable
internal fun QrPanel() {
    val resolver = LocalContext.current.contentResolver
    val scope = rememberCoroutineScope()
    val run = rememberToolRun()
    val levels = ToolboxQr.Level.entries
    val scales = listOf(4,8,12,16)
    var input by remember { mutableStateOf("") }
    var previous by remember { mutableStateOf<String?>(null) }
    var level by remember { mutableStateOf(ToolboxQr.Level.M) }
    var scale by remember { mutableIntStateOf(8) }
    var image by remember { mutableStateOf<QrImage?>(null) }
    var state by remember { mutableStateOf(QrState.READY) }
    fun reset() {
        run.cancel()
        image = null
        state = QrState.READY
    }
    val save = rememberLauncherForActivityResult(remember { LocalPng() }) { uri ->
        if (state != QrState.PICKING) return@rememberLauncherForActivityResult
        val data = image?.png
        state = QrState.READY
        if (uri == null || data == null) return@rememberLauncherForActivityResult
        state = QrState.SAVING
        run.start(scope, {
            withContext(Dispatchers.IO) {
                require(uri.scheme == ContentResolver.SCHEME_CONTENT)
                requireNotNull(resolver.openOutputStream(uri, "wt")).use { it.write(data) }
            }
        }, { state = QrState.WRITE_FAILED }) { state = QrState.SAVED }
    }
    val saving = state == QrState.PICKING || state == QrState.SAVING
    ToolInput(toolText("二维码内容","QR content"), input,
        { if (!saving) { reset(); previous = null; input = it } }, limit = 1024, enabled = !saving, lines = 5)
    previous?.let { original ->
        FloeCapsuleButton(toolText("还原输入","Restore input"), {
            if (!saving) { reset(); input = original; previous = null }
        }, enabled = !saving)
    }
    ToolChoices(toolText("纠错等级","Error correction"), levels.map { it.name }, level.ordinal) {
        if (!saving) { reset(); level = levels[it] }
    }
    ToolChoices(toolText("倍率","Scale"), scales.map { it.toString() + "×" }, scales.indexOf(scale)) {
        if (!saving) { reset(); scale = scales[it] }
    }
    FloeCapsuleButton(toolText("生成二维码","Generate QR code"), {
        reset()
        state = QrState.GENERATING
        val text = input
        val correction = level
        val zoom = scale
        run.start(scope, {
            withContext(Dispatchers.Default) {
                val qr = ToolboxQr.encode(text, correction, zoom)
                ensureActive()
                val bitmap = Bitmap.createBitmap(qr.pixels, qr.side, qr.side, Bitmap.Config.ARGB_8888)
                val content = ByteArrayOutputStream()
                check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, content))
                QrImage(bitmap, content.toByteArray())
            }
        }, { state = if (it is ToolLimit) QrState.LIMIT else QrState.FAILED }) {
            image = it
            state = QrState.READY
        }
    }, enabled = !saving && input.isNotEmpty() && state != QrState.GENERATING, prominent = true)
    image?.let { current ->
        Image(current.bitmap.asImageBitmap(), toolText("二维码","QR code"),
            Modifier.sizeIn(maxWidth = 320.dp, maxHeight = 320.dp).aspectRatio(1f))
        FloeCapsuleButton(toolText("保存图片","Save image"), {
            if (image === current && state != QrState.PICKING && state != QrState.SAVING) {
                state = QrState.PICKING
                try { save.launch("Floe-QR.png") }
                catch (_: Exception) { state = QrState.WRITE_FAILED }
            }
        }, enabled = !saving)
    }
    when (state) {
        QrState.LIMIT -> ToolStatus(toolText("内容过长，请缩短或调低纠错等级。","Shorten the text or lower error correction."))
        QrState.FAILED -> ToolStatus(toolText("生成失败，请检查输入。","Couldn’t generate. Check the input."))
        QrState.WRITE_FAILED -> ToolStatus(toolText("保存失败，请重试。","Couldn’t save. Try again."))
        QrState.SAVED -> ToolStatus(toolText("图片已保存","Image saved"))
        QrState.SAVING -> ToolStatus(toolText("正在保存","Saving"))
        QrState.GENERATING -> ToolStatus(toolText("正在生成","Generating"))
        else -> Unit
    }
    QrImageReader(!saving, input) { text ->
        if (!saving && text != input) {
            reset()
            previous = input
            input = text
        }
    }
}

@Composable
private fun QrImageReader(enabled: Boolean, input: String, onUse: (String) -> Unit) {
    var result by remember { mutableStateOf<List<String>?>(null) }
    ImageImport(toolText("从图片识别","Read from image"), false, if (enabled) 1 else 0, Unit,
        read = { resolver, uris ->
            val bitmap = decodeToolImage(resolver, uris.single())
            try {
                val w = bitmap.width
                val h = bitmap.height
                ToolboxQrRead.read(w, h) { row, buffer ->
                    bitmap.getPixels(buffer, 0, w, 0, row, w, 1)
                }
            } finally {
                bitmap.recycle()
            }
        }, onPick = { result = null }) { result = it }
    val texts = result ?: return
    if (texts.isEmpty()) {
        ToolStatus(toolText("未识别到二维码，请换一张清晰的图片。","No QR code found. Try a clearer image."))
    }
    texts.forEachIndexed { index, text ->
        if (texts.size > 1) ToolStatus(toolText("二维码 ","QR code ") + (index + 1))
        ToolOutput(text)
        if (text != input && text.length <= 1024) {
            val label = if (input.isEmpty()) toolText("用作输入","Use as input")
                        else toolText("替换输入","Replace input")
            FloeCapsuleButton(label, { if (result === texts && enabled) onUse(text) }, enabled = enabled)
        }
    }
}
