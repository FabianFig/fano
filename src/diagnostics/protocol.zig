const std = @import("std");

/// Transport observations only. The Ghostty parser remains the sole semantic
/// parser; an observed event does not imply that it executed an operation.
pub const Capacity = 256;
pub const Family = enum(u8) { c0, c1, esc, csi, osc, dcs, apc };
pub const Direction = enum(u8) { pty_output, terminal_response };
pub const Outcome = enum(u8) { observed, malformed, truncated, engine_callback };
pub const Operation = enum(u8) {
    control,
    escape,
    sgr,
    cursor,
    erase,
    mode,
    query,
    title,
    hyperlink,
    clipboard,
    prompt,
    iterm2_graphics,
    kitty_graphics,
    string_data,
};

pub const Event = struct {
    session_id: u64,
    sequence: u64 = 0,
    timestamp_qpc: i64,
    direction: Direction,
    family: Family,
    operation: Operation,
    outcome: Outcome,
    final_byte: u8 = 0,
    params: [4]u16 = @splat(0),
    param_count: u8 = 0,
    payload_bytes: u32 = 0,
};

/// Descending transport observation order. Equal QPC samples within one
/// session use their insertion ordinal; cross-session ties use stable IDs.
pub fn newer(lhs: Event, rhs: Event) bool {
    if (lhs.timestamp_qpc != rhs.timestamp_qpc) return lhs.timestamp_qpc > rhs.timestamp_qpc;
    if (lhs.session_id != rhs.session_id) return lhs.session_id < rhs.session_id;
    return lhs.sequence > rhs.sequence;
}

const State = enum { ground, escape, escape_intermediate, csi, string, string_escape };

pub const Inspector = struct {
    events: [Capacity]Event = undefined,
    next: usize = 0,
    len: usize = 0,
    overwritten: u64 = 0,
    truncated: u64 = 0,
    next_sequence: u64 = 0,
    streams: [2]Scanner = .{ .{}, .{} },

    fn push(self: *Inspector, event: Event) void {
        if (self.len == Capacity) self.overwritten +|= 1 else self.len += 1;
        self.events[self.next] = event;
        self.events[self.next].sequence = self.next_sequence;
        self.next_sequence +|= 1;
        self.next = (self.next + 1) % Capacity;
    }

    /// A pinned-engine semantic callback is evidence that Ghostty emitted the
    /// event, separate from the earlier byte-stream observation. It carries
    /// no shell-reported command text into diagnostic storage.
    pub fn noteSemanticPrompt(self: *Inspector, session_id: u64, timestamp_qpc: i64) void {
        self.push(.{
            .session_id = session_id,
            .timestamp_qpc = timestamp_qpc,
            .direction = .pty_output,
            .family = .osc,
            .operation = .prompt,
            .outcome = .engine_callback,
        });
    }

    pub fn at(self: *const Inspector, chronological_index: usize) ?Event {
        if (chronological_index >= self.len) return null;
        return self.events[(self.next + Capacity - self.len + chronological_index) % Capacity];
    }

    pub fn observe(self: *Inspector, session_id: u64, direction: Direction, timestamp_qpc: i64, bytes: []const u8) void {
        self.streams[@backingInt(direction)].observe(self, session_id, direction, timestamp_qpc, bytes);
    }
};

