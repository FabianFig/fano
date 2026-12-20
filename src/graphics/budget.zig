const std = @import("std");
const win32 = @import("../platform/win32.zig");
const policy = @import("policy.zig");

pub const DiagnosticsSnapshot = struct {
    compile_available: bool = policy.COMPILE_GRAPHICS_AVAILABLE,
    runtime_enabled: bool = false,
    kitty_available: bool = false,
    iterm2_available: bool = false,
    active_backend: []const u8 = "inbox",
    backend_version: []const u8 = "unknown",
    kitty_transport: []const u8 = "unknown",
    osc1337_transport: []const u8 = "unknown",

    process_cpu_bytes: usize = 0,
    process_gpu_bytes: usize = 0,
    process_pending_bytes: usize = 0,
    process_cpu_peak: usize = 0,
    process_gpu_peak: usize = 0,
    total_images: usize = 0,
    total_placements: usize = 0,
    total_pending: usize = 0,
    active_decodes: usize = 0,
    active_sessions: usize = 0,

    rejected_commands: u64 = 0,
    decode_failures: u64 = 0,
    exhaustion_denials: u64 = 0,
    devloss_recoveries: u64 = 0,
};

pub const Reservation = struct {
    registry: *ProcessBudget,
    session_id: u64,
    cpu_bytes: usize = 0,
    pub fn release(self: *Reservation) void {
        self.registry.releaseCpu(self.session_id, self.cpu_bytes);
        self.cpu_bytes = 0;
    }
};

pub const DecodeSlotGuard = struct {
    registry: *ProcessBudget,
    acquired: bool = false,

    pub fn release(self: *DecodeSlotGuard) void {
        if (self.acquired) {
            self.registry.releaseDecodeSlot();
            self.acquired = false;
        }
    }
};

