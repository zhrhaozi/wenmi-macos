import SwiftUI
import AppKit
import WenmiCore

private let teal=Color(red:0.12,green:0.43,blue:0.42)
struct ContentView:View {
    @EnvironmentObject var model:AppModel
    @FocusState private var searchFocused:Bool
    var body:some View {
        VStack(spacing:0) {
            HStack(spacing:14) {
                HStack(spacing:9) {Image(systemName:"doc.text.magnifyingglass").font(.title2).foregroundStyle(teal);Text("文觅").font(.title2.weight(.semibold));Text("本地文档搜索").font(.caption).foregroundStyle(.secondary)}.frame(width:210,alignment:.leading)
                HStack(spacing:9) {Image(systemName:"magnifyingglass").foregroundStyle(.secondary);TextField("搜索正文或文件名，多个词用空格分开",text:$model.query).textFieldStyle(.plain).focused($searchFocused).onSubmit {model.submitted()}.accessibilityIdentifier("searchField");if !model.query.isEmpty {Button {model.query=""} label:{Image(systemName:"xmark.circle.fill").foregroundStyle(.secondary)}.buttonStyle(.plain)};if model.searching {ProgressView().controlSize(.small)}}
                    .padding(11).background(Color(nsColor:.textBackgroundColor),in:RoundedRectangle(cornerRadius:9)).overlay(RoundedRectangle(cornerRadius:9).stroke(.quaternary))
                Button {model.addFolder()} label:{Label("添加文件夹",systemImage:"folder.badge.plus")}.buttonStyle(.borderedProminent).tint(teal).controlSize(.large)
                Button {model.showSettings=true} label:{Image(systemName:"slider.horizontal.3")}.buttonStyle(.borderless).help("索引设置")
            }.padding(.horizontal,20).padding(.vertical,14)
            Divider()
            HSplitView {
                sidebar.frame(minWidth:200,idealWidth:220,maxWidth:270)
                VStack(spacing:0) {
                    filters
                    Divider()
                    HSplitView {
                        results.frame(minWidth:430,idealWidth:720,maxWidth:.infinity)
                        preview.frame(minWidth:360,idealWidth:520,maxWidth:.infinity,maxHeight:.infinity)
                    }
                }
            }
            Divider()
            HStack(spacing:12) {
                Circle().fill(model.progress.paused ? Color.orange : teal).frame(width:7,height:7)
                Text(model.indexStatus.footer).font(.caption).lineLimit(1).help(model.indexStatus.footer)
                if !model.progress.current.isEmpty {Text(model.progress.current).font(.caption).foregroundStyle(.secondary).lineLimit(1)}
                Spacer()
                if !model.progress.error.isEmpty {Text(model.progress.error).font(.caption).foregroundStyle(.orange).lineLimit(1).help(model.progress.error)}
                Text("有正文 \(model.ready) / 纳入 \(model.total)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Button(model.indexStatus.toggleTitle) {model.indexer.pause(!model.progress.paused);model.refresh(force:true)}.controlSize(.small).disabled(model.progress.pausing).help(model.indexStatus.toggleHelp)
            }.padding(.horizontal,20).padding(.vertical,10).background(Color(nsColor:.windowBackgroundColor))
        }
        .background(Color(nsColor:.windowBackgroundColor))
        .onChange(of:model.query) {_,_ in model.search()}.onChange(of:model.filename) {_,_ in model.search()}
        .onChange(of:model.category) {_,_ in model.search()}.onChange(of:model.allTerms) {_,_ in model.search()}.onChange(of:model.semanticHybrid) {_,val in try? model.database.setSetting("searchMode", val ? "semantic" : "exact"); model.search()}
        .onChange(of:model.onlyExcluded) {_,_ in model.search()}
        .onChange(of:model.rootID) {_,_ in model.search()}.onChange(of:model.onlyIssues) {_,_ in model.search()}.onChange(of:model.issueKind) {_,_ in if model.onlyIssues {model.search()}}.onChange(of:model.sort) {_,_ in model.search()}
        .onChange(of:model.selected) {_,_ in model.updatePreview()}
        .sheet(isPresented:$model.showSettings) {settings}
        .alert("提示",isPresented:Binding(get:{!model.message.isEmpty},set:{if !$0 {model.message=""}})) {Button("知道了") {model.message=""}} message:{Text(model.message)}
        .onAppear {searchFocused=true}
        .toolbar {ToolbarItem(placement:.automatic) {Button("搜索") {searchFocused=true}.keyboardShortcut("f").hidden()}}
    }
    private var sidebar:some View {
        VStack(alignment:.leading,spacing:0) {
            Text("文档库").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal,18).padding(.top,22).padding(.bottom,10)
            Button {model.rootID=nil;model.onlyIssues=false;model.onlyExcluded=false} label:{HStack {Label("全部文件",systemImage:"square.stack.3d.up");Spacer();Text("\(model.total)").foregroundStyle(.secondary)}}.buttonStyle(SidebarButton(selected:model.rootID==nil && !model.onlyIssues && !model.onlyExcluded)).padding(.horizontal,10)
            ScrollView {
                VStack(alignment:.leading,spacing:3) {
                    ForEach(model.roots) {root in
                        Button {model.rootID=root.id;model.onlyIssues=false;model.onlyExcluded=false} label:{HStack(alignment:.top,spacing:9) {Image(systemName:root.status=="online" ? "folder" : "folder.badge.questionmark").foregroundStyle(root.status=="online" ? teal : .orange);VStack(alignment:.leading,spacing:3) {Text(URL(fileURLWithPath:root.path).lastPathComponent).lineLimit(1);Text(root.message.isEmpty ? root.path : root.message).font(.system(size:10)).foregroundStyle(.secondary).lineLimit(2)
                            if let c=model.rootCoverages[root.id] {Text("已处理 \(c.processed)/\(c.total) · 待处理 \(c.pending)\n需关注 \(c.issues)"+(model.progress.currentRoot==root.id ? " · 当前目录" : "")).font(.system(size:10)).foregroundStyle(.secondary)}};Spacer(minLength:0)}}.buttonStyle(SidebarButton(selected:model.rootID==root.id)).help(root.path).contextMenu {Button(model.progress.paused ? "安排刷新此文件夹（恢复后执行）" : "刷新此文件夹") {model.indexer.requestScan(rootID:root.id);model.refresh(force:true)};Button("在 Finder 中显示") {model.reveal(root.path)};Button("移除索引…",role:.destructive) {model.removeFolder(root)}}
                    }
                    if model.roots.isEmpty {Text("添加常用文件夹后，\n在这里管理索引范围。").font(.caption).foregroundStyle(.secondary).lineSpacing(5).padding(10)}
                }.padding(.horizontal,10).padding(.top,8)
            }
            Divider().padding(.horizontal,16)
            Button {model.onlyIssues.toggle();model.rootID=nil;model.onlyExcluded=false} label:{HStack {Label("需要关注",systemImage:"exclamationmark.circle");Spacer();Text("\(model.issues)").foregroundStyle(model.issues>0 ? .orange : .secondary)}}.buttonStyle(SidebarButton(selected:model.onlyIssues)).padding(10)
            if model.coverage.excluded>0 {
                Button {model.onlyExcluded=true;model.onlyIssues=false;model.rootID=nil} label:{Label("已排除 · 保留缓存 \(model.coverage.excluded)",systemImage:"archivebox")}.buttonStyle(SidebarButton(selected:model.onlyExcluded)).padding(.horizontal,10)
            }
            VStack(alignment:.leading,spacing:9) {
                HStack {Text("文件处理 · 全部目录").font(.caption.weight(.medium));Spacer(minLength:4);Text(model.indexStatus.queueStatus).font(.caption.monospacedDigit()).foregroundStyle(.secondary)}.help("处理进度仅统计已发现的文件，包含部分、失败、受限和云端结果；不代表全部正文提取成功。目录核对另行显示。")
                if let fraction=model.indexStatus.fraction {ProgressView(value:fraction).tint(teal)}
                else if model.indexStatus.indeterminate {ProgressView().controlSize(.small).frame(maxWidth:.infinity,alignment:.leading)}
                Text(model.indexStatus.queueDetail).font(.system(size:10)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                Text("待处理 \(model.coverage.pending) · 有正文 \(model.ready)/\(model.total)").font(.system(size:10)).foregroundStyle(.secondary)
                Text("正常 \(model.stats["ready"] ?? 0) · 部分 \(model.stats["partial"] ?? 0)\n失败 \(model.stats["error"] ?? 0) · 受限 \(model.stats["limited"] ?? 0) · 云端 \(model.stats["cloud"] ?? 0)").font(.system(size:10)).foregroundStyle(.secondary)
                if let cached = model.stats["cached"], cached > 0 {
                    Text("沿用旧索引 \(cached)").font(.system(size:10)).foregroundStyle(.secondary)
                        .help("已保留可搜索的正文。旧版重新排队时清除了这些文件的提取状态说明。")
                }
                if model.coverage.unknown>0 {Text("旧缓存正文核验中 \(model.coverage.unknown)").font(.system(size:10)).foregroundStyle(.secondary)}
                if model.vectorStatus.eligible>0 {Text("语义向量 \(model.vectorStatus.vectorized)/\(model.vectorStatus.eligible)").font(.system(size:10)).foregroundStyle(.secondary)}
                Text(model.indexStatus.activity).font(.caption.weight(.medium)).foregroundStyle(model.progress.paused ? Color.orange : teal)
                ViewThatFits(in:.horizontal) {
                    HStack {indexToggle;indexRefresh}
                    VStack(alignment:.leading,spacing:6) {indexToggle;indexRefresh}
                }.controlSize(.small)
                HStack {
                    Text("刷新范围："+(model.rootID.flatMap {id in model.roots.first{$0.id==id}.map{URL(fileURLWithPath:$0.path).lastPathComponent}} ?? "全部文件夹")).font(.system(size:10)).lineLimit(1)
                    if model.rootID != nil {Button(model.progress.paused ? "安排全部" : "刷新全部") {model.refreshIndex(all:true)}.buttonStyle(.borderless).font(.system(size:10)).disabled(model.progress.pausing).help(model.progress.paused ? "安排刷新全部文件夹，恢复后执行；不会解除暂停。" : "核对全部文件夹，只处理新增和变化的文件。")}
                }.foregroundStyle(.secondary)
                if !model.indexStatus.refreshFeedback.isEmpty {Text(model.indexStatus.refreshFeedback).font(.system(size:10)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)}
                Text("文件夹轮转 · 目录内小文件优先").font(.system(size:10)).foregroundStyle(.tertiary)
            }.padding(14).background(teal.opacity(0.045))
            Text("离线使用 · 无预览次数限制").font(.system(size:10)).foregroundStyle(.tertiary).padding(17)
        }.background(Color(nsColor:.controlBackgroundColor).opacity(0.45))
    }
    private var indexToggle:some View {
        Button(model.indexStatus.toggleTitle) {model.indexer.pause(!model.progress.paused);model.refresh(force:true)}.disabled(model.progress.pausing).help(model.indexStatus.toggleHelp).fixedSize()
    }
    private var indexRefresh:some View {
        Button(model.indexStatus.refreshTitle) {model.refreshIndex()}.disabled(model.roots.isEmpty || model.progress.pausing).help(model.indexStatus.refreshHelp).fixedSize()
    }
    private var filters:some View {
        HStack(spacing:12) {
            Picker("类型",selection:$model.category) {ForEach(Formats.categories,id:\.self) {Text($0)}}.labelsHidden().frame(width:154)
            Picker("匹配",selection:Binding<String>(
                get: { model.semanticHybrid ? "semantic" : (model.allTerms ? "all" : "any") },
                set: { mode in
                    switch mode {
                    case "semantic": model.semanticHybrid = true
                    case "any": model.semanticHybrid = false; model.allTerms = false
                    default: model.semanticHybrid = false; model.allTerms = true
                    }
                }
            )) {
                Text("全部关键词").tag("all")
                Text("任一关键词").tag("any")
                Text("智能混合语义").tag("semantic")
            }.labelsHidden().frame(width:128).help("智能混合语义：融合本地 CoreML 中文语义向量与词法检索（RRF），支持口语化与同义改写查询")
            if model.onlyIssues {
                Picker("问题类型",selection:$model.issueKind) {
                    Text("全部问题").tag("all")
                    Text("解析失败").tag("error")
                    Text("超预算截断").tag("limited")
                    Text("缺字/扫描件").tag("partial")
                    Text("云端未下载").tag("cloud")
                }.labelsHidden().frame(width:120)
            }
            TextField("筛选文件名",text:$model.filename).textFieldStyle(.roundedBorder).frame(maxWidth:220)
            Spacer(minLength:0)
            Menu {ForEach(model.history,id:\.self) {q in Button(q) {model.query=q}};if model.history.isEmpty {Text("回车搜索后保存记录")}} label:{Image(systemName:"clock.arrow.circlepath")}.menuStyle(.borderlessButton).frame(width:24).help("搜索历史")
        }.padding(.horizontal,16).padding(.vertical,12)
    }
    private var results:some View {
        VStack(spacing:0) {
            HStack {
                Text(model.onlyExcluded ? "已排除的缓存" : model.onlyIssues ? "需要关注" : "搜索结果").font(.subheadline.weight(.semibold))
                Text(model.status).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(model.status)
                Spacer(minLength:4)
                Text("点击表头排序").font(.caption).foregroundStyle(.secondary)
            }.padding(.horizontal,14).padding(.vertical,12)
            Divider()
            if model.results.isEmpty {
                VStack(spacing:13) {Image(systemName:model.roots.isEmpty ? "folder.badge.plus" : "doc.text.magnifyingglass").font(.system(size:34,weight:.light)).foregroundStyle(teal.opacity(0.7));Text(model.roots.isEmpty ? "从常用文件夹开始" : model.searching ? "正在查找…" : model.hasMore ? "本批候选未匹配" : "没有匹配的文件").font(.headline);Text(model.roots.isEmpty ? "选择文档目录，边建索引边搜索。" : model.hasMore ? "可继续加载后续候选，或缩小筛选范围。" : "试试更短的关键词，或调整筛选条件。\n尚未解析的文件只能按名称检索。").font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(4)}.frame(maxWidth:.infinity,maxHeight:.infinity).padding(24)
            } else {
                ResultsTable(results:model.results,selection:$model.selected,sort:$model.sort,open:model.open,reveal:model.reveal,copy:model.copy,retry:{model.retryFile($0)})
            }
            if model.hasMore {
                Divider()
                HStack {Text("已显示 \(model.results.count) 个文件").font(.caption).foregroundStyle(.secondary);Spacer();Button(model.searching ? "正在加载…" : "加载更多结果") {model.search(loadMore:true)}.disabled(model.searching).controlSize(.small)}.padding(.horizontal,14).padding(.vertical,9)
            }
        }.background(Color(nsColor:.textBackgroundColor))
    }
    static func warningColor(for file:FileRecord)->Color {
        file.needsAttention ? .orange : .secondary
    }
    static func warningText(for file:FileRecord)->String {
        (file.stale ? "原文件已变化，当前显示上次缓存。 " : "")+file.warning
    }
    @ViewBuilder private var preview:some View {
        if let snapshot=model.selectedPreview {
            let result=snapshot.result
            VStack(spacing:0) {
                VStack(alignment:.leading,spacing:7) {
                    HStack {Text(result.file.name).font(.title3.weight(.semibold)).lineLimit(1);Spacer();Button {model.open(result.file.path)} label:{Label("打开原文件",systemImage:"arrow.up.forward.square")}.controlSize(.small);Button {model.reveal(result.file.path)} label:{Image(systemName:"folder")}.help("Finder 定位").controlSize(.small);Button {model.copy(result.segments.dropFirst().map(\.text).joined(separator:"\n\n"))} label:{Image(systemName:"doc.on.doc")}.help("复制正文").controlSize(.small)}
                    Text(result.file.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    if !result.file.warning.isEmpty || result.file.stale {
                        Text(Self.warningText(for:result.file))
                            .font(.system(size:11))
                            .foregroundStyle(Self.warningColor(for:result.file))
                            .lineLimit(3)
                            .help(result.file.warning)
                    }
                }.padding(18)
                Divider()
                VStack(alignment:.leading,spacing:6) {
                    HStack {
                        Text("正文预览").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        if model.previewPages.count>1 && !model.renderedMarkdown {
                            Button("上一段") {model.showPreviewPage(model.previewPage-1)}.disabled(model.previewPage==0)
                            Text("\(model.previewPage+1)/\(model.previewPages.count)").font(.caption.monospacedDigit())
                            Button("下一段") {model.showPreviewPage(model.previewPage+1)}.disabled(model.previewPage>=model.previewPages.count-1)
                        }
                        if ["md","markdown"].contains(result.file.ext) {Picker("视图",selection:$model.renderedMarkdown) {Text("原文 / 定位").tag(false);Text("排版").tag(true)}.labelsHidden().pickerStyle(.segmented).frame(width:155)}
                        Spacer();Text(result.hits.isEmpty ? "无正文命中" : "\(model.hitIndex+1) / \(result.hits.count)"+(result.hits.count >= MatchEngine.displayHitLimit ? "+ 处 · 首批定位" : " 处")).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Button {model.moveHit(-1)} label:{Image(systemName:"chevron.up")}.help("上一个命中 ⇧⌘G");Button {model.moveHit(1)} label:{Image(systemName:"chevron.down")}.help("下一个命中 ⌘G")
                    }.buttonStyle(.borderless)
                    if result.terms.count>=2 {
                        ScrollView(.horizontal,showsIndicators:false) {
                            HStack(spacing:6) {
                                ForEach(Array(result.terms.enumerated()),id:\.offset) {ti,term in
                                    HStack(spacing:4) {
                                        Circle().fill(HighlightPalette.pillColor(for:ti)).frame(width:6,height:6)
                                        Text(term).font(.system(size:10,weight:.medium)).foregroundStyle(.primary).lineLimit(1)
                                    }
                                    .padding(.horizontal,7).padding(.vertical,2)
                                    .background(HighlightPalette.pillBackground(for:ti),in:Capsule())
                                }
                            }
                        }
                    }
                }.padding(.horizontal,18).padding(.vertical,10)
                Divider()
                PreviewPaneSplit(hasHits: !result.hits.isEmpty) {
                    if model.renderedMarkdown {
                        MarkdownPreview(source:String(result.segments.dropFirst().map(\.text).joined(separator:"\n\n").prefix(200000)))
                    } else {
                        TextPreview(snapshot:snapshot,hitIndex:model.hitIndex,pageIndex:model.previewPage,navigation:model.previewNavigation)
                    }
                } hits: {
                    hitList(result)
                }
            }.background(Color(nsColor:.textBackgroundColor))
        } else if model.loadingPreview {
            VStack(spacing:12) {ProgressView().controlSize(.regular);Text("正在加载预览…").font(.caption).foregroundStyle(.secondary)}.frame(maxWidth:.infinity,maxHeight:.infinity).background(Color(nsColor:.textBackgroundColor))
        } else {
            VStack(spacing:12) {Image(systemName:"doc.text").font(.system(size:46,weight:.ultraLight)).foregroundStyle(teal.opacity(0.5));Text("在这里阅读命中的内容").font(.headline);Text("选择左侧文件，预览正文并跳转到关键词位置。\n原文件保留原样，缓存仅存放在这台 Mac。").font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(5)}.frame(maxWidth:.infinity,maxHeight:.infinity).background(Color(nsColor:.textBackgroundColor))
        }
    }
    private func hitList(_ result:SearchResult)->some View {
        VStack(alignment:.leading,spacing:0) {
            HStack {Text("命中片段").font(.caption.weight(.semibold));Spacer();Text("点击定位 · ⌘G 跳至下一处").font(.system(size:10)).foregroundStyle(.secondary)}.padding(.horizontal,18).padding(.vertical,9)
            ScrollViewReader {proxy in
                ScrollView {LazyVStack(alignment:.leading,spacing:2) {
                    ForEach(Array(result.hits.enumerated()),id:\.element.id) {index,hit in
                        if result.segments.indices.contains(hit.segment) {
                            Button {model.selectHit(index)} label:{
                                HStack(alignment:.top,spacing:8) {
                                    Circle().fill(HighlightPalette.pillColor(for:hit.termIndex)).frame(width:7,height:7).padding(.top,3)
                                    Text("\(index+1)").font(.system(size:10,design:.monospaced)).foregroundStyle(.secondary).frame(width:24,alignment:.leading)
                                    VStack(alignment:.leading,spacing:3) {
                                        Text(result.segments[hit.segment].location).font(.system(size:10,weight:.medium)).foregroundStyle(teal)
                                        Text(HighlightPalette.snippetAttributedString(text:result.segments[hit.segment].text,range:hit.range,termIndex:hit.termIndex)).font(.system(size:11)).lineLimit(1).foregroundStyle(.primary)
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal,14).padding(.vertical,7)
                                .background(index==model.hitIndex ? Color.orange.opacity(0.14) : Color.clear)
                                .overlay(alignment:.leading) {
                                    if index==model.hitIndex {Rectangle().fill(Color.orange).frame(width:3)}
                                }
                            }.buttonStyle(.plain).id(index)
                        }
                    }
                }}.onChange(of:model.hitIndex) {_,new in proxy.scrollTo(new,anchor:.center)}
            }.id(result.id)
        }
    }
    private var settings:some View {
        VStack(alignment:.leading,spacing:20) {
            Text("索引设置").font(.title2.weight(.semibold))
            Picker("资源档位",selection:$model.mode) {ForEach(["安静","均衡","快速"],id:\.self) {Text($0)}}.pickerStyle(.segmented)
            Text("按文件夹轮转派发，目录内优先小文件。保持单解析进程，档位调整让出间隔；暂停可取消当前任务，继续后自动重做未完成文件。").font(.caption).foregroundStyle(.secondary)
            Picker("补漏核对间隔",selection:$model.reconcileSeconds) {Text("每天（默认）").tag("86400");Text("每小时").tag("3600");Text("每 15 分钟").tag("900");Text("关闭定时核对").tag("0")}
            VStack(alignment:.leading,spacing:6) {Text("排除目录或文件名 · 每行一项").font(.subheadline.weight(.medium));TextEditor(text:$model.exclusions).font(.system(.body,design:.monospaced)).frame(height:110).border(.quaternary);Text("支持完整名称、根目录相对路径或绝对路径。全量与事件扫描使用同一规则；默认跳过 Office 临时文件、符号链接及应用包内部。排除项保留缓存，列在“已排除”。").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)}
            Button("选择要排除的工作 / 缓存 / 测试文件夹…") {model.addExclusion()}
            Toggle("新建索引时包含 Excel 公式表达式",isOn:$model.formulas)
            Text("保存设置后刷新清单；已有正文不自动重算。刷新只处理变化，重试处理异常，全量重建重新提取全部正文。范围按当前所选文件夹，未选择时为全部。").font(.caption).foregroundStyle(.secondary)
            HStack {Button("重试异常文件") {model.indexer.retry(rootID:model.rootID);model.showSettings=false};Button("全量重建…") {model.rebuildIndex()};Button("打开索引数据目录") {model.open(model.dataURL.path)};Spacer()}
            Text("常见格式直接解析。旧版 Word 优先使用系统轻量提取，无法提取时回退；PowerPoint 使用本机 LibreOffice 独立配置目录。尚未提供 AnyTXT 私有索引导入、OCR 或自动云文件下载。").font(.caption).foregroundStyle(.secondary)
            Divider();HStack {Text("文觅 \(Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "—") · Apple Silicon").font(.caption).foregroundStyle(.secondary);Spacer();Button("取消") {model.showSettings=false};Button("保存") {model.saveSettings()}.buttonStyle(.borderedProminent).tint(teal)}
        }.padding(28).frame(width:570)
    }
}
struct SidebarButton:ButtonStyle {
    var selected:Bool
    func makeBody(configuration:Configuration)->some View {configuration.label.font(.system(size:12)).padding(.horizontal,10).padding(.vertical,10).contentShape(Rectangle()).background(selected ? teal.opacity(0.12) : configuration.isPressed ? Color.primary.opacity(0.05) : Color.clear,in:RoundedRectangle(cornerRadius:7)).foregroundStyle(.primary)}
}