const Scanner = struct {
    state: State = .ground,
    family: Family = .esc,
    payload_bytes: u32 = 0,
    prefix: [24]u8 = @splat(0),
    prefix_len: u8 = 0,
    prefix_stopped: bool = false,
    params: [4]u16 = @splat(0),
    param_count: u8 = 0,
    current_param: u16 = 0,
    has_param: bool = false,
    malformed: bool = false,
    capped: bool = false,
    utf8_remaining: u8 = 0,

    fn begin(self: *Scanner, family: Family, state: State) void {
        self.family = family;
        self.state = state;
        self.payload_bytes = 0;
        @memset(&self.prefix, 0);
        self.prefix_len = 0;
        self.prefix_stopped = false;
        self.param_count = 0;
        self.params = @splat(0);
        self.current_param = 0;
        self.has_param = false;
        self.malformed = false;
        self.capped = false;
    }

    fn addPayload(self: *Scanner, byte: u8) void {
        if (self.payload_bytes == 1_048_576) {
            self.capped = true;
            return;
        }
        self.payload_bytes += 1;
        if (self.prefix_stopped) return;
        const prefix = self.prefix[0..self.prefix_len];
        const keep_osc_prefix = self.family == .osc and self.prefix_len < 10 and blk: {
            if (std.mem.indexOfScalar(u8, prefix, ';') == null) break :blk (byte >= '0' and byte <= '9') or (byte == ';' and self.prefix_len > 0);
            const expected = "1337;File=";
            break :blk self.prefix_len < expected.len and std.mem.eql(u8, prefix, expected[0..self.prefix_len]) and byte == expected[self.prefix_len];
        };
        const keep_apc_marker = self.family == .apc and self.prefix_len == 0 and byte == 'G';
        if ((keep_osc_prefix or keep_apc_marker) and self.prefix_len < self.prefix.len) {
            self.prefix[self.prefix_len] = byte;
            self.prefix_len += 1;
        } else self.prefix_stopped = true;
    }

    fn finishParam(self: *Scanner) void {
        if (!self.has_param) return;
        if (self.param_count < self.params.len) {
            self.params[self.param_count] = self.current_param;
            self.param_count += 1;
        } else self.malformed = true;
        self.current_param = 0;
        self.has_param = false;
    }

    fn classify(self: *const Scanner, final_byte: u8) Operation {
        switch (self.family) {
            .csi => return switch (final_byte) {
                'm' => .sgr,
                'A', 'B', 'C', 'D', 'E', 'F', 'G', 'H', 'f' => .cursor,
                'J', 'K', 'X' => .erase,
                'h', 'l' => .mode,
                'n', 'c', 'p', 't' => .query,
                else => .control,
            },
            .osc => {
                const prefix = self.prefix[0..self.prefix_len];
                if (std.mem.startsWith(u8, prefix, "1337;File=")) return .iterm2_graphics;
                if (std.mem.startsWith(u8, prefix, "133;") or std.mem.eql(u8, prefix, "133")) return .prompt;
                if (std.mem.startsWith(u8, prefix, "52;")) return .clipboard;
                if (std.mem.startsWith(u8, prefix, "8;")) return .hyperlink;
                if (std.mem.startsWith(u8, prefix, "0;") or std.mem.startsWith(u8, prefix, "2;")) return .title;
                return .string_data;
            },
            .apc => return if (self.prefix_len > 0 and self.prefix[0] == 'G') .kitty_graphics else .string_data,
            .dcs => return .string_data,
            .esc => return .escape,
            .c0, .c1 => return .control,
        }
    }

    fn emit(self: *Scanner, owner: *Inspector, session_id: u64, direction: Direction, timestamp_qpc: i64, final_byte: u8, outcome: Outcome) void {
        self.finishParam();
        const actual: Outcome = if (self.capped) .truncated else if (self.malformed and outcome == .observed) .malformed else outcome;
        if (actual == .truncated) owner.truncated +|= 1;
        owner.push(.{
            .session_id = session_id,
            .direction = direction,
            .timestamp_qpc = timestamp_qpc,
            .family = self.family,
            .operation = self.classify(final_byte),
            .outcome = actual,
            .final_byte = final_byte,
            .params = self.params,
            .param_count = self.param_count,
            .payload_bytes = self.payload_bytes,
        });
        @memset(&self.prefix, 0);
        self.prefix_len = 0;
        self.prefix_stopped = false;
        self.state = .ground;
    }

    fn observe(self: *Scanner, owner: *Inspector, session_id: u64, direction: Direction, timestamp_qpc: i64, bytes: []const u8) void {
        for (bytes) |byte| {
            const continuation = self.utf8_remaining > 0 and byte >= 0x80 and byte <= 0xbf;
            if (continuation) {
                self.utf8_remaining -= 1;
                if (self.state == .ground) continue;
            } else {
                self.utf8_remaining = switch (byte) {
                    0xc2...0xdf => 1,
                    0xe0...0xef => 2,
                    0xf0...0xf4 => 3,
                    else => 0,
                };
            }
            if (self.state != .ground and (byte == 0x18 or byte == 0x1a)) {
                self.emit(owner, session_id, direction, timestamp_qpc, byte, .malformed);
                continue;
            }
            if (self.state != .string and self.state != .string_escape) {
                if (byte == 0x7f) continue; // DEL is ignored within framing.
                if (byte < 0x20 and byte != 0x1b) {
                    owner.push(.{ .session_id = session_id, .direction = direction, .timestamp_qpc = timestamp_qpc, .family = .c0, .operation = .control, .outcome = .observed, .final_byte = byte });
                    continue;
                }
                if (!continuation and byte >= 0x80 and byte <= 0x9f and self.state != .ground)
                    self.emit(owner, session_id, direction, timestamp_qpc, 0, .malformed);
            }
            switch (self.state) {
                .ground => switch (byte) {
                    0x1b => self.begin(.esc, .escape),
                    0x00...0x1a, 0x1c...0x1f, 0x7f => {
                        self.begin(.c0, .ground);
                        self.emit(owner, session_id, direction, timestamp_qpc, byte, .observed);
                    },
                    0x80...0x9f => {
                        switch (byte) {
                            0x9b => self.begin(.csi, .csi),
                            0x9d => self.begin(.osc, .string),
                            0x90 => self.begin(.dcs, .string),
                            0x9f => self.begin(.apc, .string),
                            else => {
                                self.begin(.c1, .ground);
                                self.emit(owner, session_id, direction, timestamp_qpc, byte, .observed);
                            },
                        }
                    },
                    else => {},
                },
                .escape_intermediate => switch (byte) {
                    0x20...0x2f => self.addPayload(byte),
                    0x30...0x7e => self.emit(owner, session_id, direction, timestamp_qpc, byte, .observed),
                    0x1b => {
                        self.emit(owner, session_id, direction, timestamp_qpc, 0, .malformed);
                        self.begin(.esc, .escape);
                    },
                    else => self.emit(owner, session_id, direction, timestamp_qpc, 0, .malformed),
                },
                .escape => switch (byte) {
                    0x20...0x2f => {
                        self.addPayload(byte);
                        self.state = .escape_intermediate;
                    },
                    '[' => self.begin(.csi, .csi),
                    ']' => self.begin(.osc, .string),
                    'P' => self.begin(.dcs, .string),
                    '_' => self.begin(.apc, .string),
                    0x1b => {
                        self.emit(owner, session_id, direction, timestamp_qpc, byte, .malformed);
                        self.begin(.esc, .escape);
                    },
                    else => self.emit(owner, session_id, direction, timestamp_qpc, byte, .observed),
                },
                .csi => {
                    if (byte >= 0x40 and byte <= 0x7e) {
                        self.emit(owner, session_id, direction, timestamp_qpc, byte, .observed);
                    } else if (byte == 0x1b) {
                        self.emit(owner, session_id, direction, timestamp_qpc, 0, .malformed);
                        self.begin(.esc, .escape);
                    } else if (byte >= '0' and byte <= '9') {
                        self.has_param = true;
                        const digit: u16 = byte - '0';
                        const mul = @mulWithOverflow(self.current_param, @as(u16, 10));
                        const add = @addWithOverflow(mul[0], digit);
                        if (mul[1] != 0 or add[1] != 0) self.malformed = true else self.current_param = add[0];
                        self.addPayload(byte);
                    } else {
                        if (byte == ';') {
                            self.has_param = true;
                            self.finishParam();
                            self.has_param = true;
                        }
                        self.addPayload(byte);
                    }
                },
                .string => switch (byte) {
                    0x07 => if (self.family == .osc) self.emit(owner, session_id, direction, timestamp_qpc, byte, .observed) else self.addPayload(byte),
                    0x9c => if (!continuation) self.emit(owner, session_id, direction, timestamp_qpc, byte, .observed) else self.addPayload(byte),
                    0x1b => self.state = .string_escape,
                    else => self.addPayload(byte),
                },
                .string_escape => {
                    if (byte == '\\') {
                        self.emit(owner, session_id, direction, timestamp_qpc, byte, .observed);
                    } else {
                        self.emit(owner, session_id, direction, timestamp_qpc, 0, .malformed);
                        self.begin(.esc, .escape);
                        self.observe(owner, session_id, direction, timestamp_qpc, &.{byte});
                    }
                },
            }
        }
    }
};

