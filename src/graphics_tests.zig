const std = @import("std");
const budget = @import("graphics/budget.zig");
const decoder = @import("graphics/decoder.zig");
const policy = @import("graphics/policy.zig");
const graphics = @import("graphics/store.zig");
const bridge = @import("render/bridge.zig");
const shaders = @import("shaders");
const win32 = @import("platform/win32.zig");
const Session = @import("terminal/session.zig").Session;
const conpty = @import("pty/conpty.zig");
const render = @import("render/renderer.zig");
const schema = @import("config/schema.zig");
const layout = @import("session/layout.zig");

comptime {
    _ = @import("app.zig");
}

test "raw decoding premultiplies alpha and rolls back malformed payloads" {
    const limits: policy.PolicyLimits = .{ .enabled = true };
    var ledger: budget.ProcessBudget = .init(std.testing.allocator, limits);
    defer ledger.deinit();
    try ledger.registerSession(1);
    defer ledger.unregisterSession(1);

    const result = decoder.decodeKittyPayload(std.testing.allocator, &ledger, 1, &limits, 32, 0, 1, 1, "/4AAQA==");
    try std.testing.expect(result == .ok);
    var image = result.ok;
    try std.testing.expectEqualSlices(u8, &.{ 64, 32, 0, 64 }, image.premul_rgba);
    image.deinit(std.testing.allocator);

    const bad = decoder.decodeKittyPayload(std.testing.allocator, &ledger, 1, &limits, 32, 0, 1, 1, "!4AAQA==");
    try std.testing.expectEqual(policy.DenyReason.malformed_payload, bad.err);
    try std.testing.expectEqual(@as(usize, 0), ledger.sessionUsage(1).?.cpu_bytes);
}

test "PNG decode and exact compressed raw output" {
    const limits: policy.PolicyLimits = .{ .enabled = true, .iterm2_enabled = true };
    var ledger: budget.ProcessBudget = .init(std.testing.allocator, limits);
    defer ledger.deinit();
    try ledger.registerSession(1);
    defer ledger.unregisterSession(1);

    const png = decoder.decodeIterm2Payload(std.testing.allocator, &ledger, 1, &limits, "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAAEElEQVR4AQEFAPr/AP+AAEAFwQHAxtYsrAAAAABJRU5ErkJggg==");
    try std.testing.expect(png == .ok);
    var image = png.ok;
    try std.testing.expectEqualSlices(u8, &.{ 64, 32, 0, 64 }, image.premul_rgba);
    image.deinit(std.testing.allocator);

    const overflow = decoder.decodeKittyPayload(std.testing.allocator, &ledger, 1, &limits, 32, 'z', 1, 1, "eAEBBQD6/wABAgMEABkACw==");
    try std.testing.expect(overflow == .err);
    try std.testing.expectEqual(policy.DenyReason.inflation_ratio_exceeded, overflow.err);
    const truncated = decoder.decodeKittyPayload(std.testing.allocator, &ledger, 1, &limits, 32, 'z', 1, 1, "eAEBBAD7/wABAgMADgA=");
    try std.testing.expect(truncated == .err);
    try std.testing.expectEqual(@as(usize, 0), ledger.sessionUsage(1).?.cpu_bytes);
}

const Scanner = @import("graphics/parser.zig").VtGraphicsScanner;
const Capture = struct {
    ordinary: [128]u8 = undefined,
    len: usize = 0,
    kitty: usize = 0,
    iterm2: usize = 0,

    fn handle(ctx: ?*anyopaque, event: Scanner.Event) void {
        const self: *Capture = @ptrCast(@alignCast(ctx.?));
        switch (event) {
            .ordinary => |bytes| {
                @memcpy(self.ordinary[self.len..][0..bytes.len], bytes);
                self.len += bytes.len;
            },
            .kitty_complete => |command| {
                if (command.terminated and command.reason == .none) self.kitty += 1;
            },
            .iterm2_complete => |command| {
                if (command.terminated and command.reason == .none) self.iterm2 += 1;
            },
            .terminal_reset => {},
        }
    }
};

test "framing preserves UTF-8 and separates graphics at every split" {
    const fixture = "A\xd0\x9f\xd0\x9d\x1b_Ga=T,s=1,v=1;/4AAQA==\x1b\\\x1b]1337;File=inline=1:AAAA\x07Z";
    const limits: policy.PolicyLimits = .{ .enabled = true, .kitty_enabled = true, .iterm2_enabled = true };
    var ledger: budget.ProcessBudget = .init(std.testing.allocator, limits);
    defer ledger.deinit();
    try ledger.registerSession(1);
    defer ledger.unregisterSession(1);
    for (0..fixture.len + 1) |split| {
        var scan = Scanner.init(std.testing.allocator, &ledger, 1, limits);
        defer scan.deinit();
        var got: Capture = .{};
        scan.processChunk(fixture[0..split], &got, Capture.handle);
        scan.processChunk(fixture[split..], &got, Capture.handle);
        try std.testing.expectEqualStrings("A\xd0\x9f\xd0\x9dZ", got.ordinary[0..got.len]);
        try std.testing.expectEqual(@as(usize, 1), got.kitty);
        try std.testing.expectEqual(@as(usize, 1), got.iterm2);
    }
}
const c = @import("ghostty");

fn activeText(term: c.GhosttyTerminal) ![]u8 {
    return formattedState(term, false);
}

fn formattedState(term: c.GhosttyTerminal, vt: bool) ![]u8 {
    var formatter: c.GhosttyFormatter = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_formatter_terminal_new(null, &formatter, term));
    defer c.ghostty_formatter_free(formatter);
    if (vt) {
        var format: c.GhosttyFormatterFormat = c.GHOSTTY_FORMATTER_FORMAT_VT;
        var extras: c.GhosttyFormatterExtras = c.GHOSTTY_FORMATTER_EXTRAS_ALL;
        try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_formatter_set(formatter, c.GHOSTTY_FORMATTER_OPT_EMIT, &format));
        try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_formatter_set(formatter, c.GHOSTTY_FORMATTER_OPT_EXTRAS, &extras));
    }
    var raw: [*c]u8 = null;
    var len: usize = 0;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_formatter_format_alloc(formatter, null, &raw, &len));
    defer c.ghostty_free(null, raw, len);
    return std.testing.allocator.dupe(u8, raw[0..len]);
}

const EngineCapture = struct {
    term: c.GhosttyTerminal,

    fn handle(context: ?*anyopaque, event: Scanner.Event) void {
        const self: *EngineCapture = @ptrCast(@alignCast(context.?));
        if (event == .ordinary) c.ghostty_terminal_vt_write(self.term, event.ordinary.ptr, event.ordinary.len);
    }
};

test "mixed fragmented output matches the pinned engine with graphics excised" {
    const limits: policy.PolicyLimits = .{ .enabled = true, .kitty_enabled = true, .iterm2_enabled = true };
    var ledger: budget.ProcessBudget = .init(std.testing.allocator, limits);
    defer ledger.deinit();
    try ledger.registerSession(1);

    const before = "\x1b]0;Synthetic title\x07start \xd0\x9f\xd0\x9d\r\n\x1b[?1049h";
    const between = "alternate\x1b[?1049l\x1b[31m";
    const after = "finished\x1b[0m";
    const expected_stream = before ++ between ++ after;
    const received = before ++ "\x1b_Gs=1,v=1;/4AAQA==\x1b\\" ++ between ++ "\x1b]1337;File=inline=1:AAAA\x07" ++ after;
    var reference: c.GhosttyTerminal = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &reference, 40, 10));
    defer c.ghostty_terminal_free(reference);
    c.ghostty_terminal_vt_write(reference, expected_stream.ptr, expected_stream.len);
    const expected = try activeText(reference);
    defer std.testing.allocator.free(expected);

    for (1..received.len + 1) |stride| {
        var actual: c.GhosttyTerminal = null;
        try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &actual, 40, 10));
        defer c.ghostty_terminal_free(actual);
        var capture: EngineCapture = .{ .term = actual };
        var scan = Scanner.init(std.testing.allocator, &ledger, 1, limits);
        defer scan.deinit();
        var pos: usize = 0;
        while (pos < received.len) : (pos += stride) {
            scan.processChunk(received[pos..@min(pos + stride, received.len)], &capture, EngineCapture.handle);
        }
        const actual_text = try activeText(actual);
        defer std.testing.allocator.free(actual_text);
        try std.testing.expectEqualStrings(expected, actual_text);
        const keys = [_]c.GhosttyTerminalData{ c.GHOSTTY_TERMINAL_DATA_CURSOR_X, c.GHOSTTY_TERMINAL_DATA_CURSOR_Y };
        for (keys) |key| {
            var actual_coordinate: u16 = 0;
            var expected_coordinate: u16 = 0;
            try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_get(actual, key, &actual_coordinate));
            try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_get(reference, key, &expected_coordinate));
            try std.testing.expectEqual(expected_coordinate, actual_coordinate);
        }
        try std.testing.expectEqual(@as(usize, 0), ledger.sessionUsage(1).?.cpu_bytes);
    }
}

test "Kitty chunks finalize atomically and expire idle reservations" {
    const Assembler = @import("graphics/chunks.zig").Assembler;
    const limits: policy.PolicyLimits = .{ .enabled = true, .kitty_enabled = true };
    var ledger: budget.ProcessBudget = .init(std.testing.allocator, limits);
    defer ledger.deinit();
    try ledger.registerSession(1);
    var assembler: Assembler = .{ .allocator = std.testing.allocator, .ledger = &ledger, .session_id = 1, .limits = limits };
    defer assembler.cancel();
    const first: Scanner.KittyMeta = .{ .image_id = 17, .width = 1, .height = 1, .more_chunks = true };
    const last: Scanner.KittyMeta = .{ .seen_keys_mask = 1 << ('m' - 'a') };
    try std.testing.expect(assembler.submit(1, first, "/4AA") == .pending);
    try std.testing.expectEqual(@as(usize, 1), ledger.sessionUsage(1).?.pending_count);
    const result = assembler.submit(2, last, "QA==");
    try std.testing.expect(result == .ready);
    var ready = result.ready;
    try std.testing.expectEqual(@as(u32, 17), ready.meta.image_id);
    try std.testing.expectEqualSlices(u8, &.{ 64, 32, 0, 64 }, ready.image.premul_rgba);
    ready.image.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), ledger.sessionUsage(1).?.pending_bytes);

    try std.testing.expect(assembler.submit(3, first, "/4AA") == .pending);
    assembler.expire(3 + Assembler.idle_limit_ms);
    try std.testing.expectEqual(@as(usize, 0), ledger.sessionUsage(1).?.pending_count);
    try std.testing.expect(assembler.submit(3 + Assembler.idle_limit_ms, last, "QA==") == .rejected);
}

test "pinned engine tracks active cell into scrollback" {
    var term: c.GhosttyTerminal = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &term, 20, 3));
    defer c.ghostty_terminal_free(term);
    const start = "start";
    c.ghostty_terminal_vt_write(term, start, start.len);
    var anchor: c.GhosttyTrackedGridRef = null;
    const start_point: c.GhosttyPoint = .{ .tag = c.GHOSTTY_POINT_TAG_ACTIVE, .value = .{ .coordinate = .{ .x = 0, .y = 0 } } };
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_grid_ref_track(term, start_point, &anchor));
    defer c.ghostty_tracked_grid_ref_free(anchor);

    const scroll = "\r\nline 2\r\nline 3\r\nline 4";
    c.ghostty_terminal_vt_write(term, scroll, scroll.len);
    var point: c.GhosttyPointCoordinate = undefined;
    try std.testing.expectEqual(c.GHOSTTY_NO_VALUE, c.ghostty_tracked_grid_ref_point(anchor, c.GHOSTTY_POINT_TAG_VIEWPORT, &point));
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_tracked_grid_ref_point(anchor, c.GHOSTTY_POINT_TAG_HISTORY, &point));
    try std.testing.expectEqual(@as(u32, 0), point.y);
    try std.testing.expectEqual(@as(u16, 0), point.x);

    const top: c.GhosttyTerminalScrollViewport = .{ .tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_TOP, .value = .{ .delta = 0 } };
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_scroll_viewport(term, top));
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_tracked_grid_ref_point(anchor, c.GHOSTTY_POINT_TAG_VIEWPORT, &point));
    try std.testing.expectEqual(@as(u32, 0), point.y);
    const bottom: c.GhosttyTerminalScrollViewport = .{ .tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM, .value = .{ .delta = 0 } };
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_scroll_viewport(term, bottom));
    try std.testing.expectEqual(c.GHOSTTY_NO_VALUE, c.ghostty_tracked_grid_ref_point(anchor, c.GHOSTTY_POINT_TAG_VIEWPORT, &point));
}

test "independent oracle verifies tracked anchor soft-wrap reflow coordinates" {
    var term: c.GhosttyTerminal = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &term, 8, 4));
    defer c.ghostty_terminal_free(term);

    // One 10-cell logical line. The narrow physical rows are [abcdefgh][ij].
    const text = "abcdefghij";
    c.ghostty_terminal_vt_write(term, text, text.len);
    var anchors: [3]c.GhosttyTrackedGridRef = @splat(null);
    defer for (anchors) |anchor| c.ghostty_tracked_grid_ref_free(anchor);
    const original = [_]c.GhosttyPointCoordinate{
        .{ .x = 2, .y = 0 }, // logical offset 2
        .{ .x = 1, .y = 1 }, // logical offset 9
        .{ .x = 7, .y = 0 }, // logical offset 7
    };
    for (original, 0..) |point, i| {
        try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_grid_ref_track(term, .{ .tag = c.GHOSTTY_POINT_TAG_ACTIVE, .value = .{ .coordinate = point } }, &anchors[i]));
    }

    // At five columns, logical offset n independently maps to row n/5, col n%5.
    // This tiny reference calculation intentionally does not call application
    // placement or renderer coordinate helpers.
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_resize(term, 5, 4, 8, 16));
    const expected = [_]c.GhosttyPointCoordinate{
        .{ .x = 2, .y = 0 },
        .{ .x = 4, .y = 1 },
        .{ .x = 2, .y = 1 },
    };
    for (anchors, expected) |anchor, want| {
        var got: c.GhosttyPointCoordinate = undefined;
        try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_tracked_grid_ref_point(anchor, c.GHOSTTY_POINT_TAG_SCREEN, &got));
        try std.testing.expectEqual(want.x, got.x);
        try std.testing.expectEqual(want.y, got.y);
    }

    // Pure height changes retain these screen coordinates because the fixture
    // has no history and no row is removed.
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_resize(term, 5, 6, 8, 16));
    for (anchors, expected) |anchor, want| {
        var got: c.GhosttyPointCoordinate = undefined;
        try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_tracked_grid_ref_point(anchor, c.GHOSTTY_POINT_TAG_SCREEN, &got));
        try std.testing.expectEqual(want.x, got.x);
        try std.testing.expectEqual(want.y, got.y);
    }
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_resize(term, 5, 4, 8, 16));

    // Widening restores the physical coordinates for retained cells; a second
    // round trip checks that the tracker follows content rather than row number.
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_resize(term, 8, 4, 8, 16));
    for (anchors, original) |anchor, want| {
        var got: c.GhosttyPointCoordinate = undefined;
        try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_tracked_grid_ref_point(anchor, c.GHOSTTY_POINT_TAG_SCREEN, &got));
        try std.testing.expectEqual(want.x, got.x);
        try std.testing.expectEqual(want.y, got.y);
    }
}

test "independent oracle preserves repeated soft wraps and hard line boundaries" {
    var term: c.GhosttyTerminal = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &term, 8, 10));
    defer c.ghostty_terminal_free(term);
    const content = "abcdefghij\r\nklmnopqrst\r\nUVWXYZ";
    c.ghostty_terminal_vt_write(term, content.ptr, content.len);
    var anchors: [4]c.GhosttyTrackedGridRef = @splat(null);
    defer for (anchors) |anchor| c.ghostty_tracked_grid_ref_free(anchor);
    const original = [_]c.GhosttyPointCoordinate{
        .{ .x = 2, .y = 0 }, // first logical line, offset 2
        .{ .x = 1, .y = 1 }, // first logical line, offset 9
        .{ .x = 4, .y = 2 }, // second hard line, offset 4
        .{ .x = 3, .y = 4 }, // third hard line, offset 3
    };
    for (original, 0..) |point, i| {
        try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_grid_ref_track(term, .{ .tag = c.GHOSTTY_POINT_TAG_ACTIVE, .value = .{ .coordinate = point } }, &anchors[i]));
    }

    // At width five, the hard breaks are preserved while each ten-cell line
    // occupies two physical rows. Row totals are derived per logical line.
    const narrow = [_]c.GhosttyPointCoordinate{
        .{ .x = 2, .y = 0 },
        .{ .x = 4, .y = 1 },
        .{ .x = 4, .y = 2 },
        .{ .x = 3, .y = 4 },
    };
    for ([_]u16{ 5, 10, 5 }) |cols| {
        try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_resize(term, cols, 10, 8, 16));
        const expected = if (cols == 5) narrow else [_]c.GhosttyPointCoordinate{
            .{ .x = 2, .y = 0 },
            .{ .x = 9, .y = 0 },
            .{ .x = 4, .y = 1 },
            .{ .x = 3, .y = 2 },
        };
        for (anchors, expected) |anchor, want| {
            var got: c.GhosttyPointCoordinate = undefined;
            try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_tracked_grid_ref_point(anchor, c.GHOSTTY_POINT_TAG_SCREEN, &got));
            try std.testing.expectEqual(want.x, got.x);
            try std.testing.expectEqual(want.y, got.y);
        }
    }
}

