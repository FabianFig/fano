const std = @import("std");
const flate = std.compress.flate;
const policy = @import("policy.zig");
const budget = @import("budget.zig");
const metadata = @import("metadata.zig");

pub const DecodedImage = struct {
    width: u32,
    height: u32,
    premul_rgba: []u8,
    reservation: budget.Reservation,

    pub fn deinit(self: *DecodedImage, allocator: std.mem.Allocator) void {
        allocator.free(self.premul_rgba);
        self.reservation.release();
        self.* = undefined;
    }
};

fn premultiplyRgbaInPlace(buf: []u8) void {
    var i: usize = 0;
    while (i < buf.len) : (i += 4) {
        const alpha: u32 = buf[i + 3];
        for (buf[i..][0..3]) |*channel| {
            channel.* = @intCast((@as(u32, channel.*) * alpha + 127) / 255);
        }
    }
}

fn expandRgb(rgb: []const u8, rgba: []u8) void {
    for (0..rgb.len / 3) |i| {
        rgba[i * 4 ..][0..3].* = rgb[i * 3 ..][0..3].*;
        rgba[i * 4 + 3] = 255;
    }
}

fn inflate(wire: []const u8, output: []u8, window: []u8) !void {
    var input: std.Io.Reader = .fixed(wire);
    var decomp: flate.Decompress = .init(&input, .zlib, window);
    if (try decomp.reader.readSliceShort(output) != output.len) return error.MalformedPayload;
    var extra: [1]u8 = undefined;
    if (try decomp.reader.readSliceShort(&extra) != 0) return error.OutputExceeded;
    if (input.bufferedLen() != 0) return error.MalformedPayload;
}

const Result = union(enum) { ok: DecodedImage, err: policy.DenyReason };

pub fn decodeKittyPayload(
    allocator: std.mem.Allocator,
    ledger: *budget.ProcessBudget,
    session_id: u64,
    limits: *const policy.PolicyLimits,
    format: u32,
    compression: u8,
    width: u32,
    height: u32,
    encoded: []const u8,
) Result {
    if (!policy.COMPILE_GRAPHICS_AVAILABLE or !limits.enabled) return .{ .err = .disabled };
    if (format != 24 and format != 32 and format != 100) return .{ .err = .unsupported_format };
    if (compression != 0 and (compression != 'z' or format == 100)) return .{ .err = .unsupported_compression };
    if (encoded.len > limits.max_encoded_payload_bytes) return .{ .err = .encoded_size_exceeded };
    const decoder = std.base64.standard.Decoder;
    const wire_len = decoder.calcSizeForSlice(encoded) catch return .{ .err = .malformed_payload };
    if (wire_len == 0) return .{ .err = .malformed_payload };

    var slot = ledger.tryAcquireDecodeSlot() orelse return .{ .err = .concurrent_decode_limit };
    defer slot.release();

    if (format == 100) {
        if (wire_len > limits.max_compressed_bytes) return .{ .err = .compressed_size_exceeded };
        const admission = ledger.tryReserveCpu(session_id, wire_len);
        var token = admission.token orelse return .{ .err = admission.reason };
        defer token.release();
        const wire = allocator.alloc(u8, wire_len) catch return .{ .err = .decoder_failed };
        defer allocator.free(wire);
        decoder.decode(wire, encoded) catch return .{ .err = .malformed_payload };
        const png = metadata.probePng(wire, limits);
        if (!png.ok) return .{ .err = png.reason };
        if ((width != 0 and width != png.width) or (height != 0 and height != png.height))
            return .{ .err = .invalid_dimensions };
        return decodePng(allocator, ledger, session_id, wire, png);
    }

    const pixel_size: u8 = if (format == 24) 3 else 4;
    const dims = ledger.validateDimensions(width, height, 4);
    if (!dims.ok) return .{ .err = dims.reason };
    const raw_len = dims.decoded_bytes / 4 * pixel_size;
    if (compression == 0 and raw_len != wire_len) return .{ .err = .malformed_payload };
    if (compression != 0 and wire_len > limits.max_compressed_bytes) return .{ .err = .compressed_size_exceeded };

    const scratch_len = (if (pixel_size == 3) raw_len else 0) +
        (if (compression != 0) wire_len + flate.max_window_len else 0);
    const scratch_admission = ledger.tryReserveCpu(session_id, scratch_len);
    var scratch_token = scratch_admission.token orelse return .{ .err = scratch_admission.reason };
    defer scratch_token.release();

    const image_admission = ledger.tryReserveCpu(session_id, dims.decoded_bytes);
    var token = image_admission.token orelse return .{ .err = image_admission.reason };
    var keep = false;
    defer if (!keep) token.release();
    const scratch = allocator.alloc(u8, scratch_len) catch return .{ .err = .decoder_failed };
    defer allocator.free(scratch);
    const pixels = allocator.alloc(u8, dims.decoded_bytes) catch return .{ .err = .decoder_failed };
    defer if (!keep) allocator.free(pixels);

    const raw = if (pixel_size == 3) scratch[0..raw_len] else pixels;
    if (compression != 0) {
        const compressed = scratch[scratch_len - flate.max_window_len - wire_len ..][0..wire_len];
        const window = scratch[scratch_len - flate.max_window_len ..];
        decoder.decode(compressed, encoded) catch return .{ .err = .malformed_payload };
        inflate(compressed, raw, window) catch |err| return .{
            .err = if (err == error.OutputExceeded) .inflation_ratio_exceeded else .malformed_payload,
        };
    } else {
        decoder.decode(raw, encoded) catch return .{ .err = .malformed_payload };
    }
    if (pixel_size == 3) expandRgb(raw, pixels) else premultiplyRgbaInPlace(pixels);
    keep = true;
    return .{ .ok = .{ .width = width, .height = height, .premul_rgba = pixels, .reservation = token } };
}

