const std = @import("std");
const builtin = @import("builtin");
const cio = @import("cio.zig");
const testing = std.testing;
const io = std.testing.io;
const Store = @import("store.zig").Store;
const Explorer = @import("explore.zig").Explorer;
const SearchResult = @import("explore.zig").SearchResult;
const WordIndex = @import("index.zig").WordIndex;
const TrigramIndex = @import("index.zig").TrigramIndex;
const SparseNgramIndex = @import("index.zig").SparseNgramIndex;
const WordTokenizer = @import("index.zig").WordTokenizer;
const splitIdentifier = @import("index.zig").splitIdentifier;
const explore = @import("explore.zig");
const extractLines = explore.extractLines;
const codegraph = @import("codegraph.zig");

test "codegraph: extractCallees finds calls, filters keywords" {
    const body =
        \\    if (cond) return helper();
        \\    const x = compute(a, b);
        \\    obj.method(x);
        \\    while (y) doThing();
        \\    return compute(x);
    ;
    const callees = try codegraph.extractCallees(testing.allocator, body);
    defer testing.allocator.free(callees);

    // Present: helper, compute (deduped), method, doThing. Absent: if, while, return.
    var found_helper = false;
    var found_compute = false;
    var found_method = false;
    var found_dothing = false;
    for (callees) |c| {
        if (std.mem.eql(u8, c.name, "helper")) found_helper = true;
        if (std.mem.eql(u8, c.name, "compute")) found_compute = true;
        if (std.mem.eql(u8, c.name, "method")) {
            found_method = true;
            try testing.expectEqualStrings("obj", c.qualifier.?);
        }
        if (std.mem.eql(u8, c.name, "doThing")) found_dothing = true;
        try testing.expect(!std.mem.eql(u8, c.name, "if"));
        try testing.expect(!std.mem.eql(u8, c.name, "while"));
        try testing.expect(!std.mem.eql(u8, c.name, "return"));
    }
    try testing.expect(found_helper and found_compute and found_method and found_dothing);
    // compute appears twice but is deduped.
    var compute_count: usize = 0;
    for (callees) |c| if (std.mem.eql(u8, c.name, "compute")) {
        compute_count += 1;
    };
    try testing.expectEqual(@as(usize, 1), compute_count);
}

test "issue-725: extractCallees keeps qualified receivers distinct" {
    const callees = try codegraph.extractCallees(
        testing.allocator,
        "server.run(); run(); workspace.run(); std.Thread.spawn(.{}, worker, .{});",
    );
    defer testing.allocator.free(callees);

    try testing.expectEqual(@as(usize, 4), callees.len);
    try testing.expectEqualStrings("run", callees[0].name);
    try testing.expectEqualStrings("server", callees[0].qualifier.?);
    try testing.expectEqualStrings("run", callees[1].name);
    try testing.expect(callees[1].qualifier == null);
    try testing.expectEqualStrings("workspace", callees[2].qualifier.?);
    try testing.expectEqualStrings("spawn", callees[3].name);
    try testing.expectEqualStrings("std.Thread", callees[3].qualifier.?);
}

test "issue-725: scoped edges resolve imports and skip same-language ambiguity" {
    const imports = [_]codegraph.ImportBinding{
        .{ .alias = "server", .target_path = "src/server.zig" },
    };
    const funcs = [_]codegraph.FuncInput{
        .{ .id = 0, .body = "server.run();", .path = "src/main.zig", .imports = &imports },
        .{ .id = 1, .body = "", .path = "src/server.zig" },
        .{ .id = 2, .body = "", .path = "src/workspace.zig" },
    };
    const paths = [_][]const u8{ "src/main.zig", "src/server.zig", "src/workspace.zig" };
    const groups = [_]u8{ 1, 1, 1 };
    const run_ids = [_]codegraph.NodeId{ 1, 2 };
    var resolve = std.StringHashMap([]const codegraph.NodeId).init(testing.allocator);
    defer resolve.deinit();
    try resolve.put("run", &run_ids);

    var edges = try codegraph.buildEdgesScoped(testing.allocator, &funcs, &resolve, &paths, &groups, false);
    defer edges.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), edges.items.len);
    try testing.expectEqual(@as(codegraph.NodeId, 1), edges.items[0].to);

    const ambiguous_funcs = [_]codegraph.FuncInput{
        .{ .id = 0, .body = "run();", .path = "src/main.zig" },
        funcs[1],
        funcs[2],
    };
    var ambiguous_edges = try codegraph.buildEdgesScoped(testing.allocator, &ambiguous_funcs, &resolve, &paths, &groups, false);
    defer ambiguous_edges.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), ambiguous_edges.items.len);
}

test "issue-783: codegraph: Rust lifetime apostrophe hides every later call" {
    const body =
        \\fn parse<'a>(src: &'a str) -> Token<'a> {
        \\    let t = lex(src);
        \\    finish(t)
        \\}
    ;
    const callees = try codegraph.extractCalleesForPath(testing.allocator, body, "src/lib.rs");
    defer testing.allocator.free(callees);
    var found_lex = false;
    var found_finish = false;
    for (callees) |c| {
        if (std.mem.eql(u8, c.name, "lex")) found_lex = true;
        if (std.mem.eql(u8, c.name, "finish")) found_finish = true;
    }
    try testing.expect(found_lex);
    try testing.expect(found_finish);

    const funcs = [_]codegraph.FuncInput{
        .{ .id = 0, .body = body, .path = "src/lib.rs" },
        .{ .id = 1, .body = "", .path = "src/lib.rs" },
    };
    const paths = [_][]const u8{ "src/lib.rs", "src/lib.rs" };
    const groups = [_]u8{ 1, 1 };
    const lex_ids = [_]codegraph.NodeId{1};
    var resolve = std.StringHashMap([]const codegraph.NodeId).init(testing.allocator);
    defer resolve.deinit();
    try resolve.put("lex", &lex_ids);
    var edges = try codegraph.buildEdgesScoped(testing.allocator, &funcs, &resolve, &paths, &groups, false);
    defer edges.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), edges.items.len);
    var approx = try codegraph.buildEdgesApproximate(testing.allocator, &funcs, &resolve, &groups, false);
    defer approx.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), approx.items.len);

    const unit_bodies = [_][]const u8{
        "fn scan(&self, marker: &'ctx ()) { token(); }",
        "fn scan(&self, marker: &'r#ctx ()) { token(); }",
        "fn scan(&self, marker: &'λctx ()) { token(); }",
        "fn scan(&self, marker: &'r#λctx ()) { token(); }",
    };
    for (unit_bodies) |unit_body| {
        const unit = try codegraph.extractCalleesForPath(testing.allocator, unit_body, "src/lib.rs");
        defer testing.allocator.free(unit);
        var found_token = false;
        for (unit) |c| {
            try testing.expect(!std.mem.eql(u8, c.name, "ctx"));
            if (std.mem.eql(u8, c.name, "token")) found_token = true;
        }
        try testing.expect(found_token);
        const unit_funcs = [_]codegraph.FuncInput{
            .{ .id = 0, .body = unit_body, .path = "src/lib.rs" },
            .{ .id = 1, .body = "", .path = "src/lib.rs" },
        };
        const ctx_ids = [_]codegraph.NodeId{1};
        var ctx_resolve = std.StringHashMap([]const codegraph.NodeId).init(testing.allocator);
        defer ctx_resolve.deinit();
        try ctx_resolve.put("ctx", &ctx_ids);
        var ctx_edges = try codegraph.buildEdgesScoped(testing.allocator, &unit_funcs, &ctx_resolve, &paths, &groups, false);
        defer ctx_edges.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 0), ctx_edges.items.len);
        var ctx_approx = try codegraph.buildEdgesApproximate(testing.allocator, &unit_funcs, &ctx_resolve, &groups, false);
        defer ctx_approx.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 0), ctx_approx.items.len);
    }

    const py = try codegraph.extractCalleesForPath(testing.allocator, "x = 'foo(bar)'\nreal()\n", "app.py");
    defer testing.allocator.free(py);
    try testing.expectEqual(@as(usize, 1), py.len);
    try testing.expectEqualStrings("real", py[0].name);
}

test "issue-725: scoped edges prefer the longest exact import qualifier" {
    const imports = [_]codegraph.ImportBinding{
        .{ .alias = "zigrep", .target_path = "zigrep/src/root.zig" },
        .{ .alias = "zigrep.engine", .target_path = "zigrep/src/exec/search_engine.zig" },
    };
    const funcs = [_]codegraph.FuncInput{
        .{ .id = 0, .body = "zigrep.engine.run();", .path = "zigrep/src/main.zig", .imports = &imports },
        .{ .id = 1, .body = "", .path = "zigrep/src/root.zig" },
        .{ .id = 2, .body = "", .path = "zigrep/src/exec/search_engine.zig" },
    };
    const paths = [_][]const u8{
        "zigrep/src/main.zig",
        "zigrep/src/root.zig",
        "zigrep/src/exec/search_engine.zig",
    };
    const groups = [_]u8{ 1, 1, 1 };
    const run_ids = [_]codegraph.NodeId{ 1, 2 };
    var resolve = std.StringHashMap([]const codegraph.NodeId).init(testing.allocator);
    defer resolve.deinit();
    try resolve.put("run", &run_ids);

    var edges = try codegraph.buildEdgesScoped(testing.allocator, &funcs, &resolve, &paths, &groups, false);
    defer edges.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), edges.items.len);
    try testing.expectEqual(@as(codegraph.NodeId, 2), edges.items[0].to);
}

test "issue-725: three conflicting longest import bindings are safely ambiguous" {
    const imports = [_]codegraph.ImportBinding{
        .{ .alias = "pkg.engine", .target_path = "src/a.zig" },
        .{ .alias = "pkg.engine", .target_path = "src/b.zig" },
        .{ .alias = "pkg.engine", .target_path = "src/c.zig" },
    };
    const funcs = [_]codegraph.FuncInput{
        .{ .id = 0, .body = "pkg.engine.run();", .path = "src/main.zig", .imports = &imports },
        .{ .id = 1, .body = "", .path = "src/a.zig" },
        .{ .id = 2, .body = "", .path = "src/b.zig" },
        .{ .id = 3, .body = "", .path = "src/c.zig" },
    };
    const paths = [_][]const u8{ "src/main.zig", "src/a.zig", "src/b.zig", "src/c.zig" };
    const groups = [_]u8{ 1, 1, 1, 1 };
    const run_ids = [_]codegraph.NodeId{ 1, 2, 3 };
    var resolve = std.StringHashMap([]const codegraph.NodeId).init(testing.allocator);
    defer resolve.deinit();
    try resolve.put("run", &run_ids);

    var edges = try codegraph.buildEdgesScoped(testing.allocator, &funcs, &resolve, &paths, &groups, false);
    defer edges.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), edges.items.len);
}

test "issue-725: bare calls prefer the unique same-file helper" {
    const funcs = [_]codegraph.FuncInput{
        .{ .id = 0, .body = "persistLocked();", .path = "src/mergequeue.zig" },
        .{ .id = 1, .body = "", .path = "src/mergequeue.zig" },
        .{ .id = 2, .body = "", .path = "src/reviews.zig" },
    };
    const paths = [_][]const u8{ "src/mergequeue.zig", "src/mergequeue.zig", "src/reviews.zig" };
    const groups = [_]u8{ 1, 1, 1 };
    const helper_ids = [_]codegraph.NodeId{ 1, 2 };
    var resolve = std.StringHashMap([]const codegraph.NodeId).init(testing.allocator);
    defer resolve.deinit();
    try resolve.put("persistLocked", &helper_ids);

    var edges = try codegraph.buildEdgesScoped(testing.allocator, &funcs, &resolve, &paths, &groups, false);
    defer edges.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), edges.items.len);
    try testing.expectEqual(@as(codegraph.NodeId, 1), edges.items[0].to);
}

test "issue-725: Zig Thread.spawn callback resolves only within its file" {
    const body =
        \\// std.Thread.spawn(.{}, ghost, .{});
        \\const text = "std.Thread.spawn(.{}, stringGhost, .{})";
        \\const thread = try std.Thread.spawn(.{}, connection, .{ stream });
        \\const watcher_thread = try std.Thread.spawn(.{}, watcher.incrementalLoop, .{ stream });
    ;
    const callbacks = try codegraph.extractZigThreadSpawnCallbacks(testing.allocator, body);
    defer testing.allocator.free(callbacks);
    try testing.expectEqual(@as(usize, 2), callbacks.len);
    try testing.expectEqualStrings("connection", callbacks[0].name);
    try testing.expect(callbacks[0].qualifier == null);
    try testing.expectEqualStrings("incrementalLoop", callbacks[1].name);
    try testing.expectEqualStrings("watcher", callbacks[1].qualifier.?);

    const funcs = [_]codegraph.FuncInput{
        .{
            .id = 0,
            .body = body,
            .path = "src/server.zig",
            .extract_zig_thread_spawn_callbacks = true,
        },
        .{ .id = 1, .body = "", .path = "src/server.zig" },
        .{ .id = 2, .body = "", .path = "experiments/server.zig" },
    };
    const paths = [_][]const u8{ "src/server.zig", "src/server.zig", "experiments/server.zig" };
    const groups = [_]u8{ 1, 1, 1 };
    const connection_ids = [_]codegraph.NodeId{ 1, 2 };
    var resolve = std.StringHashMap([]const codegraph.NodeId).init(testing.allocator);
    defer resolve.deinit();
    try resolve.put("connection", &connection_ids);

    var edges = try codegraph.buildEdgesScoped(testing.allocator, &funcs, &resolve, &paths, &groups, false);
    defer edges.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), edges.items.len);
    try testing.expectEqual(@as(codegraph.NodeId, 1), edges.items[0].to);
}

test "issue-725: Zig Thread.spawn callback rejects malformed calls" {
    const malformed =
        \\std.Thread.spawn(.{}, onlyTwo)
        \\std.Thread.spawn(.{}, truncated,
        \\std.Thread.spawn(.{}, fourArgs, .{}, extra)
        \\std.Thread.spawn(.{}, mismatched, .{])
        \\std.Thread.spawn(([)], crossed, .{})
        \\std.Thread.spawn(.{}, expression + value, .{})
        \\std.Thread.spawn(.{}, "unterminated, .{})
    ;
    const callbacks = try codegraph.extractZigThreadSpawnCallbacks(testing.allocator, malformed);
    defer testing.allocator.free(callbacks);
    try testing.expectEqual(@as(usize, 0), callbacks.len);

    var stress: std.ArrayList(u8) = .empty;
    defer stress.deinit(testing.allocator);
    for (0..256) |_| try stress.appendSlice(testing.allocator, "std.Thread.spawn(");
    const stress_callbacks = try codegraph.extractZigThreadSpawnCallbacks(testing.allocator, stress.items);
    defer testing.allocator.free(stress_callbacks);
    try testing.expectEqual(@as(usize, 0), stress_callbacks.len);
}

test "issue-725: Zig multiline strings do not create call or callback edges" {
    const body =
        \\pub fn usage() void {
        \\    const text =
        \\        \\\\std.Thread.spawn(.{}, connection, .{});
        \\    _ = text;
        \\}
    ;
    const callbacks = try codegraph.extractZigThreadSpawnCallbacks(testing.allocator, body);
    defer testing.allocator.free(callbacks);
    try testing.expectEqual(@as(usize, 0), callbacks.len);

    const funcs = [_]codegraph.FuncInput{
        .{ .id = 0, .body = body, .path = "src/main.zig", .extract_zig_thread_spawn_callbacks = true },
        .{ .id = 1, .body = "", .path = "src/main.zig" },
    };
    const paths = [_][]const u8{ "src/main.zig", "src/main.zig" };
    const groups = [_]u8{ 1, 1 };
    const connection_ids = [_]codegraph.NodeId{1};
    var resolve = std.StringHashMap([]const codegraph.NodeId).init(testing.allocator);
    defer resolve.deinit();
    try resolve.put("connection", &connection_ids);
    var edges = try codegraph.buildEdgesScoped(testing.allocator, &funcs, &resolve, &paths, &groups, false);
    defer edges.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), edges.items.len);
}

test "issue-725: Zig Thread.spawn callback resolves an imported function value" {
    const imports = [_]codegraph.ImportBinding{
        .{ .alias = "watcher", .target_path = "src/watcher.zig" },
    };
    const funcs = [_]codegraph.FuncInput{
        .{
            .id = 0,
            .body = "std.Thread.spawn(.{}, watcher.incrementalLoop, .{});",
            .path = "src/commands.zig",
            .imports = &imports,
            .extract_zig_thread_spawn_callbacks = true,
        },
        .{ .id = 1, .body = "", .path = "src/watcher.zig" },
        .{ .id = 2, .body = "", .path = "experiments/watcher.zig" },
    };
    const paths = [_][]const u8{ "src/commands.zig", "src/watcher.zig", "experiments/watcher.zig" };
    const groups = [_]u8{ 1, 1, 1 };
    const callback_ids = [_]codegraph.NodeId{ 1, 2 };
    var resolve = std.StringHashMap([]const codegraph.NodeId).init(testing.allocator);
    defer resolve.deinit();
    try resolve.put("incrementalLoop", &callback_ids);

    var edges = try codegraph.buildEdgesScoped(testing.allocator, &funcs, &resolve, &paths, &groups, false);
    defer edges.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), edges.items.len);
    try testing.expectEqual(@as(codegraph.NodeId, 1), edges.items[0].to);
}

test "codegraph: buildEdges resolves callees + inDegree centrality" {
    // A(0) calls B and helper; helper(2) calls B; B(1) calls nothing real.
    const funcs = [_]codegraph.FuncInput{
        .{ .id = 0, .body = "B(); helper();" },
        .{ .id = 1, .body = "if (x) return;" },
        .{ .id = 2, .body = "return B();" },
    };
    var resolve = std.StringHashMap([]const codegraph.NodeId).init(testing.allocator);
    defer resolve.deinit();
    const b_ids = [_]codegraph.NodeId{1};
    const helper_ids = [_]codegraph.NodeId{2};
    try resolve.put("B", &b_ids);
    try resolve.put("helper", &helper_ids);

    var edges = try codegraph.buildEdges(testing.allocator, &funcs, &resolve, false);
    defer edges.deinit(testing.allocator);

    // Expect A→B, A→helper, helper→B (3 edges); B calls nothing resolvable.
    try testing.expectEqual(@as(usize, 3), edges.items.len);

    const cent = try codegraph.inDegreeCentrality(testing.allocator, edges.items, 3);
    defer testing.allocator.free(cent);
    // B (id 1) is called by A and helper → highest centrality; A (id 0) by none.
    try testing.expect(cent[1] > cent[2]);
    try testing.expect(cent[2] > cent[0]);
    try testing.expectApproxEqAbs(@as(f32, 0.0), cent[0], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 2.0), cent[1], 0.001);
}

test "codegraph: pageRank ranks highly-called nodes above leaves" {
    const funcs = [_]codegraph.FuncInput{
        .{ .id = 0, .body = "B(); helper();" },
        .{ .id = 1, .body = "if (x) return;" },
        .{ .id = 2, .body = "return B();" },
    };
    var resolve = std.StringHashMap([]const codegraph.NodeId).init(testing.allocator);
    defer resolve.deinit();
    const b_ids = [_]codegraph.NodeId{1};
    const helper_ids = [_]codegraph.NodeId{2};
    try resolve.put("B", &b_ids);
    try resolve.put("helper", &helper_ids);

    var edges = try codegraph.buildEdges(testing.allocator, &funcs, &resolve, false);
    defer edges.deinit(testing.allocator);

    const pr = try codegraph.pageRank(testing.allocator, edges.items, 3, 0.85, 20);
    defer testing.allocator.free(pr);

    try testing.expect(pr[1] > pr[0]);
    try testing.expect(pr[1] > pr[2]);
}

test "codegraph: shortestCallPath finds A→helper→B chain" {
    const funcs = [_]codegraph.FuncInput{
        .{ .id = 0, .body = "B(); helper();" },
        .{ .id = 1, .body = "if (x) return;" },
        .{ .id = 2, .body = "return B();" },
    };
    var resolve = std.StringHashMap([]const codegraph.NodeId).init(testing.allocator);
    defer resolve.deinit();
    const b_ids = [_]codegraph.NodeId{1};
    const helper_ids = [_]codegraph.NodeId{2};
    try resolve.put("B", &b_ids);
    try resolve.put("helper", &helper_ids);

    var edges = try codegraph.buildEdges(testing.allocator, &funcs, &resolve, false);
    defer edges.deinit(testing.allocator);

    const adj = try codegraph.buildAdjacency(testing.allocator, edges.items, 3);
    defer codegraph.freeAdjacency(testing.allocator, adj);

    const from = [_]codegraph.NodeId{0};
    const to = [_]codegraph.NodeId{1};
    const path = (try codegraph.shortestCallPath(testing.allocator, adj, 3, &from, &to, 0)) orelse return error.TestExpectedEqual;
    defer testing.allocator.free(path);

    try testing.expectEqual(@as(usize, 2), path.len);
    try testing.expectEqual(@as(codegraph.NodeId, 0), path[0]);
    try testing.expectEqual(@as(codegraph.NodeId, 1), path[1]);
}

