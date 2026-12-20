const std = @import("std");
const build_options = @import("build_options");
const schema = @import("../config/schema.zig");

/// Compile-time candidate switch: always `false` in ordinary `fano.exe`,
/// `true` only when built with `-Dgraphics=true` (`fano-gfx.exe`).
pub const COMPILE_GRAPHICS_AVAILABLE: bool = build_options.enable_graphics;

/// Hard un-overridable upper safety ceilings even when user TOML configures large budgets.
pub const HARD_MAX_IMAGE_DIM: u32 = 4096;
pub const HARD_MAX_PIXELS: usize = 4096 * 4096;
pub const HARD_MAX_DECODED_BYTES: usize = 64 * 1024 * 1024;
pub const HARD_MAX_ENCODED_BYTES: usize = 32 * 1024 * 1024;
pub const HARD_MAX_COMPRESSED_BYTES: usize = 16 * 1024 * 1024;
pub const HARD_MAX_APC_HEADER_BYTES: usize = 4096;
pub const HARD_MAX_APC_KV_PAIRS: usize = 32;
pub const HARD_MAX_SINGLE_CHUNK_BYTES: usize = 2 * 1024 * 1024;
pub const HARD_MAX_CHUNKS_PER_IMAGE: usize = 8192;
pub const HARD_MAX_PENDING_TRANSMISSIONS: usize = 8;
pub const HARD_MAX_PENDING_BYTES_PER_SESSION: usize = 32 * 1024 * 1024;
pub const HARD_MAX_IMAGES_PER_SESSION: usize = 128;
pub const HARD_MAX_PLACEMENTS_PER_SESSION: usize = 512;
pub const HARD_MAX_SESSION_CPU_BYTES: usize = 128 * 1024 * 1024;
pub const HARD_MAX_SESSION_GPU_BYTES: usize = 128 * 1024 * 1024;
pub const HARD_MAX_PROCESS_CPU_BYTES: usize = 256 * 1024 * 1024;
pub const HARD_MAX_PROCESS_GPU_BYTES: usize = 256 * 1024 * 1024;
pub const HARD_MAX_CONCURRENT_DECODES: usize = 2;
pub const HARD_MAX_PNG_CHUNKS: usize = 512;
pub const HARD_MAX_PNG_SINGLE_CHUNK_BYTES: usize = 8 * 1024 * 1024;
pub const HARD_MAX_RESPONSE_BYTES: usize = 256;

/// Checked protocol arithmetic eliminating integer wraparound/underflow prior to allocations.
pub const Arithmetic = struct {
    pub fn checkedMul(a: usize, b: usize) error{Overflow}!usize {
        return std.math.mul(usize, a, b) catch error.Overflow;
    }

    pub fn checkedAdd(a: usize, b: usize) error{Overflow}!usize {
        return std.math.add(usize, a, b) catch error.Overflow;
    }

    pub fn checkedImageBytes(width: u32, height: u32, bpp: u8) error{ InvalidDimensions, Overflow }!usize {
        if (width == 0 or height == 0) return error.InvalidDimensions;
        if (bpp != 1 and bpp != 2 and bpp != 3 and bpp != 4) return error.InvalidDimensions;
        const pixels = try checkedMul(@as(usize, width), @as(usize, height));
        return try checkedMul(pixels, @as(usize, bpp));
    }
};

pub const TransportKind = enum {
    verified_passthrough,
    observed_inbox_passthrough,
    stripped_known_inbox,
    unknown,

    pub fn toString(self: TransportKind) []const u8 {
        return switch (self) {
            .verified_passthrough => "verified-passthrough",
            .observed_inbox_passthrough => "observed-inbox-passthrough",
            .stripped_known_inbox => "stripped-inbox",
            .unknown => "unknown",
        };
    }
};

pub const ConptyTransportCaps = struct {
    backend: schema.ConptyBackend = .inbox,
    version: []const u8 = "inbox-kernel32",
    kitty_apc: TransportKind = .stripped_known_inbox,
    osc1337: TransportKind = .observed_inbox_passthrough,

    pub fn forBackend(backend: schema.ConptyBackend) ConptyTransportCaps {
        return switch (backend) {
            .inbox => .{
                .backend = .inbox,
                .version = "inbox-kernel32",
                .kitty_apc = .stripped_known_inbox,
                .osc1337 = .observed_inbox_passthrough,
            },
            .preview => .{
                .backend = .preview,
                .version = "1.26.261109003-preview",
                .kitty_apc = .verified_passthrough,
                .osc1337 = .verified_passthrough,
            },
        };
    }
};