pub fn decodeIterm2Payload(
    allocator: std.mem.Allocator,
    ledger: *budget.ProcessBudget,
    session_id: u64,
    limits: *const policy.PolicyLimits,
    encoded: []const u8,
) Result {
    if (!limits.iterm2_enabled) return .{ .err = .protocol_unavailable };
    return decodeKittyPayload(allocator, ledger, session_id, limits, 100, 0, 0, 0, encoded);
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p = @as(i32, a) + @as(i32, b) - @as(i32, c);
    const da = @abs(p - a);
    const db = @abs(p - b);
    const dc = @abs(p - c);
    if (da <= db and da <= dc) return a;
    return if (db <= dc) b else c;
}

fn decodePng(
    allocator: std.mem.Allocator,
    ledger: *budget.ProcessBudget,
    session_id: u64,
    wire: []u8,
    png: metadata.ImageProbe,
) Result {
    const bpp: usize = png.bytes_per_pixel;
    const row_size = @as(usize, png.width) * bpp + 1;
    const filtered_len = row_size * png.height;
    const scratch_admission = ledger.tryReserveCpu(session_id, filtered_len + flate.max_window_len);
    var scratch_token = scratch_admission.token orelse return .{ .err = scratch_admission.reason };
    defer scratch_token.release();
    const admission = ledger.tryReserveCpu(session_id, png.decoded_rgba_bytes);
    var token = admission.token orelse return .{ .err = admission.reason };
    var keep = false;
    defer if (!keep) token.release();

    // The probe validated the chunk table. Compact IDAT in place before inflation.
    var offset: usize = 8;
    var idat_len: usize = 0;
    while (offset < wire.len) {
        const len = std.mem.readInt(u32, wire[offset..][0..4], .big);
        if (std.mem.eql(u8, wire[offset + 4 ..][0..4], "IDAT")) {
            std.mem.copyForwards(u8, wire[idat_len..][0..len], wire[offset + 8 ..][0..len]);
            idat_len += len;
        }
        offset += @as(usize, len) + 12;
    }

    const scratch = allocator.alloc(u8, filtered_len + flate.max_window_len) catch return .{ .err = .decoder_failed };
    defer allocator.free(scratch);
    const filtered = scratch[0..filtered_len];
    inflate(wire[0..idat_len], filtered, scratch[filtered_len..]) catch |err| return .{
        .err = if (err == error.OutputExceeded) .inflation_ratio_exceeded else .malformed_payload,
    };
    const pixels = allocator.alloc(u8, png.decoded_rgba_bytes) catch return .{ .err = .decoder_failed };
    defer if (!keep) allocator.free(pixels);
    const output_stride = @as(usize, png.width) * 4;
    for (0..png.height) |y| {
        const row = filtered[y * row_size ..][0..row_size];
        for (1..row_size) |x| {
            const left = if (x > bpp) row[x - bpp] else 0;
            const up = if (y > 0) filtered[(y - 1) * row_size + x] else 0;
            const upper_left = if (y > 0 and x > bpp) filtered[(y - 1) * row_size + x - bpp] else 0;
            const predictor: u8 = switch (row[0]) {
                0 => 0,
                1 => left,
                2 => up,
                3 => @intCast((@as(u16, left) + up) / 2),
                4 => paeth(left, up, upper_left),
                else => return .{ .err = .malformed_payload },
            };
            row[x] +%= predictor;
        }
        const dst = pixels[y * output_stride ..][0..output_stride];
        if (bpp == 3) expandRgb(row[1..], dst) else @memcpy(dst, row[1..]);
    }
    premultiplyRgbaInPlace(pixels);
    keep = true;
    return .{ .ok = .{ .width = png.width, .height = png.height, .premul_rgba = pixels, .reservation = token } };
}
