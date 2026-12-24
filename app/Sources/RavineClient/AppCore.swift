internal import CRavineClient

/// Reads the recipes registered in `dataDirectory` as `ravine_recipes_list` answers them
/// (`engine/src/appcore/recipes.zig`). Needs no started library.
public func readRecipes<Answer: Decodable>(_ type: Answer.Type, dataDirectory: String) throws(RavineError) -> Answer {
    var out = emptyBuf
    let status = withRavineStr(dataDirectory) { ravine_recipes_list($0, &out) }
    return try decodeLooseJSON(type, status: status, out: &out, failureMessage: "unreadable list of recipes")
}