test "fragmented protocol observations retain metadata without payload" {
    var inspector: Inspector = .{};
    inspector.observe(7, .pty_output, 10, "hi\x1b[31");
    inspector.observe(7, .pty_output, 11, "m\x1b]133;A\x07\x1b_Gabc\x1b\\");
    try std.testing.expectEqual(@as(usize, 3), inspector.len);
    try std.testing.expectEqual(Operation.sgr, inspector.at(0).?.operation);
    try std.testing.expectEqual(@as(u16, 31), inspector.at(0).?.params[0]);
    try std.testing.expectEqual(Operation.prompt, inspector.at(1).?.operation);
    try std.testing.expectEqual(Operation.kitty_graphics, inspector.at(2).?.operation);
    try std.testing.expectEqual(@as(u32, 4), inspector.at(2).?.payload_bytes);
    try std.testing.expectEqual(@as(u64, 7), inspector.at(2).?.session_id);
}

test "bounded history overwrites oldest observations" {
    var inspector: Inspector = .{};
    for (0..Capacity + 5) |_| inspector.observe(1, .pty_output, 0, "\n");
    try std.testing.expectEqual(@as(usize, Capacity), inspector.len);
    try std.testing.expectEqual(@as(u64, 5), inspector.overwritten);
}

test "unknown OSC does not retain text while fragmented" {
    var inspector: Inspector = .{};
    inspector.observe(1, .pty_output, 1, "\x1b]private-title-token");
    try std.testing.expectEqual(@as(u8, 0), inspector.streams[0].prefix_len);
    for (inspector.streams[0].prefix) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    inspector.observe(1, .pty_output, 2, "\x07");
    try std.testing.expectEqual(Operation.string_data, inspector.at(0).?.operation);
}

test "opt-in inspector storage stays under 16 KiB per session" {
    try std.testing.expect(@sizeOf(Inspector) <= 16 * 1024);
    std.debug.print("FANO_PHASE7_INSPECTOR_STORAGE bytes_per_session={d} event_bytes={d} capacity={d}\n", .{ @sizeOf(Inspector), @sizeOf(Event), Capacity });
}
