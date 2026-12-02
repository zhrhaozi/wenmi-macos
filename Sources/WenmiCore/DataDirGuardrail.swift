import Foundation
import CPlatform

public enum DataDirGuardrail {
    public static func isIsolatedTestBuild(bundle: Bundle = .main, executablePath: String? = CommandLine.arguments.first) -> Bool {
        #if WENMI_ISOLATED_TEST_BUILD
        return true
        #else
        if (bundle.object(forInfoDictionaryKey: "WenmiIsolatedTestBuild") as? Bool) == true {
            return true
        }
        if let number = bundle.object(forInfoDictionaryKey: "WenmiIsolatedTestBuild") as? NSNumber, number.boolValue {
            return true
        }
        var candidatePaths: [String] = []
        if let executablePath, !executablePath.isEmpty {
            if executablePath.contains("/") {
                candidatePaths.append(executablePath)
            } else if let bundleExec = bundle.executableURL?.path, !bundleExec.isEmpty {
                candidatePaths.append(bundleExec)
            } else {
                candidatePaths.append(executablePath)
            }
        } else if let bundleExec = bundle.executableURL?.path, !bundleExec.isEmpty {
            candidatePaths.append(bundleExec)
        }
        for rawExec in candidatePaths {
            let resolvedExec = URL(fileURLWithPath: rawExec).resolvingSymlinksInPath()
            let plistURL = resolvedExec.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Info.plist")
            if let data = try? Data(contentsOf: plistURL),
               let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                if (dict["WenmiIsolatedTestBuild"] as? Bool) == true {
                    return true
                }
                if let number = dict["WenmiIsolatedTestBuild"] as? NSNumber, number.boolValue {
                    return true
                }
            }
        }
        return false
        #endif
    }

    public static func resolveUserPath(_ raw: String?) -> URL? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let absolute: String
        if expanded.hasPrefix("/") {
            absolute = expanded
        } else {
            let cwd = FileManager.default.currentDirectoryPath
            absolute = cwd.hasSuffix("/") ? cwd + expanded : cwd + "/" + expanded
        }
        return URL(fileURLWithPath: absolute, isDirectory: true)
    }

    public static func validateDataDirectory(_ url: URL?, isolatedTestBuild: Bool) throws -> URL {
        guard let url, !url.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if isolatedTestBuild {
                throw WMError.message("隔离测试包禁止使用默认数据目录，必须显式指定独立测试目录（WENMI_DATA_DIR 或 --data）")
            }
            return defaultProductionURL()
        }
        let rawPath: String
        if let base = url.baseURL {
            let basePath = base.path
            rawPath = basePath.hasSuffix("/") ? basePath + url.relativePath : basePath + "/" + url.relativePath
        } else {
            rawPath = url.path
        }
        let expandedPath: String
        if rawPath.hasPrefix("~") {
            expandedPath = (rawPath as NSString).expandingTildeInPath
        } else if !rawPath.hasPrefix("/") {
            let cwd = FileManager.default.currentDirectoryPath
            expandedPath = cwd.hasSuffix("/") ? cwd + rawPath : cwd + "/" + rawPath
        } else {
            expandedPath = rawPath
        }
        guard isolatedTestBuild else {
            let lexicalPath = normalizePath(URL(fileURLWithPath: expandedPath).standardizedFileURL.path)
            return URL(fileURLWithPath: lexicalPath, isDirectory: true)
        }
        let forbiddenRoots = computeForbiddenRoots()
        let cleanedInput = stripDuplicateSlashes(expandedPath)
        if isForbidden(cleanedInput, forbiddenRoots: forbiddenRoots) {
            throw WMError.message("隔离测试包禁止访问正式数据目录：\(cleanedInput)")
        }
        let resolvedPath = try resolvePathSafely(cleanedInput, forbiddenRoots: forbiddenRoots)
        return URL(fileURLWithPath: resolvedPath, isDirectory: true)
    }

    private static func defaultProductionURL() -> URL {
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            return appSupport.appendingPathComponent("Wenmi", isDirectory: true)
        }
        let fallback = ("~/Library/Application Support/Wenmi" as NSString).expandingTildeInPath
        return URL(fileURLWithPath: fallback, isDirectory: true)
    }

    private static func normalizePath(_ path: String) -> String {
        var s = URL(fileURLWithPath: path).standardizedFileURL.path
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s
    }

    private static func stripDuplicateSlashes(_ path: String) -> String {
        var result = ""
        result.reserveCapacity(path.count)
        var prevSlash = false
        for ch in path {
            if ch == "/" {
                if !prevSlash { result.append(ch) }
                prevSlash = true
            } else {
                result.append(ch)
                prevSlash = false
            }
        }
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result.isEmpty ? "/" : result
    }

    private static func canonicalComparable(_ path: String) -> String {
        var s = path.precomposedStringWithCanonicalMapping.lowercased()
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s
    }

    private static func computeForbiddenRoots() -> [String] {
        var roots: [String] = []
        let homeTilde = ("~/Library/Application Support/Wenmi" as NSString).expandingTildeInPath
        roots.append(normalizePath(homeTilde))
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            roots.append(normalizePath(appSupport.appendingPathComponent("Wenmi", isDirectory: true).path))
            let resolvedParent = appSupport.resolvingSymlinksInPath()
            roots.append(normalizePath(resolvedParent.appendingPathComponent("Wenmi", isDirectory: true).path))
        }
        var seen = Set<String>()
        return roots.filter { seen.insert(canonicalComparable($0)).inserted }
    }

    private static func isForbidden(_ path: String, forbiddenRoots: [String]) -> Bool {
        let candidate = canonicalComparable(path)
        for root in forbiddenRoots {
            let r = canonicalComparable(root)
            if candidate == r || candidate.hasPrefix(r + "/") {
                return true
            }
        }
        return false
    }

    private static func resolvePathSafely(_ lexicalPath: String, forbiddenRoots: [String]) throws -> String {
        var queue = lexicalPath.split(separator: "/").map(String.init)
        var resolvedStack: [(name: String, exists: Bool)] = []
        var expansions = 0
        while !queue.isEmpty {
            let part = queue.removeFirst()
            if part.isEmpty || part == "." { continue }
            if part == ".." {
                if !resolvedStack.isEmpty { resolvedStack.removeLast() }
                continue
            }
            let prefix = resolvedStack.isEmpty ? "" : "/" + resolvedStack.map(\.name).joined(separator: "/")
            let candidate = prefix + "/" + part
            if isForbidden(candidate, forbiddenRoots: forbiddenRoots) {
                throw WMError.message("隔离测试包禁止访问正式数据目录：\(candidate)")
            }
            let parentExists = resolvedStack.last?.exists ?? true
            if parentExists {
                let info = wm_file_info(candidate)
                if info.error == 0 && (info.mode & 0o170000) == 0o120000 {
                    expansions += 1
                    guard expansions <= 40 else { throw WMError.message("数据目录符号链接层级过深") }
                    let target = try FileManager.default.destinationOfSymbolicLink(atPath: candidate)
                    let targetParts = target.split(separator: "/").map(String.init)
                    if target.hasPrefix("/") {
                        resolvedStack.removeAll()
                    }
                    queue = targetParts + queue
                    continue
                }
                resolvedStack.append((part, info.error == 0))
            } else {
                resolvedStack.append((part, false))
            }
        }
        let finalPath = resolvedStack.isEmpty ? "/" : "/" + resolvedStack.map(\.name).joined(separator: "/")
        if isForbidden(finalPath, forbiddenRoots: forbiddenRoots) {
            throw WMError.message("隔离测试包禁止访问正式数据目录：\(finalPath)")
        }
        return finalPath
    }
}
