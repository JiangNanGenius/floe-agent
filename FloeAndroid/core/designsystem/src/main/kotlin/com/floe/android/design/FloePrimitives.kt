// SPDX-License-Identifier: MPL-2.0
@file:OptIn(ExperimentalCupertinoApi::class)

package com.floe.android.design

import androidx.compose.animation.core.LinearOutSlowInEasing
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.HorizontalDivider
import androidx.compose.runtime.Composable
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.disabled
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import io.github.robinpcrd.cupertino.CupertinoAlertDialog
import io.github.robinpcrd.cupertino.CupertinoButton
import io.github.robinpcrd.cupertino.CupertinoCheckBox
import io.github.robinpcrd.cupertino.CupertinoSegmentedControl
import io.github.robinpcrd.cupertino.CupertinoSegmentedControlTab
import io.github.robinpcrd.cupertino.CupertinoSwitch
import io.github.robinpcrd.cupertino.ExperimentalCupertinoApi
import io.github.robinpcrd.cupertino.cancel
import io.github.robinpcrd.cupertino.default
import io.github.robinpcrd.cupertino.CupertinoButtonDefaults
import io.github.robinpcrd.cupertino.section.SectionItem
import io.github.robinpcrd.cupertino.section.SectionStyle
import io.github.robinpcrd.cupertino.section.rememberSectionState
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.TextStyle
import androidx.compose.material3.Text
import androidx.compose.foundation.border

/** iOS List capsule-selection styles observed in the reference captures. */
enum class FloeSelectionStyle { BLUE, GRAY, NONE }

@Composable
fun FloeText(
    text: String,
    modifier: Modifier = Modifier,
    style: TextStyle = Floe.typography.body,
    color: Color = Floe.colors.label,
    maxLines: Int = Int.MAX_VALUE,
    overflow: TextOverflow = TextOverflow.Clip,
) = Text(text = text, modifier = modifier, style = style, color = color, maxLines = maxLines, overflow = overflow)

/** Hairline separator (iOS .separator semantics). */
@Composable
fun FloeDivider(modifier: Modifier = Modifier, color: Color = Floe.colors.separator, thickness: Dp = 0.5.dp) {
    HorizontalDivider(modifier = modifier, thickness = thickness, color = color)
}

@Composable
fun FloeVerticalDivider(modifier: Modifier = Modifier, color: Color = Floe.colors.separator) {
    Box(modifier.fillMaxHeight().width(0.5.dp).background(color))
}

/**
 * Round chrome control button (toolbar circles, composer send/mic): 44dp
 * visual circle inside an explicit ≥48dp clickable and semantics box.
 * The whole box is the actual target; the inner circle only draws (finish
 * review F05). Disabled buttons keep their semantics but no click handler.
 */
@Composable
fun FloeCircleButton(
    icon: ImageVector,
    contentDescription: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    visualSize: Dp = FloeLayout.ToolbarButtonSize,
    iconSize: Dp = 22.dp,
    background: Color = Floe.colors.chromeSurface,
    tint: Color = if (enabled) Floe.colors.label else Floe.colors.tertiaryLabel,
    hairline: Boolean = false,
    /** Opt into the shared Haze chrome material; null keeps the opaque circle. */
    materialLevel: FloeMaterialLevel? = null,
) {
    Box(
        modifier = modifier
            .heightIn(min = FloeLayout.MinimumTarget)
            .widthIn(min = FloeLayout.MinimumTarget)
            .clickable(enabled = enabled, role = Role.Button, onClick = onClick)
            .semantics {
                this.contentDescription = contentDescription
                if (!enabled) disabled()
            },
        contentAlignment = Alignment.Center,
    ) {
        Box(
            modifier = Modifier
                .size(visualSize)
                .then(
                    if (materialLevel != null && enabled) {
                        Modifier.floeMaterialSurface(
                            level = materialLevel,
                            shape = CircleShape,
                            fallbackColor = background,
                        )
                    } else {
                        Modifier
                            .clip(CircleShape)
                            .background(if (enabled) background else background.copy(alpha = 0.6f))
                    }
                )
                .then(if (hairline) Modifier.border(0.5.dp, Floe.colors.chromeHairline, CircleShape) else Modifier),
            contentAlignment = Alignment.Center,
        ) {
            IconGlyph(icon, navigationInk(icon, tint, enabled), iconSize)
        }
    }
}