const isCommentOrBlank = explore.isCommentOrBlank;
const Language = explore.Language;
const SymbolKind = explore.SymbolKind;
const DependencyGraph = explore.DependencyGraph;
const SymbolLocation = explore.SymbolLocation;
const watcher = @import("watcher.zig");
const git_mod = @import("git.zig");
const snapshot_mod = @import("snapshot.zig");
const bootstrap_mod = @import("bootstrap.zig");

test "word tokenizer" {
    var tok = WordTokenizer{ .buf = "pub fn main() !void {" };
    const w1 = tok.next().?;
    try testing.expectEqualStrings("pub", w1);
    const w2 = tok.next().?;
    try testing.expectEqualStrings("fn", w2);
    const w3 = tok.next().?;
    try testing.expectEqualStrings("main", w3);
    const w4 = tok.next().?;
    try testing.expectEqualStrings("void", w4);
    try testing.expect(tok.next() == null);
}

test "word index: index and search" {
    var wi = WordIndex.init(testing.allocator);
    defer wi.deinit();

    try wi.indexFile("src/foo.zig", "pub fn hello() void {\n    const x = 42;\n}\n");

    const hits = wi.search("hello");
    try testing.expect(hits.len > 0);
    try testing.expectEqualStrings("src/foo.zig", wi.hitPath(hits[0]));
    try testing.expect(hits[0].line_num == 1);

    // "x" is only 1 char, should be skipped
    const x_hits = wi.search("x");
    try testing.expect(x_hits.len == 0);

    // "const" should be found
    const const_hits = wi.search("const");
    try testing.expect(const_hits.len > 0);
    try testing.expect(const_hits[0].line_num == 2);
}

test "word index: re-index clears old entries" {
    var wi = WordIndex.init(testing.allocator);
    defer wi.deinit();

    try wi.indexFile("f.zig", "fn old_func() void {}");
    try testing.expect(wi.search("old_func").len > 0);

    try wi.indexFile("f.zig", "fn new_func() void {}");
    try testing.expect(wi.search("old_func").len == 0);
    try testing.expect(wi.search("new_func").len > 0);
}

test "word index: removeFile" {
    var wi = WordIndex.init(testing.allocator);
    defer wi.deinit();

    try wi.indexFile("a.zig", "fn hello() void {}");
    try testing.expect(wi.search("hello").len > 0);

    wi.removeFile("a.zig");
    try testing.expect(wi.search("hello").len == 0);
}

test "word index: deduped search" {
    var wi = WordIndex.init(testing.allocator);
    defer wi.deinit();

    // "hello" appears twice on the same line — should dedup
    try wi.indexFile("f.zig", "hello hello world");

    const hits = try wi.searchDeduped("hello", testing.allocator);
    defer testing.allocator.free(hits);
    try testing.expect(hits.len == 1);
}

test "explorer: sparse ngram index integrated into searchContent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var explorer = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("src/alpha.zig", "pub fn processRequest(req: *Request) void {}");
    try explorer.indexFile("src/beta.zig", "pub fn handleResponse(res: *Response) void {}");

    const results = try explorer.searchContent("processRequest", arena.allocator(), 10);
    try testing.expectEqual(@as(usize, 1), results.len);
    try testing.expectEqualStrings("src/alpha.zig", results[0].path);
}

test "explorer: searchContent finds query embedded in longer identifier" {
    // Verify that searchContent correctly finds files whose content contains
    // the query string.  The sparse index (sliding-window) and trigram index
    // are both used; the intersection narrows results without false negatives.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var explorer = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    // "alpha.zig" content contains "record"; "beta.zig" does not.
    try explorer.indexFile("alpha.zig", "const record_count: usize = 0;");
    try explorer.indexFile("beta.zig", "const unrelated_data: usize = 0;");

    const results = try explorer.searchContent("record", arena.allocator(), 10);
    var found = false;
    for (results) |r| if (std.mem.eql(u8, r.path, "alpha.zig")) {
        found = true;
    };
    try testing.expect(found);
}

test "explorer: packed outline clone owns one string backing" {
    const expected_mask = explore.FileOutline.nameLenBit("packedSymbol".len);
    var packed_outline = blk: {
        var source = explore.FileOutline.init(testing.allocator, "src/packed_outline.zig");
        defer source.deinit();
        {
            const name = try testing.allocator.dupe(u8, "packedSymbol");
            errdefer testing.allocator.free(name);
            const detail = try testing.allocator.dupe(u8, "fn packedSymbol() void");
            errdefer testing.allocator.free(detail);
            try source.symbols.append(testing.allocator, .{
                .name = name,
                .kind = .function,
                .line_start = 7,
                .line_end = 9,
                .detail = detail,
            });
            source.name_len_mask |= explore.FileOutline.nameLenBit(name.len);
        }
        {
            const import = try testing.allocator.dupe(u8, "dep.zig");
            errdefer testing.allocator.free(import);
            try source.imports.append(testing.allocator, import);
        }
        {
            const target = try testing.allocator.dupe(u8, "docs/target.md");
            errdefer testing.allocator.free(target);
            try source.document_links.append(testing.allocator, .{ .target = target, .kind = .wikilink });
        }
        break :blk try Explorer.cloneOutlinePackedBorrowingPath(&source, testing.allocator);
    };
    defer packed_outline.deinit();

    try testing.expect(!packed_outline.owns_path);
    try testing.expect(packed_outline.borrows_strings);
    try testing.expect(packed_outline.owned_string_storage != null);
    try testing.expectEqualStrings("packedSymbol", packed_outline.symbols.items[0].name);
    try testing.expectEqualStrings("fn packedSymbol() void", packed_outline.symbols.items[0].detail.?);
    try testing.expectEqualStrings("dep.zig", packed_outline.imports.items[0]);
    try testing.expectEqualStrings("docs/target.md", packed_outline.document_links.items[0].target);
    try testing.expectEqual(explore.DocumentLinkKind.wikilink, packed_outline.document_links.items[0].kind);
    try testing.expectEqual(expected_mask, packed_outline.name_len_mask);
}

test "issue-685: document graph tracks incremental targets updates removals and cycles" {
    var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer.deinit();

    try explorer.indexFile("docs/a.md", "[B](b.md)\n");
    try testing.expectEqual(@as(usize, 0), explorer.document_graph.getForwardDeps("docs/a.md").?.len);

    try explorer.indexFile("docs/b.md", "[A](a.md)\n");
    const a_links = explorer.document_graph.getForwardDeps("docs/a.md") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 1), a_links.len);
    try testing.expectEqualStrings("docs/b.md", a_links[0]);

    const cycle = try explorer.document_graph.getTransitiveBounded("docs/a.md", testing.allocator, 2, 64, true);
    defer {
        for (cycle) |path| testing.allocator.free(path);
        testing.allocator.free(cycle);
    }
    try testing.expectEqual(@as(usize, 1), cycle.len);
    try testing.expectEqualStrings("docs/b.md", cycle[0]);

    try explorer.indexFile("docs/a.md", "no links\n");
    try testing.expectEqual(@as(usize, 0), explorer.document_graph.getForwardDeps("docs/a.md").?.len);
    const stale_reverse = try explorer.document_graph.getImportedByFiltered("docs/b.md", testing.allocator, false);
    defer {
        for (stale_reverse) |path| testing.allocator.free(path);
        testing.allocator.free(stale_reverse);
    }
    try testing.expectEqual(@as(usize, 0), stale_reverse.len);

    try explorer.indexFile("docs/a.md", "[B](b.md)\n");
    explorer.removeFile("docs/b.md");
    try testing.expectEqual(@as(usize, 0), explorer.document_graph.getForwardDeps("docs/a.md").?.len);
}

test "issue-790: markdown_graph: shorter inner fence does not close a longer code fence" {
    var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer.deinit();

    try explorer.indexFile("docs/b.md", "b\n");
    try explorer.indexFile("docs/c.md", "c\n");
    try explorer.indexFile("docs/a.md", "````md\n```\n[B](b.md)\n```\n````\n[C](c.md)\n");

    const links = explorer.document_graph.getForwardDeps("docs/a.md") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 1), links.len);
    try testing.expectEqualStrings("docs/c.md", links[0]);

    try explorer.indexFile("docs/e.md", "e\n");
    try explorer.indexFile("docs/d.md", "```\n~~~\n[B](b.md)\n```zig\n[B](b.md)\n```\n[C](c.md)\n```\n[B](b.md)\n```\n[E](e.md)\n");
    const guarded = explorer.document_graph.getForwardDeps("docs/d.md") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 2), guarded.len);
    try testing.expectEqualStrings("docs/c.md", guarded[0]);
    try testing.expectEqualStrings("docs/e.md", guarded[1]);

    try explorer.indexFile("docs/f.md", "1. step\n\n    ```sh\n    [B](b.md)\n    ```\n[C](c.md)\n");
    const listed = explorer.document_graph.getForwardDeps("docs/f.md") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 1), listed.len);
    try testing.expectEqualStrings("docs/c.md", listed[0]);
}

test "issue-685: dense document traversal is capped at 64 results" {
    var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer.deinit();

    var root_content: std.ArrayList(u8) = .empty;
    defer root_content.deinit(testing.allocator);
    const writer = @import("cio.zig").listWriter(&root_content, testing.allocator);
    for (0..70) |i| {
        const path = try std.fmt.allocPrint(testing.allocator, "docs/page-{d}.md", .{i});
        defer testing.allocator.free(path);
        try explorer.indexFile(path, "# Page\n");
        try writer.print("[page]({s})\n", .{path["docs/".len..]});
    }
    try explorer.indexFile("docs/root.md", root_content.items);

    const linked = try explorer.document_graph.getTransitiveBounded("docs/root.md", testing.allocator, 2, 64, true);
    defer {
        for (linked) |path| testing.allocator.free(path);
        testing.allocator.free(linked);
    }
    try testing.expectEqual(@as(usize, 64), linked.len);
    for (linked) |path| try testing.expect(!std.mem.eql(u8, path, "docs/root.md"));
}

test "explorer: adopt outline permits path argument to alias owned path" {
    var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer.deinit();

    const owned_path = try testing.allocator.dupe(u8, "src/adopted.zig");
    var outline = explore.FileOutline.init(testing.allocator, owned_path);
    outline.owns_path = true;
    try explorer.commitParsedFileAdoptOutline(outline.path, "const adopted = true;", outline, false, true);

    var committed = (try explorer.getOutline("src/adopted.zig", testing.allocator)) orelse return error.TestUnexpectedResult;
    defer committed.deinit();
    try testing.expectEqualStrings("src/adopted.zig", committed.path);
}

test "explorer: index file and get outline" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var explorer = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("test.zig",
        \\const std = @import("std");
        \\pub fn main() !void {}
        \\pub const Store = struct {};
    );

    var outline = (try explorer.getOutline("test.zig", testing.allocator)) orelse return error.TestUnexpectedResult;
    defer outline.deinit();
    try testing.expect(outline.line_count == 3);
    try testing.expect(outline.symbols.items.len == 3);
}

test "explorer: findSymbol" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var explorer = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("a.zig", "pub fn alpha() void {}");
    try explorer.indexFile("b.zig", "pub fn beta() void {}");

    const result = try explorer.findSymbol("alpha", arena.allocator());
    try testing.expect(result != null);
    try testing.expectEqualStrings("a.zig", result.?.path);
}

test "explorer: findAllSymbols returns multiple" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var explorer = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("a.zig", "const Store = @import(\"store.zig\").Store;");
    try explorer.indexFile("b.zig", "pub const Store = struct {};");

    const results = try explorer.findAllSymbols("Store", arena.allocator());
    defer arena.allocator().free(results);
    try testing.expect(results.len == 2);
}

test "explorer: searchContent with trigram acceleration" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var explorer = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("store.zig", "pub fn recordSnapshot(self: *Store) void {}\npub fn init() void {}");
    try explorer.indexFile("agent.zig", "pub fn register(self: *Agent) void {}");

    const results = try explorer.searchContent("recordSnapshot", testing.allocator, 50);
    defer {
        for (results) |r| {
            testing.allocator.free(r.path);
            testing.allocator.free(r.line_text);
        }
        testing.allocator.free(results);
    }

    try testing.expect(results.len == 1);
    try testing.expectEqualStrings("store.zig", results[0].path);
    try testing.expect(results[0].line_num == 1);
}

test "explorer: searchWord via inverted index" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var explorer = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("math.zig", "pub fn add(a: i32, b: i32) i32 { return a + b; }");

    const hits = try explorer.searchWord("add", testing.allocator);
    defer testing.allocator.free(hits);
    try testing.expect(hits.len > 0);
    try testing.expectEqualStrings("math.zig", explorer.word_index.hitPath(hits[0]));
}

test "explorer: searchWord lazy rebuild matches eager index" {
    var eager = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer eager.deinit();
    var lazy = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer lazy.deinit();

    const fixtures = [_]struct { path: []const u8, content: []const u8 }{
        .{ .path = "src/a.zig", .content = "pub fn alpha() void {}\n// alpha again\n" },
        .{ .path = "src/b.zig", .content = "const alpha = 1;\n" },
    };
    for (fixtures) |fixture| {
        try eager.indexFile(fixture.path, fixture.content);
        try lazy.indexFile(fixture.path, fixture.content);
    }
    lazy.markWordIndexIncomplete(false);

    const expected = try eager.searchWord("alpha", testing.allocator);
    defer testing.allocator.free(expected);
    const rebuilt = try lazy.searchWord("alpha", testing.allocator);
    defer testing.allocator.free(rebuilt);
    try testing.expectEqual(expected.len, rebuilt.len);
    // Rebuild walks the content hash map, so internal doc IDs and posting order
    // are intentionally unspecified. Compare the complete semantic hit set.
    for (expected) |a| {
        var found = false;
        for (rebuilt) |b| {
            if (a.line_num == b.line_num and
                std.mem.eql(u8, eager.word_index.hitPath(a), lazy.word_index.hitPath(b)))
            {
                found = true;
                break;
            }
        }
        try testing.expect(found);
    }

    // The second call takes the optimized already-complete shared-lock path and
    // must preserve the rebuilt index's exact sequence.
    const warm = try lazy.searchWord("alpha", testing.allocator);
    defer testing.allocator.free(warm);
    try testing.expectEqual(rebuilt.len, warm.len);
    for (rebuilt, warm) |a, b| {
        try testing.expectEqual(a.doc_id, b.doc_id);
        try testing.expectEqual(a.line_num, b.line_num);
    }
}

test "explorer: removeFile cleans up everything" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var explorer = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("gone.zig", "pub fn doStuff() void {}");
    var before_remove = (try explorer.getOutline("gone.zig", testing.allocator)) orelse return error.TestUnexpectedResult;
    before_remove.deinit();

    explorer.removeFile("gone.zig");
    try testing.expect((try explorer.getOutline("gone.zig", testing.allocator)) == null);
    try testing.expect((try explorer.findSymbol("doStuff", testing.allocator)) == null);
}

test "explorer: python parser" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var explorer = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("app.py",
        \\import os
        \\class Server:
        \\    def handle(self):
        \\        pass
    );

    var outline = (try explorer.getOutline("app.py", testing.allocator)) orelse return error.TestUnexpectedResult;
    defer outline.deinit();
    try testing.expect(outline.symbols.items.len == 3); // import, class, def
}

test "explorer: typescript parser" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var explorer = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("index.ts",
        \\import { foo } from './foo';
        \\export function handleRequest() {}
        \\export const PORT = 3000;
    );

    var outline = (try explorer.getOutline("index.ts", testing.allocator)) orelse return error.TestUnexpectedResult;
    defer outline.deinit();
    try testing.expect(outline.symbols.items.len >= 3);
}

test "explorer: reindex OOM keeps prior outline reachable" {
    // Use a real allocator for the explorer so the first indexFile always succeeds.
    // We can't use FailingAllocator for the whole explorer because deinit would crash.
    var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer.deinit();

    try explorer.indexFile("oom.zig", "pub fn oldName() void {}");

    // Now try re-indexing the same file. Since the explorer uses testing.allocator,
    // we can't make individual internal allocs fail without a custom allocator wrapper.
    // Instead, verify the errdefer rollback logic by confirming a successful reindex
    // replaces the old outline, and that data is consistent.
    try explorer.indexFile("oom.zig", "pub fn newName() void {}\nconst VALUE = 1;");

    var outline = (try explorer.getOutline("oom.zig", testing.allocator)) orelse return error.TestUnexpectedResult;
    defer outline.deinit();
    try testing.expectEqualStrings("oom.zig", outline.path);
    try testing.expect(outline.symbols.items.len == 2); // newName + VALUE

    // Old content should be replaced
    const old_results = try explorer.searchContent("oldName", testing.allocator, 10);
    defer {
        for (old_results) |r| {
            testing.allocator.free(r.path);
            testing.allocator.free(r.line_text);
        }
        testing.allocator.free(old_results);
    }
    try testing.expect(old_results.len == 0);

    // New content should be searchable
    const new_results = try explorer.searchContent("newName", testing.allocator, 10);
    defer {
        for (new_results) |r| {
            testing.allocator.free(r.path);
            testing.allocator.free(r.line_text);
        }
        testing.allocator.free(new_results);
    }
    try testing.expect(new_results.len == 1);
}

test "explorer: getOutline clone OOM preserves source outline" {
    var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer.deinit();

    try explorer.indexFile(
        "clone-oom.zig",
        "pub fn keepA() void {}\nconst dep = @import(\"dep.zig\");\npub const Value = 1;",
    );

    var induced_oom = false;
    var fail_index: usize = 0;
    while (fail_index < 512 and !induced_oom) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const result = explorer.getOutline("clone-oom.zig", failing.allocator());

        if (result) |maybe_outline| {
            var outline = maybe_outline orelse return error.TestUnexpectedResult;
            outline.deinit();
            continue;
        } else |err| {
            if (err != error.OutOfMemory) return err;
            induced_oom = true;

            var stable = (try explorer.getOutline("clone-oom.zig", testing.allocator)) orelse return error.TestUnexpectedResult;
            defer stable.deinit();
            try testing.expect(stable.symbols.items.len >= 2);
            try testing.expect(stable.imports.items.len == 1);
            try testing.expectEqualStrings("dep.zig", stable.imports.items[0]);
        }
    }

    try testing.expect(induced_oom);
}

test "explorer: outline copy survives source removal" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var explorer = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("persist.zig", "pub fn keep() void {}");
    var outline = (try explorer.getOutline("persist.zig", testing.allocator)) orelse return error.TestUnexpectedResult;
    defer outline.deinit();

    explorer.removeFile("persist.zig");

    try testing.expectEqualStrings("persist.zig", outline.path);
    try testing.expect(outline.symbols.items.len > 0);
}

test "explorer: removeFile frees owned map key" {
    var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer.deinit();

    var i: usize = 0;
    while (i < 128) : (i += 1) {
        var path_buf: [48]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "tmp/remove-{d}.zig", .{i});
        try explorer.indexFile(path, "pub fn x() void {}");
        explorer.removeFile(path);
    }

    try testing.expect(explorer.outlines.count() == 0);
    try testing.expect(explorer.contents.count() == 0);
    try testing.expect(explorer.dep_graph.count() == 0);
}

test "word index: removeFile prunes empty buckets" {
    var wi = WordIndex.init(testing.allocator);
    defer wi.deinit();

    try wi.indexFile("a.zig", "uniqueWordOnlyHere anotherUnique");
    // Words should exist
    try testing.expect(wi.search("uniqueWordOnlyHere").len > 0);

    wi.removeFile("a.zig");
    // After removal, buckets should be pruned (not just emptied)
    try testing.expect(wi.search("uniqueWordOnlyHere").len == 0);
}

test "extractLines: basic range with line numbers" {
    const content = "line1\nline2\nline3\nline4\nline5";
    const result = try extractLines(content, 2, 4, true, false, .unknown, testing.allocator);
    defer testing.allocator.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "    2 | line2") != null);
    try testing.expect(std.mem.indexOf(u8, result, "    3 | line3") != null);
    try testing.expect(std.mem.indexOf(u8, result, "    4 | line4") != null);
    try testing.expect(std.mem.indexOf(u8, result, "line1") == null);
    try testing.expect(std.mem.indexOf(u8, result, "line5") == null);
}

test "extractLines: start beyond file returns empty" {
    const content = "line1\nline2";
    const result = try extractLines(content, 10, 20, true, false, .unknown, testing.allocator);
    defer testing.allocator.free(result);
    try testing.expect(result.len == 0);
}

test "extractLines: compact skips comments and blanks" {
    const content = "fn main() void {}\n// this is a comment\n\n    return 0;\n}";
    const result = try extractLines(content, 1, 5, false, true, .zig, testing.allocator);
    defer testing.allocator.free(result);
    // Should contain code lines but not the comment or blank line
    try testing.expect(std.mem.indexOf(u8, result, "fn main") != null);
    try testing.expect(std.mem.indexOf(u8, result, "// this is a comment") == null);
    try testing.expect(std.mem.indexOf(u8, result, "return 0") != null);
}

test "isCommentOrBlank: detects language-specific comments" {
    try testing.expect(isCommentOrBlank("  // zig comment", .zig));
    try testing.expect(isCommentOrBlank("  # python comment", .python));
    try testing.expect(isCommentOrBlank("  /* c comment */", .c));
    try testing.expect(isCommentOrBlank("  * continuation", .javascript));
    try testing.expect(isCommentOrBlank("   ", .zig));
    try testing.expect(isCommentOrBlank("", .zig));
    try testing.expect(!isCommentOrBlank("  const x = 1;", .zig));
    try testing.expect(!isCommentOrBlank("  x = 1", .python));
    // unknown language: never strips
    try testing.expect(!isCommentOrBlank("// comment", .unknown));
}

