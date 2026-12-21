// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import com.floe.android.design.*
import com.floe.android.host.*
import kotlinx.coroutines.launch
import kotlinx.serialization.json.JsonObject

@Composable
internal fun FollowUpNotificationPage() {
    val host = (LocalContext.current.applicationContext as? FloeApplication)?.followUp ?: return
    val opened by host.showActivity.collectAsState()
    if (opened) {
        val view by host.state.collectAsState()
        FollowUpPage(host, view, null, host::closeActivity)
    }
}

@Composable
internal fun ProjectFollowUpEntry(home: Boolean = false, project: String? = null) {
    val host = (LocalContext.current.applicationContext as? FloeApplication)?.followUp ?: return
    val view by host.state.collectAsState()
    var visible by remember { mutableStateOf(false) }
    val title = stringResource(R.string.follow_title)
    if (home) {
        if (view.enabled && view.count > 0) {
            Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
                FloeCapsuleButton(stringResource(R.string.follow_count, view.count), { visible = true })
            }
        }
    } else if (project != null) {
        if (view.enabled) FloeCapsuleButton(title, { visible = true })
    } else {
        Column(Modifier.padding(horizontal = 16.dp)) {
            FloeSettingsSectionCard(null) {
                FloeActionRow(title, { visible = true })
            }
        }
    }
    if (visible) FollowUpPage(host, view, project) { visible = false }
}

