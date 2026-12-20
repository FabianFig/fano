const std = @import("std");
const win32 = @import("../platform/win32.zig");
const schema = @import("../config/schema.zig");
const Session = @import("../terminal/session.zig").Session;
const ActivityState = @import("../terminal/session.zig").ActivityState;
const layout = @import("layout.zig");

pub const Tab = struct {
    id: u64,
    root: *layout.SplitNode,
    active_pane_id: u64,
    maximized_pane_id: ?u64 = null,
    custom_name_buf: [128]u8 = undefined,
    custom_name_len: usize = 0,
    tab_rect: layout.RectI = .{},
    close_rect: layout.RectI = .{},

    pub fn customName(self: *const Tab) ?[]const u8 {
        if (self.custom_name_len == 0) return null;
        return self.custom_name_buf[0..self.custom_name_len];
    }

    pub fn setCustomName(self: *Tab, name: []const u8) void {
        schema.setSlice(&self.custom_name_buf, &self.custom_name_len, name);
    }

    pub fn paneCount(self: *const Tab) usize {
        return self.root.countLeaves();
    }
};

pub const CloseOutcome = enum {
    closed_pane,
    closed_tab,
    closed_last_tab,
    not_found,
};

pub const TabManager = struct {
    allocator: std.mem.Allocator,
    tabs: std.ArrayListUnmanaged(Tab) = .empty,
    sessions: std.ArrayListUnmanaged(*Session) = .empty,
    active_tab_id: u64 = 0,
    next_session_id: u64 = 1,
    next_tab_id: u64 = 1,
    next_pane_id: u64 = 1,
    next_split_id: u64 = 1,

    pub fn init(allocator: std.mem.Allocator) TabManager {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *TabManager) void {
        for (self.tabs.items) |*t| {
            t.root.deinit(self.allocator);
        }
        self.tabs.deinit(self.allocator);

        // Destroy every live session with strict teardown ordering
        for (self.sessions.items) |sess| {
            sess.stopAndDestroy();
        }
        self.sessions.deinit(self.allocator);
    }

    pub fn allocSessionId(self: *TabManager) u64 {
        const id = self.next_session_id;
        self.next_session_id += 1;
        return id;
    }

    pub fn registerInitialSession(self: *TabManager, sess: *Session) !u64 {
        if (sess.id >= self.next_session_id) {
            self.next_session_id = sess.id + 1;
        }
        try self.sessions.append(self.allocator, sess);
        errdefer _ = self.sessions.pop();

        const tab_id = self.next_tab_id;
        self.next_tab_id += 1;
        const pane_id = self.next_pane_id;
        self.next_pane_id += 1;
        const root = try layout.SplitNode.createLeaf(self.allocator, pane_id, sess.id);
        errdefer root.deinit(self.allocator);

        try self.tabs.append(self.allocator, .{
            .id = tab_id,
            .root = root,
            .active_pane_id = pane_id,
        });
        self.active_tab_id = tab_id;
        return tab_id;
    }

    pub fn addTabWithSession(self: *TabManager, cfg: *const schema.Config, sess: *Session) !u64 {
        if (self.tabs.items.len >= cfg.max_tabs or self.sessions.items.len >= cfg.max_sessions) {
            return error.SessionLimitReached;
        }
        try self.sessions.append(self.allocator, sess);
        errdefer _ = self.sessions.pop();

        const tab_id = self.next_tab_id;
        self.next_tab_id += 1;
        const pane_id = self.next_pane_id;
        self.next_pane_id += 1;
        const root = try layout.SplitNode.createLeaf(self.allocator, pane_id, sess.id);
        errdefer root.deinit(self.allocator);

        try self.tabs.append(self.allocator, .{
            .id = tab_id,
            .root = root,
            .active_pane_id = pane_id,
        });
        self.active_tab_id = tab_id;
        sess.has_unread = false;
        return tab_id;
    }

    pub fn splitFocusedPane(
        self: *TabManager,
        cfg: *const schema.Config,
        axis: layout.SplitAxis,
        new_sess: *Session,
    ) !u64 {
        if (self.sessions.items.len >= cfg.max_sessions) return error.SessionLimitReached;
        const tab = self.activeTab() orelse return error.NoActiveTab;
        if (tab.paneCount() >= cfg.max_panes_per_tab) return error.PaneLimitReached;

        try self.sessions.append(self.allocator, new_sess);
        errdefer _ = self.sessions.pop();

        const new_pane_id = self.next_pane_id;
        self.next_pane_id += 1;
        const new_split_id = self.next_split_id;
        self.next_split_id += 1;

        const ok = try layout.SplitNode.splitLeaf(
            &tab.root,
            self.allocator,
            tab.active_pane_id,
            new_pane_id,
            new_sess.id,
            new_split_id,
            axis,
            0.5,
        );
        if (!ok) return error.ActivePaneMissing;
        // Mutate focus/maximize state only after the tree mutation succeeds.
        tab.maximized_pane_id = null;
        tab.active_pane_id = new_pane_id;
        new_sess.has_unread = false;
        if (new_sess.activity_state == .unread_output) new_sess.activity_state = .running_idle;
        return new_pane_id;
    }

    pub fn findSessionById(self: *const TabManager, session_id: u64) ?*Session {
        for (self.sessions.items) |s| {
            if (s.id == session_id) return s;
        }
        return null;
    }

    pub fn findTabIndexById(self: *const TabManager, tab_id: u64) ?usize {
        for (self.tabs.items, 0..) |t, i| {
            if (t.id == tab_id) return i;
        }
        return null;
    }

    pub fn activeTabIndex(self: *const TabManager) ?usize {
        return self.findTabIndexById(self.active_tab_id);
    }

    pub fn activeTab(self: *TabManager) ?*Tab {
        const idx = self.activeTabIndex() orelse return null;
        return &self.tabs.items[idx];
    }

    pub fn activeTabConst(self: *const TabManager) ?*const Tab {
        const idx = self.findTabIndexById(self.active_tab_id) orelse return null;
        return &self.tabs.items[idx];
    }

    pub fn activeSession(self: *TabManager) ?*Session {
        const tab = self.activeTab() orelse return null;
        const leaf = tab.root.findLeafConst(tab.active_pane_id) orelse return null;
        return self.findSessionById(leaf.session_id);
    }

    pub fn activeSessionConst(self: *const TabManager) ?*const Session {
        const tab = self.activeTabConst() orelse return null;
        const leaf = tab.root.findLeafConst(tab.active_pane_id) orelse return null;
        return self.findSessionById(leaf.session_id);
    }

    pub fn isSessionVisible(self: *const TabManager, session_id: u64) bool {
        const tab = self.activeTabConst() orelse return false;
        if (tab.maximized_pane_id) |max_id| {
            const leaf = tab.root.findLeafConst(max_id) orelse return false;
            return leaf.session_id == session_id;
        }
        var mut_root = tab.root;
        return mut_root.findLeafBySession(session_id) != null;
    }

    pub fn findTabContainingSession(self: *const TabManager, session_id: u64) ?usize {
        for (self.tabs.items, 0..) |t, i| {
            if (t.root.findLeafBySession(session_id) != null) return i;
        }
        return null;
    }

    fn markPaneFocused(s: *Session) void {
        s.has_unread = false;
        if (s.activity_state == .unread_output) {
            s.activity_state = .running_idle;
        }
    }

    pub fn clearUnreadForTab(self: *TabManager, tab: *const Tab) void {
        var leaves = std.ArrayList(*layout.Leaf).empty;
        defer leaves.deinit(self.allocator);
        tab.root.collectLeaves(self.allocator, &leaves) catch return;
        for (leaves.items) |l| {
            if (self.findSessionById(l.session_id)) |s| markPaneFocused(s);
        }
    }

    pub fn selectTabIndex(self: *TabManager, idx: usize) bool {
        if (idx >= self.tabs.items.len) return false;
        const target = &self.tabs.items[idx];
        if (target.id == self.active_tab_id) return false;
        self.active_tab_id = target.id;
        self.clearUnreadForTab(target);
        return true;
    }

    pub fn stepTab(self: *TabManager, delta: isize) bool {
        const n = self.tabs.items.len;
        if (n <= 1) return false;
        const cur = self.activeTabIndex() orelse 0;
        const next_i: usize = @intCast(@mod(@as(isize, @intCast(cur)) + delta, @as(isize, @intCast(n))));
        return self.selectTabIndex(next_i);
    }

    pub fn moveTab(self: *TabManager, from_idx: usize, to_idx: usize) bool {
        if (from_idx >= self.tabs.items.len or to_idx >= self.tabs.items.len or from_idx == to_idx) {
            return false;
        }
        const item = self.tabs.items[from_idx];
        if (from_idx < to_idx) {
            var i = from_idx;
            while (i < to_idx) : (i += 1) {
                self.tabs.items[i] = self.tabs.items[i + 1];
            }
        } else {
            var i = from_idx;
            while (i > to_idx) : (i -= 1) {
                self.tabs.items[i] = self.tabs.items[i - 1];
            }
        }
        self.tabs.items[to_idx] = item;
        return true;
    }

    pub fn toggleMaximizeActivePane(self: *TabManager) bool {
        const tab = self.activeTab() orelse return false;
        if (tab.paneCount() <= 1 and tab.maximized_pane_id == null) return false;
        if (tab.maximized_pane_id != null) {
            tab.maximized_pane_id = null;
        } else {
            tab.maximized_pane_id = tab.active_pane_id;
        }
        return true;
    }

    pub fn focusDirectional(self: *TabManager, dir: layout.FocusDir) bool {
        const tab = self.activeTab() orelse return false;
        if (tab.maximized_pane_id != null) return false;
        const next_id = layout.findDirectionalNeighbor(tab.root, self.allocator, tab.active_pane_id, dir) orelse return false;
        tab.active_pane_id = next_id;
        if (tab.root.findLeafConst(next_id)) |l| {
            if (self.findSessionById(l.session_id)) |s| markPaneFocused(s);
        }
        return true;
    }

    pub fn cyclePane(self: *TabManager, delta: isize) bool {
        const tab = self.activeTab() orelse return false;
        if (tab.maximized_pane_id != null) return false;
        var leaves = std.ArrayList(*layout.Leaf).empty;
        defer leaves.deinit(self.allocator);
        tab.root.collectLeaves(self.allocator, &leaves) catch return false;
        if (leaves.items.len <= 1) return false;
        var cur: usize = 0;
        for (leaves.items, 0..) |l, i| {
            if (l.pane_id == tab.active_pane_id) {
                cur = i;
                break;
            }
        }
        const next_i: usize = @intCast(@mod(@as(isize, @intCast(cur)) + delta, @as(isize, @intCast(leaves.items.len))));
        tab.active_pane_id = leaves.items[next_i].pane_id;
        if (self.findSessionById(leaves.items[next_i].session_id)) |s| markPaneFocused(s);
        return true;
    }

    fn removeSessionById(self: *TabManager, session_id: u64) void {
        for (self.sessions.items, 0..) |s, i| {
            if (s.id == session_id) {
                _ = self.sessions.orderedRemove(i);
                s.stopAndDestroy();
                return;
            }
        }
    }

    pub fn closePane(self: *TabManager, pane_id: u64) CloseOutcome {
        const tab = self.activeTab() orelse return .not_found;
        switch (layout.SplitNode.closeLeaf(&tab.root, self.allocator, pane_id)) {
            .not_found => return .not_found,
            .is_last_leaf => return self.closeTab(tab.id),
            .removed => |r| {
                if (tab.active_pane_id == pane_id) {
                    tab.active_pane_id = r.next_focus_pane_id;
                }
                if (tab.maximized_pane_id != null and tab.maximized_pane_id.? == pane_id) {
                    tab.maximized_pane_id = null;
                }
                self.removeSessionById(r.closed_session_id);
                return .closed_pane;
            },
        }
    }

    fn removeSessionsInSubtree(self: *TabManager, node: *layout.SplitNode) void {
        switch (node.*) {
            .leaf => |l| self.removeSessionById(l.session_id),
            .split => |b| {
                self.removeSessionsInSubtree(b.first);
                self.removeSessionsInSubtree(b.second);
            },
        }
    }

    pub fn closeTab(self: *TabManager, tab_id: u64) CloseOutcome {
        const t_idx = self.findTabIndexById(tab_id) orelse return .not_found;
        const tab = self.tabs.items[t_idx];

        // Traverse the tree and tear down each session without allocating, so
        // closeTab cannot leak sessions under memory pressure.
        self.removeSessionsInSubtree(tab.root);
        tab.root.deinit(self.allocator);
        _ = self.tabs.orderedRemove(t_idx);

        if (self.tabs.items.len == 0) {
            self.active_tab_id = 0;
            return .closed_last_tab;
        }

        if (self.active_tab_id == tab_id) {
            const next_idx = @min(t_idx, self.tabs.items.len - 1);
            self.active_tab_id = self.tabs.items[next_idx].id;
            self.clearUnreadForTab(&self.tabs.items[next_idx]);
        }
        return .closed_tab;
    }

    pub fn tabHasActiveOrBusySession(self: *const TabManager, tab: *const Tab) bool {
        var leaves = std.ArrayList(*layout.Leaf).empty;
        defer leaves.deinit(self.allocator);
        tab.root.collectLeaves(self.allocator, &leaves) catch return false;
        for (leaves.items) |l| {
            if (self.findSessionById(l.session_id)) |s| {
                if (!s.child_exited and !s.init_failed) return true;
            }
        }
        return false;
    }

    pub fn tabActivityState(
        self: *const TabManager,
        tab: *const Tab,
        cfg: *const schema.Config,
        now_qpc: i64,
        qpc_hz: i64,
    ) ActivityState {
        var leaves = std.ArrayList(*layout.Leaf).empty;
        defer leaves.deinit(self.allocator);
        tab.root.collectLeaves(self.allocator, &leaves) catch return .running_idle;

        const cooldown_qpc = @divTrunc(qpc_hz * @as(i64, @intCast(cfg.activity_cooldown_ms)), 1000);
        var any_active = false;
        var any_unread = false;
        var any_running = false;
        var any_exited = false;
        var any_failed = false;

        for (leaves.items) |l| {
            const s = self.findSessionById(l.session_id) orelse continue;
            if (s.init_failed) {
                any_failed = true;
            } else if (s.child_exited) {
                any_exited = true;
            } else {
                any_running = true;
                const last_qpc = s.last_output_qpc.load(.acquire);
                if (last_qpc != 0 and (now_qpc - last_qpc) <= cooldown_qpc) {
                    any_active = true;
                }
                if (s.has_unread) {
                    any_unread = true;
                }
            }
        }
        if (any_failed) return .failed;
        if (any_active) return .output_active;
        if (any_unread) return .unread_output;
        if (any_running) return .running_idle;
        if (any_exited) return .exited;
        return .initializing;
    }

    pub fn tabDisplayTitle(self: *const TabManager, tab: *const Tab, out: []u8) []const u8 {
        if (tab.customName()) |cname| {
            const n = @min(cname.len, out.len);
            if (n > 0) @memcpy(out[0..n], cname[0..n]);
            return out[0..n];
        }
        if (tab.root.findLeafConst(tab.active_pane_id)) |l| {
            if (self.findSessionById(l.session_id)) |s| {
                return s.copyDisplayTitleUtf8(out);
            }
        }
        const fb = "terminal";
        const n = @min(fb.len, out.len);
        @memcpy(out[0..n], fb[0..n]);
        return out[0..n];
    }
};
