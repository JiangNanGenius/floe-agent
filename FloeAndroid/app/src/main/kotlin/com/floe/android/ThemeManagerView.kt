// SPDX-License-Identifier: MPL-2.0
@file:OptIn(io.github.robinpcrd.cupertino.ExperimentalCupertinoApi::class)

package com.floe.android

import android.provider.OpenableColumns
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.OutlinedTextField
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.floe.android.design.*
import kotlinx.coroutines.*

@Composable
internal fun themeTitle(art: ThemeArt?): String =
    art?.style?.title(LocalConfiguration.current.locales[0].language == "zh")
        ?: stringResource(R.string.appearance_floe)

@Composable
internal fun ThemeSwatch(art: ThemeArt?) {
    val first = art?.style?.let { Color(it.primary) } ?: Floe.colors.accent
    val second = art?.style?.let { Color(it.secondary) } ?: Floe.colors.accentPressed
    Box(Modifier.size(18.dp).clip(CircleShape).background(Brush.linearGradient(listOf(first, second))))
}

@Composable
private fun ScenePreview(art: ThemeArt, animate: Boolean) {
    val time = remember(art, animate) { mutableFloatStateOf(0f) }
    var replay by remember(art, animate) { mutableIntStateOf(0) }
    val interactive = animate && art.style.motion != "none"
    if (interactive) LaunchedEffect(time, replay) { playScene(time, art.style) }
    val dark = Floe.colors.isDark
    val chrome = remember(art, dark, time) { art.chrome(dark, time) }
    val ambient = remember(art, animate, dark) {
        if (animate && art.style.ambient != "none") with(art.style) {
            FloeAmbient(ambient, density, speed, wind, dark)
        } else null
    }
    val tap = if (interactive) Modifier.clickable(onClickLabel = stringResource(R.string.holiday_replay)) {
        replay++
    } else Modifier
    Box(Modifier.fillMaxWidth().height(52.dp).clip(RoundedCornerShape(if (art.style.compact) 8.dp else 18.dp))
        .background(Floe.colors.readingSurface).floeSceneHeader(scene = chrome, intensity = 1f).floeAmbient(ambient, preview = true).then(tap),
        contentAlignment = Alignment.Center) {
        art.badge?.let { Image(it, null, Modifier.size(30.dp)) }
    }
}

private class ThemePreview(val pack: ThemePackage, val art: ThemeArt, val origin: String, val replace: Boolean)

