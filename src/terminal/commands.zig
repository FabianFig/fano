const std = @import("std");
const c = @import("ghostty");
const w32 = @import("../platform/win32.zig");

/// Session-local semantic command locations. The terminal remains the sole
/// owner of output text; references are tracked by libghostty-vt.
pub const Capacity = 128;
pub const TextCapacity = 256;

pub const State = enum(u8) { prompt, input, running, complete, interrupted };

pub const Record = struct {
    id: u64,
    session_id: u64,
    prompt: c.GhosttyTrackedGridRef = null,
    command_start: c.GhosttyTrackedGridRef = null,
    output_start: c.GhosttyTrackedGridRef = null,
    output_end: c.GhosttyTrackedGridRef = null,
    // A pending-wrap cursor denotes the boundary AFTER its current cell.
    output_start_after_cell: bool = false,
    output_end_after_cell: bool = false,
    state: State = .prompt,
    has_exit_status: bool = false,
    /// Raw shell-reported OSC 133 D result. Its meaning is shell-defined:
    /// Fano's PowerShell hook reports normalized success/failure (0/1),
    /// not an attributed native process exit code.
    exit_status: i32 = 0,
    /// Raw monotonic QueryPerformanceCounter value at the first accepted
    /// execution-start marker. Null means timing was unavailable.
    execution_start_qpc: ?i64 = null,
    /// Elapsed monotonic counter ticks at completion. Null means unavailable.
    duration_qpc_ticks: ?u64 = null,
    text: [TextCapacity]u8 = undefined,
    text_len: u16 = 0,
    cwd: [512]u8 = undefined,
    cwd_len: u16 = 0,
};

