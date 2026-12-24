// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import com.floe.android.design.floeAmbient

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.floe.android.design.Floe
import com.floe.android.design.FloeConversationRow
import com.floe.android.design.FloeDivider
import com.floe.android.design.FloeIcons
import com.floe.android.design.FloeLayout
import com.floe.android.design.FloeSelectionStyle
import com.floe.android.design.FloeSectionHeader
import com.floe.android.design.FloeSettingsContentDensity
import com.floe.android.design.FloeSidebarRow
import com.floe.android.design.FloeText
import com.floe.android.design.FloeCircleButton
import com.floe.android.design.MoreDestination
import com.floe.android.design.SidebarSelection
import com.floe.android.design.WorkbenchSelection
import com.floe.android.design.fixedSidebarRoutes

/**
 * Shared sidebar body (persistent column and compact drawer render the same
 * structure, like iOS projects one column into two idioms). Fixed routes in
 * the locked order, then the chat section. Without a runtime host (G01 /
 * preview) the section stays an honest empty and never invents a device
 * history; with the host it renders the REAL produced history rows (the
 * same `conversation.list` wire the Task Center consumes) under the same
 * serial selection path.
 *
 * Compact windows (the phone drawer) opt into the shared compact chrome:
 * one-step-smaller type roles and glyphs, tighter section-header padding,
 * single-line ellipsized history titles (full text stays in semantics), and
 * a larger recent-history window — materially more rows in the first
 * viewport. The persistent tablet column keeps the roomier iPad metrics.
 */
