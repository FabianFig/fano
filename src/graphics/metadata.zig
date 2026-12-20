const std = @import("std");
const policy = @import("policy.zig");

pub const ImageProbe = struct {
    ok: bool = false,
    reason: policy.DenyReason = .none,

    width: u32 = 0,
    height: u32 = 0,
    decoded_rgba_bytes: usize = 0,
    bytes_per_pixel: u8 = 0,
};

const PNG_SIG = [8]u8{ 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A };

fn readBeU32(b: []const u8) u32 {
    return (@as(u32, b[0]) << 24) | (@as(u32, b[1]) << 16) | (@as(u32, b[2]) << 8) | @as(u32, b[3]);
}

fn validateDimensions(width: u32, height: u32, limits: *const policy.PolicyLimits) struct { ok: bool, reason: policy.DenyReason, rgba_bytes: usize } {
    if (width == 0 or height == 0) return .{ .ok = false, .reason = .invalid_dimensions, .rgba_bytes = 0 };
    if (width > limits.max_width or height > limits.max_height) return .{ .ok = false, .reason = .dimensions_exceed_limit, .rgba_bytes = 0 };
    const pixels = policy.Arithmetic.checkedMul(@as(usize, width), @as(usize, height)) catch return .{ .ok = false, .reason = .arithmetic_overflow, .rgba_bytes = 0 };
    if (pixels > limits.max_pixels) return .{ .ok = false, .reason = .pixels_exceed_limit, .rgba_bytes = 0 };
    const rgba_bytes = policy.Arithmetic.checkedImageBytes(width, height, 4) catch |err| {
        return .{ .ok = false, .reason = if (err == error.Overflow) .arithmetic_overflow else .invalid_dimensions, .rgba_bytes = 0 };
    };
    if (rgba_bytes > limits.max_decoded_image_bytes) return .{ .ok = false, .reason = .decoded_size_exceeded, .rgba_bytes = 0 };
    return .{ .ok = true, .reason = .none, .rgba_bytes = rgba_bytes };
}

/// Strictly inspects PNG signature, IHDR width/height/depth/color, chunk table structure and CRCs,
/// and total compressed IDAT size before reserving filter and pixel buffers.
pub fn probePng(data: []const u8, limits: *const policy.PolicyLimits) ImageProbe {
    if (!limits.enabled) return .{ .ok = false, .reason = .disabled };
    if (data.len < 8 + 12 + 13 + 12) return .{ .ok = false, .reason = .malformed_payload };
    if (!std.mem.eql(u8, data[0..8], &PNG_SIG)) return .{ .ok = false, .reason = .unsupported_format };

    var off: usize = 8;
    var chunk_count: usize = 0;
    var total_idat: usize = 0;
    var saw_ihdr = false;
    var saw_iend = false;
    var bytes_per_pixel: u8 = 0;
    var idat_ended = false;
    var width: u32 = 0;
    var height: u32 = 0;

    while (off < data.len) {
        if (off + 8 > data.len) return .{ .ok = false, .reason = .malformed_payload };
        const clen: usize = @intCast(readBeU32(data[off .. off + 4]));
        const ctype = data[off + 4 .. off + 8];
        off += 8;

        chunk_count += 1;
        if (chunk_count > limits.max_png_chunks) return .{ .ok = false, .reason = .malformed_payload };
        if (clen > limits.max_png_single_chunk_bytes) return .{ .ok = false, .reason = .compressed_size_exceeded };

        const need = policy.Arithmetic.checkedAdd(clen, 4) catch return .{ .ok = false, .reason = .arithmetic_overflow };
        if (need > data.len - off) return .{ .ok = false, .reason = .malformed_payload };
        const cdata = data[off .. off + clen];
        const crc = std.hash.Crc32.hash(data[off - 4 .. off + clen]);
        if (crc != readBeU32(data[off + clen ..][0..4])) return .{ .reason = .malformed_payload };
        off += need;

        if (!saw_ihdr) {
            if (!std.mem.eql(u8, ctype, "IHDR") or clen != 13) return .{ .ok = false, .reason = .malformed_payload };
            width = readBeU32(cdata[0..4]);
            height = readBeU32(cdata[4..8]);
            const depth = cdata[8];
            const ctype_png = cdata[9];
            if (cdata[10] != 0 or cdata[11] != 0 or (cdata[12] != 0 and cdata[12] != 1)) {
                return .{ .ok = false, .reason = .malformed_payload };
            }
            if (depth != 8 or cdata[12] != 0) return .{ .reason = .unsupported_format };
            bytes_per_pixel = switch (ctype_png) {
                2 => 3,
                6 => 4,
                else => return .{ .reason = .unsupported_format },
            };
            // Preliminary width/height limit check right at IHDR before walking remaining chunks
            if (width == 0 or height == 0) return .{ .ok = false, .reason = .invalid_dimensions };
            if (width > limits.max_width or height > limits.max_height) return .{ .ok = false, .reason = .dimensions_exceed_limit };
            const px = policy.Arithmetic.checkedMul(@as(usize, width), @as(usize, height)) catch return .{ .ok = false, .reason = .arithmetic_overflow };
            if (px > limits.max_pixels) return .{ .ok = false, .reason = .pixels_exceed_limit };
            const rgba_check = policy.Arithmetic.checkedImageBytes(width, height, 4) catch return .{ .ok = false, .reason = .arithmetic_overflow };
            if (rgba_check > limits.max_decoded_image_bytes) return .{ .ok = false, .reason = .decoded_size_exceeded };
            saw_ihdr = true;
        } else if (std.mem.eql(u8, ctype, "IDAT")) {
            if (idat_ended) return .{ .reason = .malformed_payload };
            total_idat = policy.Arithmetic.checkedAdd(total_idat, clen) catch return .{ .ok = false, .reason = .arithmetic_overflow };
            if (total_idat > limits.max_compressed_bytes) return .{ .ok = false, .reason = .compressed_size_exceeded };
        } else if (std.mem.eql(u8, ctype, "IEND")) {
            if (clen != 0 or off != data.len) return .{ .reason = .malformed_payload };
            saw_iend = true;
            break;
        } else {
            if ((ctype[0] & 0x20 == 0 and !std.mem.eql(u8, ctype, "PLTE")) or
                std.mem.eql(u8, ctype, "tRNS") or std.mem.eql(u8, ctype, "acTL"))
                return .{ .reason = .unsupported_format };
            if (total_idat != 0) idat_ended = true;
        }
    }
    if (!saw_ihdr or !saw_iend or total_idat == 0) return .{ .ok = false, .reason = .malformed_payload };
    const dim_ok = validateDimensions(width, height, limits);
    if (!dim_ok.ok) return .{ .ok = false, .reason = dim_ok.reason };
    return .{
        .ok = true,

        .bytes_per_pixel = bytes_per_pixel,
        .width = width,
        .height = height,
        .decoded_rgba_bytes = dim_ok.rgba_bytes,
    };
}
