const std = @import("std");
const c = @import("ghostty");
const policy = @import("policy.zig");
const budget = @import("budget.zig");
const decoder = @import("decoder.zig");
const Scanner = @import("parser.zig").VtGraphicsScanner;
const Assembler = @import("chunks.zig").Assembler;
const bridge = @import("../render/bridge.zig");
const schema = @import("../config/schema.zig");
const win32 = @import("../platform/win32.zig");

pub const available = policy.COMPILE_GRAPHICS_AVAILABLE;

pub fn diagnostics(store: ?*Store) budget.DiagnosticsSnapshot {
    if (store) |active| {
        var snapshot = ledger.snapshot(active.caps);
        snapshot.runtime_enabled = active.scanner.limits.enabled;
        snapshot.kitty_available = snapshot.runtime_enabled and active.scanner.limits.kitty_enabled;
        snapshot.iterm2_available = snapshot.runtime_enabled and active.scanner.limits.iterm2_enabled;
        return snapshot;
    }
    return .{};
}

pub fn noteDeviceRecovery() void {
    ledger.recordDevLossRecovery();
}
const image_limit = 32;
pub const placement_limit = 96;
const defaults: policy.PolicyLimits = .{
    .enabled = true,
    .max_images_per_session = image_limit,
    .max_placements_per_session = placement_limit,
    .max_session_cpu_bytes = 48 * 1024 * 1024,
    .max_session_gpu_bytes = 32 * 1024 * 1024,
    .max_process_cpu_bytes = 128 * 1024 * 1024,
    .max_process_gpu_bytes = 96 * 1024 * 1024,
};
var ledger: budget.ProcessBudget = .init(std.heap.page_allocator, defaults);
var next_id: std.atomic.Value(u64) = .init(1);
var startup_limits = defaults;

pub fn configure(cfg: schema.Config) void {
    startup_limits.max_session_cpu_bytes = @as(usize, cfg.graphics_session_cpu_mib) * 1024 * 1024;
    startup_limits.max_session_gpu_bytes = @as(usize, cfg.graphics_session_gpu_mib) * 1024 * 1024;
    startup_limits.max_process_cpu_bytes = @as(usize, cfg.graphics_process_cpu_mib) * 1024 * 1024;
    startup_limits.max_process_gpu_bytes = @as(usize, cfg.graphics_process_gpu_mib) * 1024 * 1024;
    ledger.updateLimits(startup_limits);
}

pub const Image = struct {
    allocator: std.mem.Allocator,
    pixels: decoder.DecodedImage,
    record: budget.Reservation,
    key: u32,
    view: ?*bridge.CeImageView = null,
    previous: ?*Image = null,
    reclaim_on: enum { neither, commit, rollback } = .neither,
    refs: std.atomic.Value(u32) = .init(1),

    pub fn retain(self: *Image) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *Image) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            if (self.previous) |old| {
                self.previous = null;
                old.release();
            }
            self.dropTexture();
            self.pixels.deinit(self.allocator);
            self.record.release();
            self.allocator.destroy(self);
        }
    }

    fn dropTexture(self: *Image) void {
        if (self.previous) |old| old.dropTexture();
        if (self.view) |view| {
            bridge.ce_gfx_release_image(view);
            self.view = null;
            ledger.releaseGpuForImage(self.record.session_id, self.pixels.premul_rgba.len);
        }
    }

    pub fn texture(self: *Image, gfx: *bridge.CeGfxCtx) ?*bridge.CeImageView {
        if (self.view) |view| return view;
        const len = self.pixels.premul_rgba.len;
        const staging = ledger.tryReserveCpu(self.record.session_id, len);
        var scratch = staging.token orelse {
            ledger.noteReject(staging.reason);
            return null;
        };
        defer scratch.release();
        const reason = ledger.tryReserveGpuForSession(self.record.session_id, len);
        if (reason != .none) {
            ledger.noteReject(reason);
            return null;
        }
        const view = bridge.ce_gfx_create_image(gfx, self.pixels.width, self.pixels.height, self.pixels.premul_rgba.ptr, len) orelse {
            ledger.releaseGpuForImage(self.record.session_id, len);
            ledger.noteReject(.gpu_alloc_failed);
            return null;
        };
        self.view = view;
        return view;
    }
};

pub const Placement = struct {
    image_slot: usize,
    key: u32,
    anchor: c.GhosttyTrackedGridRef,
    screen: c.GhosttyTerminalScreen,
    meta: Scanner.KittyMeta,
    iterm_sizing: ?Scanner.ItermMeta,
    replacement_only: bool = false,
};