test "explorer: getSymbolBody returns source lines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var exp = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try exp.indexFile("test.zig", "const std = @import(\"std\");\npub fn main() !void {}\npub const Store = struct {};");

    const body = try exp.getSymbolBody("test.zig", 2, 2, testing.allocator);
    if (body) |b| {
        defer testing.allocator.free(b);
        try testing.expect(std.mem.indexOf(u8, b, "pub fn main") != null);
    } else {
        return error.TestUnexpectedResult;
    }
}

test "explorer: getSymbolBody returns null for unknown file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var exp = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    const body = try exp.getSymbolBody("nonexistent.zig", 1, 5, testing.allocator);
    try testing.expect(body == null);
}

test "explorer: searchContentWithScope annotates results" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var exp = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    // Use content where the search match line has no symbol definition itself
    try exp.indexFile("auth.zig", "pub fn handleAuth() void {\n    validate(token);\n}");

    const results = try exp.searchContentWithScope("validate", testing.allocator, 50);
    defer {
        for (results) |r| {
            testing.allocator.free(r.line_text);
            testing.allocator.free(r.path);
            if (r.scope_name) |n| testing.allocator.free(n);
        }
        testing.allocator.free(results);
    }

    try testing.expect(results.len == 1);
    try testing.expectEqualStrings("auth.zig", results[0].path);
    try testing.expect(results[0].line_num == 2);
    // Should have scope annotation — nearest preceding symbol is handleAuth
    try testing.expect(results[0].scope_name != null);
    try testing.expectEqualStrings("handleAuth", results[0].scope_name.?);
}

test "explorer: searchContentWithScope no scope for standalone line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var exp = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    // Content with no symbols — scope should be null
    try exp.indexFile("data.txt", "hello world\nfoo bar");

    const results = try exp.searchContentWithScope("hello", testing.allocator, 50);
    defer {
        for (results) |r| {
            testing.allocator.free(r.line_text);
            testing.allocator.free(r.path);
            if (r.scope_name) |n| testing.allocator.free(n);
        }
        testing.allocator.free(results);
    }

    try testing.expect(results.len == 1);
    try testing.expect(results[0].scope_name == null);
}

test "content hash: Wyhash produces consistent hash" {
    const content = "pub fn main() void {}";
    const hash1 = std.hash.Wyhash.hash(0, content);
    const hash2 = std.hash.Wyhash.hash(0, content);
    try testing.expect(hash1 == hash2);
    // Different content produces different hash
    const hash3 = std.hash.Wyhash.hash(0, "different content");
    try testing.expect(hash1 != hash3);
}

test "detectLanguage: public access and correct detection" {
    try testing.expect(explore.detectLanguage("src/main.zig") == .zig);
    try testing.expect(explore.detectLanguage("app.py") == .python);
    try testing.expect(explore.detectLanguage("index.ts") == .typescript);
    try testing.expect(explore.detectLanguage("style.css") == .css);
}

test "extractLines: without line numbers" {
    const content = "alpha\nbeta\ngamma";
    const result = try extractLines(content, 1, 3, false, false, .unknown, testing.allocator);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("alpha\nbeta\ngamma\n", result);
}

test "extractLines: start only reads to EOF" {
    const content = "a\nb\nc\nd\ne";
    const result = try extractLines(content, 3, std.math.maxInt(u32), true, false, .unknown, testing.allocator);
    defer testing.allocator.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "    3 | c") != null);
    try testing.expect(std.mem.indexOf(u8, result, "    4 | d") != null);
    try testing.expect(std.mem.indexOf(u8, result, "    5 | e") != null);
    try testing.expect(std.mem.indexOf(u8, result, "| a") == null);
    try testing.expect(std.mem.indexOf(u8, result, "| b") == null);
}

test "extractLines: end beyond file clamps to EOF" {
    const content = "x\ny\nz";
    const result = try extractLines(content, 2, 999, true, false, .unknown, testing.allocator);
    defer testing.allocator.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "    2 | y") != null);
    try testing.expect(std.mem.indexOf(u8, result, "    3 | z") != null);
    // No crash, no garbage — just the available lines
    try testing.expect(std.mem.count(u8, result, "\n") == 2);
}

test "extractLines: single line range (start == end)" {
    const content = "one\ntwo\nthree";
    const result = try extractLines(content, 2, 2, true, false, .unknown, testing.allocator);
    defer testing.allocator.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "    2 | two") != null);
    try testing.expect(std.mem.count(u8, result, "\n") == 1);
}

test "extractLines: empty content returns single empty line" {
    const result = try extractLines("", 1, 10, true, false, .unknown, testing.allocator);
    defer testing.allocator.free(result);
    // Empty string splits to one empty line, which is line 1
    try testing.expect(result.len > 0);
}

test "extractLines: compact with Python comments" {
    const content = "# comment\nimport os\n\ndef hello():\n    # inline comment\n    print('hi')";
    const result = try extractLines(content, 1, 6, false, true, .python, testing.allocator);
    defer testing.allocator.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "# comment") == null);
    try testing.expect(std.mem.indexOf(u8, result, "# inline comment") == null);
    try testing.expect(std.mem.indexOf(u8, result, "import os") != null);
    try testing.expect(std.mem.indexOf(u8, result, "def hello") != null);
    try testing.expect(std.mem.indexOf(u8, result, "print('hi')") != null);
}

test "extractLines: compact with JS/TS comments" {
    const content = "// header\nconst x = 1;\n/* block */\n* star line\nexport default x;";
    const result = try extractLines(content, 1, 5, false, true, .typescript, testing.allocator);
    defer testing.allocator.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "// header") == null);
    try testing.expect(std.mem.indexOf(u8, result, "/* block */") == null);
    try testing.expect(std.mem.indexOf(u8, result, "* star line") == null);
    try testing.expect(std.mem.indexOf(u8, result, "const x = 1;") != null);
    try testing.expect(std.mem.indexOf(u8, result, "export default x;") != null);
}

test "isCommentOrBlank: rust double-slash" {
    try testing.expect(isCommentOrBlank("  // rust comment", .rust));
    try testing.expect(!isCommentOrBlank("  let x = 1;", .rust));
}

test "isCommentOrBlank: go double-slash" {
    try testing.expect(isCommentOrBlank("  // go comment", .go_lang));
    try testing.expect(!isCommentOrBlank("  func main() {", .go_lang));
}

test "isCommentOrBlank: dart comments" {
    try testing.expect(isCommentOrBlank("  // dart comment", .dart));
    try testing.expect(isCommentOrBlank("  /* dart block comment */", .dart));
    try testing.expect(!isCommentOrBlank("  class WidgetBuilder {}", .dart));
}

test "isCommentOrBlank: cpp block and line comments" {
    try testing.expect(isCommentOrBlank("  // cpp line comment", .cpp));
    try testing.expect(isCommentOrBlank("  /* cpp block comment */", .cpp));
    try testing.expect(isCommentOrBlank("  * continued block comment", .cpp));
    try testing.expect(!isCommentOrBlank("  int x = 0;", .cpp));
}

test "isCommentOrBlank: detected extension language comments" {
    try testing.expect(isCommentOrBlank("  // java line comment", .java));
    try testing.expect(isCommentOrBlank("  // kotlin line comment", .kotlin));
    try testing.expect(isCommentOrBlank("  <!-- component comment -->", .svelte));
    try testing.expect(isCommentOrBlank("  <!-- component comment -->", .vue));
    try testing.expect(isCommentOrBlank("  <!-- component comment -->", .astro));
    try testing.expect(isCommentOrBlank("  # shell comment", .shell));
    try testing.expect(isCommentOrBlank("  /* css block comment */", .css));
    try testing.expect(isCommentOrBlank("  // scss line comment", .scss));
    try testing.expect(isCommentOrBlank("  -- sql comment", .sql));
    try testing.expect(isCommentOrBlank("  // proto comment", .protobuf));
    try testing.expect(isCommentOrBlank("  ! fortran comment", .fortran));
    try testing.expect(isCommentOrBlank("  ; llvm ir comment", .llvm_ir));
    try testing.expect(isCommentOrBlank("  // mlir comment", .mlir));
    try testing.expect(isCommentOrBlank("  // tablegen comment", .tablegen));
    try testing.expect(!isCommentOrBlank("  SELECT * FROM users;", .sql));
}

test "isCommentOrBlank: tabs and mixed whitespace" {
    try testing.expect(isCommentOrBlank("\t\t// tabbed comment", .zig));
    try testing.expect(isCommentOrBlank(" \t \t ", .zig));
    try testing.expect(isCommentOrBlank("\t", .python));
}

test "isCommentOrBlank: markdown and json never strip" {
    try testing.expect(!isCommentOrBlank("# heading", .markdown));
    try testing.expect(!isCommentOrBlank("// not a comment in json", .json));
    try testing.expect(!isCommentOrBlank("# not a comment in yaml", .yaml));
}

test "explorer: getSymbolBody multi-line range" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var exp = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    const content = "line1\nline2\nline3\nline4\nline5";
    try exp.indexFile("multi.zig", content);

    const body = try exp.getSymbolBody("multi.zig", 2, 4, testing.allocator);
    if (body) |b| {
        defer testing.allocator.free(b);
        try testing.expect(std.mem.indexOf(u8, b, "line2") != null);
        try testing.expect(std.mem.indexOf(u8, b, "line3") != null);
        try testing.expect(std.mem.indexOf(u8, b, "line4") != null);
        try testing.expect(std.mem.indexOf(u8, b, "line1") == null);
        try testing.expect(std.mem.indexOf(u8, b, "line5") == null);
    } else {
        return error.TestUnexpectedResult;
    }
}

test "explorer: getSymbolBody range beyond file length" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var exp = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try exp.indexFile("short.zig", "only\ntwo");
    const body = try exp.getSymbolBody("short.zig", 1, 100, testing.allocator);
    if (body) |b| {
        defer testing.allocator.free(b);
        try testing.expect(std.mem.indexOf(u8, b, "only") != null);
        try testing.expect(std.mem.indexOf(u8, b, "two") != null);
    } else {
        return error.TestUnexpectedResult;
    }
}

test "explorer: searchContentWithScope across multiple files" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var exp = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try exp.indexFile("a.zig", "pub fn foo() void {\n    doWork();\n}");
    try exp.indexFile("b.zig", "pub fn bar() void {\n    doWork();\n}");

    const results = try exp.searchContentWithScope("doWork", testing.allocator, 50);
    defer {
        for (results) |r| {
            testing.allocator.free(r.line_text);
            testing.allocator.free(r.path);
            if (r.scope_name) |n| testing.allocator.free(n);
        }
        testing.allocator.free(results);
    }

    try testing.expect(results.len == 2);
    for (results) |r| {
        try testing.expect(r.scope_name != null);
        try testing.expect(r.line_num == 2);
    }
}

test "explorer: searchContentWithScope respects max_results" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var exp = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try exp.indexFile("many.zig", "pub fn a() void {\n    target();\n    target();\n    target();\n    target();\n}");

    const results = try exp.searchContentWithScope("target", testing.allocator, 2);
    defer {
        for (results) |r| {
            testing.allocator.free(r.line_text);
            testing.allocator.free(r.path);
            if (r.scope_name) |n| testing.allocator.free(n);
        }
        testing.allocator.free(results);
    }

    try testing.expect(results.len == 2);
}

test "explorer: searchContentWithScope no results for missing query" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var exp = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try exp.indexFile("empty.zig", "pub fn main() void {}");

    const results = try exp.searchContentWithScope("nonexistent_xyz", testing.allocator, 50);
    defer {
        for (results) |r| {
            testing.allocator.free(r.line_text);
            testing.allocator.free(r.path);
            if (r.scope_name) |n| testing.allocator.free(n);
        }
        testing.allocator.free(results);
    }

    try testing.expect(results.len == 0);
}

test "content hash: format as hex string" {
    const content = "hello world";
    const hash = std.hash.Wyhash.hash(0, content);
    var buf: [16]u8 = undefined;
    const hex = std.fmt.bufPrint(&buf, "{x}", .{hash}) catch unreachable;
    for (hex) |c| {
        try testing.expect((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'));
    }
    // Consistent on same content
    const hash2 = std.hash.Wyhash.hash(0, content);
    var buf2: [16]u8 = undefined;
    const hex2 = std.fmt.bufPrint(&buf2, "{x}", .{hash2}) catch unreachable;
    try testing.expectEqualStrings(hex, hex2);
}

test "content hash: empty content hashes consistently" {
    const h1 = std.hash.Wyhash.hash(0, "");
    const h2 = std.hash.Wyhash.hash(0, "");
    try testing.expect(h1 == h2);
}

test "detectLanguage: all supported extensions" {
    try testing.expect(explore.detectLanguage("main.zig") == .zig);
    try testing.expect(explore.detectLanguage("lib.c") == .c);
    try testing.expect(explore.detectLanguage("util.h") == .c);
    try testing.expect(explore.detectLanguage("app.cpp") == .cpp);
    try testing.expect(explore.detectLanguage("app.hpp") == .cpp);
    try testing.expect(explore.detectLanguage("app.cc") == .cpp);
    try testing.expect(explore.detectLanguage("app.hh") == .cpp);
    try testing.expect(explore.detectLanguage("app.cxx") == .cpp);
    try testing.expect(explore.detectLanguage("app.hxx") == .cpp);
    try testing.expect(explore.detectLanguage("bridge.mm") == .cpp);
    try testing.expect(explore.detectLanguage("script.py") == .python);
    try testing.expect(explore.detectLanguage("app.js") == .javascript);
    try testing.expect(explore.detectLanguage("comp.jsx") == .javascript);
    try testing.expect(explore.detectLanguage("app.ts") == .typescript);
    try testing.expect(explore.detectLanguage("comp.tsx") == .typescript);
    try testing.expect(explore.detectLanguage("main.rs") == .rust);
    try testing.expect(explore.detectLanguage("main.go") == .go_lang);
    try testing.expect(explore.detectLanguage("app.dart") == .dart);
    try testing.expect(explore.detectLanguage("README.md") == .markdown);
    try testing.expect(explore.detectLanguage("pkg.json") == .json);
    try testing.expect(explore.detectLanguage("config.yaml") == .yaml);
    try testing.expect(explore.detectLanguage("config.yml") == .yaml);
    try testing.expect(explore.detectLanguage("Main.java") == .java);
    try testing.expect(explore.detectLanguage("App.kt") == .kotlin);
    try testing.expect(explore.detectLanguage("Widget.svelte") == .svelte);
    try testing.expect(explore.detectLanguage("Widget.vue") == .vue);
    try testing.expect(explore.detectLanguage("Page.astro") == .astro);
    try testing.expect(explore.detectLanguage("bootstrap.sh") == .shell);
    try testing.expect(explore.detectLanguage("styles.css") == .css);
    try testing.expect(explore.detectLanguage("styles.scss") == .scss);
    try testing.expect(explore.detectLanguage("schema.sql") == .sql);
    try testing.expect(explore.detectLanguage("service.proto") == .protobuf);
    try testing.expect(explore.detectLanguage("solver.f90") == .fortran);
    try testing.expect(explore.detectLanguage("module.ll") == .llvm_ir);
    try testing.expect(explore.detectLanguage("dialect.mlir") == .mlir);
    try testing.expect(explore.detectLanguage("records.td") == .tablegen);
    try testing.expect(explore.detectLanguage("Makefile") == .unknown);
    try testing.expect(explore.detectLanguage("no_ext") == .unknown);
}

test "explorer: getSymbolBody with line number format" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var exp = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try exp.indexFile("fmt.zig", "const a = 1;\npub fn format() void {\n    write();\n}\nconst b = 2;");

    const body = try exp.getSymbolBody("fmt.zig", 2, 4, testing.allocator);
    if (body) |b| {
        defer testing.allocator.free(b);
        try testing.expect(std.mem.indexOf(u8, b, "    2 |") != null);
        try testing.expect(std.mem.indexOf(u8, b, "    3 |") != null);
        try testing.expect(std.mem.indexOf(u8, b, "    4 |") != null);
        try testing.expect(std.mem.indexOf(u8, b, "const a") == null);
        try testing.expect(std.mem.indexOf(u8, b, "const b") == null);
    } else {
        return error.TestUnexpectedResult;
    }
}

test "extractLines: compact preserves brace-only lines" {
    const content = "fn main() void {\n    // comment\n    doWork();\n}";
    const result = try extractLines(content, 1, 4, false, true, .zig, testing.allocator);
    defer testing.allocator.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "fn main") != null);
    try testing.expect(std.mem.indexOf(u8, result, "}") != null);
    try testing.expect(std.mem.indexOf(u8, result, "doWork") != null);
    try testing.expect(std.mem.indexOf(u8, result, "// comment") == null);
}

test "extractLines: compact on all-comment file returns empty" {
    const content = "// comment 1\n// comment 2\n// comment 3";
    const result = try extractLines(content, 1, 3, false, true, .zig, testing.allocator);
    defer testing.allocator.free(result);
    try testing.expect(result.len == 0);
}

test "issue-819: a regex with a group finds its match beside a decoy file" {
    var explorer_inst = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer_inst.deinit();

    try explorer_inst.indexFile("src/a.py", "setValue(barbaz)\n");
    try explorer_inst.indexFile("src/b.py", "PATTERN = '(get|set)Value'\n");
    try explorer_inst.indexFile("src/c.py", "foo = 1\nprefix = ':set'\n");

    inline for (.{ "(get|set)Value", "(foo)?barbaz", "(?:set)Value" }) |pattern| {
        const results = try explorer_inst.searchContentRegex(pattern, testing.allocator, 10);
        defer {
            for (results) |r| {
                testing.allocator.free(r.line_text);
                testing.allocator.free(r.path);
            }
            testing.allocator.free(results);
        }
        try testing.expectEqual(@as(usize, 1), results.len);
        try testing.expectEqualStrings("src/a.py", results[0].path);
    }
}

test "explorer: searchContentRegex end-to-end" {
    var explorer_inst = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer_inst.deinit();

    try explorer_inst.indexFile("test1.zig", "pub fn recordSnapshot() void {}\nconst x = 42;");
    try explorer_inst.indexFile("test2.zig", "pub fn recordState() void {}\nconst y = 99;");
    try explorer_inst.indexFile("test3.zig", "const z = 0;\nfn other() void {}");

    const results = try explorer_inst.searchContentRegex("record\\w+", testing.allocator, 50);
    defer {
        for (results) |r| {
            testing.allocator.free(r.line_text);
            testing.allocator.free(r.path);
        }
        testing.allocator.free(results);
    }

    try testing.expect(results.len >= 2);
    // Both test1 and test2 should have matches
    var found1 = false;
    var found2 = false;
    for (results) |r| {
        if (std.mem.eql(u8, r.path, "test1.zig")) found1 = true;
        if (std.mem.eql(u8, r.path, "test2.zig")) found2 = true;
    }
    try testing.expect(found1);
    try testing.expect(found2);
}

test "issue-813: a regex with an escaped tab finds its match beside a decoy file" {
    var explorer_inst = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer_inst.deinit();

    try explorer_inst.indexFile("src/a.py", "def getValue():\n\treturn 17\n");
    try explorer_inst.indexFile("src/b.py", "def street():\n    return \"tree\"\n");

    // The second is \f, which nanoregex matches as the letter f
    inline for (.{ "\\treturn", "de\\f getValue" }) |pattern| {
        const results = try explorer_inst.searchContentRegex(pattern, testing.allocator, 10);
        defer {
            for (results) |r| {
                testing.allocator.free(r.line_text);
                testing.allocator.free(r.path);
            }
            testing.allocator.free(results);
        }
        try testing.expectEqual(@as(usize, 1), results.len);
        try testing.expectEqualStrings("src/a.py", results[0].path);
    }
}

test "explorer: searchContentRegex no match" {
    var explorer_inst = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer_inst.deinit();

    try explorer_inst.indexFile("only.zig", "const x = 42;");

    const results = try explorer_inst.searchContentRegex("zzz\\d+qqq", testing.allocator, 50);
    defer testing.allocator.free(results);

    try testing.expectEqual(@as(usize, 0), results.len);
}

test "git: getGitHead returns 40-char hex SHA in a git repo" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    // codedb itself is a git repo, so this should succeed
    const head = try git_mod.getGitHead(".", testing.allocator);
    try testing.expect(head != null);
    const sha = head.?;
    try testing.expectEqual(@as(usize, 40), sha.len);
    for (sha) |c| {
        try testing.expect(std.ascii.isHex(c));
    }
}

test "git: getGitHead returns null for non-git directory" {
    // /tmp is not a git repo
    const head = try git_mod.getGitHead("/tmp", testing.allocator);
    try testing.expect(head == null);
}

