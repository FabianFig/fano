const std = @import("std");

pub const SplitAxis = enum {
    horizontal, // Top / bottom panes separated by a horizontal divider
    vertical, // Left / right panes separated by a vertical divider
};

pub const FocusDir = enum {
    left,
    right,
    up,
    down,
};

pub const RectI = struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,

    pub fn right(self: RectI) i32 {
        return self.x + self.w;
    }

    pub fn bottom(self: RectI) i32 {
        return self.y + self.h;
    }

    pub fn centerX(self: RectI) i32 {
        return self.x + @divFloor(self.w, 2);
    }

    pub fn centerY(self: RectI) i32 {
        return self.y + @divFloor(self.h, 2);
    }

    pub fn contains(self: RectI, px: i32, py: i32) bool {
        return self.w > 0 and self.h > 0 and
            px >= self.x and px < self.right() and
            py >= self.y and py < self.bottom();
    }

    pub fn containsExpanded(self: RectI, px: i32, py: i32, pad_x: i32, pad_y: i32) bool {
        return self.w > 0 and self.h > 0 and
            px >= self.x - pad_x and px < self.right() + pad_x and
            py >= self.y - pad_y and py < self.bottom() + pad_y;
    }
};

pub const Leaf = struct {
    pane_id: u64,
    session_id: u64,
    rect: RectI = .{},
    grid_x: i32 = 0,
    grid_y: i32 = 0,
    grid_cols: u16 = 80,
    grid_rows: u16 = 24,
};

pub const Branch = struct {
    split_id: u64,
    axis: SplitAxis,
    ratio: f32 = 0.5,
    first: *SplitNode,
    second: *SplitNode,
    bounds: RectI = .{},
    divider_rect: RectI = .{},
    avail_extent_px: i32 = 0,
    min_first_px: i32 = 0,
    min_second_px: i32 = 0,
};

