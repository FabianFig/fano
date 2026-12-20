const std = @import("std");
const c = @import("ghostty");
const H = ?*anyopaque;
const Mem = extern struct { cb: u32 = @sizeOf(Mem), faults: u32 = 0, peak_ws: usize = 0, ws: usize = 0, peak_pool: usize = 0, pool: usize = 0, peak_nonpool: usize = 0, nonpool: usize = 0, pagefile: usize = 0, peak_pagefile: usize = 0, private: usize = 0 };
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) H;
extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
extern "psapi" fn GetProcessMemoryInfo(H, *Mem, u32) callconv(.winapi) i32;
extern "kernel32" fn CreateThread(?*anyopaque, usize, *const fn (?*anyopaque) callconv(.winapi) u32, ?*anyopaque, u32, ?*u32) callconv(.winapi) H;
extern "kernel32" fn WaitForSingleObject(H, u32) callconv(.winapi) u32;
extern "kernel32" fn CloseHandle(H) callconv(.winapi) i32;
fn reservedWorker(_: ?*anyopaque) callconv(.winapi) u32 {
    worker();
    return 0;
}
var stop: std.atomic.Value(bool) = .init(false);
fn worker() void {
    while (!stop.load(.acquire)) Sleep(1);
}
fn snapshot(label: []const u8) void {
    var m: Mem = .{};
    _ = GetProcessMemoryInfo(GetCurrentProcess(), &m, @sizeOf(Mem));
    std.debug.print("{s},private={d},working_set={d}\n", .{ label, m.private, m.ws });
}
pub fn main() !void {
    snapshot("baseline");
    for ([_]usize{ 0, 1024 * 1024, 64 * 1024 * 1024, 128 * 1024 * 1024 }) |limit| {
        var term: c.GhosttyTerminal = null;
        if (c.ghostty_terminal_new(null, &term, 118, 31) != c.GHOSTTY_SUCCESS) return error.EngineInit;
        snapshot("engine_new");
        if (c.ghostty_terminal_set(term, c.GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &limit) != c.GHOSTTY_SUCCESS) return error.SetLimitFailed;
        std.debug.print("scrollback_limit={d}\n", .{limit});
        snapshot("engine_limit");
        const text = "synthetic line\r\n";
        for (0..10000) |_| c.ghostty_terminal_vt_write(term, text.ptr, text.len);
        snapshot("engine_10000_lines");
        var scrollbar: c.GhosttyTerminalScrollbar = .{ .total = 0, .offset = 0, .len = 0 };
        if (c.ghostty_terminal_get(term, c.GHOSTTY_TERMINAL_DATA_SCROLLBAR, &scrollbar) != c.GHOSTTY_SUCCESS) return error.ScrollbarFailed;
        std.debug.print("retained_total_rows={d}\n", .{scrollbar.total});
        c.ghostty_terminal_free(term);
        snapshot("engine_free");
    }
    for ([_]usize{ 16 * 1024 * 1024, 1024 * 1024 }) |stack| {
        stop.store(false, .release);
        var threads: [4]std.Thread = undefined;
        for (&threads, 0..) |*t, i| {
            t.* = try std.Thread.spawn(.{ .stack_size = stack }, worker, .{});
            std.debug.print("thread_stack={d},count={d}\n", .{ stack, i + 1 });
            snapshot("thread_live");
        }
        stop.store(true, .release);
        for (threads) |t| t.join();
        snapshot("threads_joined");
    }
    stop.store(false, .release);
    var handles: [4]H = undefined;
    for (&handles, 0..) |*handle, i| {
        handle.* = CreateThread(null, 16 * 1024 * 1024, reservedWorker, null, 0x10000, null) orelse return error.ThreadInit;
        std.debug.print("reserved_stack=16777216,count={d}\n", .{i + 1});
        snapshot("reserved_thread_live");
    }
    stop.store(true, .release);
    for (handles) |handle| {
        _ = WaitForSingleObject(handle, 0xffffffff);
        _ = CloseHandle(handle);
    }
    snapshot("reserved_threads_joined");
}