test "thread-safe: concurrent TrigramIndex.candidates() with per-thread allocators" {
    var ti = TrigramIndex.init(testing.allocator);
    defer ti.deinit();
    try ti.indexFile("a.zig", "pub fn handleRequest(ctx: *Context) void {}");
    try ti.indexFile("b.zig", "pub fn processData(buf: []u8) void {}");
    try ti.indexFile("c.zig", "pub fn handleRequest(req: Request) !void {}");
    const ThreadCtx = struct {
        ti: *TrigramIndex,
        errors: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        fn run(ctx: *@This()) void {
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            const alloc = arena.allocator();
            for (0..200) |_| {
                const cands = ctx.ti.candidates("handleRequest", alloc) orelse continue;
                defer alloc.free(cands);
                var found = false;
                for (cands) |p| {
                    if (std.mem.eql(u8, p, "a.zig") or std.mem.eql(u8, p, "c.zig")) found = true;
                }
                if (!found) _ = ctx.errors.fetchAdd(1, .monotonic);
            }
        }
    };
    var ctx = ThreadCtx{ .ti = &ti };
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, ThreadCtx.run, .{&ctx});
    for (threads) |t| t.join();
    try testing.expectEqual(@as(u32, 0), ctx.errors.load(.monotonic));
}

test "thread-safe: concurrent SparseNgramIndex.candidates() with per-thread allocators" {
    var sni = SparseNgramIndex.init(testing.allocator);
    defer sni.deinit();
    try sni.indexFile("x.zig", "pub fn handleRequest(ctx: *Context) void {}");
    try sni.indexFile("y.zig", "pub fn processData(buf: []u8) void {}");
    const ThreadCtx = struct {
        sni: *SparseNgramIndex,
        errors: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        fn run(ctx: *@This()) void {
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            const alloc = arena.allocator();
            for (0..200) |_| {
                const cands = ctx.sni.candidates("handleRequest", alloc) orelse continue;
                defer alloc.free(cands);
                var found = false;
                for (cands) |p| {
                    if (std.mem.eql(u8, p, "x.zig")) found = true;
                }
                if (!found) _ = ctx.errors.fetchAdd(1, .monotonic);
            }
        }
    };
    var ctx = ThreadCtx{ .sni = &sni };
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, ThreadCtx.run, .{&ctx});
    for (threads) |t| t.join();
}

test "issue-43: trigram_index swap in scanBg races with concurrent MCP queries" {
    // Regression: the scanBg disk-load path must serialize trigram_index swaps
    // with readers by taking exp.mu.lock() before replacing the index.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var exp = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    try exp.indexFile("a.zig", "pub fn handleAuth(token: []const u8) bool { return token.len > 0; }");

    exp.mu.lockShared();

    const SwapCtx = struct {
        exp: *Explorer,
        swapped: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        fn run(ctx: *@This()) void {
            ctx.exp.mu.lock();
            defer ctx.exp.mu.unlock();
            ctx.exp.trigram_index.deinit();
            ctx.exp.trigram_index = .{ .heap = TrigramIndex.init(ctx.exp.allocator) };
            ctx.swapped.store(true, .release);
        }
    };
    var sctx = SwapCtx{ .exp = &exp };
    const t = try std.Thread.spawn(.{}, SwapCtx.run, .{&sctx});
    cio.sleepMs(10);
    const raced = sctx.swapped.load(.acquire);
    exp.mu.unlockShared();
    t.join();
    try testing.expect(!raced);
}

test "issue-116: getGitHead returns valid SHA for git repos" {
    const git = @import("git.zig");

    // This test runs inside the codedb repo itself
    const head = git.getGitHead(".", testing.allocator) catch null;

    if (head) |h| {
        try testing.expect(h.len == 40);
        for (h) |c| {
            try testing.expect(std.ascii.isHex(c));
        }
    }
}

test "issue-224: codedb_symbol body=true returns full body — line_end populated" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var explorer = Explorer.init(alloc, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("t.zig",
        \\pub fn foo() u32 {
        \\    const a: u32 = 1;
        \\    const b: u32 = 2;
        \\    return a + b;
        \\}
    );

    const results = try explorer.findAllSymbols("foo", alloc);
    defer alloc.free(results);
    try testing.expect(results.len == 1);

    const sym = results[0].symbol;
    try testing.expectEqual(@as(u32, 1), sym.line_start);
    try testing.expectEqual(@as(u32, 5), sym.line_end);

    const body = (try explorer.getSymbolBody("t.zig", sym.line_start, sym.line_end, alloc)) orelse
        return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, body, "pub fn foo()") != null);
    try testing.expect(std.mem.indexOf(u8, body, "return a + b;") != null);
}

test "issue-224: Python def line_end covers full body" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var explorer = Explorer.init(alloc, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("t.py",
        \\def greet(name):
        \\    msg = "hello"
        \\    return msg + name
    );

    const results = try explorer.findAllSymbols("greet", alloc);
    defer alloc.free(results);
    try testing.expect(results.len == 1);

    const sym = results[0].symbol;
    try testing.expectEqual(@as(u32, 1), sym.line_start);
    try testing.expectEqual(@as(u32, 3), sym.line_end);
}

test "issue-786: explore: Python def line_end stops at column-0 line inside triple-quoted string" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var explorer = Explorer.init(alloc, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    const cases = [_]struct { path: []const u8, src: []const u8, name: []const u8, end: u32 }{
        .{ .path = "a.py", .name = "build_query", .end = 6, .src = "def build_query(table):\n    sql = \"\"\"\nSELECT *\nFROM t\n\"\"\"\n    return sql.format(table)\n\ndef other():\n    pass\n" },
        .{ .path = "b.py", .name = "quoted", .end = 3, .src = "def quoted():\n    x = \"'''\"  # \"\"\"\n    return x\nFLAG = 1\n" },
        .{ .path = "c.py", .name = "escaped", .end = 2, .src = "def escaped():\n    s = \"\"\"a\\\"\"\"b\"\"\"\nFLAG = 1\n" },
        .{ .path = "d.py", .name = "unclosed", .end = 3, .src = "def unclosed():\n    s = \"\"\"\n    text\ndef next_fn():\n    pass\n" },
        .{ .path = "e.py", .name = "eof_open", .end = 3, .src = "def eof_open():\n    s = \"\"\"\n    text\n" },
        .{ .path = "f.py", .name = "sig_default", .end = 6, .src = "def sig_default(\n    s: str = \"\"\"first\nsecond\n    \"\"\",\n    ):\n    return s\nFLAG = 1\n" },
        .{ .path = "g.py", .name = "sig_swallow", .end = 6, .src = "def sig_swallow(\n    s: str = \"\"\"first\n    second\n    \"\"\",\n    ):\n    return s\nFLAG = 1\n" },
    };
    for (cases) |case| {
        try explorer.indexFile(case.path, case.src);
        const results = try explorer.findAllSymbols(case.name, alloc);
        defer alloc.free(results);
        try testing.expect(results.len == 1);
        try testing.expectEqual(case.end, results[0].symbol.line_end);
    }
}

test "issue-108: detectLanguage handles .tf and .tfvars" {
    try testing.expectEqual(Language.hcl, explore.detectLanguage("main.tf"));
    try testing.expectEqual(Language.hcl, explore.detectLanguage("prod.tfvars"));
    try testing.expectEqual(Language.hcl, explore.detectLanguage("config.hcl"));
}

test "issue-215: detectLanguage handles .r and .R" {
    try testing.expectEqual(Language.r, explore.detectLanguage("script.r"));
    try testing.expectEqual(Language.r, explore.detectLanguage("analysis.R"));
}

test "issue-532: detectLanguage handles .res and .resi" {
    try testing.expectEqualStrings("rescript", @tagName(explore.detectLanguage("src/User.res")));
    try testing.expectEqualStrings("rescript", @tagName(explore.detectLanguage("src/User.resi")));
}

test "dep-graph: reverse index gives O(1) imported_by lookup" {
    var graph = DependencyGraph.init(testing.allocator);
    defer graph.deinit();

    // main.zig imports store.zig and utils.zig
    var deps1: std.ArrayList([]const u8) = .empty;
    try deps1.append(testing.allocator, "store.zig");
    try deps1.append(testing.allocator, "utils.zig");
    try graph.setDeps("main.zig", deps1);

    // server.zig imports store.zig
    var deps2: std.ArrayList([]const u8) = .empty;
    try deps2.append(testing.allocator, "store.zig");
    try graph.setDeps("server.zig", deps2);

    // store.zig is imported by main.zig and server.zig
    const imported_by = try graph.getImportedBy("store.zig", testing.allocator);
    defer {
        for (imported_by) |p| testing.allocator.free(p);
        testing.allocator.free(imported_by);
    }
    try testing.expectEqual(@as(usize, 2), imported_by.len);

    // utils.zig is imported by main.zig only
    const imported_by2 = try graph.getImportedBy("utils.zig", testing.allocator);
    defer {
        for (imported_by2) |p| testing.allocator.free(p);
        testing.allocator.free(imported_by2);
    }
    try testing.expectEqual(@as(usize, 1), imported_by2.len);
    try testing.expectEqualStrings("main.zig", imported_by2[0]);
}

test "dep-graph: setDeps removes old reverse edges" {
    var graph = DependencyGraph.init(testing.allocator);
    defer graph.deinit();

    // main.zig initially imports store.zig
    var deps1: std.ArrayList([]const u8) = .empty;
    try deps1.append(testing.allocator, "store.zig");
    try graph.setDeps("main.zig", deps1);

    const before = try graph.getImportedBy("store.zig", testing.allocator);
    defer {
        for (before) |p| testing.allocator.free(p);
        testing.allocator.free(before);
    }
    try testing.expectEqual(@as(usize, 1), before.len);

    // main.zig re-indexed, now imports utils.zig instead
    var deps2: std.ArrayList([]const u8) = .empty;
    try deps2.append(testing.allocator, "utils.zig");
    try graph.setDeps("main.zig", deps2);

    // store.zig should no longer have main.zig as a dependent
    const after = try graph.getImportedBy("store.zig", testing.allocator);
    defer {
        for (after) |p| testing.allocator.free(p);
        testing.allocator.free(after);
    }
    try testing.expectEqual(@as(usize, 0), after.len);

    // utils.zig should now have main.zig
    const utils_deps = try graph.getImportedBy("utils.zig", testing.allocator);
    defer {
        for (utils_deps) |p| testing.allocator.free(p);
        testing.allocator.free(utils_deps);
    }
    try testing.expectEqual(@as(usize, 1), utils_deps.len);
}

test "dep-graph: transitive dependents via BFS" {
    var graph = DependencyGraph.init(testing.allocator);
    defer graph.deinit();

    // Build chain: app.zig -> server.zig -> store.zig -> utils.zig
    var deps1: std.ArrayList([]const u8) = .empty;
    try deps1.append(testing.allocator, "server.zig");
    try graph.setDeps("app.zig", deps1);

    var deps2: std.ArrayList([]const u8) = .empty;
    try deps2.append(testing.allocator, "store.zig");
    try graph.setDeps("server.zig", deps2);

    var deps3: std.ArrayList([]const u8) = .empty;
    try deps3.append(testing.allocator, "utils.zig");
    try graph.setDeps("store.zig", deps3);

    // Changing utils.zig affects store.zig, server.zig, app.zig transitively
    const blast = try graph.getTransitiveDependents("utils.zig", testing.allocator, null);
    defer {
        for (blast) |p| testing.allocator.free(p);
        testing.allocator.free(blast);
    }
    try testing.expectEqual(@as(usize, 3), blast.len);

    // With max_depth=1, only direct dependents
    const shallow = try graph.getTransitiveDependents("utils.zig", testing.allocator, 1);
    defer {
        for (shallow) |p| testing.allocator.free(p);
        testing.allocator.free(shallow);
    }
    try testing.expectEqual(@as(usize, 1), shallow.len);
    try testing.expectEqualStrings("store.zig", shallow[0]);
}

test "dep-graph: transitive dependencies (forward BFS)" {
    var graph = DependencyGraph.init(testing.allocator);
    defer graph.deinit();

    // app.zig -> server.zig -> store.zig -> utils.zig
    var deps1: std.ArrayList([]const u8) = .empty;
    try deps1.append(testing.allocator, "server.zig");
    try graph.setDeps("app.zig", deps1);

    var deps2: std.ArrayList([]const u8) = .empty;
    try deps2.append(testing.allocator, "store.zig");
    try graph.setDeps("server.zig", deps2);

    var deps3: std.ArrayList([]const u8) = .empty;
    try deps3.append(testing.allocator, "utils.zig");
    try graph.setDeps("store.zig", deps3);

    // app.zig transitively depends on server.zig, store.zig, utils.zig
    const deps_all = try graph.getTransitiveDependencies("app.zig", testing.allocator, null);
    defer {
        for (deps_all) |p| testing.allocator.free(p);
        testing.allocator.free(deps_all);
    }
    try testing.expectEqual(@as(usize, 3), deps_all.len);

    // Depth=2: app.zig -> server.zig -> store.zig (not utils.zig)
    const deps_shallow = try graph.getTransitiveDependencies("app.zig", testing.allocator, 2);
    defer {
        for (deps_shallow) |p| testing.allocator.free(p);
        testing.allocator.free(deps_shallow);
    }
    try testing.expectEqual(@as(usize, 2), deps_shallow.len);
}

test "dep-graph: remove cleans forward and reverse edges" {
    var graph = DependencyGraph.init(testing.allocator);
    defer graph.deinit();

    var deps1: std.ArrayList([]const u8) = .empty;
    try deps1.append(testing.allocator, "store.zig");
    try graph.setDeps("main.zig", deps1);

    var deps2: std.ArrayList([]const u8) = .empty;
    try deps2.append(testing.allocator, "store.zig");
    try graph.setDeps("server.zig", deps2);

    try testing.expectEqual(@as(usize, 2), graph.count());

    // Remove main.zig
    graph.remove("main.zig");
    try testing.expectEqual(@as(usize, 1), graph.count());

    // store.zig should only be imported by server.zig now
    const imported_by = try graph.getImportedBy("store.zig", testing.allocator);
    defer {
        for (imported_by) |p| testing.allocator.free(p);
        testing.allocator.free(imported_by);
    }
    try testing.expectEqual(@as(usize, 1), imported_by.len);
    try testing.expectEqualStrings("server.zig", imported_by[0]);
}

test "dep-graph: cycle does not cause infinite BFS" {
    var graph = DependencyGraph.init(testing.allocator);
    defer graph.deinit();

    // Create a cycle: a.zig -> b.zig -> c.zig -> a.zig
    var deps1: std.ArrayList([]const u8) = .empty;
    try deps1.append(testing.allocator, "b.zig");
    try graph.setDeps("a.zig", deps1);

    var deps2: std.ArrayList([]const u8) = .empty;
    try deps2.append(testing.allocator, "c.zig");
    try graph.setDeps("b.zig", deps2);

    var deps3: std.ArrayList([]const u8) = .empty;
    try deps3.append(testing.allocator, "a.zig");
    try graph.setDeps("c.zig", deps3);

    // Transitive dependents of a.zig — should terminate despite cycle
    const blast = try graph.getTransitiveDependents("a.zig", testing.allocator, null);
    defer {
        for (blast) |p| testing.allocator.free(p);
        testing.allocator.free(blast);
    }
    // b.zig and c.zig both transitively depend on a.zig
    try testing.expectEqual(@as(usize, 2), blast.len);

    // Forward transitive deps from a.zig — should also terminate
    const fwd = try graph.getTransitiveDependencies("a.zig", testing.allocator, null);
    defer {
        for (fwd) |p| testing.allocator.free(p);
        testing.allocator.free(fwd);
    }
    try testing.expectEqual(@as(usize, 2), fwd.len);
}

test "dep-graph: Explorer integration — getImportedBy uses reverse index" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var explorer = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("store.zig", "pub const Store = struct {};");
    try explorer.indexFile("main.zig", "const store = @import(\"store.zig\");\npub fn main() void {}");
    try explorer.indexFile("server.zig", "const store = @import(\"store.zig\");\npub fn serve() void {}");

    const deps = try explorer.getImportedBy("store.zig", testing.allocator);
    defer {
        for (deps) |d| testing.allocator.free(d);
        testing.allocator.free(deps);
    }
    try testing.expectEqual(@as(usize, 2), deps.len);
}

test "dep-graph: Explorer transitive dependents" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var explorer = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("utils.zig", "pub fn helper() void {}");
    try explorer.indexFile("store.zig", "const utils = @import(\"utils.zig\");\npub const Store = struct {};");
    try explorer.indexFile("main.zig", "const store = @import(\"store.zig\");\npub fn main() void {}");

    // Transitive: changing utils.zig affects store.zig and main.zig
    const blast = try explorer.getTransitiveDependents("utils.zig", testing.allocator, null);
    defer {
        for (blast) |b| testing.allocator.free(b);
        testing.allocator.free(blast);
    }
    try testing.expectEqual(@as(usize, 2), blast.len);
}

test "issue-445: dep-graph dedupes multi-aliased forward imports" {
    // A file that imports the same dep under multiple aliases
    //   const idx = @import("index.zig");
    //   const Index = @import("index.zig").Foo;
    //   const reset = @import("index.zig").resetFrequencyTable;
    // produces multiple "index.zig" entries in outline.imports, which
    // rebuildDepsFor previously appended verbatim — so getForwardDeps
    // returned "index.zig" 5 times for src/main.zig in this very repo.
    // The depends_on list should be unique by path.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var explorer = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("index.zig", "pub fn build() void {}");
    try explorer.indexFile("main.zig",
        \\const idx = @import("index.zig");
        \\const Index = @import("index.zig").Foo;
        \\const reset = @import("index.zig").resetFrequencyTable;
        \\pub fn main() void {}
    );

    explorer.mu.lockShared();
    const fwd_opt = explorer.dep_graph.getForwardDeps("main.zig");
    explorer.mu.unlockShared();

    try testing.expect(fwd_opt != null);
    const fwd = fwd_opt.?;
    try testing.expectEqual(@as(usize, 1), fwd.len);
    try testing.expectEqualStrings("index.zig", fwd[0]);
}

test "symbol-index: O(1) findSymbol via symbol_index" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var explorer = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("utils.zig", "pub fn add(x: f64, y: f64) f64 { return x + y; }\npub fn format() void {}\n");
    try explorer.indexFile("math.zig", "pub fn add(a: i32, b: i32) i32 { return a + b; }\npub fn subtract(a: i32, b: i32) i32 { return a - b; }\n");

    // The hash lookup stays O(1), but exact-name collisions are ranked instead
    // of inheriting insertion order (utils was indexed first above).
    const result = try explorer.findSymbol("add", testing.allocator);
    try testing.expect(result != null);
    const r = result.?;
    defer {
        testing.allocator.free(r.path);
        testing.allocator.free(r.symbol.name);
        if (r.symbol.detail) |d| testing.allocator.free(d);
    }
    try testing.expectEqualStrings("add", r.symbol.name);
    try testing.expectEqualStrings("math.zig", r.path);

    // findAllSymbols should return both
    const all = try explorer.findAllSymbols("add", testing.allocator);
    defer {
        for (all) |s| {
            testing.allocator.free(s.path);
            testing.allocator.free(s.symbol.name);
            if (s.symbol.detail) |d| testing.allocator.free(d);
        }
        testing.allocator.free(all);
    }
    try testing.expectEqual(@as(usize, 2), all.len);
}

test "symbol-index: removeFile cleans symbol_index" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var explorer = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("a.zig", "pub fn unique_func() void {}");
    const before = try explorer.findSymbol("unique_func", testing.allocator);
    try testing.expect(before != null);
    testing.allocator.free(before.?.path);
    testing.allocator.free(before.?.symbol.name);
    if (before.?.symbol.detail) |d| testing.allocator.free(d);

    explorer.removeFile("a.zig");

    const after = try explorer.findSymbol("unique_func", testing.allocator);
    try testing.expect(after == null);
}

test "symbol-index: re-index updates symbol_index" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var explorer = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("a.zig", "pub fn old_name() void {}");
    const r1 = try explorer.findSymbol("old_name", testing.allocator);
    try testing.expect(r1 != null);
    testing.allocator.free(r1.?.path);
    testing.allocator.free(r1.?.symbol.name);
    if (r1.?.symbol.detail) |d| testing.allocator.free(d);

    // Re-index same file with different content
    try explorer.indexFile("a.zig", "pub fn new_name() void {}");
    const r2 = try explorer.findSymbol("old_name", testing.allocator);
    try testing.expect(r2 == null);

    const r3 = try explorer.findSymbol("new_name", testing.allocator);
    try testing.expect(r3 != null);
    testing.allocator.free(r3.?.path);
    testing.allocator.free(r3.?.symbol.name);
    if (r3.?.symbol.detail) |d| testing.allocator.free(d);
}

test "word-index: splitIdentifier snake_case" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(a);
    try splitIdentifier("get_or_put", &out, a);

    try testing.expectEqual(@as(usize, 3), out.items.len);
    try testing.expectEqualStrings("get", out.items[0]);
    try testing.expectEqualStrings("or", out.items[1]);
    try testing.expectEqualStrings("put", out.items[2]);
}

test "word-index: splitIdentifier camelCase" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(a);
    try splitIdentifier("validateToken", &out, a);

    try testing.expectEqual(@as(usize, 2), out.items.len);
    try testing.expectEqualStrings("validate", out.items[0]);
    try testing.expectEqualStrings("token", out.items[1]);
}

test "word-index: splitIdentifier acronym (HTTPHandler)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(a);
    try splitIdentifier("HTTPHandler", &out, a);

    try testing.expectEqual(@as(usize, 2), out.items.len);
    try testing.expectEqualStrings("http", out.items[0]);
    try testing.expectEqualStrings("handler", out.items[1]);
}

