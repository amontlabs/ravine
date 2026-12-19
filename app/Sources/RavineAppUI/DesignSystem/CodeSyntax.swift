import SwiftUI

enum CodeLanguage: Sendable {
    case json, plain
}

/// Pure single-line JSON highlighter for recorded payloads; lines past `maximumHighlightedLength` stay plain mono ink.
enum CodeSyntax {
    static let maximumHighlightedLength = 16 * 1024
    private static let literalKeywords: Set<String> = ["true", "false", "null"]

    static func render(_ code: String, language: CodeLanguage = .json, palette: Palette) -> AttributedString {
        guard !code.isEmpty else { return AttributedString() }
        guard language == .json, code.utf8.count <= maximumHighlightedLength else {
            var run = AttributedString(code)
            run[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = palette.color(.ink)
            return run
        }

        let chars = Array(code)
        var runs: [(Range<Int>, Palette.Token)] = []
        func emit(_ range: Range<Int>, _ token: Palette.Token) {
            guard !range.isEmpty else { return }
            if let last = runs.last, last.1 == token, last.0.upperBound == range.lowerBound {
                runs[runs.count - 1] = (last.0.lowerBound..<range.upperBound, token)
            } else {
                runs.append((range, token))
            }
        }

        var index = 0
        while index < chars.count {
            let char = chars[index]
            if char == "\"" {
                var end = index + 1
                while end < chars.count, chars[end] != "\"" {
                    end += chars[end] == "\\" ? 2 : 1
                }
                end = min(end + 1, chars.count)
                var cursor = end
                while cursor < chars.count, chars[cursor].isWhitespace { cursor += 1 }
                emit(index..<end, cursor < chars.count && chars[cursor] == ":" ? .synFn : .synStr)
                index = end
            } else if char.isLetter || char == "_" || char == "$" {
                var end = index + 1
                while end < chars.count, chars[end].isLetter || chars[end].isNumber || chars[end] == "_" || chars[end] == "$" {
                    end += 1
                }
                let word = String(chars[index..<end])
                emit(index..<end, literalKeywords.contains(word) ? .synKw : .ink)
                index = end
            } else if char.isNumber {
                var end = index + 1
                while end < chars.count, chars[end].isNumber || chars[end].isLetter || chars[end] == "." || chars[end] == "_" {
                    end += 1
                }
                emit(index..<end, .synNum)
                index = end
            } else {
                emit(index..<(index + 1), char.isWhitespace ? .ink : .ink2)
                index += 1
            }
        }

        var out = AttributedString()
        for (range, token) in runs {
            var run = AttributedString(String(chars[range]))
            run[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = palette.color(token)
            out.append(run)
        }
        return out
    }
}
