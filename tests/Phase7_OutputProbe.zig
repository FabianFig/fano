const std = @import("std");
const H = ?*anyopaque;
extern "kernel32" fn GetStdHandle(u32) callconv(.winapi) H;
extern "kernel32" fn GetConsoleMode(H, *u32) callconv(.winapi) i32;
extern "kernel32" fn SetConsoleMode(H, u32) callconv(.winapi) i32;
extern "kernel32" fn ReadFile(H, [*]u8, u32, *u32, ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn WriteFile(H, [*]const u8, u32, *u32, ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, H) callconv(.winapi) H;
extern "kernel32" fn FlushFileBuffers(H) callconv(.winapi) i32;
extern "kernel32" fn CloseHandle(H) callconv(.winapi) i32;
extern "kernel32" fn QueryPerformanceCounter(*i64) callconv(.winapi) i32;
extern "kernel32" fn QueryPerformanceFrequency(*i64) callconv(.winapi) i32;
extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
var stop: std.atomic.Value(bool) = .init(false);
fn write(handle: H, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        var n: u32 = 0;
        if (WriteFile(handle, bytes[offset..].ptr, @intCast(bytes.len - offset), &n, null) == 0 or n == 0) return error.WriteFailed;
        offset += n;
    }
}
fn block() [32768]u8 {
    var bytes: [32768]u8 = undefined;
    for (0..512) |i| @memcpy(bytes[i * 64 ..][0..64], "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789\r\n");
    return bytes;
}
fn traffic() void {
    const data = block();
    const out = GetStdHandle(0xfffffff5);
    while (!stop.load(.acquire)) {
        write(out, &data) catch return;
        Sleep(1);
    }
}
fn put(comptime T: type, bytes: []u8, value: T) void {
    for (0..@sizeOf(T)) |i| bytes[i] = @truncate(value >> @intCast(i * 8));
}
pub fn main(init: std.process.Init.Minimal) !void {
    var args = try init.args.iterateAllocator(std.heap.page_allocator);
    defer args.deinit();
    _ = args.next();
    const mode = args.next() orelse return error.MissingMode;
    const out = GetStdHandle(0xfffffff5);
    const input = GetStdHandle(0xfffffff6);
    if (std.mem.eql(u8, mode, "--flood")) {
        const n = try std.fmt.parseInt(usize, args.next() orelse return error.MissingSize, 10);
        var mode_bits: u32 = 0;
        if (GetConsoleMode(input, &mode_bits) == 0 or SetConsoleMode(input, mode_bits & ~@as(u32, 7)) == 0) return error.ConsoleMode;
        var gate: [1]u8 = undefined;
        var got_gate: u32 = 0;
        if (ReadFile(input, &gate, 1, &got_gate, null) == 0 or got_gate != 1 or gate[0] != 'g') return error.StartGate;
        var started: i64 = 0;
        _ = QueryPerformanceCounter(&started);
        const bytes = block();
        var offset: usize = 0;
        while (offset < n) {
            const size = @min(bytes.len, n - offset);
            try write(out, bytes[0..size]);
            offset += size;
        }
        var ended: i64 = 0;
        _ = QueryPerformanceCounter(&ended);
        var buffer: [160]u8 = undefined;
        try write(out, try std.fmt.bufPrint(&buffer, "P7_DONE_{d}\r\nP7_SOURCE_QPC {d} {d}\r\n", .{ n, started, ended }));
        var b: [1]u8 = undefined;
        var got: u32 = 0;
        _ = ReadFile(input, &b, 1, &got, null);
        return;
    }
    if (!std.mem.eql(u8, mode, "--echo")) return error.UnknownMode;
    const path = args.next() orelse return error.MissingPath;
    const busy = std.mem.eql(u8, args.next() orelse "idle", "busy");
    var original: u32 = 0;
    if (GetConsoleMode(input, &original) == 0) return error.ConsoleMode;
    if (SetConsoleMode(input, original & ~@as(u32, 7)) == 0) return error.ConsoleMode;
    defer _ = SetConsoleMode(input, original);
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, path);
    defer std.heap.page_allocator.free(wide);
    const trace = CreateFileW(wide, 0x40000000, 1, null, 2, 0x80, null);
    if (trace == null or trace == @as(H, @ptrFromInt(std.math.maxInt(usize)))) return error.TraceOpen;
    defer _ = CloseHandle(trace);
    var worker: ?std.Thread = null;
    if (busy) worker = try std.Thread.spawn(.{}, traffic, .{});
    defer {
        stop.store(true, .release);
        if (worker) |t| t.join();
    }
    var header: [16]u8 = @splat(0);
    @memcpy(header[0..8], "P7TRACE1");
    var hz: i64 = 0;
    _ = QueryPerformanceFrequency(&hz);
    put(u64, header[8..16], @intCast(hz));
    try write(trace, &header);
    _ = FlushFileBuffers(trace);
    var index: u32 = 0;
    while (true) {
        var bytes: [32]u8 = undefined;
        var n: u32 = 0;
        if (ReadFile(input, &bytes, 32, &n, null) == 0 or n == 0) break;
        var qpc: i64 = 0;
        _ = QueryPerformanceCounter(&qpc);
        for (bytes[0..n]) |byte| {
            var record: [16]u8 = @splat(0);
            put(u32, record[0..4], index);
            record[4] = byte;
            put(u64, record[8..16], @intCast(qpc));
            try write(trace, &record);
            index += 1;
        }
        _ = FlushFileBuffers(trace);
    }
}
