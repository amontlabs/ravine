//! Panels (`declarative-extensions-need-no-computer`): what an extension shows of the record, as
//! data. A panel's spec names fields of the record and operations from a fixed list (`spec.zig`),
//! and the engine folds the record's lines into it as they are read (`eval.zig`), in fixed
//! memory, into one JSON output that the app and the `ravine` command both show as it is.
//!
//! Nothing here runs code of the extension, reaches the system or allocates past what its caller
//! gives once: a spec and an evaluator are each one value of fixed size.

const std = @import("std");

pub const spec = @import("spec.zig");
pub const eval = @import("eval.zig");

pub const Panel = spec.Panel;
pub const Evaluator = eval.Evaluator;
pub const parse = spec.parse;

/// Writes every field of an anonymous struct literal into a JSON object already begun.
pub fn writeObjectFields(jw: *std.json.Stringify, fields: anytype) std.Io.Writer.Error!void {
    const info = @typeInfo(@TypeOf(fields)).@"struct";
    inline for (info.field_names) |name| {
        try jw.objectField(name);
        try jw.write(@field(fields, name));
    }
}

test {
    _ = spec;
    _ = eval;
    _ = @import("panels_test.zig");
}
