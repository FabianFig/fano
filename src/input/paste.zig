const std = @import("std");

// Fits one atomic admission in the existing 256 KiB input queue, including
// framing and explicit final submission. No clipboard persistence or snapshots.
pub const MaxBytes = 64 * 1024;

pub const Buffer = struct {
    allocator: std.mem.Allocator,
    bytes: []u8,
    len: usize = 0,
    cursor: usize = 0,
    select_all: bool = false,
    session_id: u64,
    alternate: bool,
    read_only: bool = false,

    pub fn init(allocator: std.mem.Allocator, initial: []const u8, session_id: u64, alternate: bool) !Buffer {
        if (initial.len > MaxBytes) return error.PasteTooLarge;
        if (!std.unicode.utf8ValidateSlice(initial)) return error.InvalidUtf8;
        var result: Buffer = .{ .allocator = allocator, .bytes = try allocator.alloc(u8, MaxBytes), .session_id = session_id, .alternate = alternate };
        errdefer result.deinit();
        try result.insert(initial);
        return result;
    }

    pub fn deinit(self: *Buffer) void {
        @memset(self.bytes, 0);
        self.allocator.free(self.bytes);
        self.* = undefined;
    }

    pub fn text(self: *const Buffer) []const u8 {
        return self.bytes[0..self.len];
    }

    // Canonical LF, including CRLF and trailing/blank lines. Render no control
    // or escape characters, and never allow a pasted delimiter to end framing.
    pub fn insert(self: *Buffer, input: []const u8) !void {
        if (self.read_only) return;
        if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
        const retained = if (self.select_all) 0 else self.len;
        if (input.len > MaxBytes - retained) return error.PasteTooLarge;
        // Allocate before changing an existing selection: OOM preserves text.
        const normalized = try self.allocator.alloc(u8, input.len);
        defer {
            @memset(normalized, 0);
            self.allocator.free(normalized);
        }
        if (self.select_all) {
            @memset(self.bytes[0..self.len], 0);
            self.len = 0;
            self.cursor = 0;
            self.select_all = false;
        }
        // One bounded temporary avoids aliasing/partial edits on failure.
        var n: usize = 0;
        var i: usize = 0;
        while (i < input.len) {
            const size = try std.unicode.utf8ByteSequenceLength(input[i]);
            const cp = try std.unicode.utf8Decode(input[i..][0..size]);
            if (cp == '\r') {
                normalized[n] = '\n';
                n += 1;
                if (i + 1 < input.len and input[i + 1] == '\n') i += 1;
            } else if ((cp < 0x20 and cp != '\n' and cp != '\t') or (cp >= 0x7f and cp <= 0x9f)) {
                normalized[n] = ' ';
                n += 1;
            } else {
                @memcpy(normalized[n..][0..size], input[i..][0..size]);
                n += size;
            }
            i += size;
        }
        std.mem.copyBackwards(u8, self.bytes[self.cursor + n .. self.len + n], self.bytes[self.cursor..self.len]);
        @memcpy(self.bytes[self.cursor..][0..n], normalized[0..n]);
        self.len += n;
        self.cursor += n;
    }

    pub fn left(self: *Buffer) void {
        self.select_all = false;
        if (self.cursor == 0) return;
        self.cursor -= 1;
        while (self.cursor > 0 and (self.bytes[self.cursor] & 0xc0) == 0x80) self.cursor -= 1;
    }

    pub fn right(self: *Buffer) void {
        self.select_all = false;
        if (self.cursor < self.len) self.cursor += std.unicode.utf8ByteSequenceLength(self.bytes[self.cursor]) catch 1;
    }

    pub fn home(self: *Buffer, entire: bool) void {
        self.select_all = false;
        if (entire) self.cursor = 0 else while (self.cursor > 0 and self.bytes[self.cursor - 1] != '\n') self.left();
    }

    pub fn end(self: *Buffer, entire: bool) void {
        self.select_all = false;
        if (entire) self.cursor = self.len else while (self.cursor < self.len and self.bytes[self.cursor] != '\n') self.right();
    }

    pub fn vertical(self: *Buffer, down: bool) void {
        const old = self.cursor;
        self.home(false);
        const start = self.cursor;
        const column = std.unicode.utf8CountCodepoints(self.bytes[start..old]) catch 0;
        if (down) {
            self.end(false);
            if (self.cursor < self.len) self.right();
        } else if (start > 0) {
            self.left();
            self.home(false);
        }
        for (0..column) |_| {
            if (self.cursor == self.len or self.bytes[self.cursor] == '\n') break;
            self.right();
        }
    }

    pub fn page(self: *Buffer, down: bool) void {
        for (0..64) |_| {
            if (down) self.right() else self.left();
        }
    }

    pub fn erase(self: *Buffer, backwards: bool) void {
        if (self.read_only) return;
        if (self.select_all) {
            @memset(self.bytes[0..self.len], 0);
            self.len = 0;
            self.cursor = 0;
            self.select_all = false;
            return;
        }
        const old = self.cursor;
        if (backwards) self.left() else self.right();
        const start = @min(old, self.cursor);
        const stop = @max(old, self.cursor);
        std.mem.copyForwards(u8, self.bytes[start .. self.len - (stop - start)], self.bytes[stop..self.len]);
        @memset(self.bytes[self.len - (stop - start) .. self.len], 0);
        self.len -= stop - start;
        self.cursor = start;
    }
};
