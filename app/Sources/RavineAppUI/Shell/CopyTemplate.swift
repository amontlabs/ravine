import Foundation
import RavineAppCore
import RavineClient

enum CopyTemplate {
    /// `fill("Let {computer} reach port {port}", ["computer": "dev-box", "port": "1"])`. A value is
    /// written as it is: one that holds `{port}`, as a file's name may, is not filled in turn.
    static func fill(_ template: String, _ values: [String: String]) -> String {
        var out = ""
        var rest = template[...]
        while let open = rest.firstIndex(of: "{") {
            out += rest[..<open]
            rest = rest[open...]
            let inside = rest.dropFirst()
            if let close = inside.firstIndex(of: "}"), let value = values[String(inside[..<close])] {
                out += value
                rest = inside[inside.index(after: close)...]
            } else {
                out += "{"
                rest = inside
            }
        }
        return out + rest
    }
}
