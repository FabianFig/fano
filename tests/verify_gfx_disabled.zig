const std = @import("std");
const c = @import("ghostty");

extern "c" fn malloc(usize) ?*anyopaque;
extern "c" fn free(?*anyopaque) void;

fn check(res: c.GhosttyResult) !void {
    if (res != c.GHOSTTY_SUCCESS) {
        std.debug.print("Ghostty failure status={d}\n", .{res});
        return error.GhosttyFailure;
    }
}

fn getData(comptime T: type, term: c.GhosttyTerminal, key: c_int) !T {
    var val: T = std.mem.zeroes(T);
    try check(c.ghostty_terminal_get(term, @intCast(key), @ptrCast(&val)));
    return val;
}

const Budget = struct {
    const Header = struct { base: *anyopaque, requested: usize, charged: usize };
    const overhead = @sizeOf(Header);
    cap: usize = 4 * 1024 * 1024,
    live: usize = 0,
    peak: usize = 0,
    requests: usize = 0,
    largest: usize = 0,
    denied: usize = 0,
    errors: usize = 0,

    const vtable: c.GhosttyAllocatorVtable = .{
        .alloc = allocate,
        .resize = null,
        .remap = null,
        .free = release,
    };

    fn allocate(ctx: ?*anyopaque, size: usize, log_alignment: u8, _: usize) callconv(.c) ?*anyopaque {
        const self: *Budget = @ptrCast(@alignCast(ctx orelse return null));
        self.requests += 1;
        self.largest = @max(self.largest, size);
        if (log_alignment > 20) {
            self.denied += 1;
            return null;
        }
        const alignment = @max(@alignOf(Header), @as(usize, 1) << @intCast(log_alignment));
        const charge = std.math.add(usize, size, overhead + alignment - 1) catch {
            self.denied += 1;
            return null;
        };
        if (charge > self.cap -| self.live) {
            self.denied += 1;
            return null;
        }
        const base = malloc(charge) orelse {
            self.denied += 1;
            return null;
        };
        const aligned = std.mem.alignForward(usize, @intFromPtr(base) + overhead, alignment);
        const header: *Header = @ptrFromInt(aligned - overhead);
        header.* = .{ .base = base, .requested = size, .charged = charge };
        self.live += charge;
        self.peak = @max(self.peak, self.live);
        return @ptrFromInt(aligned);
    }

    fn release(ctx: ?*anyopaque, ptr: ?*anyopaque, size: usize, _: u8, _: usize) callconv(.c) void {
        const self: *Budget = @ptrCast(@alignCast(ctx orelse return));
        const address = ptr orelse {
            self.errors += 1;
            return;
        };
        const header: *const Header = @ptrFromInt(@intFromPtr(address) - overhead);
        if (header.requested != size or header.charged > self.live) self.errors += 1;
        self.live -|= header.charged;
        free(header.base);
    }

    fn resetPhaseCounters(self: *Budget) void {
        self.requests = 0;
        self.largest = 0;
        self.denied = 0;
        self.peak = self.live;
    }
};

const ReplyCapture = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,
    fn onWrite(_: c.GhosttyTerminal, ctx: ?*anyopaque, ptr: [*c]const u8, len: usize) callconv(.c) void {
        const self: *ReplyCapture = @ptrCast(@alignCast(ctx orelse return));
        const n = @min(len, self.buf.len - self.len);
        if (n > 0) {
            @memcpy(self.buf[self.len..][0..n], ptr[0..n]);
            self.len += n;
        }
    }
};

