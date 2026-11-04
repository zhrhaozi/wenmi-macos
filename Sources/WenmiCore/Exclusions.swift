import Foundation

public struct ExclusionPolicy:Sendable {
    public static let defaults=".git\nnode_modules\n.Trash\n.DS_Store\n.build\ntarget\n__pycache__"
    let rules:[String]
    public init(_ value:String) {rules=value.components(separatedBy:.newlines).map{$0.trimmingCharacters(in:.whitespacesAndNewlines)}.filter{!$0.isEmpty}}
    public func excludes(_ path:String,root:String) -> Bool {
        let url=URL(fileURLWithPath:Paths.canonical(path))
        let rootURL=URL(fileURLWithPath:Paths.canonical(root))
        guard url.path==rootURL.path || url.path.hasPrefix(rootURL.path+"/") else {return true}
        let relative=String(url.path.dropFirst(rootURL.path.count)).trimmingCharacters(in:CharacterSet(charactersIn:"/"))
        let components=relative.components(separatedBy:"/")
        if components.contains(where:{$0.hasPrefix("~$") || $0.hasPrefix(".~")}) {return true}
        for rule in rules {
            let expanded=(rule as NSString).expandingTildeInPath.trimmingCharacters(in:CharacterSet(charactersIn:"/"))
            if rule.hasPrefix("/") || rule.hasPrefix("~/") {
                let absolute=Paths.canonical((rule as NSString).expandingTildeInPath)
                if url.path==absolute || url.path.hasPrefix(absolute+"/") {return true}
            } else if rule.contains("/") {
                if relative==expanded || relative.hasPrefix(expanded+"/") {return true}
            } else if components.contains(rule) {return true}
        }
        // Events inside packages follow the same rule as full enumeration.
        var parent=url.deletingLastPathComponent()
        while parent.path != rootURL.path && parent.path.hasPrefix(rootURL.path+"/") {
            if (try? parent.resourceValues(forKeys:[.isPackageKey]).isPackage)==true {return true}
            parent.deleteLastPathComponent()
        }
        return false
    }
}
