//! Reachability root for `list_dir` / `gitignore` so `zig build test` runs
//! those blocks without compiling the query/MCP suites.
test {
    _ = @import("list_dir.zig");
    _ = @import("gitignore.zig");
    _ = @import("mcp_list_dir.zig");
}

const std = @import("std");
const gitignore = @import("gitignore.zig");

test "issue-780: gitignore: trailing /** must not ignore the directory itself, so a negated child is re-included" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const rules = try gitignore.parse(a, "/dist/**\n!/dist/.gitkeep\n", "/work");

    try std.testing.expect(try gitignore.ignored(a, rules, "/work", "/work/dist/app.js", false));
    try std.testing.expect(!try gitignore.ignored(a, rules, "/work", "/work/dist", true));
    try std.testing.expect(!try gitignore.ignored(a, rules, "/work", "/work/dist/.gitkeep", false));

    const mid = try gitignore.parse(a, "a/**/b\n", "/work");
    try std.testing.expect(try gitignore.ignored(a, mid, "/work", "/work/a/b", false));
    try std.testing.expect(try gitignore.ignored(a, mid, "/work", "/work/a/x/y/b", false));
}