fn applyHardenedDefaults(term: c.GhosttyTerminal) !void {
    var storage_cap: u64 = 0;
    try check(c.ghostty_terminal_set(term, c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &storage_cap));
    var medium_file: bool = false;
    try check(c.ghostty_terminal_set(term, c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_FILE, &medium_file));
    var medium_shm: bool = false;
    try check(c.ghostty_terminal_set(term, c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_SHARED_MEM, &medium_shm));
    try check(c.ghostty_terminal_set(term, c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_TEMP_FILE, null));
    var apc_kitty_max: usize = 1;
    try check(c.ghostty_terminal_set(term, c.GHOSTTY_TERMINAL_OPT_APC_MAX_BYTES_KITTY, &apc_kitty_max));
    var apc_max: usize = 256;
    try check(c.ghostty_terminal_set(term, c.GHOSTTY_TERMINAL_OPT_APC_MAX_BYTES, &apc_max));
}

fn assertDisabledReadback(term: c.GhosttyTerminal, rstate: c.GhosttyRenderState, label: []const u8) !void {
    const cap = try getData(u64, term, c.GHOSTTY_TERMINAL_DATA_KITTY_IMAGE_STORAGE_LIMIT);
    const mf = try getData(bool, term, c.GHOSTTY_TERMINAL_DATA_KITTY_IMAGE_MEDIUM_FILE);
    const mshm = try getData(bool, term, c.GHOSTTY_TERMINAL_DATA_KITTY_IMAGE_MEDIUM_SHARED_MEM);
    const mtmp = try getData(c.GhosttyString, term, c.GHOSTTY_TERMINAL_DATA_KITTY_IMAGE_MEDIUM_TEMP_FILE);
    if (cap != 0 or mf or mshm or mtmp.len != 0) {
        std.debug.print("FAIL readback ({s}): cap={d} file={any} shm={any} tmp_len={d}\n", .{ label, cap, mf, mshm, mtmp.len });
        return error.GraphicsNotDisabled;
    }

    const storage = try getData(c.GhosttyKittyGraphics, term, c.GHOSTTY_TERMINAL_DATA_KITTY_GRAPHICS);
    if (c.ghostty_kitty_graphics_image(storage, 31) != null or c.ghostty_kitty_graphics_image(storage, 32) != null) {
        std.debug.print("FAIL stored image present ({s})\n", .{label});
        return error.StoredImagePresent;
    }

    try check(c.ghostty_render_state_update(rstate, term));
    var imgs: c.GhosttyRenderStateImageIterator = null;
    try check(c.ghostty_render_state_image_iterator_new(null, &imgs));
    defer c.ghostty_render_state_image_iterator_free(imgs);
    try check(c.ghostty_render_state_get(rstate, c.GHOSTTY_RENDER_STATE_DATA_IMAGE_ITERATOR, @ptrCast(&imgs)));
    if (c.ghostty_render_state_image_iterator_next(imgs)) {
        std.debug.print("FAIL render placement present ({s})\n", .{label});
        return error.RenderPlacementPresent;
    }
}