pub const PolicyLimits = struct {
    enabled: bool = false,
    kitty_enabled: bool = false,
    iterm2_enabled: bool = false,

    max_width: u32 = HARD_MAX_IMAGE_DIM,
    max_height: u32 = HARD_MAX_IMAGE_DIM,
    max_pixels: usize = HARD_MAX_PIXELS,
    max_decoded_image_bytes: usize = 64 * 1024 * 1024,
    max_encoded_payload_bytes: usize = 24 * 1024 * 1024,
    max_compressed_bytes: usize = 16 * 1024 * 1024,

    max_apc_header_bytes: usize = HARD_MAX_APC_HEADER_BYTES,
    max_apc_kv_pairs: usize = HARD_MAX_APC_KV_PAIRS,
    max_single_chunk_bytes: usize = HARD_MAX_SINGLE_CHUNK_BYTES,
    max_chunks_per_image: usize = HARD_MAX_CHUNKS_PER_IMAGE,
    max_pending_transmissions_per_session: usize = 4,
    max_pending_bytes_per_session: usize = 24 * 1024 * 1024,

    max_png_chunks: usize = HARD_MAX_PNG_CHUNKS,
    max_png_single_chunk_bytes: usize = HARD_MAX_PNG_SINGLE_CHUNK_BYTES,

    max_images_per_session: usize = 64,
    max_placements_per_session: usize = 256,
    max_session_cpu_bytes: usize = 96 * 1024 * 1024,
    max_session_gpu_bytes: usize = 96 * 1024 * 1024,
    max_process_cpu_bytes: usize = 192 * 1024 * 1024,
    max_process_gpu_bytes: usize = 192 * 1024 * 1024,
    max_concurrent_decodes: usize = HARD_MAX_CONCURRENT_DECODES,

    pub fn effectiveKittyEnabled(self: *const PolicyLimits, caps: ConptyTransportCaps) bool {
        if (!COMPILE_GRAPHICS_AVAILABLE or !self.enabled or !self.kitty_enabled) return false;
        return caps.kitty_apc == .verified_passthrough;
    }

    pub fn effectiveIterm2Enabled(self: *const PolicyLimits, caps: ConptyTransportCaps) bool {
        if (!COMPILE_GRAPHICS_AVAILABLE or !self.enabled or !self.iterm2_enabled) return false;
        return caps.osc1337 == .verified_passthrough or caps.osc1337 == .observed_inbox_passthrough;
    }
};

pub const DenyReason = enum {
    none,
    disabled,
    protocol_unavailable,
    transport_unavailable,
    unsupported_medium,
    unsupported_format,
    unsupported_compression,
    invalid_dimensions,
    dimensions_exceed_limit,
    pixels_exceed_limit,
    arithmetic_overflow,
    encoded_size_exceeded,
    compressed_size_exceeded,
    decoded_size_exceeded,
    inflation_ratio_exceeded,
    pending_transmissions_exceeded,
    pending_bytes_exceeded,
    session_image_count_exceeded,
    session_placement_count_exceeded,
    session_cpu_quota_exceeded,
    session_gpu_quota_exceeded,
    process_cpu_quota_exceeded,
    process_gpu_quota_exceeded,
    concurrent_decode_limit,
    malformed_header,
    malformed_payload,
    decoder_failed,
    gpu_alloc_failed,

    pub fn toKittyErrorPrefix(self: DenyReason) []const u8 {
        return switch (self) {
            .none => "OK",
            .disabled, .protocol_unavailable, .transport_unavailable, .unsupported_medium, .unsupported_format, .unsupported_compression => "ENOTSUPPORTED",
            .invalid_dimensions, .malformed_header, .malformed_payload, .decoder_failed => "EINVAL",
            .dimensions_exceed_limit, .pixels_exceed_limit, .arithmetic_overflow, .encoded_size_exceeded, .compressed_size_exceeded, .decoded_size_exceeded, .inflation_ratio_exceeded => "E2BIG",
            .pending_transmissions_exceeded, .pending_bytes_exceeded, .session_image_count_exceeded, .session_placement_count_exceeded, .session_cpu_quota_exceeded, .session_gpu_quota_exceeded, .process_cpu_quota_exceeded, .process_gpu_quota_exceeded, .concurrent_decode_limit, .gpu_alloc_failed => "ENOSPC",
        };
    }

    pub fn description(self: DenyReason) []const u8 {
        return switch (self) {
            .none => "ok",
            .disabled => "graphics disabled by policy",
            .protocol_unavailable => "graphics protocol disabled",
            .transport_unavailable => "active ConPTY transport strips this protocol",
            .unsupported_medium => "file/temp/shared-memory medium forbidden",
            .unsupported_format => "unsupported image pixel format",
            .unsupported_compression => "unsupported compression mode",
            .invalid_dimensions => "invalid or zero image dimensions",
            .dimensions_exceed_limit => "image dimensions exceed policy limit",
            .pixels_exceed_limit => "pixel count exceeds policy limit",
            .arithmetic_overflow => "checked arithmetic overflow",
            .encoded_size_exceeded => "encoded payload exceeds limit",
            .compressed_size_exceeded => "compressed stream exceeds limit",
            .decoded_size_exceeded => "decoded image bytes exceed limit",
            .inflation_ratio_exceeded => "decompression inflation ratio/bound exceeded",
            .pending_transmissions_exceeded => "too many concurrent pending chunk transfers",
            .pending_bytes_exceeded => "pending chunk bytes exceed limit",
            .session_image_count_exceeded => "session image count quota reached",
            .session_placement_count_exceeded => "session placement count quota reached",
            .session_cpu_quota_exceeded => "session CPU memory quota exceeded",
            .session_gpu_quota_exceeded => "session GPU memory quota exceeded",
            .process_cpu_quota_exceeded => "process-wide CPU memory quota exceeded",
            .process_gpu_quota_exceeded => "process-wide GPU memory quota exceeded",
            .concurrent_decode_limit => "concurrent decoder slots saturated",
            .malformed_header => "malformed control header",
            .malformed_payload => "malformed or truncated image payload",
            .decoder_failed => "bounded decoder rejected payload",
            .gpu_alloc_failed => "Direct3D 11 texture creation failed",
        };
    }
};
