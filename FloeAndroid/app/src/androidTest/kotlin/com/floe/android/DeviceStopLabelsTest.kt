// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import android.content.res.Configuration
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.floe.android.core.devicelink.DeviceRemoteTerminalOutcome
import com.floe.android.core.devicelink.DeviceRemoteTerminalReceipt
import com.floe.android.host.devicesync.DeviceRemoteAction
import com.floe.android.host.devicesync.DeviceRemoteNotice
import java.util.Locale
import java.util.UUID
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith

/** Resolve the same resources as the notice and status rows, without changing device settings. */
@RunWith(AndroidJUnit4::class)
class DeviceStopLabelsTest {
    @Test fun completedFailedAndCancelledHaveDistinctLabelsInBothLocales() {
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val run = UUID.randomUUID()
        val task = UUID.randomUUID()
        for (locale in listOf(Locale.SIMPLIFIED_CHINESE, Locale.US)) {
            val context = app.createConfigurationContext(Configuration(app.resources.configuration).apply {
                setLocale(locale)
            })
            val zh = locale == Locale.SIMPLIFIED_CHINESE
            fun terminal(outcome: DeviceRemoteTerminalOutcome) = context.getString(
                remoteTerminalLabel(DeviceRemoteTerminalReceipt(run, task, outcome, true)))
            fun notice(value: DeviceRemoteNotice) = context.getString(remoteNoticeLabel(value))
            assertEquals(if (zh) "已结束 · 已完成" else "Ended · Completed",
                terminal(DeviceRemoteTerminalOutcome.COMPLETED))
            assertEquals(if (zh) "已结束 · 失败" else "Ended · Failed",
                terminal(DeviceRemoteTerminalOutcome.FAILED))
            assertEquals(if (zh) "已停止 · 已取消" else "Stopped · Cancelled",
                terminal(DeviceRemoteTerminalOutcome.CANCELLED))
            assertEquals(if (zh) "已停止" else "Stopped", notice(DeviceRemoteNotice.Stopped))
            assertEquals(if (zh) "停止未完成，请查看任务状态。" else "Stop didn’t finish. Check the task state.",
                notice(DeviceRemoteNotice.Failed(DeviceRemoteAction.STOP)))
            assertEquals(if (zh) "停止未确认，未重复发送。请查看任务状态。"
                else "Stop not confirmed. The request wasn’t resent. Check the task status.",
                notice(DeviceRemoteNotice.Unconfirmed(DeviceRemoteAction.STOP)))
        }
    }
}