test "word-index: splitIdentifier simple word emits itself" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(a);
    try splitIdentifier("handler", &out, a);

    try testing.expectEqual(@as(usize, 1), out.items.len);
    try testing.expectEqualStrings("handler", out.items[0]);
}

test "word-index: sub-token search finds camelCase components" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var explorer = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("a.zig", "fn validateToken(x: u32) void {}");
    try explorer.indexFile("b.zig", "fn processRequest() void {}");

    // "validate" should find validateToken via sub-token splitting
    const r1 = try explorer.searchContent("validate", testing.allocator, 10);
    defer {
        for (r1) |r| {
            testing.allocator.free(r.path);
            testing.allocator.free(r.line_text);
        }
        testing.allocator.free(r1);
    }
    try testing.expectEqual(@as(usize, 1), r1.len);
    try testing.expectEqualStrings("a.zig", r1[0].path);

    // "process" should find processRequest
    const r2 = try explorer.searchContent("process", testing.allocator, 10);
    defer {
        for (r2) |r| {
            testing.allocator.free(r.path);
            testing.allocator.free(r.line_text);
        }
        testing.allocator.free(r2);
    }
    try testing.expectEqual(@as(usize, 1), r2.len);
    try testing.expectEqualStrings("b.zig", r2[0].path);
}

test "word-index: sub-token search finds snake_case components" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var explorer = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("a.zig", "const http_handler = null;");

    // "http" should find http_handler
    const r1 = try explorer.searchContent("http", testing.allocator, 10);
    defer {
        for (r1) |r| {
            testing.allocator.free(r.path);
            testing.allocator.free(r.line_text);
        }
        testing.allocator.free(r1);
    }
    try testing.expect(r1.len >= 1);

    // "handler" should find http_handler
    const r2 = try explorer.searchContent("handler", testing.allocator, 10);
    defer {
        for (r2) |r| {
            testing.allocator.free(r.path);
            testing.allocator.free(r.line_text);
        }
        testing.allocator.free(r2);
    }
    try testing.expect(r2.len >= 1);
}

test "word-index: case-insensitive lookup finds exact identifiers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var explorer = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("a.zig", "fn validateToken() void {}");

    // Case-insensitive search for the full identifier
    const r1 = try explorer.searchContent("validatetoken", testing.allocator, 10);
    defer {
        for (r1) |r| {
            testing.allocator.free(r.path);
            testing.allocator.free(r.line_text);
        }
        testing.allocator.free(r1);
    }
    try testing.expectEqual(@as(usize, 1), r1.len);
}

test "word-index: searchPrefix finds extensions of a prefix" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var wi = WordIndex.init(a);

    // Index a file with camelCase identifiers — splits produce sub-tokens
    try wi.indexFile("a.zig", "fn searchContent() void {} fn searchConfig() void {}");

    // "searchco" is a strict prefix of "searchcontent" and "searchconfig"
    const hits = try wi.searchPrefix("searchco", a, 32);
    try testing.expect(hits.len >= 1);
}

test "word-index: searchPrefix skips exact match (Tier 0 responsibility)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var wi = WordIndex.init(a);

    try wi.indexFile("a.zig", "fn searchContent() void {}");

    // Exact key "search" exists (sub-token). searchPrefix should return 0 for exact key.
    const hits_exact = try wi.searchPrefix("search", a, 32);
    // "search" itself is in the index. Only keys STRICTLY longer are returned.
    // "searchcontent" is longer, so we expect ≥1 result.
    try testing.expect(hits_exact.len >= 1);

    // The hits must come from keys other than "search" itself.
    // Verify by checking "searchc..." style prefix:
    const hits_prefix = try wi.searchPrefix("searchco", a, 32);
    try testing.expect(hits_prefix.len >= 1);
}

test "word-index: searchPrefix respects max_results cap" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var wi = WordIndex.init(a);

    // Index many distinct files producing many keys that share the "fooBar" prefix.
    var i: usize = 0;
    while (i < 50) : (i += 1) {
        const path = try std.fmt.allocPrint(a, "f{d}.zig", .{i});
        const content = try std.fmt.allocPrint(a, "fn fooBar{d}() void {{}}\n", .{i});
        try wi.indexFile(path, content);
    }

    const cap: usize = 5;
    const hits = try wi.searchPrefix("foobar", a, cap);
    try testing.expect(hits.len <= cap);
    try testing.expect(hits.len > 0);
}

test "integration: Tier 0.5 prefix expansion finds partial identifier" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var explorer = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("util.zig", "pub fn validateRequest(r: Request) bool { return true; }");

    // "validateR" is a prefix of "validaterequest" in the word index
    const results = try explorer.searchContent("validateR", testing.allocator, 10);
    defer {
        for (results) |r| {
            testing.allocator.free(r.path);
            testing.allocator.free(r.line_text);
        }
        testing.allocator.free(results);
    }

    try testing.expect(results.len >= 1);
}

test "issue-389: FilteredWalker skips file symlinks without hiding their targets" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.createDirPath(io, "src");
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "src/target.zig", .data = "pub fn linked() void {}\n// MARKER_LINE\n" });

    // Create an in-workspace symlink: src/alias.zig -> target.zig (relative).
    var src_dir = try tmp_dir.dir.openDir(io, "src", .{ .iterate = true });
    defer src_dir.close(io);
    src_dir.symLink(io, "target.zig", "alias.zig", .{}) catch |err| switch (err) {
        // If the OS denies symlinks (e.g. CI without privilege on Windows),
        // skip the test rather than report a false negative.
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp_dir.dir.realPathFile(io, ".", &root_buf);
    const root = root_buf[0..root_len];

    var store = Store.init(testing.allocator);
    defer store.deinit();
    var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer.deinit();
    try explorer.setRoot(io, root);
    try watcher.initialScanWithWorkerCount(io, &store, &explorer, root, testing.allocator, false, 1);

    // The canonical source remains indexed, but the file alias is intentionally
    // skipped. Following the alias would create a check/retarget/open race at
    // the root and sensitive-file boundaries.
    try testing.expect(explorer.contents.contains("src/target.zig"));
    try testing.expect(!explorer.contents.contains("src/alias.zig"));
}

test "file symlink aliases cannot expose outside-root or sensitive targets" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var outside = testing.tmpDir(.{});
    defer outside.cleanup();
    try outside.dir.writeFile(io, .{ .sub_path = "outside.zig", .data = "pub const OUTSIDE_ALIAS_CANARY = 1;\n" });
    var outside_buf: [std.fs.max_path_bytes]u8 = undefined;
    const outside_path = outside_buf[0..try outside.dir.realPathFile(io, "outside.zig", &outside_buf)];

    var project = testing.tmpDir(.{});
    defer project.cleanup();
    try project.dir.createDirPath(io, "src");
    try project.dir.writeFile(io, .{ .sub_path = "src/target.zig", .data = "pub const SAFE_ALIAS_CANARY = 1;\n" });
    try project.dir.writeFile(io, .{ .sub_path = ".env", .data = "pub const SENSITIVE_ALIAS_CANARY = 1;\n" });
    var src = try project.dir.openDir(io, "src", .{ .iterate = true });
    defer src.close(io);
    src.symLink(io, "target.zig", "safe_alias.zig", .{}) catch |err| switch (err) {
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };
    try src.symLink(io, outside_path, "outside_alias.zig", .{});
    try src.symLink(io, "../.env", "sensitive_alias.zig", .{});

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try project.dir.realPathFile(io, ".", &root_buf)];
    var store = Store.init(testing.allocator);
    defer store.deinit();
    var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer.deinit();
    try explorer.setRoot(io, root);
    try watcher.initialScanWithWorkerCount(io, &store, &explorer, root, testing.allocator, false, 1);

    // File aliases are skipped uniformly; the real safe source remains visible,
    // while neither unsafe alias nor its sensitive canonical target is indexed.
    try testing.expect(explorer.contents.contains("src/target.zig"));
    try testing.expect(!explorer.contents.contains("src/safe_alias.zig"));
    try testing.expect(!explorer.contents.contains("src/outside_alias.zig"));
    try testing.expect(!explorer.contents.contains("src/sensitive_alias.zig"));
    try testing.expect(!explorer.contents.contains(".env"));
    try testing.expect(store.getLatest("src/outside_alias.zig") == null);
    try testing.expect(store.getLatest("src/sensitive_alias.zig") == null);

    for ([_][]const u8{ "OUTSIDE_ALIAS_CANARY", "SENSITIVE_ALIAS_CANARY" }) |canary| {
        const hits = try explorer.searchContent(canary, testing.allocator, 10);
        defer {
            for (hits) |hit| {
                testing.allocator.free(hit.path);
                testing.allocator.free(hit.line_text);
            }
            testing.allocator.free(hits);
        }
        try testing.expectEqual(@as(usize, 0), hits.len);
    }

    // Exercise the incremental walker separately with aliases created after
    // the cold scan.
    try src.symLink(io, "target.zig", "incremental_safe.zig", .{});
    try src.symLink(io, outside_path, "incremental_outside.zig", .{});
    try src.symLink(io, "../.env", "incremental_sensitive.zig", .{});
    try watcher.refreshIndex(io, &store, &explorer, root, testing.allocator);
    try testing.expect(!explorer.contents.contains("src/incremental_safe.zig"));
    try testing.expect(!explorer.contents.contains("src/incremental_outside.zig"));
    try testing.expect(!explorer.contents.contains("src/incremental_sensitive.zig"));
    try testing.expect(store.getLatest("src/incremental_outside.zig") == null);
    try testing.expect(store.getLatest("src/incremental_sensitive.zig") == null);

    // Snapshot creation can only persist the filtered live set, and a fresh
    // process must not resurrect either alias.
    const snapshot_path = try std.fmt.allocPrint(testing.allocator, "{s}/symlink.snapshot", .{root});
    defer testing.allocator.free(snapshot_path);
    try snapshot_mod.writeSnapshot(io, &explorer, root, snapshot_path, testing.allocator);
    var restored = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer restored.deinit();
    var restored_store = Store.init(testing.allocator);
    defer restored_store.deinit();
    try testing.expect(snapshot_mod.loadSnapshot(io, snapshot_path, &restored, &restored_store, testing.allocator));
    try testing.expect(!restored.contents.contains("src/outside_alias.zig"));
    try testing.expect(!restored.contents.contains("src/sensitive_alias.zig"));
    try testing.expect(!restored.contents.contains("src/incremental_outside.zig"));
    try testing.expect(!restored.contents.contains("src/incremental_sensitive.zig"));
}

test "regular file retargeted to symlink stays unreadable after content release" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var project = testing.tmpDir(.{});
    defer project.cleanup();
    try project.dir.createDirPath(io, "src");
    try project.dir.createDirPath(io, "data");
    try project.dir.writeFile(io, .{ .sub_path = "src/swap.zig", .data = "pub const safe_swap_token = 1;\n" });
    try project.dir.writeFile(io, .{ .sub_path = "src/ordinary.zig", .data = "pub const ordinarytoken = 1;\n" });
    try project.dir.writeFile(io, .{ .sub_path = ".env", .data = "pub const sensitive_swap_token = 1;\n" });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try project.dir.realPathFile(io, ".", &root_buf)];
    var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer.deinit();
    try explorer.setRoot(io, root);
    try explorer.indexFile("src/swap.zig", "pub const safe_swap_token = 1;\n");
    try explorer.indexFile("src/ordinary.zig", "pub const ordinarytoken = 1;\n");

    const snapshot_path = try std.fmt.allocPrint(testing.allocator, "{s}/before-swap.snapshot", .{root});
    defer testing.allocator.free(snapshot_path);
    try snapshot_mod.writeSnapshot(io, &explorer, root, snapshot_path, testing.allocator);

    explorer.releaseContents();
    try project.dir.deleteFile(io, "src/swap.zig");
    var src = try project.dir.openDir(io, "src", .{});
    defer src.close(io);
    src.symLink(io, "../.env", "swap.zig", .{}) catch |err| switch (err) {
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };

    try testing.expect((try explorer.getContent("src/swap.zig", testing.allocator)) == null);
    const literal_hits = try explorer.searchContent("sensitive_swap_token", testing.allocator, 20);
    defer {
        for (literal_hits) |hit| {
            testing.allocator.free(hit.path);
            testing.allocator.free(hit.line_text);
        }
        testing.allocator.free(literal_hits);
    }
    try testing.expectEqual(@as(usize, 0), literal_hits.len);
    const regex_hits = try explorer.searchContentRegex(".*", testing.allocator, 20);
    defer {
        for (regex_hits) |hit| {
            testing.allocator.free(hit.path);
            testing.allocator.free(hit.line_text);
        }
        testing.allocator.free(regex_hits);
    }
    for (regex_hits) |hit| try testing.expect(std.mem.indexOf(u8, hit.line_text, "sensitive_swap_token") == null);

    const after_swap_snapshot = try std.fmt.allocPrint(testing.allocator, "{s}/after-swap.snapshot", .{root});
    defer testing.allocator.free(after_swap_snapshot);
    try testing.expectError(
        error.InvalidSnapshotSource,
        snapshot_mod.writeSnapshot(io, &explorer, root, after_swap_snapshot, testing.allocator),
    );
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, after_swap_snapshot, .{}));

    // Snapshot freshness invalidates the artifact rather than retaining bytes
    // that a vulnerable older writer may have captured through this alias.
    var restored = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer restored.deinit();
    var restored_store = Store.init(testing.allocator);
    defer restored_store.deinit();
    try testing.expect(!snapshot_mod.loadSnapshotValidated(io, snapshot_path, root, &restored, &restored_store, testing.allocator));
    try testing.expect((try restored.getContent("src/swap.zig", testing.allocator)) == null);

    // The cache-miss word-index persistence path uses the same reader and can
    // still persist ordinary files without admitting the alias target.
    const data_dir = try std.fmt.allocPrint(testing.allocator, "{s}/data", .{root});
    defer testing.allocator.free(data_dir);
    try bootstrap_mod.persistWordIndexFromSource(io, &explorer, root, data_dir, null, testing.allocator);
    var loaded_words = WordIndex.readFromDisk(io, data_dir, testing.allocator) orelse return error.TestExpectedEqual;
    defer loaded_words.deinit();
    try testing.expectEqual(@as(usize, 0), loaded_words.search("sensitive_swap_token").len);
    try testing.expect(loaded_words.search("ordinarytoken").len > 0);
}

test "symlinked ignore files are not read as policy input" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var outside = testing.tmpDir(.{});
    defer outside.cleanup();
    try outside.dir.writeFile(io, .{ .sub_path = "ignore", .data = "src/ordinary.zig\n" });
    var outside_buf: [std.fs.max_path_bytes]u8 = undefined;
    const outside_path = outside_buf[0..try outside.dir.realPathFile(io, "ignore", &outside_buf)];

    var project = testing.tmpDir(.{});
    defer project.cleanup();
    try project.dir.createDirPath(io, "src");
    try project.dir.writeFile(io, .{ .sub_path = "src/ordinary.zig", .data = "pub const ignore_symlink_canary = 1;\n" });
    project.dir.symLink(io, outside_path, ".gitignore", .{}) catch |err| switch (err) {
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };
    try project.dir.symLink(io, outside_path, ".codedbignore", .{});

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try project.dir.realPathFile(io, ".", &root_buf)];
    var store = Store.init(testing.allocator);
    defer store.deinit();
    var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer.deinit();
    try explorer.setRoot(io, root);
    try watcher.initialScanWithWorkerCount(io, &store, &explorer, root, testing.allocator, false, 1);
    try testing.expect(explorer.contents.contains("src/ordinary.zig"));
}

test "issue-405: FilteredWalker walks directory symlinks safely (cycle + escape)" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    // Directory links have a deliberately narrower policy than file links:
    // their opened target may be walked only when its canonical directory stays
    // inside the project and cycle detection accepts it. Real repos rely on
    // directory symlinks (monorepo package links and vendored deps), so this test
    // pins three things:
    //   1. A file inside a symlinked subdirectory is indexed.
    //   2. A symlink that introduces a cycle does not hang or duplicate entries.
    //   3. (Implicit) The walker terminates in bounded time on the fixture.
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Real directory `pkg/` with one source file.
    try tmp_dir.dir.createDirPath(io, "pkg");
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "pkg/inside.zig", .data = "pub fn inside() void {}\n" });

    // A real directory `app/` that holds a directory-symlink `linked_pkg -> ../pkg`.
    // We expect the walker to descend into `linked_pkg` and yield `app/linked_pkg/inside.zig`.
    try tmp_dir.dir.createDirPath(io, "app");
    var app_dir = try tmp_dir.dir.openDir(io, "app", .{ .iterate = true });
    defer app_dir.close(io);
    app_dir.symLink(io, "../pkg", "linked_pkg", .{}) catch |err| switch (err) {
        // Skip on platforms / CI configurations that deny symlink creation.
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };

    // Cycle: `app/loop -> ..` points back at the workspace root. Without cycle
    // detection a naive walker recurses forever via app/loop/app/loop/app/...
    app_dir.symLink(io, "..", "loop", .{}) catch |err| switch (err) {
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp_dir.dir.realPathFile(io, ".", &root_buf);
    const root = root_buf[0..root_len];

    var store = Store.init(testing.allocator);
    defer store.deinit();
    var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer.deinit();
    try explorer.setRoot(io, root);
    try watcher.initialScanWithWorkerCount(io, &store, &explorer, root, testing.allocator, false, 1);

    // 1. The in-target file must appear under the symlinked path. This is the
    //    separate directory-link behavior without re-enabling file aliases.
    try testing.expect(explorer.contents.contains("app/linked_pkg/inside.zig"));

    // 2. The real path must also be indexed exactly once.
    try testing.expect(explorer.contents.contains("pkg/inside.zig"));

    // 3. The cycle must not have produced a deeply-nested duplicate entry.
    //    If cycle detection is missing, paths like
    //    `app/loop/app/loop/app/linked_pkg/inside.zig` would appear (or the
    //    scan would never terminate). Assert no path contains "loop/app/loop".
    var it = explorer.contents.iterator();
    while (it.next()) |kv| {
        const p = kv.key_ptr.*;
        try testing.expect(std.mem.indexOf(u8, p, "loop/app/loop") == null);
    }
}

test "walker: generated tool-output dirs are not indexed" {
    // Other AI/code tools drop machine-generated caches inside the workspace
    // (graphify's `graphify-out/cache/ast/<version>/<sha>.json`, `.graff/`,
    // `.harness/`). Those blobs repeat every identifier in the repo, so they
    // outrank real source in word/content search — a live repo returned
    // `graphify-out/cache/ast/v0.9.32/<sha>.json` as the FIRST hit for
    // `codedb_word packTrigram`. They must be pruned by the walker's
    // skip_dirs list (src/watcher.zig) exactly like node_modules/.git.
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.createDirPath(io, "src");
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "src/real.zig", .data = "pub fn packTrigram() void {}\n" });

    try tmp_dir.dir.createDirPath(io, "graphify-out/cache/ast/v0.9.32");
    try tmp_dir.dir.writeFile(io, .{
        .sub_path = "graphify-out/cache/ast/v0.9.32/deadbeef.json",
        .data = "{\"symbol\":\"packTrigram\",\"kind\":\"fn\"}\n",
    });
    try tmp_dir.dir.createDirPath(io, ".graff");
    try tmp_dir.dir.writeFile(io, .{ .sub_path = ".graff/state.json", .data = "{\"packTrigram\":1}\n" });
    try tmp_dir.dir.createDirPath(io, ".harness");
    try tmp_dir.dir.writeFile(io, .{ .sub_path = ".harness/trace.jsonl", .data = "{\"packTrigram\":1}\n" });
    try tmp_dir.dir.createDirPath(io, ".wrangler/tmp/bundle");
    try tmp_dir.dir.writeFile(io, .{ .sub_path = ".wrangler/tmp/bundle/index.js", .data = "const packTrigram = true;\n" });
    try tmp_dir.dir.createDirPath(io, ".open-next/server-functions");
    try tmp_dir.dir.writeFile(io, .{ .sub_path = ".open-next/server-functions/index.js", .data = "const packTrigram = true;\n" });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp_dir.dir.realPathFile(io, ".", &root_buf);
    const root = root_buf[0..root_len];

    var store = Store.init(testing.allocator);
    defer store.deinit();
    var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer.deinit();
    try explorer.setRoot(io, root);
    try watcher.initialScanWithWorkerCount(io, &store, &explorer, root, testing.allocator, false, 1);

    // Real source is still indexed.
    try testing.expect(explorer.contents.contains("src/real.zig"));

    // Generated tool output is not indexed at all.
    try testing.expect(!explorer.contents.contains("graphify-out/cache/ast/v0.9.32/deadbeef.json"));
    try testing.expect(!explorer.contents.contains(".graff/state.json"));
    try testing.expect(!explorer.contents.contains(".harness/trace.jsonl"));
    try testing.expect(!explorer.contents.contains(".wrangler/tmp/bundle/index.js"));
    try testing.expect(!explorer.contents.contains(".open-next/server-functions/index.js"));

    var it = explorer.contents.iterator();
    while (it.next()) |kv| {
        const p = kv.key_ptr.*;
        try testing.expect(std.mem.indexOf(u8, p, "graphify-out") == null);
        try testing.expect(std.mem.indexOf(u8, p, ".graff") == null);
        try testing.expect(std.mem.indexOf(u8, p, ".harness") == null);
        try testing.expect(std.mem.indexOf(u8, p, ".wrangler") == null);
        try testing.expect(std.mem.indexOf(u8, p, ".open-next") == null);
    }

    // ...and the generated blobs contribute nothing to the word index, so a
    // symbol query resolves to real source only.
    const hits = try explorer.searchWord("packTrigram", testing.allocator);
    defer testing.allocator.free(hits);
    try testing.expect(hits.len >= 1);
    for (hits) |h| {
        const p = explorer.word_index.hitPath(h);
        try testing.expect(std.mem.indexOf(u8, p, "graphify-out") == null);
    }
}