test "wide and combining text preserve cell-coordinate reflow semantics" {
    var term: c.GhosttyTerminal = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &term, 8, 4));
    defer c.ghostty_terminal_free(term);
    const text = "A界e\xcc\x81Z";
    c.ghostty_terminal_vt_write(term, text.ptr, text.len);
    var cursor_x: u16 = 0;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_get(term, c.GHOSTTY_TERMINAL_DATA_CURSOR_X, &cursor_x));
    // A=1 cell, 界=2 cells, e+combining acute=1 cell, Z=1 cell.
    try std.testing.expectEqual(@as(u16, 5), cursor_x);

    var combined: c.GhosttyGridRef = undefined;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_grid_ref(term, .{ .tag = c.GHOSTTY_POINT_TAG_ACTIVE, .value = .{ .coordinate = .{ .x = 3, .y = 0 } } }, &combined));
    var codepoints: [4]u32 = undefined;
    var written: usize = 0;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_grid_ref_graphemes(&combined, &codepoints, codepoints.len, &written));
    try std.testing.expectEqual(@as(usize, 2), written);
    try std.testing.expectEqual(@as(u32, 'e'), codepoints[0]);
    try std.testing.expectEqual(@as(u32, 0x301), codepoints[1]);

    var wide_anchor: c.GhosttyTrackedGridRef = null;
    var tail_anchor: c.GhosttyTrackedGridRef = null;
    defer c.ghostty_tracked_grid_ref_free(wide_anchor);
    defer c.ghostty_tracked_grid_ref_free(tail_anchor);
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_grid_ref_track(term, .{ .tag = c.GHOSTTY_POINT_TAG_ACTIVE, .value = .{ .coordinate = .{ .x = 1, .y = 0 } } }, &wide_anchor));
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_grid_ref_track(term, .{ .tag = c.GHOSTTY_POINT_TAG_ACTIVE, .value = .{ .coordinate = .{ .x = 4, .y = 0 } } }, &tail_anchor));
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_resize(term, 4, 4, 8, 16));

    // Independent cell stream offsets: wide glyph begins at cell 1, Z at 4.
    var got_wide: c.GhosttyPointCoordinate = undefined;
    var got_tail: c.GhosttyPointCoordinate = undefined;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_tracked_grid_ref_point(wide_anchor, c.GHOSTTY_POINT_TAG_SCREEN, &got_wide));
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_tracked_grid_ref_point(tail_anchor, c.GHOSTTY_POINT_TAG_SCREEN, &got_tail));
    try std.testing.expectEqual(@as(u16, 1), got_wide.x);
    try std.testing.expectEqual(@as(u32, 0), got_wide.y);
    try std.testing.expectEqual(@as(u16, 0), got_tail.x);
    try std.testing.expectEqual(@as(u32, 1), got_tail.y);

    var tab_term: c.GhosttyTerminal = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &tab_term, 12, 4));
    defer c.ghostty_terminal_free(tab_term);
    c.ghostty_terminal_vt_write(tab_term, "\tX", 2);
    var tab_cursor_x: u16 = 0;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_get(tab_term, c.GHOSTTY_TERMINAL_DATA_CURSOR_X, &tab_cursor_x));
    try std.testing.expectEqual(@as(u16, 9), tab_cursor_x);
}

test "graphics allocation failures and separate session quotas roll back" {
    const limits: policy.PolicyLimits = .{
        .enabled = true,
        .max_session_cpu_bytes = 32,
        .max_process_cpu_bytes = 50,
    };
    var ledger: budget.ProcessBudget = .init(std.testing.allocator, limits);
    defer ledger.deinit();
    try ledger.registerSession(1);
    try ledger.registerSession(2);
    var reserved = ledger.tryReserveCpu(1, 32).token.?;
    defer reserved.release();
    try std.testing.expectEqual(policy.DenyReason.session_cpu_quota_exceeded, ledger.tryReserveCpu(1, 1).reason);
    try std.testing.expectEqual(policy.DenyReason.process_cpu_quota_exceeded, ledger.tryReserveCpu(2, 19).reason);
    for (0..2) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const result = decoder.decodeKittyPayload(failing.allocator(), &ledger, 2, &limits, 24, 0, 1, 1, "AQID");
        try std.testing.expect(result == .err);
        try std.testing.expectEqual(@as(usize, 0), ledger.sessionUsage(2).?.cpu_bytes);
        try std.testing.expectEqual(@as(usize, 32), ledger.sessionUsage(1).?.cpu_bytes);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "tracked image anchors are invalidated when retained history is cleared" {
    for ([_][]const u8{ "\x1b[3J", "\x1bc" }) |clear| {
        var term: c.GhosttyTerminal = null;
        try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &term, 20, 3));
        defer c.ghostty_terminal_free(term);
        var anchor: c.GhosttyTrackedGridRef = null;
        try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_grid_ref_track(term, .{ .tag = c.GHOSTTY_POINT_TAG_ACTIVE, .value = .{ .coordinate = .{ .x = 0, .y = 0 } } }, &anchor));
        defer c.ghostty_tracked_grid_ref_free(anchor);
        const output = "image\r\n2\r\n3\r\n4\r\n5";
        c.ghostty_terminal_vt_write(term, output, output.len);
        var point: c.GhosttyPointCoordinate = undefined;
        try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_tracked_grid_ref_point(anchor, c.GHOSTTY_POINT_TAG_HISTORY, &point));
        c.ghostty_terminal_vt_write(term, clear.ptr, clear.len);
        try std.testing.expect(!c.ghostty_tracked_grid_ref_has_value(anchor));
    }
}

test "seeded framing and admission state transitions" {
    const Assembler = @import("graphics/chunks.zig").Assembler;
    const limits: policy.PolicyLimits = .{
        .enabled = true,
        .kitty_enabled = true,
        .iterm2_enabled = true,
        .max_single_chunk_bytes = 512,
        .max_encoded_payload_bytes = 512,
        .max_pending_bytes_per_session = 512,
    };
    var ledger: budget.ProcessBudget = .init(std.testing.allocator, limits);
    defer ledger.deinit();
    try ledger.registerSession(1);
    const valid = "\x1b_Ga=T,f=32,i=25,s=1,v=1;/4AAQA==\x1b\\";
    const mixed = [_][]const u8{
        valid,
        "\x1b_Ga=T,f=32,i=25,s=1,s=2,v=1;/4AAQA==\x1b\\",
        "\x1b_Ga=T,i=25,s=42949672960,v=64;AAAA\x1b\\",
        "\x1b_Ga=T,t=f,i=25;LEAK\x1b[31mLEAK\x1b\\",
        "\x1b_Ga=T,i=25,s=1,v=1;ABCD\x18",
        "\x1b_Ga=T,i=25,s=1,v=1;ABCD\x1a",
        "\x1b]1337;File=inline=1:AAAA\x1b[31mLEAK\x07",
        "\x1b]1337;FilePart=AAAAAAAA\x07",
        "\x1bc",
    };
    for ([_]u64{ 12345, 0xbeef, 0xe0c0ff, 0x8a81d4 }) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        var scan = Scanner.init(std.testing.allocator, &ledger, 1, limits);
        defer scan.deinit();
        var assembler: Assembler = .{ .allocator = std.testing.allocator, .ledger = &ledger, .session_id = 1, .limits = limits };
        defer assembler.cancel();
        for (0..8192) |i| {
            const case = random.uintLessThan(usize, mixed.len);
            const command = mixed[case];
            var got: Capture = .{};
            scan.processChunk("left", &got, Capture.handle);
            var at: usize = 0;
            while (at < command.len) {
                const size = @min(command.len - at, random.intRangeAtMost(usize, 1, 13));
                scan.processChunk(command[at..][0..size], &got, Capture.handle);
                at += size;
            }
            scan.processChunk("right", &got, Capture.handle);
            try std.testing.expectEqualStrings(if (case == 8) "left\x1bcright" else "leftright", got.ordinary[0..got.len]);
            try std.testing.expectEqual(@as(usize, if (case == 0) 1 else 0), got.kitty);
            try std.testing.expectEqual(@as(usize, 0), ledger.sessionUsage(1).?.cpu_bytes);

            switch (random.uintLessThan(u8, 5)) {
                0 => _ = assembler.submit(i, .{ .image_id = 5, .width = 1, .height = 1, .more_chunks = true }, "/4AA"),
                1 => {
                    const result = assembler.submit(i, .{ .seen_keys_mask = 1 << ('m' - 'a') }, "QA==");
                    if (result == .ready) {
                        var image = result.ready.image;
                        try std.testing.expectEqualSlices(u8, &.{ 64, 32, 0, 64 }, image.premul_rgba);
                        image.deinit(std.testing.allocator);
                    }
                },
                2 => assembler.cancel(),
                3 => assembler.expire(i + Assembler.idle_limit_ms),
                4 => _ = assembler.submit(i, .{ .seen_keys_mask = 1 << ('m' - 'a'), .more_chunks = true }, "!!!!"),
                else => unreachable,
            }
            try std.testing.expect(ledger.sessionUsage(1).?.pending_bytes <= 512);
        }
        assembler.cancel();
        try std.testing.expectEqual(@as(usize, 0), ledger.sessionUsage(1).?.pending_bytes);
        try std.testing.expectEqual(@as(usize, 0), ledger.sessionUsage(1).?.pending_count);
    }
}

test "malformed image framing preserves ordinary terminal state across read partitions" {
    const limits: policy.PolicyLimits = .{ .enabled = true, .kitty_enabled = true, .iterm2_enabled = true };
    const allocator = std.testing.allocator;
    var ledger: budget.ProcessBudget = .init(allocator, limits);
    defer ledger.deinit();
    try ledger.registerSession(1);

    const commands = [_][]const u8{
        "\x1b_Gs=1,v=1;AAAA\x1b\\",
        "\x1b_Gs=1,s=2,v=1;AAAA\x1b\\",
        "\x1b_Gs=42949672960,v=1;AAAA\x1b\\",
        "\x1b_Gs=-1,v=1;AAAA\x1b\\",
        "\x1b_Gs=,v=1;AAAA\x1b\\",
        "\x1b_Gf=999,s=1,v=1;AAAA\x1b\\",
        "\x1b_Gs=1,v=1;A===\x1b\\",
        "\x1b_Gs=1,v=1;A!\x1b\\",
        "\x1b_Gs=1,v=1;AA\x18",
        "\x1b_Gs=1,v=1;AA\x1a",
        "\x9fGs=1,v=1;AAAA\x9c",
        "\x1b]1337;File=inline=0:AAAA\x07",
        "\x1b]1337;File=inline=1:AAAA\x1b\\",
        "\x1b]1337;File=inline=1:AAAA\x18",
        "\x1b]1337;File=inline=1:AAAA\x1a",
        "\x9d1337;File=inline=1:AAAA\x9c",
    };
    const prefix = "start \xd0\x9f\xd0\x9c\r\n\x1b[?1049h";
    const suffix = "alternate\x1b[2;3Htest\x1b[?1049l\x1b[2;4H\x1b[31mfinish\x1b[0m";
    var reference: c.GhosttyTerminal = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &reference, 40, 10));
    defer c.ghostty_terminal_free(reference);
    const plain = prefix ++ suffix;
    c.ghostty_terminal_vt_write(reference, plain, plain.len);
    const expected = try activeText(reference);
    defer allocator.free(expected);
    var expected_screen: c.GhosttyTerminalScreen = undefined;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_get(reference, c.GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &expected_screen));

    for (commands) |command| {
        const stream = try std.mem.concat(allocator, u8, &.{ prefix, command, suffix });
        defer allocator.free(stream);
        for (0..stream.len + 1) |split| {
            var actual: c.GhosttyTerminal = null;
            try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &actual, 40, 10));
            defer c.ghostty_terminal_free(actual);
            var capture: EngineCapture = .{ .term = actual };
            var scanner = Scanner.init(allocator, &ledger, 1, limits);
            defer scanner.deinit();
            scanner.processChunk(stream[0..split], &capture, EngineCapture.handle);
            scanner.processChunk(stream[split..], &capture, EngineCapture.handle);
            const got = try activeText(actual);
            defer allocator.free(got);
            try std.testing.expectEqualStrings(expected, got);
            var want_rows: usize = 0;
            var have_rows: usize = 0;
            try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_get(reference, c.GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &want_rows));
            try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_get(actual, c.GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &have_rows));
            try std.testing.expectEqual(want_rows, have_rows);
            var actual_screen: c.GhosttyTerminalScreen = undefined;
            try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_get(actual, c.GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &actual_screen));
            try std.testing.expectEqual(expected_screen, actual_screen);
            for ([_]c.GhosttyTerminalData{ c.GHOSTTY_TERMINAL_DATA_CURSOR_X, c.GHOSTTY_TERMINAL_DATA_CURSOR_Y }) |key| {
                var expected_coord: u16 = 0;
                var actual_coord: u16 = 0;
                try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_get(reference, key, &expected_coord));
                try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_get(actual, key, &actual_coord));
                try std.testing.expectEqual(expected_coord, actual_coord);
            }
            try std.testing.expectEqual(@as(usize, 0), ledger.sessionUsage(1).?.cpu_bytes);
        }
    }
}

test "passthrough and nested control strings match the pinned terminal" {
    const fixtures = [_][]const u8{
        "a\x1bPtmux;\x1b\x1b[31mred\x1b\x1b[0m\x1b\\end",
        "a\x1bPscreen\x1b\\\x1b\\end",
        "a\x1bPqignored\x18end",
        "a\x1bPqignored\x1aend",
        "a\x1bPqignored\x1bcend",
        "a\x1bPq\x1b_Gs=1,v=1;AAAA\x1b\\end",
        "a\x1bPtmux;\x1b\x1b_Gs=1,v=1;AAAA\x1b\x1b\\\x1b\\end",
        "a\x90qignored\x9cend",
        "a\xff\xc2\x1bPqignored\x1b\\end",
        "a\x1bPq\x1b]1337;File=inline=0:AAAA\x07end",
        "a\x1bPq\x1b\x1b\\end",
        "a\x1b^ignored\x1b\\end",
        "a\x1bXignored\x1b\\end",
        "a\x1b[?2004h\x1b[2;4r\r\n1\r\n2\r\n3\r\n4\r\n5\x1b[2;1H\x1b[2L\x1b[M\x1b[rend",
        "wrapped text exceeding forty columns in a deterministic fixture\r\nnext\x1b[2J\x1b[Hend",
        "a\x1bPqunterminated",
    };
    const limits: policy.PolicyLimits = .{ .enabled = true, .kitty_enabled = true, .iterm2_enabled = true };
    var ledger: budget.ProcessBudget = .init(std.testing.allocator, limits);
    defer ledger.deinit();
    try ledger.registerSession(1);
    for (fixtures) |fixture| {
        var reference: c.GhosttyTerminal = null;
        try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &reference, 40, 5));
        defer c.ghostty_terminal_free(reference);
        c.ghostty_terminal_vt_write(reference, fixture.ptr, fixture.len);
        const expected = try formattedState(reference, true);
        defer std.testing.allocator.free(expected);
        for (1..fixture.len + 1) |stride| {
            var actual: c.GhosttyTerminal = null;
            try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &actual, 40, 5));
            defer c.ghostty_terminal_free(actual);
            var scanner = Scanner.init(std.testing.allocator, &ledger, 1, limits);
            defer scanner.deinit();
            var capture: EngineCapture = .{ .term = actual };
            var pos: usize = 0;
            while (pos < fixture.len) {
                const end = @min(pos + stride, fixture.len);
                scanner.processChunk(fixture[pos..end], &capture, EngineCapture.handle);
                pos = end;
            }
            const got = try formattedState(actual, true);
            defer std.testing.allocator.free(got);
            try std.testing.expectEqualStrings(expected, got);
        }
    }
}

