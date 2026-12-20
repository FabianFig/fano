const std = @import("std");
const w32 = @import("../platform/win32.zig");

pub const MaxInputBytes: usize = 64 * 1024;
pub const MaxLines: usize = 512;
pub const MaxDpOperations: usize = 192 * 1024;
pub const MaxResultLines: usize = MaxLines * 2;

pub const Kind = enum { unchanged, removed, added };

pub const Line = struct {
    kind: Kind,
    text: []const u8,
    has_line_break: bool,
};

pub const Result = struct {
    lines: []Line,
    operations: usize,

    pub fn deinit(self: *Result, allocator: std.mem.Allocator) void {
        allocator.free(self.lines);
        self.lines = &.{};
    }
};

const SourceLine = struct { text: []const u8, has_line_break: bool };

fn splitLines(input: []const u8, out: *[MaxLines]SourceLine) error{ TooManyLines, InvalidUtf8 }!usize {
    if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
    if (input.len == 0) return 0;
    var count: usize = 0;
    var start: usize = 0;
    for (input, 0..) |ch, i| {
        if (ch != '\n') continue;
        if (count == out.len) return error.TooManyLines;
        out[count] = .{ .text = input[start..i], .has_line_break = true };
        count += 1;
        start = i + 1;
    }
    if (start < input.len) {
        if (count == out.len) return error.TooManyLines;
        out[count] = .{ .text = input[start..], .has_line_break = false };
        count += 1;
    }
    return count;
}

fn equal(a: SourceLine, b: SourceLine) bool {
    return a.has_line_break == b.has_line_break and std.mem.eql(u8, a.text, b.text);
}

/// Deterministic LCS diff. O(N*M) time and memory, with N and M capped at
/// 512 lines and 64 KiB per input. Ties prefer removals. Output lines borrow
/// from the provided inputs and remain valid only while those buffers live.
pub fn compare(allocator: std.mem.Allocator, left_text: []const u8, right_text: []const u8) error{ OutOfMemory, InputTooLarge, TooManyLines, OperationLimitExceeded, InvalidUtf8 }!Result {
    if (left_text.len > MaxInputBytes or right_text.len > MaxInputBytes) return error.InputTooLarge;
    var left: [MaxLines]SourceLine = undefined;
    var right: [MaxLines]SourceLine = undefined;
    const left_len = try splitLines(left_text, &left);
    const right_len = try splitLines(right_text, &right);
    const operations = left_len * right_len;
    if (operations > MaxDpOperations) return error.OperationLimitExceeded;

    const width = right_len + 1;
    const rows = left_len + 1;
    const cells = std.math.mul(usize, rows, width) catch return error.OperationLimitExceeded;
    const table = allocator.alloc(u16, cells) catch return error.OutOfMemory;
    defer allocator.free(table);
    @memset(table, 0);

    var i = left_len;
    while (i > 0) {
        i -= 1;
        var j = right_len;
        while (j > 0) {
            j -= 1;
            const at = i * width + j;
            table[at] = if (equal(left[i], right[j]))
                table[(i + 1) * width + j + 1] + 1
            else
                @max(table[(i + 1) * width + j], table[i * width + j + 1]);
        }
    }

    var result = std.ArrayListUnmanaged(Line).empty;
    errdefer result.deinit(allocator);
    i = 0;
    var j: usize = 0;
    while (i < left_len and j < right_len) {
        if (equal(left[i], right[j])) {
            try result.append(allocator, .{ .kind = .unchanged, .text = left[i].text, .has_line_break = left[i].has_line_break });
            i += 1;
            j += 1;
        } else if (table[(i + 1) * width + j] >= table[i * width + j + 1]) {
            try result.append(allocator, .{ .kind = .removed, .text = left[i].text, .has_line_break = left[i].has_line_break });
            i += 1;
        } else {
            try result.append(allocator, .{ .kind = .added, .text = right[j].text, .has_line_break = right[j].has_line_break });
            j += 1;
        }
    }
    while (i < left_len) : (i += 1) try result.append(allocator, .{ .kind = .removed, .text = left[i].text, .has_line_break = left[i].has_line_break });
    while (j < right_len) : (j += 1) try result.append(allocator, .{ .kind = .added, .text = right[j].text, .has_line_break = right[j].has_line_break });
    if (result.items.len > MaxResultLines) return error.OperationLimitExceeded;
    return .{ .lines = try result.toOwnedSlice(allocator), .operations = operations };
}

test "bounded command diff handles unicode whitespace, empty and identical outputs" {
    const allocator = std.testing.allocator;
    var same = try compare(allocator, "alpha  \n東京\n", "alpha  \n東京\n");
    defer same.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), same.lines.len);
    try std.testing.expectEqual(Kind.unchanged, same.lines[0].kind);
    try std.testing.expectEqualStrings("alpha  ", same.lines[0].text);
    try std.testing.expect(same.lines[1].has_line_break);

    var both_empty = try compare(allocator, "", "");
    defer both_empty.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), both_empty.lines.len);

    var empty_vs_text = try compare(allocator, "", "added\n");
    defer empty_vs_text.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), empty_vs_text.lines.len);
    try std.testing.expectEqual(Kind.added, empty_vs_text.lines[0].kind);

    var final_newline = try compare(allocator, "line\n", "line");
    defer final_newline.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), final_newline.lines.len);
    try std.testing.expect(final_newline.lines[0].has_line_break);
    try std.testing.expect(!final_newline.lines[1].has_line_break);
}

