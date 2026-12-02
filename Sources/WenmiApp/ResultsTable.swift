import AppKit
import SwiftUI
import WenmiCore

/// Native, horizontally scrollable table. The database owns sorting, so loading
/// another page cannot turn a locally sorted page into an unsorted result set.
struct ResultsTable: NSViewRepresentable {
    var results: [SearchResult]
    @Binding var selection: Int64?
    @Binding var sort: SearchSort
    var open: (String) -> Void
    var reveal: (String) -> Void
    var copy: (String) -> Void
    var retry: (Int64) -> Void = { _ in }

    static let autosaveIdentifier = "WenmiSearchResultsColumns"

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView { Self.makeScrollView(coordinator: context.coordinator) }
    static func makeScrollView(coordinator: Coordinator) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true; scroll.borderType = .noBorder
        let table = ResultsNSTableView()
        table.autoresizingMask = [.width]
        table.style = .plain; table.rowHeight = 29
        table.intercellSpacing = NSSize(width: 10, height: 0)
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = false; table.allowsEmptySelection = true
        table.allowsColumnReordering = false; table.allowsColumnResizing = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.setAccessibilityIdentifier("searchResultsTable")
        table.setAccessibilityLabel("搜索结果文件列表")
        let dimensions: [(SearchSortColumn, CGFloat, CGFloat)] = [
            (.name, 240, 160), (.modified, 124, 116), (.directory, 130, 100),
            (.type, 62, 46), (.size, 76, 64)
        ]
        for (key, width, minimum) in dimensions {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(key.rawValue))
            column.title = key.title; column.width = width; column.minWidth = minimum
            column.resizingMask = (key == .name || key == .directory) ? [.userResizingMask, .autoresizingMask] : [.userResizingMask]
            column.sortDescriptorPrototype = NSSortDescriptor(key: key.rawValue, ascending: key != .modified && key != .size)
            if key == .size {column.headerCell.alignment = .right}
            column.headerToolTip = "点击按\(key.title)排序，再次点击切换升降序；拖动表头边界调整列宽"
            table.addTableColumn(column)
        }
        table.delegate = coordinator; table.dataSource = coordinator
        table.target = coordinator; table.doubleAction = #selector(Coordinator.openSelected)
        let menu = NSMenu(); menu.delegate = coordinator; table.menu = menu
        coordinator.table = table
        NotificationCenter.default.addObserver(
            coordinator,
            selector: #selector(Coordinator.handleColumnDidResize(_:)),
            name: NSTableView.columnDidResizeNotification,
            object: table
        )
        scroll.documentView = table
        table.hasUserCustomizedColumns = Self.hasSavedColumnWidths(autosaveName: autosaveIdentifier)
        table.autosaveName = autosaveIdentifier
        table.autosaveTableColumns = true
        table.updateFrameWidthToFitColumns()
        return scroll
    }

    private static func hasSavedColumnWidths(autosaveName: String) -> Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: "NSTableView Columns v3 \(autosaveName)") != nil
            || defaults.object(forKey: "NSTableView Columns \(autosaveName)") != nil
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        let changed = c.parent.results.map(\.revision) != results.map(\.revision)
        c.parent = self
        guard let table = c.table else {return}
        c.updating = true
        defer {c.updating = false}
        let descriptor = NSSortDescriptor(key: sort.column.rawValue, ascending: sort.ascending)
        if table.sortDescriptors.first != descriptor {table.sortDescriptors = [descriptor]}
        if changed || table.numberOfRows != results.count {table.reloadData()}
        let row = selection.flatMap {id in results.firstIndex {$0.id == id}} ?? -1
        if table.selectedRow != row {
            table.selectRowIndexes(row < 0 ? IndexSet() : IndexSet(integer: row), byExtendingSelection: false)
            if row >= 0 {table.scrollRowToVisible(row)}
        }
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        var parent: ResultsTable
        weak var table: NSTableView?
        var updating = false
        private var menuPath: String?
        private var menuFileID: Int64?
        private let dateFormatter: DateFormatter = {
            let f = DateFormatter(); f.locale = Locale(identifier: "zh_CN")
            f.dateFormat = "yyyy/MM/dd HH:mm"; return f
        }()
        private let sizeFormatter: ByteCountFormatter = {
            let f = ByteCountFormatter(); f.countStyle = .file; return f
        }()
        init(_ parent: ResultsTable) {self.parent = parent}
        deinit {NotificationCenter.default.removeObserver(self)}
        @objc func handleColumnDidResize(_ notification: Notification) {
            (table as? ResultsNSTableView)?.handleColumnDidResize()
        }
        func numberOfRows(in tableView: NSTableView) -> Int {parent.results.count}
        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard parent.results.indices.contains(row), let column,
                  let key = SearchSortColumn(rawValue: column.identifier.rawValue) else {return nil}
            let result = parent.results[row], file = result.file
            let cell = (tableView.makeView(withIdentifier: column.identifier, owner: self) as? NSTableCellView) ?? makeCell(key)
            let text: String
            switch key {
            case .name: text = file.name
            case .modified: text = dateFormatter.string(from: Date(timeIntervalSince1970: file.modified))
            case .directory: text = (file.path as NSString).deletingLastPathComponent
            case .type: text = file.ext.uppercased()
            case .size: text = sizeFormatter.string(fromByteCount: file.size)
            }
            cell.textField?.stringValue = text
            let status = statusText(file)
            cell.toolTip = "\(file.path)\n\(status)" + (result.hitCount == 0 ? "" : " · \(result.hitCount)\(result.hitCount >= MatchEngine.displayHitLimit ? "+" : "") 处命中") + (file.warning.isEmpty ? "" : "\n\(file.warning)")
            if key == .name {
                let needsAttention = file.needsAttention
                cell.imageView?.image = NSImage(systemSymbolName: needsAttention ? "exclamationmark.circle" : icon(file.ext), accessibilityDescription: status)
                cell.imageView?.contentTintColor = needsAttention ? .systemOrange : .secondaryLabelColor
            }
            return cell
        }
        private func makeCell(_ key: SearchSortColumn) -> NSTableCellView {
            let cell = NSTableCellView(); cell.identifier = NSUserInterfaceItemIdentifier(key.rawValue)
            let label = NSTextField(labelWithString: "")
            label.font = key == .modified || key == .size ? .monospacedDigitSystemFont(ofSize: 11, weight: .regular) : .systemFont(ofSize: 12)
            label.lineBreakMode = key == .directory ? .byTruncatingMiddle : .byTruncatingTail
            label.maximumNumberOfLines = 1; label.alignment = key == .size ? .right : .left
            label.translatesAutoresizingMaskIntoConstraints = false
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            cell.addSubview(label); cell.textField = label
            var leading = cell.leadingAnchor
            var inset: CGFloat = 0
            if key == .name {
                let image = NSImageView(); image.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(image); cell.imageView = image
                NSLayoutConstraint.activate([image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 3), image.centerYAnchor.constraint(equalTo: cell.centerYAnchor), image.widthAnchor.constraint(equalToConstant: 16), image.heightAnchor.constraint(equalToConstant: 16)])
                leading = image.trailingAnchor; inset = 7
            }
            NSLayoutConstraint.activate([label.leadingAnchor.constraint(equalTo: leading, constant: inset), label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -3), label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
            return cell
        }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let table else {return}
            parent.selection = parent.results.indices.contains(table.selectedRow) ? parent.results[table.selectedRow].id : nil
        }
        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !updating, let descriptor = tableView.sortDescriptors.first,
                  let key = descriptor.key.flatMap(SearchSortColumn.init(rawValue:)) else {return}
            parent.sort = SearchSort(column: key, ascending: descriptor.ascending)
        }
        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems(); menuPath = nil; menuFileID = nil
            guard let table else {return}
            let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
            guard parent.results.indices.contains(row) else {return}
            let selected = parent.results[row]
            menuPath = selected.file.path
            menuFileID = selected.id
            for (title, action) in [("打开原文件", #selector(openMenu)), ("在 Finder 中显示", #selector(revealMenu)), ("复制路径", #selector(copyMenu))] {
                let item = NSMenuItem(title: title, action: action, keyEquivalent: ""); item.target = self; menu.addItem(item)
            }
            menu.addItem(.separator())
            let retryItem = NSMenuItem(title: "重新解析此文件", action: #selector(retryMenu), keyEquivalent: "")
            retryItem.target = self
            retryItem.isEnabled = !selected.file.excluded
            menu.addItem(retryItem)
        }
        @objc func openSelected() {
            guard let table, parent.results.indices.contains(table.clickedRow) else {return}
            parent.open(parent.results[table.clickedRow].file.path)
        }
        @objc private func openMenu() {if let menuPath {parent.open(menuPath)}}
        @objc private func revealMenu() {if let menuPath {parent.reveal(menuPath)}}
        @objc private func copyMenu() {if let menuPath {parent.copy(menuPath)}}
        @objc private func retryMenu() {if let menuFileID {parent.retry(menuFileID)}}
        private func icon(_ ext: String) -> String {
            if ext == "pdf" {return "doc.richtext"}
            if Formats.sheet.contains(ext) {return "tablecells"}
            if Formats.slide.contains(ext) {return "rectangle.on.rectangle"}
            return "doc.text"
        }
        private func statusText(_ file: FileRecord) -> String {
            let states = ["ready":"正文可用", "cached":"沿用旧索引", "queued":"待索引", "parsing":"提取中", "cloud":"待下载", "partial":"部分可用", "limited":"已截断", "error":"解析失败"]
            return (states[file.status] ?? file.status) + (file.stale ? " · 旧缓存" : "")
        }
    }
}

