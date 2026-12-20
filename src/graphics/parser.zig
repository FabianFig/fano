const std = @import("std");
const policy = @import("policy.zig");
const budget = @import("budget.zig");

/// High-throughput bounded ECMA-48 VT / APC / OSC control-string splitter.
/// Uses SIMD 32-byte vector scanning across `.ground` ordinary bytes and passes
/// un-modified ordinary slices zero-copy to the downstream engine while
/// strictly intercepting Kitty APC (`ESC _ G ... ST` / `0x9F ... 0x9C`) and
/// iTerm2 (`OSC 1337 ; File=...` / `MultipartFile=...` / `FilePart=...` / `FileEnd`).
pub const VtGraphicsScanner = struct {
    pub const State = enum {
        ground,
        esc,
        csi,
        apc_prefix,
        apc_kitty_key,
        apc_kitty_eq,
        apc_kitty_val,
        apc_kitty_data,
        apc_ignore,
        apc_esc,
        osc_header,
        osc_iterm_data,
        osc_forward_esc,
        osc_passthrough,
        osc_passthrough_esc,
        osc_iterm_esc,
        dcs_header,
        dcs_body,
        dcs_esc,
    };

    pub const KittyMeta = struct {
        action: u8 = 't',
        medium: u8 = 'd',
        format: u32 = 32,
        compression: u8 = 0,
        width: u32 = 0,
        height: u32 = 0,
        image_id: u32 = 0,
        image_number: u32 = 0,
        placement_id: u32 = 0,
        more_chunks: bool = false,
        quiet: u8 = 0,
        size_hint: u32 = 0,
        offset_hint: u32 = 0,

        src_x: u32 = 0,
        src_y: u32 = 0,
        src_w: u32 = 0,
        src_h: u32 = 0,
        cell_off_x: u32 = 0,
        cell_off_y: u32 = 0,
        cols: u32 = 0,
        rows: u32 = 0,
        z_index: i32 = 0,
        cursor_movement: u8 = 0, // C=0 move, C=1 do not move
        delete_what: u8 = 'a', // d=a|A|i|I|n|N|c|C|x|X|y|Y|r|R|z|Z
        range_min: u32 = 0,
        range_max: u32 = 0,

        kv_count: usize = 0,
        seen_keys_mask: u64 = 0,
        saw_dup_key: bool = false,
        overflow_or_bad_kv: bool = false,

        pub fn bpp(self: KittyMeta) ?u8 {
            return switch (self.format) {
                24 => 3,
                32 => 4,
                100 => 4,
                else => null,
            };
        }
    };

    pub const ItermKind = enum {
        file,
        multipart_file,
        file_part,
        file_end,
    };

    pub const DimUnit = enum {
        auto,
        cells,
        pixels,
        percent,
    };

    pub const DimSpec = struct {
        unit: DimUnit = .auto,
        value: u32 = 0,
    };

    pub const ItermMeta = struct {
        kind: ItermKind = .file,
        width: DimSpec = .{},
        height: DimSpec = .{},
        preserve_aspect_ratio: bool = true,
        is_inline: bool = false,
        declared_size: usize = 0,
        has_inline_key: bool = false,
        malformed: bool = false,
    };

    pub const Event = union(enum) {
        ordinary: []const u8,
        kitty_complete: struct {
            terminated: bool,
            meta: KittyMeta,
            reason: policy.DenyReason,
            payload: []const u8,
        },
        iterm2_complete: struct {
            terminated: bool,
            meta: ItermMeta,
            reason: policy.DenyReason,
            payload: []const u8,
        },
        terminal_reset: void,
    };

    pub const Handler = *const fn (ctx: ?*anyopaque, ev: Event) void;

    allocator: std.mem.Allocator,
    ledger: *budget.ProcessBudget,
    session_id: u64,
    payload_reservation: ?budget.Reservation = null,
    limits: policy.PolicyLimits,
    state: State = .ground,
    utf8_tail: u3 = 0,

    kitty: KittyMeta = .{},
    kv_key: u8 = 0,
    val_buf: [32]u8 = undefined,
    val_len: usize = 0,
    header_bytes: usize = 0,

    // Accumulated payload for active Kitty APC or OSC 1337 File
    payload: std.ArrayList(u8) = .empty,
    rejected: bool = false,
    reject_reason: policy.DenyReason = .none,

    // Capture small OSC header up to ':' to classify `1337;File=` vs ordinary OSC (e.g. OSC 0 title / OSC 8 link)
    osc_hdr: [1024]u8 = undefined,
    osc_hdr_len: usize = 0,
    osc_had_esc_prefix: bool = true,
    iterm_meta: ItermMeta = .{},

    csi_last_was_esc: bool = false,
    // Minimal C-state bytes needed if forwarding non-graphics ESC / OSC started piecemeal across buffers
    scratch_fwd: [1040]u8 = undefined,
    plain_bytes_forwarded: u64 = 0,
    kitty_seen: u64 = 0,
    kitty_rejected: u64 = 0,
    iterm2_seen: u64 = 0,
    iterm2_rejected: u64 = 0,
    aborts_seen: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, ledger: *budget.ProcessBudget, session_id: u64, limits: policy.PolicyLimits) VtGraphicsScanner {
        return .{ .allocator = allocator, .ledger = ledger, .session_id = session_id, .limits = limits };
    }

    pub fn deinit(self: *VtGraphicsScanner) void {
        self.clearPayload();
    }

    fn clearPayload(self: *VtGraphicsScanner) void {
        self.payload.deinit(self.allocator);
        self.payload = .empty;
        if (self.payload_reservation) |*token| token.release();
        self.payload_reservation = null;
    }

    fn appendPayload(self: *VtGraphicsScanner, bytes: []const u8, maximum: usize) void {
        const total = policy.Arithmetic.checkedAdd(self.payload.items.len, bytes.len) catch {
            self.rejected = true;
            self.reject_reason = .arithmetic_overflow;
            return;
        };
        if (total > maximum) {
            self.rejected = true;
            self.reject_reason = .encoded_size_exceeded;
            return;
        }
        if (total > self.payload.capacity) {
            const capacity = @min(maximum, @max(total, @max(256, self.payload.capacity * 2)));
            const admission = self.ledger.tryReserveCpu(self.session_id, capacity);
            var token = admission.token orelse {
                self.rejected = true;
                self.reject_reason = admission.reason;
                return;
            };
            const storage = self.allocator.alloc(u8, capacity) catch {
                token.release();
                self.rejected = true;
                self.reject_reason = .decoder_failed;
                return;
            };
            const old_len = self.payload.items.len;
            @memcpy(storage[0..old_len], self.payload.items);
            self.clearPayload();
            self.payload.items = storage[0..old_len];
            self.payload.capacity = storage.len;
            self.payload_reservation = token;
        }
        self.payload.appendSliceAssumeCapacity(bytes);
    }

    pub fn disable(self: *VtGraphicsScanner) void {
        self.limits.enabled = false;
        self.discardPayload(.disabled);
    }

    pub fn discardPayload(self: *VtGraphicsScanner, reason: policy.DenyReason) void {
        self.clearPayload();
        self.rejected = true;
        self.reject_reason = reason;
    }

    pub fn resetState(self: *VtGraphicsScanner) void {
        self.kitty = .{};
        self.kv_key = 0;
        self.val_len = 0;
        self.header_bytes = 0;
        self.clearPayload();
        self.rejected = false;
        self.reject_reason = .none;
        self.osc_hdr_len = 0;
        self.iterm_meta = .{};
        self.state = .ground;
        self.utf8_tail = 0;
    }

    fn keyMaskBit(k: u8) ?u6 {
        if (k >= 'a' and k <= 'z') return @intCast(k - 'a');
        if (k >= 'A' and k <= 'Z') return @intCast(26 + (k - 'A'));
        return null;
    }

    fn commitKittyKv(self: *VtGraphicsScanner) void {
        if (self.kitty.overflow_or_bad_kv or self.val_len == 0) {
            self.kitty.overflow_or_bad_kv = true;
            self.val_len = 0;
            return;
        }
        self.kitty.kv_count += 1;
        if (self.kitty.kv_count > self.limits.max_apc_kv_pairs) {
            self.kitty.overflow_or_bad_kv = true;
            self.val_len = 0;
            return;
        }
        if (keyMaskBit(self.kv_key)) |bit| {
            const mask = @as(u64, 1) << bit;
            if ((self.kitty.seen_keys_mask & mask) != 0) self.kitty.saw_dup_key = true;
            self.kitty.seen_keys_mask |= mask;
        } else {
            self.kitty.overflow_or_bad_kv = true;
            self.val_len = 0;
            return;
        }

        const v = self.val_buf[0..self.val_len];
        switch (self.kv_key) {
            'a', 't', 'o', 'd' => {
                if (v.len != 1) {
                    self.kitty.overflow_or_bad_kv = true;
                } else switch (self.kv_key) {
                    'a' => self.kitty.action = v[0],
                    't' => self.kitty.medium = v[0],
                    'o' => self.kitty.compression = v[0],
                    'd' => self.kitty.delete_what = v[0],
                    else => {},
                }
            },
            'z', 'H', 'V' => {
                const digits = if (v[0] == '-') v[1..] else v;
                const parsed = if (decimal(digits)) std.fmt.parseInt(i32, v, 10) catch null else null;
                if (parsed == null) {
                    self.kitty.overflow_or_bad_kv = true;
                    self.val_len = 0;
                    return;
                }
                if (self.kv_key == 'z') self.kitty.z_index = parsed.?;
            },
            'f', 's', 'v', 'i', 'I', 'p', 'S', 'O', 'q', 'm', 'x', 'y', 'w', 'h', 'X', 'Y', 'c', 'r', 'C' => {
                const number = if (decimal(v)) std.fmt.parseInt(u32, v, 10) catch null else null;
                const parsed = number orelse {
                    self.kitty.overflow_or_bad_kv = true;
                    self.val_len = 0;
                    return;
                };
                switch (self.kv_key) {
                    'f' => self.kitty.format = parsed,
                    's' => self.kitty.width = parsed,
                    'v' => self.kitty.height = parsed,
                    'i' => self.kitty.image_id = parsed,
                    'I' => self.kitty.image_number = parsed,
                    'p' => self.kitty.placement_id = parsed,
                    'S' => self.kitty.size_hint = parsed,
                    'O' => self.kitty.offset_hint = parsed,
                    'q' => if (parsed <= 2) {
                        self.kitty.quiet = @intCast(parsed);
                    } else {
                        self.kitty.overflow_or_bad_kv = true;
                    },
                    'm' => if (parsed <= 1) {
                        self.kitty.more_chunks = parsed == 1;
                    } else {
                        self.kitty.overflow_or_bad_kv = true;
                    },
                    'x' => {
                        self.kitty.src_x = parsed;
                        self.kitty.range_min = parsed;
                    },
                    'y' => {
                        self.kitty.src_y = parsed;
                        self.kitty.range_max = parsed;
                    },
                    'w' => self.kitty.src_w = parsed,
                    'h' => self.kitty.src_h = parsed,
                    'X' => self.kitty.cell_off_x = parsed,
                    'Y' => self.kitty.cell_off_y = parsed,
                    'c' => self.kitty.cols = parsed,
                    'r' => self.kitty.rows = parsed,
                    'C' => if (parsed <= 1) {
                        self.kitty.cursor_movement = @intCast(parsed);
                    } else {
                        self.kitty.overflow_or_bad_kv = true;
                    },
                    else => {},
                }
            },
            else => {
                // Allow unknown future integer keys only if well-formed
                if (v.len > 1) {
                    _ = std.fmt.parseInt(i32, v, 10) catch {
                        self.kitty.overflow_or_bad_kv = true;
                    };
                }
            },
        }
        self.val_len = 0;
    }

    fn decimal(bytes: []const u8) bool {
        for (bytes) |byte| if (!std.ascii.isDigit(byte)) return false;
        return bytes.len != 0;
    }

    fn preAdmitKittyHeader(self: *VtGraphicsScanner) void {
        if (!self.limits.enabled or !self.limits.kitty_enabled) {
            self.rejected = true;
            self.reject_reason = if (!self.limits.enabled) .disabled else .protocol_unavailable;
            return;
        }
        if (self.kitty.overflow_or_bad_kv or self.kitty.saw_dup_key) {
            self.rejected = true;
            self.reject_reason = .malformed_header;
            return;
        }
        if (self.kitty.medium != 'd') {
            self.rejected = true;
            self.reject_reason = .unsupported_medium;
            return;
        }
        const unsupported_keys = [_]u8{ 'U', 'P', 'Q', 'H', 'V', 'e' };
        for (unsupported_keys) |key| {
            if (self.kitty.seen_keys_mask & (@as(u64, 1) << keyMaskBit(key).?) != 0) {
                self.rejected = true;
                self.reject_reason = .unsupported_format;
                return;
            }
        }
        if (self.kitty.compression != 0 and self.kitty.compression != 'z') {
            self.rejected = true;
            self.reject_reason = .unsupported_compression;
            return;
        }
        const bpp = self.kitty.bpp() orelse {
            self.rejected = true;
            self.reject_reason = .unsupported_format;
            return;
        };
        if (self.kitty.image_id > 0 and self.kitty.image_number > 0) {
            self.rejected = true;
            self.reject_reason = .malformed_header;
            return;
        }
        if ((self.kitty.action == 't' or self.kitty.action == 'T' or self.kitty.action == 'q') and
            self.kitty.format != 100 and (self.kitty.width > 0 or self.kitty.height > 0))
        {
            if (self.kitty.width == 0 or self.kitty.height == 0) {
                self.rejected = true;
                self.reject_reason = .invalid_dimensions;
                return;
            }
            if (self.kitty.width > self.limits.max_width or self.kitty.height > self.limits.max_height) {
                self.rejected = true;
                self.reject_reason = .dimensions_exceed_limit;
                return;
            }
            const px = policy.Arithmetic.checkedMul(@as(usize, self.kitty.width), @as(usize, self.kitty.height)) catch {
                self.rejected = true;
                self.reject_reason = .arithmetic_overflow;
                return;
            };
            if (px > self.limits.max_pixels) {
                self.rejected = true;
                self.reject_reason = .pixels_exceed_limit;
                return;
            }
            const dec = policy.Arithmetic.checkedImageBytes(self.kitty.width, self.kitty.height, bpp) catch {
                self.rejected = true;
                self.reject_reason = .arithmetic_overflow;
                return;
            };
            if (dec > self.limits.max_decoded_image_bytes) {
                self.rejected = true;
                self.reject_reason = .decoded_size_exceeded;
                return;
            }
        }
    }

    fn parseItermDim(val: []const u8) ?DimSpec {
        if (std.ascii.eqlIgnoreCase(val, "auto")) return .{ .unit = .auto, .value = 0 };
        const suffix: usize = if (std.mem.endsWith(u8, val, "px")) 2 else if (std.mem.endsWith(u8, val, "%")) 1 else 0;
        const digits = val[0 .. val.len - suffix];
        if (!decimal(digits)) return null;
        const n = std.fmt.parseInt(u32, digits, 10) catch return null;
        if (n == 0) return null;
        return switch (suffix) {
            0 => .{ .unit = .cells, .value = n },
            1 => if (n <= 400) .{ .unit = .percent, .value = n } else null,
            2 => .{ .unit = .pixels, .value = n },
            else => unreachable,
        };
    }

    fn parseItermHeader(hdr: []const u8, limits: *const policy.PolicyLimits) struct { is_iterm: bool, meta: ItermMeta, reject: policy.DenyReason } {
        if (!std.mem.startsWith(u8, hdr, "1337;")) return .{ .is_iterm = false, .meta = .{}, .reject = .none };
        const rest = hdr[5..];
        var meta: ItermMeta = .{};
        var params: []const u8 = "";

        if (std.mem.startsWith(u8, rest, "File=")) {
            meta.kind = .file;
            params = rest["File=".len..];
        } else if (std.mem.startsWith(u8, rest, "MultipartFile=")) {
            meta.kind = .multipart_file;
            params = rest["MultipartFile=".len..];
        } else if (std.mem.startsWith(u8, rest, "FilePart=")) {
            meta.kind = .file_part;
            meta.is_inline = true;
            return .{ .is_iterm = true, .meta = meta, .reject = if (!limits.enabled or !limits.iterm2_enabled) .protocol_unavailable else .none };
        } else if (std.mem.eql(u8, rest, "FileEnd")) {
            meta.kind = .file_end;
            meta.is_inline = true;
            return .{ .is_iterm = true, .meta = meta, .reject = if (!limits.enabled or !limits.iterm2_enabled) .protocol_unavailable else .none };
        } else {
            return .{ .is_iterm = false, .meta = .{}, .reject = .none };
        }

        var seen: u8 = 0;
        var it = std.mem.splitScalar(u8, params, ';');
        while (it.next()) |kv| {
            if (kv.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
            const k = kv[0..eq];
            const v = kv[eq + 1 ..];
            const fields = [_][]const u8{ "inline", "width", "height", "preserveAspectRatio", "size" };
            for (fields, 0..) |field, index| {
                if (!std.mem.eql(u8, k, field)) continue;
                const bit: u8 = @as(u8, 1) << @intCast(index);
                if (seen & bit != 0) meta.malformed = true;
                seen |= bit;
                break;
            }
            if (std.mem.eql(u8, k, "inline")) {
                meta.has_inline_key = true;
                meta.is_inline = std.mem.eql(u8, v, "1");
            } else if (std.mem.eql(u8, k, "width")) {
                if (parseItermDim(v)) |d| meta.width = d else meta.malformed = true;
            } else if (std.mem.eql(u8, k, "height")) {
                if (parseItermDim(v)) |d| meta.height = d else meta.malformed = true;
            } else if (std.mem.eql(u8, k, "preserveAspectRatio")) {
                if (!std.mem.eql(u8, v, "0") and !std.mem.eql(u8, v, "1")) meta.malformed = true;
                meta.preserve_aspect_ratio = !std.mem.eql(u8, v, "0");
            } else if (std.mem.eql(u8, k, "size")) {
                if (!decimal(v)) meta.malformed = true;
                meta.declared_size = std.fmt.parseInt(usize, v, 10) catch blk: {
                    meta.malformed = true;
                    break :blk 0;
                };
            }
            // Deliberately ignore `name=` for filesystem security; never treat it as a path!
        }

        if (!limits.enabled) return .{ .is_iterm = true, .meta = meta, .reject = .disabled };
        if (!limits.iterm2_enabled) return .{ .is_iterm = true, .meta = meta, .reject = .protocol_unavailable };
        if (!meta.is_inline) return .{ .is_iterm = true, .meta = meta, .reject = .unsupported_medium };
        if (meta.malformed) return .{ .is_iterm = true, .meta = meta, .reject = .malformed_header };
        if (meta.declared_size > limits.max_compressed_bytes) return .{ .is_iterm = true, .meta = meta, .reject = .encoded_size_exceeded };
        return .{ .is_iterm = true, .meta = meta, .reject = .none };
    }

    fn forwardOscHeader(self: *VtGraphicsScanner, ctx: ?*anyopaque, cb: Handler) void {
        self.emitOrdinary(ctx, cb, if (self.osc_had_esc_prefix) "\x1b]" else "\x9d");
        self.emitOrdinary(ctx, cb, self.osc_hdr[0..self.osc_hdr_len]);
        self.osc_hdr_len = 0;
    }

    fn finishOscHeader(self: *VtGraphicsScanner, ctx: ?*anyopaque, cb: Handler, terminator: []const u8) void {
        const info = parseItermHeader(self.osc_hdr[0..self.osc_hdr_len], &self.limits);
        if (info.is_iterm) {
            self.iterm_meta = info.meta;
            self.reject_reason = info.reject;
            self.rejected = info.reject != .none;
            self.emitIterm2(ctx, cb, true);
        } else {
            self.forwardOscHeader(ctx, cb);
            self.emitOrdinary(ctx, cb, terminator);
        }
        self.state = .ground;
    }

    fn emitOrdinary(self: *VtGraphicsScanner, ctx: ?*anyopaque, cb: Handler, slice: []const u8) void {
        if (slice.len == 0) return;
        self.plain_bytes_forwarded += slice.len;
        cb(ctx, .{ .ordinary = slice });
    }

    fn emitKitty(self: *VtGraphicsScanner, ctx: ?*anyopaque, cb: Handler, terminated: bool) void {
        if (!terminated) self.aborts_seen += 1;
        self.kitty_seen += 1;
        if (!terminated or self.rejected) {
            self.kitty_rejected += 1;
            const r = if (!terminated and self.reject_reason == .none) policy.DenyReason.malformed_payload else self.reject_reason;
            cb(ctx, .{ .kitty_complete = .{
                .terminated = terminated,
                .meta = self.kitty,
                .reason = r,
                .payload = &.{},
            } });
        } else {
            cb(ctx, .{ .kitty_complete = .{
                .terminated = true,
                .meta = self.kitty,
                .reason = .none,
                .payload = self.payload.items,
            } });
        }
        self.clearPayload();
        self.kitty = .{};
        self.kv_key = 0;
        self.val_len = 0;
        self.header_bytes = 0;
        self.rejected = false;
        self.reject_reason = .none;
    }

    fn emitIterm2(self: *VtGraphicsScanner, ctx: ?*anyopaque, cb: Handler, terminated: bool) void {
        if (!terminated) self.aborts_seen += 1;
        self.iterm2_seen += 1;
        if (!terminated or self.rejected) {
            self.iterm2_rejected += 1;
            const r = if (!terminated and self.reject_reason == .none) policy.DenyReason.malformed_payload else self.reject_reason;
            cb(ctx, .{ .iterm2_complete = .{
                .terminated = terminated,
                .meta = self.iterm_meta,
                .reason = r,
                .payload = &.{},
            } });
        } else {
            cb(ctx, .{ .iterm2_complete = .{
                .terminated = true,
                .meta = self.iterm_meta,
                .reason = .none,
                .payload = self.payload.items,
            } });
        }
        self.clearPayload();
        self.osc_hdr_len = 0;
        self.iterm_meta = .{};
        self.rejected = false;
        self.reject_reason = .none;
    }

    /// Vectorized SIMD finder for the next control introducer (`ESC 0x1B`, C1 `0x9F`/`0x9D`, `CAN 0x18`, `SUB 0x1A`).
    fn findNextSpecialGround(buf: []const u8, start: usize) ?usize {
        var i = start;
        const Vec = @Vector(32, u8);
        const v_esc: Vec = @splat(0x1B);
        const v_apc: Vec = @splat(0x9F);
        const v_osc: Vec = @splat(0x9D);
        const v_dcs: Vec = @splat(0x90);
        const v_can: Vec = @splat(0x18);
        const v_sub: Vec = @splat(0x1A);

        while (i + 32 <= buf.len) : (i += 32) {
            const chunk: Vec = buf[i..][0..32].*;
            const hit_v = (chunk >= @as(Vec, @splat(0xC2))) | (chunk == v_esc) | (chunk == v_apc) | (chunk == v_osc) | (chunk == v_dcs) | (chunk == v_can) | (chunk == v_sub);
            if (@reduce(.Or, hit_v)) {
                inline for (0..32) |lane| {
                    if (hit_v[lane]) return i + lane;
                }
            }
        }
        for (buf[i..], i..) |byte, pos| {
            if (byte >= 0xC2 or byte == 0x1B or byte == 0x9F or byte == 0x9D or byte == 0x90 or byte == 0x18 or byte == 0x1A) return pos;
        }
        return null;
    }

    /// Processes an incoming PTY chunk safely and forwards ordinary slices zero-copy to `cb`.
    pub fn processChunk(self: *VtGraphicsScanner, input: []const u8, ctx: ?*anyopaque, cb: Handler) void {
        _ = self.processPrefix(input, ctx, cb, null);
    }

    /// Stops between parser steps once the callback's reply capacity is used.
    /// No scanner payload is borrowed when returning the consumed byte count.
    pub fn processPrefix(self: *VtGraphicsScanner, input: []const u8, ctx: ?*anyopaque, cb: Handler, comptime can_continue: ?*const fn (?*anyopaque) bool) usize {
        var idx: usize = 0;
        while (idx < input.len) {
            if (can_continue) |check| if (!check(ctx)) break;
            if (self.state == .ground) {
                if (self.utf8_tail != 0) {
                    const start = idx;
                    while (idx < input.len and self.utf8_tail != 0 and input[idx] & 0xC0 == 0x80) : (idx += 1) {
                        self.utf8_tail -= 1;
                    }
                    self.emitOrdinary(ctx, cb, input[start..idx]);
                    if (idx == input.len) break;
                    self.utf8_tail = 0;
                }
                if (findNextSpecialGround(input, idx)) |pos| {
                    if (pos > idx) {
                        self.emitOrdinary(ctx, cb, input[idx..pos]);
                    }
                    const b = input[pos];
                    idx = pos + 1;
                    if (b == 0x1B) {
                        // Lookahead fast-path: ESC '[' (CSI) or ESC '(' / ESC '=' / ESC '>' never start APC/OSC
                        if (idx < input.len) {
                            const nb = input[idx];
                            if (nb == '[') {
                                // Emit ESC + '[' together with subsequent non-control bytes cleanly
                                const seq_start = idx - 1;
                                idx += 1;
                                // Advance through printable CSI parameters safely until final byte or another ESC/C1/CAN/SUB
                                while (idx < input.len and input[idx] >= 0x20 and input[idx] <= 0x3F) : (idx += 1) {}
                                if (idx < input.len and input[idx] >= 0x40 and input[idx] <= 0x7E) {
                                    idx += 1;
                                    self.emitOrdinary(ctx, cb, input[seq_start..idx]);
                                    continue;
                                }
                                self.emitOrdinary(ctx, cb, input[seq_start..idx]);
                                self.state = .csi;
                                continue;
                            } else if (nb == '_') {
                                self.kitty = .{};
                                self.state = .apc_prefix;
                                idx += 1;
                                continue;
                            } else if (nb == ']') {
                                self.osc_hdr_len = 0;
                                self.osc_had_esc_prefix = true;
                                self.state = .osc_header;
                                idx += 1;
                                continue;
                            } else if (nb == 'P') {
                                self.emitOrdinary(ctx, cb, input[pos .. pos + 2]);
                                self.state = .dcs_header;
                                idx += 1;
                                continue;
                            } else if (nb == 'c') {
                                self.emitOrdinary(ctx, cb, input[pos .. pos + 2]);
                                cb(ctx, .{ .terminal_reset = {} });
                                self.resetState();
                                idx += 1;
                                continue;
                            }
                        }
                        self.state = .esc;
                    } else if (b >= 0xC2) {
                        self.utf8_tail = switch (b) {
                            0xC2...0xDF => 1,
                            0xE0...0xEF => 2,
                            0xF0...0xF4 => 3,
                            else => 0,
                        };
                        self.emitOrdinary(ctx, cb, input[pos..idx]);
                    } else if (b == 0x9F) {
                        self.kitty = .{};
                        self.state = .apc_prefix;
                    } else if (b == 0x9D) {
                        self.osc_hdr_len = 0;
                        self.osc_had_esc_prefix = false;
                        self.state = .osc_header;
                    } else if (b == 0x90) {
                        self.emitOrdinary(ctx, cb, input[pos .. pos + 1]);
                        self.state = .dcs_header;
                    } else {
                        // CAN/SUB in ground pass through
                        self.emitOrdinary(ctx, cb, input[pos .. pos + 1]);
                    }
                    continue;
                } else {
                    self.emitOrdinary(ctx, cb, input[idx..]);
                    return input.len;
                }
            }

            if (self.state == .csi) {
                const start_csi = idx;
                while (idx < input.len) {
                    const cb_byte = input[idx];
                    if (cb_byte == 0x1B or cb_byte == 0x18 or cb_byte == 0x1A) break;
                    idx += 1;
                    if (cb_byte >= 0x40 and cb_byte <= 0x7E) {
                        self.state = .ground;
                        break;
                    }
                }
                if (idx > start_csi) self.emitOrdinary(ctx, cb, input[start_csi..idx]);
                if (self.state == .ground or idx >= input.len) continue;
                const intr = input[idx];
                idx += 1;
                if (intr == 0x1B) {
                    self.emitOrdinary(ctx, cb, "\x18");
                    self.state = .esc;
                } else {
                    self.emitOrdinary(ctx, cb, input[idx - 1 .. idx]);
                    self.state = .ground;
                }
                continue;
            }

            const b = input[idx];
            idx += 1;

            if (b == 0x18 or b == 0x1A) {
                switch (self.state) {
                    .apc_prefix, .apc_kitty_key, .apc_kitty_eq, .apc_kitty_val, .apc_kitty_data, .apc_ignore, .apc_esc => self.emitKitty(ctx, cb, false),
                    .osc_iterm_data, .osc_iterm_esc => self.emitIterm2(ctx, cb, false),
                    .osc_header, .osc_forward_esc => {
                        const info = parseItermHeader(self.osc_hdr[0..self.osc_hdr_len], &self.limits);
                        if (info.is_iterm) {
                            self.iterm_meta = info.meta;
                            self.emitIterm2(ctx, cb, false);
                        } else {
                            self.forwardOscHeader(ctx, cb);
                            if (self.state == .osc_forward_esc) self.emitOrdinary(ctx, cb, "\x1b");
                            self.emitOrdinary(ctx, cb, input[idx - 1 .. idx]);
                        }
                    },
                    else => self.emitOrdinary(ctx, cb, input[idx - 1 .. idx]),
                }
                self.state = .ground;
                continue;
            }

            switch (self.state) {
                .esc => {
                    if (b == '_') {
                        self.kitty = .{};
                        self.state = .apc_prefix;
                    } else if (b == ']') {
                        self.osc_hdr_len = 0;
                        self.osc_had_esc_prefix = true;
                        self.state = .osc_header;
                    } else if (b == 'P') {
                        self.emitOrdinary(ctx, cb, "\x1bP");
                        self.state = .dcs_header;
                    } else if (b == '[') {
                        self.emitOrdinary(ctx, cb, "\x1b[");
                        self.state = .csi;
                    } else if (b == 'c') {
                        self.emitOrdinary(ctx, cb, "\x1bc");
                        cb(ctx, .{ .terminal_reset = {} });
                        self.resetState();
                    } else if (b == 0x1B) {
                        self.state = .esc;
                    } else {
                        var pair: [2]u8 = .{ 0x1B, b };
                        self.emitOrdinary(ctx, cb, &pair);
                        self.state = .ground;
                    }
                },
                .apc_prefix => {
                    if (b == 'G') {
                        self.state = .apc_kitty_key;
                    } else if (b == 0x1B) {
                        self.state = .apc_esc;
                    } else if (b == 0x9C) {
                        self.resetState();
                    } else {
                        self.state = .apc_ignore;
                    }
                },
                .apc_kitty_key => {
                    if (b == 0x1B) {
                        self.state = .apc_esc;
                    } else if (b == 0x9C) {
                        self.kitty.overflow_or_bad_kv = true;
                        self.preAdmitKittyHeader();
                        self.emitKitty(ctx, cb, true);
                        self.state = .ground;
                    } else if (b == ';') {
                        self.preAdmitKittyHeader();
                        self.state = .apc_kitty_data;
                    } else {
                        self.header_bytes += 1;
                        if (self.header_bytes > self.limits.max_apc_header_bytes) {
                            self.kitty.overflow_or_bad_kv = true;
                            self.rejected = true;
                            self.reject_reason = .malformed_header;
                            self.state = .apc_kitty_data;
                        } else {
                            self.kv_key = b;
                            self.state = .apc_kitty_eq;
                        }
                    }
                },
                .apc_kitty_eq => {
                    if (b == 0x1B) {
                        self.kitty.overflow_or_bad_kv = true;
                        self.state = .apc_esc;
                    } else if (b == 0x9C) {
                        self.kitty.overflow_or_bad_kv = true;
                        self.preAdmitKittyHeader();
                        self.emitKitty(ctx, cb, true);
                        self.state = .ground;
                    } else if (b == '=') {
                        self.header_bytes += 1;
                        self.val_len = 0;
                        self.state = .apc_kitty_val;
                    } else {
                        self.kitty.overflow_or_bad_kv = true;
                        self.rejected = true;
                        self.reject_reason = .malformed_header;
                        self.state = .apc_kitty_val;
                    }
                },
                .apc_kitty_val => {
                    if (b == 0x1B) {
                        self.commitKittyKv();
                        self.preAdmitKittyHeader();
                        self.state = .apc_esc;
                    } else if (b == 0x9C) {
                        self.commitKittyKv();
                        self.preAdmitKittyHeader();
                        self.emitKitty(ctx, cb, true);
                        self.state = .ground;
                    } else if (b == ',') {
                        self.header_bytes += 1;
                        self.commitKittyKv();
                        self.state = .apc_kitty_key;
                    } else if (b == ';') {
                        self.header_bytes += 1;
                        self.commitKittyKv();
                        self.preAdmitKittyHeader();
                        self.state = .apc_kitty_data;
                    } else {
                        self.header_bytes += 1;
                        if (self.header_bytes > self.limits.max_apc_header_bytes) {
                            self.kitty.overflow_or_bad_kv = true;
                            self.rejected = true;
                            self.reject_reason = .malformed_header;
                        } else if (self.val_len < self.val_buf.len) {
                            self.val_buf[self.val_len] = b;
                            self.val_len += 1;
                        } else {
                            self.kitty.overflow_or_bad_kv = true;
                        }
                    }
                },
                .apc_kitty_data => {
                    if (b == 0x1B) {
                        self.state = .apc_esc;
                    } else if (b == 0x9C) {
                        self.emitKitty(ctx, cb, true);
                        self.state = .ground;
                    } else if (b == 0x9D or b == 0x90) {
                        self.rejected = true;
                        self.reject_reason = .malformed_payload;
                        self.state = .apc_ignore;
                    } else if (!self.rejected) {
                        // Fast-scan contiguous safe base64 bytes in `input[idx-1..]`
                        var run_end = idx - 1;
                        while (run_end < input.len) {
                            const c = input[run_end];
                            if (c == 0x1B or c == 0x9C or c == 0x9D or c == 0x90 or c == 0x18 or c == 0x1A) break;
                            run_end += 1;
                        }
                        const slice = input[idx - 1 .. run_end];
                        idx = run_end;
                        if (self.payload.items.len + slice.len > self.limits.max_single_chunk_bytes) {
                            self.clearPayload();
                            self.rejected = true;
                            self.reject_reason = .encoded_size_exceeded;
                        } else {
                            for (slice) |ch| {
                                const valid_b64 = (ch >= 'A' and ch <= 'Z') or (ch >= 'a' and ch <= 'z') or (ch >= '0' and ch <= '9') or ch == '+' or ch == '/' or ch == '=';
                                if (!valid_b64 and self.kitty.medium == 'd') {
                                    self.clearPayload();
                                    self.rejected = true;
                                    self.reject_reason = .malformed_payload;
                                    break;
                                }
                            }
                            if (!self.rejected) {
                                self.appendPayload(slice, self.limits.max_single_chunk_bytes);
                            }
                        }
                    } else {
                        // Already rejected: bulk-skip payload quickly until terminator
                        while (idx < input.len and input[idx] != 0x1B and input[idx] != 0x9C and input[idx] != 0x9D and input[idx] != 0x90 and input[idx] != 0x18 and input[idx] != 0x1A) : (idx += 1) {}
                    }
                },
                .apc_ignore => {
                    idx -= 1;
                    while (idx < input.len and input[idx] != 0x1B and input[idx] != 0x9C and input[idx] != 0x18 and input[idx] != 0x1A) : (idx += 1) {}
                    if (idx < input.len) {
                        const nb = input[idx];
                        idx += 1;
                        if (nb == 0x1B) {
                            self.state = .apc_esc;
                        } else if (nb == 0x9C) {
                            self.resetState();
                        } else {
                            self.resetState();
                        }
                    }
                },
                .apc_esc => {
                    if (b == '\\') {
                        if (self.kitty.kv_count > 0 or self.payload.items.len > 0 or self.header_bytes > 0 or self.rejected) {
                            self.emitKitty(ctx, cb, true);
                        } else {
                            self.resetState();
                        }
                        self.state = .ground;
                    } else {
                        self.rejected = true;
                        self.reject_reason = .malformed_payload;
                        self.state = if (b == 0x1B) .apc_esc else .apc_ignore;
                    }
                },
                .osc_header => {
                    if (b == 0x07 or b == 0x9C) {
                        self.finishOscHeader(ctx, cb, input[idx - 1 .. idx]);
                    } else if (b == 0x1B) {
                        self.state = .osc_forward_esc;
                    } else if (b == ':' or self.osc_hdr_len == self.osc_hdr.len) {
                        const info = parseItermHeader(self.osc_hdr[0..self.osc_hdr_len], &self.limits);
                        if (info.is_iterm) {
                            self.iterm_meta = info.meta;
                            self.reject_reason = if (b == ':') info.reject else .malformed_header;
                            self.rejected = self.reject_reason != .none;
                            self.osc_hdr_len = 0;
                            self.state = .osc_iterm_data;
                        } else {
                            self.forwardOscHeader(ctx, cb);
                            self.emitOrdinary(ctx, cb, input[idx - 1 .. idx]);
                            self.state = .osc_passthrough;
                        }
                    } else {
                        self.osc_hdr[self.osc_hdr_len] = b;
                        self.osc_hdr_len += 1;
                        if (std.mem.eql(u8, self.osc_hdr[0..self.osc_hdr_len], "1337;FilePart=")) {
                            const info = parseItermHeader(self.osc_hdr[0..self.osc_hdr_len], &self.limits);
                            self.iterm_meta = info.meta;
                            self.reject_reason = info.reject;
                            self.rejected = info.reject != .none;
                            self.osc_hdr_len = 0;
                            self.state = .osc_iterm_data;
                        }
                    }
                },
                .osc_forward_esc => {
                    if (b == '\\') {
                        self.finishOscHeader(ctx, cb, "\x1b\\");
                    } else {
                        const info = parseItermHeader(self.osc_hdr[0..self.osc_hdr_len], &self.limits);
                        if (info.is_iterm) {
                            self.iterm_meta = info.meta;
                            self.rejected = true;
                            self.reject_reason = .malformed_payload;
                            self.osc_hdr_len = 0;
                            self.state = if (b == 0x1B) .osc_iterm_esc else .osc_iterm_data;
                        } else {
                            self.forwardOscHeader(ctx, cb);
                            self.emitOrdinary(ctx, cb, "\x18");
                            self.state = .esc;
                            idx -= 1;
                        }
                    }
                },
                .osc_passthrough => {
                    if (b == 0x1B) {
                        self.state = .osc_passthrough_esc;
                    } else {
                        self.emitOrdinary(ctx, cb, input[idx - 1 .. idx]);
                        if (b == 0x07 or b == 0x9C) self.state = .ground;
                    }
                },
                .osc_passthrough_esc => {
                    if (b == '\\') {
                        self.emitOrdinary(ctx, cb, "\x1b\\");
                        self.state = .ground;
                    } else {
                        self.emitOrdinary(ctx, cb, "\x18");
                        self.state = .esc;
                        idx -= 1;
                    }
                },
                .osc_iterm_data => {
                    if (b == 0x07 or b == 0x9C) {
                        self.emitIterm2(ctx, cb, true);
                        self.state = .ground;
                    } else if (b == 0x1B) {
                        self.state = .osc_iterm_esc;
                    } else if (!self.rejected) {
                        var run_end = idx - 1;
                        while (run_end < input.len) {
                            const c = input[run_end];
                            if (c == 0x07 or c == 0x9C or c == 0x1B or c == 0x18 or c == 0x1A) break;
                            run_end += 1;
                        }
                        const slice = input[idx - 1 .. run_end];
                        idx = run_end;
                        if (self.payload.items.len + slice.len > self.limits.max_encoded_payload_bytes) {
                            self.clearPayload();
                            self.rejected = true;
                            self.reject_reason = .encoded_size_exceeded;
                        } else {
                            self.appendPayload(slice, self.limits.max_encoded_payload_bytes);
                        }
                    } else {
                        while (idx < input.len and input[idx] != 0x07 and input[idx] != 0x9C and input[idx] != 0x1B and input[idx] != 0x18 and input[idx] != 0x1A) : (idx += 1) {}
                    }
                },
                .osc_iterm_esc => {
                    if (b == '\\') {
                        self.emitIterm2(ctx, cb, true);
                        self.state = .ground;
                    } else {
                        self.rejected = true;
                        self.reject_reason = .malformed_payload;
                        self.state = if (b == 0x1B) .osc_iterm_esc else .osc_iterm_data;
                    }
                },
                .dcs_header => {
                    if (b == 0x1B) {
                        self.state = .dcs_esc;
                    } else {
                        self.emitOrdinary(ctx, cb, input[idx - 1 .. idx]);
                        if (b >= 0x40 and b <= 0x7E) self.state = .dcs_body;
                        if (b == 0x9C) self.state = .ground;
                    }
                },
                .dcs_body => {
                    if (b == 0x1B) {
                        self.state = .dcs_esc;
                    } else {
                        self.emitOrdinary(ctx, cb, input[idx - 1 .. idx]);
                        if (b == 0x9C) self.state = .ground;
                    }
                },
                .dcs_esc => {
                    if (b == '\\') {
                        self.emitOrdinary(ctx, cb, "\x1b\\");
                        self.state = .ground;
                    } else {
                        // Deliver cancellation before diverting a subsequent APC or OSC.
                        self.emitOrdinary(ctx, cb, "\x18");
                        self.state = .esc;
                        idx -= 1;
                    }
                },
                else => self.state = .ground,
            }
        }
        return idx;
    }
};