pub const History = struct {
    records: [Capacity]Record = undefined,
    len: usize = 0,
    next_id: u64 = 1,
    current: ?usize = null,

    pub fn deinit(self: *History) void {
        for (self.records[0..self.len]) |*r| freeRecord(r);
        self.len = 0;
        self.current = null;
    }

    pub fn reset(self: *History) void {
        self.deinit();
        // Keep the identity sequence monotonic across RIS so stale UI state
        // can never bind to a newly retained command in the same session.
    }

    pub fn onEvent(self: *History, term: c.GhosttyTerminal, session_id: u64, event: *const c.GhosttyTerminalSemanticPrompt, cwd: []const u8) void {
        self.onEventAt(term, session_id, event, cwd, monotonicQpc());
    }

    /// Apply a semantic event at a supplied monotonic timestamp. Keeping this
    /// entry point explicit makes state transitions deterministic in tests.
    pub fn onEventAt(self: *History, term: c.GhosttyTerminal, session_id: u64, event: *const c.GhosttyTerminalSemanticPrompt, cwd: []const u8, timestamp_qpc: ?i64) void {
        switch (event.kind) {
            c.GHOSTTY_SEMANTIC_PROMPT_PROMPT_START => {
                // Repeated prompt redraws update the open record instead of
                // manufacturing duplicate history entries.
                if (self.current) |i| {
                    if (self.records[i].state == .prompt or self.records[i].state == .input) {
                        self.setRef(term, &self.records[i].prompt);
                        self.records[i].state = .prompt;
                        setCwd(&self.records[i], cwd);
                        return;
                    }
                    if (self.records[i].state == .running or self.records[i].state == .input) {
                        self.records[i].state = .interrupted;
                        if (self.records[i].output_start != null) {
                            self.setRef(term, &self.records[i].output_end);
                            self.records[i].output_end_after_cell = pendingWrap(term);
                        }
                    }
                }
                const i = self.push(session_id) orelse return;
                self.current = i;
                self.setRef(term, &self.records[i].prompt);
                setCwd(&self.records[i], cwd);
            },
            c.GHOSTTY_SEMANTIC_PROMPT_INPUT_START => {
                const i = self.ensureCurrent(session_id) orelse return;
                if (self.records[i].state == .prompt) {
                    self.records[i].state = .input;
                    self.setRef(term, &self.records[i].command_start);
                }
            },
            c.GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START => {
                const i = self.ensureCurrent(session_id) orelse return;
                const r = &self.records[i];
                if (r.state == .running or r.state == .complete or r.state == .interrupted) return;
                if (r.command_start == null) self.setRef(term, &r.command_start);
                r.state = .running;
                self.setRef(term, &r.output_start);
                r.output_start_after_cell = pendingWrap(term);
                // Shells can repeat C while redrawing hooks. Preserve the
                // first valid monotonic start instead of shifting the interval.
                if (r.execution_start_qpc == null) {
                    if (timestamp_qpc) |timestamp| {
                        if (timestamp >= 0) r.execution_start_qpc = timestamp;
                    }
                }
                if (event.command.len > 0 and event.command.ptr != null) {
                    const n_source = @min(event.command.len, TextCapacity);
                    const source = event.command.ptr[0..n_source];
                    var n = source.len;
                    while (n > 0 and !std.unicode.utf8ValidateSlice(source[0..n])) n -= 1;
                    if (n > 0 and std.unicode.utf8ValidateSlice(source[0..n])) {
                        @memcpy(r.text[0..n], source[0..n]);
                        r.text_len = @intCast(n);
                    }
                }
            },
            c.GHOSTTY_SEMANTIC_PROMPT_COMMAND_END => {
                // A completion marker cannot identify a command by itself.
                // Ignore out-of-order D markers until a prompt/input/output
                // boundary has established a current record.
                const i = self.current orelse return;
                const r = &self.records[i];
                if (r.state == .complete or r.state == .interrupted) return;
                const completed = r.state == .running or r.state == .input;
                r.state = if (completed) .complete else .interrupted;
                // A completion marker can report status even when the shell
                // did not establish an output boundary (for example Bash).
                // Keep completion metadata independent from range availability.
                if (r.output_start != null) {
                    self.setRef(term, &r.output_end);
                    r.output_end_after_cell = pendingWrap(term);
                }
                r.has_exit_status = event.has_exit_code;
                r.exit_status = event.exit_code;
                if (completed and r.duration_qpc_ticks == null) {
                    if (r.execution_start_qpc) |started| {
                        if (timestamp_qpc) |ended| {
                            // Nonnegative samples and ordered endpoints make
                            // subtraction safe on every supported target.
                            if (ended >= started and ended >= 0) {
                                r.duration_qpc_ticks = @intCast(ended - started);
                            }
                        }
                    }
                }
            },
            else => {},
        }
    }

    /// ConPTY may repaint active cells on resize. A pin surviving that repaint
    /// is not proof that it still denotes the command's original contents.
    /// Keep metadata and wholly historical locations; discard affected ranges.
    pub fn invalidateActiveLocations(self: *History) void {
        for (self.records[0..self.len]) |*record| {
            var active = false;
            inline for (.{ record.prompt, record.command_start, record.output_start, record.output_end }) |reference| {
                var point: c.GhosttyPointCoordinate = undefined;
                if (reference != null and c.ghostty_tracked_grid_ref_point(reference, c.GHOSTTY_POINT_TAG_ACTIVE, &point) == c.GHOSTTY_SUCCESS) active = true;
            }
            if (active) {
                inline for (.{ &record.prompt, &record.command_start, &record.output_start, &record.output_end }) |slot| {
                    if (slot.* != null) c.ghostty_tracked_grid_ref_free(slot.*);
                    slot.* = null;
                }
            }
        }
    }

    fn pendingWrap(term: c.GhosttyTerminal) bool {
        var pending = false;
        _ = c.ghostty_terminal_get(term, c.GHOSTTY_TERMINAL_DATA_CURSOR_PENDING_WRAP, &pending);
        return pending;
    }

    fn push(self: *History, session_id: u64) ?usize {
        if (self.next_id == 0) return null;
        if (self.len == Capacity) {
            freeRecord(&self.records[0]);
            std.mem.copyForwards(Record, self.records[0 .. Capacity - 1], self.records[1..Capacity]);
            self.len -= 1;
            if (self.current) |i| self.current = if (i == 0) null else i - 1;
        }
        const i = self.len;
        self.records[i] = .{ .id = self.next_id, .session_id = session_id };
        self.next_id +%= 1;
        self.len += 1;
        return i;
    }

    fn ensureCurrent(self: *History, session_id: u64) ?usize {
        if (self.current) |i| return i;
        const i = self.push(session_id) orelse return null;
        self.current = i;
        self.records[i].state = .prompt;
        return i;
    }

    fn setRef(self: *History, term: c.GhosttyTerminal, slot: *c.GhosttyTrackedGridRef) void {
        _ = self;
        if (slot.* != null) c.ghostty_tracked_grid_ref_free(slot.*);
        slot.* = null;
        var x: u16 = 0;
        var y: u16 = 0;
        _ = c.ghostty_terminal_get(term, c.GHOSTTY_TERMINAL_DATA_CURSOR_X, &x);
        _ = c.ghostty_terminal_get(term, c.GHOSTTY_TERMINAL_DATA_CURSOR_Y, &y);
        _ = c.ghostty_terminal_grid_ref_track(term, .{ .tag = c.GHOSTTY_POINT_TAG_ACTIVE, .value = .{ .coordinate = .{ .x = x, .y = y } } }, slot);
    }

    fn setCwd(r: *Record, cwd: []const u8) void {
        const n = @min(cwd.len, r.cwd.len);
        if (n > 0) @memcpy(r.cwd[0..n], cwd[0..n]);
        r.cwd_len = @intCast(n);
    }

    fn freeRecord(r: *Record) void {
        inline for (.{ &r.prompt, &r.command_start, &r.output_start, &r.output_end }) |slot| {
            if (slot.* != null) c.ghostty_tracked_grid_ref_free(slot.*);
        }
        r.* = undefined;
    }
};