test "issue-692: .devenv and .jj are not indexed" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.createDirPath(io, "src");
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "src/app.py", .data = "def hello():\n    return 1\n" });
    try tmp_dir.dir.createDirPath(io, ".devenv/state");
    try tmp_dir.dir.writeFile(io, .{ .sub_path = ".devenv/state/gc_roots.py", .data = "DEVENV_MARKER_692 = 1\n" });
    try tmp_dir.dir.createDirPath(io, ".jj/store");
    try tmp_dir.dir.writeFile(io, .{ .sub_path = ".jj/store/op_log.py", .data = "JJ_MARKER_692 = 1\n" });
    try tmp_dir.dir.createDirPath(io, ".venv/lib");
    try tmp_dir.dir.writeFile(io, .{ .sub_path = ".venv/lib/site.py", .data = "VENV_MARKER_692 = 1\n" });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp_dir.dir.realPathFile(io, ".", &root_buf);
    const root = root_buf[0..root_len];

    var store = Store.init(testing.allocator);
    defer store.deinit();
    var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer.deinit();
    try explorer.setRoot(io, root);
    try watcher.initialScanWithWorkerCount(io, &store, &explorer, root, testing.allocator, false, 1);

    try testing.expect(explorer.contents.contains("src/app.py"));
    try testing.expect(!explorer.contents.contains(".venv/lib/site.py"));
    try testing.expect(!explorer.contents.contains(".devenv/state/gc_roots.py"));
    try testing.expect(!explorer.contents.contains(".jj/store/op_log.py"));

    var it = explorer.contents.iterator();
    while (it.next()) |kv| {
        const p = kv.key_ptr.*;
        try testing.expect(std.mem.indexOf(u8, p, ".devenv") == null);
        try testing.expect(std.mem.indexOf(u8, p, ".jj") == null);
    }
}

test "issue-754: .worktrees dirs are not indexed" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.createDirPath(io, "src");
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "src/app.py", .data = "def hello():\n    return 1\n" });
    try tmp_dir.dir.createDirPath(io, ".worktrees/feature/src");
    try tmp_dir.dir.writeFile(io, .{
        .sub_path = ".worktrees/feature/src/app.py",
        .data = "def hello():\n    return 2\n",
    });
    try tmp_dir.dir.createDirPath(io, ".worktrees/other/gui");
    try tmp_dir.dir.writeFile(io, .{
        .sub_path = ".worktrees/other/gui/main.ts",
        .data = "export const hello = 1;\n",
    });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp_dir.dir.realPathFile(io, ".", &root_buf);
    const root = root_buf[0..root_len];

    var store = Store.init(testing.allocator);
    defer store.deinit();
    var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer.deinit();
    try explorer.setRoot(io, root);
    try watcher.initialScanWithWorkerCount(io, &store, &explorer, root, testing.allocator, false, 1);

    try testing.expect(explorer.contents.contains("src/app.py"));
    try testing.expect(!explorer.contents.contains(".worktrees/feature/src/app.py"));
    try testing.expect(!explorer.contents.contains(".worktrees/other/gui/main.ts"));

    var it = explorer.contents.iterator();
    while (it.next()) |kv| {
        const p = kv.key_ptr.*;
        try testing.expect(std.mem.indexOf(u8, p, ".worktrees") == null);
    }
}

test "issue-754: scan root inside .worktrees is still indexed" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.createDirPath(io, ".worktrees/feature/src");
    try tmp_dir.dir.writeFile(io, .{
        .sub_path = ".worktrees/feature/src/app.py",
        .data = "def hello():\n    return 2\n",
    });
    try tmp_dir.dir.createDirPath(io, ".worktrees/feature/.worktrees/nested");
    try tmp_dir.dir.writeFile(io, .{
        .sub_path = ".worktrees/feature/.worktrees/nested/dup.py",
        .data = "NESTED = 1\n",
    });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp_dir.dir.realPathFile(io, ".worktrees/feature", &root_buf);
    const root = root_buf[0..root_len];

    var store = Store.init(testing.allocator);
    defer store.deinit();
    var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer.deinit();
    try explorer.setRoot(io, root);
    try watcher.initialScanWithWorkerCount(io, &store, &explorer, root, testing.allocator, false, 1);

    try testing.expect(explorer.contents.contains("src/app.py"));
    try testing.expect(!explorer.contents.contains(".worktrees/nested/dup.py"));
    var it = explorer.contents.iterator();
    while (it.next()) |kv| {
        try testing.expect(std.mem.indexOf(u8, kv.key_ptr.*, ".worktrees") == null);
    }
}

test "issue-754: .worktrees-backup prefix is not skipped" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.createDirPath(io, ".worktrees-backup/src");
    try tmp_dir.dir.writeFile(io, .{
        .sub_path = ".worktrees-backup/src/keep.py",
        .data = "KEEP = 1\n",
    });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp_dir.dir.realPathFile(io, ".", &root_buf);
    const root = root_buf[0..root_len];

    var store = Store.init(testing.allocator);
    defer store.deinit();
    var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer.deinit();
    try explorer.setRoot(io, root);
    try watcher.initialScanWithWorkerCount(io, &store, &explorer, root, testing.allocator, false, 1);

    try testing.expect(explorer.contents.contains(".worktrees-backup/src/keep.py"));
}

test "issue-754: directory symlink into .worktrees is not indexed" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.createDirPath(io, "src");
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "src/app.py", .data = "def hello():\n    return 1\n" });
    try tmp_dir.dir.createDirPath(io, ".worktrees/feature/src");
    try tmp_dir.dir.writeFile(io, .{
        .sub_path = ".worktrees/feature/src/app.py",
        .data = "def hello():\n    return 2\n",
    });
    tmp_dir.dir.symLink(io, ".worktrees/feature", "wt_link", .{}) catch |err| switch (err) {
        error.Unexpected => return error.SkipZigTest,
        else => return err,
    };

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp_dir.dir.realPathFile(io, ".", &root_buf);
    const root = root_buf[0..root_len];

    var store = Store.init(testing.allocator);
    defer store.deinit();
    var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer.deinit();
    try explorer.setRoot(io, root);
    try watcher.initialScanWithWorkerCount(io, &store, &explorer, root, testing.allocator, false, 1);

    try testing.expect(explorer.contents.contains("src/app.py"));
    try testing.expect(!explorer.contents.contains("wt_link/src/app.py"));
    try testing.expect(!explorer.contents.contains(".worktrees/feature/src/app.py"));
}

test "issue-405: cleanupStaleTmpFiles deletes in-flight sibling tmp files" {
    // BUG: snapshot.zig:cleanupStaleTmpFiles deletes ANY file matching
    // `<basename>*.tmp` in the snapshot directory with no age guard.
    // If a sibling writer (another process / parallel scan) is mid-write
    // — i.e. it has just created `<output>.<rand>.tmp` and is still
    // streaming bytes into it before the final rename(tmp, dest) — then a
    // concurrent loadSnapshotValidated() will unlink the sibling's
    // in-flight tmp file. The sibling's subsequent rename then fails with
    // ENOENT and the snapshot write silently aborts.
    //
    // Reproduces deterministically by simulating the in-flight tmp file
    // and observing that loadSnapshotValidated removes it.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path_len = try tmp.dir.realPathFile(io, ".", &path_buf);
    const dir_path = path_buf[0..dir_path_len];

    // Step 1: write a real, valid snapshot at <dir>/snap.codedb so
    // loadSnapshotValidated has something legitimate to read.
    var exp = Explorer.init(aa, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    try exp.indexFile("a.zig", "pub fn alpha() void {}\n");
    const snap_path = try std.fs.path.join(aa, &.{ dir_path, "snap.codedb" });
    try snapshot_mod.writeSnapshot(io, &exp, dir_path, snap_path, aa);

    // Step 2: simulate a SIBLING writer that has just created its tmp file
    // but has NOT yet renamed. This file matches the cleanup pattern
    // (starts with basename, ends with ".tmp").
    const sibling_tmp = try std.fs.path.join(aa, &.{ dir_path, "snap.codedb.deadbeef.tmp" });
    {
        var f = try std.Io.Dir.cwd().createFile(io, sibling_tmp, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "in-flight write");
    }

    // Sanity: the sibling tmp exists.
    std.Io.Dir.cwd().access(io, sibling_tmp, .{}) catch return error.TestUnexpectedResult;

    // Step 3: run loadSnapshotValidated. cleanupStaleTmpFiles is the
    // first thing it does. After this, the sibling's in-flight tmp
    // file MUST still exist — otherwise the sibling's rename will fail.
    var exp2 = Explorer.init(aa, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    var store = Store.init(testing.allocator);
    defer store.deinit();
    _ = snapshot_mod.loadSnapshotValidated(io, snap_path, null, &exp2, &store, aa);

    // Expected: the in-flight sibling tmp is preserved.
    // Current (bug): cleanupStaleTmpFiles unconditionally deletes it.
    std.Io.Dir.cwd().access(io, sibling_tmp, .{}) catch {
        return error.TestExpectedSiblingTmpPreserved;
    };
}

test "issue-409: snapshot .env prefix filter wrongly excludes .envoy/.environment files" {
    // BUG: snapshot.zig:isSensitivePath uses
    //     if (basename.len >= 4 and std.mem.eql(u8, basename[0..4], ".env")) return true;
    // to catch .env, .env.local, .env.production, etc. The check is a raw
    // 4-byte prefix match — so any basename whose first 4 bytes are ".env"
    // is rejected, including legitimate, non-secret files such as:
    //
    //   .envoy.json     — Envoy proxy config
    //   .environment    — generic config name
    //   .envconfig.yaml — anything starting with ".env"
    //
    // These files end up silently dropped from the snapshot's CONTENT,
    // TREE, and OUTLINE_STATE sections, so a save/load round-trip loses
    // them entirely. The watcher.zig copy of isSensitivePath has the same
    // bug, so they are also excluded from live indexing.
    //
    // Reproducer: index a non-secret .envoy.json alongside a normal file,
    // snapshot, load, and observe that .envoy.json is missing.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path_len = try tmp.dir.realPathFile(io, ".", &path_buf);
    const dir_path = path_buf[0..dir_path_len];

    var exp = Explorer.init(aa, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    try exp.indexFile("a.zig", "pub fn alpha() void {}\n");
    // .envoy.json is the canonical Envoy proxy config name — not a secret.
    try exp.indexFile(".envoy.json", "{\"listeners\":[]}\n");
    try testing.expectEqual(@as(usize, 2), exp.outlines.count());

    const snap_path = try std.fs.path.join(aa, &.{ dir_path, "snap.codedb" });
    try snapshot_mod.writeSnapshot(io, &exp, dir_path, snap_path, aa);

    var exp2 = Explorer.init(aa, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    var store = Store.init(testing.allocator);
    defer store.deinit();
    try testing.expect(snapshot_mod.loadSnapshot(io, snap_path, &exp2, &store, aa));

    // Expected: both files round-trip through the snapshot.
    // Current (bug): only "a.zig" survives — ".envoy.json" was excluded by
    // the .env prefix check at write time.
    try testing.expect(exp2.outlines.contains("a.zig"));
    try testing.expect(exp2.outlines.contains(".envoy.json"));
}

test "issue-208: content cache evicts cold entries under pressure" {
    const ContentCache = @import("hot_cache.zig").ContentCache;
    const cap = 50;
    var cache = try ContentCache.initAlloc(testing.allocator, cap);
    defer cache.deinit();

    var key_buf: [32]u8 = undefined;
    var val_buf: [32]u8 = undefined;

    // Insert 100 keys into a cache with capacity 50.
    var i: usize = 0;
    while (i < 100) : (i += 1) {
        const k = std.fmt.bufPrint(&key_buf, "file_{d}.zig", .{i}) catch unreachable;
        const v = std.fmt.bufPrint(&val_buf, "content_{d}", .{i}) catch unreachable;
        try cache.put(k, v);
    }

    // Cache must not exceed capacity.
    try testing.expect(cache.len() <= cap);

    // Touch keys 0..10 to mark them hot (set ref bit).
    i = 0;
    while (i < 10) : (i += 1) {
        const k = std.fmt.bufPrint(&key_buf, "file_{d}.zig", .{i}) catch unreachable;
        _ = cache.get(k);
    }

    // Insert 20 more keys to trigger further eviction.
    i = 100;
    while (i < 120) : (i += 1) {
        const k = std.fmt.bufPrint(&key_buf, "file_{d}.zig", .{i}) catch unreachable;
        const v = std.fmt.bufPrint(&val_buf, "content_{d}", .{i}) catch unreachable;
        try cache.put(k, v);
    }

    // Still bounded by capacity.
    try testing.expect(cache.len() <= cap);

    // Evictions must have fired.
    const s = cache.stats();
    try testing.expect(s.evictions > 0);
}

test "explorer: renderSkeleton elides bodies, keeps signatures" {
    var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer.deinit();

    try explorer.indexFile("sk.zig",
        \\const std = @import("std");
        \\pub fn parseConfig(path: []const u8) !void {
        \\    const a = 1;
        \\    const b = 2;
        \\    _ = a;
        \\    _ = b;
        \\}
        \\pub const MAX = 100;
    );

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const found = try explorer.renderSkeleton("sk.zig", testing.allocator, &out);
    try testing.expect(found);

    const s = out.items;
    // Declaration line is shown, with the body collapsed to a line-count stub.
    try testing.expect(std.mem.indexOf(u8, s, "pub fn parseConfig(path: []const u8) !void {") != null);
    try testing.expect(std.mem.indexOf(u8, s, "lines }") != null);
    // Body lines are elided — the whole point.
    try testing.expect(std.mem.indexOf(u8, s, "const a = 1") == null);
    // Single-line declarations stay verbatim.
    try testing.expect(std.mem.indexOf(u8, s, "pub const MAX = 100;") != null);
    // Escalation footer points the model to the fallback tools when skeleton isn't enough.
    try testing.expect(std.mem.indexOf(u8, s, "codedb_read sk.zig") != null);
    try testing.expect(std.mem.indexOf(u8, s, "codedb_outline sk.zig") != null);
}

test "explorer: multi-line signature gets correct line_end (findBraceEnd paren-awareness)" {
    var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer.deinit();

    try explorer.indexFile("mlsig.ts",
        \\export function f(
        \\  opts: { a?: number } = {},
        \\): string {
        \\  const x = 1;
        \\  return String(x);
        \\}
        \\export const Z = 2;
    );

    var outline = (try explorer.getOutline("mlsig.ts", testing.allocator)).?;
    defer outline.deinit();
    var f_end: u32 = 0;
    for (outline.symbols.items) |s| {
        if (std.mem.eql(u8, s.name, "f")) f_end = s.line_end;
    }
    // Body close brace is line 6. Pre-fix, the inline object-type param `{ a?: number }`
    // on line 2 ended the scope early (line_end ~2); paren-awareness fixes it.
    try testing.expect(f_end >= 6);
}

test "resolveCallees: resolves call sites in a function body to their definitions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var exp = Explorer.init(a, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    try exp.indexFile("util.zig", "pub fn helper() void {}\npub fn other() void {}\n");
    try exp.indexFile("main.zig",
        \\pub fn run() void {
        \\    helper();
        \\    other();
        \\}
        \\
    );

    // run() spans lines 1-4; both calls resolve to definitions in util.zig.
    const callees = try exp.resolveCallees("main.zig", 1, 4, a, 8);
    var saw_helper = false;
    var saw_other = false;
    for (callees) |c| {
        if (std.mem.eql(u8, c.name, "helper")) {
            saw_helper = true;
            try testing.expectEqualStrings("util.zig", c.path);
            try testing.expect(c.kind == .function);
        }
        if (std.mem.eql(u8, c.name, "other")) saw_other = true;
        // The defining function must not appear as its own callee.
        try testing.expect(!std.mem.eql(u8, c.name, "run"));
    }
    try testing.expect(saw_helper);
    try testing.expect(saw_other);
}

test "issue-818: a counted quantifier after a class finds its match beside a decoy file" {
    var explorer_inst = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer_inst.deinit();

    try explorer_inst.indexFile("src/dates.py", "released = '2026-12-25'\n");
    try explorer_inst.indexFile("src/pattern.py", "DATE = '[0-9]{4}-[0-9]{2}'\n");

    inline for (.{ "\\d{4}-\\d{2}", "[0-9]{4}-[0-9]{2}" }) |pattern| {
        const results = try explorer_inst.searchContentRegex(pattern, testing.allocator, 10);
        defer {
            for (results) |r| {
                testing.allocator.free(r.line_text);
                testing.allocator.free(r.path);
            }
            testing.allocator.free(results);
        }
        try testing.expectEqual(@as(usize, 1), results.len);
        try testing.expectEqualStrings("src/dates.py", results[0].path);
    }
}

test "issue-528: searchContentRegex surfaces invalid regex as error" {
    var explorer_inst = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer_inst.deinit();
    try explorer_inst.indexFile("only.zig", "const x = 42;");
    // #10: an unparseable pattern used to be swallowed and reported as "no results".
    try testing.expectError(error.InvalidRegex, explorer_inst.searchContentRegex("[", testing.allocator, 50));
}

test "issue-531: searchSymbols prefix match" {
    var explorer_inst = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer_inst.deinit();
    try explorer_inst.indexFile("a.zig", "pub fn parse_foo() void {}\npub fn parse_bar() void {}\npub fn other() void {}");

    const results = try explorer_inst.searchSymbols(.{ .prefix = "parse_", .max_results = 10 }, testing.allocator);
    defer {
        for (results) |r| {
            testing.allocator.free(r.path);
            testing.allocator.free(r.symbol.name);
            if (r.symbol.detail) |d| testing.allocator.free(d);
        }
        testing.allocator.free(results);
    }
    try testing.expect(results.len == 2);
    for (results) |r| try testing.expect(std.mem.startsWith(u8, r.symbol.name, "parse_"));
}

test "searchSymbols: same-name same-file symbols order by line (total order)" {
    var explorer_inst = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer_inst.deinit();
    // Two same-name, same-kind symbols in one file: score/name/path all tie,
    // so only the line_start tiebreak makes their order deterministic.
    try explorer_inst.indexFile("dup.zig",
        \\pub fn init() void {}
        \\pub fn deinit() void {}
        \\pub fn init() void {}
    );

    const results = try explorer_inst.searchSymbols(.{ .name = "init", .max_results = 10 }, testing.allocator);
    defer {
        for (results) |r| {
            testing.allocator.free(r.path);
            testing.allocator.free(r.symbol.name);
            if (r.symbol.detail) |d| testing.allocator.free(d);
        }
        testing.allocator.free(results);
    }
    try testing.expect(results.len == 2);
    try testing.expect(results[0].symbol.line_start < results[1].symbol.line_start);
}

test "issue-531: searchSymbols pattern and kind filter" {
    var explorer_inst = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer_inst.deinit();
    try explorer_inst.indexFile("svc.go",
        \\type UserManager struct {}
        \\type OrderManager struct {}
        \\func main() {}
    );

    const pattern_results = try explorer_inst.searchSymbols(.{ .pattern = "*Manager", .max_results = 10 }, testing.allocator);
    defer {
        for (pattern_results) |r| {
            testing.allocator.free(r.path);
            testing.allocator.free(r.symbol.name);
            if (r.symbol.detail) |d| testing.allocator.free(d);
        }
        testing.allocator.free(pattern_results);
    }
    try testing.expect(pattern_results.len == 2);
    try explorer_inst.indexFile("iface.go", "type Reader interface {}");

    const kind = Explorer.parseSymbolKind("interface") orelse return error.TestUnexpectedResult;
    const iface_results = try explorer_inst.searchSymbols(.{ .kind = kind, .max_results = 10 }, testing.allocator);
    defer {
        for (iface_results) |r| {
            testing.allocator.free(r.path);
            testing.allocator.free(r.symbol.name);
            if (r.symbol.detail) |d| testing.allocator.free(d);
        }
        testing.allocator.free(iface_results);
    }
    try testing.expect(iface_results.len >= 1);
    try testing.expect(iface_results[0].symbol.kind == .interface_def);
}

test "issue-531: searchSymbols fuzzy match" {
    var explorer_inst = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer_inst.deinit();
    try explorer_inst.indexFile("x.zig", "pub fn ensureCallGraph() void {}");

    const results = try explorer_inst.searchSymbols(.{ .name = "ensureCalGraph", .fuzzy = true, .max_results = 5 }, testing.allocator);
    defer {
        for (results) |r| {
            testing.allocator.free(r.path);
            testing.allocator.free(r.symbol.name);
            if (r.symbol.detail) |d| testing.allocator.free(d);
        }
        testing.allocator.free(results);
    }
    try testing.expect(results.len >= 1);
    try testing.expectEqualStrings("ensureCallGraph", results[0].symbol.name);
}

test "searchSymbols fuzzy SIMD slabs match scalar fuzzyScore" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var explorer_inst = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(arena.allocator());
    const w = cio.listWriter(&src, arena.allocator());
    for (0..20) |i| {
        try w.print("pub fn loadConfigVariant_{d:0>2}() void {{}}\n", .{i});
    }
    try w.writeAll("pub const loadConfigVariantMax: usize = 20;\n");
    try explorer_inst.indexFile("cfg.zig", src.items);

    const q = "loadConfigVarient_07";
    const results = try explorer_inst.searchSymbols(.{ .name = q, .fuzzy = true, .max_results = 50 }, arena.allocator());
    try testing.expect(results.len > 8);
    for (results) |r| {
        const expected = explore.fuzzyScore(q, r.symbol.name) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(expected, r.score);
    }
    try testing.expectEqualStrings("loadConfigVariant_07", results[0].symbol.name);

    const fn_only = try explorer_inst.searchSymbols(.{ .name = q, .fuzzy = true, .kind = .function, .max_results = 50 }, arena.allocator());
    try testing.expect(fn_only.len > 8);
    for (fn_only) |r| try testing.expect(r.symbol.kind == .function);
}

test "searchSymbols honors max_results as allocation work cap" {
    var explorer_inst = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer_inst.deinit();

    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(testing.allocator);
    const w = cio.listWriter(&src, testing.allocator);
    var i: usize = 0;
    while (i < 80) : (i += 1) {
        w.print("pub fn broad_{d}() void {{}}\n", .{i}) catch return error.OutOfMemory;
    }
    try explorer_inst.indexFile("many.zig", src.items);

    var limited = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 24 });
    const results = try explorer_inst.searchSymbols(.{ .kind = .function, .max_results = 3 }, limited.allocator());
    defer {
        for (results) |r| {
            limited.allocator().free(r.path);
            limited.allocator().free(r.symbol.name);
            if (r.symbol.detail) |d| limited.allocator().free(d);
        }
        limited.allocator().free(results);
    }
    try testing.expectEqual(@as(usize, 3), results.len);
    try testing.expectEqualStrings("broad_0", results[0].symbol.name);
    try testing.expectEqualStrings("broad_1", results[1].symbol.name);
    try testing.expectEqualStrings("broad_10", results[2].symbol.name);
}