test "iTerm2 recognized metadata is unambiguous and uses unsigned decimal sizes" {
    const allocator = std.testing.allocator;
    const limits: policy.PolicyLimits = .{ .enabled = true, .iterm2_enabled = true };
    var ledger: budget.ProcessBudget = .init(allocator, limits);
    defer ledger.deinit();
    try ledger.registerSession(1);
    for ([_][]const u8{
        "inline=0;inline=1",
        "inline=1;width=1;width=2",
        "inline=1;width=+2",
        "inline=1;width=1_0px",
        "inline=1;height=0",
        "inline=1;height=401%",
        "inline=1;size=+8",
        "inline=1;preserveAspectRatio=maybe",
    }) |header| {
        const stream = try std.fmt.allocPrint(allocator, "L\x1b]1337;File={s}:AAAA\x07R", .{header});
        defer allocator.free(stream);
        var scanner = Scanner.init(allocator, &ledger, 1, limits);
        defer scanner.deinit();
        var capture: Capture = .{};
        for (0..stream.len) |i| scanner.processChunk(stream[i..][0..1], &capture, Capture.handle);
        try std.testing.expectEqualStrings("LR", capture.ordinary[0..capture.len]);
        try std.testing.expectEqual(@as(usize, 0), capture.iterm2);
        try std.testing.expectEqual(@as(usize, 0), ledger.sessionUsage(1).?.cpu_bytes);
    }
}

// A hidden window plus a real D3D11 context so reply timing is asserted
// against actual GPU texture creation and injected creation failure.
var reply_test_class_registered = false;
const ReplyTestGfx = struct {
    hwnd: win32.HWND,
    gfx: *bridge.CeGfxCtx,

    fn create() !ReplyTestGfx {
        const cls = std.unicode.utf8ToUtf16LeStringLiteral("CeGfxReplyTestWindow");
        const hinst = win32.GetModuleHandleW(null);
        if (!reply_test_class_registered) {
            const wc: win32.WNDCLASSEXW = .{
                .lpfnWndProc = win32.DefWindowProcW,
                .hInstance = hinst,
                .lpszClassName = cls,
            };
            _ = win32.RegisterClassExW(&wc);
            reply_test_class_registered = true;
        }
        const hwnd = win32.CreateWindowExW(0, cls, cls, win32.WS_OVERLAPPED, 0, 0, 64, 64, null, null, hinst, null);
        if (hwnd == null) return error.TestWindowFailed;
        var hr: i32 = 0;
        const gfx = bridge.ce_gfx_create(
            hwnd,
            64,
            64,
            shaders.vs_dxbc.ptr,
            @intCast(shaders.vs_dxbc.len),
            shaders.ps_dxbc.ptr,
            @intCast(shaders.ps_dxbc.len),
            4096,
            1024,
            0,
            &hr,
        ) orelse {
            _ = win32.DestroyWindow(hwnd);
            return error.GfxCreateFailed;
        };
        return .{ .hwnd = hwnd, .gfx = gfx };
    }

    fn destroy(self: ReplyTestGfx) void {
        bridge.ce_gfx_destroy(self.gfx);
        _ = win32.DestroyWindow(self.hwnd);
    }
};

fn replyTestCmd(action: u8, id: u32, quiet: u8) @FieldType(Scanner.Event, "kitty_complete") {
    return .{
        .terminated = true,
        .reason = .none,
        .meta = .{ .action = action, .image_id = id, .quiet = quiet, .width = 1, .height = 1 },
        .payload = "/4AAQA==",
    };
}

fn replyTestSlot(store: *graphics.Store, id: u32) ?usize {
    for (store.images, 0..) |entry, i| {
        if (entry) |image| if (image.key == id) return i;
    }
    return null;
}

test "scrollback eviction invalidates placement anchor without discarding keyed image" {
    const session = try Session.initWithId(std.testing.allocator, 72, .{ .graphics_enabled = true, .scrollback_lines = 1 }, 12, 2, 8, 16, "test", null);
    defer session.stopAndDestroy();
    session.graphics_store = try replyTestStore(session.term);
    const store = session.graphics_store.?;
    try std.testing.expectEqualStrings("OK", store.kitty(replyTestCmd('t', 31, 2), 1).?.result);
    try std.testing.expectEqualStrings("OK", store.kitty(placementTestCmd('p', 31, 9), 1).?.result);
    const anchor = store.placements[0].?.anchor;
    try std.testing.expect(c.ghostty_tracked_grid_ref_has_value(anchor));

    // The engine evicts complete history pages; produce enough hard lines to
    // cross that page boundary under the one-line retention cap.
    for (0..8192) |_| session.processVtBytes("x\r\n");
    var history_rows: usize = 0;
    _ = c.ghostty_terminal_get(session.term, c.GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &history_rows);
    var max_history_rows: usize = 0;
    _ = c.ghostty_terminal_get(session.term, c.GHOSTTY_TERMINAL_DATA_SCROLLBACK_MAX_LINES, &max_history_rows);
    try std.testing.expectEqual(@as(usize, 1), max_history_rows);
    try std.testing.expectEqual(@as(usize, 1047), history_rows);
    try std.testing.expect(!c.ghostty_tracked_grid_ref_has_value(anchor));
    store.sweep();
    try std.testing.expectEqual(@as(usize, 0), graphics.diagnostics(store).total_placements);
    try std.testing.expectEqual(@as(usize, 1), graphics.diagnostics(store).total_images);
    store.clear();
}

fn replyTestStore(term: c.GhosttyTerminal) !*graphics.Store {
    return (try graphics.Store.create(std.testing.allocator, term, .{ .graphics_enabled = true }, .preview, 8, 16)).?;
}

fn placementTestCmd(action: u8, id: u32, key: u32) @FieldType(Scanner.Event, "kitty_complete") {
    var cmd = replyTestCmd(action, id, 0);
    cmd.meta.placement_id = key;
    cmd.meta.cursor_movement = 1;
    if (action == 'p' or action == 'd') cmd.payload = "";
    return cmd;
}

fn expectGraphicsUsage(expected: anytype, store: ?*graphics.Store) !void {
    const actual = graphics.diagnostics(store);
    try std.testing.expectEqual(expected.total_images, actual.total_images);
    try std.testing.expectEqual(expected.total_placements, actual.total_placements);
    try std.testing.expectEqual(expected.process_cpu_bytes, actual.process_cpu_bytes);
    try std.testing.expectEqual(expected.process_gpu_bytes, actual.process_gpu_bytes);
}

test "Kitty replacement replies wait for the renderer GPU commit" {
    var term: c.GhosttyTerminal = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &term, 40, 10));
    defer c.ghostty_terminal_free(term);
    const store = try replyTestStore(term);
    defer store.destroy();

    // A fresh transmission is acknowledged immediately: no deferred commit.
    const fresh = store.kitty(replyTestCmd('t', 17, 0), 1).?;
    try std.testing.expectEqualStrings("OK", fresh.result);
    try std.testing.expect(store.popReady() == null);
    try std.testing.expectEqualStrings("OK", store.kitty(placementTestCmd('p', 17, 5), 1).?.result);
    try std.testing.expectEqualStrings("OK", store.kitty(placementTestCmd('p', 17, 6), 1).?.result);
    const old_anchor = store.placements[0].?.anchor;

    const test_gfx = try ReplyTestGfx.create();
    defer test_gfx.destroy();
    const slot = replyTestSlot(store, 17).?;
    const old = store.images[slot].?;
    try std.testing.expect(old.texture(test_gfx.gfx) != null);
    var expected = graphics.diagnostics(store);
    expected.total_placements -= 1;

    // A replacement must not be acknowledged before the GPU commit.
    const replace = placementTestCmd('T', 17, 5);
    try std.testing.expect(store.kitty(replace, 2) == null);
    try std.testing.expect(store.popReady() == null);
    const replacement = store.images[slot].?;
    try std.testing.expect(replacement.previous == old);
    var expected_placement = store.placements[0].?;
    try std.testing.expect(expected_placement.anchor != old_anchor);
    try std.testing.expectEqualDeep(replace.meta, expected_placement.meta);
    expected_placement.replacement_only = false;

    store.resolvePending(test_gfx.gfx);
    try std.testing.expect(store.images[slot].? == replacement and replacement.previous == null and replacement.view != null);
    try std.testing.expectEqualDeep(@as(?graphics.Placement, expected_placement), store.placements[0]);
    try std.testing.expect(store.placements[1] == null);
    try std.testing.expectEqualDeep(@as(@TypeOf(store.rollback_placements), @splat(null)), store.rollback_placements);
    try expectGraphicsUsage(expected, store);
    const settled = store.popReady().?;
    try std.testing.expectEqualDeep(replace.meta, settled.meta);
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b_Gi=17,p=5;OK\x1b\\", store.reply(settled, &buffer).?);
    try std.testing.expect(store.popReady() == null);

    // quiet=1 still suppresses a deferred success reply after the commit.
    try std.testing.expect(store.kitty(replyTestCmd('t', 17, 1), 3) == null);
    store.resolvePending(test_gfx.gfx);
    try std.testing.expect(store.popReady() == null);
}

test "Failed GPU commit rolls back the replacement and reports an error" {
    var term: c.GhosttyTerminal = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &term, 40, 10));
    defer c.ghostty_terminal_free(term);
    const store = try replyTestStore(term);
    defer store.destroy();

    _ = store.kitty(replyTestCmd('t', 23, 0), 1).?;
    const slot = replyTestSlot(store, 23).?;
    const old = store.images[slot].?;
    var place = placementTestCmd('p', 23, 8);
    place.meta.z_index = -2;
    place.meta.cell_off_x = 3;
    place.meta.rows = 2;
    try std.testing.expectEqualStrings("OK", store.kitty(place, 1).?.result);
    c.ghostty_terminal_vt_write(term, "\x1b[3;5H", 6);
    try std.testing.expectEqualStrings("OK", store.kitty(placementTestCmd('p', 23, 10), 1).?.result);
    try std.testing.expectEqualStrings("OK", store.kitty(placementTestCmd('T', 24, 8), 1).?.result);
    const original = store.placements;

    const test_gfx = try ReplyTestGfx.create();
    defer test_gfx.destroy();
    const old_view = old.texture(test_gfx.gfx).?;
    const before = graphics.diagnostics(store);

    // Exercise both a keyed overwrite and a placement in a previously empty slot.
    for ([_]u32{ 1, 2 }, [_]u32{ 8, 19 }, [_][]const u8{
        "\x1b_Gi=23,p=8;ENOSPC\x1b\\", "\x1b_Gi=23,p=19;ENOSPC\x1b\\",
    }) |stage, key, wire| {
        const replace = placementTestCmd('T', 23, key);
        try std.testing.expect(store.kitty(replace, 2) == null);
        try std.testing.expect(store.popReady() == null);
        try std.testing.expectEqualDeep(original[0..2].*, store.rollback_placements[0..2].*);
        try std.testing.expectEqualDeep(original[2], store.placements[2]);

        bridge.ce_gfx_fail_next_test_image(test_gfx.gfx, stage);
        store.resolvePending(test_gfx.gfx);

        try std.testing.expect(store.images[slot].? == old and old.view.? == old_view);
        try std.testing.expectEqualDeep(original, store.placements);
        try std.testing.expectEqualDeep(@as(@TypeOf(store.rollback_placements), @splat(null)), store.rollback_placements);
        try expectGraphicsUsage(before, store);
        const settled = store.popReady().?;
        try std.testing.expectEqualDeep(replace.meta, settled.meta);
        var buffer: [128]u8 = undefined;
        try std.testing.expectEqualStrings(wire, store.reply(settled, &buffer).?);
        try std.testing.expect(store.popReady() == null);
    }

    // quiet=1 never suppresses a failed commit.
    try std.testing.expect(store.kitty(replyTestCmd('t', 23, 1), 3) == null);
    bridge.ce_gfx_fail_next_test_image(test_gfx.gfx, 1);
    store.resolvePending(test_gfx.gfx);
    const quiet_failed = store.popReady().?;
    try std.testing.expectEqualStrings("ENOSPC", quiet_failed.result);
    var quiet_buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b_Gi=23;ENOSPC\x1b\\", store.reply(quiet_failed, &quiet_buffer).?);
}

test "CPU-side failures reply immediately and a missing device fails the carried reply" {
    var term: c.GhosttyTerminal = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &term, 40, 10));
    defer c.ghostty_terminal_free(term);
    const store = try replyTestStore(term);
    defer store.destroy();

    _ = store.kitty(replyTestCmd('t', 31, 0), 1).?;
    const slot = replyTestSlot(store, 31).?;
    const old = store.images[slot].?;
    try std.testing.expectEqualStrings("OK", store.kitty(placementTestCmd('p', 31, 3), 1).?.result);
    const original = store.placements;
    const before = graphics.diagnostics(store);

    // src_x beyond the 1x1 image fails the placement transaction; the error
    // returns immediately, rolls back, and carries nothing.
    var failed_cmd = replyTestCmd('T', 31, 0);
    failed_cmd.meta.src_x = 1;
    const failed = store.kitty(failed_cmd, 2).?;
    try std.testing.expectEqualStrings("EINVAL", failed.result);
    try std.testing.expect(store.popReady() == null);
    try std.testing.expect(store.images[slot].? == old);
    try std.testing.expectEqualDeep(original, store.placements);
    try expectGraphicsUsage(before, store);
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b_Gi=31;EINVAL\x1b\\", store.reply(failed, &buffer).?);

    // Without a device the carried reply fails and the slot is restored.
    const test_gfx = try ReplyTestGfx.create();
    defer test_gfx.destroy();
    try std.testing.expect(old.texture(test_gfx.gfx) != null);
    try std.testing.expect(store.kitty(placementTestCmd('T', 31, 7), 3) == null);
    try std.testing.expect(store.popReady() == null);
    store.dropTextures(); // Device loss invalidates the retained view too.
    store.failPending();
    try std.testing.expect(store.images[slot].? == old and old.view == null);
    try std.testing.expectEqualDeep(original, store.placements);
    try expectGraphicsUsage(before, store);
    const no_device = store.popReady().?;
    try std.testing.expectEqualStrings("\x1b_Gi=31,p=7;ENOSPC\x1b\\", store.reply(no_device, &buffer).?);
    try std.testing.expect(store.popReady() == null);
}

test "Kitty acknowledgement saturation preserves failure and permits safe slot reuse" {
    var term: c.GhosttyTerminal = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &term, 40, 10));
    defer c.ghostty_terminal_free(term);
    const store = try replyTestStore(term);
    defer store.destroy();
    const empty = graphics.diagnostics(store);
    const capacity = store.replies.len;

    // Leave one entry free, reusing the same image slot without draining.
    for (1..capacity) |id| {
        const key: u32 = @intCast(id);
        try std.testing.expectEqualStrings("OK", store.kitty(replyTestCmd('t', key, 0), 1).?.result);
        try std.testing.expectEqual(@as(?usize, 0), replyTestSlot(store, key));
        try std.testing.expectEqualStrings("OK", store.kitty(placementTestCmd('p', key, 4), 1).?.result);
        try std.testing.expect(store.kitty(placementTestCmd('T', key, 4), 2) == null);
        store.clear();
        try expectGraphicsUsage(empty, store);
    }

    const failed_id: u32 = @intCast(capacity);
    _ = store.kitty(replyTestCmd('t', failed_id, 0), 3).?;
    const old = store.images[0].?;
    try std.testing.expect(store.kitty(replyTestCmd('t', failed_id, 1), 4) == null);

    // The remaining capacity is reserved even before the GPU result is ready.
    const other_id = failed_id + 1;
    _ = store.kitty(replyTestCmd('t', other_id, 0), 5).?;
    const other = store.images[1].?;
    try std.testing.expectEqualStrings("ENOSPC", store.kitty(replyTestCmd('t', other_id, 0), 6).?.result);
    try std.testing.expect(store.images[1].? == other);

    const test_gfx = try ReplyTestGfx.create();
    defer test_gfx.destroy();
    bridge.ce_gfx_fail_next_test_image(test_gfx.gfx, 1);
    store.resolvePending(test_gfx.gfx);
    try std.testing.expect(store.images[0].? == old);
    store.clear();

    const reused_id = other_id + 1;
    _ = store.kitty(replyTestCmd('t', reused_id, 0), 7).?;
    try std.testing.expectEqual(@as(?usize, 0), replyTestSlot(store, reused_id));
    try std.testing.expectEqualStrings("ENOSPC", store.kitty(replyTestCmd('t', reused_id, 0), 8).?.result);
    const first = store.popReady().?;
    try std.testing.expectEqual(@as(u32, 1), first.meta.image_id);
    try std.testing.expectEqualStrings("OK", first.result);

    // Draining one entry admits one replacement, even with other replies queued.
    try std.testing.expectEqualStrings("OK", store.kitty(placementTestCmd('p', reused_id, 4), 8).?.result);
    try std.testing.expect(store.kitty(placementTestCmd('T', reused_id, 9), 9) == null);
    var delete = replyTestCmd('d', reused_id, 0);
    delete.meta.delete_what = 'I';
    delete.payload = "";
    try std.testing.expectEqualStrings("OK", store.kitty(delete, 10).?.result);
    try std.testing.expect(replyTestSlot(store, reused_id) == null);
    try expectGraphicsUsage(empty, store);
    for (2..capacity) |id| {
        const ready = store.popReady().?;
        try std.testing.expectEqual(@as(u32, @intCast(id)), ready.meta.image_id);
        try std.testing.expectEqualStrings("OK", ready.result);
    }
    const failed = store.popReady().?;
    try std.testing.expectEqual(failed_id, failed.meta.image_id);
    try std.testing.expectEqualStrings("ENOSPC", failed.result);
    const reused = store.popReady().?;
    try std.testing.expectEqual(reused_id, reused.meta.image_id);
    try std.testing.expectEqual(@as(u32, 9), reused.meta.placement_id);
    try std.testing.expectEqualStrings("OK", reused.result);
    store.failPending();
    store.clear();
    try std.testing.expect(store.popReady() == null);
}