pub const Store = struct {
    allocator: std.mem.Allocator,
    term: c.GhosttyTerminal,
    account: budget.Reservation,
    caps: policy.ConptyTransportCaps,
    scanner: Scanner,
    chunks: Assembler,
    multipart: Assembler,
    multipart_dimensions: Scanner.ItermMeta = .{},
    images: [image_limit]?*Image = @splat(null),
    placements: [placement_limit]?Placement = @splat(null),
    // A display replacement can hide existing placements without freeing their
    // tracked anchors. An occupied index is reserved in both outcomes. Only a
    // keyed overwrite can occupy both records at one index (once per image).
    rollback_placements: [placement_limit]?Placement = @splat(null),
    cell_w: u32,
    cell_h: u32,
    cols: u16 = 1,
    rows: u16 = 1,
    last_input_ms: u64 = 0,
    last_reply_ms: u64 = 0,
    replies_this_window: u8 = 0,
    // Reply entries are in command order. A pending image slot identifies the
    // transaction only until settlement; settled entries survive slot reuse.
    replies: [image_limit]ReplyEntry = undefined,
    reply_len: usize = 0,

    const ReplyEntry = struct {
        response: Response,
        pending_image: ?usize,
        wire: [128]u8 = undefined,
        wire_len: usize = 0,
    };

    pub fn create(allocator: std.mem.Allocator, term: c.GhosttyTerminal, cfg: schema.Config, backend: schema.ConptyBackend, cw: u32, ch: u32) !?*Store {
        if (!available or !cfg.graphics_enabled) return null;
        var limits = startup_limits;
        const caps = policy.ConptyTransportCaps.forBackend(backend);
        limits.kitty_enabled = cfg.graphics_kitty and caps.kitty_apc == .verified_passthrough;
        limits.iterm2_enabled = cfg.graphics_iterm2 and (caps.osc1337 == .verified_passthrough or caps.osc1337 == .observed_inbox_passthrough);
        if (!limits.kitty_enabled and !limits.iterm2_enabled) return null;
        const id = next_id.fetchAdd(1, .monotonic);
        try ledger.registerSession(id);
        errdefer ledger.unregisterSession(id);
        var account = ledger.tryReserveCpu(id, @sizeOf(Store)).token orelse return error.GraphicsBudgetExceeded;
        errdefer account.release();
        const self = try allocator.create(Store);
        self.* = .{
            .allocator = allocator,
            .term = term,
            .account = account,
            .caps = caps,
            .scanner = .init(allocator, &ledger, id, limits),
            .chunks = .{ .allocator = allocator, .ledger = &ledger, .session_id = id, .limits = limits },
            .multipart = .{ .allocator = allocator, .ledger = &ledger, .session_id = id, .limits = limits },
            .cell_w = @max(1, cw),
            .cell_h = @max(1, ch),
        };
        return self;
    }

    pub fn destroy(self: *Store) void {
        self.clear();
        self.scanner.deinit();
        const id = self.account.session_id;
        self.account.release();
        ledger.unregisterSession(id);
        self.allocator.destroy(self);
    }

    pub fn clear(self: *Store) void {
        self.chunks.cancel();
        self.multipart.cancel();
        for (self.images, 0..) |image, i| if (image != null) self.dropImage(i);
    }

    pub fn dropTextures(self: *Store) void {
        for (self.images) |slot| if (slot) |image| image.dropTexture();
    }

    pub fn testTextureRollback(self: *Store, gfx: *bridge.CeGfxCtx, stage: u32) bool {
        for (self.images) |slot| {
            const image = slot orelse continue;
            if (image.view == null) continue;
            image.dropTexture();
            const before = ledger.snapshot(self.caps);
            bridge.ce_gfx_fail_next_test_image(gfx, stage);
            if (image.texture(gfx) != null) return false;
            const after = ledger.snapshot(self.caps);
            if (after.process_cpu_bytes != before.process_cpu_bytes or
                after.process_gpu_bytes != before.process_gpu_bytes or
                after.total_images != before.total_images or
                after.total_placements != before.total_placements or
                after.rejected_commands != before.rejected_commands + 1) return false;
            return image.texture(gfx) != null;
        }
        return false;
    }

    pub fn testReplacementRollback(self: *Store, gfx: *bridge.CeGfxCtx, stage: u32) bool {
        for (self.images, 0..) |slot, index| {
            const old = slot orelse continue;
            if (old.view == null or old.previous != null or old.key == 0) continue;
            const before = ledger.snapshot(self.caps);
            const len = old.pixels.premul_rgba.len;
            var token = ledger.tryReserveCpu(self.account.session_id, len).token orelse return false;
            const pixels = self.allocator.dupe(u8, old.pixels.premul_rgba) catch {
                token.release();
                return false;
            };
            var decoded: decoder.DecodedImage = .{ .width = old.pixels.width, .height = old.pixels.height, .premul_rgba = pixels, .reservation = token };
            const install = self.installImage(old.key, decoded) orelse {
                decoded.deinit(self.allocator);
                return false;
            };
            self.finishInstall(install);
            bridge.ce_gfx_fail_next_test_image(gfx, stage);
            if (self.resolveImage(index, gfx) != old) return false;
            const after = ledger.snapshot(self.caps);
            if (!(old.view != null and before.process_cpu_bytes == after.process_cpu_bytes and
                before.process_gpu_bytes == after.process_gpu_bytes and before.total_images == after.total_images and
                before.total_placements == after.total_placements)) return false;
            var retry_token = ledger.tryReserveCpu(self.account.session_id, len).token orelse return false;
            const retry_pixels = self.allocator.dupe(u8, old.pixels.premul_rgba) catch {
                retry_token.release();
                return false;
            };
            var retry_image: decoder.DecodedImage = .{ .width = old.pixels.width, .height = old.pixels.height, .premul_rgba = retry_pixels, .reservation = retry_token };
            const retry = self.installImage(old.key, retry_image) orelse {
                retry_image.deinit(self.allocator);
                return false;
            };
            self.finishInstall(retry);
            const frame_retains_old = old.refs.load(.acquire) > 1;
            const committed = self.resolveImage(index, gfx) orelse return false;
            const final = ledger.snapshot(self.caps);
            const extra_cpu = if (frame_retains_old) len + @sizeOf(Image) else 0;
            const extra_gpu = if (frame_retains_old) len else 0;
            return committed != old and committed.view != null and final.process_cpu_bytes == before.process_cpu_bytes + extra_cpu and
                final.process_gpu_bytes == before.process_gpu_bytes + extra_gpu and final.total_placements == before.total_placements;
        }
        return false;
    }

    pub fn testRestorationRollback(self: *Store, gfx: *bridge.CeGfxCtx, stage: u32) bool {
        self.dropTextures();
        const before = ledger.snapshot(self.caps);
        var injected = false;
        var restored_bytes: usize = 0;
        var ordinal: usize = 0;
        for (self.images) |slot| {
            const image = slot orelse continue;
            if (!injected and (stage == 1 or ordinal == 1)) {
                bridge.ce_gfx_fail_next_test_image(gfx, stage);
                if (image.texture(gfx) != null) return false;
                const after = ledger.snapshot(self.caps);
                if (after.process_cpu_bytes != before.process_cpu_bytes or after.process_gpu_bytes != before.process_gpu_bytes + restored_bytes) return false;
                injected = true;
            }
            if (image.texture(gfx) == null) return false;
            restored_bytes += image.pixels.premul_rgba.len;
            ordinal += 1;
        }
        const after = ledger.snapshot(self.caps);
        return injected and after.process_cpu_bytes == before.process_cpu_bytes and
            after.total_images == before.total_images and after.total_placements == before.total_placements and
            after.process_gpu_bytes == before.process_gpu_bytes + restored_bytes;
    }

    fn removePlacement(self: *Store, entry: *?Placement) void {
        if (entry.*) |placement| {
            c.ghostty_tracked_grid_ref_free(placement.anchor);
            entry.* = null;
            ledger.adjustSessionCounts(self.account.session_id, 0, -1);
        }
    }

    fn findImage(self: *Store, id: u32) ?usize {
        if (id == 0) return null;
        for (self.images, 0..) |entry, i| {
            if (entry) |image| if (image.key == id) return i;
        }
        return null;
    }

    const ImageInstall = struct { slot: usize, image: *Image, previous: ?*Image };

    fn installImage(self: *Store, id: u32, pixels: decoder.DecodedImage) ?ImageInstall {
        const existing = self.findImage(id);
        const index = existing orelse std.mem.indexOfScalar(?*Image, &self.images, null) orelse return null;
        // Keep at most one uncommitted replacement for each image.
        if (self.images[index]) |old| if (old.previous != null) return null;
        var token = ledger.tryReserveCpu(self.account.session_id, @sizeOf(Image)).token orelse return null;
        const new = self.allocator.create(Image) catch {
            token.release();
            return null;
        };
        new.* = .{ .allocator = self.allocator, .pixels = pixels, .record = token, .key = id };
        return .{ .slot = index, .image = new, .previous = self.images[index] };
    }

    fn finishInstall(self: *Store, install: ImageInstall) void {
        install.image.previous = install.previous;
        self.images[install.slot] = install.image;
        if (install.previous == null) ledger.adjustSessionCounts(self.account.session_id, 1, 0);
    }

    // Called on the renderer thread under the session lock, before geometry
    // uses the new dimensions. Allocation failure restores the committed image
    // and releases the carried reply as a failure.
    pub fn resolveImage(self: *Store, index: usize, gfx: *bridge.CeGfxCtx) ?*Image {
        const image = self.images[index] orelse return null;
        if (image.previous == null) return image;
        return self.finishReplacement(index, image, image.texture(gfx) != null);
    }

    fn finishReplacement(self: *Store, index: usize, image: *Image, success: bool) ?*Image {
        const old = image.previous.?;
        const reclaim = if (success) image.reclaim_on == .commit else image.reclaim_on == .rollback;
        image.reclaim_on = .neither;
        image.previous = null;
        for (&self.placements, &self.rollback_placements) |*live, *saved| {
            if (live.*) |*pl| {
                if (pl.image_slot == index and pl.replacement_only) {
                    if (success) pl.replacement_only = false else self.removePlacement(live);
                }
            }
            if (saved.*) |pl| {
                if (pl.image_slot != index) continue;
                if (success or !c.ghostty_tracked_grid_ref_has_value(pl.anchor)) {
                    self.removePlacement(saved);
                } else {
                    std.debug.assert(live.* == null);
                    live.* = pl;
                    saved.* = null;
                }
            }
        }
        self.images[index] = if (success) image else old;
        (if (success) old else image).release();
        if (reclaim and !self.hasPlacements(index)) self.releaseImage(index);
        self.settleReply(index, if (success) null else policy.DenyReason.gpu_alloc_failed.toKittyErrorPrefix());
        return self.images[index];
    }

    // Commits every deferred replacement and releases the replies they carry.
    // Runs on the UI thread that owns the graphics device, independent of
    // whether the window is currently painting.
    pub fn resolvePending(self: *Store, gfx: *bridge.CeGfxCtx) void {
        for (&self.images, 0..) |*slot, i| {
            if (slot.*) |image| {
                if (image.previous != null) _ = self.resolveImage(i, gfx);
            }
        }
    }

    // Without a device the commit can never succeed: restore the prior image
    // and release the carried reply as a failure instead of stranding it.
    pub fn failPending(self: *Store) void {
        for (self.images, 0..) |slot, i| {
            const image = slot orelse continue;
            if (image.previous != null) _ = self.finishReplacement(i, image, false);
        }
    }

    fn deferReply(self: *Store, index: usize, response: Response) void {
        // q=1 can still produce an error. q=2 can never produce a reply.
        if (response.meta.quiet == 2) return;
        self.addReply(response, index);
    }

    fn settleReply(self: *Store, index: usize, failure: ?[]const u8) void {
        for (self.replies[0..self.reply_len], 0..) |*entry, i| {
            if (entry.pending_image != index) continue;
            entry.pending_image = null;
            if (failure) |result| entry.response.result = result;
            if (suppressed(entry.response)) self.removeReply(i);
            return;
        }
    }

    pub fn replyCapacityAvailable(self: *const Store) bool {
        return self.reply_len < self.replies.len;
    }

    fn addReply(self: *Store, response: Response, pending_image: ?usize) void {
        self.replies[self.reply_len] = .{ .response = response, .pending_image = pending_image };
        self.reply_len += 1;
    }

    pub fn nextReadyReply(self: *const Store) ?usize {
        const entries = self.replies[0..self.reply_len];
        for (entries, 0..) |*entry, i| {
            if (entry.pending_image != null) continue;
            const meta = entry.response.meta;
            for (entries[0..i]) |*earlier| {
                const other = earlier.response.meta;
                if (other.image_id == meta.image_id and other.placement_id == meta.placement_id) break;
            } else return i;
        }
        return null;
    }

    pub fn replyBytes(self: *Store, i: usize) ?[]const u8 {
        const entry = &self.replies[i];
        if (entry.wire_len == 0) {
            // Encode and apply the rate policy once, even across PTY retries.
            const bytes = self.reply(entry.response, &entry.wire) orelse return null;
            entry.wire_len = bytes.len;
        }
        return entry.wire[0..entry.wire_len];
    }

    pub fn removeReply(self: *Store, i: usize) void {
        std.mem.copyForwards(ReplyEntry, self.replies[i .. self.reply_len - 1], self.replies[i + 1 .. self.reply_len]);
        self.reply_len -= 1;
    }

    pub fn popReady(self: *Store) ?Response {
        const i = self.nextReadyReply() orelse return null;
        const response = self.replies[i].response;
        self.removeReply(i);
        return response;
    }

    fn dropImage(self: *Store, i: usize) void {
        self.releaseImage(i);
        // Cancellation preserves the existing admission-result reply.
        self.settleReply(i, null);
    }

    fn releaseImage(self: *Store, i: usize) void {
        const image = self.images[i] orelse return;
        self.deletePlacements(i, 0, null);
        self.images[i] = null;
        image.release();
        ledger.adjustSessionCounts(self.account.session_id, -1, 0);
    }

    fn deletePlacements(self: *Store, index: ?usize, key: u32, screen_filter: ?c.GhosttyTerminalScreen) void {
        for ([_]*[placement_limit]?Placement{ &self.placements, &self.rollback_placements }) |placements| {
            for (placements) |*entry| {
                const pl = entry.* orelse continue;
                if (index != null and pl.image_slot != index.?) continue;
                if (key != 0 and pl.key != key) continue;
                if (screen_filter != null and pl.screen != screen_filter.?) continue;
                self.removePlacement(entry);
            }
        }
    }

    fn hasPlacements(self: *Store, index: usize) bool {
        for ([_]*[placement_limit]?Placement{ &self.placements, &self.rollback_placements }) |placements| {
            for (placements) |entry| if (entry) |pl| {
                if (pl.image_slot == index and validPlacement(entry)) return true;
            };
        }
        return false;
    }

    fn reclaimAfterDelete(self: *Store, index: usize, image: *Image) void {
        if (image.previous == null) {
            if (!self.hasPlacements(index)) self.dropImage(index);
            return;
        }

        var commit_has_placement = false;
        var rollback_has_placement = false;
        for (self.placements, self.rollback_placements) |live, saved| {
            if (live) |pl| {
                if (pl.image_slot == index and validPlacement(live)) {
                    commit_has_placement = true;
                    if (!pl.replacement_only) rollback_has_placement = true;
                }
            }
            if (saved) |pl| {
                if (pl.image_slot == index and validPlacement(saved)) rollback_has_placement = true;
            }
        }
        // Uppercase deletion can free the image only in an outcome where it
        // removed the last reference. A later lowercase delete cannot widen it.
        if (!commit_has_placement and !rollback_has_placement) {
            self.dropImage(index);
        } else {
            image.reclaim_on = if (!commit_has_placement) .commit else if (!rollback_has_placement) .rollback else .neither;
        }
    }

    fn delete(self: *Store, meta: Scanner.KittyMeta) []const u8 {
        switch (meta.delete_what) {
            'a', 'A' => {
                self.deletePlacements(null, 0, self.screen());
                if (meta.delete_what == 'A') {
                    for (self.images, 0..) |entry, i| {
                        if (entry) |image| self.reclaimAfterDelete(i, image);
                    }
                }
            },
            'i', 'I' => {
                const index = self.findImage(meta.image_id) orelse return "ENOENT";
                self.deletePlacements(index, meta.placement_id, null);
                if (meta.delete_what == 'I') self.reclaimAfterDelete(index, self.images[index].?);
            },
            else => return "ENOTSUPPORTED",
        }
        return "OK";
    }

    pub fn screen(self: *Store) c.GhosttyTerminalScreen {
        var value: c.GhosttyTerminalScreen = 0;
        _ = c.ghostty_terminal_get(self.term, c.GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &value);
        return value;
    }

    pub fn sweep(self: *Store) void {
        self.prunePlacements();
        for (self.images, 0..) |entry, index| {
            const image = entry orelse continue;
            if (image.key == 0 and !self.hasPlacements(index)) self.dropImage(index);
        }
    }

    fn prunePlacements(self: *Store) void {
        for (&self.placements, &self.rollback_placements) |*live, *saved| {
            if (live.* != null and !validPlacement(live.*)) self.removePlacement(live);
            if (saved.* != null and !validPlacement(saved.*)) self.removePlacement(saved);
        }
    }

    fn validPlacement(entry: ?Placement) bool {
        const pl = entry orelse return false;
        return c.ghostty_tracked_grid_ref_has_value(pl.anchor);
    }

    const PlacementGeometry = struct {
        src_x: u32,
        src_y: u32,
        src_w: u32,
        src_h: u32,
        dst_w: u32,
        dst_h: u32,
    };

    pub fn placementGeometry(self: *Store, index: usize, meta: Scanner.KittyMeta, iterm_sizing: ?Scanner.ItermMeta) ?PlacementGeometry {
        const image = self.images[index] orelse return null;
        return self.imageGeometry(image, meta, iterm_sizing);
    }

    fn imageGeometry(self: *Store, image: *const Image, meta: Scanner.KittyMeta, iterm_sizing: ?Scanner.ItermMeta) ?PlacementGeometry {
        const width = image.pixels.width;
        const height = image.pixels.height;
        if (meta.src_x >= width or meta.src_y >= height or meta.cell_off_x >= self.cell_w or
            meta.cell_off_y >= self.cell_h or meta.cols > 4096 or meta.rows > 4096) return null;
        const src_w = if (meta.src_w == 0) width - meta.src_x else @min(meta.src_w, width - meta.src_x);
        const src_h = if (meta.src_h == 0) height - meta.src_y else @min(meta.src_h, height - meta.src_y);
        var dst_w = std.math.mul(u32, meta.cols, self.cell_w) catch return null;
        var dst_h = std.math.mul(u32, meta.rows, self.cell_h) catch return null;
        if (iterm_sizing) |dimensions| {
            const window_w = @min(65536, @as(u64, self.cols) * self.cell_w);
            const window_h = @min(65536, @as(u64, self.rows) * self.cell_h);
            dst_w = pixelDimension(dimensions.width, self.cell_w, window_w);
            dst_h = pixelDimension(dimensions.height, self.cell_h, window_h);
            if (dst_w == 0 and dst_h == 0 and src_w > window_w) dst_w = @intCast(window_w);
            if (dimensions.preserve_aspect_ratio and dst_w != 0 and dst_h != 0) {
                if (@as(u64, dst_w) * src_h > @as(u64, dst_h) * src_w) dst_w = 0 else dst_h = 0;
            }
        }
        if (dst_w == 0 and dst_h == 0) {
            dst_w = src_w;
            dst_h = src_h;
        } else if (dst_w == 0) {
            dst_w = @intCast(@max(1, @min(65536, @as(u64, dst_h) * src_w / src_h)));
        } else if (dst_h == 0) {
            dst_h = @intCast(@max(1, @min(65536, @as(u64, dst_w) * src_h / src_w)));
        }
        if (dst_w > 65536 or dst_h > 65536) return null;
        return .{ .src_x = meta.src_x, .src_y = meta.src_y, .src_w = src_w, .src_h = src_h, .dst_w = dst_w, .dst_h = dst_h };
    }

    const PreparedPlacement = struct { slot: usize, placement: Placement, geometry: PlacementGeometry, x: u16 };

    fn preparePlacement(self: *Store, index: usize, image: *const Image, meta: Scanner.KittyMeta, iterm_sizing: ?Scanner.ItermMeta) !PreparedPlacement {
        const geometry = self.imageGeometry(image, meta, iterm_sizing) orelse return error.EINVAL;
        var x: u16 = 0;
        var y: u16 = 0;
        if (c.ghostty_terminal_get(self.term, c.GHOSTTY_TERMINAL_DATA_CURSOR_X, &x) != c.GHOSTTY_SUCCESS or
            c.ghostty_terminal_get(self.term, c.GHOSTTY_TERMINAL_DATA_CURSOR_Y, &y) != c.GHOSTTY_SUCCESS) return error.EINVAL;

        const active = self.screen();
        var target: ?usize = null;
        for (self.placements, self.rollback_placements, 0..) |live, saved, i| {
            const live_valid = validPlacement(live);
            const saved_valid = validPlacement(saved);
            // When both records exist, they share the same image, key and screen.
            const entry = if (live_valid) live else if (saved_valid) saved else null;
            if (entry) |pl| {
                if (meta.placement_id != 0 and pl.image_slot == index and pl.key == meta.placement_id and pl.screen == active) {
                    target = i;
                    break;
                }
            } else if (target == null) target = i;
        }
        const slot = target orelse return error.ENOSPC;
        var anchor: c.GhosttyTrackedGridRef = null;
        if (c.ghostty_terminal_grid_ref_track(self.term, .{ .tag = c.GHOSTTY_POINT_TAG_ACTIVE, .value = .{
            .coordinate = .{ .x = x, .y = y },
        } }, &anchor) != c.GHOSTTY_SUCCESS) return error.ENOSPC;
        return .{
            .slot = slot,
            .placement = .{ .image_slot = index, .key = meta.placement_id, .anchor = anchor, .screen = active, .meta = meta, .iterm_sizing = iterm_sizing },
            .geometry = geometry,
            .x = x,
        };
    }

    fn addPlacement(self: *Store, prepared: PreparedPlacement, replacing: bool) void {
        self.prunePlacements();
        const slot = prepared.slot;
        var placement = prepared.placement;
        if (replacing) {
            for (&self.placements, &self.rollback_placements) |*live, *saved| {
                const pl = live.* orelse continue;
                if (pl.image_slot != placement.image_slot) continue;
                std.debug.assert(saved.* == null);
                saved.* = pl;
                live.* = null;
            }
            placement.replacement_only = true;
        } else {
            // A later keyed place supersedes the same key in both outcomes.
            self.removePlacement(&self.placements[slot]);
            self.removePlacement(&self.rollback_placements[slot]);
        }
        self.placements[slot] = placement;
        ledger.adjustSessionCounts(self.account.session_id, 0, 1);

        // Cursor movement belongs to the VT stream at admission. Subsequent
        // bytes can use that cursor before GPU settlement; never rewind it.
        if (placement.meta.cursor_movement == 0) {
            const geometry = prepared.geometry;
            const rows = @min(512, (geometry.dst_h + self.cell_h - 1) / self.cell_h);
            const cols = (geometry.dst_w + self.cell_w - 1) / self.cell_w;
            // iTerm2 places the first image row at the cursor and advances
            // only for the remaining rows. Kitty has separate cursor rules.
            const vertical_steps = if (placement.iterm_sizing != null) rows -| 1 else rows;
            for (0..vertical_steps) |_| c.ghostty_terminal_vt_write(self.term, "\x1bD", 2);
            var buffer: [24]u8 = undefined;
            const column = @as(u32, prepared.x) + cols + (if (placement.iterm_sizing != null) @as(u32, 2) else 1);
            const move = std.fmt.bufPrint(&buffer, "\x1b[{d}G", .{column}) catch unreachable;
            c.ghostty_terminal_vt_write(self.term, move.ptr, move.len);
        }
    }

    pub const Response = struct { meta: Scanner.KittyMeta, result: []const u8 };

    // The VT worker checks capacity before entering a scanner step. Both
    // immediate and deferred outcomes consume that same available slot.
    pub fn queueKitty(self: *Store, cmd: @FieldType(Scanner.Event, "kitty_complete"), now: u64) void {
        std.debug.assert(self.replyCapacityAvailable());
        if (self.kitty(cmd, now)) |response| {
            if (!suppressed(response)) self.addReply(response, null);
        }
    }

    pub fn kitty(self: *Store, cmd: @FieldType(Scanner.Event, "kitty_complete"), now: u64) ?Response {
        const meta = cmd.meta;
        if (!cmd.terminated or cmd.reason != .none) {
            self.chunks.cancel();
            if (cmd.reason != .disabled and cmd.reason != .protocol_unavailable) {
                ledger.noteReject(cmd.reason);
                if (cmd.terminated) return .{ .meta = meta, .result = cmd.reason.toKittyErrorPrefix() };
            }
            return null;
        }
        if (meta.image_number != 0) return .{ .meta = meta, .result = "ENOTSUPPORTED" };
        if (meta.action == 'p' or meta.action == 'd') {
            if (self.chunks.pending != null) {
                self.chunks.cancel();
                if (meta.action != 'd') return .{ .meta = meta, .result = "EINVAL" };
            }
            if (cmd.payload.len != 0) return .{ .meta = meta, .result = "EINVAL" };
            if (meta.action == 'd') return .{ .meta = meta, .result = self.delete(meta) };
            const index = self.findImage(meta.image_id) orelse return .{ .meta = meta, .result = "ENOENT" };
            const image = self.images[index].?;
            if (image.previous) |old| {
                if (self.imageGeometry(old, meta, null) == null) return .{ .meta = meta, .result = "EINVAL" };
            }
            const prepared = self.preparePlacement(index, image, meta, null) catch |err|
                return .{ .meta = meta, .result = @errorName(err) };
            self.addPlacement(prepared, false);
            // This placement belongs to both outcomes and supersedes any
            // earlier conditional reclamation, even if later hidden with d=i.
            image.reclaim_on = .neither;
            return .{ .meta = meta, .result = "OK" };
        }

        switch (self.chunks.submit(now, meta, cmd.payload)) {
            .pending => return null,
            .rejected => |rejection| {
                ledger.noteReject(rejection.reason);
                return .{ .meta = rejection.meta orelse meta, .result = rejection.reason.toKittyErrorPrefix() };
            },
            .ready => |ready| {
                var pixels = ready.image;
                if (ready.meta.action == 'q') {
                    pixels.deinit(self.allocator);
                    return .{ .meta = ready.meta, .result = "OK" };
                }
                // Reserve a ready-ring entry before admitting a replacement.
                // The session lock holds this capacity during placement validation.
                if (self.findImage(ready.meta.image_id) != null and !self.replyCapacityAvailable()) {
                    pixels.deinit(self.allocator);
                    return .{ .meta = ready.meta, .result = "ENOSPC" };
                }
                const install = self.installImage(ready.meta.image_id, pixels) orelse {
                    pixels.deinit(self.allocator);
                    return .{ .meta = ready.meta, .result = "ENOSPC" };
                };
                const prepared = if (ready.meta.action == 'T')
                    self.preparePlacement(install.slot, install.image, ready.meta, null) catch |err| {
                        install.image.release();
                        return .{ .meta = ready.meta, .result = @errorName(err) };
                    }
                else
                    null;
                const response: Response = .{ .meta = ready.meta, .result = "OK" };
                const replacing = install.previous != null;
                if (replacing) self.deferReply(install.slot, response);
                self.finishInstall(install);
                if (prepared) |placement| self.addPlacement(placement, replacing);
                return if (replacing) null else response;
            },
        }
    }

    pub fn iterm(self: *Store, cmd: @FieldType(Scanner.Event, "iterm2_complete")) void {
        if (!cmd.terminated or cmd.reason != .none) {
            self.multipart.cancel();
            return;
        }
        const now = win32.GetTickCount64();
        switch (cmd.meta.kind) {
            .file => {
                self.multipart.cancel();
                switch (decoder.decodeIterm2Payload(self.allocator, &ledger, self.account.session_id, &self.scanner.limits, cmd.payload)) {
                    .err => |reason| ledger.noteReject(reason),
                    .ok => |image| self.placeIterm(image, cmd.meta),
                }
            },
            .multipart_file => {
                self.multipart_dimensions = cmd.meta;
                const reason = self.multipart.beginMultipart(now);
                if (reason != .none) ledger.noteReject(reason);
            },
            .file_part => {
                const reason = self.multipart.multipartPart(now, cmd.payload);
                if (reason != .none) ledger.noteReject(reason);
            },
            .file_end => switch (self.multipart.finishMultipart()) {
                .ready => |result| self.placeIterm(result.image, self.multipart_dimensions),
                .rejected => |rejection| ledger.noteReject(rejection.reason),
                .pending => unreachable,
            },
        }
    }

    fn placeIterm(self: *Store, image: decoder.DecodedImage, meta: Scanner.ItermMeta) void {
        const install = self.installImage(0, image) orelse {
            var rejected = image;
            rejected.deinit(self.allocator);
            ledger.noteReject(.session_image_count_exceeded);
            return;
        };
        // ConPTY positions surrounding text on its own console grid.
        // The overlay must preserve that cursor for subsequent relative output.
        const prepared = self.preparePlacement(install.slot, install.image, .{ .cursor_movement = if (self.caps.backend == .inbox) 1 else 0 }, meta) catch {
            install.image.release();
            return;
        };
        self.finishInstall(install);
        self.addPlacement(prepared, false);
    }

    pub fn expire(self: *Store, now: u64) void {
        self.chunks.expire(now);
        self.multipart.expire(now);
        if (self.scanner.payload.items.len != 0 and now -| self.last_input_ms >= Assembler.idle_limit_ms)
            self.scanner.discardPayload(.malformed_payload);
    }

    fn pixelDimension(dim: Scanner.DimSpec, cell_px: u32, axes: u64) u32 {
        return switch (dim.unit) {
            .auto => 0,
            .cells => @intCast(@min(65536, @as(u64, dim.value) * cell_px)),
            .pixels => @min(dim.value, 65536),
            .percent => @intCast(@max(1, axes * dim.value / 100)),
        };
    }

    fn suppressed(response: Response) bool {
        const meta = response.meta;
        return meta.image_id == 0 or meta.quiet == 2 or (meta.quiet == 1 and std.mem.eql(u8, response.result, "OK"));
    }

    pub fn reply(self: *Store, response: Response, buffer: []u8) ?[]const u8 {
        if (suppressed(response)) return null;
        const meta = response.meta;
        const now = win32.GetTickCount64();
        if (now -| self.last_reply_ms >= 1000) {
            self.last_reply_ms = now;
            self.replies_this_window = 0;
        }
        if (self.replies_this_window >= 64) return null;
        self.replies_this_window += 1;
        if (meta.placement_id != 0)
            return std.fmt.bufPrint(buffer, "\x1b_Gi={d},p={d};{s}\x1b\\", .{ meta.image_id, meta.placement_id, response.result }) catch null;
        return std.fmt.bufPrint(buffer, "\x1b_Gi={d};{s}\x1b\\", .{ meta.image_id, response.result }) catch null;
    }
};
