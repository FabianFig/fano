const std = @import("std");
const c = @import("ghostty");
const capture = @import("capture.zig");
const cache_mod = @import("../render/cache.zig");
const renderer = @import("../render/renderer.zig");

pub const MaxRecordsPerTick: u32 = 32;
pub const MaxVisibleCells: u32 = 32768;
pub const Speeds = [_]struct { num: u8, den: u8 }{ .{ .num = 1, .den = 4 }, .{ .num = 1, .den = 2 }, .{ .num = 1, .den = 1 }, .{ .num = 2, .den = 1 }, .{ .num = 4, .den = 1 } };

const Engine = struct {
    replay: capture.OfflineReplay,
    state: c.GhosttyRenderState = null,
    rows: c.GhosttyRenderStateRowIterator = null,
    cells: c.GhosttyRenderStateRowCells = null,
    fn init(view: capture.View) !Engine {
        var self: Engine = .{ .replay = try capture.OfflineReplay.init(view) };
        errdefer self.deinit();
        if (c.ghostty_render_state_new(null, &self.state) != c.GHOSTTY_SUCCESS) return error.RenderStateInit;
        if (c.ghostty_render_state_row_iterator_new(null, &self.rows) != c.GHOSTTY_SUCCESS) return error.RenderStateInit;
        if (c.ghostty_render_state_row_cells_new(null, &self.cells) != c.GHOSTTY_SUCCESS) return error.RenderStateInit;
        return self;
    }
    fn deinit(self: *Engine) void {
        if (self.cells != null) c.ghostty_render_state_row_cells_free(self.cells);
        if (self.rows != null) c.ghostty_render_state_row_iterator_free(self.rows);
        if (self.state != null) c.ghostty_render_state_free(self.state);
        self.replay.deinit();
    }
};