test "Kitty placement rollback preserves intervening placements and deletions" {
    var term: c.GhosttyTerminal = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &term, 40, 10));
    defer c.ghostty_terminal_free(term);
    const store = try replyTestStore(term);
    defer store.destroy();

    for (1..5) |key| {
        const action: u8 = if (key == 1) 'T' else 'p';
        try std.testing.expectEqualStrings("OK", store.kitty(placementTestCmd(action, 16, @intCast(key)), 1).?.result);
    }
    const old = store.images[0].?;
    const before = graphics.diagnostics(store);
    const survivor = store.placements[3];
    try std.testing.expect(store.kitty(placementTestCmd('T', 16, 1), 2) == null);
    const pending = store.images[0].?;
    try std.testing.expectEqualStrings("ENOSPC", store.kitty(placementTestCmd('T', 16, 4), 2).?.result);
    try std.testing.expect(store.images[0].? == pending);

    // Delete a hidden sibling, then supersede a hidden sibling and the
    // provisional keyed placement. Also create a new placement on this image.
    var deletion = placementTestCmd('d', 16, 2);
    deletion.meta.delete_what = 'i';
    try std.testing.expectEqualStrings("OK", store.kitty(deletion, 3).?.result);
    c.ghostty_terminal_vt_write(term, "\x1b[5;4H", 6);
    var update = placementTestCmd('p', 16, 3);
    update.meta.z_index = 12;
    try std.testing.expectEqualStrings("OK", store.kitty(update, 4).?.result);
    try std.testing.expectEqualStrings("OK", store.kitty(placementTestCmd('p', 16, 1), 5).?.result);
    try std.testing.expectEqualStrings("OK", store.kitty(placementTestCmd('p', 16, 5), 6).?.result);
    var expected = store.placements;
    expected[3] = survivor;

    const test_gfx = try ReplyTestGfx.create();
    defer test_gfx.destroy();
    bridge.ce_gfx_fail_next_test_image(test_gfx.gfx, 2);
    store.resolvePending(test_gfx.gfx);
    try std.testing.expect(store.images[0].? == old);
    try std.testing.expectEqualDeep(expected, store.placements);
    try expectGraphicsUsage(before, store);
    try std.testing.expectEqual(@as(u32, 1), store.popReady().?.meta.placement_id);
    try std.testing.expect(store.popReady() == null);

    // Lowercase screen clear keeps the image but must remove both versions of
    // every placement, including the transaction's hidden fallback records.
    try std.testing.expect(store.kitty(placementTestCmd('T', 16, 1), 7) == null);
    deletion.meta.delete_what = 'a';
    try std.testing.expectEqualStrings("OK", store.kitty(deletion, 8).?.result);
    store.failPending();
    try std.testing.expect(store.images[0].? == old);
    try std.testing.expectEqualDeep(@as(@TypeOf(store.placements), @splat(null)), store.placements);
    try std.testing.expectEqualStrings("ENOSPC", store.popReady().?.result);
    try std.testing.expect(store.popReady() == null);

    // Keep tracking hidden anchors through scrolling. Once history is
    // cleared, rollback must discard the invalidated anchor.
    c.ghostty_terminal_vt_write(term, "\x1b[H", 3);
    try std.testing.expectEqualStrings("OK", store.kitty(placementTestCmd('p', 16, 6), 9).?.result);
    const history_anchor = store.placements[0].?.anchor;
    for (0..12) |_| c.ghostty_terminal_vt_write(term, "\r\n", 2);
    var replacement = placementTestCmd('T', 16, 7);
    replacement.meta.cursor_movement = 0;
    try std.testing.expect(store.kitty(replacement, 10) == null);
    try std.testing.expect(c.ghostty_tracked_grid_ref_has_value(history_anchor));
    const clear_history = "\x1b[3J\x1b[2;8H";
    c.ghostty_terminal_vt_write(term, clear_history.ptr, clear_history.len);
    try std.testing.expect(!c.ghostty_tracked_grid_ref_has_value(history_anchor));
    store.failPending();
    try std.testing.expect(store.images[0].? == old);
    try std.testing.expectEqualDeep(@as(@TypeOf(store.placements), @splat(null)), store.placements);
    var cursor_x: u16 = 0;
    var cursor_y: u16 = 0;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_get(term, c.GHOSTTY_TERMINAL_DATA_CURSOR_X, &cursor_x));
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_get(term, c.GHOSTTY_TERMINAL_DATA_CURSOR_Y, &cursor_y));
    try std.testing.expectEqual(@as(u16, 7), cursor_x);
    try std.testing.expectEqual(@as(u16, 1), cursor_y);
    try std.testing.expectEqualStrings("ENOSPC", store.popReady().?.result);
    try std.testing.expect(store.popReady() == null);
}

test "tracked anchors remain exact through resize during replacement commit and rollback" {
    const test_gfx = try ReplyTestGfx.create();
    defer test_gfx.destroy();
    for ([_]u32{ 0, 1, 2 }) |failure_stage| {
        const id: u64 = 80 + failure_stage;
        const session = try Session.initWithId(std.testing.allocator, id, .{ .graphics_enabled = true }, 8, 4, 8, 16, "test", null);
        defer session.stopAndDestroy();
        session.graphics_store = try replyTestStore(session.term);
        const store = session.graphics_store.?;
        session.processVtBytes("abcdefghij\x1b[2;2H");
        try std.testing.expectEqualStrings("OK", store.kitty(replyTestCmd('t', 7, 2), 1).?.result);
        try std.testing.expectEqualStrings("OK", store.kitty(placementTestCmd('p', 7, 1), 1).?.result);
        session.processVtBytes("\x1b[1;7H");
        try std.testing.expectEqualStrings("OK", store.kitty(placementTestCmd('p', 7, 2), 1).?.result);

        const old_first = store.placements[0].?.anchor;
        const old_second = store.placements[1].?.anchor;
        const old_image = store.images[0].?;
        var replacement = replyTestCmd('T', 7, 2);
        replacement.meta.placement_id = 1;
        try std.testing.expect(store.kitty(replacement, 2) == null);
        const replacement_image = store.images[0].?;
        try std.testing.expect(store.images[0].?.previous != null);

        // Reflow pending transaction from 8 to 5 columns, then update p=2 in
        // both outcomes at logical cell 4 before deciding commit or rollback.
        session.resizeTerminal(5, 4, 8, 16);
        session.processVtBytes("\x1b[1;5H");
        try std.testing.expectEqualStrings("OK", store.kitty(placementTestCmd('p', 7, 2), 3).?.result);
        if (failure_stage != 0) bridge.ce_gfx_fail_next_test_image(test_gfx.gfx, failure_stage);
        store.resolvePending(test_gfx.gfx);

        const first = store.placements[0].?;
        const second = store.placements[1].?;
        try std.testing.expectEqual(@as(u32, 1), first.meta.placement_id);
        try std.testing.expectEqual(@as(u32, 2), second.meta.placement_id);
        var first_point: c.GhosttyPointCoordinate = undefined;
        var second_point: c.GhosttyPointCoordinate = undefined;
        try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_tracked_grid_ref_point(first.anchor, c.GHOSTTY_POINT_TAG_SCREEN, &first_point));
        try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_tracked_grid_ref_point(second.anchor, c.GHOSTTY_POINT_TAG_SCREEN, &second_point));
        // On commit the replacement was anchored at original offset 6,
        // narrowing to (row 1,col 1). On rollback, original p=1 offset 9
        // survives at (row 1,col 4). Updated p=2 is offset 4 in either case.
        try std.testing.expectEqual(@as(u16, if (failure_stage == 0) 1 else 4), first_point.x);
        try std.testing.expectEqual(@as(u32, 1), first_point.y);
        try std.testing.expectEqual(@as(u16, 4), second_point.x);
        try std.testing.expectEqual(@as(u32, 0), second_point.y);
        try std.testing.expectEqual(failure_stage != 0, first.anchor == old_first);
        try std.testing.expect(second.anchor != old_second);
        try std.testing.expect(store.images[0].?.previous == null);
        try std.testing.expect(store.images[0].? == (if (failure_stage == 0) replacement_image else old_image));
        try std.testing.expectEqual(@as(usize, 2), graphics.diagnostics(store).total_placements);
        store.clear();
    }
}

test "Kitty placement capacity reserves rollback slots before admitting a replacement" {
    var term: c.GhosttyTerminal = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &term, 40, 10));
    defer c.ghostty_terminal_free(term);
    const store = try replyTestStore(term);
    defer store.destroy();

    try std.testing.expectEqualStrings("OK", store.kitty(placementTestCmd('T', 1, 1), 1).?.result);
    try std.testing.expectEqualStrings("OK", store.kitty(replyTestCmd('t', 2, 0), 1).?.result);
    for (2..graphics.placement_limit + 1) |key| {
        try std.testing.expectEqualStrings("OK", store.kitty(placementTestCmd('p', 1, @intCast(key)), 1).?.result);
    }
    const original = store.placements;
    const old = store.images[0].?;
    const before = graphics.diagnostics(store);
    try std.testing.expectEqualStrings("ENOSPC", store.kitty(placementTestCmd('T', 1, 0), 2).?.result);
    try std.testing.expect(store.images[0].? == old);
    try std.testing.expectEqualDeep(original, store.placements);
    try std.testing.expectEqual(@as(usize, 0), store.reply_len);
    try expectGraphicsUsage(before, store);

    try std.testing.expect(store.kitty(placementTestCmd('T', 1, 1), 3) == null);
    try std.testing.expectEqualStrings("ENOSPC", store.kitty(placementTestCmd('p', 2, 1), 4).?.result);
    try std.testing.expectEqual(@as(usize, 1), store.reply_len);
    store.failPending();
    try std.testing.expectEqualDeep(original, store.placements);
    try std.testing.expect(store.images[0].? == old);
    try expectGraphicsUsage(before, store);
    try std.testing.expectEqualStrings("ENOSPC", store.popReady().?.result);
    try std.testing.expectEqual(@as(usize, 0), store.reply_len);
    try std.testing.expect(store.popReady() == null);
}

fn replyTransportSession(id: u64, pty: *conpty.PtySession, capacity: usize) !*Session {
    const session = try Session.initWithId(std.testing.allocator, id, .{ .graphics_enabled = true }, 40, 10, 8, 16, "test", null);
    errdefer session.deinit();
    session.graphics_store = try replyTestStore(session.term);
    pty.stopping = .init(false);
    pty.ctrl_mutex = .{};
    pty.hpc_closed = true;
    pty.hpc = null;
    pty.in_queue = try conpty.ByteRingQueue.init(std.testing.allocator, capacity);
    session.pty = pty;
    return session;
}

fn destroyReplyTransportSession(session: *Session, pty: *conpty.PtySession) void {
    // The synthetic PTY owns only its input ring. The real session still
    // joins its VT worker (if present) and disposes of any outstanding replies.
    session.pty = null;
    session.stopAndDestroy();
    pty.in_queue.deinit();
}

fn expectReplyWorkerWake(session: *Session) !void {
    // A bounded wait keeps a broken implementation from hanging the test.
    const deadline = win32.GetTickCount64() + 2000;
    while (!session.wake_pending.load(.acquire) and win32.GetTickCount64() < deadline) win32.Sleep(1);
    try std.testing.expect(session.wake_pending.load(.acquire));
}

fn expectReplyBytes(pty: *conpty.PtySession, expected: []const u8) !void {
    try std.testing.expectEqual(expected.len, pty.in_queue.len);
    if (expected.len == 0) return;
    var buffer: [128]u8 = undefined;
    const len = pty.in_queue.popWait(&buffer);
    try std.testing.expectEqualStrings(expected, buffer[0..len]);
}

test "Kitty simultaneous image placement and acknowledgement capacity remains isolated" {
    const gfx = try ReplyTestGfx.create();
    defer gfx.destroy();
    var pty: conpty.PtySession = undefined;
    const session = try replyTransportSession(1, &pty, 2048);
    defer destroyReplyTransportSession(session, &pty);
    var peer_pty: conpty.PtySession = undefined;
    const peer = try replyTransportSession(2, &peer_pty, 128);
    defer destroyReplyTransportSession(peer, &peer_pty);
    const store = session.graphics_store.?;
    const peer_store = peer.graphics_store.?;
    const empty = graphics.diagnostics(store);
    const first = "\x1b_Ga=T,i=1,p=1,q=2,C=1,s=1,v=1;/4AAQA==\x1b\\";
    const second = "\x1b_Ga=T,i=2,p=1,q=2,C=1,s=1,v=1;/4AAQA==\x1b\\";
    session.processVtBytes(first ++ second);
    peer.processVtBytes(first);
    const unrelated = peer_store.images[0].?;
    var buffer: [128]u8 = undefined;
    for (2..graphics.placement_limit) |key| {
        session.processVtBytes(try std.fmt.bufPrint(&buffer, "\x1b_Ga=p,i=1,p={d},q=2,C=1\x1b\\", .{key}));
    }
    const before = graphics.diagnostics(store);
    const retained = store.placements[0];
    const denied = "\x1b_Ga=p,i=2,p=2,C=1\x1b\\";
    session.processVtBytes("\x1b_Ga=T,i=1,p=1,C=1,s=1,v=1;/4AAQA==\x1b\\" ++
        "\x1b_Ga=T,i=2,p=1,C=1,s=1,v=1;/4AAQA==\x1b\\");
    for (2..store.replies.len) |_| session.processVtBytes(denied);
    try std.testing.expect(!store.replyCapacityAvailable());
    try std.testing.expectEqualDeep(retained, store.rollback_placements[0]);
    try std.testing.expectEqual(before.total_placements + 2, graphics.diagnostics(store).total_placements);
    try std.testing.expect(store.nextReadyReply() != null); // p=2 is a different wire identity.
    try std.testing.expect(peer_store.images[0].? == unrelated);

    bridge.ce_gfx_fail_next_test_image(gfx.gfx, 2);
    store.resolvePending(gfx.gfx); // i=1 rolls back; i=2 commits.
    try std.testing.expectEqualDeep(retained, store.placements[0]);
    try std.testing.expectEqual(before.total_placements, graphics.diagnostics(store).total_placements);
    session.settleGraphicsReplies(gfx.gfx);
    var expected: [2048]u8 = undefined;
    var wire = std.Io.Writer.fixed(&expected);
    try wire.writeAll("\x1b_Gi=1,p=1;ENOSPC\x1b\\\x1b_Gi=2,p=1;OK\x1b\\");
    for (2..store.replies.len) |_| try wire.writeAll("\x1b_Gi=2,p=2;ENOSPC\x1b\\");
    try std.testing.expectEqual(wire.buffered().len, pty.in_queue.len);
    var actual: [2048]u8 = undefined;
    const n = pty.in_queue.popWait(&actual);
    try std.testing.expectEqualStrings(wire.buffered(), actual[0..n]);
    try std.testing.expectEqual(@as(usize, 0), peer_pty.in_queue.len);
    try std.testing.expectEqual(@as(usize, 0), store.reply_len);
    store.clear();
    peer_store.clear();
    try expectGraphicsUsage(empty, store);

    // Reach the physical-anchor bound without increasing any policy limit:
    // 96 occupied indices, one extra anchor for each of 32 keyed replacements.
    for (1..store.replies.len + 1) |id| {
        session.processVtBytes(try std.fmt.bufPrint(&buffer, "\x1b_Ga=T,i={d},p=1,q=2,C=1,s=1,v=1;/4AAQA==\x1b\\", .{id}));
    }
    for (2..graphics.placement_limit - store.replies.len + 2) |key| {
        session.processVtBytes(try std.fmt.bufPrint(&buffer, "\x1b_Ga=p,i=1,p={d},q=2,C=1\x1b\\", .{key}));
    }
    for (1..store.replies.len + 1) |id| {
        session.processVtBytes(try std.fmt.bufPrint(&buffer, "\x1b_Ga=T,i={d},p=1,C=1,s=1,v=1;/4AAQA==\x1b\\", .{id}));
    }
    try std.testing.expect(!store.replyCapacityAvailable());
    try std.testing.expectEqual(graphics.placement_limit + store.replies.len, graphics.diagnostics(store).total_placements);
    bridge.ce_gfx_fail_next_test_image(gfx.gfx, 1);
    store.resolvePending(gfx.gfx);
    try std.testing.expectEqual(graphics.placement_limit, graphics.diagnostics(store).total_placements);
    for (1..store.replies.len + 1) |id| {
        const reply = store.popReady().?;
        try std.testing.expectEqual(@as(u32, @intCast(id)), reply.meta.image_id);
        try std.testing.expectEqualStrings(if (id == 1) "ENOSPC" else "OK", reply.result);
    }
    store.clear();
    try expectGraphicsUsage(empty, store);
}

