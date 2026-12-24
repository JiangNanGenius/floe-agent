// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ImageDecoder
import android.graphics.Paint
import android.net.Uri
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
import kotlinx.coroutines.*
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.nio.ByteBuffer

private class ImageSelection(private val many: Boolean) : ActivityResultContracts.OpenMultipleDocuments() {
    override fun createIntent(context: Context, input: Array<String>): Intent =
        super.createIntent(context,input)
            .putExtra(Intent.EXTRA_ALLOW_MULTIPLE,many)
            .putExtra(Intent.EXTRA_LOCAL_ONLY,true)
}

internal suspend fun decodeToolImage(resolver: ContentResolver, uri: Uri): Bitmap {
    require(uri.scheme == ContentResolver.SCHEME_CONTENT)
    val input = requireNotNull(resolver.openInputStream(uri))
    val bytes = input.use {
        val buffer = ByteArray(32768)
        val out = ByteArrayOutputStream()
        while (true) {
            currentCoroutineContext().ensureActive()
            val read = it.read(buffer)
            if (read == -1) break
            require(read > 0 && read <= LocalImageBounds.INPUT - out.size())
            out.write(buffer,0,read)
        }
        require(out.size() > 0)
        out.toByteArray()
    }
    currentCoroutineContext().ensureActive()
    return ImageDecoder.decodeBitmap(ImageDecoder.createSource(ByteBuffer.wrap(bytes))) { decoder, info, _ ->
        require(!info.isAnimated && info.mimeType in setOf("image/jpeg","image/png","image/webp","image/heif","image/avif"))
        val (w,h) = LocalImageBounds.target(info.size.width,info.size.height)
        decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
        decoder.setTargetSize(w,h)
        decoder.setOnPartialImageListener { false }
    }
}

/** Deliver the whole batch or none. Stale jobs cannot append into a reordered document. */
@Composable
internal fun <T> ImageImport(
    title: String, many: Boolean, remaining: Int, owner: Any,
    read: suspend (ContentResolver,List<Uri>) -> T,
    onPick: () -> Unit = {}, apply: (T) -> Unit,
) {
    val resolver = LocalContext.current.contentResolver
    val scope = rememberCoroutineScope()
    val run = rememberToolRun()
    var busy by remember { mutableStateOf(false) }
    var picking by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    var request by remember { mutableStateOf<Any?>(null) }
    val latest by rememberUpdatedState(owner)
    val launcher = rememberLauncherForActivityResult(remember(many) { ImageSelection(many) }) { images ->
        if (!picking) return@rememberLauncherForActivityResult
        picking = false
        if (request !== latest || images.isEmpty()) return@rememberLauncherForActivityResult
        if (images.size > remaining) {
            failed = true
            return@rememberLauncherForActivityResult
        }
        busy = true
        run.start(scope, {
            withContext(Dispatchers.IO) {
                try { read(resolver,images) }
                catch (_: OutOfMemoryError) { throw IOException() }
            }
        }, { busy = false; failed = true }) { result ->
            busy = false
            if (request === latest) apply(result)
        }
    }
    LaunchedEffect(owner) {
        if (busy && request !== owner) { run.cancel(); busy = false }
    }
    FloeCapsuleButton(if (busy) toolText("取消读取","Cancel import") else title, {
        if (busy) {
            run.cancel()
            busy = false
        } else if (!picking) {
            picking = true
            failed = false
            request = owner
            onPick()
            try { launcher.launch(arrayOf("image/*")) }
            catch (_: Exception) { picking = false; failed = true }
        }
    }, enabled = !picking && remaining > 0, prominent = true)
    if (failed) ToolStatus(toolText("图片无法读取或过大，请重新选择。","Unreadable or oversized images. Choose again."))
}

private fun ScanPage(bitmap: Bitmap): ScanPage {
    val rgb = Bitmap.createBitmap(bitmap.width,bitmap.height,Bitmap.Config.ARGB_8888)
    try {
        rgb.eraseColor(Color.WHITE)
        Canvas(rgb).drawBitmap(bitmap,0f,0f,Paint())
        val out = ByteArrayOutputStream()
        check(rgb.compress(Bitmap.CompressFormat.JPEG,90,out))
        return ScanPage(rgb.width,rgb.height,out.toByteArray())
    } finally {
        rgb.recycle()
    }
}

private data class DocumentDraft(val pages: ScanPages = ScanPages(), val sources: Set<Uri> = emptySet())

@Composable
internal fun ScanPanel() {
    var draft by remember { mutableStateOf(DocumentDraft()) }
    val snapshot = draft
    val pages = snapshot.pages
    val remaining = ScanPages.MAX_PAGES - pages.items.size
    ImageImport(toolText("添加图片","Add images"),true,remaining,snapshot,{ resolver, uris ->
        var updated = pages
        for (uri in uris) {
            currentCoroutineContext().ensureActive()
            val bitmap = decodeToolImage(resolver,uri)
            try { updated = updated.append(ScanPage(bitmap)) }
            finally { bitmap.recycle() }
        }
        DocumentDraft(updated,snapshot.sources + uris)
    }) { draft = it }
    if (pages.items.isEmpty()) return
    ToolStatus(toolText("当前页数","Pages") + " " + pages.items.size + " / " + ScanPages.MAX_PAGES)
    ToolExport(toolText("导出 PDF","Export PDF"),"application/pdf","Floe-Scan.pdf",snapshot,snapshot.sources) {
        pages.pdf(it)
    }
    pages.items.forEachIndexed { index, page ->
        key(page) {
            val preview by produceState<Bitmap?>(null,page) {
                value = withContext(Dispatchers.Default) {
                    try {
                        BitmapFactory.decodeByteArray(page.jpeg,0,page.jpeg.size,BitmapFactory.Options().apply {
                            inSampleSize = 4
                        })
                    } catch (_: OutOfMemoryError) { null }
                    catch (_: IllegalArgumentException) { null }
                }
            }
            val number = (index + 1).toString()
            val name = toolText("第 " + number + " 页","Page " + number)
            FloeText(name)
            preview?.let { Image(it.asImageBitmap(),name,Modifier.fillMaxWidth().height(148.dp)) }
            Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                fun edit(next: () -> ScanPages) {
                    if (draft === snapshot) draft = snapshot.copy(pages = next())
                }
                FloeCapsuleButton(toolText("上移","Up"),{ edit { pages.move(index,index - 1) } },
                    Modifier.weight(1f),enabled = index > 0)
                FloeCapsuleButton(toolText("下移","Down"),{ edit { pages.move(index,index + 1) } },
                    Modifier.weight(1f),enabled = index < pages.items.lastIndex)
                FloeCapsuleButton(toolText("删除","Delete"),{ edit { pages.remove(index) } },Modifier.weight(1f))
            }
        }
    }
}