@Composable
internal fun ThemeManagerPage() {
    val scene = LocalHolidayScene.current ?: return
    val selection = scene.selection
    val library = selection.library
    val resolver = LocalContext.current.contentResolver
    val local = stringResource(R.string.appearance_local)
    val scope = rememberCoroutineScope()
    val effectNames = listOf(R.string.ambient_auto, R.string.ambient_none, R.string.ambient_snow,
        R.string.ambient_petals, R.string.ambient_leaves, R.string.ambient_fireflies,
        R.string.ambient_confetti, R.string.ambient_fireworks, R.string.ambient_meteors, R.string.ambient_hearts)
    var choosing by remember { mutableStateOf(false) }
    var request by remember { mutableStateOf<Job?>(null) }
    var preview by remember { mutableStateOf<ThemePreview?>(null) }
    var url by remember { mutableStateOf<String?>(null) }
    var removing by remember { mutableStateOf<ThemeArt?>(null) }
    var error by remember { mutableIntStateOf(0) }
    fun run(failure: Int, block: suspend () -> Unit) {
        request?.cancel()
        error = 0
        request = scope.launch(start = CoroutineStart.LAZY) {
            try { block() }
            catch (e: CancellationException) { throw e }
            catch (_: Exception) { if (isActive) error = failure }
            catch (_: OutOfMemoryError) { if (isActive) error = failure }
            finally { if (isActive) request = null }
        }
        request?.start()
    }
    fun load(origin: String, read: suspend () -> ByteArray) {
        run(R.string.appearance_invalid) {
            preview = withContext(Dispatchers.IO) {
                val pack = parseTheme(read())
                ThemePreview(pack, pack.decode(), origin, selection.store.exists(pack.style.key))
            }
            url = null
        }
    }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        if (uri != null) load(local) {
            require(uri.scheme == "content")
            val name = resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                ?.use { if (it.moveToFirst()) it.getString(0) else null }
            require(name != null && themeFile(name))
            requireNotNull(resolver.openInputStream(uri)).use { it.readTheme() }
        }
    }
    Column(Modifier.padding(horizontal = 16.dp, vertical = 8.dp)) {
        val candidate = preview
        val deletion = removing
        if (choosing) {
            FloeSettingsSectionCard(stringResource(R.string.appearance_effects)) {
                ambientKeys.forEachIndexed { i, key ->
                    val current = selection.ambient == key
                    FloeActionRow(stringResource(effectNames[i]),
                        onClick = { selection.chooseAmbient(key); choosing = false },
                        modifier = Modifier.semantics { selected = current },
                        trailing = { if (current) IconGlyph(FloeIcons.Checkmark, Floe.colors.accent, 18.dp) })
                }
                FloeActionRow(stringResource(R.string.appearance_cancel), onClick = { choosing = false })
            }
            return@Column
        }
        if (error != 0) FloeText(stringResource(error), color = Floe.colors.secondaryLabel)
        if (request != null || candidate != null || url != null || deletion != null) {
            FloeSettingsSectionCard(null) {
                when {
                    request != null -> FloeSectionRow(title = { FloeText(stringResource(R.string.appearance_reading)) })
                    candidate != null -> {
                        FloeSectionRow(title = {
                            Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                    ThemeSwatch(candidate.art)
                                    FloeText(themeTitle(candidate.art))
                                }
                                ScenePreview(candidate.art, scene.allowMotion)
                                FloeText(listOfNotNull(candidate.pack.style.author, candidate.pack.style.key.removePrefix("user:"), candidate.origin).joinToString(" · "),
                                    style = Floe.typography.metadata, color = Floe.colors.secondaryLabel)
                            }
                        })
                        FloeActionRow(stringResource(if (candidate.replace) R.string.appearance_replace else R.string.appearance_apply),
                            onClick = {
                                run(R.string.appearance_failed) {
                                    selection.store.publish(candidate.pack, candidate.replace)
                                    selection.publish(candidate.art)
                                    preview = null
                                }
                            })
                    }
                    deletion != null -> {
                        FloeSectionRow(title = { FloeText(stringResource(R.string.appearance_remove_confirm, themeTitle(deletion))) })
                        FloeActionRow(stringResource(R.string.appearance_remove), onClick = {
                            run(R.string.appearance_failed) { selection.remove(deletion.style.key); removing = null }
                        })
                    }
                    else -> {
                        FloeSectionRow(title = {
                            OutlinedTextField(
                                value = url.orEmpty(), onValueChange = { url = it; error = 0 },
                                label = { FloeText(stringResource(R.string.appearance_link)) },
                                singleLine = true, modifier = Modifier.fillMaxWidth(),
                            )
                        })
                        FloeActionRow(stringResource(R.string.appearance_preview), enabled = !url.isNullOrBlank(), onClick = {
                            val address = url.orEmpty()
                            load(address) { fetchPublicTheme(address) }
                        })
                    }
                }
                FloeActionRow(stringResource(R.string.appearance_cancel), onClick = {
                    request?.cancel()
                    request = null
                    preview = null
                    url = null
                    removing = null
                    error = 0
                })
            }
            return@Column
        }

        FloeSettingsSectionCard(stringResource(R.string.appearance_now)) {
            FloeSectionRow(leading = { ThemeSwatch(scene.art) }, title = { FloeText(themeTitle(scene.art)) })
            FloeSwitchRow(stringResource(R.string.holiday_effects), selection.automatic, selection::toggle)
            FloeActionRow(stringResource(R.string.appearance_effects), onClick = { choosing = true },
                trailing = {
                    FloeText(stringResource(effectNames[ambientKeys.indexOf(selection.ambient)]),
                        style = Floe.typography.metadata, color = Floe.colors.secondaryLabel)
                    IconGlyph(FloeIcons.ChevronForward, Floe.colors.tertiaryLabel, 14.dp)
                })
        }
        FloeSettingsSectionCard(null) {
            FloeActionRow(stringResource(R.string.appearance_import), onClick = {
                error = 0
                try { picker.launch(arrayOf("*/*")) }
                catch (_: Exception) { error = R.string.appearance_invalid }
            })
            FloeActionRow(stringResource(R.string.appearance_github), onClick = { error = 0; url = "" })
        }
        FloeSettingsSectionCard(stringResource(R.string.appearance_daily)) {
            val daily = library?.daily.orEmpty()
            val chosen = daily.find { it.style.key == selection.daily }
            for (art in listOf(null) + daily) {
                val isSelected = chosen == art
                FloeSectionRow(
                    modifier = Modifier.semantics { selected = isSelected },
                    onClick = { selection.select(art?.style?.key ?: ORIGINAL, scene.art?.style?.seasonal == true) },
                    title = {
                        Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                ThemeSwatch(art)
                                FloeText(themeTitle(art), modifier = Modifier.weight(1f), maxLines = 2, overflow = TextOverflow.Ellipsis)
                                if (isSelected) IconGlyph(FloeIcons.Checkmark, Floe.colors.accent, 18.dp)
                            }
                            if (art != null) ScenePreview(art, false)
                        }
                    },
                    trailing = if (art != null && art.style.slot == null) ({
                        FloeToolbarIconButton(FloeIcons.Trash, stringResource(R.string.appearance_remove), { removing = art })
                    }) else null,
                )
            }
        }
    }
}