fn monotonicQpc() ?i64 {
    var timestamp: i64 = 0;
    if (w32.QueryPerformanceCounter(&timestamp) == 0 or timestamp < 0) return null;
    return timestamp;
}

test "semantic command history is bounded and records completion metadata" {
    var h: History = .{};
    defer h.deinit();
    try std.testing.expect(@sizeOf(Record) <= 1024);
    try std.testing.expectEqual(@as(usize, 0), h.len);
    const i = h.push(7).?;
    h.current = i;
    h.records[i].state = .complete;
    h.records[i].has_exit_status = true;
    h.records[i].exit_status = 3;
    try std.testing.expectEqual(@as(u64, 1), h.records[i].id);
    try std.testing.expectEqual(@as(u64, 7), h.records[i].session_id);
    try std.testing.expectEqual(@as(i32, 3), h.records[i].exit_status);
    for (0..Capacity + 8) |n| _ = h.push(@intCast(n));
    try std.testing.expectEqual(Capacity, h.len);
    try std.testing.expectEqual(@as(u64, 10), h.records[0].id);
}

test "command identities stay monotonic across reset and stop before wraparound" {
    var history: History = .{};
    defer history.deinit();
    _ = history.push(1).?;
    const first_id = history.records[0].id;
    history.reset();
    _ = history.push(1).?;
    try std.testing.expectEqual(first_id + 1, history.records[0].id);
    history.reset();
    history.next_id = std.math.maxInt(u64);
    _ = history.push(1).?;
    try std.testing.expectEqual(std.math.maxInt(u64), history.records[0].id);
    try std.testing.expect(history.push(1) == null);
    history.reset();
    try std.testing.expect(history.push(1) == null);
}

const TestContext = struct { history: History = .{}, session_id: u64 = 41 };

fn testSemanticPrompt(terminal: c.GhosttyTerminal, userdata: ?*anyopaque, event: [*c]const c.GhosttyTerminalSemanticPrompt) callconv(.c) void {
    const ctx: *TestContext = @ptrCast(@alignCast(userdata orelse return));
    if (event == null) return;
    ctx.history.onEvent(terminal, ctx.session_id, @ptrCast(event), "C:/work");
}

