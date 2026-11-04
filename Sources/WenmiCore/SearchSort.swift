import Foundation

public enum SearchSortColumn: String, CaseIterable, Sendable {
    case name, modified, directory, type, size
    public var title: String {
        switch self {
        case .name: return "名称"
        case .modified: return "修改日期"
        case .directory: return "目录"
        case .type: return "类型"
        case .size: return "大小"
        }
    }
}

public struct SearchSort: Equatable, Sendable {
    public var column: SearchSortColumn
    public var ascending: Bool
    public init(column: SearchSortColumn = .modified, ascending: Bool = false) {
        self.column = column; self.ascending = ascending
    }
    // Only allowlisted expressions enter SQL. Sort all candidates before pagination.
    var sqlOrder: String {
        let expression: String
        switch column {
        case .name: expression = "wenmi_name(files.path) COLLATE WENMI_NATURAL"
        case .modified: expression = "files.modified"
        case .directory: expression = "wenmi_directory(files.path) COLLATE WENMI_NATURAL"
        case .type: expression = "files.ext COLLATE WENMI_NATURAL"
        case .size: expression = "files.size"
        }
        return expression + (ascending ? " ASC" : " DESC") + ", files.path COLLATE WENMI_NATURAL ASC, files.id ASC"
    }
}