pub fn main() !void {
    const ver = std.mem.span(c.ghostty_version());
    if (!std.mem.eql(u8, ver, "1.1.0")) return error.UnexpectedVersion;

    var budget = Budget{};
    const alloc: c.GhosttyAllocator = .{ .ctx = &budget, .vtable = &Budget.vtable };
    var reply = ReplyCapture{};

    var term: c.GhosttyTerminal = null;
    {
        try check(c.ghostty_terminal_new(&alloc, &term, 80, 24));
        defer c.ghostty_terminal_free(term);

        try check(c.ghostty_terminal_set(term, c.GHOSTTY_TERMINAL_OPT_USERDATA, &reply));
        try check(c.ghostty_terminal_set(term, c.GHOSTTY_TERMINAL_OPT_WRITE_PTY, @constCast(&ReplyCapture.onWrite)));

        var rstate: c.GhosttyRenderState = null;
        try check(c.ghostty_render_state_new(&alloc, &rstate));
        defer c.ghostty_render_state_free(rstate);

        try applyHardenedDefaults(term);
        try assertDisabledReadback(term, rstate, "initial");

        budget.resetPhaseCounters();
        const hostile_small = "\x1b_Ga=T,t=d,f=32,s=1,v=1,i=31;/wAA/w==\x1b\\";
        const hostile_query = "\x1b_Ga=q,t=d,f=24,s=1,v=1,i=31;AAAA\x1b\\";
        const hostile_file = "\x1b_Ga=T,t=f,f=100,i=32;L2V0Yy9wYXNzd2Q=\x1b\\";
        const hostile_temp = "\x1b_Ga=T,t=t,f=100,i=32;L3RtcC9ub3RoaW5n\x1b\\";
        const hostile_shm = "\x1b_Ga=T,t=s,f=32,s=1,v=1,i=32;/shm_test\x1b\\";
        const hostile_dims = "\x1b_Ga=T,t=d,f=32,s=9999,v=9999,i=32;AAAA\x1b\\";

        c.ghostty_terminal_vt_write(term, hostile_small.ptr, hostile_small.len);
        c.ghostty_terminal_vt_write(term, hostile_query.ptr, hostile_query.len);
        c.ghostty_terminal_vt_write(term, hostile_file.ptr, hostile_file.len);
        c.ghostty_terminal_vt_write(term, hostile_temp.ptr, hostile_temp.len);
        c.ghostty_terminal_vt_write(term, hostile_shm.ptr, hostile_shm.len);
        c.ghostty_terminal_vt_write(term, hostile_dims.ptr, hostile_dims.len);

        const hdr = "\x1b_Ga=T,t=d,f=32,s=4096,v=4096,i=32,m=1;";
        c.ghostty_terminal_vt_write(term, hdr.ptr, hdr.len);
        var chunk_a: [4096]u8 = undefined;
        @memset(&chunk_a, 'A');
        var k: usize = 0;
        while (k < 64) : (k += 1) {
            c.ghostty_terminal_vt_write(term, &chunk_a, chunk_a.len);
        }
        const st = "\x1b\\hello-after-apc";
        c.ghostty_terminal_vt_write(term, st.ptr, st.len);

        const primary_reqs = budget.requests;
        const primary_largest = budget.largest;
        const primary_peak = budget.peak;
        try assertDisabledReadback(term, rstate, "primary_after_hostile");

        const alt_enter = "\x1b[?1049h\x1b_Ga=T,t=d,f=32,s=1,v=1,i=31;/wAA/w==\x1b\\ALT-OK";
        c.ghostty_terminal_vt_write(term, alt_enter.ptr, alt_enter.len);
        try assertDisabledReadback(term, rstate, "alternate_screen");

        const alt_exit = "\x1b[?1049l";
        c.ghostty_terminal_vt_write(term, alt_exit.ptr, alt_exit.len);
        try assertDisabledReadback(term, rstate, "primary_after_alt_exit");

        const ris = "\x1bc";
        c.ghostty_terminal_vt_write(term, ris.ptr, ris.len);
        const cap_after_ris = try getData(u64, term, c.GHOSTTY_TERMINAL_DATA_KITTY_IMAGE_STORAGE_LIMIT);
        c.ghostty_terminal_reset(term);
        const cap_after_api_reset = try getData(u64, term, c.GHOSTTY_TERMINAL_DATA_KITTY_IMAGE_STORAGE_LIMIT);

        std.debug.print(
            "VERIFIED ghostty-vt={s} reply_len={d} primary_alloc_reqs={d} primary_largest={d} primary_peak={d} denied={d} cap_after_ris={d} cap_after_api_reset={d}\n",
            .{ ver, reply.len, primary_reqs, primary_largest, primary_peak, budget.denied, cap_after_ris, cap_after_api_reset },
        );
    }

    if (budget.live != 0 or budget.errors != 0) {
        std.debug.print("FAIL leak/errors live={d} errors={d}\n", .{ budget.live, budget.errors });
        return error.AllocatorLeak;
    }
    std.debug.print("PASS clean teardown live=0 errors=0\n", .{});
}