private final class ResultsNSTableView: NSTableView {
    var hasUserCustomizedColumns = false
    private var isAdjustingFlexibleColumns = false

    override func resize(withOldSuperviewSize oldSize: NSSize) {
        super.resize(withOldSuperviewSize: oldSize)
        adjustFlexibleColumnsIfNeeded()
        updateFrameWidthToFitColumns()
    }

    override func layout() {
        super.layout()
        adjustFlexibleColumnsIfNeeded()
        updateFrameWidthToFitColumns()
    }

    override func sizeToFit() {
        adjustFlexibleColumnsIfNeeded()
        updateFrameWidthToFitColumns()
    }

    func handleColumnDidResize() {
        guard !isAdjustingFlexibleColumns else { return }
        hasUserCustomizedColumns = true
        updateFrameWidthToFitColumns()
    }

    func columnsTotalWidth() -> CGFloat {
        tableColumns.reduce(0) { $0 + $1.width + intercellSpacing.width }
    }

    func updateFrameWidthToFitColumns() {
        let clipWidth = enclosingScrollView?.contentView.bounds.width ?? enclosingScrollView?.contentSize.width ?? 0
        let targetWidth = max(clipWidth, columnsTotalWidth())
        if abs(frame.size.width - targetWidth) > 0.5 {
            setFrameSize(NSSize(width: targetWidth, height: frame.size.height))
        }
    }

