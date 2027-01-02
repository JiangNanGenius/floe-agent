// SPDX-License-Identifier: MPL-2.0
namespace Floe.Windows.Extensions;

// Windows instructions ship with the application. References survive moves,
// never resolve as URLs and cannot turn a directory into a trusted source.
public sealed record WindowsGuide(string Id, string Zh, string En, string SummaryZh, string SummaryEn,
    string StepsZh, string StepsEn)
{
    public string Reference => $"floe-hub://win-{Id}/SKILL.md";
    internal string Markdown => $"---\nname: win-{Id}\ndescription: {SummaryEn} {SummaryZh}\n---\n\n{StepsEn}\n\n{StepsZh}\n";
}

public static class WindowsSkillHub
{
    public static IReadOnlyList<WindowsGuide> Guides { get; } = Array.AsReadOnly<WindowsGuide>([
        new("project-start","运行项目","Run a project","识别项目入口，启动并验证本地服务。","Find the entry point, start a project and verify the service.",
            "先读项目说明、锁文件和启动配置，核对当前目录与运行环境。区分工作目录和项目目录，路径含空格时加引号。优先复用项目环境，先确认依赖缺口。将长期服务放入后台，记录任务标识。只看本次启动日志，检查预期端口和响应字段，给出访问地址与停止方法。连续失败时报告首个可复现错误，避免重复启动。",
            "Read the README, lock files and launch configuration. Check the selected project and runtime. Quote paths with spaces. Reuse the project environment and identify missing dependencies before installing. Start long-lived services as background jobs and record their IDs. Check fresh logs, the expected port and response fields. Report the address and how to stop it. Isolate the first repeatable failure instead of starting duplicate jobs."),
        new("systematic-debugging","系统化排障","Systematic debugging","用最小复现定位原因并检查修复。","Reproduce a failure and verify the fix.",
            "先记录触发输入、预期结果、实际结果与版本。把故障缩小到最早出现差异的步骤，每次只改变一个变量。保留复现样本，先证明它会失败。修复后重跑同一样本与一个相邻正常场景，分别列出观察结果和仍未验证的推断。",
            "Record input, expected and actual results and version. Find the first divergent step. Change one variable per experiment. Preserve a minimal failing case. After fixing, repeat that case and a neighboring successful case. Separate observed outcomes from remaining hypotheses."),
        new("code-review","代码审查","Code review","按影响排序，给出可复现的修改建议。","Prioritize regressions and reproducible findings.",
            "先确定比较基线和用户目标。沿变更入口核对调用方、持久化和异常处理，检查取消和边界输入。每个发现写出文件位置、触发条件、实际后果和最小验证方法。把待确认假设与已证实缺陷分开。没有发现时说明覆盖范围。",
            "Identify the baseline and intended behavior. Trace changed callers, persistence, error handling and cancellation. For each finding give the location, trigger, consequence and smallest test. Separate assumptions from observed defects. State coverage when no issues are found."),
        new("doc-coauthoring","文档协作","Doc co-authoring","从大纲和资料整理出面向读者的文稿。","Turn notes and an outline into a reader-ready draft.",
            "明确读者需要做出的决定和文稿用途。先整理已有事实、来源和缺口，再用短标题组织内容。按读者遇到问题的顺序写出正文，保留已确认措辞。交稿前核对数字、日期、专有名词和每一项行动要求。",
            "Identify the reader, decision and purpose. Sort evidence, sources and gaps. Outline the questions in reading order. Draft concise sections and preserve agreed wording. Verify figures, dates, names and action items before handing over."),
        new("data-analysis","探索性数据分析","Exploratory data analysis","检查数据质量，解释分布与异常。","Check data quality, distributions and outliers.",
            "先抽样核对编码、列名、类型、单位与行粒度。统计空值、重复键、异常范围和时间跨度。聚合前后核对行数与总量，注明被排除的数据。把分布、分组差异和可能原因分开，给出可复现的计算步骤。",
            "Sample encoding, columns, types, units and row grain. Count missing values, duplicate keys and invalid ranges. Check date coverage. Reconcile counts and totals across aggregations and disclose exclusions. Separate distributions and group differences from causal explanations. Include reproducible calculations."),
        new("research","资料核对","Research synthesis","对比来源，标明证据与不确定性。","Compare sources and qualify uncertain claims.",
            "把问题拆成可核对的主张。优先查看原始资料，记录作者、日期、适用范围和页码或链接。遇到矛盾先核对版本与统计口径。每个结论紧跟来源，读不到的内容明确标记，勿编造引用。",
            "Break the question into verifiable claims. Prefer primary sources and record authors, dates, scope and page or link. Reconcile versions and definitions before describing disagreements. Cite each finding close to the claim and flag inaccessible evidence. Never invent references."),
        new("meetings","会议纪要","Meeting notes","整理决定、待办与未解决的问题。","Extract decisions, owners and open questions.",
            "按议题合并重复发言，分清提议和已确认决定。待办逐项写明负责人、交付物和截止日期，没有明确指派就标为待定。保留涉及金额和日期的原始依据。末尾列出需要下一次会议解决的问题。",
            "Group related notes by topic. Distinguish proposals from decisions. For each action record the owner, deliverable and deadline, leaving unassigned fields open. Preserve evidence for amounts and dates. Close with unresolved questions."),
        new("file-organizer","文件整理","File organizer","预览目录变更，保留原始位置与恢复信息。","Preview file moves with a recovery map.",
            "先清点用户指定范围，跳过链接和不可访问项目，标注冲突与占用。对疑似重复项比较内容。生成旧路径到新路径的映射，保留未确认文件。只执行获准的变更，核对数量、大小和目标内容，记录可恢复的步骤。",
            "Inventory the selected scope, skipping links and inaccessible items. Flag collisions and open files. Compare contents of suspected duplicates. Map original to destination paths and preserve uncertain items. Apply only authorized changes. Verify counts, sizes and contents and record recovery steps.")
    ]);

    public static WindowsGuide? Find(string path) => Guides.FirstOrDefault(item => item.Reference == path);
}