/// Process-wide, mutex-protected CPU, pending-chunk, and GPU memory reservation ledger
/// maintaining strict isolation between sessions while bound-capping total host resources.
pub const ProcessBudget = struct {
    pub const SessionEntry = struct {
        session_id: u64,
        cpu_bytes: usize = 0,
        gpu_bytes: usize = 0,
        pending_bytes: usize = 0,
        pending_count: usize = 0,
        image_count: usize = 0,
        placement_count: usize = 0,
    };

    allocator: std.mem.Allocator,
    limits: policy.PolicyLimits,
    mutex: win32.WinMutex = .{},
    sessions: std.AutoHashMapUnmanaged(u64, SessionEntry) = .empty,

    process_cpu_bytes: usize = 0,
    process_gpu_bytes: usize = 0,
    process_pending_bytes: usize = 0,
    process_cpu_peak: usize = 0,
    process_gpu_peak: usize = 0,
    active_decodes: usize = 0,

    rejected_commands: u64 = 0,
    decode_failures: u64 = 0,
    exhaustion_denials: u64 = 0,
    devloss_recoveries: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, limits: policy.PolicyLimits) ProcessBudget {
        return .{
            .allocator = allocator,
            .limits = limits,
        };
    }

    pub fn deinit(self: *ProcessBudget) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.sessions.deinit(self.allocator);
        self.process_cpu_bytes = 0;
        self.process_gpu_bytes = 0;
        self.process_pending_bytes = 0;
        self.active_decodes = 0;
    }

    pub fn updateLimits(self: *ProcessBudget, new_limits: policy.PolicyLimits) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.limits = new_limits;
    }

    pub fn registerSession(self: *ProcessBudget, session_id: u64) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const gop = try self.sessions.getOrPut(self.allocator, session_id);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .session_id = session_id };
        }
    }

    pub fn unregisterSession(self: *ProcessBudget, session_id: u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.sessions.fetchRemove(session_id)) |kv| {
            self.process_cpu_bytes -|= kv.value.cpu_bytes;
            self.process_gpu_bytes -|= kv.value.gpu_bytes;
            self.process_pending_bytes -|= kv.value.pending_bytes;
        }
    }

    pub fn noteReject(self: *ProcessBudget, reason: policy.DenyReason) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.rejected_commands += 1;
        switch (reason) {
            .decoder_failed, .malformed_payload, .inflation_ratio_exceeded => self.decode_failures += 1,
            .pending_transmissions_exceeded, .pending_bytes_exceeded, .session_image_count_exceeded, .session_placement_count_exceeded, .session_cpu_quota_exceeded, .session_gpu_quota_exceeded, .process_cpu_quota_exceeded, .process_gpu_quota_exceeded, .concurrent_decode_limit => self.exhaustion_denials += 1,
            else => {},
        }
    }

    pub fn recordDevLossRecovery(self: *ProcessBudget) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.devloss_recoveries += 1;
    }

    pub fn tryAcquireDecodeSlot(self: *ProcessBudget) ?DecodeSlotGuard {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!self.limits.enabled or self.limits.max_concurrent_decodes == 0) return null;
        if (self.active_decodes >= self.limits.max_concurrent_decodes) {
            self.rejected_commands += 1;
            self.exhaustion_denials += 1;
            return null;
        }
        self.active_decodes += 1;
        return .{ .registry = self, .acquired = true };
    }

    fn releaseDecodeSlot(self: *ProcessBudget) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.active_decodes -|= 1;
    }

    pub fn validateDimensions(self: *ProcessBudget, width: u32, height: u32, bpp: u8) struct { ok: bool, reason: policy.DenyReason, decoded_bytes: usize } {
        self.mutex.lock();
        const lim = self.limits;
        self.mutex.unlock();

        if (!lim.enabled or lim.max_width == 0 or lim.max_height == 0) {
            return .{ .ok = false, .reason = .disabled, .decoded_bytes = 0 };
        }
        if (width == 0 or height == 0) return .{ .ok = false, .reason = .invalid_dimensions, .decoded_bytes = 0 };
        if (width > lim.max_width or height > lim.max_height) return .{ .ok = false, .reason = .dimensions_exceed_limit, .decoded_bytes = 0 };
        const pixels = policy.Arithmetic.checkedMul(@as(usize, width), @as(usize, height)) catch return .{ .ok = false, .reason = .arithmetic_overflow, .decoded_bytes = 0 };
        if (pixels > lim.max_pixels) return .{ .ok = false, .reason = .pixels_exceed_limit, .decoded_bytes = 0 };
        const decoded = policy.Arithmetic.checkedImageBytes(width, height, bpp) catch |err| {
            return .{ .ok = false, .reason = if (err == error.Overflow) .arithmetic_overflow else .invalid_dimensions, .decoded_bytes = 0 };
        };
        if (decoded > lim.max_decoded_image_bytes) return .{ .ok = false, .reason = .decoded_size_exceeded, .decoded_bytes = 0 };
        return .{ .ok = true, .reason = .none, .decoded_bytes = decoded };
    }

    pub fn reservePendingNew(self: *ProcessBudget, session_id: u64, bytes: usize) policy.DenyReason {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!self.limits.enabled or self.limits.max_pending_transmissions_per_session == 0) return .disabled;
        const s = self.sessions.getPtr(session_id) orelse return .disabled;
        if (s.pending_count + 1 > self.limits.max_pending_transmissions_per_session) return .pending_transmissions_exceeded;
        const next_sp = policy.Arithmetic.checkedAdd(s.pending_bytes, bytes) catch return .arithmetic_overflow;
        if (next_sp > self.limits.max_pending_bytes_per_session) return .pending_bytes_exceeded;
        if (next_sp + s.cpu_bytes > self.limits.max_session_cpu_bytes) return .session_cpu_quota_exceeded;
        const next_pp = policy.Arithmetic.checkedAdd(self.process_pending_bytes, bytes) catch return .arithmetic_overflow;
        const next_pcpu = policy.Arithmetic.checkedAdd(self.process_cpu_bytes, next_pp) catch return .arithmetic_overflow;
        if (next_pcpu > self.limits.max_process_cpu_bytes) return .process_cpu_quota_exceeded;

        s.pending_count += 1;
        s.pending_bytes = next_sp;
        self.process_pending_bytes = next_pp;
        self.process_cpu_peak = @max(self.process_cpu_peak, self.process_cpu_bytes + self.process_pending_bytes);
        return .none;
    }

    pub fn reservePendingAdd(self: *ProcessBudget, session_id: u64, bytes: usize) policy.DenyReason {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!self.limits.enabled) return .disabled;
        const s = self.sessions.getPtr(session_id) orelse return .disabled;
        const next_sp = policy.Arithmetic.checkedAdd(s.pending_bytes, bytes) catch return .arithmetic_overflow;
        if (next_sp > self.limits.max_pending_bytes_per_session) return .pending_bytes_exceeded;
        if (next_sp + s.cpu_bytes > self.limits.max_session_cpu_bytes) return .session_cpu_quota_exceeded;
        const next_pp = policy.Arithmetic.checkedAdd(self.process_pending_bytes, bytes) catch return .arithmetic_overflow;
        const next_pcpu = policy.Arithmetic.checkedAdd(self.process_cpu_bytes, next_pp) catch return .arithmetic_overflow;
        if (next_pcpu > self.limits.max_process_cpu_bytes) return .process_cpu_quota_exceeded;

        s.pending_bytes = next_sp;
        self.process_pending_bytes = next_pp;
        self.process_cpu_peak = @max(self.process_cpu_peak, self.process_cpu_bytes + self.process_pending_bytes);
        return .none;
    }

    pub fn releasePendingEntry(self: *ProcessBudget, session_id: u64, bytes: usize) void {
        self.releasePending(session_id, bytes, true);
    }

    pub fn releasePendingBytes(self: *ProcessBudget, session_id: u64, bytes: usize) void {
        self.releasePending(session_id, bytes, false);
    }

    fn releasePending(self: *ProcessBudget, session_id: u64, bytes: usize, entry: bool) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.sessions.getPtr(session_id)) |s| {
            const drop = @min(s.pending_bytes, bytes);
            s.pending_bytes -= drop;
            if (entry) s.pending_count -= 1;
            self.process_pending_bytes -|= drop;
        }
    }

    /// Checks headroom and reserves CPU memory BEFORE allocating image pixel buffers.
    pub fn tryReserveCpu(self: *ProcessBudget, session_id: u64, cpu_bytes: usize) struct { ok: bool, reason: policy.DenyReason, token: ?Reservation } {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!self.limits.enabled or self.limits.max_session_cpu_bytes == 0) {
            return .{ .ok = false, .reason = .disabled, .token = null };
        }
        const s = self.sessions.getPtr(session_id) orelse return .{ .ok = false, .reason = .disabled, .token = null };
        const next_scpu = policy.Arithmetic.checkedAdd(s.cpu_bytes, cpu_bytes) catch return .{ .ok = false, .reason = .arithmetic_overflow, .token = null };
        if (next_scpu + s.pending_bytes > self.limits.max_session_cpu_bytes) {
            return .{ .ok = false, .reason = .session_cpu_quota_exceeded, .token = null };
        }
        const next_pcpu = policy.Arithmetic.checkedAdd(self.process_cpu_bytes, cpu_bytes) catch return .{ .ok = false, .reason = .arithmetic_overflow, .token = null };
        const with_pending = policy.Arithmetic.checkedAdd(next_pcpu, self.process_pending_bytes) catch return .{ .ok = false, .reason = .arithmetic_overflow, .token = null };
        if (with_pending > self.limits.max_process_cpu_bytes) {
            return .{ .ok = false, .reason = .process_cpu_quota_exceeded, .token = null };
        }
        s.cpu_bytes = next_scpu;
        self.process_cpu_bytes = next_pcpu;
        self.process_cpu_peak = @max(self.process_cpu_peak, next_pcpu + self.process_pending_bytes);
        return .{
            .ok = true,
            .reason = .none,
            .token = .{
                .registry = self,
                .session_id = session_id,
                .cpu_bytes = cpu_bytes,
            },
        };
    }

    pub fn tryReserveGpuForSession(self: *ProcessBudget, session_id: u64, gpu_bytes: usize) policy.DenyReason {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!self.limits.enabled or self.limits.max_session_gpu_bytes == 0) return .disabled;
        const s = self.sessions.getPtr(session_id) orelse return .disabled;
        const next_sgpu = policy.Arithmetic.checkedAdd(s.gpu_bytes, gpu_bytes) catch return .arithmetic_overflow;
        if (next_sgpu > self.limits.max_session_gpu_bytes) return .session_gpu_quota_exceeded;
        const next_pgpu = policy.Arithmetic.checkedAdd(self.process_gpu_bytes, gpu_bytes) catch return .arithmetic_overflow;
        if (next_pgpu > self.limits.max_process_gpu_bytes) return .process_gpu_quota_exceeded;
        s.gpu_bytes = next_sgpu;
        self.process_gpu_bytes = next_pgpu;
        self.process_gpu_peak = @max(self.process_gpu_peak, next_pgpu);
        return .none;
    }

    pub fn releaseGpuForImage(self: *ProcessBudget, session_id: u64, gpu_bytes: usize) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.sessions.getPtr(session_id)) |s| {
            s.gpu_bytes -|= gpu_bytes;
        }
        self.process_gpu_bytes -|= gpu_bytes;
    }

    pub fn adjustSessionCounts(self: *ProcessBudget, session_id: u64, img_delta: isize, place_delta: isize) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const s = self.sessions.getPtr(session_id) orelse return;
        if (img_delta >= 0) {
            s.image_count += @intCast(img_delta);
        } else {
            s.image_count -|= @intCast(-img_delta);
        }
        if (place_delta >= 0) {
            s.placement_count += @intCast(place_delta);
        } else {
            s.placement_count -|= @intCast(-place_delta);
        }
    }

    fn releaseCpu(self: *ProcessBudget, session_id: u64, cpu_bytes: usize) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const s = self.sessions.getPtr(session_id) orelse return;
        s.cpu_bytes -= cpu_bytes;
        self.process_cpu_bytes -= cpu_bytes;
    }

    pub fn snapshot(self: *ProcessBudget, caps: policy.ConptyTransportCaps) DiagnosticsSnapshot {
        self.mutex.lock();
        defer self.mutex.unlock();
        var imgs: usize = 0;
        var places: usize = 0;
        var pend: usize = 0;
        var it = self.sessions.valueIterator();
        while (it.next()) |s| {
            imgs += s.image_count;
            places += s.placement_count;
            pend += s.pending_count;
        }
        return .{
            .compile_available = policy.COMPILE_GRAPHICS_AVAILABLE,
            .runtime_enabled = self.limits.enabled,
            .kitty_available = self.limits.effectiveKittyEnabled(caps),
            .iterm2_available = self.limits.effectiveIterm2Enabled(caps),
            .active_backend = @tagName(caps.backend),
            .backend_version = caps.version,
            .kitty_transport = caps.kitty_apc.toString(),
            .osc1337_transport = caps.osc1337.toString(),
            .process_cpu_bytes = self.process_cpu_bytes,
            .process_gpu_bytes = self.process_gpu_bytes,
            .process_pending_bytes = self.process_pending_bytes,
            .process_cpu_peak = self.process_cpu_peak,
            .process_gpu_peak = self.process_gpu_peak,
            .total_images = imgs,
            .total_placements = places,
            .total_pending = pend,
            .active_decodes = self.active_decodes,
            .active_sessions = self.sessions.count(),
            .rejected_commands = self.rejected_commands,
            .decode_failures = self.decode_failures,
            .exhaustion_denials = self.exhaustion_denials,
            .devloss_recoveries = self.devloss_recoveries,
        };
    }

    pub fn sessionUsage(self: *ProcessBudget, session_id: u64) ?SessionEntry {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.sessions.get(session_id);
    }
};
