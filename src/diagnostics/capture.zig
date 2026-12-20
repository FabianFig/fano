const std = @import("std");
const c = @import("ghostty");

pub const Magic = "FANOCAP1";
pub const HeaderBytes: usize = 40;
pub const MaxDataBytes: usize = 512 * 1024;
pub const MaxFileBytes: usize = HeaderBytes + MaxDataBytes;
pub const MaxEvents: u32 = 4096;
pub const MaxDurationSeconds: u64 = 60;
pub const MaxChunkBytes: usize = 32 * 1024;
// Replay allocation admission, independent of serialized byte count.
pub const MaxDimension: u16 = 4096;
pub const MaxCells: u32 = 262144;
fn validDimensions(cols: u16, rows: u16) bool {
    return cols >= 2 and rows >= 1 and cols <= MaxDimension and rows <= MaxDimension and @as(u32, cols) * rows <= MaxCells;
}

fn putInt(comptime T: type, out: []u8, value: T) void {
    for (0..@sizeOf(T)) |i| out[i] = @truncate(value >> @intCast(i * 8));
}

fn getInt(comptime T: type, src: []const u8) T {
    var value: T = 0;
    for (0..@sizeOf(T)) |i| value |= @as(T, src[i]) << @intCast(i * 8);
    return value;
}

/// Raw output only. A Capture exists only after an explicit user action; no
/// keyboard, clipboard or environment input is recorded by this type.
pub const Capture = struct {
    allocator: std.mem.Allocator,
    session_id: u64,
    initial_cols: u16,
    initial_rows: u16,
    qpc_hz: u64,
    started_qpc: i64,
    data: std.ArrayListUnmanaged(u8) = .empty,
    events: u32 = 0,
    recording: bool = true,
    truncated: bool = false,

    pub fn init(allocator: std.mem.Allocator, session_id: u64, qpc_hz: u64, now_qpc: i64, cols: u16, rows: u16) Capture {
        return .{ .allocator = allocator, .session_id = session_id, .qpc_hz = @max(1, qpc_hz), .started_qpc = now_qpc, .initial_cols = cols, .initial_rows = rows };
    }

    pub fn deinit(self: *Capture) void {
        @memset(self.data.allocatedSlice(), 0);
        self.data.deinit(self.allocator);
        self.* = undefined;
    }

    /// Poll on a UI timer even when no output arrives. At the exact deadline,
    /// append still admits a record; a later timer tick ends recording.
    pub fn expire(self: *Capture, now_qpc: i64) bool {
        if (!self.recording) return false;
        const elapsed = @max(0, @as(i128, now_qpc) - self.started_qpc);
        if (elapsed <= @as(i128, self.qpc_hz) * MaxDurationSeconds) return false;
        self.recording = false;
        self.truncated = true;
        return true;
    }

    pub fn stop(self: *Capture) void {
        self.recording = false;
    }

    pub fn append(self: *Capture, now_qpc: i64, bytes: []const u8) void {
        var offset: usize = 0;
        while (offset < bytes.len and self.recording) {
            const end = @min(bytes.len, offset + MaxChunkBytes);
            self.appendRecord(now_qpc, bytes[offset..end], false);
            offset = end;
        }
    }

    pub fn appendResize(self: *Capture, now_qpc: i64, cols: u16, rows: u16) void {
        if (!validDimensions(cols, rows)) {
            self.truncated = true;
            self.recording = false;
            return;
        }
        var payload: [4]u8 = undefined;
        putInt(u16, payload[0..2], cols);
        putInt(u16, payload[2..4], rows);
        self.appendRecord(now_qpc, &payload, true);
    }

    fn appendRecord(self: *Capture, now_qpc: i64, bytes: []const u8, is_resize: bool) void {
        if (!self.recording or bytes.len == 0) return;
        const elapsed: u64 = @intCast(@max(0, @as(i128, now_qpc) - self.started_qpc));
        const duration_limit = @mulWithOverflow(self.qpc_hz, MaxDurationSeconds);
        if (duration_limit[1] != 0 or elapsed > duration_limit[0] or self.events == MaxEvents or
            bytes.len > MaxChunkBytes or self.data.items.len + 12 + bytes.len > MaxDataBytes)
        {
            self.truncated = true;
            self.recording = false;
            return;
        }
        // Allocate once so growth never leaves freed copies of sensitive output.
        self.data.ensureTotalCapacityPrecise(self.allocator, MaxDataBytes) catch {
            self.truncated = true;
            self.recording = false;
            return;
        };
        const old_len = self.data.items.len;
        self.data.resize(self.allocator, old_len + 12 + bytes.len) catch {
            self.truncated = true;
            self.recording = false;
            return;
        };
        putInt(u64, self.data.items[old_len..][0..8], elapsed);
        putInt(u32, self.data.items[old_len + 8 ..][0..4], @as(u32, @intCast(bytes.len)) | (if (is_resize) @as(u32, 0x80000000) else 0));
        @memcpy(self.data.items[old_len + 12 ..][0..bytes.len], bytes);
        self.events += 1;
    }

    pub fn serialize(self: *const Capture, allocator: std.mem.Allocator) ![]u8 {
        const output = try allocator.alloc(u8, HeaderBytes + self.data.items.len);
        @memset(output, 0);
        @memcpy(output[0..8], Magic);
        putInt(u16, output[8..10], 1);
        putInt(u16, output[10..12], if (self.truncated) 1 else 0);
        putInt(u64, output[12..20], self.session_id);
        putInt(u64, output[20..28], self.qpc_hz);
        putInt(u32, output[28..32], self.events);
        putInt(u32, output[32..36], @intCast(self.data.items.len));
        putInt(u16, output[36..38], self.initial_cols);
        putInt(u16, output[38..40], self.initial_rows);
        @memcpy(output[HeaderBytes..], self.data.items);
        return output;
    }
};