test "pinned VT parser reports fragmented OSC 133 events to the owning session" {
    var ctx: TestContext = .{};
    defer ctx.history.deinit();
    var terminal: c.GhosttyTerminal = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &terminal, 40, 8));
    defer c.ghostty_terminal_free(terminal);
    _ = c.ghostty_terminal_set(terminal, c.GHOSTTY_TERMINAL_OPT_USERDATA, &ctx);
    _ = c.ghostty_terminal_set(terminal, c.GHOSTTY_TERMINAL_OPT_SEMANTIC_PROMPT, @constCast(&testSemanticPrompt));
    const chunks = [_][]const u8{
        "\x1b]133;A\x07", "prompt$ ", "\x1b]133;B\x07", "echo hi", "\x1b]133;C\x07", "hi\r\n", "\x1b]133;D;0\x07",
    };
    for (chunks) |chunk| {
        for (chunk) |byte| c.ghostty_terminal_vt_write(terminal, @ptrCast(&byte), 1);
    }
    try std.testing.expectEqual(@as(usize, 1), ctx.history.len);
    try std.testing.expectEqual(@as(u64, 41), ctx.history.records[0].session_id);
    try std.testing.expectEqual(State.complete, ctx.history.records[0].state);
    try std.testing.expect(ctx.history.records[0].has_exit_status);
    try std.testing.expectEqual(@as(i32, 0), ctx.history.records[0].exit_status);
    try std.testing.expect(ctx.history.records[0].prompt != null);
    try std.testing.expect(ctx.history.records[0].output_start != null);
}

test "shell marker parser overhead sample uses matched synthetic terminal text" {
    const commands_per_trial = 256;
    const trials = 5;
    const plain_text = "ps> echo ok\r\nok\r\n";
    const marked_text = "\x1b]133;A\x07ps> \x1b]133;B\x07echo ok\x1b]133;C\x07ok\r\n\x1b]133;D;0\x07";
    var plain: c.GhosttyTerminal = null;
    var marked: c.GhosttyTerminal = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &plain, 40, 24));
    defer c.ghostty_terminal_free(plain);
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &marked, 40, 24));
    var ctx: TestContext = .{};
    defer {
        ctx.history.deinit();
        c.ghostty_terminal_free(marked);
    }
    _ = c.ghostty_terminal_set(marked, c.GHOSTTY_TERMINAL_OPT_USERDATA, &ctx);
    _ = c.ghostty_terminal_set(marked, c.GHOSTTY_TERMINAL_OPT_SEMANTIC_PROMPT, @constCast(&testSemanticPrompt));

    var frequency: i64 = 0;
    try std.testing.expect(w32.QueryPerformanceFrequency(&frequency) != 0 and frequency > 0);
    for (0..64) |_| {
        c.ghostty_terminal_vt_write(plain, plain_text.ptr, plain_text.len);
        c.ghostty_terminal_vt_write(marked, marked_text.ptr, marked_text.len);
    }
    var plain_ticks: [trials]i64 = @splat(0);
    var marked_ticks: [trials]i64 = @splat(0);
    for (0..trials) |trial| {
        var begin: i64 = 0;
        var end: i64 = 0;
        _ = w32.QueryPerformanceCounter(&begin);
        for (0..commands_per_trial) |_| c.ghostty_terminal_vt_write(plain, plain_text.ptr, plain_text.len);
        _ = w32.QueryPerformanceCounter(&end);
        plain_ticks[trial] = end - begin;
        _ = w32.QueryPerformanceCounter(&begin);
        for (0..commands_per_trial) |_| c.ghostty_terminal_vt_write(marked, marked_text.ptr, marked_text.len);
        _ = w32.QueryPerformanceCounter(&end);
        marked_ticks[trial] = end - begin;
    }
    std.debug.print("FANO_SHELL_PARSER_BENCH freq={d} commands_per_trial={d} trials={d} plain_qpc={any} marker_qpc={any} record_bytes={d} record_limit={d}\n", .{
        frequency,
        commands_per_trial,
        trials,
        plain_ticks,
        marked_ticks,
        @sizeOf(Record),
        Capacity,
    });
    try std.testing.expectEqual(Capacity, ctx.history.len);
    try std.testing.expect(ctx.history.records[Capacity - 1].has_exit_status);
}
