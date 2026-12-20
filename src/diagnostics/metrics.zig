const std = @import("std");
const win32 = @import("../platform/win32.zig");
const schema = @import("../config/schema.zig");
const renderer_mod = @import("../render/renderer.zig");
const Session = @import("../terminal/session.zig").Session;
const conpty = @import("../pty/conpty.zig");

pub const PerfSample = struct {
    prep_us: f64,
    present_us: f64,
    wait_us: f64,
    interval_us: f64,
};

pub const ResizeSample = struct {
    width_px: u32,
    height_px: u32,
    total_us: f64,
};

pub const RollingCapacity = 256;
pub const ValueStats = struct {
    count: usize = 0,
    median_us: f64 = 0,
    p95_us: f64 = 0,
    max_us: f64 = 0,
};

const Rolling = struct {
    samples: [RollingCapacity]PerfSample = undefined,
    next: usize = 0,
    len: usize = 0,

    fn add(self: *Rolling, sample: PerfSample) void {
        self.samples[self.next] = sample;
        self.next = (self.next + 1) % RollingCapacity;
        if (self.len < RollingCapacity) self.len += 1;
    }

    fn stats(self: *const Rolling, comptime field: enum { prep, submit, interval }) ValueStats {
        if (self.len == 0) return .{};
        var sorted: [RollingCapacity]f64 = undefined;
        for (self.samples[0..self.len], 0..) |sample, i| {
            sorted[i] = switch (field) {
                .prep => sample.prep_us,
                .submit => sample.present_us,
                .interval => sample.interval_us,
            };
        }
        for (1..self.len) |i| {
            const value = sorted[i];
            var j = i;
            while (j > 0 and sorted[j - 1] > value) : (j -= 1) sorted[j] = sorted[j - 1];
            sorted[j] = value;
        }
        return .{
            .count = self.len,
            .median_us = if (self.len % 2 == 0) (sorted[self.len / 2 - 1] + sorted[self.len / 2]) / 2.0 else sorted[self.len / 2],
            .p95_us = sorted[(self.len * 95 - 1) / 100],
            .max_us = sorted[self.len - 1],
        };
    }
};

pub const DiagSummary = struct {
    build: []const u8 = "terminal-phase2",
    profile: []const u8 = "pwsh",
    client_w: u32 = 0,
    client_h: u32 = 0,
    dpi: u32 = 96,
    cols: u16 = 0,
    rows: u16 = 0,
    cell_w: i32 = 0,
    cell_h: i32 = 0,
    backdrop_mode: []const u8 = "acrylic",
    effective_opaque: bool = false,
    frames_presented: u64 = 0,
    cold_sync_us: f64 = 0,
    pty_spawn_qpc: i64 = 0,
};