const layered_image = "\x1b_Ga=T,i=7,p=1,q=2,z=-1073741825,c=1,r=1,C=1,s=1,v=1;/4AAQA==\x1b\\" ++
    "\x1b_Ga=p,i=7,p=3,q=2,z=3,c=1,r=1,C=1\x1b\\" ++
    "\x1b_Ga=p,i=7,p=2,q=2,z=-1,c=1,r=1,C=1\x1b\\";
const frame_replacement = "\x1b_Ga=T,i=7,p=4,z=4,c=1,r=1,C=1,s=2,v=1;/4AAQP+AAEA=\x1b\\" ++
    "\x1b_Ga=p,i=7,p=5,q=2,z=-2,c=1,r=1,C=1\x1b\\";
const snapshot_config: schema.Config = .{ .focus_mode = true };

fn snapshotPane(session: *Session, x: i32, w: i32, grid_x: i32) render.VisiblePane {
    return .{ .sess = session, .leaf = .{
        .pane_id = session.id,
        .session_id = session.id,
        .rect = .{ .x = x, .w = w, .h = 32 },
        .grid_x = grid_x,
    }, .is_focused = true };
}

fn snapshotFrame(panes: []const render.VisiblePane) render.Renderer.FrameParams {
    return .{
        .cfg = &snapshot_config,
        .client_w = 64,
        .client_h = 64,
        .dpi = 96,
        .title_bar_px = 0,
        .btn_width_px = 0,
        .btn_right_margin_px = 0,
        .ctrl_size_px = 0,
        .is_active = true,
        .hovered_btn = .none,
        .visible_panes = panes,
        .active_leaf = null,
        .dividers = &.{},
        .hovered_split_id = null,
        .tab_strip_rect = null,
        .tabs = &.{},
        .show_activity_dots = false,
        .show_unread_dots = false,
    };
}

fn expectSnapshotDraw(renderer: *const render.Renderer, index: usize, image: *graphics.Image) !bridge.CeQuadInstance {
    const draw = renderer.image_draws.items[index];
    try std.testing.expect(renderer.frame_images.items[index] == image);
    try std.testing.expect(draw.view == image.view.?);
    if (index != 0) try std.testing.expect(draw.instance > renderer.image_draws.items[index - 1].instance);
    const quad = renderer.instances.items[draw.instance];
    try std.testing.expectEqual(@as(u32, 2), quad.mode);
    return quad;
}

fn submitSnapshot(renderer: *const render.Renderer) !void {
    var prep: i64 = 0;
    var enter: i64 = 0;
    var exit: i64 = 0;
    const hr = bridge.ce_gfx_render_with_images(renderer.gfx.?, renderer.instances.items.ptr, @intCast(renderer.instances.items.len), 64, 64, 0, &prep, &enter, &exit, renderer.image_draws.items.ptr, renderer.image_draws.items.len);
    // The test window is hidden; DXGI may report occlusion after submission.
    try std.testing.expect(hr >= 0);
}

test "Kitty frame snapshot stays coherent across layers and independent panes" {
    const test_gfx = try ReplyTestGfx.create();
    defer test_gfx.destroy();
    var pty: conpty.PtySession = undefined;
    const session = try replyTransportSession(1, &pty, 128);
    defer destroyReplyTransportSession(session, &pty);
    var other_pty: conpty.PtySession = undefined;
    const other = try replyTransportSession(2, &other_pty, 128);
    defer destroyReplyTransportSession(other, &other_pty);
    var renderer = try render.Renderer.init(std.testing.allocator);
    defer {
        renderer.gfx = null;
        renderer.deinit();
    }
    renderer.gfx = test_gfx.gfx;
    renderer.metrics.cell_w = 8;
    renderer.metrics.cell_h = 16;
    session.render_cache.cursor_visible = false;
    other.render_cache.cursor_visible = false;
    try session.render_cache.cached_bgs.append(std.testing.allocator, .{ .col = 0, .row = 0, .span = 1, .rgba = 0xff224466 });
    try session.render_cache.cached_decs.append(std.testing.allocator, .{ .col = 0, .row = 0, .span = 1, .kind = .single_ul, .rgba = 0xff446622 });
    const store = session.graphics_store.?;
    const baseline = graphics.diagnostics(store);
    session.processVtBytes(layered_image);
    other.processVtBytes("\x1b_Ga=T,i=7,p=1,q=2,c=1,r=1,C=1,s=1,v=1;/4AAQA==\x1b\\");
    const old = store.images[0].?;
    const independent = other.graphics_store.?.images[0].?;

    const panes = [_]render.VisiblePane{ snapshotPane(session, 4, 28, 0), snapshotPane(other, 32, 32, 32) };
    var frame = snapshotFrame(&panes);
    frame.test_after_first_image_layer = struct {
        fn run(r: *render.Renderer, sess: *Session) !void {
            if (sess.id != 1) return;
            try std.testing.expectEqual(@as(usize, 1), r.image_draws.items.len);
            sess.processVtBytes(frame_replacement);
        }
    }.run;
    try renderer.buildFrameInstances(frame);
    const candidate = store.images[0].?;
    try std.testing.expect(candidate.previous == old);
    try std.testing.expect(store.nextReadyReply() == null);
    try std.testing.expectEqual(@as(usize, 4), renderer.image_draws.items.len);
    const clipped = try expectSnapshotDraw(&renderer, 0, old);
    try std.testing.expectEqual(@as(f32, 4), clipped.x);
    try std.testing.expectEqual(@as(f32, 4), clipped.w);
    try std.testing.expectEqual(@as(f32, 0.5), clipped.u0);
    _ = try expectSnapshotDraw(&renderer, 1, old);
    _ = try expectSnapshotDraw(&renderer, 2, old);
    const other_quad = try expectSnapshotDraw(&renderer, 3, independent);
    try std.testing.expectEqual(@as(f32, 32), other_quad.x);
    try std.testing.expectEqual(@as(u32, 0xff224466), renderer.instances.items[renderer.image_draws.items[0].instance + 1].color_rgba);
    try std.testing.expectEqual(@as(u32, 0xff446622), renderer.instances.items[renderer.image_draws.items[1].instance + 1].color_rgba);
    try submitSnapshot(&renderer);
    renderer.releaseFrameImages();
    try std.testing.expectEqual(@as(u32, 1), old.refs.load(.acquire));

    frame.test_after_first_image_layer = null;
    try renderer.buildFrameInstances(frame);
    try std.testing.expect(candidate.previous == null);
    try std.testing.expectEqual(@as(usize, 3), renderer.image_draws.items.len);
    _ = try expectSnapshotDraw(&renderer, 0, candidate);
    _ = try expectSnapshotDraw(&renderer, 1, candidate);
    _ = try expectSnapshotDraw(&renderer, 2, independent);
    // The OK is settled by capture, before submission or frame cleanup.
    session.settleGraphicsReplies(test_gfx.gfx);
    try expectReplyBytes(&pty, "\x1b_Gi=7,p=4;OK\x1b\\");
    try submitSnapshot(&renderer);
    renderer.releaseFrameImages();
    store.clear();
    other.graphics_store.?.clear();
    try expectGraphicsUsage(baseline, store);
}

test "renderer quad matches independent reflow crop and pane clip oracle" {
    const test_gfx = try ReplyTestGfx.create();
    defer test_gfx.destroy();
    const session = try Session.initWithId(std.testing.allocator, 71, .{ .graphics_enabled = true }, 8, 4, 8, 16, "test", null);
    defer session.stopAndDestroy();
    session.graphics_store = try replyTestStore(session.term);
    session.render_cache.cursor_visible = false;
    const peer = try Session.initWithId(std.testing.allocator, 73, .{ .graphics_enabled = true }, 8, 4, 8, 16, "test", null);
    defer peer.stopAndDestroy();
    peer.graphics_store = try replyTestStore(peer.term);
    peer.render_cache.cursor_visible = false;

    // The source is 2x1 pixels. Anchor at logical cell 9 of the 8-column
    // wrapped line, request its right-hand pixel, and place a 2x2-cell quad.
    session.processVtBytes("abcdefghij\x1b[2;2H\x1b_Ga=T,f=32,i=7,s=2,v=1,p=1,x=1,y=0,w=1,h=1,c=2,r=2,X=3,Y=4,C=1,q=2;/4AAQP+AAEA=\x1b\\");
    const store = session.graphics_store.?;
    peer.processVtBytes("\x1b_Ga=T,f=32,i=7,s=2,v=1,p=1,x=1,y=0,w=1,h=1,c=2,r=2,X=3,Y=4,C=1,q=2;/4AAQP+AAEA=\x1b\\");
    const peer_store = peer.graphics_store.?;
    try std.testing.expectEqual(@as(usize, 2), graphics.diagnostics(store).total_placements);
    session.resizeTerminal(5, 4, 8, 16);

    // Independent logical offset: 8+1 = 9; at five columns this is row 1,
    // column 4. Full-screen and viewport tops coincide before any scrollback.
    const placement = store.placements[0].?;
    var anchor: c.GhosttyPointCoordinate = undefined;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_tracked_grid_ref_point(placement.anchor, c.GHOSTTY_POINT_TAG_SCREEN, &anchor));
    try std.testing.expectEqual(@as(u16, 4), anchor.x);
    try std.testing.expectEqual(@as(u32, 1), anchor.y);
    session.processVtBytes("\x1b[1;3H\x1b_Ga=p,i=7,p=2,c=2,r=2,x=1,y=0,w=1,h=1,X=3,Y=4,C=1,q=2\x1b\\");
    var shared_anchor: c.GhosttyPointCoordinate = undefined;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_tracked_grid_ref_point(store.placements[1].?.anchor, c.GHOSTTY_POINT_TAG_SCREEN, &shared_anchor));
    try std.testing.expectEqual(@as(u16, 2), shared_anchor.x);
    try std.testing.expectEqual(@as(u32, 0), shared_anchor.y);

    var renderer = try render.Renderer.init(std.testing.allocator);
    defer {
        renderer.gfx = null;
        renderer.deinit();
    }
    renderer.gfx = test_gfx.gfx;
    renderer.metrics.cell_w = 8;
    renderer.metrics.cell_h = 16;
    var pane = snapshotPane(session, 0, 64, 12);
    pane.leaf.rect.h = 64;
    pane.leaf.grid_y = 20;
    var peer_pane = snapshotPane(peer, 32, 32, 40);
    peer_pane.leaf.rect.h = 64;
    peer_pane.leaf.grid_y = 20;
    const panes = [_]render.VisiblePane{ pane, peer_pane };
    try renderer.buildFrameInstances(snapshotFrame(&panes));
    try std.testing.expectEqual(@as(usize, 3), renderer.image_draws.items.len);
    var quads: [3]bridge.CeQuadInstance = undefined;
    for (0..renderer.image_draws.items.len) |i| {
        const expected_image = renderer.frame_images.items[i];
        quads[i] = try expectSnapshotDraw(&renderer, i, expected_image);
    }
    // Manual oracle: x=12+4*8+3=47; y=20+1*16+4=40.
    // Clip [40,72) to pane [0,64), preserving the same source fraction.
    const first_quad = for (quads) |quad| {
        if (quad.x == 47) break quad;
    } else return error.MissingFirstQuad;
    const second_quad = for (quads) |quad| {
        if (quad.x == 31) break quad;
    } else return error.MissingSecondQuad;
    const peer_quad = for (quads) |quad| {
        if (quad.x == 43) break quad;
    } else return error.MissingPeerQuad;
    try std.testing.expectEqual(@as(f32, 47), first_quad.x);
    try std.testing.expectEqual(@as(f32, 40), first_quad.y);
    try std.testing.expectEqual(@as(f32, 16), first_quad.w);
    try std.testing.expectEqual(@as(f32, 24), first_quad.h);
    try std.testing.expectEqual(@as(f32, 0.5), first_quad.u0);
    try std.testing.expectEqual(@as(f32, 0), first_quad.v0);
    try std.testing.expectEqual(@as(f32, 1), first_quad.u1);
    try std.testing.expectEqual(@as(f32, 0.75), first_quad.v1);
    try std.testing.expectEqual(@as(f32, 31), second_quad.x);
    try std.testing.expectEqual(@as(f32, 24), second_quad.y);
    try std.testing.expectEqual(@as(f32, 16), second_quad.w);
    try std.testing.expectEqual(@as(f32, 32), second_quad.h);
    try std.testing.expectEqual(@as(f32, 0.5), second_quad.u0);
    try std.testing.expectEqual(@as(f32, 1), second_quad.u1);
    try std.testing.expectEqual(@as(f32, 0), second_quad.v0);
    try std.testing.expectEqual(@as(f32, 1), second_quad.v1);
    // Same image and placement IDs in a different session remain at its own
    // row zero while the first session has reflowed its anchor to row one.
    try std.testing.expectEqual(@as(f32, 43), peer_quad.x);
    try std.testing.expectEqual(@as(f32, 24), peer_quad.y);
    try std.testing.expectEqual(@as(f32, 16), peer_quad.w);
    try std.testing.expectEqual(@as(f32, 32), peer_quad.h);
    const peer_anchor = peer_store.placements[0].?.anchor;
    var peer_point: c.GhosttyPointCoordinate = undefined;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_tracked_grid_ref_point(peer_anchor, c.GHOSTTY_POINT_TAG_SCREEN, &peer_point));
    try std.testing.expectEqual(@as(u16, 0), peer_point.x);
    try std.testing.expectEqual(@as(u32, 0), peer_point.y);
    try submitSnapshot(&renderer);
    renderer.releaseFrameImages();

    // Nested pane: an 8-pixel inset is included in the supplied grid origin;
    // the first image is clipped on the pane's right and bottom edges.
    var nested = snapshotPane(session, 16, 48, 24);
    nested.leaf.rect.y = 16;
    nested.leaf.rect.h = 48;
    nested.leaf.grid_y = 24;
    const nested_panes = [_]render.VisiblePane{nested};
    try renderer.buildFrameInstances(snapshotFrame(&nested_panes));
    try std.testing.expectEqual(@as(usize, 2), renderer.image_draws.items.len);
    const nested_a = try expectSnapshotDraw(&renderer, 0, store.images[0].?);
    const nested_b = try expectSnapshotDraw(&renderer, 1, store.images[0].?);
    const nested_clipped = if (nested_a.x > 50) nested_a else nested_b;
    try std.testing.expectEqual(@as(f32, 59), nested_clipped.x);
    try std.testing.expectEqual(@as(f32, 44), nested_clipped.y);
    try std.testing.expectEqual(@as(f32, 5), nested_clipped.w);
    try std.testing.expectEqual(@as(f32, 20), nested_clipped.h);
    try std.testing.expectEqual(@as(f32, 0.5), nested_clipped.u0);
    try std.testing.expectEqual(@as(f32, 0.65625), nested_clipped.u1);
    try std.testing.expectEqual(@as(f32, 0.625), nested_clipped.v1);
    renderer.releaseFrameImages();

    // Maximization removes pane inset and expands the viewport; the same
    // tracked cells now produce unclipped quads at the new expected origin.
    var maximized = snapshotPane(session, 0, 64, 0);
    maximized.leaf.rect.h = 64;
    const maximized_panes = [_]render.VisiblePane{maximized};
    try renderer.buildFrameInstances(snapshotFrame(&maximized_panes));
    try std.testing.expectEqual(@as(usize, 2), renderer.image_draws.items.len);
    const max_a = try expectSnapshotDraw(&renderer, 0, store.images[0].?);
    const max_b = try expectSnapshotDraw(&renderer, 1, store.images[0].?);
    const max_first = if (max_a.x == 35) max_a else max_b;
    const max_second = if (max_a.x == 19) max_a else max_b;
    try std.testing.expectEqual(@as(f32, 35), max_first.x);
    try std.testing.expectEqual(@as(f32, 20), max_first.y);
    try std.testing.expectEqual(@as(f32, 16), max_first.w);
    try std.testing.expectEqual(@as(f32, 32), max_first.h);
    try std.testing.expectEqual(@as(f32, 19), max_second.x);
    try std.testing.expectEqual(@as(f32, 4), max_second.y);
    try std.testing.expectEqual(@as(f32, 16), max_second.w);
    try std.testing.expectEqual(@as(f32, 32), max_second.h);
    renderer.releaseFrameImages();

    // Image ownership is shared but placement visibility follows the owning
    // primary/alternate screen and resumes when primary is restored.
    session.processVtBytes("\x1b[?1049h");
    try renderer.buildFrameInstances(snapshotFrame(&panes));
    try std.testing.expectEqual(@as(usize, 1), renderer.image_draws.items.len);
    _ = try expectSnapshotDraw(&renderer, 0, peer_store.images[0].?);
    renderer.releaseFrameImages();
    session.processVtBytes("\x1b[?1049l");
    try renderer.buildFrameInstances(snapshotFrame(&panes));
    try std.testing.expectEqual(@as(usize, 3), renderer.image_draws.items.len);
    renderer.releaseFrameImages();
}

