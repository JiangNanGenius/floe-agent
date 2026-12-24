// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import android.animation.ValueAnimator
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.SharedPreferences
import android.content.res.AssetManager
import android.database.ContentObserver
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.rotate
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.MotionDurationScale
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.isActive
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import kotlin.math.roundToInt

@Composable
internal fun rememberHolidayPreference(): Pair<Boolean, HolidaySettings> {
    val context = LocalContext.current.applicationContext
    val prefs = remember(context) { context.getSharedPreferences("floe_appearance", Context.MODE_PRIVATE) }
    val settings = remember(prefs) { HolidaySettings(prefs) }
    var enabled by remember(settings) { mutableStateOf(settings.enabled) }
    DisposableEffect(settings) {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
            if (key == null || key == HolidaySettings.ENABLED) enabled = settings.enabled
        }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        enabled = settings.enabled
        onDispose { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    return enabled to settings
}

private data class LocalDay(val date: LocalDate, val motion: Boolean)

@Composable
private fun localDay(): LocalDay? {
    val app = LocalContext.current.applicationContext
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var day by remember { mutableStateOf<LocalDay?>(null) }
    LaunchedEffect(lifecycle, app) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            val changes = Channel<Unit>(Channel.CONFLATED)
            val receiver = object : BroadcastReceiver() {
                override fun onReceive(context: Context, intent: Intent) { changes.trySend(Unit) }
            }
            val observer = object : ContentObserver(Handler(Looper.getMainLooper())) {
                override fun onChange(selfChange: Boolean) { changes.trySend(Unit) }
            }
            val filter = IntentFilter().apply {
                addAction(Intent.ACTION_DATE_CHANGED)
                addAction(Intent.ACTION_TIME_CHANGED)
                addAction(Intent.ACTION_TIMEZONE_CHANGED)
                addAction(PowerManager.ACTION_POWER_SAVE_MODE_CHANGED)
            }
            val registered = runCatching {
                ContextCompat.registerReceiver(app, receiver, filter, ContextCompat.RECEIVER_NOT_EXPORTED)
            }.isSuccess
            val observing = runCatching {
                app.contentResolver.registerContentObserver(
                    Settings.Global.getUriFor(Settings.Global.ANIMATOR_DURATION_SCALE), false, observer,
                )
            }.isSuccess
            try {
                while (isActive) {
                    val now = HolidayDay.at(Instant.now(), ZoneId.systemDefault())
                    day = LocalDay(now.date, observing && ValueAnimator.areAnimatorsEnabled())
                    withTimeoutOrNull(now.untilMidnightMillis) { changes.receive() }
                }
            } finally {
                day = null
                if (registered) app.unregisterReceiver(receiver)
                if (observing) app.contentResolver.unregisterContentObserver(observer)
                changes.close()
            }
        }
    }
    return day
}

private data class Ornament(val effect: HolidayEffect, val image: ImageBitmap)

private fun AssetManager.ornament(date: LocalDate): Ornament? {
    fun csv(name: String) = open("holidays/$name.csv").bufferedReader(Charsets.US_ASCII).use { it.readText() }
    val index = HolidayCalendar(csv("dates"), csv("fixed")).index(date) ?: return null
    val effect = HolidayEffect(date, index)
    val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    fun decode() = open("holidays/ornaments.png").use { BitmapFactory.decodeStream(it, null, opts) }
    decode()
    if (opts.outWidth != 640 || opts.outHeight != 640 || opts.outMimeType != "image/png") return null
    opts.inJustDecodeBounds = false
    val sheet = decode() ?: return null
    return try {
        if (!sheet.hasAlpha()) return null
        Ornament(effect, Bitmap.createBitmap(sheet, effect.tileX, effect.tileY, 128, 128).asImageBitmap())
    } finally {
        sheet.recycle()
    }
}

/** Draw outside the launcher's rounded clip. No extra layout child or focus target. */
@Composable
internal fun Modifier.holidayOrnament(viewportTop: Float): Modifier {
    val (enabled, settings) = rememberHolidayPreference()
    if (!enabled) return this
    val day = localDay() ?: return this
    val assets = LocalContext.current.assets
    val item by produceState<Ornament?>(null, assets, day.date) {
        value = withContext(Dispatchers.IO) {
            try { assets.ornament(day.date) }
            catch (_: Exception) { null }
            catch (_: OutOfMemoryError) { null }
        }
    }
    val current = item?.takeIf { it.effect.date == day.date } ?: return this
    val focused = LocalWindowInfo.current.isWindowFocused
    var top by remember { mutableFloatStateOf(Float.NaN) }
    val guide by com.floe.android.host.entryflow.C07EntryFlowHost.setupUi.collectAsState()
    val scale = rememberCoroutineScope().coroutineContext[MotionDurationScale]
    val visible = top.isFinite() && focused && guide?.visible != true
    val active = current.effect.canPlay(day.motion && (scale?.scaleFactor ?: 1f) > 0f) && visible
    var replay by remember(current, active) { mutableIntStateOf(0) }
    var pose by remember(current, active) { mutableStateOf(HolidayPose()) }
    if (active) {
        LaunchedEffect(current, replay) {
            if (replay == 0 && !settings.claimFirstPlay(day.date)) return@LaunchedEffect
            pose = HolidayPose()
            val start = withFrameNanos { it }
            do {
                val elapsed = withFrameNanos { it - start }
                pose = current.effect.pose(elapsed)
            } while (elapsed < HOLIDAY_DURATION_NS)
        }
    }
    val base = onGloballyPositioned {
        val bounds = it.boundsInWindow()
        top = if (bounds.height >= it.size.height - 1 && bounds.width >= it.size.width - 1) bounds.top else Float.NaN
    }.drawWithContent {
        drawContent()
        val side = (size.minDimension * 0.46f).roundToInt()
        if (side < 1) return@drawWithContent
        val room = if (top.isFinite()) (top - viewportTop).coerceAtLeast(0f) else 0f
        val cx = size.width * 0.85f
        val cy = maxOf(size.height * 0.15f, side * 0.62f - room) - side * pose.lift
        rotate(pose.degrees, androidx.compose.ui.geometry.Offset(cx, cy)) {
            drawImage(current.image,
                dstOffset = IntOffset((cx - side / 2f).roundToInt(), (cy - side / 2f).roundToInt()),
                dstSize = IntSize(side, side))
        }
    }
    if (!active) return base
    val description = stringResource(R.string.holiday_replay)
    return base.semantics {
        role = Role.Button
        contentDescription = description
        onClick { replay++; true }
    }.pointerInput(current) { detectTapGestures { replay++ } }
}
