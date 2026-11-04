import Foundation
import CPlatform

public enum Paths {
    /// Foundation standardizes /private/var and /private/tmp only while a leaf exists.
    /// Resolve the nearest existing ancestor so deleted and live event paths share one identity.
    public static func canonical(_ path:String)->String {
        var cursor=URL(fileURLWithPath:path).standardizedFileURL
        var suffix:[String]=[]
        while cursor.path != "/" && wm_file_info(cursor.path).error != 0 {
            suffix.append(cursor.lastPathComponent);cursor.deleteLastPathComponent()
        }
        var result=cursor.standardizedFileURL.path
        for component in suffix.reversed() {result=(result as NSString).appendingPathComponent(component)}
        return result
    }
}