test "Kitty frame snapshot captures rollback at both GPU failure stages" {
    const test_gfx = try ReplyTestGfx.create();
    defer test_gfx.destroy();
    var pty: conpty.PtySession = undefined;
    const session = try replyTransportSession(1, &pty, 128);
    defer destroyReplyTransportSession(session, &pty);
    var renderer = try render.Renderer.init(std.testing.allocator);
    defer {
        renderer.gfx = null;
        renderer.deinit();
    }
    renderer.gfx = test_gfx.gfx;
    renderer.metrics.cell_w = 8;
    renderer.metrics.cell_h = 16;
    session.render_cache.cursor_visible = false;
    const panes = [_]render.VisiblePane{snapshotPane(session, 0, 64, 0)};
    const frame = snapshotFrame(&panes);
    const store = session.graphics_store.?;
    session.processVtBytes(layered_image ++ "\x1b_Ga=T,i=5,p=8,q=2,z=-1,c=1,r=1,C=1,s=1,v=1;/4AAQA==\x1b\\");
    const old = store.images[replyTestSlot(store, 7).?].?;
    const peer = store.images[replyTestSlot(store, 5).?].?;
    try renderer.buildFrameInstances(frame);
    try std.testing.expectEqual(@as(usize, 4), renderer.image_draws.items.len);
    var expected_quads: [4]bridge.CeQuadInstance = undefined;
    // Equal z in the middle layer: lower image ID goes first.
    const ordered = [_]*graphics.Image{ old, peer, old, old };
    for (ordered, 0..) |image, i| expected_quads[i] = try expectSnapshotDraw(&renderer, i, image);
    renderer.releaseFrameImages();
    const baseline = graphics.diagnostics(store);

    for ([_]u32{ 1, 2, 1, 2 }) |stage| {
        session.processVtBytes("\x1b_Ga=T,i=7,p=4,z=7,C=1,s=2,v=1;/4AAQP+AAEA=\x1b\\");
        try std.testing.expect(store.images[0].?.previous == old);
        bridge.ce_gfx_fail_next_test_image(test_gfx.gfx, stage);
        try renderer.buildFrameInstances(frame);
        try std.testing.expect(store.images[0].? == old);
        try std.testing.expectEqual(@as(usize, 4), renderer.image_draws.items.len);
        for (ordered, 0..) |image, i| {
            try std.testing.expectEqualDeep(expected_quads[i], try expectSnapshotDraw(&renderer, i, image));
        }
        try expectGraphicsUsage(baseline, store);
        session.settleGraphicsReplies(test_gfx.gfx);
        try expectReplyBytes(&pty, "\x1b_Gi=7,p=4;ENOSPC\x1b\\");
        try submitSnapshot(&renderer);
        renderer.releaseFrameImages();
        try std.testing.expectEqual(@as(u32, 1), old.refs.load(.acquire));
        try expectGraphicsUsage(baseline, store);
    }
}

const SnapshotMutation = struct {
    fn mutate(_: *render.Renderer, session: *Session) !void {
        session.processVtBytes("\x1b_Ga=p,i=7,p=2,q=2,z=5,C=1\x1b\\" ++
            "\x1b_Ga=d,d=i,i=7,p=3,q=2\x1b\\" ++
            "\x1b_Ga=d,d=I,i=7,q=2\x1b\\" ++
            "\x1b_Ga=t,i=8,q=2,s=1,v=1;/4AAQA==\x1b\\" ++
            "\x1bc" ++
            "\x1b_Ga=T,i=9,p=1,q=2,c=1,r=1,C=1,s=1,v=1;/4AAQA==\x1b\\");
    }

    fn abort(r: *render.Renderer, session: *Session) !void {
        try mutate(r, session);
        return error.TestFrameAborted;
    }
};

test "Kitty frame snapshot retains views after deletion reset and reuse and cleans up failed frames" {
    const test_gfx = try ReplyTestGfx.create();
    defer test_gfx.destroy();
    var pty: conpty.PtySession = undefined;
    const session = try replyTransportSession(1, &pty, 128);
    defer destroyReplyTransportSession(session, &pty);
    var renderer = try render.Renderer.init(std.testing.allocator);
    defer {
        renderer.gfx = null;
        renderer.deinit();
    }
    renderer.gfx = test_gfx.gfx;
    renderer.metrics.cell_w = 8;
    renderer.metrics.cell_h = 16;
    const panes = [_]render.VisiblePane{snapshotPane(session, 0, 64, 0)};
    var frame = snapshotFrame(&panes);
    const store = session.graphics_store.?;
    const empty = graphics.diagnostics(store);

    session.processVtBytes(layered_image);
    const old = store.images[0].?;
    frame.test_after_first_image_layer = SnapshotMutation.mutate;
    try renderer.buildFrameInstances(frame);
    try std.testing.expectEqual(@as(?usize, 0), replyTestSlot(store, 9));
    try std.testing.expectEqual(@as(usize, 3), renderer.image_draws.items.len);
    for (0..3) |i| _ = try expectSnapshotDraw(&renderer, i, old);
    try std.testing.expectEqual(@as(u32, 3), old.refs.load(.acquire));
    try submitSnapshot(&renderer);
    renderer.releaseFrameImages();

    frame.test_after_first_image_layer = null;
    try renderer.buildFrameInstances(frame);
    try std.testing.expectEqual(@as(usize, 1), renderer.image_draws.items.len);
    _ = try expectSnapshotDraw(&renderer, 0, store.images[0].?);
    renderer.releaseFrameImages();
    store.clear();
    try expectGraphicsUsage(empty, store);

    session.processVtBytes(layered_image);
    frame.test_after_first_image_layer = SnapshotMutation.abort;
    try std.testing.expectError(error.TestFrameAborted, renderer.buildFrameInstances(frame));
    try std.testing.expectEqual(@as(usize, 0), renderer.frame_images.items.len);
    try std.testing.expectEqual(@as(usize, 0), renderer.image_draws.items.len);
    renderer.releaseFrameImages(); // The caller's cleanup is safe after error unwinding.
    store.clear();
    try expectGraphicsUsage(empty, store);
}

test "Kitty placement updates validate against both replacement outcomes" {
    const test_gfx = try ReplyTestGfx.create();
    defer test_gfx.destroy();
    const small = "\x1b_Ga=T,i=7,p=4,C=1,s=1,v=1;/4AAQA==\x1b\\";
    const large = "\x1b_Ga=T,i=7,p=4,C=1,s=2,v=1;/4AAQP+AAEA=\x1b\\";
    const bad = "\x1b_Ga=p,i=7,p=4,x=1,C=1\x1b\\";
    const good = "\x1b[2;3H\x1b_Ga=p,i=7,p=4,w=1,h=1,X=2,Y=1,c=3,r=2,z=-4,C=1\x1b\\";
    for ([_]u32{ 1, 2, 0 }, [_]bool{ true, false, true }) |failure, grows| {
        var pty: conpty.PtySession = undefined;
        const session = try replyTransportSession(1, &pty, 128);
        defer destroyReplyTransportSession(session, &pty);
        const store = session.graphics_store.?;
        session.processVtBytes(if (grows) small else large);
        session.settleGraphicsReplies(test_gfx.gfx);
        try expectReplyBytes(&pty, "\x1b_Gi=7,p=4;OK\x1b\\");
        const slot = replyTestSlot(store, 7).?;
        const old = store.images[slot].?;
        try std.testing.expect(old.texture(test_gfx.gfx) != null);
        var expected_usage = graphics.diagnostics(store);

        session.processVtBytes(if (grows) large else small);
        const replacement = store.images[slot].?;
        const provisional = store.placements;
        const fallback = store.rollback_placements;
        const pending_usage = graphics.diagnostics(store);
        session.processVtBytes(bad);
        try std.testing.expectEqualDeep(provisional, store.placements);
        try std.testing.expectEqualDeep(fallback, store.rollback_placements);
        try expectGraphicsUsage(pending_usage, store);
        try std.testing.expectEqual(@as(usize, 2), store.reply_len);
        try std.testing.expect(store.nextReadyReply() == null);

        session.processVtBytes(good);
        const expected = store.placements;
        const placed = expected[0].?;
        try std.testing.expect(placed.anchor != provisional[0].?.anchor and placed.anchor != fallback[0].?.anchor);
        try std.testing.expectEqual(@as(u32, 2), placed.meta.cell_off_x);
        try std.testing.expectEqual(@as(u32, 3), placed.meta.cols);
        try std.testing.expectEqual(@as(i32, -4), placed.meta.z_index);
        if (failure != 0) bridge.ce_gfx_fail_next_test_image(test_gfx.gfx, failure);
        session.settleGraphicsReplies(test_gfx.gfx);

        try std.testing.expect(store.images[slot].? == (if (failure == 0) replacement else old));
        try std.testing.expectEqualDeep(expected, store.placements);
        const geometry = store.placementGeometry(slot, placed.meta, null).?;
        try std.testing.expectEqual(@as(u32, 1), geometry.src_w);
        try std.testing.expectEqual(@as(u32, 24), geometry.dst_w);
        if (failure == 0) {
            expected_usage.process_cpu_bytes += 4;
            expected_usage.process_gpu_bytes += 4;
        }
        try expectGraphicsUsage(expected_usage, store);
        try std.testing.expectEqual(@as(usize, 0), store.reply_len);
        try expectReplyBytes(&pty, if (failure == 0)
            "\x1b_Gi=7,p=4;OK\x1b\\\x1b_Gi=7,p=4;EINVAL\x1b\\\x1b_Gi=7,p=4;OK\x1b\\"
        else
            "\x1b_Gi=7,p=4;ENOSPC\x1b\\\x1b_Gi=7,p=4;EINVAL\x1b\\\x1b_Gi=7,p=4;OK\x1b\\");
    }
}

test "Kitty uppercase deletion reclaims only the unreferenced replacement outcome" {
    const test_gfx = try ReplyTestGfx.create();
    defer test_gfx.destroy();
    const del_candidate = "\x1b_Ga=d,d=I,i=7,p=9,q=2\x1b\\";
    const del_fallback = "\x1b_Ga=d,d=I,i=7,p=4,q=2\x1b\\";
    const place_two = "\x1b_Ga=p,i=7,p=5,q=2,C=1\x1b\\\x1b_Ga=p,i=7,p=6,q=2,C=1\x1b\\";
    const hide_fallback = "\x1b_Ga=d,d=i,i=7,p=4,q=2\x1b\\";
    const Scenario = struct {
        commands: []const u8,
        failure: u32 = 0,
        clear: bool = false,
        placements: ?usize = null,
        alternate: bool = false,
    };
    for ([_]Scenario{
        .{ .commands = del_candidate },
        .{ .commands = del_fallback, .failure = 2 },
        .{ .commands = del_fallback ++ place_two, .failure = 1, .placements = 2 },
        .{ .commands = del_candidate ++ place_two, .placements = 2 },
        .{ .commands = "\x1b_Ga=d,d=i,i=7,p=9,q=2\x1b\\", .placements = 0 },
        .{ .commands = del_candidate ++ hide_fallback, .failure = 2, .placements = 0 },
        .{ .commands = del_candidate, .clear = true },
        .{ .commands = "\x1b_Ga=d,d=A,q=2\x1b\\", .alternate = true },
    }) |scenario| {
        var pty: conpty.PtySession = undefined;
        const session = try replyTransportSession(1, &pty, 128);
        defer destroyReplyTransportSession(session, &pty);
        const store = session.graphics_store.?;
        const empty = graphics.diagnostics(store);
        session.processVtBytes("\x1b_Ga=T,i=7,p=4,q=2,C=1,s=1,v=1;/4AAQA==\x1b\\");
        const slot = replyTestSlot(store, 7).?;
        const old = store.images[slot].?;
        try std.testing.expect(old.texture(test_gfx.gfx) != null);
        const single = graphics.diagnostics(store);
        if (scenario.alternate) session.processVtBytes("\x1b[?1049h");
        session.processVtBytes("\x1b_Ga=T,i=7,p=9,C=1,s=1,v=1;/4AAQA==\x1b\\");
        const candidate = store.images[slot].?;
        session.processVtBytes(scenario.commands);
        try std.testing.expect(store.images[slot].? == candidate and candidate.previous == old);
        try std.testing.expectEqual(@as(usize, 1), store.reply_len);
        try std.testing.expect(store.nextReadyReply() == null);
        if (scenario.failure != 0) bridge.ce_gfx_fail_next_test_image(test_gfx.gfx, scenario.failure);
        if (scenario.clear) store.clear() else store.resolvePending(test_gfx.gfx);

        if (scenario.placements) |count| {
            try std.testing.expect(store.images[slot].? == (if (scenario.failure == 0) candidate else old));
            try std.testing.expect(store.images[slot].?.previous == null and store.images[slot].?.view != null);
            var expected = single;
            expected.total_placements = count;
            try expectGraphicsUsage(expected, store);
            for (store.placements) |entry| if (entry) |pl| {
                try std.testing.expect(pl.image_slot == slot and (pl.key == 5 or pl.key == 6));
            };
        } else {
            try std.testing.expect(replyTestSlot(store, 7) == null);
            try expectGraphicsUsage(empty, store);
            // Reuse the slot while the replacement outcome still awaits delivery.
            session.processVtBytes("\x1b_Ga=T,i=8,p=9,q=2,C=1,s=1,v=1;/4AAQA==\x1b\\");
            try std.testing.expectEqual(@as(?usize, slot), replyTestSlot(store, 8));
            try std.testing.expect(store.images[slot].?.previous == null);
        }
        session.settleGraphicsReplies(test_gfx.gfx);
        try expectReplyBytes(&pty, if (scenario.failure == 0) "\x1b_Gi=7,p=9;OK\x1b\\" else "\x1b_Gi=7,p=9;ENOSPC\x1b\\");
        try std.testing.expectEqual(@as(usize, 0), store.reply_len);
        store.clear();
        try expectGraphicsUsage(empty, store);
    }
}