pub const Metrics = struct {
    allocator: std.mem.Allocator,
    qpc_hz: i64 = 10_000_000,
    t_entry_qpc: i64 = 0,
    t_window_created_qpc: i64 = 0,
    t_first_present_qpc: i64 = 0,
    first_prep_qpc: i64 = 0,
    first_present_qpc: i64 = 0,
    first_image_frame_qpc: i64 = 0,
    prev_present_qpc: i64 = 0,

    frames_presented: u64 = 0,
    resize_ops_executed: u64 = 0,
    resize_coalesced_skips: u64 = 0,

    // Preserved mouse/hover/render diagnostic counters for border-artifact tracking (§8)
    diag_mousemove_count: u64 = 0,
    diag_ncmousemove_count: u64 = 0,
    diag_paint_count: u64 = 0,
    diag_hover_renders: u64 = 0,
    diag_client_mouse_renders: u64 = 0,

    // Input-to-present pipeline latency (distinct from true hardware input-to-photon latency)
    input_to_present_count: u64 = 0,
    input_to_present_sum_us: f64 = 0,
    input_to_present_max_us: f64 = 0,

    // Phase 4A multi-session responsiveness instrumentation
    new_session_count: u64 = 0,
    new_session_attach_sum_us: f64 = 0,
    new_session_attach_max_us: f64 = 0,
    new_session_attach_last_us: f64 = 0,
    tab_switch_count: u64 = 0,
    tab_switch_sum_us: f64 = 0,
    tab_switch_max_us: f64 = 0,
    tab_switch_last_us: f64 = 0,

    // Cached last-session telemetry in case all tabs close via onChildExit before writeDiagReport
    has_cached_sess: bool = false,
    cached_cols: u16 = 0,
    cached_rows: u16 = 0,
    cached_child_spawn_ms: f64 = 0,
    cached_first_byte_ms: f64 = 0,
    cached_first_vt_ms: f64 = 0,
    cached_out_total: usize = 0,
    cached_out_hw: usize = 0,
    cached_out_bp: u64 = 0,
    cached_in_total: usize = 0,
    cached_exit_code: u32 = 0,
    last_input_to_present_us: f64 = 0,

    perf_samples: std.ArrayListUnmanaged(PerfSample) = .empty,
    resize_samples: std.ArrayListUnmanaged(ResizeSample) = .empty,
    rolling: ?*Rolling = null,

    pub fn init(allocator: std.mem.Allocator, t_entry_qpc: i64) Metrics {
        var hz: i64 = 10_000_000;
        _ = win32.QueryPerformanceFrequency(&hz);
        return .{
            .allocator = allocator,
            .qpc_hz = @max(1, hz),
            .t_entry_qpc = t_entry_qpc,
        };
    }

    pub fn deinit(self: *Metrics) void {
        self.disableRolling();
        self.perf_samples.deinit(self.allocator);
        self.resize_samples.deinit(self.allocator);
    }

    pub fn enableRolling(self: *Metrics) !void {
        if (self.rolling != null) return;
        const rolling = try self.allocator.create(Rolling);
        rolling.* = .{};
        self.rolling = rolling;
    }

    pub fn disableRolling(self: *Metrics) void {
        if (self.rolling) |rolling| self.allocator.destroy(rolling);
        self.rolling = null;
    }

    pub fn rollingStats(self: *const Metrics) struct { prep: ValueStats, submit: ValueStats, interval: ValueStats } {
        const rolling = self.rolling orelse return .{ .prep = .{}, .submit = .{}, .interval = .{} };
        return .{ .prep = rolling.stats(.prep), .submit = rolling.stats(.submit), .interval = rolling.stats(.interval) };
    }

    pub fn qpcToUs(self: *const Metrics, delta_qpc: i64) f64 {
        return (@as(f64, @floatFromInt(delta_qpc)) * 1_000_000.0) / @as(f64, @floatFromInt(self.qpc_hz));
    }

    pub fn recordPresent(
        self: *Metrics,
        wait_us: f64,
        t0: i64,
        prep_done: i64,
        pres_enter: i64,
        pres_exit: i64,
    ) void {
        self.frames_presented += 1;
        if (self.t_first_present_qpc == 0) {
            self.t_first_present_qpc = pres_exit;
            self.first_prep_qpc = prep_done - t0;
            self.first_present_qpc = pres_exit - pres_enter;
        }
        const interval_us = if (self.prev_present_qpc != 0)
            self.qpcToUs(pres_exit - self.prev_present_qpc)
        else
            0;
        self.prev_present_qpc = pres_exit;

        const sample: PerfSample = .{
            .prep_us = self.qpcToUs(prep_done - t0),
            .present_us = self.qpcToUs(pres_exit - pres_enter),
            .wait_us = wait_us,
            .interval_us = interval_us,
        };
        if (self.rolling) |rolling| rolling.add(sample);
        if (self.perf_samples.items.len < 512) {
            self.perf_samples.append(self.allocator, sample) catch {};
        }
    }

    pub fn recordResize(self: *Metrics, width_px: u32, height_px: u32, delta_qpc: i64) void {
        if (self.resize_samples.items.len < 128) {
            self.resize_samples.append(self.allocator, .{
                .width_px = width_px,
                .height_px = height_px,
                .total_us = self.qpcToUs(delta_qpc),
            }) catch {};
        }
    }

    pub fn recordInputToPresent(self: *Metrics, delta_qpc: i64) void {
        if (delta_qpc <= 0) return;
        const us = self.qpcToUs(delta_qpc);
        self.input_to_present_count += 1;
        self.input_to_present_sum_us += us;
        self.last_input_to_present_us = us;
        if (us > self.input_to_present_max_us) self.input_to_present_max_us = us;
    }

    pub fn recordNewSession(self: *Metrics, delta_qpc: i64) void {
        if (delta_qpc <= 0) return;
        const us = self.qpcToUs(delta_qpc);
        self.new_session_count += 1;
        self.new_session_attach_sum_us += us;
        self.new_session_attach_last_us = us;
        if (us > self.new_session_attach_max_us) self.new_session_attach_max_us = us;
    }

    pub fn recordTabSwitch(self: *Metrics, delta_qpc: i64) void {
        if (delta_qpc <= 0) return;
        const us = self.qpcToUs(delta_qpc);
        self.tab_switch_count += 1;
        self.tab_switch_sum_us += us;
        self.tab_switch_last_us = us;
        if (us > self.tab_switch_max_us) self.tab_switch_max_us = us;
    }

    pub fn snapshotSessionTelemetry(self: *Metrics, sess: *const Session) void {
        self.has_cached_sess = true;
        self.cached_cols = sess.cols;
        self.cached_rows = sess.rows;
        self.cached_exit_code = sess.child_exit_code;
        if (sess.pty) |p| {
            if (p.child_created_qpc > p.launch_start_qpc) {
                self.cached_child_spawn_ms = self.qpcToUs(p.child_created_qpc - p.launch_start_qpc) / 1000.0;
            }
            const fb = p.first_byte_qpc.load(.acquire);
            if (fb > p.launch_start_qpc) {
                self.cached_first_byte_ms = self.qpcToUs(fb - p.launch_start_qpc) / 1000.0;
            }
            if (sess.t_first_vt_qpc > p.launch_start_qpc) {
                self.cached_first_vt_ms = self.qpcToUs(sess.t_first_vt_qpc - p.launch_start_qpc) / 1000.0;
            }
            self.cached_out_total = p.out_queue.total_pushed;
            self.cached_out_hw = p.out_queue.high_water;
            self.cached_out_bp = p.out_queue.backpressure_waits;
            self.cached_in_total = p.in_queue.total_pushed;
            self.cached_exit_code = p.child_exit_code.load(.acquire);
        }
    }

    pub fn writeDiagReport(
        self: *const Metrics,
        io: std.Io,
        cfg: *const schema.Config,
        rend: *const renderer_mod.Renderer,
        sess_opt: ?*Session,
        pty_opt: ?*const conpty.PtySession,
        client_w: u32,
        client_h: u32,
        dpi: u32,
        conpty_backend: schema.ConptyBackend,
        profile_name: []const u8,
        tab_count: usize,
        session_count: usize,
        active_pane_count: usize,
        total_session_out_bytes: usize,
        total_session_in_bytes: usize,
        is_fullscreen: bool,
    ) void {
        const out_path = cfg.diagOut() orelse return;
        const file = std.Io.Dir.cwd().createFile(io, out_path, .{}) catch return;
        defer file.close(io);

        var mem: win32.PROCESS_MEMORY_COUNTERS_EX = std.mem.zeroes(win32.PROCESS_MEMORY_COUNTERS_EX);
        mem.cb = @sizeOf(win32.PROCESS_MEMORY_COUNTERS_EX);
        _ = win32.K32GetProcessMemoryInfo(win32.GetCurrentProcess(), &mem, mem.cb);

        var handle_count: win32.DWORD = 0;
        _ = win32.GetProcessHandleCount(win32.GetCurrentProcess(), &handle_count);

        var ft_create: win32.FILETIME = undefined;
        var ft_exit: win32.FILETIME = undefined;
        var ft_kern: win32.FILETIME = undefined;
        var ft_user: win32.FILETIME = undefined;
        var kernel_us: u64 = 0;
        var user_us: u64 = 0;
        if (win32.GetProcessTimes(win32.GetCurrentProcess(), &ft_create, &ft_exit, &ft_kern, &ft_user) != 0) {
            const kern_100ns = (@as(u64, ft_kern.dwHighDateTime) << 32) | ft_kern.dwLowDateTime;
            const usr_100ns = (@as(u64, ft_user.dwHighDateTime) << 32) | ft_user.dwLowDateTime;
            kernel_us = kern_100ns / 10;
            user_us = usr_100ns / 10;
        }

        const init_us = if (self.t_window_created_qpc > self.t_entry_qpc)
            self.qpcToUs(self.t_window_created_qpc - self.t_entry_qpc)
        else
            0;
        const first_frame_from_entry_us = if (self.t_first_present_qpc > self.t_entry_qpc)
            self.qpcToUs(self.t_first_present_qpc - self.t_entry_qpc)
        else
            0;
        const first_prep_us = self.qpcToUs(self.first_prep_qpc);
        const first_present_us = self.qpcToUs(self.first_present_qpc);

        var child_spawn_ms: f64 = 0;
        var first_byte_ms: f64 = 0;
        var first_vt_ms: f64 = 0;
        var out_total: usize = 0;
        var out_hw: usize = 0;
        var out_bp: u64 = 0;
        var in_total: usize = 0;
        var child_exit_code: u32 = 0;

        if (pty_opt) |p| {
            if (p.child_created_qpc > p.launch_start_qpc) {
                child_spawn_ms = self.qpcToUs(p.child_created_qpc - p.launch_start_qpc) / 1000.0;
            }
            const fb = p.first_byte_qpc.load(.acquire);
            if (fb > p.launch_start_qpc) {
                first_byte_ms = self.qpcToUs(fb - p.launch_start_qpc) / 1000.0;
            }
            if (sess_opt) |sess| {
                if (sess.t_first_vt_qpc > p.launch_start_qpc) {
                    first_vt_ms = self.qpcToUs(sess.t_first_vt_qpc - p.launch_start_qpc) / 1000.0;
                }
            }
            out_total = p.out_queue.total_pushed;
            out_hw = p.out_queue.high_water;
            out_bp = p.out_queue.backpressure_waits;
            in_total = p.in_queue.total_pushed;
            child_exit_code = p.child_exit_code.load(.acquire);
        } else if (self.has_cached_sess) {
            child_spawn_ms = self.cached_child_spawn_ms;
            first_byte_ms = self.cached_first_byte_ms;
            first_vt_ms = self.cached_first_vt_ms;
            out_total = self.cached_out_total;
            out_hw = self.cached_out_hw;
            out_bp = self.cached_out_bp;
            in_total = self.cached_in_total;
            child_exit_code = self.cached_exit_code;
        }

        var buf: [2048]u8 = undefined;
        const header1 = std.fmt.bufPrint(&buf,
            \\{{
            \\  "profile": "{s}",
            \\  "conpty_backend": "{s}",
            \\  "client_w": {d},
            \\  "client_h": {d},
            \\  "dpi": {d},
            \\  "cols": {d},
            \\  "rows": {d},
            \\  "cell_w": {d},
            \\  "cell_h": {d},
            \\  "backdrop_mode": "{s}",
            \\  "effective_opaque": {any},
            \\  "font_size": {d:.2},
            \\  "background_opacity": {d:.2},
            \\  "focus_mode": {any},
            \\  "fullscreen": {any},
            \\  "decorations": "{s}",
            \\  "tab_count": {d},
            \\  "session_count": {d},
            \\  "active_pane_count": {d},
            \\  "frames_presented": {d},
            \\  "atlas_glyph_count": {d},
            \\  "atlas_evictions": {d},
            \\  "init_us": {d:.2},
            \\  "first_frame_from_entry_us": {d:.2},
            \\  "cold_sync_us": {d:.2},
        , .{
            profile_name,
            conpty_backend.toString(),
            client_w,
            client_h,
            dpi,
            if (sess_opt) |s| s.cols else self.cached_cols,
            if (sess_opt) |s| s.rows else self.cached_rows,
            rend.metrics.cell_w,
            rend.metrics.cell_h,
            cfg.backdrop_mode.toString(),
            rend.effectiveOpaque(cfg),
            cfg.font_size,
            cfg.background_opacity,
            cfg.focus_mode,
            is_fullscreen,
            cfg.decorations.toString(),
            tab_count,
            session_count,
            active_pane_count,
            self.frames_presented,
            rend.glyph_atlas.map.count(),
            rend.glyph_atlas.evictions,
            init_us,
            first_frame_from_entry_us,
            rend.cold_sync_us,
        }) catch return;
        _ = file.writeStreamingAll(io, header1) catch return;

        const graphics = @import("../graphics/store.zig");
        const gfx_snapshot = if (comptime graphics.available) blk: {
            if (sess_opt) |session| {
                session.mutex.lock();
                defer session.mutex.unlock();
                break :blk graphics.diagnostics(session.graphics_store);
            }
            break :blk graphics.diagnostics(null);
        } else graphics.diagnostics(null);
        const gfx_json = std.json.Stringify.valueAlloc(std.heap.page_allocator, gfx_snapshot, .{}) catch return;
        defer std.heap.page_allocator.free(gfx_json);
        const gfx_field = std.fmt.bufPrint(&buf, "\n  \"graphics\": {s},", .{gfx_json}) catch return;
        file.writeStreamingAll(io, gfx_field) catch return;
        const latency = std.fmt.bufPrint(
            &buf,
            "\n  \"first_image_frame_from_entry_us\": {d:.2},\n  \"graphics_vt_max_us\": {d:.2},",
            .{
                if (self.first_image_frame_qpc != 0) self.qpcToUs(self.first_image_frame_qpc - self.t_entry_qpc) else @as(f64, 0),
                if (sess_opt) |session| self.qpcToUs(session.graphics_vt_max_qpc.load(.monotonic)) else @as(f64, 0),
            },
        ) catch return;
        file.writeStreamingAll(io, latency) catch return;

        const header2 = std.fmt.bufPrint(&buf,
            \\
            \\  "first_prep_us": {d:.2},
            \\  "first_present_us": {d:.2},
            \\  "child_spawn_ms": {d:.2},
            \\  "child_first_byte_ms": {d:.2},
            \\  "child_first_vt_ms": {d:.2},
            \\  "child_exit_code": {d},
            \\  "pty_out_bytes": {d},
            \\  "pty_out_high_water": {d},
            \\  "pty_out_backpressure_waits": {d},
            \\  "pty_in_bytes": {d},
            \\  "resize_ops_executed": {d},
            \\  "resize_coalesced_skips": {d},
            \\  "private_bytes": {d},
            \\  "working_set_bytes": {d},
            \\  "peak_working_set_bytes": {d},
            \\  "handle_count": {d},
            \\  "diag_mousemove_count": {d},
            \\  "diag_ncmousemove_count": {d},
            \\  "diag_paint_count": {d},
            \\  "diag_hover_renders": {d},
            \\  "diag_client_mouse_renders": {d},
            \\  "process_kernel_us": {d},
            \\  "process_user_us": {d},
            \\  "input_to_present_count": {d},
            \\  "input_to_present_avg_us": {d:.2},
            \\  "input_to_present_max_us": {d:.2},
        , .{
            first_prep_us,
            first_present_us,
            child_spawn_ms,
            first_byte_ms,
            first_vt_ms,
            child_exit_code,
            out_total,
            out_hw,
            out_bp,
            in_total,
            self.resize_ops_executed,
            self.resize_coalesced_skips,
            mem.PrivateUsage,
            mem.WorkingSetSize,
            mem.PeakWorkingSetSize,
            handle_count,
            self.diag_mousemove_count,
            self.diag_ncmousemove_count,
            self.diag_paint_count,
            self.diag_hover_renders,
            self.diag_client_mouse_renders,
            kernel_us,
            user_us,
            self.input_to_present_count,
            if (self.input_to_present_count > 0) self.input_to_present_sum_us / @as(f64, @floatFromInt(self.input_to_present_count)) else 0.0,
            self.input_to_present_max_us,
        }) catch return;
        _ = file.writeStreamingAll(io, header2) catch return;

        const header3 = std.fmt.bufPrint(&buf,
            \\  "new_session_count": {d},
            \\  "new_session_attach_avg_us": {d:.2},
            \\  "new_session_attach_max_us": {d:.2},
            \\  "new_session_attach_last_us": {d:.2},
            \\  "tab_switch_count": {d},
            \\  "tab_switch_avg_us": {d:.2},
            \\  "tab_switch_max_us": {d:.2},
            \\  "tab_switch_last_us": {d:.2},
            \\  "total_session_out_bytes": {d},
            \\  "total_session_in_bytes": {d},
            \\  "frame_samples": [
        , .{
            self.new_session_count,
            if (self.new_session_count > 0) self.new_session_attach_sum_us / @as(f64, @floatFromInt(self.new_session_count)) else 0.0,
            self.new_session_attach_max_us,
            self.new_session_attach_last_us,
            self.tab_switch_count,
            if (self.tab_switch_count > 0) self.tab_switch_sum_us / @as(f64, @floatFromInt(self.tab_switch_count)) else 0.0,
            self.tab_switch_max_us,
            self.tab_switch_last_us,
            total_session_out_bytes,
            total_session_in_bytes,
        }) catch return;
        _ = file.writeStreamingAll(io, header3) catch return;

        for (self.perf_samples.items, 0..) |s, idx| {
            var item_buf: [256]u8 = undefined;
            const sep = if (idx == 0) "" else ",";
            const item = std.fmt.bufPrint(&item_buf, "{s}{{\"prep_us\":{d:.2},\"present_us\":{d:.2},\"wait_us\":{d:.2},\"interval_us\":{d:.2}}}", .{
                sep,
                s.prep_us,
                s.present_us,
                s.wait_us,
                s.interval_us,
            }) catch continue;
            _ = file.writeStreamingAll(io, item) catch {};
        }

        _ = file.writeStreamingAll(io, "],\n  \"resize_samples\": [") catch return;
        for (self.resize_samples.items, 0..) |r, idx| {
            var item_buf: [160]u8 = undefined;
            const sep = if (idx == 0) "" else ",";
            const item = std.fmt.bufPrint(&item_buf, "{s}{{\"w\":{d},\"h\":{d},\"total_us\":{d:.2}}}", .{
                sep,
                r.width_px,
                r.height_px,
                r.total_us,
            }) catch continue;
            _ = file.writeStreamingAll(io, item) catch {};
        }
        _ = file.writeStreamingAll(io, "]\n}\n") catch {};
    }
};