/// Exclusive UI-thread owner. No Session, PTY, callback, snapshot or live manager.
pub const Playback = struct {
    allocator: std.mem.Allocator,
    bytes: []u8,
    engine: Engine,
    cache: cache_mod.PaneRenderCache = .{},
    cols: u16,
    rows: u16,
    wall_hz: u64,
    last_wall: i64,
    duration: u64 = 0,
    playhead: u64 = 0,
    applied_time: u64 = 0,
    fraction: u256 = 0,
    speed: usize = 2,
    playing: bool = false,
    seeking: ?u32 = null,
    dirty: bool = true,

    pub fn init(allocator: std.mem.Allocator, file: []const u8, hz: u64, now: i64) !Playback {
        if (hz == 0) return error.InvalidClock;
        _ = try capture.parse(file); // Reject before allocating a copy/engine.
        const bytes = try allocator.dupe(u8, file);
        errdefer {
            @memset(bytes, 0);
            allocator.free(bytes);
        }
        const view = try capture.parse(bytes);
        var scan = view;
        var duration: u64 = 0;
        while (scan.next()) |record| duration = record.elapsed_qpc;
        return .{ .allocator = allocator, .bytes = bytes, .engine = try Engine.init(view), .cols = view.initial_cols, .rows = view.initial_rows, .wall_hz = hz, .last_wall = now, .duration = duration };
    }
    pub fn deinit(self: *Playback) void {
        self.cache.deinit(self.allocator);
        self.engine.deinit();
        @memset(self.bytes, 0);
        self.allocator.free(self.bytes);
        self.* = undefined;
    }
    pub fn positionTime(self: *const Playback) u64 {
        return if (self.seeking != null) self.applied_time else self.playhead;
    }
    pub fn index(self: *const Playback) u32 {
        return self.engine.replay.view.index;
    }
    pub fn count(self: *const Playback) u32 {
        return self.engine.replay.view.count;
    }
    pub fn cancel(self: *Playback, now: i64) void {
        self.playing = false;
        self.seeking = null;
        self.playhead = self.applied_time;
        self.last_wall = @max(self.last_wall, now);
        self.fraction = 0;
    }
    pub fn toggle(self: *Playback, now: i64) !void {
        _ = try self.tick(now, MaxRecordsPerTick);
        if (self.seeking != null) self.cancel(now);
        self.seeking = null;
        self.playing = !self.playing and self.index() < self.count();
        self.last_wall = @max(self.last_wall, now);
    }
    pub fn seek(self: *Playback, requested: u32, now: i64) !void {
        self.cancel(now);
        const target = @min(requested, self.count());
        if (target < self.index()) {
            var view = self.engine.replay.view;
            view.restart();
            // Allocate a complete replacement before releasing the old engine.
            const fresh = try Engine.init(view);
            self.engine.deinit();
            self.engine = fresh;
            self.cols = view.initial_cols;
            self.rows = view.initial_rows;
            self.applied_time = 0;
            self.playhead = 0;
            self.cache.has_synced = false;
            self.dirty = true;
        }
        if (target != self.index()) self.seeking = target;
    }
    pub fn restart(self: *Playback, now: i64) !void {
        try self.seek(0, now);
    }
    pub fn step(self: *Playback, now: i64) !bool {
        self.cancel(now);
        if (self.index() == self.count()) return false;
        try self.applyOne();
        self.playhead = self.applied_time;
        return true;
    }
    fn applyOne(self: *Playback) !void {
        var next = self.engine.replay.view;
        const record = next.next() orelse return;
        if (record.is_resize) {
            const cols = @as(u16, record.bytes[0]) | (@as(u16, record.bytes[1]) << 8);
            const rows = @as(u16, record.bytes[2]) | (@as(u16, record.bytes[3]) << 8);
            if (c.ghostty_terminal_resize(self.engine.replay.terminal, cols, rows, 1, 1) != c.GHOSTTY_SUCCESS) return error.ReplayResizeFailed;
            self.cols = cols;
            self.rows = rows;
        } else c.ghostty_terminal_vt_write(self.engine.replay.terminal, record.bytes.ptr, record.bytes.len);
        self.engine.replay.view = next;
        self.applied_time = record.elapsed_qpc;
        self.dirty = true;
    }
    pub fn tick(self: *Playback, now: i64, requested_budget: u32) !u32 {
        const delta: u64 = @intCast(@max(0, @as(i128, now) - self.last_wall));
        self.last_wall = @max(self.last_wall, now);
        if (self.playing) {
            const speed = Speeds[self.speed];
            const denominator = @as(u256, self.wall_hz) * speed.den;
            const scaled = @as(u256, delta) * self.engine.replay.view.qpc_hz * speed.num + self.fraction;
            const ticks = scaled / denominator;
            self.fraction = scaled % denominator;
            self.playhead = @intCast(@min(@as(u256, self.duration), @as(u256, self.playhead) + ticks));
        }
        var applied: u32 = 0;
        while (applied < @min(requested_budget, MaxRecordsPerTick) and self.index() < self.count()) {
            if (self.seeking) |target| {
                if (self.index() >= target) break;
            } else {
                if (!self.playing) break;
                var peek = self.engine.replay.view;
                if (peek.next().?.elapsed_qpc > self.playhead) break;
            }
            try self.applyOne();
            applied += 1;
        }
        if (self.seeking) |target| if (self.index() == target) {
            self.seeking = null;
            self.playhead = self.applied_time;
        };
        if (self.index() == self.count()) self.playing = false;
        return applied;
    }
    pub fn setSpeed(self: *Playback, value: usize, now: i64) !void {
        _ = try self.tick(now, MaxRecordsPerTick);
        self.speed = @min(value, Speeds.len - 1);
        self.fraction = 0;
    }
    pub fn source(self: *Playback, visible_cols: u16, visible_rows: u16) renderer.Renderer.GridSource {
        return .{ .term = self.engine.replay.terminal, .rstate = self.engine.state, .row_iter = &self.engine.rows, .cell_iter = &self.engine.cells, .cache = &self.cache, .visible_cols = visible_cols, .visible_rows = visible_rows };
    }
};