test "Kitty continuation quiet mode survives to immediate and deferred PTY replies" {
    const test_gfx = try ReplyTestGfx.create();
    defer test_gfx.destroy();
    const first = "\x1b_Ga=T,i=7,p=4,C=1,s=3,v=1,m=1;AAAA\x1b\\";
    const middle_quiet = "\x1b_Gm=1,q=2;AAAA\x1b\\";
    const middle_errors = "\x1b_Gm=1,q=1;AAAA\x1b\\";
    const final = "\x1b_Gm=0;AAAAAAAA\x1b\\";
    const place = "\x1b_Ga=p,i=7,p=4,C=1\x1b\\";
    const ok = "\x1b_Gi=7,p=4;OK\x1b\\";
    const no_space = "\x1b_Gi=7,p=4;ENOSPC\x1b\\";
    const Scenario = struct { middle: []const u8, last: []const u8 = final, failure: u32 = 0, expected: []const u8 = ok };
    for ([_]Scenario{
        .{ .middle = middle_quiet },
        .{ .middle = middle_quiet, .failure = 1 },
        .{ .middle = middle_errors },
        .{ .middle = middle_errors, .failure = 2, .expected = no_space ++ ok },
        .{ .middle = middle_quiet, .last = "\x1b_Gm=0,q=1;AAAAAAAA\x1b\\", .failure = 1, .expected = no_space ++ ok },
        .{ .middle = middle_errors, .last = "\x1b_Gm=0,q=2;AAAAAAAA\x1b\\", .failure = 2 },
        .{ .middle = middle_quiet, .last = "\x1b_Gm=0,q=0;AAAAAAAA\x1b\\", .failure = 1 },
    }) |scenario| {
        var pty: conpty.PtySession = undefined;
        const session = try replyTransportSession(1, &pty, 128);
        defer destroyReplyTransportSession(session, &pty);
        const store = session.graphics_store.?;
        const empty = graphics.diagnostics(store);
        session.processVtBytes("\x1b_Ga=T,i=7,p=4,q=2,C=1,s=3,v=1;AAAAAAAAAAAAAAAA\x1b\\");
        const slot = replyTestSlot(store, 7).?;
        const old = store.images[slot].?;
        try std.testing.expect(old.texture(test_gfx.gfx) != null);
        const before = graphics.diagnostics(store);
        session.processVtBytes(first);
        session.processVtBytes(scenario.middle);
        session.processVtBytes(scenario.last);
        try std.testing.expect(store.images[slot].?.previous == old);
        session.processVtBytes(place);
        if (scenario.failure != 0) bridge.ce_gfx_fail_next_test_image(test_gfx.gfx, scenario.failure);
        session.settleGraphicsReplies(test_gfx.gfx);
        try expectReplyBytes(&pty, scenario.expected);
        try expectGraphicsUsage(before, store);
        try std.testing.expectEqual(@as(usize, 0), store.reply_len);

        // An accepted final chunk with invalid decoded length still replies
        // using the transmission ID and effective quiet mode.
        const short_final = "\x1b_Gm=0;AAAA\x1b\\";
        session.processVtBytes(first ++ middle_quiet ++ short_final ++ first ++ middle_errors ++ short_final);
        session.settleGraphicsReplies(test_gfx.gfx);
        try expectReplyBytes(&pty, "\x1b_Gi=7,p=4;EINVAL\x1b\\");
        try expectGraphicsUsage(before, store);

        // A valid chunked fresh upload is acknowledged immediately when
        // unquiet, so this also exercises quiet propagation before deferral.
        session.processVtBytes("\x1b_Ga=t,i=9,s=3,v=1,m=1;AAAA\x1b\\" ++ middle_quiet ++ final);
        try std.testing.expect(replyTestSlot(store, 9) != null);
        try std.testing.expectEqual(@as(usize, 0), store.reply_len);
        session.settleGraphicsReplies(test_gfx.gfx);
        try expectReplyBytes(&pty, "");

        // A rejected continuation cancels the transfer and drops its quiet
        // mode. The next unquiet command must get its own reply.
        session.processVtBytes(first ++ middle_quiet ++ "\x1b_Gm=1;AA==\x1b\\" ++
            "\x1b_Ga=t,i=8,s=1,v=1;/4AAQA==\x1b\\");
        session.settleGraphicsReplies(test_gfx.gfx);
        try expectReplyBytes(&pty, "\x1b_Gi=8;OK\x1b\\");
        store.clear();
        try expectGraphicsUsage(empty, store);
    }
}

test "Kitty acknowledgement transport orders same-key replies in one VT batch" {
    const test_gfx = try ReplyTestGfx.create();
    defer test_gfx.destroy();
    for ([_]u32{ 0, 2 }) |failure| {
        var pty: conpty.PtySession = undefined;
        const session = try replyTransportSession(1, &pty, 128);
        defer destroyReplyTransportSession(session, &pty);
        session.processVtBytes("\x1b_Ga=t,i=7,s=1,v=1;/4AAQA==\x1b\\");
        session.settleGraphicsReplies(test_gfx.gfx);
        var buffer: [128]u8 = undefined;
        const fresh = pty.in_queue.popWait(&buffer);
        try std.testing.expectEqualStrings("\x1b_Gi=7;OK\x1b\\", buffer[0..fresh]);

        const replace = "\x1b_Ga=T,i=7,p=4,z=-1,C=1,s=1,v=1;/4AAQA==\x1b\\";
        const rejected = "\x1b_Ga=T,i=7,p=4,z=3,C=1,s=1,v=1;/4AAQA==\x1b\\";
        session.processVtBytes(replace ++ rejected);
        const store = session.graphics_store.?;
        try std.testing.expectEqual(@as(usize, 2), store.reply_len);
        try std.testing.expect(store.nextReadyReply() == null);
        try std.testing.expectEqual(@as(usize, 0), pty.in_queue.len);
        try std.testing.expectEqual(@as(i32, -1), store.replies[0].response.meta.z_index);
        try std.testing.expectEqual(@as(i32, 3), store.replies[1].response.meta.z_index);
        try std.testing.expectEqualStrings("ENOSPC", store.replies[1].response.result);
        if (failure != 0) bridge.ce_gfx_fail_next_test_image(test_gfx.gfx, failure);
        session.settleGraphicsReplies(test_gfx.gfx);
        const expected = if (failure == 0)
            "\x1b_Gi=7,p=4;OK\x1b\\\x1b_Gi=7,p=4;ENOSPC\x1b\\"
        else
            "\x1b_Gi=7,p=4;ENOSPC\x1b\\\x1b_Gi=7,p=4;ENOSPC\x1b\\";
        try std.testing.expectEqual(expected.len, pty.in_queue.len);
        const delivered = pty.in_queue.popWait(&buffer);
        try std.testing.expectEqualStrings(expected, buffer[0..delivered]);
        session.settleGraphicsReplies(test_gfx.gfx);
        try std.testing.expectEqual(@as(usize, 0), pty.in_queue.len);
    }
}

test "Kitty acknowledgement transport skips quiet replies and isolates blocked sessions" {
    const test_gfx = try ReplyTestGfx.create();
    defer test_gfx.destroy();
    var blocked_pty: conpty.PtySession = undefined;
    const blocked = try replyTransportSession(1, &blocked_pty, 32);
    defer destroyReplyTransportSession(blocked, &blocked_pty);
    var open_pty: conpty.PtySession = undefined;
    const open = try replyTransportSession(2, &open_pty, 128);
    defer destroyReplyTransportSession(open, &open_pty);
    try std.testing.expect(blocked_pty.writeInput("ordinary bytes filling the queue"));
    const fresh = "\x1b_Ga=t,i=7,q=2,s=1,v=1;/4AAQA==\x1b\\";
    const quiet_replacement = "\x1b_Ga=T,i=7,p=4,q=2,C=1,s=1,v=1;/4AAQA==\x1b\\";
    const quiet_success = "\x1b_Ga=T,i=7,p=4,q=1,C=1,s=1,v=1;/4AAQA==\x1b\\";
    const rejection = "\x1b_Ga=T,i=7,p=4,C=1,s=1,v=1;/4AAQA==\x1b\\";
    const place_quiet = "\x1b_Ga=p,i=7,p=4,q=1,C=1\x1b\\";
    blocked.processVtBytes(fresh ++ quiet_replacement ++ place_quiet ++ rejection);
    open.processVtBytes(fresh ++ quiet_success ++ rejection);
    try std.testing.expectEqual(@as(usize, 1), blocked.graphics_store.?.reply_len);
    try std.testing.expect(blocked.graphics_store.?.nextReadyReply() != null);
    try std.testing.expect(open.graphics_store.?.nextReadyReply() == null);
    blocked.settleGraphicsReplies(test_gfx.gfx);
    open.settleGraphicsReplies(test_gfx.gfx);
    try std.testing.expectEqual(@as(usize, 1), blocked.graphics_store.?.reply_len);
    try std.testing.expectEqual(@as(usize, 32), blocked_pty.in_queue.len);
    const expected = "\x1b_Gi=7,p=4;ENOSPC\x1b\\";
    try std.testing.expectEqual(expected.len, open_pty.in_queue.len);
    var bytes: [128]u8 = undefined;
    const len = open_pty.in_queue.popWait(&bytes);
    try std.testing.expectEqualStrings(expected, bytes[0..len]);
    try std.testing.expectEqual(@as(usize, 0), open.graphics_store.?.reply_len);
    // Closing the blocked session abandons its undeliverable response.
}

const ReplyBatchWorker = struct {
    session: *Session,
    bytes: []const u8,
    fn run(self: *@This()) void {
        self.session.processVtBytes(self.bytes);
    }
};

test "Kitty acknowledgement transport pauses and resumes a full VT batch" {
    const test_gfx = try ReplyTestGfx.create();
    defer test_gfx.destroy();
    var pty: conpty.PtySession = undefined;
    const session = try replyTransportSession(1, &pty, 2048);
    defer destroyReplyTransportSession(session, &pty);
    session.hwnd = test_gfx.hwnd;
    session.processVtBytes("\x1b_Ga=t,i=7,q=2,s=1,v=1;/4AAQA==\x1b\\" ++
        "\x1b_Ga=t,i=8,q=2,s=1,v=1;/4AAQA==\x1b\\");
    session.wake_pending.store(false, .release);

    var batch: [2048]u8 = undefined;
    var stream = std.Io.Writer.fixed(&batch);
    const cmd7 = "\x1b_Ga=T,i=7,p=4,C=1,s=1,v=1;/4AAQA==\x1b\\";
    const cmd8 = "\x1b_Ga=T,i=8,p=4,C=1,s=1,v=1;/4AAQA==\x1b\\";
    const cmd9 = "\x1b_Ga=t,i=9,s=1,v=1;/4AAQA==\x1b\\";
    try stream.writeAll(cmd7 ++ cmd8);
    const store = session.graphics_store.?;
    for (2..store.replies.len) |_| try stream.writeAll(cmd7);
    try stream.writeAll(cmd9 ++ "plain tail");
    var driver: ReplyBatchWorker = .{ .session = session, .bytes = stream.buffered() };
    try session.startRawCapture(10_000_000);
    session.vt_thread = try @import("platform/thread.zig").Thread.spawn(ReplyBatchWorker.run, &driver);

    // The worker posts a wake before releasing the session mutex to wait.
    try expectReplyWorkerWake(session);
    {
        session.mutex.lock();
        defer session.mutex.unlock();
        try std.testing.expectEqual(store.replies.len, store.reply_len);
        try std.testing.expect(replyTestSlot(store, 9) == null);
        try std.testing.expect(store.images[replyTestSlot(store, 7).?].?.previous != null);
        try std.testing.expect(store.images[replyTestSlot(store, 8).?].?.previous != null);
        try std.testing.expectEqual(@as(usize, 0), pty.in_queue.len);
    }
    // A UI resize during reply backpressure must be recorded between the
    // consumed prefix and unread tail, rather than after the entire read.
    session.resizeTerminal(60, 12, 9, 18);
    session.settleGraphicsReplies(test_gfx.gfx);
    session.vt_thread.?.join();
    session.vt_thread = null;
    session.stopRawCapture();
    const captured = try session.raw_capture.?.serialize(std.testing.allocator);
    defer std.testing.allocator.free(captured);
    var view = try @import("diagnostics/capture.zig").parse(captured);
    var offset: usize = 0;
    var resize_at: ?usize = null;
    while (view.next()) |record| {
        if (record.is_resize) {
            resize_at = offset;
        } else {
            try std.testing.expectEqualSlices(u8, stream.buffered()[offset..][0..record.bytes.len], record.bytes);
            offset += record.bytes.len;
        }
    }
    try std.testing.expectEqual(stream.buffered().len, offset);
    try std.testing.expect(resize_at != null and resize_at.? > 0 and resize_at.? < offset);
    try std.testing.expect(replyTestSlot(store, 9) != null);
    session.settleGraphicsReplies(test_gfx.gfx);

    var expected_buf: [2048]u8 = undefined;
    var expected = std.Io.Writer.fixed(&expected_buf);
    try expected.writeAll("\x1b_Gi=7,p=4;OK\x1b\\\x1b_Gi=8,p=4;OK\x1b\\");
    for (2..store.replies.len) |_| try expected.writeAll("\x1b_Gi=7,p=4;ENOSPC\x1b\\");
    try expected.writeAll("\x1b_Gi=9;OK\x1b\\");
    try std.testing.expectEqual(expected.buffered().len, pty.in_queue.len);
    var delivered_buf: [2048]u8 = undefined;
    const delivered = pty.in_queue.popWait(&delivered_buf);
    try std.testing.expectEqualStrings(expected.buffered(), delivered_buf[0..delivered]);
    try std.testing.expectEqual(@as(usize, 0), store.reply_len);

    // Leave another worker paused at capacity. Session destruction must wake
    // and join it without waiting for any of these replies to be delivered.
    session.wake_pending.store(false, .release);
    session.vt_thread = try @import("platform/thread.zig").Thread.spawn(ReplyBatchWorker.run, &driver);
    try expectReplyWorkerWake(session);
    session.mutex.lock();
    const full = !store.replyCapacityAvailable();
    session.mutex.unlock();
    try std.testing.expect(full);
}

test "command indicator geometry uses distinct shapes, theme colors, and pane padding" {
    var cfg = schema.Config.initDefault();
    cfg.shell_integration_enabled = true;
    cfg.shell_integration_indicators = true;
    var session = try Session.initWithId(std.testing.allocator, 940, cfg, 40, 8, 9, 18, "test", null);
    defer session.deinit();
    session.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07ok\x1b]133;D;0\x07");

    var renderer = try render.Renderer.init(std.testing.allocator);
    defer renderer.deinit();
    const pane: layout.RectI = .{ .x = 20, .y = 20, .w = 180, .h = 160 };
    const count = try renderer.prepareCommandIndicators(session, &cfg, pane, 28, 28, 18, 96);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(usize, 5), renderer.instances.items.len);
    const success_geometry = render.commandMarkerGeometry(.success, 0, 0, 1);
    const running_geometry = render.commandMarkerGeometry(.running, 0, 0, 1);
    const failure_geometry = render.commandMarkerGeometry(.failure, 0, 0, 1);
    const unknown_geometry = render.commandMarkerGeometry(.unknown, 0, 0, 1);
    try std.testing.expectEqual(@as(usize, 5), success_geometry.len);
    try std.testing.expectEqual(@as(usize, 8), running_geometry.len);
    try std.testing.expectEqual(@as(usize, 9), failure_geometry.len);
    try std.testing.expectEqual(@as(usize, 1), unknown_geometry.len);
    for (renderer.instances.items) |instance| {
        try std.testing.expect(instance.x >= @as(f32, @floatFromInt(pane.x)));
        try std.testing.expect(instance.y >= @as(f32, @floatFromInt(pane.y)));
        try std.testing.expect(instance.x + instance.w <= @as(f32, @floatFromInt(pane.x + pane.w)));
        try std.testing.expect(instance.y + instance.h <= @as(f32, @floatFromInt(pane.y + pane.h)));
        try std.testing.expect(instance.x + instance.w < 28);
        try std.testing.expectEqual(cfg.palette[2].toRgbaU32(255), instance.color_rgba);
    }

    renderer.instances.clearRetainingCapacity();
    session.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07");
    try std.testing.expectEqual(@as(usize, 2), try renderer.prepareCommandIndicators(session, &cfg, pane, 28, 28, 18, 96));
    var running_quads: usize = 0;
    for (renderer.instances.items) |instance| {
        if (instance.color_rgba == cfg.palette[3].toRgbaU32(255)) running_quads += 1;
    }
    try std.testing.expectEqual(@as(usize, 8), running_quads);

    renderer.instances.clearRetainingCapacity();
    session.processVtBytes("\x1b]133;A\x07"); // A new prompt interrupts the running record.
    try std.testing.expectEqual(@as(usize, 2), try renderer.prepareCommandIndicators(session, &cfg, pane, 28, 28, 18, 96));
    var unknown_quads: usize = 0;
    for (renderer.instances.items) |instance| {
        if (instance.color_rgba == cfg.foreground_color.toRgbaU32(255)) unknown_quads += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), unknown_quads);

    renderer.instances.clearRetainingCapacity();
    try std.testing.expectEqual(@as(usize, 0), try renderer.prepareCommandIndicators(session, &cfg, pane, 25, 28, 18, 96));
    try std.testing.expectEqual(@as(usize, 0), renderer.instances.items.len);

    cfg.shell_integration_indicators = false;
    try std.testing.expectEqual(@as(usize, 0), try renderer.prepareCommandIndicators(session, &cfg, pane, 28, 28, 18, 96));
    cfg.shell_integration_indicators = true;
    session.cfg.shell_integration_enabled = false;
    try std.testing.expectEqual(@as(usize, 0), try renderer.prepareCommandIndicators(session, &cfg, pane, 28, 28, 18, 96));
    session.cfg.shell_integration_enabled = true;
    session.processVtBytes("\x1b[?1049halt screen");
    try std.testing.expectEqual(@as(usize, 0), try renderer.prepareCommandIndicators(session, &cfg, pane, 28, 28, 18, 96));
    session.processVtBytes("\x1b[?1049l\x1bc");
    try std.testing.expectEqual(@as(usize, 0), try renderer.prepareCommandIndicators(session, &cfg, pane, 28, 28, 18, 96));
}

