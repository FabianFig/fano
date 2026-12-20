const std = @import("std");
const policy = @import("policy.zig");
const budget = @import("budget.zig");
const decoder = @import("decoder.zig");
const Meta = @import("parser.zig").VtGraphicsScanner.KittyMeta;

pub const Assembler = struct {
    pub const idle_limit_ms: u64 = 120_000;
    const m: u64 = 1 << ('m' - 'a');
    const q: u64 = 1 << ('q' - 'a');

    pub const Result = union(enum) {
        pending,
        ready: struct { meta: Meta, image: decoder.DecodedImage },
        rejected: struct { reason: policy.DenyReason, meta: ?Meta = null },
    };

    const Transfer = struct {
        meta: Meta,
        storage: []u8 = &.{},
        len: usize = 0,
        chunks: usize = 0,
        last_ms: u64,
    };

    allocator: std.mem.Allocator,
    ledger: *budget.ProcessBudget,
    session_id: u64,
    limits: policy.PolicyLimits,
    pending: ?Transfer = null,
    multipart_final_part: bool = false,

    pub fn cancel(self: *Assembler) void {
        if (self.pending) |transfer| {
            self.allocator.free(transfer.storage);
            self.ledger.releasePendingEntry(self.session_id, transfer.storage.len);
        }
        self.pending = null;
        self.multipart_final_part = false;
    }

    // The session owner supplies a monotonic time and calls this on its idle timer.
    pub fn expire(self: *Assembler, now_ms: u64) void {
        if (self.pending) |transfer| {
            if (now_ms -| transfer.last_ms >= idle_limit_ms) self.cancel();
        }
    }

    pub fn submit(self: *Assembler, now_ms: u64, meta: Meta, payload: []const u8) Result {
        self.expire(now_ms);
        const continuation = meta.seen_keys_mask & m != 0 and meta.seen_keys_mask & ~(m | q) == 0;
        if (self.pending != null and !continuation) {
            self.cancel();
            return .{ .rejected = .{ .reason = .malformed_header } };
        }
        if (self.pending == null) {
            if (continuation) return .{ .rejected = .{ .reason = .malformed_header } };
            if (meta.action != 't' and meta.action != 'T' and meta.action != 'q') return .{ .rejected = .{ .reason = .unsupported_format } };
            if (!meta.more_chunks) return self.decode(meta, payload);
            const admitted = self.ledger.reservePendingNew(self.session_id, 0);
            if (admitted != .none) return .{ .rejected = .{ .reason = admitted } };
            self.pending = .{ .meta = meta, .last_ms = now_ms };
        }

        const bad_payload = payload.len > 4096 or
            (meta.more_chunks and (payload.len == 0 or payload.len % 4 != 0 or std.mem.indexOfScalar(u8, payload, '=') != null));
        if (bad_payload) {
            self.cancel();
            return .{ .rejected = .{ .reason = .malformed_payload } };
        }
        const reason = self.append(now_ms, payload);
        if (reason != .none) return .{ .rejected = .{ .reason = reason } };
        // Accepted continuations can override quiet mode with a nonzero value.
        // Both an omitted q and q=0 preserve the effective transmission mode.
        const transfer = &self.pending.?;
        if (continuation and meta.quiet != 0) transfer.meta.quiet = meta.quiet;
        if (meta.more_chunks) return .pending;

        defer self.cancel();
        return self.decode(transfer.meta, transfer.storage[0..transfer.len]);
    }

    pub fn beginMultipart(self: *Assembler, now_ms: u64) policy.DenyReason {
        self.cancel();
        const admitted = self.ledger.reservePendingNew(self.session_id, 0);
        if (admitted == .none) self.pending = .{ .meta = .{ .format = 100 }, .last_ms = now_ms };
        return admitted;
    }

    pub fn multipartPart(self: *Assembler, now_ms: u64, payload: []const u8) policy.DenyReason {
        if (self.pending == null or self.multipart_final_part or payload.len == 0 or
            payload.len % 4 != 0 or payload.len > 1024 * 1024)
        {
            self.cancel();
            return .malformed_payload;
        }
        self.multipart_final_part = std.mem.indexOfScalar(u8, payload, '=') != null;
        return self.append(now_ms, payload);
    }

    pub fn finishMultipart(self: *Assembler) Result {
        const transfer = self.pending orelse return .{ .rejected = .{ .reason = .malformed_header } };
        defer self.cancel();
        return self.decode(transfer.meta, transfer.storage[0..transfer.len]);
    }

    fn append(self: *Assembler, now_ms: u64, payload: []const u8) policy.DenyReason {
        const transfer = &self.pending.?;
        const total = policy.Arithmetic.checkedAdd(transfer.len, payload.len) catch {
            self.cancel();
            return .arithmetic_overflow;
        };
        if (total > self.limits.max_encoded_payload_bytes or transfer.chunks >= self.limits.max_chunks_per_image) {
            self.cancel();
            return .encoded_size_exceeded;
        }
        if (total > transfer.storage.len) {
            const capacity = @min(self.limits.max_encoded_payload_bytes, @max(total, transfer.storage.len * 2));
            const admitted = self.ledger.reservePendingAdd(self.session_id, capacity);
            if (admitted != .none) {
                self.cancel();
                return admitted;
            }
            const new_storage = self.allocator.alloc(u8, capacity) catch {
                self.ledger.releasePendingBytes(self.session_id, capacity);
                self.cancel();
                return .decoder_failed;
            };
            @memcpy(new_storage[0..transfer.len], transfer.storage[0..transfer.len]);
            self.allocator.free(transfer.storage);
            self.ledger.releasePendingBytes(self.session_id, transfer.storage.len);
            transfer.storage = new_storage;
        }
        @memcpy(transfer.storage[transfer.len..total], payload);
        transfer.len = total;
        transfer.chunks += 1;
        transfer.last_ms = now_ms;
        return .none;
    }

    fn decode(self: *Assembler, meta: Meta, payload: []const u8) Result {
        return switch (decoder.decodeKittyPayload(
            self.allocator,
            self.ledger,
            self.session_id,
            &self.limits,
            meta.format,
            meta.compression,
            meta.width,
            meta.height,
            payload,
        )) {
            .ok => |image| .{ .ready = .{ .meta = meta, .image = image } },
            .err => |reason| .{ .rejected = .{ .reason = reason, .meta = meta } },
        };
    }
};
