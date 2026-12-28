// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import android.content.res.Configuration
import android.graphics.Color
import android.view.View
import android.widget.TextView
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.floe.android.core.devicelink.DeviceRemoteApproval
import com.floe.android.core.devicelink.DeviceRemoteControlLimits
import java.util.Locale
import java.util.UUID
import java.util.concurrent.FutureTask
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class DeviceApprovalPreviewTest {
    @Test fun selectablePreviewScrollsToTheRealLastLineAndResetsOnReplacement() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val checkLayout = FutureTask<Unit> {
            val preview = RemoteApprovalPreview(instrumentation.targetContext)
            val body = preview.getChildAt(0) as TextView
            fun show(text: String) {
                preview.bind(text, Color.BLACK, 13f)
                preview.measure(
                    View.MeasureSpec.makeMeasureSpec(640, View.MeasureSpec.EXACTLY),
                    View.MeasureSpec.makeMeasureSpec(320, View.MeasureSpec.AT_MOST),
                )
                preview.layout(0, 0, preview.measuredWidth, preview.measuredHeight)
                assertEquals(text, body.text.toString())
                assertTrue(body.isTextSelectable)
                assertNull(body.ellipsize)
            }
            for (value in listOf(
                "x".repeat(23_999) + "A",
                "x".repeat(24_000) + "B",
                "x".repeat(23_999) + "🌙中文末尾",
                "文\n".repeat(7_000) + "最后一行",
                "x".repeat(DeviceRemoteControlLimits.MAXIMUM_APPROVAL_TEXT_BYTES - 1) + "Z",
            )) {
                show(value)
                assertEquals(0, preview.scrollY)
                val lines = checkNotNull(body.layout)
                val last = lines.lineCount - 1
                assertEquals(value.length, lines.getLineEnd(last))
                assertEquals(0, lines.getEllipsisCount(last))
                preview.scrollTo(0, body.height)
                val bottom = preview.scrollY
                assertTrue(bottom > 0)
                val top = body.top + body.totalPaddingTop
                assertTrue(top + lines.getLineTop(last) >= bottom)
                assertTrue(top + lines.getLineBottom(last) <= bottom + preview.height)
                show(value)
                assertEquals(bottom, preview.scrollY)
            }
            show("新卡")
            assertEquals(0, preview.scrollY)
        }
        instrumentation.runOnMainSync(checkLayout)
        checkLayout.get()
    }

    @Test fun bothLocalesExplainEitherClippedSideAndTheHostRestriction() {
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val card = DeviceRemoteApproval(UUID.randomUUID(), UUID.randomUUID(), UUID.randomUUID(),
            callID = "review", toolName = "workspace.writeFile", previousText = "旧", text = "新")
        val tooLong = "x".repeat(DeviceRemoteControlLimits.MAXIMUM_APPROVAL_TEXT_BYTES) + "末"
        for (locale in listOf(Locale.SIMPLIFIED_CHINESE, Locale.US)) {
            val context = app.createConfigurationContext(Configuration(app.resources.configuration).apply {
                setLocale(locale)
            })
            val zh = locale == Locale.SIMPLIFIED_CHINESE
            fun notice(value: DeviceRemoteApproval) =
                context.getString(checkNotNull(approvalLimitNotice(value.validated())))
            assertNull(approvalLimitNotice(card.copy(text = "x".repeat(24_001)).validated()))
            for (value in listOf(card.copy(previousText = tooLong), card.copy(text = tooLong))) {
                assertEquals(if (zh) "预览已截短，无法在此批准。请在电脑上核对完整变更。"
                    else "This preview is shortened. Approval is disabled here. Review the full change on the computer.",
                    notice(value))
            }
            assertEquals(if (zh) "电脑不允许在此批准。可拒绝或前往电脑核对。"
                else "The computer has disabled approval here. You can deny the request or review it on the computer.",
                notice(card.copy(canAllow = false)))
        }
    }
}