@Composable
fun FloeSidebar(
    selection: SidebarSelection,
    onSelect: (SidebarSelection) -> Unit,
    onOpenSettings: () -> Unit,
    onCollapseRequested: (() -> Unit)?,
    modifier: Modifier = Modifier,
    runtimeHost: com.floe.android.host.RuntimeHost? = null,
    onOpenDocument: (() -> Unit)? = null,
) {
    val newTaskKey = SidebarSelection.Workbench(WorkbenchSelection.NEW_TASK)
    val overviewKey = SidebarSelection.Workbench(WorkbenchSelection.OVERVIEW)
    val configuration = LocalConfiguration.current
    val compact = FloeLayout.usesCompactNavigation(
        configuration.screenWidthDp.toFloat(),
        configuration.smallestScreenWidthDp.toFloat(),
    )
    FloeSettingsContentDensity(compact) {
    Column(
        modifier = modifier
            .fillMaxSize()
            .background(Floe.colors.sidebarSurface)
            .background(com.floe.android.design.LocalFloeScene.current?.let {
                it.primary.copy(alpha = it.wash * .68f)
            } ?: androidx.compose.ui.graphics.Color.Transparent)
            .floeAmbient(gutter = 9f),
    ) {
        // Sidebar toolbar: "Floe Agent" centered + round collapse control.
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .height(FloeLayout.ToolbarHeight),
            contentAlignment = Alignment.Center,
        ) {
            FloeText(
                stringResource(R.string.brand_shell_title),
                style = Floe.typography.toolbarTitle,
            )
            if (onOpenDocument != null) {
                FloeCircleButton(
                    icon = FloeIcons.Folder,
                    contentDescription = stringResource(R.string.office_open_document),
                    onClick = onOpenDocument,
                    visualSize = if (compact) 34.dp else 38.dp,
                    iconSize = if (compact) 18.dp else 20.dp,
                    modifier = Modifier.align(Alignment.CenterStart).padding(start = 10.dp),
                )
            }
            if (onCollapseRequested != null) {
                com.floe.android.design.FloeCircleButton(
                    icon = FloeIcons.SidebarToggle,
                    contentDescription = stringResource(R.string.collapse_task_list),
                    onClick = onCollapseRequested,
                    visualSize = if (compact) 34.dp else 38.dp,
                    iconSize = if (compact) 18.dp else 20.dp,
                    modifier = Modifier.align(Alignment.CenterEnd).padding(end = 10.dp),
                )
            }
        }
        Column(
            Modifier
                .weight(1f)
                .verticalScroll(rememberScrollState())
                .padding(bottom = 8.dp),
        ) {
            Spacer(Modifier.height(6.dp))
            FloeSidebarRow(
                icon = FloeIcons.NewTask,
                label = stringResource(R.string.new_task),
                selected = selection == newTaskKey,
                onClick = { onSelect(newTaskKey) },
                selectionStyle = FloeSelectionStyle.BLUE,
                modifier = Modifier.padding(horizontal = 12.dp),
            )
            FloeSidebarRow(
                icon = FloeIcons.Checklist,
                label = stringResource(R.string.task_center),
                selected = selection == overviewKey,
                onClick = { onSelect(overviewKey) },
                selectionStyle = FloeSelectionStyle.GRAY,
                modifier = Modifier.padding(horizontal = 12.dp),
            )
            FloeSidebarRow(
                icon = FloeIcons.Compass,
                label = stringResource(R.string.space_title),
                selected = selection is SidebarSelection.Space ||
                    selection == SidebarSelection.More(MoreDestination.NOTES),
                onClick = { onSelect(SidebarSelection.Space) },
                selectionStyle = FloeSelectionStyle.GRAY,
                modifier = Modifier.padding(horizontal = 12.dp),
            )
            FloeSidebarRow(
                icon = FloeIcons.Creative,
                label = stringResource(R.string.creative),
                selected = selection == SidebarSelection.More(MoreDestination.CREATIVE),
                onClick = { onSelect(SidebarSelection.More(MoreDestination.CREATIVE)) },
                selectionStyle = FloeSelectionStyle.GRAY,
                modifier = Modifier.padding(horizontal = 12.dp),
            )
            FloeSidebarRow(
                icon = FloeIcons.Puzzle,
                label = stringResource(R.string.plugins),
                selected = selection == SidebarSelection.More(MoreDestination.SKILLS),
                onClick = { onSelect(SidebarSelection.More(MoreDestination.SKILLS)) },
                selectionStyle = FloeSelectionStyle.GRAY,
                modifier = Modifier.padding(horizontal = 12.dp),
            )

            FloeSectionHeader(stringResource(R.string.projects))
            val defaultProjectName = stringResource(R.string.project_default_name)
            val projectState = if (runtimeHost == null) {
                null
            } else {
                val observed by runtimeHost.projects.state.collectAsState()
                observed
            }
            if (runtimeHost == null) {
                FloeText(
                    stringResource(R.string.no_projects_yet),
                    style = Floe.typography.metadata,
                    color = Floe.colors.secondaryLabel,
                    modifier = Modifier.padding(start = 20.dp, end = 16.dp, bottom = 4.dp),
                )
            } else {
                val projects = projectState?.projects.orEmpty()
                if (projects.isEmpty()) {
                    FloeText(
                        if (projectState?.errorCode != null) {
                            stringResource(R.string.project_unavailable)
                        } else {
                            stringResource(R.string.no_projects_yet)
                        },
                        style = Floe.typography.metadata,
                        color = Floe.colors.secondaryLabel,
                        modifier = Modifier.padding(start = 20.dp, end = 16.dp, bottom = 4.dp),
                    )
                } else {
                    projects.forEach { project ->
                        FloeSidebarRow(
                            icon = FloeIcons.Folder,
                            label = project.name,
                            selected = selection is SidebarSelection.Workspace &&
                                selection.workspaceId == project.id,
                            onClick = {
                                runtimeHost.projects.open(project.id)
                                onSelect(SidebarSelection.Workspace(project.id))
                            },
                            selectionStyle = FloeSelectionStyle.GRAY,
                            modifier = Modifier.padding(horizontal = 12.dp),
                        )
                    }
                }
                FloeSidebarRow(
                    icon = FloeIcons.Plus,
                    label = stringResource(R.string.project_new),
                    selected = false,
                    onClick = {
                        runtimeHost.projects.create(defaultProjectName) { projectId ->
                            onSelect(SidebarSelection.Workspace(projectId))
                        }
                    },
                    selectionStyle = FloeSelectionStyle.GRAY,
                    modifier = Modifier.padding(horizontal = 12.dp),
                )
            }

            FloeSectionHeader(stringResource(R.string.chat))
            val historyState = runtimeHost?.conversations?.historyHolder?.state?.value
            // Compact phone chrome shows a deeper recent window: one-line
            // rows are 48dp instead of ~60dp, so the drawer fits materially
            // more history up front; the tablet column keeps the short list.
            val recentLimit = if (compact) 10 else 5
            val recent = historyState?.items.orEmpty().take(recentLimit)
            if (runtimeHost == null || recent.isEmpty()) {
                FloeText(
                    stringResource(R.string.no_conversations_yet),
                    style = Floe.typography.metadata,
                    color = Floe.colors.secondaryLabel,
                    modifier = Modifier.padding(start = 20.dp, end = 16.dp, bottom = 4.dp),
                )
            } else {
                // REAL rows from the produced history wire (same titles and
                // running projection the Task Center list shows); a tap
                // travels the shell's single serial selection reducer. The
                // compact drawer pins each title to one ellipsized line (the
                // full string remains in semantics and in the opened chat).
                recent.forEach { item ->
                    val key = SidebarSelection.Conversation(item.id)
                    FloeConversationRow(
                        title = com.floe.android.feature.conversation.conversationDisplayTitle(
                            item,
                            stringResource(com.floe.android.feature.conversation.R.string.history_untitled),
                        ),
                        selected = selection == key,
                        onClick = { onSelect(key) },
                        maxLines = if (compact) 1 else 2,
                        modifier = Modifier.padding(horizontal = 12.dp),
                    )
                }
            }
        }

        FloeDivider()
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .navigationBarsPadding()
                .padding(horizontal = 16.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            FloeCircleButton(
                icon = FloeIcons.Gearshape,
                contentDescription = stringResource(R.string.settings),
                onClick = onOpenSettings,
                visualSize = 34.dp,
                iconSize = 19.dp,
                background = androidx.compose.ui.graphics.Color.Transparent,
                hairline = false,
                tint = Floe.colors.label,
            )
            Spacer(Modifier.weight(1f))
        }
    }
    }
}