pub const SplitNode = union(enum) {
    leaf: Leaf,
    split: Branch,

    pub fn createLeaf(allocator: std.mem.Allocator, pane_id: u64, session_id: u64) !*SplitNode {
        const node = try allocator.create(SplitNode);
        node.* = .{ .leaf = .{
            .pane_id = pane_id,
            .session_id = session_id,
        } };
        return node;
    }

    pub fn deinit(self: *SplitNode, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .leaf => {},
            .split => |b| {
                b.first.deinit(allocator);
                b.second.deinit(allocator);
            },
        }
        allocator.destroy(self);
    }

    pub fn countLeaves(self: *const SplitNode) usize {
        return switch (self.*) {
            .leaf => 1,
            .split => |b| b.first.countLeaves() + b.second.countLeaves(),
        };
    }

    pub fn firstLeaf(self: *SplitNode) *Leaf {
        return switch (self.*) {
            .leaf => |*l| l,
            .split => |b| b.first.firstLeaf(),
        };
    }

    pub fn findLeaf(self: *SplitNode, pane_id: u64) ?*Leaf {
        switch (self.*) {
            .leaf => |*l| return if (l.pane_id == pane_id) l else null,
            .split => |b| return b.first.findLeaf(pane_id) orelse b.second.findLeaf(pane_id),
        }
    }

    pub fn findLeafConst(self: *const SplitNode, pane_id: u64) ?*const Leaf {
        switch (self.*) {
            .leaf => |*l| return if (l.pane_id == pane_id) l else null,
            .split => |b| return b.first.findLeafConst(pane_id) orelse b.second.findLeafConst(pane_id),
        }
    }

    pub fn findLeafBySession(self: *SplitNode, session_id: u64) ?*Leaf {
        switch (self.*) {
            .leaf => |*l| return if (l.session_id == session_id) l else null,
            .split => |b| return b.first.findLeafBySession(session_id) orelse b.second.findLeafBySession(session_id),
        }
    }

    pub fn findLeafAtPoint(self: *SplitNode, px: i32, py: i32, maximized_pane_id: ?u64) ?*Leaf {
        if (maximized_pane_id) |max_id| {
            if (self.findLeaf(max_id)) |l| {
                if (l.rect.contains(px, py)) return l;
                return null;
            }
        }
        switch (self.*) {
            .leaf => |*l| return if (l.rect.contains(px, py)) l else null,
            .split => |b| return b.first.findLeafAtPoint(px, py, null) orelse b.second.findLeafAtPoint(px, py, null),
        }
    }

    pub fn findBranch(self: *SplitNode, split_id: u64) ?*Branch {
        switch (self.*) {
            .leaf => return null,
            .split => |*b| {
                if (b.split_id == split_id) return b;
                return b.first.findBranch(split_id) orelse b.second.findBranch(split_id);
            },
        }
    }

    pub fn findSplitterAtPoint(self: *SplitNode, px: i32, py: i32, slop_px: i32, maximized_pane_id: ?u64) ?*Branch {
        if (maximized_pane_id != null) return null;
        switch (self.*) {
            .leaf => return null,
            .split => |*b| {
                const pad_x: i32 = if (b.axis == .vertical) slop_px else 0;
                const pad_y: i32 = if (b.axis == .horizontal) slop_px else 0;
                if (b.divider_rect.containsExpanded(px, py, pad_x, pad_y)) return b;
                return b.first.findSplitterAtPoint(px, py, slop_px, null) orelse
                    b.second.findSplitterAtPoint(px, py, slop_px, null);
            },
        }
    }

    pub fn collectLeaves(self: *SplitNode, allocator: std.mem.Allocator, out: *std.ArrayList(*Leaf)) !void {
        switch (self.*) {
            .leaf => |*l| try out.append(allocator, l),
            .split => |b| {
                try b.first.collectLeaves(allocator, out);
                try b.second.collectLeaves(allocator, out);
            },
        }
    }

    pub const DividerInfo = struct {
        split_id: u64,
        axis: SplitAxis,
        rect: RectI,
    };

    pub fn collectDividerInfoConst(self: *const SplitNode, allocator: std.mem.Allocator, out: *std.ArrayList(DividerInfo)) !void {
        switch (self.*) {
            .leaf => {},
            .split => |b| {
                if (b.divider_rect.w > 0 and b.divider_rect.h > 0) {
                    try out.append(allocator, .{
                        .split_id = b.split_id,
                        .axis = b.axis,
                        .rect = b.divider_rect,
                    });
                }
                try b.first.collectDividerInfoConst(allocator, out);
                try b.second.collectDividerInfoConst(allocator, out);
            },
        }
    }

    pub fn splitLeaf(
        self_ptr: **SplitNode,
        allocator: std.mem.Allocator,
        target_pane_id: u64,
        new_pane_id: u64,
        new_session_id: u64,
        new_split_id: u64,
        axis: SplitAxis,
        ratio: f32,
    ) !bool {
        const node = self_ptr.*;
        switch (node.*) {
            .leaf => |l| {
                if (l.pane_id != target_pane_id) return false;
                const existing_leaf = try createLeaf(allocator, l.pane_id, l.session_id);
                errdefer allocator.destroy(existing_leaf);
                existing_leaf.leaf = l;
                const created_leaf = try createLeaf(allocator, new_pane_id, new_session_id);
                errdefer allocator.destroy(created_leaf);

                const branch_node = try allocator.create(SplitNode);
                branch_node.* = .{ .split = .{
                    .split_id = new_split_id,
                    .axis = axis,
                    .ratio = std.math.clamp(ratio, 0.1, 0.9),
                    .first = existing_leaf,
                    .second = created_leaf,
                } };
                allocator.destroy(node);
                self_ptr.* = branch_node;
                return true;
            },
            .split => |*b| {
                if (try splitLeaf(&b.first, allocator, target_pane_id, new_pane_id, new_session_id, new_split_id, axis, ratio)) {
                    return true;
                }
                return try splitLeaf(&b.second, allocator, target_pane_id, new_pane_id, new_session_id, new_split_id, axis, ratio);
            },
        }
    }

    pub const CloseResult = union(enum) {
        not_found,
        is_last_leaf: u64, // session_id
        removed: struct {
            closed_session_id: u64,
            next_focus_pane_id: u64,
        },
    };

    pub fn closeLeaf(self_ptr: **SplitNode, allocator: std.mem.Allocator, target_pane_id: u64) CloseResult {
        const node = self_ptr.*;
        switch (node.*) {
            .leaf => |l| {
                if (l.pane_id != target_pane_id) return .not_found;
                return .{ .is_last_leaf = l.session_id };
            },
            .split => |*b| {
                if (b.first.* == .leaf and b.first.leaf.pane_id == target_pane_id) {
                    const closed_sid = b.first.leaf.session_id;
                    const survivor = b.second;
                    allocator.destroy(b.first);
                    allocator.destroy(node);
                    self_ptr.* = survivor;
                    return .{ .removed = .{
                        .closed_session_id = closed_sid,
                        .next_focus_pane_id = survivor.firstLeaf().pane_id,
                    } };
                }
                if (b.second.* == .leaf and b.second.leaf.pane_id == target_pane_id) {
                    const closed_sid = b.second.leaf.session_id;
                    const survivor = b.first;
                    allocator.destroy(b.second);
                    allocator.destroy(node);
                    self_ptr.* = survivor;
                    return .{ .removed = .{
                        .closed_session_id = closed_sid,
                        .next_focus_pane_id = survivor.firstLeaf().pane_id,
                    } };
                }
                const res_first = closeLeaf(&b.first, allocator, target_pane_id);
                if (res_first != .not_found) return res_first;
                return closeLeaf(&b.second, allocator, target_pane_id);
            },
        }
    }

    fn applyLeafMetrics(l: *Leaf, rect: RectI, pad_x: i32, pad_y: i32, cell_w: i32, cell_h: i32) void {
        l.rect = rect;
        const cw = @max(1, cell_w);
        const ch = @max(1, cell_h);
        const px = if (rect.w > pad_x * 2 + cw * 2) pad_x else @max(0, @divFloor(rect.w - cw * 2, 2));
        const py = if (rect.h > pad_y * 2 + ch) pad_y else @max(0, @divFloor(rect.h - ch, 2));
        l.grid_x = rect.x + px;
        l.grid_y = rect.y + py;
        const avail_w = @max(1, rect.w - px * 2);
        const avail_h = @max(1, rect.h - py * 2);
        l.grid_cols = @intCast(std.math.clamp(@divFloor(avail_w, cw), 4, 500));
        l.grid_rows = @intCast(std.math.clamp(@divFloor(avail_h, ch), 2, 200));
    }

    fn zeroSubtreeGeometry(self: *SplitNode) void {
        switch (self.*) {
            .leaf => |*l| {
                l.rect = .{};
            },
            .split => |*b| {
                b.bounds = .{};
                b.divider_rect = .{};
                b.first.zeroSubtreeGeometry();
                b.second.zeroSubtreeGeometry();
            },
        }
    }

    pub fn computeLayout(
        self: *SplitNode,
        bounds: RectI,
        maximized_pane_id: ?u64,
        splitter_px: i32,
        pad_x: i32,
        pad_y: i32,
        cell_w: i32,
        cell_h: i32,
        min_cols: u16,
        min_rows: u16,
    ) void {
        if (maximized_pane_id) |max_id| {
            if (self.findLeaf(max_id)) |target| {
                self.zeroSubtreeGeometry();
                applyLeafMetrics(target, bounds, pad_x, pad_y, cell_w, cell_h);
                return;
            }
        }
        const cw = @max(1, cell_w);
        const ch = @max(1, cell_h);
        const min_w = @max(cw * @as(i32, @max(4, min_cols)) + pad_x * 2, cw * 4);
        const min_h = @max(ch * @as(i32, @max(2, min_rows)) + pad_y * 2, ch * 2);
        self.computeSubtree(bounds, @max(1, splitter_px), pad_x, pad_y, cw, ch, min_w, min_h);
    }

    fn computeSubtree(
        self: *SplitNode,
        bounds: RectI,
        splitter_px: i32,
        pad_x: i32,
        pad_y: i32,
        cell_w: i32,
        cell_h: i32,
        min_w: i32,
        min_h: i32,
    ) void {
        switch (self.*) {
            .leaf => |*l| {
                applyLeafMetrics(l, bounds, pad_x, pad_y, cell_w, cell_h);
            },
            .split => |*b| {
                b.bounds = bounds;
                const sp: i32 = @max(@as(i32, 1), splitter_px);
                const bw: i32 = if (bounds.w > 0) bounds.w else 0;
                const bh: i32 = if (bounds.h > 0) bounds.h else 0;
                if (b.axis == .vertical) {
                    // Keep the divider and both children strictly inside the
                    // parent bounds even when the window is smaller than the
                    // splitter/minimum pane dimensions.
                    const spare_w: i32 = if (bw > 2) bw - 2 else 0;
                    const div_w: i32 = @min(sp, spare_w);
                    const avail: i32 = bw - div_w;
                    b.avail_extent_px = avail;
                    b.min_first_px = min_w;
                    b.min_second_px = min_w;
                    var w1: i32 = 0;
                    var w2: i32 = 0;
                    if (avail >= 2) {
                        w1 = @intFromFloat(@round(@as(f32, @floatFromInt(avail)) * b.ratio));
                        if (avail >= min_w * 2) {
                            w1 = std.math.clamp(w1, min_w, avail - min_w);
                        } else {
                            w1 = std.math.clamp(w1, 1, avail - 1);
                        }
                        w2 = avail - w1;
                    } else {
                        w1 = avail;
                        w2 = 0;
                    }
                    b.divider_rect = .{
                        .x = bounds.x + w1,
                        .y = bounds.y,
                        .w = div_w,
                        .h = bh,
                    };
                    b.first.computeSubtree(
                        .{ .x = bounds.x, .y = bounds.y, .w = w1, .h = bh },
                        sp,
                        pad_x,
                        pad_y,
                        cell_w,
                        cell_h,
                        min_w,
                        min_h,
                    );
                    b.second.computeSubtree(
                        .{ .x = bounds.x + w1 + div_w, .y = bounds.y, .w = w2, .h = bh },
                        sp,
                        pad_x,
                        pad_y,
                        cell_w,
                        cell_h,
                        min_w,
                        min_h,
                    );
                } else {
                    const spare_h: i32 = if (bh > 2) bh - 2 else 0;
                    const div_h: i32 = @min(sp, spare_h);
                    const avail: i32 = bh - div_h;
                    b.avail_extent_px = avail;
                    b.min_first_px = min_h;
                    b.min_second_px = min_h;
                    var h1: i32 = 0;
                    var h2: i32 = 0;
                    if (avail >= 2) {
                        h1 = @intFromFloat(@round(@as(f32, @floatFromInt(avail)) * b.ratio));
                        if (avail >= min_h * 2) {
                            h1 = std.math.clamp(h1, min_h, avail - min_h);
                        } else {
                            h1 = std.math.clamp(h1, 1, avail - 1);
                        }
                        h2 = avail - h1;
                    } else {
                        h1 = avail;
                        h2 = 0;
                    }
                    b.divider_rect = .{
                        .x = bounds.x,
                        .y = bounds.y + h1,
                        .w = bw,
                        .h = div_h,
                    };
                    b.first.computeSubtree(
                        .{ .x = bounds.x, .y = bounds.y, .w = bw, .h = h1 },
                        sp,
                        pad_x,
                        pad_y,
                        cell_w,
                        cell_h,
                        min_w,
                        min_h,
                    );
                    b.second.computeSubtree(
                        .{ .x = bounds.x, .y = bounds.y + h1 + div_h, .w = bw, .h = h2 },
                        sp,
                        pad_x,
                        pad_y,
                        cell_w,
                        cell_h,
                        min_w,
                        min_h,
                    );
                }
            },
        }
    }
};

