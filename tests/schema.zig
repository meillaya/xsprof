//! Schema-conformance root for the committed A/B scenario contract.
//!
//! `schemas/xsprof/ab-scenario.v1.schema.json` is the product's only wire
//! schema; the fixture under `fixtures/ab/` must validate against it and an
//! unknown field must fail closed.

const std = @import("std");
const schema = @import("xsprof-schema");

const max_bytes = 8 * 1024 * 1024;

fn readFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(max_bytes));
}

test "ab scenario schema is canonical and the fixture validates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const schema_text = try readFile(allocator, "schemas/xsprof/ab-scenario.v1.schema.json");
    var document = try schema.Schema.parse(allocator, schema_text);
    defer document.deinit();
    const fixture = try readFile(allocator, "fixtures/ab/smoke.scenario.json");
    try document.validateText(fixture);
}

test "an unknown top-level field fails closed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const schema_text = try readFile(allocator, "schemas/xsprof/ab-scenario.v1.schema.json");
    var document = try schema.Schema.parse(allocator, schema_text);
    defer document.deinit();
    const fixture = try readFile(allocator, "fixtures/ab/smoke.scenario.json");
    const invalid = try std.mem.replaceOwned(u8, allocator, fixture, "\"runs\":3", "\"runs\":3,\"unexpected\":1");
    try std.testing.expectError(error.ValidationFailed, document.validateText(invalid));
}
