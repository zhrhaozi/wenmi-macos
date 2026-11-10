import WenmiCore

/// One presentation for the sidebar and footer. Processing known files and
/// watching for future changes are separate states, even when both are idle.
struct IndexStatusPresentation {
    let queueStatus:String
    let queueDetail:String
    let activity:String
    let toggleTitle:String
    let toggleHelp:String
    let refreshTitle:String
    let refreshHelp:String
    let refreshFeedback:String
    let footer:String
    let fraction:Double?
    let indeterminate:Bool

    init(progress p:IndexProgress,coverage c:Coverage,rootCount:Int,rootsNeedAttention:Bool=false) {
        let unfinished=c.pending>0 || c.unknown>0 || p.maintenancePending
        toggleTitle=p.pausing ? "正在暂停…" : p.paused ? (unfinished ? "继续索引" : "恢复自动更新") : (unfinished || p.working ? "暂停索引" : "暂停自动更新")
        toggleHelp=p.paused ? "恢复目录核对和后台更新，并继续未完成的文件任务；不会重新提取所有文件。" : "暂停当前任务和后续更新，保留已有缓存；恢复后继续。"
        activity=p.pausing ? "正在暂停索引" : p.paused ? "自动更新已暂停" : "自动更新已开启"
        refreshTitle=p.paused ? "安排刷新" : "刷新索引"
        refreshHelp=p.paused ? "仅安排核对所选范围，不会解除暂停；恢复后处理新增和变化的文件。" : "核对所选范围的新增、修改和删除，只处理变化；不会全量重建。"
        if p.scanPending {
            refreshFeedback=p.paused ? "目录核对已排队，恢复后执行。" : "目录核对已排队，当前任务结束后执行。"
        } else if p.scanning {
            refreshFeedback="正在核对目录，完成后更新文件任务。"
        } else {
            refreshFeedback=p.refreshMessage
        }

        var value:Double?=nil
        var busy=false
        let summary:String
        if rootCount==0 {
            queueStatus="未添加目录";queueDetail="添加文件夹后开始核对和处理文件。";summary="等待添加文件夹"
        } else if p.pausing {
            queueStatus="正在暂停";queueDetail="正在收回当前任务，未完成的文件会保留。";summary="正在暂停索引";busy=true
        } else if !p.error.isEmpty {
            queueStatus="需关注";queueDetail="请查看底部错误提示。";summary="索引需要关注"
        } else if p.phase=="设备温度较高，等待降温" && !p.paused {
            queueStatus="等待降温";queueDetail="设备降温后自动继续。";summary=p.phase
        } else if p.scanning {
            queueStatus="核对中";queueDetail="正在核对目录，文件总数可能变化。";summary="正在核对目录";busy=true
        } else if p.scanPending {
            queueStatus="待核对"
            queueDetail=c.total==0 ? "目录核对后确定文件总数。" : c.pending==0 ? "已发现文件已处理完，待核对目录变化。" : "仍有 \(c.pending) 个文件待处理，目录核对后可能新增。"
            summary="待核对目录";busy = !p.paused
        } else if p.maintenancePending {
            queueStatus="待整理";queueDetail=p.paused ? "恢复后安排重试或维护任务。" : "正在安排重试或维护任务。";summary="索引维护待执行";busy = !p.paused
        } else if c.pending>0 {
            value=Double(c.processed)/Double(max(1,c.total))
            queueStatus="\(Int((value ?? 0)*100))%"
            queueDetail="已处理 \(c.processed) / \(c.total) 个已发现文件。"
            summary=p.paused ? "待处理 \(c.pending) 个文件" : rootsNeedAttention && !p.working ? "等待目录恢复 · 待处理 \(c.pending) 个文件" : "正在处理文件"
        } else if c.unknown>0 {
            queueStatus=p.paused ? "待核验" : "核验中";queueDetail="旧缓存正文待核验 \(c.unknown) 个。";summary="核验旧索引正文覆盖";busy = !p.paused
        } else if p.working {
            queueStatus="整理中";queueDetail="正在整理索引状态。";summary="正在整理索引";busy=true
        } else if rootsNeedAttention {
            queueStatus="需关注";queueDetail="部分目录不可用或核对不完整，请查看目录状态。";summary="目录状态需要关注"
        } else if c.total==0 {
            queueStatus="暂无文件";queueDetail="当前目录中没有纳入索引的文件。";summary="当前无文件任务"
        } else {
            queueStatus="已处理完";queueDetail="当前队列已处理完，结果分类见下方。";summary="当前队列已处理完"
        }
        fraction=value;indeterminate=busy
        footer=p.pausing ? summary : "\(summary) · \(activity)"
    }
}
