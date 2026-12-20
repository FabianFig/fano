const std = @import("std");
const w = @import("win32.zig");

extern "kernel32" fn CreateThread(?*w.SECURITY_ATTRIBUTES, usize, *const fn (?*anyopaque) callconv(.winapi) u32, ?*anyopaque, u32, ?*u32) callconv(.winapi) w.HANDLE;

/// Session workers borrow a stable owner until join. Reserve the same 16 MiB
/// stack as std.Thread's default; let Windows commit pages on guard faults.
/// Zig 0.17.1's Windows spawn passes this value as initial commit instead.
pub const Thread = struct {
    handle: w.HANDLE,
    pub const StackReserveBytes = 16 * 1024 * 1024;

    pub fn spawn(comptime function: anytype, context: anytype) !Thread {
        const Entry = struct {
            fn run(raw: ?*anyopaque) callconv(.winapi) u32 {
                function(@as(@TypeOf(context), @ptrCast(@alignCast(raw.?))));
                return 0;
            }
        };
        const handle = CreateThread(null, StackReserveBytes, Entry.run, context, 0x00010000, null) orelse return error.ThreadSpawnFailed;
        return .{ .handle = handle };
    }

    pub fn join(self: Thread) void {
        if (w.WaitForSingleObject(self.handle, w.INFINITE) != 0) @panic("Worker join failed");
        if (w.CloseHandle(self.handle) == 0) @panic("Worker handle close failed");
    }
};

test "reserved worker stack grows and repeated joins reclaim handles" {
    const Probe = struct {
        done: bool = false,
        noinline fn run(self: *@This()) void {
            var buffer: [2 * 1024 * 1024]u8 = undefined;
            @memset(&buffer, 37);
            std.mem.doNotOptimizeAway(&buffer);
            self.done = buffer[0] == 37 and buffer[buffer.len - 1] == 37;
        }
    };
    for (0..100) |_| {
        var probe: Probe = .{};
        const thread = try Thread.spawn(Probe.run, &probe);
        thread.join();
        try std.testing.expect(probe.done);
    }
}