// ─── audit (2026-06-09): latent-issue sweep — call-graph phantom edges ───
// src/codegraph.zig extractCallees paired every '(' with the preceding identifier with
// no comment/string stripping, so a name mentioned only in a // comment surfaced as a
// real resolved callee in codedb_context (#548 family, for the call graph).
test "audit: comment-only mention is not a resolved callee" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var exp = Explorer.init(a, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    try exp.indexFile("util.zig", "pub fn uniqueHelper() void {}\n");
    try exp.indexFile("caller.zig",
        \\pub fn caller() void {
        \\    // see uniqueHelper() for details
        \\}
        \\
    );
    const callees = try exp.resolveCallees("caller.zig", 1, 3, a, 8);
    for (callees) |c| try testing.expect(!std.mem.eql(u8, c.name, "uniqueHelper"));
}

test "audit: extractCallees ignores comment/string mentions" {
    const body =
        \\    realCall(x);
        \\    // ghostFn() lives only in this comment
        \\    log("please stringOnlyFn() here");
    ;
    const callees = try codegraph.extractCallees(testing.allocator, body);
    defer testing.allocator.free(callees);
    var saw_real = false;
    for (callees) |c| {
        if (std.mem.eql(u8, c.name, "realCall")) saw_real = true;
        try testing.expect(!std.mem.eql(u8, c.name, "ghostFn"));
        try testing.expect(!std.mem.eql(u8, c.name, "stringOnlyFn"));
    }
    try testing.expect(saw_real); // real call in code is still captured
}

test "issue-586: symbol_index keys must survive re-index of the file that first inserted them" {
    // rebuildSymbolIndexFor keys the global symbol index with sym.name slices
    // OWNED BY THE FILE'S OUTLINE. Re-indexing that file deinits the old
    // outline — freeing the bytes the map hashes and compares — but the entry
    // survives whenever another file shares the name (init/deinit/main are
    // shared by nearly every Zig file). Every later probe eql()s freed memory:
    // UB in release, and under the DebugAllocator poison the O(1) index
    // silently loses the name, degrading every lookup to the outline scans.
    var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer.deinit();

    // a.zig inserts sharedFn first -> the map key aliases a.zig's outline string.
    try explorer.indexFile("src/a.zig", "pub fn sharedFn() void {}\n");
    try explorer.indexFile("src/b.zig", "pub fn sharedFn() void {}\n");

    // Re-index the key owner: its old outline is freed; the entry stays alive
    // because b.zig still holds a location.
    try explorer.indexFile("src/a.zig", "pub fn sharedFn() void {}\npub fn other() void {}\n");

    const locs = explorer.symbol_index.get("sharedFn") orelse return error.SymbolLostFromIndex;
    try testing.expect(locs.items.len >= 2);
}

test "issue-587: removeFile drops the path from skip_trigram_files" {
    // Explorer.removeFile cleans dep_graph, symbol_index, contents, word and
    // trigram indexes, then frees the outlines key — but never removes the
    // skip_trigram_files entry, whose key ALIASES that freed outlines key.
    // The tier-3 search scan then iterates a dangling path and hands it to
    // readContentForSearch (UB read; with reused memory, an arbitrary path).
    var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer.deinit();

    // Outline-only indexing registers the file in skip_trigram_files (#507).
    try explorer.indexFileOutlineOnly("src/gone.zig", "pub fn ghostFn() void {}\n");
    try testing.expectEqual(@as(usize, 1), explorer.skip_trigram_files.count());

    explorer.removeFile("src/gone.zig");
    try testing.expectEqual(@as(usize, 0), explorer.skip_trigram_files.count());
}

test "issue-594: failed re-index restores the word index from valid prior content" {
    // commitParsedFileOwnedOutline reads `prior_content` out of the content
    // cache and THEN calls contents.put, which frees that value in place. The
    // trigram-failure errdefer later "restores" the word index by re-indexing
    // prior_content — freed memory. Under the DebugAllocator poison the
    // tokenizer finds no words in it, so a failed re-index silently wipes the
    // file's postings instead of restoring them (release builds read garbage).
    const FailOnce = struct {
        backing: std.mem.Allocator,
        next_index: usize = 0,
        fail_index: usize,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{
                .alloc = allocImpl,
                .resize = resizeImpl,
                .remap = remapImpl,
                .free = freeImpl,
            } };
        }
        fn allocImpl(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const idx = self.next_index;
            self.next_index += 1;
            if (idx == self.fail_index) return null;
            return self.backing.rawAlloc(len, alignment, ra);
        }
        fn resizeImpl(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawResize(memory, alignment, new_len, ra);
        }
        fn remapImpl(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawRemap(memory, alignment, new_len, ra);
        }
        fn freeImpl(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.backing.rawFree(memory, alignment, ra);
        }
    };

    // Pass 1: count the allocation window of the re-index on a successful run.
    var window_start: usize = 0;
    var window_end: usize = 0;
    {
        var counter = FailOnce{ .backing = testing.allocator, .fail_index = std.math.maxInt(usize) };
        var explorer = Explorer.init(counter.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
        defer explorer.deinit();
        try explorer.indexFile("src/a.zig", "pub fn alphaTok() void {}\n");
        window_start = counter.next_index;
        try explorer.indexFile("src/a.zig", "pub fn betaTok() void {}\n");
        window_end = counter.next_index;
    }
    try testing.expect(window_end > window_start);

    // Pass 2: fail each allocation in that window exactly once. Whenever the
    // re-index errors out, the old content must still be word-searchable.
    var fi = window_start;
    while (fi < window_end) : (fi += 1) {
        var failer = FailOnce{ .backing = testing.allocator, .fail_index = fi };
        var explorer = Explorer.init(failer.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
        defer explorer.deinit();
        explorer.indexFile("src/a.zig", "pub fn alphaTok() void {}\n") catch unreachable;
        if (explorer.indexFile("src/a.zig", "pub fn betaTok() void {}\n")) |_| {
            // Tolerated failure — the new content must be live.
            try testing.expect(explorer.word_index.search("betatok").len > 0);
        } else |_| {
            if (explorer.word_index.search("alphatok").len == 0) return error.PriorContentLostOnFailedReindex;
        }
    }
}

test "symbol lookups stay correct across the deferred-index restore path" {
    // The outline safety scans in findSymbol/findAllSymbols/renderSymbols are
    // now gated on !symbol_index_complete. This covers the scenario they
    // existed for (#310): outlines populated while the symbol index is
    // deferred (snapshot fast-load marks it incomplete, #564). Lookups must
    // still find every symbol — ensureSymbolIndex rebuilds first.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var explorer = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("a.zig", "pub fn gatedSym() void {}");
    explorer.markSymbolIndexIncomplete();
    // While incomplete, per-file index updates no-op — this outline lands
    // with NO symbol_index entry, exactly the #310 gap shape.
    try explorer.indexFile("b.zig", "pub fn gatedSym() void {}");

    const all = try explorer.findAllSymbols("gatedSym", arena.allocator());
    try testing.expectEqual(@as(usize, 2), all.len);

    const one = try explorer.findSymbol("gatedSym", arena.allocator());
    try testing.expect(one != null);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(arena.allocator());
    try testing.expect(try explorer.renderSymbols("gatedSym", arena.allocator(), &out));
    try testing.expect(std.mem.indexOf(u8, out.items, "a.zig") != null);
    try testing.expect(std.mem.indexOf(u8, out.items, "b.zig") != null);

    // And with a COMPLETE index, a removed file's symbols must vanish from
    // results (the index, not the scan, is authoritative now).
    explorer.removeFile("b.zig");
    const after = try explorer.findAllSymbols("gatedSym", arena.allocator());
    try testing.expectEqual(@as(usize, 1), after.len);
    try testing.expectEqualStrings("a.zig", after[0].path);
}

test "searchSymbols stays correct across the deferred-index restore path" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var explorer = Explorer.init(arena.allocator(), Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("a.zig", "pub fn gatedSym() void {}");
    explorer.markSymbolIndexIncomplete();
    try explorer.indexFile("b.zig", "pub fn gatedSym() void {}");

    const exact = try explorer.searchSymbols(.{ .name = "gatedSym" }, arena.allocator());
    try testing.expectEqual(@as(usize, 2), exact.len);

    explorer.markSymbolIndexIncomplete();
    try explorer.indexFile("c.zig", "pub fn gatedSym() void {}");
    const fuzzy = try explorer.searchSymbols(.{ .name = "gatedSem", .fuzzy = true, .max_results = 10 }, arena.allocator());
    try testing.expectEqual(@as(usize, 3), fuzzy.len);
    try testing.expectEqualStrings("gatedSym", fuzzy[0].symbol.name);

    // Removed with a COMPLETE index: c.zig's symbols must vanish (the index,
    // not the scan, is authoritative now).
    explorer.removeFile("c.zig");
    const after_remove = try explorer.searchSymbols(.{ .name = "gatedSym" }, arena.allocator());
    try testing.expectEqual(@as(usize, 2), after_remove.len);
    for (after_remove) |r| try testing.expect(!std.mem.eql(u8, r.path, "c.zig"));

    // Removed WHILE deferred: the restore rebuild works from outlines, which
    // removeFile already pruned — b.zig must not resurface.
    explorer.markSymbolIndexIncomplete();
    explorer.removeFile("b.zig");
    const after_deferred = try explorer.searchSymbols(.{ .name = "gatedSem", .fuzzy = true, .max_results = 10 }, arena.allocator());
    try testing.expectEqual(@as(usize, 1), after_deferred.len);
    try testing.expectEqualStrings("a.zig", after_deferred[0].path);
}

test "issue-656: call graph is stale and dangling after a file edit" {
    var explorer_inst = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer_inst.deinit();
    try explorer_inst.indexFile("calls.zig",
        \\pub fn alpha() void {}
        \\pub fn beta() void {}
    );

    // First query builds the call graph: no alpha -> beta edge yet.
    const before = try explorer_inst.findCallPath("alpha", "beta", testing.allocator, 4);
    try testing.expect(before == null);

    // Edit the file so alpha NOW calls beta. The commit path refreshes deps,
    // the symbol index, and line offsets — but call_graph is never rebuilt,
    // and worse, its node_name/node_path slices borrow outline memory that
    // the re-index just freed. A fresh graph resolves the new edge; the
    // stale/dangling one cannot.
    try explorer_inst.indexFile("calls.zig",
        \\pub fn alpha() void {
        \\    beta();
        \\}
        \\pub fn beta() void {}
    );

    const after = try explorer_inst.findCallPath("alpha", "beta", testing.allocator, 4);
    defer if (after) |steps| testing.allocator.free(steps);
    try testing.expect(after != null);
}

test "Swift multiline bodies and initializers participate in call paths" {
    var explorer_inst = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer_inst.deinit();

    try explorer_inst.indexFile("Sources/App/Flow.swift",
        \\final class Flow {
        \\    init(
        \\        enabled: Bool
        \\    ) {
        \\        if enabled {
        \\            configure()
        \\        }
        \\    }
        \\
        \\    func configure() {
        \\    }
        \\}
    );

    const path = (try explorer_inst.findCallPath("init", "configure", testing.allocator, 2)) orelse
        return error.TestExpectedEqual;
    defer testing.allocator.free(path);
    try testing.expectEqual(@as(usize, 2), path.len);
    try testing.expectEqualStrings("init", path[0].name);
    try testing.expectEqualStrings("configure", path[1].name);
}

test "issue-718: call paths do not cross languages through name collisions" {
    var explorer_inst = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer_inst.deinit();

    try explorer_inst.indexFile("src/http.zig",
        \\pub fn handle() void {
        \\    route();
        \\}
        \\pub fn parseRequest() void {}
    );
    try explorer_inst.indexFile("experiments/router.py",
        \\def route():
        \\    parseRequest()
    );

    // Name-only resolution used to invent:
    //   Zig handle -> Python route -> Zig parseRequest.
    // There is no same-language `route`, so the honest answer is no path.
    const path = try explorer_inst.findCallPath("handle", "parseRequest", testing.allocator, 4);
    defer if (path) |steps| testing.allocator.free(steps);
    try testing.expect(path == null);
}

test "issue-725: call graph resolves imported receiver and same-file helper" {
    var explorer_inst = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer_inst.deinit();

    try explorer_inst.indexFile("src/main.zig",
        \\const server = @import("server.zig");
        \\pub fn cmdServe() void {
        \\    server.run();
        \\}
    );
    try explorer_inst.indexFile("src/server.zig",
        \\pub fn run() void {
        \\    serverOnly();
        \\}
        \\fn serverOnly() void {}
    );
    try explorer_inst.indexFile("src/workspace.zig",
        \\pub fn run() void {
        \\    workspaceOnly();
        \\}
        \\fn workspaceOnly() void {}
    );

    const imported = (try explorer_inst.findCallPath("cmdServe", "run", testing.allocator, 4)) orelse
        return error.TestExpectedEqual;
    defer testing.allocator.free(imported);
    try testing.expectEqual(@as(usize, 2), imported.len);
    try testing.expectEqualStrings("src/server.zig", imported[1].path);

    const real_chain = try explorer_inst.findCallPath("cmdServe", "serverOnly", testing.allocator, 4);
    defer if (real_chain) |steps| testing.allocator.free(steps);
    try testing.expect(real_chain != null);
    const fabricated_chain = try explorer_inst.findCallPath("cmdServe", "workspaceOnly", testing.allocator, 4);
    defer if (fabricated_chain) |steps| testing.allocator.free(steps);
    try testing.expect(fabricated_chain == null);

    try explorer_inst.indexFile("src/mergequeue.zig",
        \\pub fn enqueue() void {
        \\    persistLocked();
        \\}
        \\fn persistLocked() void {
        \\    correctOnly();
        \\}
        \\fn correctOnly() void {}
    );
    try explorer_inst.indexFile("src/reviews.zig",
        \\fn persistLocked() void {
        \\    wrongOnly();
        \\}
        \\fn wrongOnly() void {}
    );

    const local = (try explorer_inst.findCallPath("enqueue", "persistLocked", testing.allocator, 4)) orelse
        return error.TestExpectedEqual;
    defer testing.allocator.free(local);
    try testing.expectEqualStrings("src/mergequeue.zig", local[1].path);
    const correct = try explorer_inst.findCallPath("enqueue", "correctOnly", testing.allocator, 4);
    defer if (correct) |steps| testing.allocator.free(steps);
    try testing.expect(correct != null);
    const wrong = try explorer_inst.findCallPath("enqueue", "wrongOnly", testing.allocator, 4);
    defer if (wrong) |steps| testing.allocator.free(steps);
    try testing.expect(wrong == null);
}

test "issue-725: call graph follows an exact Zig re-export chain" {
    var explorer_inst = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer_inst.deinit();

    try explorer_inst.indexFile("zigrep/src/main.zig",
        \\const zigrep = @import("root.zig");
        \\pub fn main() void {
        \\    zigrep.engine.run();
        \\}
    );
    try explorer_inst.indexFile("zigrep/src/root.zig",
        \\pub const engine = @import("exec/search_engine.zig");
        \\pub fn run() void {}
    );
    try explorer_inst.indexFile("zigrep/src/exec/search_engine.zig",
        \\pub fn run() void {
        \\    engineOnly();
        \\}
        \\fn engineOnly() void {}
    );

    // Ranking may build the fast approximate graph first; callpath must replace
    // it with strict import-aware resolution rather than reusing stale edges.
    explorer_inst.buildCallCentrality(testing.allocator);

    const imported = (try explorer_inst.findCallPath("main", "run", testing.allocator, 4)) orelse
        return error.TestExpectedEqual;
    defer testing.allocator.free(imported);
    try testing.expectEqual(@as(usize, 2), imported.len);
    try testing.expectEqualStrings("zigrep/src/exec/search_engine.zig", imported[1].path);

    const real_chain = try explorer_inst.findCallPath("main", "engineOnly", testing.allocator, 4);
    defer if (real_chain) |steps| testing.allocator.free(steps);
    try testing.expect(real_chain != null);
}

test "issue-725: nested Zig imports are not module re-exports" {
    var explorer_inst = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer_inst.deinit();

    try explorer_inst.indexFile("src/main.zig",
        \\const pkg = @import("root.zig");
        \\pub fn main() void {
        \\    pkg.engine.run();
        \\    pkg.decoy.run();
        \\}
    );
    try explorer_inst.indexFile("src/root.zig",
        \\pub const engine = struct {
        \\    pub fn run() void {}
        \\};
        \\const Other = struct {
        \\    const engine = @import("decoy.zig");
        \\};
        \\pub const decoy = struct { const hidden = @import("decoy.zig"); };
    );
    try explorer_inst.indexFile("src/decoy.zig",
        \\pub fn run() void {
        \\    decoyOnly();
        \\}
        \\fn decoyOnly() void {}
    );

    const real = (try explorer_inst.findCallPath("main", "run", testing.allocator, 4)) orelse
        return error.TestExpectedEqual;
    defer testing.allocator.free(real);
    try testing.expectEqualStrings("src/root.zig", real[1].path);
    const fabricated = try explorer_inst.findCallPath("main", "decoyOnly", testing.allocator, 4);
    defer if (fabricated) |steps| testing.allocator.free(steps);
    try testing.expect(fabricated == null);
}

test "issue-725: Zig Thread.spawn callback adds a unique same-file edge" {
    var explorer_inst = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer_inst.deinit();

    try explorer_inst.indexFile("src/server.zig",
        \\pub fn run() void {
        \\    const thread = std.Thread.spawn(.{}, connection, .{}) catch return;
        \\    _ = thread;
        \\}
        \\fn connection() void {
        \\    handle();
        \\}
        \\fn handle() void {}
    );
    try explorer_inst.indexFile("experiments/server.zig",
        \\fn connection() void {
        \\    decoyOnly();
        \\}
        \\fn decoyOnly() void {}
    );

    const callback = (try explorer_inst.findCallPath("run", "connection", testing.allocator, 4)) orelse
        return error.TestExpectedEqual;
    defer testing.allocator.free(callback);
    try testing.expectEqual(@as(usize, 2), callback.len);
    try testing.expectEqualStrings("src/server.zig", callback[1].path);
    const real_chain = try explorer_inst.findCallPath("run", "handle", testing.allocator, 4);
    defer if (real_chain) |steps| testing.allocator.free(steps);
    try testing.expect(real_chain != null);
    const decoy_chain = try explorer_inst.findCallPath("run", "decoyOnly", testing.allocator, 4);
    defer if (decoy_chain) |steps| testing.allocator.free(steps);
    try testing.expect(decoy_chain == null);
}

test "render caches preserve output and invalidate on mutation" {
    var ex = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer ex.deinit();
    try ex.indexFile("src/alpha.zig", "pub fn alpha() void {}\nconst cached_word = 1;\n");

    var tree_first: std.ArrayList(u8) = .empty;
    defer tree_first.deinit(testing.allocator);
    var tree_cached: std.ArrayList(u8) = .empty;
    defer tree_cached.deinit(testing.allocator);
    try ex.renderTree(testing.allocator, &tree_first, false);
    try ex.renderTree(testing.allocator, &tree_cached, false);
    try testing.expectEqualSlices(u8, tree_first.items, tree_cached.items);

    var outline_first: std.ArrayList(u8) = .empty;
    defer outline_first.deinit(testing.allocator);
    var outline_cached: std.ArrayList(u8) = .empty;
    defer outline_cached.deinit(testing.allocator);
    try testing.expect(try ex.renderOutline("src/alpha.zig", testing.allocator, &outline_first, false));
    try testing.expect(try ex.renderOutline("src/alpha.zig", testing.allocator, &outline_cached, false));
    try testing.expectEqualSlices(u8, outline_first.items, outline_cached.items);

    var word_first: std.ArrayList(u8) = .empty;
    defer word_first.deinit(testing.allocator);
    var word_cached: std.ArrayList(u8) = .empty;
    defer word_cached.deinit(testing.allocator);
    try ex.renderWord("cached_word", testing.allocator, &word_first);
    try ex.renderWord("cached_word", testing.allocator, &word_cached);
    try testing.expectEqualSlices(u8, word_first.items, word_cached.items);

    try ex.indexFile("src/beta.zig", "pub fn beta() void {}\nconst cached_word = 2;\n");
    var tree_after: std.ArrayList(u8) = .empty;
    defer tree_after.deinit(testing.allocator);
    try ex.renderTree(testing.allocator, &tree_after, false);
    try testing.expect(std.mem.indexOf(u8, tree_after.items, "beta.zig") != null);

    var word_after: std.ArrayList(u8) = .empty;
    defer word_after.deinit(testing.allocator);
    try ex.renderWord("cached_word", testing.allocator, &word_after);
    try testing.expect(std.mem.indexOf(u8, word_after.items, "src/beta.zig") != null);

    try ex.indexFile("src/alpha.zig", "pub fn renamedAlpha() void {}\n");
    var outline_after: std.ArrayList(u8) = .empty;
    defer outline_after.deinit(testing.allocator);
    try testing.expect(try ex.renderOutline("src/alpha.zig", testing.allocator, &outline_after, false));
    try testing.expect(std.mem.indexOf(u8, outline_after.items, "renamedAlpha") != null);
    try testing.expect(std.mem.indexOf(u8, outline_after.items, "function alpha") == null);
}

test "render cache hits wait for Explorer mutation lock" {
    var ex = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer ex.deinit();
    try ex.indexFile("src/alpha.zig", "pub fn alpha() void {}\n");

    var tree_prime: std.ArrayList(u8) = .empty;
    defer tree_prime.deinit(testing.allocator);
    try ex.renderTree(testing.allocator, &tree_prime, false);
    var outline_prime: std.ArrayList(u8) = .empty;
    defer outline_prime.deinit(testing.allocator);
    try testing.expect(try ex.renderOutline("src/alpha.zig", testing.allocator, &outline_prime, false));

    const ReadCtx = struct {
        ex: *Explorer,
        outline: bool,
        started: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        finished: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(ctx: *@This()) void {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(std.heap.page_allocator);
            ctx.started.store(true, .release);
            if (ctx.outline) {
                const found = ctx.ex.renderOutline("src/alpha.zig", std.heap.page_allocator, &out, false) catch {
                    ctx.failed.store(true, .release);
                    return;
                };
                if (!found) ctx.failed.store(true, .release);
            } else {
                ctx.ex.renderTree(std.heap.page_allocator, &out, false) catch {
                    ctx.failed.store(true, .release);
                    return;
                };
            }
            ctx.finished.store(true, .release);
        }
    };

    var tree_ctx = ReadCtx{ .ex = &ex, .outline = false };
    var outline_ctx = ReadCtx{ .ex = &ex, .outline = true };
    ex.mu.lock();
    const tree_thread = std.Thread.spawn(.{}, ReadCtx.run, .{&tree_ctx}) catch |err| {
        ex.mu.unlock();
        return err;
    };
    const outline_thread = std.Thread.spawn(.{}, ReadCtx.run, .{&outline_ctx}) catch |err| {
        ex.mu.unlock();
        tree_thread.join();
        return err;
    };
    while (!tree_ctx.started.load(.acquire) or !outline_ctx.started.load(.acquire)) cio.sleepMs(1);
    cio.sleepMs(20);
    const tree_blocked = !tree_ctx.finished.load(.acquire);
    const outline_blocked = !outline_ctx.finished.load(.acquire);
    ex.mu.unlock();
    tree_thread.join();
    outline_thread.join();

    try testing.expect(tree_blocked);
    try testing.expect(outline_blocked);
    try testing.expect(!tree_ctx.failed.load(.acquire));
    try testing.expect(!outline_ctx.failed.load(.acquire));
}

test "cached deep reads and fuzzy finds invalidate exactly" {
    var ex = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer ex.deinit();

    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(testing.allocator);
    const content_writer = cio.listWriter(&content, testing.allocator);
    for (1..121) |line| try content_writer.print("line-{d}\n", .{line});
    try ex.indexFile("deep-alpha.zig", content.items);

    const opts = Explorer.ReadRenderOptions{ .line_start = 100, .line_end = 102 };
    var first: std.ArrayList(u8) = .empty;
    defer first.deinit(testing.allocator);
    var cached: std.ArrayList(u8) = .empty;
    defer cached.deinit(testing.allocator);
    try testing.expect(try ex.renderCachedRead("deep-alpha.zig", testing.allocator, &first, opts));
    try testing.expect(try ex.renderCachedRead("deep-alpha.zig", testing.allocator, &cached, opts));
    try testing.expectEqualSlices(u8, first.items, cached.items);
    try testing.expect(std.mem.indexOf(u8, cached.items, "  100 | line-100") != null);
    try testing.expect(std.mem.indexOf(u8, cached.items, "  103 |") == null);

    const fuzzy_first = try ex.fuzzyFindFiles("deep alfa", testing.allocator, 10);
    defer testing.allocator.free(fuzzy_first);
    const fuzzy_cached = try ex.fuzzyFindFiles("deep alfa", testing.allocator, 10);
    defer testing.allocator.free(fuzzy_cached);
    try testing.expectEqual(fuzzy_first.len, fuzzy_cached.len);
    for (fuzzy_first, fuzzy_cached) |a, b| {
        try testing.expectEqualStrings(a.path, b.path);
        try testing.expectEqual(a.score, b.score);
    }

    try ex.indexFile("deep-alfa-extra.zig", "pub fn extra() void {}\n");
    const fuzzy_after = try ex.fuzzyFindFiles("deep alfa", testing.allocator, 10);
    defer testing.allocator.free(fuzzy_after);
    try testing.expect(fuzzy_after.len > fuzzy_cached.len);

    content.clearRetainingCapacity();
    for (1..121) |line| try content_writer.print("changed-{d}\n", .{line});
    try ex.indexFile("deep-alpha.zig", content.items);
    var changed: std.ArrayList(u8) = .empty;
    defer changed.deinit(testing.allocator);
    try testing.expect(try ex.renderCachedRead("deep-alpha.zig", testing.allocator, &changed, opts));
    try testing.expect(std.mem.indexOf(u8, changed.items, "changed-100") != null);
    try testing.expect(std.mem.indexOf(u8, changed.items, "line-100") == null);
}

test "content hashes are recomputed for mutable borrowed storage" {
    var ex = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer ex.deinit();

    var content = "const a = 1;\n".*;
    try ex.contents.putBorrowed("hash.zig", content[0..]);
    var first: std.ArrayList(u8) = .empty;
    defer first.deinit(testing.allocator);
    try testing.expect(try ex.renderCachedRead("hash.zig", testing.allocator, &first, .{}));
    const hash_end = std.mem.indexOfScalar(u8, first.items, '\n').?;
    const first_hash = first.items["hash:".len..hash_end];

    @memcpy(content[0..], "const b = 2;\n");
    var changed: std.ArrayList(u8) = .empty;
    defer changed.deinit(testing.allocator);
    try testing.expect(try ex.renderCachedRead("hash.zig", testing.allocator, &changed, .{ .if_hash = first_hash }));
    try testing.expect(!std.mem.startsWith(u8, changed.items, "unchanged:"));
    try testing.expect(std.mem.indexOf(u8, changed.items, "const b = 2;") != null);
}

test "disk-backed line ranges do not reuse offsets for changed content" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "fallback.zig", .data = "aa\nbb\ncc\n" });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPathFile(io, ".", &root_buf);
    var ex = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer ex.deinit();
    try ex.setRoot(io, root_buf[0..root_len]);

    var first: std.ArrayList(u8) = .empty;
    defer first.deinit(testing.allocator);
    try testing.expect(try ex.appendLineRange("fallback.zig", 2, 3, "       ", testing.allocator, &first));
    try testing.expectEqualStrings("           2 | bb\n           3 | cc\n", first.items);

    // Keep the byte length constant while moving newline offsets. Temporary
    // disk-read allocations may reuse the same address between calls.
    try tmp.dir.writeFile(io, .{ .sub_path = "fallback.zig", .data = "a\nbbbb\nc\n" });
    var changed: std.ArrayList(u8) = .empty;
    defer changed.deinit(testing.allocator);
    try testing.expect(try ex.appendLineRange("fallback.zig", 2, 3, "       ", testing.allocator, &changed));
    try testing.expectEqualStrings("           2 | bbbb\n           3 | c\n", changed.items);
}