/**
 * Compact iOS navigation-bar glyph button: no permanent circle or pill, a
 * 17dp licensed-role glyph centred in the real 48dp Android target. This is
 * the shared control for toolbar action groups (the document/media header can
 * have six visible actions); the previous default [FloeCircleButton] made
 * each one a 44dp circle and read as a row of oversized pills.
 */
@Composable
fun FloeToolbarIconButton(
    icon: ImageVector,
    contentDescription: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    tint: Color = if (enabled) Floe.colors.label else Floe.colors.tertiaryLabel,
    iconSize: Dp = FloeLayout.ToolbarCompactIconSize,
    materialLevel: FloeMaterialLevel? = null,
) {
    Box(
        modifier = modifier
            .heightIn(min = FloeLayout.MinimumTarget)
            .widthIn(min = FloeLayout.MinimumTarget)
            .clickable(enabled = enabled, role = Role.Button, onClick = onClick)
            .semantics {
                this.contentDescription = contentDescription
                if (!enabled) disabled()
            },
        contentAlignment = Alignment.Center,
    ) {
        if (materialLevel != null && enabled) {
            Box(
                modifier = Modifier
                    .size(FloeLayout.ToolbarCompactVisualSize)
                    .floeMaterialSurface(
                        level = materialLevel,
                        shape = CircleShape,
                        fallbackColor = Floe.colors.chromeSurface,
                    ),
                contentAlignment = Alignment.Center,
            ) {
                IconGlyph(icon, navigationInk(icon, tint, enabled), iconSize)
            }
        } else {
            IconGlyph(icon, navigationInk(icon, tint, enabled), iconSize)
        }
    }
}

@Composable
fun IconGlyph(
    icon: ImageVector,
    tint: Color,
    size: Dp = FloeLayout.SidebarRowIconSize,
) {
    androidx.compose.foundation.Image(
        imageVector = icon,
        contentDescription = null,
        colorFilter = androidx.compose.ui.graphics.ColorFilter.tint(tint),
        modifier = Modifier.size(size),
    )
}

/**
 * Inline toolbar (iOS navigation bar): title plus leading/trailing slots.
 *
 * The title keeps its normal centred position where it fits and is clamped
 * into the measured free span otherwise, ellipsized only at that span's
 * width. The old fixed 96dp inset ignored wider real groups; widths now come
 * from the measured groups, not device pixels, so no accessory is covered.
 * Short and static toolbars keep their existing centred look.
 */