test "command indicators track scrollback reflow, stale references, and independent panes" {
    var cfg = schema.Config.initDefault();
    cfg.shell_integration_enabled = true;
    cfg.shell_integration_indicators = true;
    var first = try Session.initWithId(std.testing.allocator, 942, cfg, 32, 6, 9, 18, "first", null);
    defer first.deinit();
    var second = try Session.initWithId(std.testing.allocator, 943, cfg, 32, 6, 9, 18, "second", null);
    defer second.deinit();

    first.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07long output begins\r\n");
    for (0..20) |_| first.processVtBytes("scroll line that wraps across terminal\r\n");
    first.processVtBytes("\x1b]133;D;0\x07");
    second.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07peer\x1b]133;D;5\x07");

    var renderer = try render.Renderer.init(std.testing.allocator);
    defer renderer.deinit();
    const first_pane: layout.RectI = .{ .x = 10, .y = 10, .w = 160, .h = 120 };
    const second_pane: layout.RectI = .{ .x = 180, .y = 10, .w = 160, .h = 120 };
    try std.testing.expectEqual(@as(usize, 0), try renderer.prepareCommandIndicators(first, &cfg, first_pane, 18, 18, 18, 96));

    first.scrollViewportTop();
    try std.testing.expectEqual(@as(usize, 1), try renderer.prepareCommandIndicators(first, &cfg, first_pane, 18, 18, 18, 96));
    const first_x = renderer.instances.items[0].x;
    renderer.instances.clearRetainingCapacity();
    first.resizeTerminal(24, 6, 9, 18);
    try std.testing.expectEqual(@as(usize, 1), try renderer.prepareCommandIndicators(first, &cfg, first_pane, 18, 18, 18, 96));
    try std.testing.expectEqual(first_x, renderer.instances.items[0].x);
    for (renderer.instances.items) |instance| {
        try std.testing.expect(instance.x >= @as(f32, @floatFromInt(first_pane.x)));
        try std.testing.expect(instance.x + instance.w <= @as(f32, @floatFromInt(first_pane.x + first_pane.w)));
    }

    renderer.instances.clearRetainingCapacity();
    try std.testing.expectEqual(@as(usize, 1), try renderer.prepareCommandIndicators(second, &cfg, second_pane, 192, 18, 18, 144));
    try std.testing.expectEqual(cfg.palette[1].toRgbaU32(255), renderer.instances.items[0].color_rgba);
    for (renderer.instances.items) |instance| {
        try std.testing.expect(instance.x >= @as(f32, @floatFromInt(second_pane.x)));
        try std.testing.expect(instance.x + instance.w <= @as(f32, @floatFromInt(second_pane.x + second_pane.w)));
    }

    first.mutex.lock();
    const record = &first.commands.?.records[0];
    if (record.prompt) |reference| c.ghostty_tracked_grid_ref_free(reference);
    if (record.command_start) |reference| c.ghostty_tracked_grid_ref_free(reference);
    record.prompt = null;
    record.command_start = null;
    first.mutex.unlock();
    renderer.instances.clearRetainingCapacity();
    try std.testing.expectEqual(@as(usize, 0), try renderer.prepareCommandIndicators(first, &cfg, first_pane, 18, 18, 18, 96));
    try std.testing.expectEqual(@as(usize, 0), renderer.instances.items.len);
}

test "command indicators coexist with a submitted graphics frame" {
    const test_gfx = try ReplyTestGfx.create();
    defer test_gfx.destroy();
    var cfg = schema.Config.initDefault();
    cfg.graphics_enabled = true;
    cfg.shell_integration_enabled = true;
    cfg.shell_integration_indicators = true;
    var session = try Session.initWithId(std.testing.allocator, 944, cfg, 8, 4, 8, 16, "test", null);
    defer session.stopAndDestroy();
    session.graphics_store = try replyTestStore(session.term);
    session.render_cache.cursor_visible = false;
    session.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07");
    session.processVtBytes("\x1b_Ga=T,f=32,i=7,s=2,v=1,p=1,x=1,y=0,w=1,h=1,c=2,r=2,X=3,Y=4,C=1,q=2;/4AAQP+AAEA=\x1b\\");
    session.processVtBytes("\x1b]133;D;0\x07");

    var renderer = try render.Renderer.init(std.testing.allocator);
    defer {
        renderer.gfx = null;
        renderer.deinit();
    }
    renderer.gfx = test_gfx.gfx;
    renderer.metrics.cell_w = 8;
    renderer.metrics.cell_h = 16;
    var pane = snapshotPane(session, 0, 64, 16);
    pane.leaf.rect.h = 64;
    const panes = [_]render.VisiblePane{pane};
    var frame = snapshotFrame(&panes);
    frame.cfg = &cfg;
    try renderer.buildFrameInstances(frame);

    try std.testing.expectEqual(@as(usize, 1), renderer.image_draws.items.len);
    _ = try expectSnapshotDraw(&renderer, 0, session.graphics_store.?.images[0].?);
    var marker_quads: usize = 0;
    for (renderer.instances.items) |instance| {
        if (instance.mode == 0 and instance.color_rgba == cfg.palette[2].toRgbaU32(255) and instance.x < 16) marker_quads += 1;
    }
    try std.testing.expectEqual(@as(usize, 5), marker_quads);
    try submitSnapshot(&renderer);
    renderer.releaseFrameImages();
    session.graphics_store.?.clear();
}

test "command indicator preparation measures disabled and full-history CPU cost" {
    var cfg = schema.Config.initDefault();
    cfg.shell_integration_enabled = true;
    cfg.shell_integration_indicators = true;
    var session = try Session.initWithId(std.testing.allocator, 945, cfg, 40, 8, 9, 18, "benchmark", null);
    defer session.deinit();
    const command = "\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07x\x1b]133;D;0\x07";
    for (0..@import("terminal/commands.zig").Capacity) |_| session.processVtBytes(command);
    try std.testing.expectEqual(@import("terminal/commands.zig").Capacity, session.commands.?.len);

    var renderer = try render.Renderer.init(std.testing.allocator);
    defer renderer.deinit();
    const pane: layout.RectI = .{ .x = 0, .y = 0, .w = 360, .h = 144 };
    var disabled_cfg = cfg;
    disabled_cfg.shell_integration_indicators = false;
    const trials = 5;
    const frames_per_trial = 40;
    var timings: [2]f64 = .{ 0, 0 };
    var observed_count: usize = 0;
    for (0..2) |mode| {
        const active_cfg = if (mode == 0) &disabled_cfg else &cfg;
        _ = try renderer.prepareCommandIndicators(session, active_cfg, pane, 9, 0, 18, 96);
        var total_ticks: u64 = 0;
        for (0..trials) |_| {
            var start: i64 = 0;
            var finish: i64 = 0;
            try std.testing.expect(win32.QueryPerformanceCounter(&start) != 0);
            for (0..frames_per_trial) |_| {
                renderer.instances.clearRetainingCapacity();
                const count = try renderer.prepareCommandIndicators(session, active_cfg, pane, 9, 0, 18, 96);
                if (mode == 1) observed_count = count;
            }
            try std.testing.expect(win32.QueryPerformanceCounter(&finish) != 0);
            try std.testing.expect(finish >= start);
            total_ticks += @intCast(finish - start);
        }
        var frequency: i64 = 0;
        try std.testing.expect(win32.QueryPerformanceFrequency(&frequency) != 0 and frequency > 0);
        const frame_count: f64 = @floatFromInt(trials * frames_per_trial);
        timings[mode] = (@as(f64, @floatFromInt(total_ticks)) * 1_000_000.0) / (@as(f64, @floatFromInt(frequency)) * frame_count);
    }
    try std.testing.expect(observed_count > 0);
    std.debug.print("FANO_COMMAND_INDICATOR_PREP history=128 disabled_us_per_frame={d:.3} enabled_us_per_frame={d:.3} frames={} CPU-preparation-only; excludes rendering/presentation\n", .{ timings[0], timings[1], trials * frames_per_trial });
}

test "replay grid source and frame allocation failure leave invalid cache and no live session" {
    const rp = @import("diagnostics/replay.zig");
    const cp = @import("diagnostics/capture.zig");
    var cap = cp.Capture.init(std.testing.allocator, 1, 1, 0, 80, 24);
    defer cap.deinit();
    cap.append(0, "isolated");
    const file = try cap.serialize(std.testing.allocator);
    defer std.testing.allocator.free(file);
    var player = try rp.Playback.init(std.testing.allocator, file, 1, 0);
    defer player.deinit();
    _ = try player.step(0);
    const gfx = try ReplyTestGfx.create();
    defer gfx.destroy();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    var r = try render.Renderer.init(failing.allocator());
    defer {
        r.gfx = null;
        r.deinit();
    }
    r.gfx = gfx.gfx;
    try std.testing.expectError(error.OutOfMemory, r.syncGrid(player.source(80, 24), &schema.Config.initDefault(), true, 1));
    try std.testing.expect(!player.cache.has_synced);
}

test "replay and live rendering share identical explicit-color glyph and background geometry" {
    const cp = @import("diagnostics/capture.zig");
    const rp = @import("diagnostics/replay.zig");
    const data = "\x1b[?25l\x1b[38;2;30;180;220m\x1b[48;2;10;20;30mCafé Ω\x1b[0m";
    const cfg = schema.Config.initDefault();
    const live = try Session.initWithId(std.testing.allocator, 9991, cfg, 80, 8, 9, 18, "synthetic", null);
    defer live.deinit();
    live.processVtBytes(data);
    var cap = cp.Capture.init(std.testing.allocator, 1, 1, 0, 80, 8);
    defer cap.deinit();
    cap.append(0, data);
    const file = try cap.serialize(std.testing.allocator);
    defer std.testing.allocator.free(file);
    var replay = try rp.Playback.init(std.testing.allocator, file, 1, 0);
    defer replay.deinit();
    _ = try replay.step(0);
    const gfx = try ReplyTestGfx.create();
    defer gfx.destroy();
    var r = try render.Renderer.init(std.testing.allocator);
    defer {
        r.gfx = null;
        r.deinit();
    }
    r.gfx = gfx.gfx;
    try r.resolveFontsForDpi(96, &cfg);
    try r.syncTerminalRenderState(live, &cfg, true, 1);
    try r.syncGrid(replay.source(80, 8), &cfg, true, 1);
    try std.testing.expect(live.render_cache.cached_glyphs.items.len > 0);
    try std.testing.expectEqualDeep(live.render_cache.cached_glyphs.items, replay.cache.cached_glyphs.items);
    try std.testing.expectEqualDeep(live.render_cache.cached_bgs.items, replay.cache.cached_bgs.items);
}

test "modal shortcut wrapping keeps shaped ink and selected rows inside resized panels" {
    const cls = std.unicode.utf8ToUtf16LeStringLiteral("FanoModalLayoutTest");
    const module = win32.GetModuleHandleW(null);
    const wc: win32.WNDCLASSEXW = .{ .lpfnWndProc = win32.DefWindowProcW, .hInstance = module, .lpszClassName = cls };
    if (win32.RegisterClassExW(&wc) == 0 and win32.GetLastError() != 1410) return error.TestWindowFailed;
    const hwnd = win32.CreateWindowExW(0, cls, cls, win32.WS_OVERLAPPED, 0, 0, 1080, 660, null, null, module, null) orelse return error.TestWindowFailed;
    defer _ = win32.DestroyWindow(hwnd);
    var cfg = schema.Config.initDefault();
    cfg.backdrop_mode = .opaque_mode;
    var renderer = try render.Renderer.init(std.testing.allocator);
    defer renderer.deinit();
    try renderer.initGfx(hwnd, 1080, 660, 96, &cfg);
    try std.testing.expect(renderer.metrics.primary_found != 0);
    const first_pane = try Session.initWithId(std.testing.allocator, 9981, cfg, 2, 2, 9, 20, "synthetic narrow pane", null);
    defer first_pane.deinit();
    const second_pane = try Session.initWithId(std.testing.allocator, 9982, cfg, 2, 2, 9, 20, "synthetic sibling pane", null);
    defer second_pane.deinit();
    const guidance = "Up/Down browse | Enter select | Ctrl+Alt+Shift+I inspect | Ctrl+Alt+Shift+A mark | Ctrl+Alt+Shift+D compare | Esc close";
    var items: [16]render.ModalItemDraw = undefined;
    for (&items, 0..) |*item, index| item.* = .{ .text_utf8 = "Synthetic record", .badge_utf8 = "status 0", .selected = index == 13 };
    const cases = [_]struct { width: u32, height: u32, font: f32, dpi: u32 }{
        .{ .width = 1080, .height = 660, .font = 11, .dpi = 96 },
        .{ .width = 420, .height = 660, .font = 11, .dpi = 96 },
        .{ .width = 1080, .height = 660, .font = 24, .dpi = 96 },
        .{ .width = 420, .height = 660, .font = 24, .dpi = 96 },
        .{ .width = 320, .height = 240, .font = 24, .dpi = 96 },
        .{ .width = 240, .height = 120, .font = 48, .dpi = 96 },
        .{ .width = 640, .height = 720, .font = 18, .dpi = 144 },
        .{ .width = 1080, .height = 660, .font = 11, .dpi = 96 },
    };
    for (cases) |case| {
        cfg.font_size = case.font;
        try renderer.resolveFontsForDpi(case.dpi, &cfg);
        try std.testing.expect(bridge.ce_gfx_resize(renderer.gfx.?, case.width, case.height) >= 0);
        const panes = [_]render.VisiblePane{ snapshotPane(first_pane, 0, 24, 8), snapshotPane(second_pane, 24, @intCast(case.width - 24), 32) };
        var frame = snapshotFrame(&panes);
        frame.cfg = &cfg;
        frame.client_w = case.width;
        frame.client_h = case.height;
        frame.title_bar_px = 28;
        frame.dpi = case.dpi;
        frame.modal_overlay = .{ .visible = true, .title_utf8 = "Command history", .subtitle_utf8 = "Synthetic retained records", .footer_utf8 = guidance, .items = &items };
        try renderer.buildFrameInstances(frame);
        const rects = renderer.modal_rects;
        try std.testing.expect(rects.visible and rects.footer_lines > 0);
        try std.testing.expect(rects.box.x >= 0 and rects.box.y >= 0);
        try std.testing.expect(rects.box.x + rects.box.w <= case.width);
        try std.testing.expect(rects.box.y + rects.box.h <= case.height);
        if (rects.row_count != 0) {
            try std.testing.expect(rects.row_first <= 13 and 13 < rects.row_first + rects.row_count);
            for (rects.row_rects[0..rects.row_count]) |row| try std.testing.expect(row.y + row.h <= rects.footer.y + 1);
        }
        var footer_ink: usize = 0;
        for (renderer.instances.items) |quad| {
            if (quad.mode != 1 or quad.color_rgba != render.rgba(0x8A, 0x95, 0xB2, 255) or quad.y < @as(f32, @floatFromInt(rects.footer.y))) continue;
            footer_ink += 1;
            try std.testing.expect(quad.x >= @as(f32, @floatFromInt(rects.footer.x)) - 1);
            try std.testing.expect(quad.x + quad.w <= @as(f32, @floatFromInt(rects.footer.x + rects.footer.w)));
            try std.testing.expect(quad.y + quad.h <= @as(f32, @floatFromInt(rects.box.y + rects.box.h)));
        }
        try std.testing.expect(footer_ink > 0);
        if (!rects.footer_condensed) {
            var expected: usize = 0;
            for (guidance) |byte| if (byte != ' ') {
                expected += 1;
            };
            try std.testing.expectEqual(expected, footer_ink);
            try std.testing.expect(rects.footer_lines > 1);
        }
        var a: i64 = 0;
        var b: i64 = 0;
        var d: i64 = 0;
        try std.testing.expect(bridge.ce_gfx_render_and_present(renderer.gfx.?, renderer.instances.items.ptr, @intCast(renderer.instances.items.len), case.width, case.height, 0, &a, &b, &d) >= 0);
    }
}