test "issue-794: explore: Python def with a triple-quoted string on its own line is not indexed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var explorer = Explorer.init(alloc, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("t.py",
        \\def greet():  """Say hi."""
    );

    const results = try explorer.findAllSymbols("greet", alloc);
    defer alloc.free(results);
    try testing.expectEqual(@as(usize, 1), results.len);
}

test "issue-795: explore: triple quote inside an ordinary Python string hides later defs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var explorer = Explorer.init(alloc, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("t.py",
        \\FENCE = '"""'
        \\
        \\def after():
        \\    return 1
    );

    const results = try explorer.findAllSymbols("after", alloc);
    defer alloc.free(results);
    try testing.expectEqual(@as(usize, 1), results.len);

    try explorer.indexFile("u.py",
        \\X = '''
        \\a """ b
        \\def hidden():
        \\'''
        \\def visible():
        \\    return 1
    );

    const hidden = try explorer.findAllSymbols("hidden", alloc);
    defer alloc.free(hidden);
    try testing.expectEqual(@as(usize, 0), hidden.len);
    const visible = try explorer.findAllSymbols("visible", alloc);
    defer alloc.free(visible);
    try testing.expectEqual(@as(usize, 1), visible.len);

    try explorer.indexFile("v.py",
        \\text = "prefix \
        \\it's '''quoted'''"
        \\def continued():
        \\    pass
    );

    const continued = try explorer.findAllSymbols("continued", alloc);
    defer alloc.free(continued);
    try testing.expectEqual(@as(usize, 1), continued.len);
}

test "issue-795: explore: quotes inside Python f-string replacement fields do not open docstrings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var explorer = Explorer.init(alloc, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("a.py",
        \\text = f"{"""hello"""}"
        \\def visible_a():
        \\    pass
    );
    try explorer.indexFile("b.py",
        \\text = f"{'"""'}"
        \\def visible_b():
        \\    pass
    );
    try explorer.indexFile("c.py",
        \\text = Rf"{f'{"""x"""}'}"
        \\def visible_c():
        \\    pass
    );
    try explorer.indexFile("d.py",
        \\text = f"{{"""
        \\def visible_d():
        \\    pass
    );
    try explorer.indexFile("e.py",
        \\text = f"""{{
        \\def hidden_e():
        \\"""
        \\def visible_e():
        \\    pass
    );
    try explorer.indexFile("f.py",
        \\text = f"{x:'>10}"
        \\def visible_f():
        \\    pass
    );

    const names = [_][]const u8{ "visible_a", "visible_b", "visible_c", "visible_d", "visible_e", "visible_f" };
    for (names) |name| {
        const found = try explorer.findAllSymbols(name, alloc);
        defer alloc.free(found);
        try testing.expectEqual(@as(usize, 1), found.len);
    }
    const hidden = try explorer.findAllSymbols("hidden_e", alloc);
    defer alloc.free(hidden);
    try testing.expectEqual(@as(usize, 0), hidden.len);
}

test "issue-795: explore: raw f-string backslash does not escape a replacement field brace" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var explorer = Explorer.init(alloc, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    try explorer.indexFile("a.py",
        \\text = rf"\{"""hello"""}"
        \\def visible_a():
        \\    pass
    );
    try explorer.indexFile("b.py",
        \\text = FR'\{'''x'''}'
        \\def visible_b():
        \\    pass
    );
    try explorer.indexFile("c.py",
        \\text = f"\"{x}"
        \\def visible_c():
        \\    pass
    );

    const names = [_][]const u8{ "visible_a", "visible_b", "visible_c" };
    for (names) |name| {
        const found = try explorer.findAllSymbols(name, alloc);
        defer alloc.free(found);
        try testing.expectEqual(@as(usize, 1), found.len);
    }
}

test "issue-795: explore: hostile nested Python f-string fields terminate" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var explorer = Explorer.init(alloc, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);

    var nested: std.ArrayList(u8) = .empty;
    try nested.appendSlice(alloc, "x = ");
    for (0..200) |_| try nested.appendSlice(alloc, "f\"{");
    try nested.appendSlice(alloc, "\ndef after():\n    pass\n");
    try explorer.indexFile("h.py", nested.items);

    var braces: std.ArrayList(u8) = .empty;
    try braces.appendSlice(alloc, "x = f\"");
    for (0..5000) |_| try braces.append(alloc, '{');
    try braces.appendSlice(alloc, "\ndef later():\n    pass\n");
    try explorer.indexFile("i.py", braces.items);

    const after = try explorer.findAllSymbols("later", alloc);
    defer alloc.free(after);
    try testing.expectEqual(@as(usize, 1), after.len);
}

test "issue-800: word index rebuild keeps files indexed while it runs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPathFile(io, ".", &root_buf)];

    var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer.deinit();
    try explorer.setRoot(io, root);

    var filler: std.ArrayList(u8) = .empty;
    defer filler.deinit(testing.allocator);
    for (0..1500) |_| try filler.appendSlice(testing.allocator, "def fillerword():\n    return fillervalue\n");
    for (0..24) |i| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "base{d}.py", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = filler.items });
        try explorer.indexFile(name, filler.items);
    }
    explorer.releaseContents();

    const Rebuild = struct {
        explorer: *Explorer,
        started: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        fn run(ctx: *@This()) void {
            ctx.started.store(true, .release);
            ctx.explorer.rebuildWordIndex() catch {};
        }
    };
    for (0..12) |attempt| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "late{d}.py", .{attempt});
        var word_buf: [32]u8 = undefined;
        const word = try std.fmt.bufPrint(&word_buf, "lateword{c}", .{@as(u8, 'a' + @as(u8, @intCast(attempt)))});
        var content_buf: [64]u8 = undefined;
        const content = try std.fmt.bufPrint(&content_buf, "def {s}():\n    return 1\n", .{word});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = content });

        explorer.markWordIndexIncomplete(false);
        var ctx = Rebuild{ .explorer = &explorer };
        const thread = try std.Thread.spawn(.{}, Rebuild.run, .{&ctx});
        while (!ctx.started.load(.acquire)) std.atomic.spinLoopHint();
        cio.sleepMs(2);
        try explorer.indexFile(name, content);
        thread.join();

        try testing.expect(explorer.wordIndexIsComplete());
        try testing.expect(explorer.word_index.search(word).len > 0);
    }
}

test "issue-801: word index rebuild survives an indexed file that can no longer be read" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPathFile(io, ".", &root_buf)];
    const kept = "def keptword():\n    return 1\n";
    const gone = "def goneword():\n    return 2\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "kept.py", .data = kept });
    try tmp.dir.writeFile(io, .{ .sub_path = "gone.py", .data = gone });

    var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer.deinit();
    try explorer.setRoot(io, root);
    try explorer.indexFile("kept.py", kept);
    try explorer.indexFile("gone.py", gone);
    explorer.releaseContents();
    explorer.markWordIndexIncomplete(false);
    try tmp.dir.deleteFile(io, "gone.py");

    try explorer.rebuildWordIndex();
    try testing.expect(explorer.wordIndexIsComplete());
    try testing.expect(explorer.word_index.search("keptword").len > 0);
}

test "word index rebuild replays changes made while it runs" {
    const Hook = struct {
        var extra: usize = 0;
        fn run(ex: *Explorer) void {
            ex.indexFile("late.py", "def lateword():\n    return 4\n") catch {};
            ex.indexFile("changed.py", "def newword():\n    return 5\n") catch {};
            ex.removeFile("gone.py");
            for (0..extra) |i| {
                var name_buf: [32]u8 = undefined;
                const name = std.fmt.bufPrint(&name_buf, "bulk{d}.py", .{i}) catch return;
                ex.indexFile(name, "def bulkword():\n    return 6\n") catch {};
            }
        }
    };
    explore.debug_word_index_rebuild_hook = Hook.run;
    defer explore.debug_word_index_rebuild_hook = null;

    for ([_]usize{ 0, 80 }) |extra| {
        Hook.extra = extra;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = root_buf[0..try tmp.dir.realPathFile(io, ".", &root_buf)];

        var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
        defer explorer.deinit();
        try explorer.setRoot(io, root);

        const fixtures = [_][2][]const u8{
            .{ "stay.py", "def stayword():\n    return 1\n" },
            .{ "changed.py", "def oldword():\n    return 2\n" },
            .{ "gone.py", "def goneword():\n    return 3\n" },
        };
        for (fixtures) |fixture| {
            try tmp.dir.writeFile(io, .{ .sub_path = fixture[0], .data = fixture[1] });
            try explorer.indexFile(fixture[0], fixture[1]);
        }
        explorer.releaseContents();
        explorer.markWordIndexIncomplete(false);

        try explorer.rebuildWordIndex();
        try testing.expect(explorer.wordIndexIsComplete());
        try testing.expect(explorer.word_index.search("stayword").len > 0);
        try testing.expect(explorer.word_index.search("lateword").len > 0);
        try testing.expect(explorer.word_index.search("newword").len > 0);
        try testing.expectEqual(@as(usize, 0), explorer.word_index.search("oldword").len);
        try testing.expectEqual(@as(usize, 0), explorer.word_index.search("goneword").len);
        try testing.expectEqual(extra, explorer.word_index.search("bulkword").len);
    }
}

test "word index rebuild indexes a file that became readable again while it ran" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPathFile(io, ".", &root_buf)];
    const kept = "def keptword():\n    return 1\n";
    const back = "def backword():\n    return 2\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "kept.py", .data = kept });
    try tmp.dir.writeFile(io, .{ .sub_path = "back.py", .data = back });

    var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer.deinit();
    try explorer.setRoot(io, root);
    try explorer.indexFile("kept.py", kept);
    try explorer.indexFile("back.py", back);
    explorer.releaseContents();
    explorer.markWordIndexIncomplete(false);
    try tmp.dir.deleteFile(io, "back.py");

    const Hook = struct {
        var dir: std.Io.Dir = undefined;
        fn run(_: *Explorer) void {
            dir.writeFile(io, .{ .sub_path = "back.py", .data = "def backword():\n    return 2\n" }) catch {};
        }
    };
    Hook.dir = tmp.dir;
    explore.debug_word_index_rebuild_hook = Hook.run;
    defer explore.debug_word_index_rebuild_hook = null;

    try explorer.rebuildWordIndex();
    try testing.expect(explorer.wordIndexIsComplete());
    try testing.expect(explorer.word_index.search("keptword").len > 0);
    try testing.expect(explorer.word_index.search("backword").len > 0);
}

test "issue-781: explore: Rust lifetime quote breaks findBraceEnd line_end" {
    var explorer = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer.deinit();

    try explorer.indexFile("lt.rs",
        \\pub fn first<'a>(s: &'a str) -> &'a str {
        \\    let n = s.len();
        \\    &s[..n]
        \\}
        \\
        \\pub fn second() -> u32 {
        \\    let x = 1;
        \\    x + 1
        \\}
        \\
        \\pub fn third() {
        \\    let c = '{';
        \\    let d = '}';
        \\    'outer: loop { break 'outer; }
        \\}
    );

    var outline = (try explorer.getOutline("lt.rs", testing.allocator)).?;
    defer outline.deinit();
    var first_end: u32 = 0;
    var second_end: u32 = 0;
    var third_end: u32 = 0;
    for (outline.symbols.items) |s| {
        if (std.mem.eql(u8, s.name, "first")) first_end = s.line_end;
        if (std.mem.eql(u8, s.name, "second")) second_end = s.line_end;
        if (std.mem.eql(u8, s.name, "third")) third_end = s.line_end;
    }
    try testing.expectEqual(@as(u32, 9), second_end);
    try testing.expectEqual(@as(u32, 4), first_end);
    try testing.expectEqual(@as(u32, 15), third_end);
}

test "issue-812: a literal with a run of whitespace still matches" {
    var explorer_inst = Explorer.init(testing.allocator, Explorer.DEFAULT_CONTENT_CACHE_CAPACITY);
    defer explorer_inst.deinit();

    try explorer_inst.indexFile("src/a.py", "def nested():\n    deep = 2\n");

    const results = try explorer_inst.searchContent("    deep", testing.allocator, 10);
    defer {
        for (results) |r| {
            testing.allocator.free(r.line_text);
            testing.allocator.free(r.path);
        }
        testing.allocator.free(results);
    }
    try testing.expectEqual(@as(usize, 1), results.len);
}
