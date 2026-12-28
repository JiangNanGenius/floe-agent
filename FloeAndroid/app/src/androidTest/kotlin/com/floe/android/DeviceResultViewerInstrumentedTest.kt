// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import android.app.Activity
import android.content.ComponentName
import android.content.Intent
import android.content.res.Configuration
import android.provider.OpenableColumns
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import java.util.Locale
import java.util.UUID
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith

/** Local synthetic content only. Checks the actual provider and chooser, never starts a receiver. */
@RunWith(AndroidJUnit4::class)
class DeviceResultViewerInstrumentedTest {
    @Test fun replyAndRetrievedFileStayDistinctWhenChoosingANewDestination() {
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        for (locale in listOf(Locale.SIMPLIFIED_CHINESE, Locale.US)) {
            val context = app.createConfigurationContext(Configuration(app.resources.configuration).apply {
                setLocale(locale)
            })
            val zh = locale == Locale.SIMPLIFIED_CHINESE
            assertEquals(if (zh) "将最终回复另存为新文件…" else "Save final reply as a new file…",
                context.getString(deviceResultRetryLabel(true)))
            assertEquals(if (zh) "将已取回的文件另存为新文件…" else "Save retrieved copy as a new file…",
                context.getString(deviceResultRetryLabel(false)))
            assertEquals(if (zh) "较长的内容在这里只显示节选。" else "Long text is shortened in this preview.",
                context.getString(R.string.device_remote_truncated_hint))
        }
    }

    @Test fun onlyPlainPickerCancellationIsSilentAndNoReturnProvesASave() {
        val initial = DeviceResultSaveFeedback.NONE
        val warning = DeviceResultSaveFeedback.UNCONFIRMED
        assertEquals(initial, initial.afterPicker(Activity.RESULT_CANCELED, false))
        assertEquals(warning, warning.afterPicker(Activity.RESULT_CANCELED, false))
        assertEquals(warning, initial.afterPicker(Activity.RESULT_CANCELED, true))
        for (code in listOf(Activity.RESULT_OK, Activity.RESULT_FIRST_USER)) {
            assertEquals(warning, initial.afterPicker(code, false))
            assertEquals(warning, initial.afterPicker(code, true))
        }
        assertEquals(R.string.device_result_save_unconfirmed, warning.label)
    }

    @Test fun newDestinationMustIdentifyADifferentDocumentNotJustAnotherUri() {
        fun key(path: String) = deviceResultDocumentKey(android.net.Uri.parse("content://fixtures.invalid/$path"))
        val direct = checkNotNull(key("document/root%3A1"))
        assertEquals(direct, key("tree/root/document/root%3A1?displayName=copy.pdf"))
        assertNotEquals(direct, key("document/root%3A2"))
        assertNull(key("tree/root"))
    }

    @Test fun documentsUseSpecificHintsAndUnsupportedFilesRemainSaveOnly() {
        val names = mapOf(
            "报价.DOCX" to "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
            "报价.doc" to "application/msword", "回执.PDF" to "application/pdf",
            "支架.dxf" to "application/dxf", "平面图.dwg" to "application/acad",
            "零件.STP" to "application/step", "零件.step" to "application/step",
            "壳体.igs" to "model/iges", "壳体.stl" to "model/stl",
        )
        for ((name, mime) in names) {
            assertEquals(mime, deviceResultViewType(name))
            val save = deviceResultDestination(name)
            assertEquals(Intent.ACTION_CREATE_DOCUMENT, save.action)
            assertTrue(save.hasCategory(Intent.CATEGORY_OPENABLE))
            assertEquals(name, save.getStringExtra(Intent.EXTRA_TITLE))
            assertEquals(mime, save.type)
        }
        for (name in listOf("sub/file.pdf", "a.pdf.apk", "a.brep", ".docx", "a.floecad", "attachment")) {
            assertNull(deviceResultViewType(name))
        }
        assertEquals("text/plain", deviceResultDestination("reply.txt").type)
        assertEquals("application/octet-stream", deviceResultDestination("file.unknown").type)
    }

    @Suppress("DEPRECATION")
    @Test fun chooserContainsOnlyOneReadOnlyNamedFileAndExcludesFloeImport() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val folder = File(File(context.cacheDir, "message-attachment-previews"), UUID.randomUUID().toString())
        assertTrue(folder.mkdirs())
        val copy = File(folder, "楼层 原件.DWG")
        try {
            val bytes = "synthetic".encodeToByteArray()
            copy.writeBytes(bytes)
            assertTrue(copy.setReadOnly())
            val unrelated = File(context.filesDir, "ExternalEdits/working/other.dwg")
            assertTrue(runCatching { deviceResultChooser(context, unrelated) }.isFailure)
            val chooser = deviceResultChooser(context, copy)
            assertEquals(Intent.ACTION_CHOOSER, chooser.action)
            val excluded = chooser.getParcelableArrayExtra(Intent.EXTRA_EXCLUDE_COMPONENTS)
            assertEquals(ComponentName(context, MainActivity::class.java), excluded!!.single())
            val view = checkNotNull(chooser.getParcelableExtra<Intent>(Intent.EXTRA_INTENT))
            assertEquals(Intent.ACTION_VIEW, view.action)
            assertEquals("application/acad", view.type)
            assertEquals(Intent.FLAG_GRANT_READ_URI_PERMISSION, view.flags)
            val forbidden = Intent.FLAG_GRANT_WRITE_URI_PERMISSION or Intent.FLAG_GRANT_PREFIX_URI_PERMISSION or
                Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION
            assertEquals(0, chooser.flags and forbidden)
            val uri = checkNotNull(view.data)
            assertEquals("content", uri.scheme)
            assertEquals(context.packageName + ".externaledits", uri.authority)
            assertEquals(1, view.clipData!!.itemCount)
            assertEquals(uri, view.clipData!!.getItemAt(0).uri)
            assertFalse(view.hasExtra(Intent.EXTRA_STREAM))
            val resolver = context.contentResolver
            checkNotNull(resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)).use {
                assertTrue(it.moveToFirst())
                assertEquals(copy.name, it.getString(0))
            }
            checkNotNull(resolver.openInputStream(uri)).use { assertArrayEquals(bytes, it.readBytes()) }
        } finally {
            copy.delete()
            folder.delete()
        }
    }
}