pub fn updateSplitRatioFromPoint(branch: *Branch, px: i32, py: i32) bool {
    if (branch.avail_extent_px < 4) return false;
    const raw_offset = if (branch.axis == .vertical)
        px - branch.bounds.x
    else
        py - branch.bounds.y;
    const avail = branch.avail_extent_px;
    const clamped = if (avail >= branch.min_first_px + branch.min_second_px)
        std.math.clamp(raw_offset, branch.min_first_px, avail - branch.min_second_px)
    else
        std.math.clamp(raw_offset, @divFloor(avail, 10), avail - @divFloor(avail, 10));
    const new_ratio = std.math.clamp(
        @as(f32, @floatFromInt(clamped)) / @as(f32, @floatFromInt(avail)),
        0.1,
        0.9,
    );
    if (@abs(new_ratio - branch.ratio) < 0.002) return false;
    branch.ratio = new_ratio;
    return true;
}

pub fn findDirectionalNeighbor(
    root: *SplitNode,
    allocator: std.mem.Allocator,
    cur_pane_id: u64,
    dir: FocusDir,
) ?u64 {
    const cur = root.findLeafConst(cur_pane_id) orelse return null;
    if (cur.rect.w <= 0 or cur.rect.h <= 0) return null;

    var leaves = std.ArrayList(*Leaf).empty;
    defer leaves.deinit(allocator);
    root.collectLeaves(allocator, &leaves) catch return null;

    var best_id: ?u64 = null;
    var best_has_overlap = false;
    var best_primary: i64 = std.math.maxInt(i64);
    var best_ortho: i64 = std.math.maxInt(i64);
    var best_x: i32 = std.math.maxInt(i32);
    var best_y: i32 = std.math.maxInt(i32);

    for (leaves.items) |cand| {
        if (cand.pane_id == cur_pane_id or cand.rect.w <= 0 or cand.rect.h <= 0) continue;
        const r = cand.rect;

        var valid = false;
        var primary_dist: i64 = 0;
        var overlap: i32 = 0;
        var ortho_dist: i64 = 0;

        switch (dir) {
            .left => {
                valid = r.centerX() < cur.rect.centerX() and r.right() <= cur.rect.x + 8;
                primary_dist = @max(0, cur.rect.x - r.right());
                overlap = @min(cur.rect.bottom(), r.bottom()) - @max(cur.rect.y, r.y);
                ortho_dist = @abs(cur.rect.centerY() - r.centerY());
            },
            .right => {
                valid = r.centerX() > cur.rect.centerX() and r.x >= cur.rect.right() - 8;
                primary_dist = @max(0, r.x - cur.rect.right());
                overlap = @min(cur.rect.bottom(), r.bottom()) - @max(cur.rect.y, r.y);
                ortho_dist = @abs(cur.rect.centerY() - r.centerY());
            },
            .up => {
                valid = r.centerY() < cur.rect.centerY() and r.bottom() <= cur.rect.y + 8;
                primary_dist = @max(0, cur.rect.y - r.bottom());
                overlap = @min(cur.rect.right(), r.right()) - @max(cur.rect.x, r.x);
                ortho_dist = @abs(cur.rect.centerX() - r.centerX());
            },
            .down => {
                valid = r.centerY() > cur.rect.centerY() and r.y >= cur.rect.bottom() - 8;
                primary_dist = @max(0, r.y - cur.rect.bottom());
                overlap = @min(cur.rect.right(), r.right()) - @max(cur.rect.x, r.x);
                ortho_dist = @abs(cur.rect.centerX() - r.centerX());
            },
        }
        if (!valid) continue;

        const has_overlap = overlap > 0;
        const ortho_tied = (has_overlap == best_has_overlap and primary_dist == best_primary and @abs(ortho_dist - best_ortho) <= 4);
        const better = if (has_overlap != best_has_overlap)
            has_overlap
        else if (primary_dist != best_primary)
            primary_dist < best_primary
        else if (ortho_tied)
            (if (dir == .left or dir == .right) r.y < best_y else r.x < best_x)
        else
            ortho_dist < best_ortho;

        if (better) {
            best_id = cand.pane_id;
            best_has_overlap = has_overlap;
            best_primary = primary_dist;
            best_ortho = ortho_dist;
            best_x = r.x;
            best_y = r.y;
        }
    }
    return best_id;
}
