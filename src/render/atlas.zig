const std = @import("std");
const bridge = @import("bridge.zig");

pub const GlyphKey = struct {
    font_id: u32,
    glyph_id: u16,
    em_px_q6: u32,
};

pub const CachedGlyph = struct {
    left: i32,
    top: i32,
    width: u32,
    height: u32,
    u0: f32,
    v0: f32,
    u1: f32,
    v1: f32,
};

const KeyContext = struct {
    pub fn hash(_: @This(), k: GlyphKey) u64 {
        var h: u64 = 0xcbf29ce484222325;
        inline for (.{ k.font_id, @as(u32, k.glyph_id), k.em_px_q6 }) |v| {
            h ^= v;
            h *%= 0x100000001b3;
        }
        return h;
    }

    pub fn eql(_: @This(), a: GlyphKey, b: GlyphKey) bool {
        return a.font_id == b.font_id and a.glyph_id == b.glyph_id and a.em_px_q6 == b.em_px_q6;
    }
};

pub const GlyphAtlas = struct {
    allocator: std.mem.Allocator,
    size: u32,
    cursor_x: u32 = 1,
    cursor_y: u32 = 1,
    row_h: u32 = 0,
    evictions: u32 = 0,
    map: std.HashMap(GlyphKey, CachedGlyph, KeyContext, 80),
    scratch: []u8,

    pub fn init(allocator: std.mem.Allocator, size: u32) !GlyphAtlas {
        const scratch = try allocator.alloc(u8, 256 * 256);
        errdefer allocator.free(scratch);
        return .{
            .allocator = allocator,
            .size = size,
            .map = std.HashMap(GlyphKey, CachedGlyph, KeyContext, 80).init(allocator),
            .scratch = scratch,
        };
    }

    pub fn deinit(self: *GlyphAtlas) void {
        self.map.deinit();
        self.allocator.free(self.scratch);
    }

    pub fn clear(self: *GlyphAtlas, count_eviction: bool) void {
        self.map.clearRetainingCapacity();
        self.cursor_x = 1;
        self.cursor_y = 1;
        self.row_h = 0;
        if (count_eviction) self.evictions += 1;
    }

    pub fn getOrRasterize(
        self: *GlyphAtlas,
        gfx: *bridge.CeGfxCtx,
        font_id: u32,
        glyph_id: u16,
        em_px: f32,
    ) !CachedGlyph {
        const q6: u32 = @intFromFloat(@round(std.math.clamp(em_px, 1.0, 256.0) * 64.0));
        const key: GlyphKey = .{
            .font_id = font_id,
            .glyph_id = glyph_id,
            .em_px_q6 = q6,
        };
        if (self.map.get(key)) |cached| {
            return cached;
        }

        var bmp: bridge.CeGlyphBitmap = undefined;
        const hr = bridge.ce_dw_rasterize_glyph(
            gfx,
            font_id,
            glyph_id,
            em_px,
            &bmp,
            self.scratch.ptr,
            @intCast(self.scratch.len),
        );
        if (hr < 0 or bmp.width == 0 or bmp.height == 0 or bmp.width > 256 or bmp.height > 256) {
            const empty: CachedGlyph = .{
                .left = 0,
                .top = 0,
                .width = 0,
                .height = 0,
                .u0 = 0,
                .v0 = 0,
                .u1 = 0,
                .v1 = 0,
            };
            try self.map.put(key, empty);
            return empty;
        }

        const pad: u32 = 1;
        if (self.cursor_x + bmp.width + pad > self.size) {
            self.cursor_x = 1;
            self.cursor_y += self.row_h + pad;
            self.row_h = 0;
        }
        if (self.cursor_y + bmp.height + pad > self.size) {
            // Bounded atlas reset on full capacity
            self.clear(true);
        }

        const x = self.cursor_x;
        const y = self.cursor_y;
        self.cursor_x += bmp.width + pad;
        if (bmp.height > self.row_h) self.row_h = bmp.height;

        bridge.ce_gfx_upload_atlas_rect(gfx, x, y, bmp.width, bmp.height, self.scratch.ptr, bmp.width);

        const inv: f32 = 1.0 / @as(f32, @floatFromInt(self.size));
        const entry: CachedGlyph = .{
            .left = bmp.left,
            .top = bmp.top,
            .width = bmp.width,
            .height = bmp.height,
            .u0 = @as(f32, @floatFromInt(x)) * inv,
            .v0 = @as(f32, @floatFromInt(y)) * inv,
            .u1 = @as(f32, @floatFromInt(x + bmp.width)) * inv,
            .v1 = @as(f32, @floatFromInt(y + bmp.height)) * inv,
        };
        try self.map.put(key, entry);
        return entry;
    }
};