@Composable
private fun FollowUpPage(host: ProjectFollowUpHost, view: FollowUpView, project: String?, close: () -> Unit) {
    val zh = LocalConfiguration.current.locales[0].language == "zh"
    fun t(c: String, e: String) = if (zh) c else e
    val data = view.snapshot
    val projects = data.followRows("projects")
    fun name(id: String) = projects.find { it.followField("id") == id }?.followField("name") ?: t("原项目","Original project")
    fun kind(row: JsonObject) = if (row.followField("kind") == "quotation") t("报价","Quote") else t("简报","Brief")
    fun error(key: String) = when(key) {
        "busy" -> t("正在检查，请稍后重试。","A check is in progress. Try again shortly.")
        "limit" -> t("已到调用限额或变更过于频繁，请稍后重试。","Request limit reached or too many changes. Try again later.")
        "model" -> t("模型或账户已变化，请重新确认。","The model or account changed. Check your selection.")
        "size" -> t("清单超出当前模型可处理的长度，请缩短后重试。","Shorten the checklist to fit the current model.")
        "invalid" -> t("请检查表格中的数量、单价和合计。","Check quantities, prices and totals in the table.")
        "changed" -> t("文件或授权已变更，请刷新后核对。","File or access changed. Refresh to check.")
        else -> t("未能完成。请检查文件和模型设置后重试。","Couldn't finish. Check the file and model settings.")
    }
    val scope = rememberCoroutineScope()
    val scroll = rememberScrollState()
    var selection by remember { mutableStateOf(project) }
    var sources by remember { mutableStateOf<List<String>?>(null) }
    var picking by remember { mutableStateOf(false) }
    var preview by remember { mutableStateOf<JsonObject?>(null) }
    var edit by remember { mutableStateOf("") }
    var saving by remember { mutableStateOf(false) }
    var discard by remember { mutableStateOf(false) }
    var opened by remember { mutableStateOf("") }
    var message by remember { mutableStateOf("") }
    var loading by remember { mutableStateOf(false) }
    val modelReady = data.followField("route").isNotBlank() && !view.busy
    fun send(action: String, item: JsonObject) {
        message = ""
        host.send(action, "id" to item.followField("id"))
    }
    fun pick(id: String) {
        selection = id
        sources = null
        loading = true
        scope.launch {
            val result = host.sources(id)
            if (selection == id) {
                sources = result
                loading = false
                message = if (result == null) error("changed") else ""
            }
        }
    }
    fun back() {
        when {
            saving -> return
            preview != null && edit != preview?.followField("text") -> { discard = true; return }
            preview != null -> { preview = null; edit = ""; discard = false }
            picking -> { picking = false; selection = project; sources = null }
            else -> close()
        }
        message = ""
    }
    LaunchedEffect(host) { host.send("state") }
    LaunchedEffect(view.enabled) { if (!view.enabled) { picking = false; preview = null; edit = ""; discard = false } }
    FloePageSheet(visible = true, onDismiss = { back() },
        widthFraction = if (LocalConfiguration.current.screenWidthDp < 600) 1f else .76f,
        heightFraction = .9f) {
        Column(Modifier.fillMaxSize()) {
            Row(Modifier.fillMaxWidth().heightIn(min = 52.dp).padding(horizontal = 16.dp),
                verticalAlignment = Alignment.CenterVertically) {
                FloeText(if (preview != null) opened else stringResource(R.string.follow_title),
                    style = Floe.typography.title, modifier = Modifier.weight(1f), maxLines = 1)
                FloeToolbarIconButton(FloeIcons.ChevronDown, stringResource(R.string.done), onClick = { back() })
            }
            FloeDivider()
            Column(Modifier.weight(1f).verticalScroll(if (preview != null || picking) rememberScrollState() else scroll)
                .padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                if (message.isNotBlank() || view.error.isNotBlank()) {
                    FloeText(message.ifBlank { error(view.error) })
                    FloeCapsuleButton(t("刷新","Refresh"), { message = ""; host.send("state") })
                }
                when {
                    !view.ready -> if (view.error.isBlank()) FloeText(t("正在连接项目…","Connecting to projects…"))
                    preview != null -> {
                        val item = preview!!
                        if (item.followField("truncated") == "true") FloeText(item.followField("text"))
                        else {
                            FloePlainFormField(t("草稿","Draft"), edit, { edit = it; discard = false },
                                modifier = Modifier.fillMaxWidth(), enabled = !saving,
                                singleLine = false, minLines = 6, maxLines = 20)
                            FloeCapsuleButton(t("保存修改","Save changes"), {
                                saving = true
                                scope.launch {
                                    try {
                                        val ok = host.save(item.followField("id"), item.followField("digest"), edit)
                                        if (preview === item) {
                                            if (ok) { preview = null; edit = ""; discard = false; message = "" }
                                            else message = error("changed")
                                        }
                                    } finally { saving = false }
                                }
                            }, enabled = !saving && edit.isNotBlank() && edit != item.followField("text"))
                            if (discard) FloeCapsuleButton(t("放弃修改并返回","Discard and go back"), {
                                preview = null; edit = ""; discard = false; message = ""
                            }, enabled = !saving)
                        }
                        if (item.followField("truncated") == "true") FloeText(t("仅显示开头，请到项目中打开全文。","Open the project for the full text."))
                    }
                    picking -> {
                        FloeText(t("选择要跟进的本地清单","Select a local checklist"), style = Floe.typography.section)
                        FloeText(t("支持 Markdown 和文本。只会在同意生成时把选中的文件发给所示模型。","Markdown and text files only. Generating a draft sends the selected file to the model shown."))
                        if (selection == null) {
                            if (projects.isEmpty()) FloeText(t("请先创建本地项目。","Create a local project first."))
                            projects.forEach { item ->
                                FloeText(item.followField("name"), modifier = Modifier.fillMaxWidth().clickable { pick(item.followField("id")) }.padding(10.dp))
                            }
                        } else {
                            if (project == null) FloeCapsuleButton(t("切换项目","Switch project"), { selection = null })
                            if (loading) FloeText(t("读取中…","Reading…"))
                            if (sources?.isEmpty() == true) FloeText(t("没有可跟进的文件。","No eligible files."))
                            sources.orEmpty().forEach { path ->
                                FloeText(path, modifier = Modifier.fillMaxWidth().clickable(enabled = !view.busy) {
                                    host.send("follow","project" to selection.orEmpty(),"path" to path)
                                    picking = false
                                }.padding(10.dp), color = Floe.colors.accent)
                            }
                        }
                    }
                    else -> {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            FloeText(t("跟进项目清单","Follow project checklists"), modifier = Modifier.weight(1f))
                            FloeInlineSwitch(view.enabled, { host.send(if (it) "enable" else "disable") },
                                stringResource(R.string.follow_title), enabled = !view.busy)
                        }
                        FloeText(t("发现新增待办时提醒你。关停后保留已保存的草稿。","Get notified about new items. Turning this off keeps saved drafts."),
                            color = Floe.colors.secondaryLabel)
                        if (view.enabled) {
                            FloeText(data.followField("model").ifBlank { t("请先配置可用的辅助模型。","Configure an auxiliary model first.") })
                            FloeText(t("生成时会将该清单发送至此模型。系统可能推迟后台检查。","Drafts send the selected checklist to this model. Background checks may be delayed."),
                                color = Floe.colors.secondaryLabel)
                            FloeText(t("今日请求","Requests today") + " · " + data.followField("attempts") + " · " + data.followField("tokens") + " tokens")
                            Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                listOf("3","10","30","0").forEach { limit ->
                                    FloeCapsuleButton(if (limit == "0") t("不限","No cap") else limit + t(" 次/天","/day"),
                                        { host.send("limit","limit" to limit) }, prominent = data.followField("limit") == limit)
                                }
                            }
                            Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                FloeCapsuleButton(t("选择清单","Choose file"), {
                                    picking = true; selection = project
                                    if (project != null) pick(project)
                                }, enabled = !view.busy)
                                FloeCapsuleButton(t("立即检查","Check now"), { host.send("scan") }, enabled = !view.busy)
                            }
                            if (view.checked > 0L) FloeText(t("最近检查 ","Checked ") +
                                java.text.DateFormat.getTimeInstance().format(java.util.Date(view.checked)), color = Floe.colors.secondaryLabel)
                            view.pending.filter { project == null || it.followField("project").equals(project, ignoreCase = true) }.forEach { item ->
                                FloeDivider()
                                FloeText(item.followField("path") + " · " + kind(item), style = Floe.typography.section)
                                FloeText(item.followField("title"))
                                Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                    FloeCapsuleButton(t("仅本次","Once"), { send("accept",item) }, enabled = modelReady)
                                    FloeCapsuleButton(t("同类自动","Auto for similar"), { send("remember",item) }, enabled = modelReady)
                                    FloeCapsuleButton(t("忽略","Dismiss"), { send("dismiss",item) })
                                }
                            }
                            FloeDivider()
                            FloeText(t("正在跟进","Following"), style = Floe.typography.section)
                            data.followRows("rules").filter { project == null || it.followField("project").equals(project, ignoreCase = true) }.forEach { rule ->
                                FloeText(name(rule.followField("project")) + " / " + rule.followField("path"))
                                if (rule.followField("automatic").isNotBlank()) FloeText(t("同类待办自动生成","Automatic for similar items"))
                                if (rule.followField("state") == "missing") FloeText(error("changed"))
                                Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                    if (rule.followField("state") != "paused") {
                                        FloeCapsuleButton(t("简报","Brief"), { send("summary",rule) }, enabled = modelReady)
                                        FloeCapsuleButton(t("报价","Quote"), { send("quotation",rule) }, enabled = modelReady)
                                        FloeCapsuleButton(t("暂停","Pause"), { send("pause",rule) })
                                    } else FloeCapsuleButton(t("恢复","Resume"), {
                                        host.send("follow","project" to rule.followField("project"),"path" to rule.followField("path"))
                                    })
                                    FloeCapsuleButton(t("移除","Remove"), { send("forget",rule) })
                                }
                            }
                            FloeDivider()
                            FloeText(stringResource(R.string.follow_activity), style = Floe.typography.section)
                            view.jobs.filter { it.followField("state") != "stopped" && (project == null || it.followField("project").equals(project, ignoreCase = true)) }.forEach { job ->
                                FloeText(kind(job) + " · " + name(job.followField("project")) + " / " + job.followField("source"))
                                if (job.followField("failure").isNotBlank()) FloeText(error(job.followField("failure")))
                                if (job.followField("state") == "complete") {
                                    FloeText(job.followField("path"), color = Floe.colors.accent,
                                        modifier = Modifier.fillMaxWidth().clickable {
                                            scope.launch {
                                                val text = host.read(job.followField("id"))
                                                if (text == null) message = error("changed")
                                                else { opened = job.followField("path"); edit = text.followField("text"); preview = text }
                                            }
                                        }.padding(vertical = 8.dp))
                                    if (job.followField("kind") == "quotation") {
                                        FloeCapsuleButton(t("按最新数量重新计算","Recalculate edited quote"), { send("recalculate",job) })
                                    }
                                } else Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                    if (job.followField("state") == "generating") FloeText(t("生成中…","Generating…"))
                                    else FloeCapsuleButton(t("重试","Retry"), { send("retry",job) }, enabled = modelReady)
                                    FloeCapsuleButton(t("停止","Stop"), { send("stop",job) })
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