    private func adjustFlexibleColumnsIfNeeded() {
        guard !isAdjustingFlexibleColumns, !hasUserCustomizedColumns else { return }
        let clipWidth = enclosingScrollView?.contentView.bounds.width ?? enclosingScrollView?.contentSize.width ?? 0
        guard clipWidth > 1 else { return }
        let flexColumns = tableColumns.filter { $0.resizingMask.contains(.autoresizingMask) }
        guard !flexColumns.isEmpty else { return }
        let fixedWidth = tableColumns
            .filter { !$0.resizingMask.contains(.autoresizingMask) }
            .reduce(0) { $0 + $1.width } + CGFloat(tableColumns.count) * intercellSpacing.width
        let flexMinTotal = flexColumns.reduce(0) { $0 + $1.minWidth }
        let extra = max(0, (clipWidth - fixedWidth) - flexMinTotal)
        let share = extra / CGFloat(flexColumns.count)

        isAdjustingFlexibleColumns = true
        let wasAutosaving = autosaveTableColumns
        autosaveTableColumns = false
        defer {
            autosaveTableColumns = wasAutosaving
            isAdjustingFlexibleColumns = false
        }
        for column in flexColumns {
            let targetWidth = max(column.minWidth, column.minWidth + share)
            if abs(column.width - targetWidth) > 0.5 {
                column.width = targetWidth
            }
        }
    }
}
