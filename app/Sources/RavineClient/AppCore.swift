internal import CRavineClient
import Foundation

// What the app shares with every other host of a window (`engine/src/appcore/`). None of it needs a started
// library.

/// Reads the recipes registered in `dataDirectory` as `ravine_recipes_list` answers them
/// (`engine/src/appcore/recipes.zig`).
public func readRecipes<Answer: Decodable>(_ type: Answer.Type, dataDirectory: String) throws(RavineError) -> Answer {
    var out = emptyBuf
    let status = withRavineStr(dataDirectory) { ravine_recipes_list($0, &out) }
    return try decodeLooseJSON(type, status: status, out: &out, failureMessage: "unreadable list of recipes")
}

/// What a text is checked as (`RavineTextKind`).
public struct TextKind: Sendable {
    fileprivate let raw: Int32

    private init(_ kind: RavineTextKind) { raw = Int32(kind.rawValue) }

    public static let envVar = TextKind(RAVINE_TEXT_ENV_VAR)
    public static let servicePort = TextKind(RAVINE_TEXT_SERVICE_PORT)
    public static let serviceName = TextKind(RAVINE_TEXT_SERVICE_NAME)
    public static let ruleMethod = TextKind(RAVINE_TEXT_RULE_METHOD)
    public static let rulePath = TextKind(RAVINE_TEXT_RULE_PATH)
    public static let ruleField = TextKind(RAVINE_TEXT_RULE_FIELD)
    public static let namedTool = TextKind(RAVINE_TEXT_NAMED_TOOL)
    public static let guestPath = TextKind(RAVINE_TEXT_GUEST_PATH)
    public static let portRange = TextKind(RAVINE_TEXT_PORT_RANGE)
    public static let link = TextKind(RAVINE_TEXT_LINK)

    /// Whether `text` is one.
    public func takes(_ text: String) -> Bool { refusal(of: text) == nil }

    /// Why `text` is none, in the word `ravine_text_check` gives; nil when it is one.
    public func refusal(of text: String) -> String? {
        refusedWord(withRavineStr(text) { ravine_text_check(raw, $0) })
    }
}

/// Why there is no room to attach one more secret to a computer that holds `held`, in the word
/// `ravine_attach_check` gives; nil when there is.
public func attachRefusal(held: Int, attachments: Int, operations: Int) -> String? {
    refusedWord(ravine_attach_check(
        UInt32(clamping: held), UInt32(clamping: attachments), UInt32(clamping: operations)))
}

/// The path to export to for a file at `path`, as `ravine_export_path` gives it: the message of an
/// `invalidInput` is its word for why there is none. Touches the disk: call it off the main actor.
public func exportPath(for path: String) throws(RavineError) -> String {
    var out = emptyBuf
    let status = withRavineStr(path) { ravine_export_path($0, &out) }
    let resolved = consumeBuffer(&out)
    try checkStatus(status)
    return String(decoding: resolved, as: UTF8.self)
}

/// What the preview of a computer's ports is held to, asked and answered as `ravine_preview_check` does.
public func checkPreview<Answer: Decodable>(_ type: Answer.Type, request: Data) throws(RavineError) -> Answer {
    var out = emptyBuf
    let status = withRavineStr(request) { ravine_preview_check($0, &out) }
    return try decodeLooseJSON(type, status: status, out: &out, failureMessage: "unreadable answer to a preview's check")
}

/// What the lines held of a record say of its computer's files, asked and answered as `ravine_line_places`
/// does.
public func askLinePlaces<Answer: Decodable>(_ type: Answer.Type, request: Data) throws(RavineError) -> Answer {
    var out = emptyBuf
    let status = withRavineStr(request) { ravine_line_places($0, &out) }
    return try decodeLooseJSON(type, status: status, out: &out, failureMessage: "unreadable places of a record's lines")
}

/// Where the lines of a receipt lie, asked and answered as `ravine_receipt_cut` does.
public func cutReceipt<Answer: Decodable>(_ type: Answer.Type, request: Data) throws(RavineError) -> Answer {
    var out = emptyBuf
    let status = withRavineStr(request) { ravine_receipt_cut($0, &out) }
    return try decodeLooseJSON(type, status: status, out: &out, failureMessage: "unreadable cut of a receipt")
}

/// The message of `status`, freed: the word a check refuses with. Nil when the status is `RAVINE_OK`.
private func refusedWord(_ status: RavineStatus) -> String? {
    var message = status.message
    let word = consumeBuffer(&message)
    return status.code == Int32(RAVINE_OK.rawValue) ? nil : String(decoding: word, as: UTF8.self)
}