test "bounded command diff tie break is stable with repeated lines" {
    const allocator = std.testing.allocator;
    var first = try compare(allocator, "A\nB\nA\n", "A\nA\nB\n");
    defer first.deinit(allocator);
    var second = try compare(allocator, "A\nB\nA\n", "A\nA\nB\n");
    defer second.deinit(allocator);
    try std.testing.expectEqual(first.lines.len, second.lines.len);
    for (first.lines, second.lines) |a, b| {
        try std.testing.expectEqual(a.kind, b.kind);
        try std.testing.expectEqualStrings(a.text, b.text);
    }
}

test "bounded command diff rejects byte, line and work limits" {
    const allocator = std.testing.allocator;
    const oversized = try allocator.alloc(u8, MaxInputBytes + 1);
    defer allocator.free(oversized);
    @memset(oversized, 'x');
    try std.testing.expectError(error.InputTooLarge, compare(allocator, oversized, ""));

    var too_many: [MaxLines + 1]u8 = @splat('\n');
    try std.testing.expectError(error.TooManyLines, compare(allocator, &too_many, ""));

    var left_buf: [MaxInputBytes]u8 = undefined;
    var right_buf: [MaxInputBytes]u8 = undefined;
    const worst_left_lines = MaxDpOperations / MaxLines;
    for (0..worst_left_lines) |idx| {
        left_buf[idx * 2] = 'a';
        left_buf[idx * 2 + 1] = '\n';
    }
    for (0..MaxLines) |idx| {
        right_buf[idx * 2] = 'b';
        right_buf[idx * 2 + 1] = '\n';
    }
    const worst_left = left_buf[0 .. worst_left_lines * 2];
    const worst_right = right_buf[0 .. MaxLines * 2];
    var worst = try compare(allocator, worst_left, worst_right);
    defer worst.deinit(allocator);
    try std.testing.expectEqual(MaxDpOperations, worst.operations);
    try std.testing.expect(worst.lines.len <= MaxResultLines);
    try std.testing.expectError(error.OperationLimitExceeded, compare(allocator, right_buf[0 .. MaxLines * 2], right_buf[0 .. MaxLines * 2]));

    var typical_left: [2048]u8 = undefined;
    var typical_right: [2048]u8 = undefined;
    var typical_left_len: usize = 0;
    var typical_right_len: usize = 0;
    for (0..64) |line| {
        const left_line = std.fmt.bufPrint(typical_left[typical_left_len..], "row {d}: value {d}\n", .{ line, line }) catch unreachable;
        const right_value = if (line == 31) line + 1 else line;
        const right_line = std.fmt.bufPrint(typical_right[typical_right_len..], "row {d}: value {d}\n", .{ line, right_value }) catch unreachable;
        typical_left_len += left_line.len;
        typical_right_len += right_line.len;
    }
    var frequency: i64 = 0;
    var begin: i64 = 0;
    var finish: i64 = 0;
    if (w32.QueryPerformanceFrequency(&frequency) != 0 and frequency > 0 and w32.QueryPerformanceCounter(&begin) != 0) {
        for (0..20) |_| {
            var measured = try compare(allocator, typical_left[0..typical_left_len], typical_right[0..typical_right_len]);
            measured.deinit(allocator);
        }
        _ = w32.QueryPerformanceCounter(&finish);
        const typical_us = (@as(f64, @floatFromInt(finish - begin)) * 1_000_000.0) / @as(f64, @floatFromInt(frequency)) / 20.0;
        _ = w32.QueryPerformanceCounter(&begin);
        for (0..5) |_| {
            var measured = try compare(allocator, worst_left, worst_right);
            measured.deinit(allocator);
        }
        _ = w32.QueryPerformanceCounter(&finish);
        const worst_us = (@as(f64, @floatFromInt(finish - begin)) * 1_000_000.0) / @as(f64, @floatFromInt(frequency)) / 5.0;
        std.debug.print("FANO_COMMAND_DIFF typical_bytes={d}/{d} lines=64 us_per_diff={d} worst_bytes={d}/{d} lines={d}/{d} ops={d} table_bytes={d} us_per_diff={d} CPU-preparation-only\n", .{
            typical_left_len,
            typical_right_len,
            typical_us,
            worst_left.len,
            MaxLines * 2,
            worst_left_lines,
            MaxLines,
            MaxDpOperations,
            (worst_left_lines + 1) * (MaxLines + 1) * @sizeOf(u16),
            worst_us,
        });
    }
}