pub const ParseError = error{ InvalidHeader, UnsupportedVersion, TooLarge, InvalidRecord };

pub const Record = struct { elapsed_qpc: u64, bytes: []const u8, is_resize: bool };

pub const View = struct {
    session_id: u64,
    initial_cols: u16,
    initial_rows: u16,
    qpc_hz: u64,
    truncated: bool,
    data: []const u8,
    count: u32,
    cursor: usize = 0,
    index: u32 = 0,

    pub fn restart(self: *View) void {
        self.cursor = 0;
        self.index = 0;
    }

    pub fn next(self: *View) ?Record {
        if (self.index >= self.count) return null;
        const elapsed = getInt(u64, self.data[self.cursor..][0..8]);
        const encoded = getInt(u32, self.data[self.cursor + 8 ..][0..4]);
        const length = encoded & 0x7fffffff;
        self.cursor += 12;
        const bytes = self.data[self.cursor .. self.cursor + length];
        self.cursor += length;
        self.index += 1;
        return .{ .elapsed_qpc = elapsed, .bytes = bytes, .is_resize = (encoded & 0x80000000) != 0 };
    }
};

pub fn parse(file: []const u8) ParseError!View {
    if (file.len < HeaderBytes or !std.mem.eql(u8, file[0..8], Magic)) return error.InvalidHeader;
    if (file.len > MaxFileBytes) return error.TooLarge;
    if (getInt(u16, file[8..10]) != 1) return error.UnsupportedVersion;
    const flags = getInt(u16, file[10..12]);
    if ((flags & ~@as(u16, 1)) != 0) return error.InvalidHeader;
    const session_id = getInt(u64, file[12..20]);
    const initial_cols = getInt(u16, file[36..38]);
    const initial_rows = getInt(u16, file[38..40]);
    const qpc_hz = getInt(u64, file[20..28]);
    const count = getInt(u32, file[28..32]);
    const data_len = getInt(u32, file[32..36]);
    if (session_id == 0 or qpc_hz == 0 or !validDimensions(initial_cols, initial_rows) or count > MaxEvents or data_len > MaxDataBytes) return error.InvalidHeader;
    if (file.len != HeaderBytes + data_len) return error.InvalidHeader;
    const data = file[HeaderBytes..];
    var cursor: usize = 0;
    var elapsed_before: u64 = 0;
    for (0..count) |_| {
        if (data.len - cursor < 12) return error.InvalidRecord;
        const elapsed = getInt(u64, data[cursor..][0..8]);
        const encoded = getInt(u32, data[cursor + 8 ..][0..4]);
        const length = encoded & 0x7fffffff;
        const is_resize = (encoded & 0x80000000) != 0;
        if (length == 0 or length > MaxChunkBytes or (is_resize and length != 4) or elapsed < elapsed_before or cursor + 12 + length > data.len) return error.InvalidRecord;
        if (is_resize and !validDimensions(getInt(u16, data[cursor + 12 ..][0..2]), getInt(u16, data[cursor + 14 ..][0..2]))) return error.InvalidRecord;
        if (elapsed > qpc_hz *| MaxDurationSeconds) return error.InvalidRecord;
        cursor += 12 + length;
        elapsed_before = elapsed;
    }
    if (cursor != data.len) return error.InvalidRecord;
    return .{ .session_id = session_id, .initial_cols = initial_cols, .initial_rows = initial_rows, .qpc_hz = qpc_hz, .truncated = flags == 1, .data = data, .count = count };
}

