const std = @import("std");
const w = @import("platform/win32.zig");

extern "kernel32" fn CreateEventW(?*const w.SECURITY_ATTRIBUTES, w.BOOL, w.BOOL, ?[*:0]const u16) callconv(.winapi) w.HANDLE;
extern "kernel32" fn OpenEventW(w.DWORD, w.BOOL, [*:0]const u16) callconv(.winapi) w.HANDLE;
extern "kernel32" fn SetEvent(w.HANDLE) callconv(.winapi) w.BOOL;

pub const Result = enum { waiting, started, partial, failed, unknown };
const prefix = "Local\\Fano.WorkspaceStartup.";
var sequence: std.atomic.Value(u64) = .init(0);

/// Two one-shot notifications only: local native-window/PTY setup completed,
/// or local setup completed with failed panes. No commands or paths travel on
/// this channel. Shell prompt/application readiness is deliberately not claimed.
pub const Ticket = struct {
    name: [128]u8 = undefined,
    name_len: usize = 0,
    ready: w.HANDLE = null,
    partial: w.HANDLE = null,
    process: w.HANDLE = null,
    started_ms: u64 = 0,

    pub fn init() !Ticket {
        var self: Ticket = .{ .started_ms = w.GetTickCount64() };
        errdefer self.deinit();
        const name = try std.fmt.bufPrint(&self.name, prefix ++ "{d}.{d}.{d}", .{ w.GetCurrentProcessId(), self.started_ms, sequence.fetchAdd(1, .monotonic) });
        self.name_len = name.len;
        self.ready = try create(name, ".ready");
        self.partial = try create(name, ".partial");
        return self;
    }

    pub fn deinit(self: *Ticket) void {
        if (self.ready != null) _ = w.CloseHandle(self.ready);
        if (self.partial != null) _ = w.CloseHandle(self.partial);
        if (self.process != null) _ = w.CloseHandle(self.process);
        self.ready = null;
        self.partial = null;
        self.process = null;
    }

    pub fn poll(self: *const Ticket, now_ms: u64) Result {
        if (w.WaitForSingleObject(self.partial, 0) == w.WAIT_OBJECT_0) return .partial;
        if (w.WaitForSingleObject(self.ready, 0) == w.WAIT_OBJECT_0) return .started;
        if (self.process != null and w.WaitForSingleObject(self.process, 0) == w.WAIT_OBJECT_0) return .failed;
        if (now_ms -| self.started_ms >= 30_000) return .unknown;
        return .waiting;
    }
};

fn eventName(name: []const u8, suffix: []const u8, buf: *[160]u16) ![:0]const u16 {
    if (!std.mem.startsWith(u8, name, prefix) or name.len > 128) return error.InvalidStartupTicket;
    for (name[prefix.len..]) |ch| if (ch != '.' and !std.ascii.isDigit(ch)) return error.InvalidStartupTicket;
    for (name, 0..) |ch, i| buf[i] = ch;
    for (suffix, 0..) |ch, i| buf[name.len + i] = ch;
    const len = name.len + suffix.len;
    buf[len] = 0;
    return buf[0..len :0];
}

fn create(name: []const u8, suffix: []const u8) !w.HANDLE {
    var buf: [160]u16 = undefined;
    const wide = try eventName(name, suffix, &buf);
    const handle = CreateEventW(null, 1, 0, wide.ptr) orelse return error.StartupEventFailed;
    if (w.GetLastError() == w.ERROR_ALREADY_EXISTS) {
        _ = w.CloseHandle(handle);
        return error.StartupEventCollision;
    }
    return handle;
}

pub fn signal(name: []const u8, partial: bool) void {
    var buf: [160]u16 = undefined;
    const wide = eventName(name, if (partial) ".partial" else ".ready", &buf) catch return;
    const handle = OpenEventW(2, 0, wide.ptr) orelse return;
    defer _ = w.CloseHandle(handle);
    _ = SetEvent(handle);
}

test "startup tickets distinguish pending ready partial timeout and cancellation without leaks" {
    var before: u32 = 0;
    _ = w.GetProcessHandleCount(w.GetCurrentProcess(), &before);
    for (0..16) |_| {
        var ready = try Ticket.init();
        defer ready.deinit();
        try std.testing.expectEqual(Result.waiting, ready.poll(ready.started_ms));
        try std.testing.expectEqual(Result.unknown, ready.poll(ready.started_ms + 30_000));
        signal(ready.name[0..ready.name_len], false);
        try std.testing.expectEqual(Result.started, ready.poll(ready.started_ms));
        var partial = try Ticket.init();
        defer partial.deinit();
        signal(partial.name[0..partial.name_len], true);
        try std.testing.expectEqual(Result.partial, partial.poll(partial.started_ms));
    }
    var after: u32 = 0;
    _ = w.GetProcessHandleCount(w.GetCurrentProcess(), &after);
    try std.testing.expectEqual(before, after);
}
