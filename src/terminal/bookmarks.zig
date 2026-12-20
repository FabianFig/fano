const std = @import("std");
const c = @import("ghostty");

pub const Capacity: usize = 32;
pub const LabelCapacity: usize = 64;

pub const Direction = enum { previous, next };

pub const Bookmark = struct {
    id: u64,
    session_id: u64,
    location: c.GhosttyTrackedGridRef,
    command_id: ?u64 = null,
    label: [LabelCapacity]u8 = @splat(0),
    label_len: u8 = 0,
};

/// Bounded in-memory bookmarks. Every entry owns one tracked terminal reference.
pub const History = struct {
    items: [Capacity]Bookmark = undefined,
    len: usize = 0,
    next_id: u64 = 1,
    cursor: ?usize = null,

    pub fn deinit(self: *History) void {
        for (self.items[0..self.len]) |*item| free(item);
        self.len = 0;
        self.cursor = null;
    }

    pub fn reset(self: *History) void {
        self.deinit();
    }

    pub fn add(
        self: *History,
        terminal: c.GhosttyTerminal,
        session_id: u64,
        point: c.GhosttyPoint,
        command_id: ?u64,
        label: []const u8,
    ) ?u64 {
        if (terminal == null or label.len > LabelCapacity or !std.unicode.utf8ValidateSlice(label)) return null;
        var new_ref: c.GhosttyTrackedGridRef = null;
        if (c.ghostty_terminal_grid_ref_track(terminal, point, &new_ref) != c.GHOSTTY_SUCCESS) return null;
        var new_point: c.GhosttyPointCoordinate = undefined;
        if (c.ghostty_tracked_grid_ref_point(new_ref, c.GHOSTTY_POINT_TAG_SCREEN, &new_point) != c.GHOSTTY_SUCCESS) {
            c.ghostty_tracked_grid_ref_free(new_ref);
            return null;
        }

        for (self.items[0..self.len], 0..) |*item, i| {
            var old_point: c.GhosttyPointCoordinate = undefined;
            if (item.session_id == session_id and
                c.ghostty_tracked_grid_ref_point(item.location, c.GHOSTTY_POINT_TAG_SCREEN, &old_point) == c.GHOSTTY_SUCCESS and
                old_point.x == new_point.x and old_point.y == new_point.y)
            {
                c.ghostty_tracked_grid_ref_free(new_ref);
                if (label.len > 0) setLabel(item, label);
                item.command_id = command_id orelse item.command_id;
                self.cursor = i;
                return item.id;
            }
        }

        const id = self.allocateId() orelse {
            c.ghostty_tracked_grid_ref_free(new_ref);
            return null;
        };
        if (self.len == Capacity) {
            free(&self.items[0]);
            std.mem.copyForwards(Bookmark, self.items[0 .. Capacity - 1], self.items[1..Capacity]);
            self.len -= 1;
            if (self.cursor) |idx| self.cursor = if (idx == 0) null else idx - 1;
        }

        const bookmark = Bookmark{ .id = id, .session_id = session_id, .location = new_ref, .command_id = command_id };
        var insert_at: usize = self.len;
        while (insert_at > 0 and isAfter(self.items[insert_at - 1].location, new_point)) : (insert_at -= 1) {}
        if (insert_at < self.len) std.mem.copyBackwards(Bookmark, self.items[insert_at + 1 .. self.len + 1], self.items[insert_at..self.len]);
        self.items[insert_at] = bookmark;
        setLabel(&self.items[insert_at], label);
        self.cursor = insert_at;
        self.len += 1;
        return id;
    }

    pub fn navigate(self: *History, direction: Direction, session_id: u64) ?c.GhosttyTrackedGridRef {
        if (self.len == 0) return null;
        var candidate: isize = if (self.cursor) |idx|
            @intCast(idx)
        else if (direction == .previous)
            @intCast(self.len)
        else
            -1;

        var attempts: usize = 0;
        while (attempts < Capacity) : (attempts += 1) {
            candidate += if (direction == .previous) -1 else 1;
            if (candidate < 0 or candidate >= self.len) return null;
            const idx: usize = @intCast(candidate);
            const item = &self.items[idx];
            if (item.session_id != session_id) continue;
            if (!c.ghostty_tracked_grid_ref_has_value(item.location)) {
                self.remove(idx);
                candidate = if (direction == .previous) @as(isize, @intCast(@min(idx, self.len))) else @as(isize, @intCast(idx)) - 1;
                continue;
            }
            self.cursor = idx;
            return item.location;
        }
        return null;
    }

    pub fn removeCurrent(self: *History) bool {
        const idx = self.cursor orelse return false;
        if (idx >= self.len) return false;
        self.remove(idx);
        return true;
    }

    pub fn setLabelById(self: *History, id: u64, label: []const u8) bool {
        if (label.len > LabelCapacity or !std.unicode.utf8ValidateSlice(label)) return false;
        for (self.items[0..self.len]) |*item| {
            if (item.id == id) {
                setLabel(item, label);
                return true;
            }
        }
        return false;
    }

    pub fn removeById(self: *History, id: u64) bool {
        for (self.items[0..self.len], 0..) |*item, i| {
            if (item.id == id) {
                self.remove(i);
                return true;
            }
        }
        return false;
    }

    fn remove(self: *History, idx: usize) void {
        free(&self.items[idx]);
        if (idx + 1 < self.len) std.mem.copyForwards(Bookmark, self.items[idx .. self.len - 1], self.items[idx + 1 .. self.len]);
        self.len -= 1;
        self.cursor = if (self.cursor) |cur| if (cur == idx) null else if (cur > idx) cur - 1 else cur else null;
    }

    fn setLabel(item: *Bookmark, label: []const u8) void {
        @memset(&item.label, 0);
        if (label.len > 0) @memcpy(item.label[0..label.len], label);
        item.label_len = @intCast(label.len);
    }

    fn allocateId(self: *History) ?u64 {
        if (self.next_id == 0) return null;
        const id = self.next_id;
        self.next_id +%= 1;
        return id;
    }

    fn isAfter(reference: c.GhosttyTrackedGridRef, point: c.GhosttyPointCoordinate) bool {
        var previous: c.GhosttyPointCoordinate = undefined;
        if (c.ghostty_tracked_grid_ref_point(reference, c.GHOSTTY_POINT_TAG_SCREEN, &previous) != c.GHOSTTY_SUCCESS) return false;
        return previous.y > point.y or (previous.y == point.y and previous.x > point.x);
    }

    fn free(item: *Bookmark) void {
        if (item.location != null) c.ghostty_tracked_grid_ref_free(item.location);
        item.* = undefined;
    }
};