/// Isolated Ghostty state. There is no PTY, shell, clipboard callback, URL
/// opener, filesystem callback or live Session reference.
pub const OfflineReplay = struct {
    view: View,
    terminal: c.GhosttyTerminal = null,

    pub fn init(view: View) !OfflineReplay {
        if (!validDimensions(view.initial_cols, view.initial_rows)) return error.InvalidHeader;
        var result: OfflineReplay = .{ .view = view };
        if (c.ghostty_terminal_new(null, &result.terminal, view.initial_cols, view.initial_rows) != c.GHOSTTY_SUCCESS) return error.EngineInitFailed;
        var storage_limit: usize = 0;
        _ = c.ghostty_terminal_set(result.terminal, c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &storage_limit);
        var medium_file: bool = false;
        var medium_shared: bool = false;
        var apc_kitty_max: usize = 1;
        var apc_max: usize = 256;
        _ = c.ghostty_terminal_set(result.terminal, c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_FILE, &medium_file);
        _ = c.ghostty_terminal_set(result.terminal, c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_SHARED_MEM, &medium_shared);
        _ = c.ghostty_terminal_set(result.terminal, c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_TEMP_FILE, null);
        _ = c.ghostty_terminal_set(result.terminal, c.GHOSTTY_TERMINAL_OPT_APC_MAX_BYTES_KITTY, &apc_kitty_max);
        _ = c.ghostty_terminal_set(result.terminal, c.GHOSTTY_TERMINAL_OPT_APC_MAX_BYTES, &apc_max);
        _ = c.ghostty_terminal_set(result.terminal, c.GHOSTTY_TERMINAL_OPT_CLIPBOARD_READ, null);
        _ = c.ghostty_terminal_set(result.terminal, c.GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE, null);
        _ = c.ghostty_terminal_set(result.terminal, c.GHOSTTY_TERMINAL_OPT_RESIZE_WINDOW, null);
        return result;
    }

    pub fn deinit(self: *OfflineReplay) void {
        if (self.terminal != null) c.ghostty_terminal_free(self.terminal);
        self.terminal = null;
    }

    pub fn step(self: *OfflineReplay) bool {
        const record = self.view.next() orelse return false;
        if (record.is_resize) {
            _ = c.ghostty_terminal_resize(self.terminal, getInt(u16, record.bytes[0..2]), getInt(u16, record.bytes[2..4]), 1, 1);
        } else c.ghostty_terminal_vt_write(self.terminal, record.bytes.ptr, record.bytes.len);
        return true;
    }

    pub fn cursor(self: *const OfflineReplay) struct { x: u16, y: u16 } {
        var x: u16 = 0;
        var y: u16 = 0;
        _ = c.ghostty_terminal_get(self.terminal, c.GHOSTTY_TERMINAL_DATA_CURSOR_X, &x);
        _ = c.ghostty_terminal_get(self.terminal, c.GHOSTTY_TERMINAL_DATA_CURSOR_Y, &y);
        return .{ .x = x, .y = y };
    }

    pub fn restart(self: *OfflineReplay) !void {
        self.deinit();
        self.view.restart();
        const fresh = try init(self.view);
        self.* = fresh;
    }
};

test "bounded raw capture round trips and isolated replay steps" {
    var cap = Capture.init(std.testing.allocator, 7, 10_000_000, 100, 40, 8);
    defer cap.deinit();
    cap.append(100, "hello");
    cap.append(200, "\x1b[31mworld");
    cap.stop();
    const file = try cap.serialize(std.testing.allocator);
    defer std.testing.allocator.free(file);
    var view = try parse(file);
    try std.testing.expectEqual(@as(u32, 2), view.count);
    try std.testing.expectEqualStrings("hello", view.next().?.bytes);
    view.restart();
    var replay = try OfflineReplay.init(view);
    defer replay.deinit();
    try std.testing.expect(replay.step());
    try std.testing.expect(replay.step());
    try std.testing.expect(!replay.step());
    try replay.restart();
    try std.testing.expect(replay.step());
}

test "capture validation rejects malformed lengths and version" {
    var cap = Capture.init(std.testing.allocator, 1, 10_000_000, 0, 40, 8);
    defer cap.deinit();
    cap.append(1, "x");
    const file = try cap.serialize(std.testing.allocator);
    defer std.testing.allocator.free(file);
    file[8] = 2;
    try std.testing.expectError(error.UnsupportedVersion, parse(file));
    file[8] = 1;
    file[32] = 0xff;
    try std.testing.expectError(error.InvalidHeader, parse(file));
}

test "large PTY read is split into bounded records" {
    var cap = Capture.init(std.testing.allocator, 2, 10_000_000, 0, 80, 24);
    defer cap.deinit();
    const bytes = try std.testing.allocator.alloc(u8, MaxChunkBytes + 17);
    defer std.testing.allocator.free(bytes);
    @memset(bytes, 'x');
    cap.append(1, bytes);
    try std.testing.expectEqual(@as(u32, 2), cap.events);
    try std.testing.expect(!cap.truncated);
    const file = try cap.serialize(std.testing.allocator);
    defer std.testing.allocator.free(file);
    var view = try parse(file);
    try std.testing.expectEqual(@as(usize, MaxChunkBytes), view.next().?.bytes.len);
    try std.testing.expectEqual(@as(usize, 17), view.next().?.bytes.len);
}