@Composable
fun FloeToolbar(
    title: String,
    modifier: Modifier = Modifier,
    navigation: (@Composable RowScope.() -> Unit)? = null,
    actions: (@Composable RowScope.() -> Unit)? = null,
    background: Color = Color.Transparent,
    showHairline: Boolean = false,
    materialLevel: FloeMaterialLevel? = null,
) {
    val wings = androidx.compose.runtime.remember { androidx.compose.runtime.mutableStateOf<SceneWings?>(null) }
    Column(
        modifier = if (materialLevel != null) {
            modifier.floeMaterialSurface(
                level = materialLevel,
                fallbackColor = background,
            )
        } else {
            modifier.background(background)
        },
    ) {
        Layout(
            modifier = Modifier
                .fillMaxWidth()
                .height(FloeLayout.ToolbarHeight)
                .floeSceneHeader(wings = wings),
            content = {
                if (navigation != null) {
                    Row(
                        modifier = Modifier.padding(start = 8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        content = navigation,
                    )
                } else {
                    Spacer(Modifier)
                }
                FloeText(
                    text = title,
                    style = Floe.typography.toolbarTitle,
                    color = Floe.colors.label,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                if (actions != null) {
                    Row(
                        modifier = Modifier.padding(end = 8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        content = actions,
                    )
                } else {
                    Spacer(Modifier)
                }
            },
        ) { measurables, constraints ->
            val sideConstraints = constraints.copy(minWidth = 0, minHeight = 0)
            val navigationPlaceable = measurables[0].measure(sideConstraints)
            val actionsPlaceable = measurables[2].measure(sideConstraints)
            val gap = 8.dp.roundToPx()
            // Keep the 8dp chrome margin when there is no leading control;
            // otherwise the title starts just after the measured leading row.
            val leadingInset = maxOf(navigationPlaceable.width, gap)
            val trailingInset = maxOf(actionsPlaceable.width, gap)
            val freeStart = leadingInset + gap
            val freeEnd = (constraints.maxWidth - trailingInset - gap)
                .coerceAtLeast(freeStart)
            val freeWidth = (freeEnd - freeStart).coerceAtLeast(0)
            val titlePlaceable = measurables[1].measure(
                sideConstraints.copy(maxWidth = freeWidth),
            )
            // Keep the normal centre, clamped into the measured free span:
            // a medium title shifts only as far as needed, and a fully
            // ellipsized title lands at freeStart. The maxWidth above already
            // guarantees the title cannot reach either accessory group.
            val centeredX = (constraints.maxWidth - titlePlaceable.width) / 2
            val maxTitleX = (freeEnd - titlePlaceable.width).coerceAtLeast(freeStart)
            val titleX = centeredX.coerceIn(freeStart, maxTitleX)
            val left = freeStart.toFloat()
            val right = freeEnd.toFloat()
            val end = (titleX + titlePlaceable.width).toFloat()
            val width = constraints.maxWidth.toFloat()
            wings.value = if (layoutDirection == androidx.compose.ui.unit.LayoutDirection.Ltr)
                SceneWings(left, titleX - gap.toFloat(), end + gap, right)
            else SceneWings(width - right, width - end - gap, width - titleX + gap, width - left)
            layout(constraints.maxWidth, constraints.maxHeight) {
                // placeRelative mirrors the old CenterStart/CenterEnd Box
                // alignment in RTL without a second geometry branch.
                navigationPlaceable.placeRelative(
                    0,
                    (constraints.maxHeight - navigationPlaceable.height) / 2,
                )
                titlePlaceable.placeRelative(
                    titleX,
                    (constraints.maxHeight - titlePlaceable.height) / 2,
                )
                actionsPlaceable.placeRelative(
                    constraints.maxWidth - actionsPlaceable.width,
                    (constraints.maxHeight - actionsPlaceable.height) / 2,
                )
            }
        }
        if (showHairline) FloeDivider()
    }
}

/**
 * Sidebar navigation row with iOS capsule selection:
 * blue capsule (accent) or gray focus capsule, 24dp outline glyph, one-line title.
 *
 * [labelMaxLines] lets dense phone surfaces (compact history rows) pin the
 * label to a single ellipsized line; the full string stays in the text
 * semantics, so accessibility and open-title recovery are unchanged. The
 * 48dp target floor and capsule geometry are independent of the line count.
 */
@Composable
fun FloeSidebarRow(
    icon: ImageVector,
    label: String,
    selected: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    selectionStyle: FloeSelectionStyle = FloeSelectionStyle.BLUE,
    trailing: (@Composable RowScope.() -> Unit)? = null,
    leadingTintUnselected: Color = Floe.colors.accent,
    labelMaxLines: Int = 2,
) {
    val style = if (selected) selectionStyle else FloeSelectionStyle.NONE
    val compact = LocalFloeCompactSettings.current
    val scene = LocalFloeScene.current
    val outline = selected && scene?.outline == true && style != FloeSelectionStyle.NONE
    val capsule = if (scene?.compact == true) RoundedCornerShape(8.dp) else FloeLayout.SidebarSelectionShape
    val container: Color = if (outline) Color.Transparent else when (style) {
        FloeSelectionStyle.BLUE -> scene?.accent ?: Floe.colors.accent
        FloeSelectionStyle.GRAY -> scene?.accent?.copy(alpha = 0.14f) ?: Floe.colors.fillTertiary
        FloeSelectionStyle.NONE -> Color.Transparent
    }
    val iconTint = when {
        outline -> scene!!.accent
        style == FloeSelectionStyle.BLUE -> scene?.onAccent ?: Color.White
        leadingTintUnselected == Floe.colors.accent -> scene?.accent ?: leadingTintUnselected
        else -> leadingTintUnselected
    }
    val labelColor = if (!outline && style == FloeSelectionStyle.BLUE) scene?.onAccent ?: Color.White else Floe.colors.label
    Row(
        modifier = modifier
            .fillMaxWidth()
            .heightIn(min = FloeLayout.SidebarRowHeight)
            .padding(horizontal = if (compact) 0.dp else 8.dp, vertical = if (compact) 0.dp else 3.dp)
            .clip(capsule)
            .then(if (outline) Modifier.border(1.dp, scene!!.accent, capsule) else Modifier)
            .background(container)
            .clickable(onClick = onClick)
            .padding(horizontal = if (compact) 8.dp else 10.dp, vertical = if (compact) 2.dp else 8.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(if (compact) 8.dp else 10.dp),
    ) {
        IconGlyph(icon, iconTint, if (compact) 18.dp else FloeLayout.SidebarRowIconSize)
        FloeText(
            text = label,
            style = Floe.typography.body,
            color = labelColor,
            maxLines = labelMaxLines,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f),
        )
        trailing?.invoke(this)
    }
}

/** Section header on the sidebar plane (工作区 / 聊天). */
@Composable
fun FloeSectionHeader(title: String, modifier: Modifier = Modifier) {
    val compact = LocalFloeCompactSettings.current
    FloeText(
        text = title,
        modifier = modifier.padding(
            start = 20.dp,
            end = 16.dp,
            // Compact chrome (phone sidebar / compact settings) keeps the
            // 13sp group-header role but halves the iPad's generous 18dp
            // top gap so more rows reach the first viewport; the 48dp row
            // floor below is untouched.
            top = if (compact) 8.dp else 18.dp,
            bottom = if (compact) 2.dp else FloeLayout.SectionHeaderVPadding,
        ),
        style = Floe.typography.groupHeader,
        color = Floe.colors.secondaryLabel,
    )
}

/** Workspace disclosure row component (filled data arrives with the runtime; preview uses labelled fixtures). */
@Composable
fun FloeWorkspaceRow(
    name: String,
    expanded: Boolean,
    selected: Boolean,
    onOpen: () -> Unit,
    onToggleExpanded: () -> Unit,
    onAdd: () -> Unit,
    addContentDescription: String,
    modifier: Modifier = Modifier,
) {
    Row(
        modifier = modifier
            .fillMaxWidth()
            .heightIn(min = FloeLayout.SidebarRowHeight)
            .padding(horizontal = 8.dp, vertical = 3.dp)
            .clip(FloeLayout.SidebarSelectionShape)
            .background(if (selected) Floe.colors.fillTertiary else Color.Transparent)
            .clickable(onClick = onOpen)
            .padding(horizontal = 10.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        IconGlyph(FloeIcons.Folder, Floe.colors.accent)
        FloeText(name, style = Floe.typography.body, maxLines = 2, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
        Box(
            modifier = Modifier
                .size(FloeLayout.MinimumTarget)
                .clickable(onClick = onAdd)
                .semantics { contentDescription = addContentDescription },
            contentAlignment = Alignment.Center,
        ) { IconGlyph(FloeIcons.Plus, Floe.colors.accent, 20.dp) }
        Box(
            modifier = Modifier
                .size(FloeLayout.MinimumTarget)
                .clickable(onClick = onToggleExpanded)
                .semantics { contentDescription = if (expanded) "Collapse" else "Expand" },
            contentAlignment = Alignment.Center,
        ) { IconGlyph(if (expanded) FloeIcons.ChevronDown else FloeIcons.ChevronForward, Floe.colors.secondaryLabel, 16.dp) }
    }
}

/** Conversation row component (sidebar; selection capsule mirrors iOS List). */
@Composable
fun FloeConversationRow(
    title: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    selected: Boolean = false,
    activityBadge: (@Composable () -> Unit)? = null,
    selectionStyle: FloeSelectionStyle = FloeSelectionStyle.GRAY,
    maxLines: Int = 2,
) {
    FloeSidebarRow(
        icon = FloeIcons.Bubble,
        label = title,
        selected = selected,
        onClick = onClick,
        modifier = modifier,
        selectionStyle = selectionStyle,
        labelMaxLines = maxLines,
        trailing = activityBadge?.let { badge -> { androidx.compose.foundation.layout.Box(contentAlignment = Alignment.Center) { badge() } } },
    )
}

/** ContentUnavailableView analog: honest empty/unavailable surface. */
@Composable
fun FloeUnavailableView(
    icon: ImageVector,
    title: String,
    description: String,
    modifier: Modifier = Modifier,
    action: (@Composable () -> Unit)? = null,
) {
    Column(
        modifier = modifier.fillMaxSize().padding(24.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center,
    ) {
        Box(
            modifier = Modifier
                .size(64.dp)
                .clip(CircleShape)
                .background(Floe.colors.fillTertiary),
            contentAlignment = Alignment.Center,
        ) { IconGlyph(icon, Floe.colors.secondaryLabel, 30.dp) }
        Spacer(Modifier.height(14.dp))
        FloeText(title, style = Floe.typography.section, color = Floe.colors.label)
        Spacer(Modifier.height(6.dp))
        FloeText(
            description,
            style = Floe.typography.metadata,
            color = Floe.colors.secondaryLabel,
            modifier = Modifier.widthIn(max = 340.dp),
        )
        if (action != null) {
            Spacer(Modifier.height(18.dp))
            action()
        }
    }
}

/**
 * Grouped white card section on the settings plane (Cupertino inset-grouped).
 *
 * [caption] renders through the section's own caption slot BELOW the card,
 * mirroring the iOS grouped-list footer (18dp leading, 6dp vertical). Use it
 * for group-level explanations instead of a dedicated card row: every
 * SectionItem cell carries a library 45dp minimum plus our 48dp interactive
 * floor, so explanatory text parked in its own cell wastes a full touch row
 * for two to four glyph lines. The caption is plain reading text — never a
 * control, never a touch target.
 */
@Composable
fun FloeSettingsSectionCard(
    title: String?,
    modifier: Modifier = Modifier,
    caption: (@Composable () -> Unit)? = null,
    content: @Composable io.github.robinpcrd.cupertino.section.SectionScope.() -> Unit,
) {
    val compact = LocalFloeCompactSettings.current
    io.github.robinpcrd.cupertino.section.CupertinoSection(
        modifier = modifier.fillMaxWidth(),
        style = SectionStyle.InsetGrouped,
        state = rememberSectionState(canCollapse = false),
        contentPadding = if (compact) PaddingValues(vertical = 2.dp)
            else io.github.robinpcrd.cupertino.section.CupertinoSectionDefaults.paddingValues(SectionStyle.InsetGrouped, true),
        title = title?.let { t -> { FloeText(t, style = Floe.typography.groupHeader, color = Floe.colors.secondaryLabel) } },
        caption = caption,
        content = content,
    )
}

@Composable
fun io.github.robinpcrd.cupertino.section.SectionScope.FloeSwitchRow(
    title: String,
    checked: Boolean,
    onCheckedChange: (Boolean) -> Unit,
    caption: String? = null,
) {
    SectionItem(
        paddingValues = floeSettingsRowPadding(),
        // Native settings semantics: the whole row toggles (Android
        // SwitchPreference / iOS cell parity). Before this, only the switch
        // itself responded and tapping the title silently did nothing — the
        // G04-R2 provider HTTP opt-in trap. The switch keeps its own hit
        // target; the row modifier does not add a second state change per
        // tap because child pointer input consumes the event first.
        modifier = Modifier.toggleable(
            value = checked,
            role = Role.Switch,
            onValueChange = onCheckedChange,
        ),
        title = {
            Column {
                FloeText(title, style = Floe.typography.body)
                if (caption != null) FloeText(caption, style = Floe.typography.metadata, color = Floe.colors.secondaryLabel)
            }
        },
        trailingContent = {
            FloeInlineSwitch(
                checked = checked,
                onCheckedChange = onCheckedChange,
                description = title,
                modifier = Modifier.clearAndSetSemantics { },
            )
        },
    )
}

@Composable
fun io.github.robinpcrd.cupertino.section.SectionScope.FloeValueRow(title: String, value: String, onClick: (() -> Unit)? = null) {
    val compact = LocalFloeCompactSettings.current
    SectionItem(
        paddingValues = floeSettingsRowPadding(),
        modifier = if (onClick != null) Modifier.clickable(onClick = onClick) else Modifier,
        title = {
            if (compact) {
                // The native trailing slot measures its value first. A long
                // model name could leave only a few glyphs for the label.
                // Share the available row width on phones; full strings
                // remain in semantics and the chooser, with honest sp scaling.
                Row(
                    modifier = Modifier.fillMaxWidth()
                        .heightIn(min = FloeLayout.MinimumTarget)
                        .semantics { contentDescription = "$title: $value" },
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    FloeText(title, style = Floe.typography.body, modifier = Modifier.weight(1f))
                    FloeText(
                        value,
                        style = Floe.typography.metadata.copy(textAlign = TextAlign.End),
                        color = Floe.colors.secondaryLabel,
                        modifier = Modifier.weight(1f),
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                    )
                    if (onClick != null) IconGlyph(FloeIcons.ChevronForward, Floe.colors.tertiaryLabel, 14.dp)
                }
            } else FloeText(title, style = Floe.typography.body)
        },
        trailingContent = {
            if (!compact) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    FloeText(value, style = Floe.typography.metadata, color = Floe.colors.secondaryLabel)
                    if (onClick != null) IconGlyph(FloeIcons.ChevronForward, Floe.colors.tertiaryLabel, 14.dp)
                }
            }
        },
    )
}

/** Cupertino segmented control with the Floe 48dp floor. */
@Composable
fun FloeSegmented(
    options: List<String>,
    selectedIndex: Int,
    onSelect: (Int) -> Unit,
    modifier: Modifier = Modifier,
) {
    CupertinoSegmentedControl(
        selectedTabIndex = selectedIndex,
        modifier = modifier
            .fillMaxWidth()
            .heightIn(min = 44.dp),
        tabs = {
            options.forEachIndexed { index, title ->
                CupertinoSegmentedControlTab(
                    onClick = { onSelect(index) },
                    isSelected = index == selectedIndex,
                ) {
                    FloeText(
                        title,
                        style = Floe.typography.metadata,
                        color = if (index == selectedIndex) Floe.colors.label else Floe.colors.secondaryLabel,
                        modifier = Modifier.padding(horizontal = 10.dp, vertical = 10.dp),
                    )
                }
            }
        },
    )
}

/**
 * Independent 48dp selection slot (finish review F06). The wrapper owns the
 * full toggleable target; the Cupertino checkbox only draws its 24dp glyph
 * centred and inert inside it, so a tool card can place the slot as a sibling
 * of — never inside — the expander row. No row padding or label is forced into
 * the target.
 */
@Composable
fun FloeSelectionSlot(
    checked: Boolean,
    onCheckedChange: (Boolean) -> Unit,
    modifier: Modifier = Modifier,
    description: String? = null,
) {
    // CupertinoCheckBox pads 4dp inside its toggleable, so its own footprint is
    // 40dp even when given 48dp. The wrapper owns the 48dp toggleable target;
    // the Cupertino box is rendered non-interactive at its centred glyph size.
    Box(
        modifier = modifier
            .size(FloeLayout.MinimumTarget)
            .toggleable(
                value = checked,
                role = Role.Checkbox,
                onValueChange = onCheckedChange,
            )
            .then(
                description?.let { label ->
                    Modifier.semantics { contentDescription = label }
                } ?: Modifier
            ),
        contentAlignment = Alignment.Center,
    ) {
        CupertinoCheckBox(checked = checked, onCheckedChange = null)
    }
}

/** Explicit Cupertino checkbox wrapper for the sample selection controls. */
@Composable
fun FloeCheckboxRow(
    label: String,
    checked: Boolean,
    onCheckedChange: (Boolean) -> Unit,
    modifier: Modifier = Modifier,
) {
    Row(
        modifier = modifier
            .fillMaxWidth()
            .heightIn(min = FloeLayout.MinimumTarget)
            .clickable { onCheckedChange(!checked) }
            .padding(horizontal = 12.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        CupertinoCheckBox(checked = checked, onCheckedChange = onCheckedChange)
        FloeText(label, style = Floe.typography.body)
    }
}

/** borderedProminent-style action (unauthenticated retry / setup affordances). */
@Composable
fun FloePrimaryAction(label: String, onClick: () -> Unit, modifier: Modifier = Modifier, enabled: Boolean = true) {
    CupertinoButton(
        onClick = onClick,
        modifier = modifier.heightIn(min = FloeLayout.MinimumTarget),
        enabled = enabled,
        colors = CupertinoButtonDefaults.filledButtonColors(
            contentColor = Color.White,
            containerColor = Floe.colors.accent,
            disabledContentColor = Color.White.copy(alpha = 0.6f),
            disabledContainerColor = Floe.colors.accent.copy(alpha = 0.45f),
        ),
        shape = RoundedCornerShape(12.dp),
    ) {
        FloeText(label, style = Floe.typography.bodyEmphasized, color = Color.White)
    }
}

/** Cupertino alert with Floe copy for honest availability explanations. */
@Composable
fun FloeInfoDialog(
    title: String,
    message: String,
    confirmLabel: String,
    onDismiss: () -> Unit,
) {
    CupertinoAlertDialog(
        onDismissRequest = onDismiss,
        title = { FloeText(title, style = Floe.typography.section) },
        message = { FloeText(message, style = Floe.typography.metadata, color = Floe.colors.secondaryLabel) },
        buttons = {
            default(onClick = onDismiss) { FloeText(confirmLabel, style = Floe.typography.bodyEmphasized, color = Floe.colors.accent) }
        },
    )
}

@Composable
fun FloeColumnScroll(modifier: Modifier = Modifier, content: @Composable ColumnScope.() -> Unit) {
    Column(modifier = modifier.verticalScroll(rememberScrollState()), content = content)
}

@Composable
private fun navigationInk(icon: ImageVector, normal: Color, enabled: Boolean): Color {
    val accent = LocalFloeScene.current?.accent ?: return normal
    if (!enabled || (normal != Floe.colors.label && normal != Floe.colors.accent)) return normal
    return when (icon) {
        FloeIcons.Magnifier, FloeIcons.Ellipsis, FloeIcons.Folder, FloeIcons.SidebarToggle,
        FloeIcons.SidebarTrailing, FloeIcons.Gearshape, FloeIcons.Expand, FloeIcons.NewTask,
        FloeIcons.Paperclip -> accent
        else -> normal
    }
}
