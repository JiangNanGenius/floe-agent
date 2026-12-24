// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import android.animation.ValueAnimator
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.SharedPreferences
import android.database.ContentObserver
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithContent
import com.floe.android.design.Floe
import com.floe.android.design.FloeScene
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

internal class ThemeSelection(val store: ThemeStore, val settings: HolidaySettings) {
    var library by mutableStateOf<ThemeLibrary?>(null)
    var ambient by mutableStateOf(settings.ambient)
    fun chooseAmbient(value: String) {
        settings.ambient = value
        ambient = value
    }
    var daily by mutableStateOf(settings.daily)
    var automatic by mutableStateOf(settings.enabled)
    fun toggle(value: Boolean) {
        settings.setEnabled(value)
        automatic = value
    }
    fun select(key: String, covered: Boolean) {
        settings.select(key, covered)
        if (covered) automatic = false
        daily = key
    }
    fun publish(art: ThemeArt) {
        val old = library ?: return
        library = ThemeLibrary(old.daily.filterNot { it.style.key == art.style.key } + art, old.holiday, old.date)
        select(art.style.key, automatic && old.holiday != null)
    }
    fun remove(key: String) {
        val old = library ?: return
        store.remove(key)
        if (daily == key) select(ORIGINAL, false)
        library = ThemeLibrary(old.daily.filterNot { it.style.key == key }, old.holiday, old.date)
    }
}

internal class HolidayScene(
    val selection: ThemeSelection,
    val art: ThemeArt?,
    val chrome: FloeScene?,
    val play: (() -> Unit)?,
    val allowMotion: Boolean,
    val ambient: com.floe.android.design.FloeAmbient?,
)

internal val LocalHolidayScene = compositionLocalOf<HolidayScene?> { null }

internal suspend fun playScene(time: MutableFloatState, style: ThemeStyle) {
    time.floatValue = 0f
    val start = withFrameNanos { it }
    val duration = style.durationMs * 1_000_000L
    do {
        val elapsed = withFrameNanos { it - start }
        time.floatValue = (elapsed.toFloat() / duration).coerceIn(0f, 1f)
    } while (elapsed < duration)
}

@Composable
internal fun rememberHolidayScene(): HolidayScene {
    val context = LocalContext.current.applicationContext
    val (enabled, settings) = rememberHolidayPreference()
    val selection = remember(settings) { ThemeSelection(ThemeStore(context.noBackupFilesDir.resolve("themes")), settings) }
    LaunchedEffect(enabled) { selection.automatic = enabled }
    val day = localDay()
    val date = day?.date
    LaunchedEffect(date, selection) {
        if (date != null && selection.library?.date != date) {
            selection.library = withContext(Dispatchers.IO) {
                try { context.assets.readLibrary(date, selection.store) }
                catch (_: Exception) { null }
                catch (_: OutOfMemoryError) { null }
            }
        }
    }
    val library = selection.library?.takeIf { it.date == date }
    val art = library?.let {
        val available = it.daily + listOfNotNull(it.holiday)
        val style = currentStyle(available.map { entry -> entry.style }, selection.daily, selection.automatic, it.holiday?.style?.slot)
        available.find { entry -> entry.style == style }
    }
    val focused = LocalWindowInfo.current.isWindowFocused
    val guide by com.floe.android.host.entryflow.C07EntryFlowHost.setupUi.collectAsState()
    val scale = rememberCoroutineScope().coroutineContext[MotionDurationScale]
    val motion = art?.style?.slot != 7 && day?.motion == true && (scale?.scaleFactor ?: 1f) > 0f
    val visible = focused && guide?.visible != true
    val active = art != null && art.style.motion != "none" && motion && visible
    val time = remember(art, active) { mutableFloatStateOf(0f) }
    var replay by remember(art, active) { mutableIntStateOf(0) }
    var lastUserTheme by remember { mutableStateOf<ThemeArt?>(null) }
    if (active && date != null) {
        LaunchedEffect(time, replay) {
            if (replay == 0) {
                if (art.style.seasonal && !settings.claimFirstPlay(date)) return@LaunchedEffect
                if (!art.style.seasonal && lastUserTheme === art) return@LaunchedEffect
            }
            lastUserTheme = art
            playScene(time, art.style)
        }
    }
    val dark = Floe.colors.isDark
    val chrome = remember(art, dark, time) { art?.chrome(dark, time) }
    val weather = remember(art, selection.ambient, motion, dark, guide?.visible) {
        val kind = ambientFor(art?.style, selection.ambient, motion && guide?.visible != true)
        if (kind == "none") null else com.floe.android.design.FloeAmbient(
            kind, art?.style?.density ?: 2, art?.style?.speed ?: 100, art?.style?.wind ?: 15, dark)
    }
    return remember(selection, chrome, motion, weather) {
        HolidayScene(selection, art, chrome, if (active) ({ replay++ }) else null, motion, weather)
    }
}

/** Draw outside the launcher's rounded clip. No extra layout child or focus target. */
@Composable
internal fun Modifier.holidayOrnament(viewportTop: Float): Modifier {
    val scene = LocalHolidayScene.current ?: return this
    val current = scene.art ?: return this
    val badge = current.badge ?: return this
    val time = scene.chrome?.time ?: return this
    var top by remember { mutableFloatStateOf(Float.NaN) }
    val base = onGloballyPositioned {
        val bounds = it.boundsInWindow()
        top = if (bounds.height >= it.size.height - 1 && bounds.width >= it.size.width - 1) bounds.top else Float.NaN
    }.drawWithContent {
        drawContent()
        val side = (size.minDimension * 0.46f).roundToInt()
        if (side < 1) return@drawWithContent
        val room = if (top.isFinite()) (top - viewportTop).coerceAtLeast(0f) else 0f
        val pose = scenePose(current.style.motion, time.value)
        val cx = size.width * 0.85f
        val cy = maxOf(size.height * 0.15f, side * 0.62f - room) - side * pose.lift
        rotate(pose.degrees, androidx.compose.ui.geometry.Offset(cx, cy)) {
            drawImage(badge,
                dstOffset = IntOffset((cx - side / 2f).roundToInt(), (cy - side / 2f).roundToInt()),
                dstSize = IntSize(side, side))
        }
    }
    val play = scene.play?.takeIf { top.isFinite() } ?: return base
    val description = stringResource(R.string.holiday_replay)
    return base.semantics {
        role = Role.Button
        contentDescription = description
        onClick { play(); true }
    }.pointerInput(play) { detectTapGestures { play() } }
}
