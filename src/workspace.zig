const std = @import("std");
const toml = @import("tomlc17");
const layout = @import("session/layout.zig");
const sessions = @import("session/manager.zig");
const Session = @import("terminal/session.zig").Session;

pub const SchemaVersion: i64 = 1;
pub const MaxFileBytes = 128 * 1024;
pub const MaxWindows = 4;
pub const MaxTabs = 16;
pub const MaxPanes = 32;
pub const MaxNodes = MaxPanes * 2 - 1;
pub const MaxDepth = 8;
pub const MaxNameBytes = 64;
pub const MaxTabLabelBytes = 128;
pub const MaxProfileBytes = 64;
pub const MaxPathBytes = 512;

pub const Error = error{
    TooLarge,
    InvalidToml,
    MissingField,
    WrongType,
    UnsupportedVersion,
    InvalidWorkspace,
    UnsafeName,
    CommandsNotSupported,
    OutOfMemory,
};

pub const Window = struct {
    width: u16 = 1080,
    height: u16 = 660,
    maximized: bool = false,
};

pub const Tab = struct {
    window_index: u8 = 0,
    root_node: u8 = 0,
    focused_pane: u8 = 0,
    label: [MaxTabLabelBytes]u8 = @splat(0),
    label_len: u8 = 0,

    pub fn labelSlice(self: *const Tab) []const u8 {
        return self.label[0..self.label_len];
    }
};

pub const Pane = struct {
    tab_index: u8 = 0,
    profile: [MaxProfileBytes]u8 = @splat(0),
    profile_len: u8 = 0,
    cwd: [MaxPathBytes]u8 = @splat(0),
    cwd_len: u16 = 0,

    pub fn profileSlice(self: *const Pane) []const u8 {
        return self.profile[0..self.profile_len];
    }

    pub fn cwdSlice(self: *const Pane) []const u8 {
        return self.cwd[0..self.cwd_len];
    }
};

pub const NodeKind = enum { leaf, split };
pub const Node = struct {
    kind: NodeKind = .leaf,
    tab_index: u8 = 0,
    pane_index: u8 = 0,
    axis: enum { horizontal, vertical } = .vertical,
    ratio: f32 = 0.5,
    first: u8 = 0,
    second: u8 = 0,
};

pub const Workspace = struct {
    version: i64 = SchemaVersion,
    name: [MaxNameBytes]u8 = @splat(0),
    name_len: u8 = 0,
    windows: [MaxWindows]Window = @splat(.{}),
    window_count: u8 = 0,
    tabs: [MaxTabs]Tab = @splat(.{}),
    tab_count: u8 = 0,
    panes: [MaxPanes]Pane = @splat(.{}),
    pane_count: u8 = 0,
    nodes: [MaxNodes]Node = @splat(.{}),
    node_count: u8 = 0,
    selected_window: u8 = 0,
    selected_tab: u8 = 0,

    pub fn nameSlice(self: *const Workspace) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn firstPaneForTab(self: *const Workspace, tab_index: usize) Error!u8 {
        if (tab_index >= self.tab_count) return error.InvalidWorkspace;
        var node_index = self.tabs[tab_index].root_node;
        var depth: usize = 0;
        while (depth < MaxDepth) : (depth += 1) {
            if (node_index >= self.node_count) return error.InvalidWorkspace;
            const node = self.nodes[node_index];
            switch (node.kind) {
                .leaf => return node.pane_index,
                .split => node_index = node.first,
            }
        }
        return error.InvalidWorkspace;
    }

    /// Build a compact one-window workspace for a child Fano process. All
    /// runtime/session identifiers remain absent from the serialized model.
    pub fn projectWindow(self: *const Workspace, source_window: u8) Error!Workspace {
        try self.validate();
        if (source_window >= self.window_count) return error.InvalidWorkspace;
        var result: Workspace = .{ .version = self.version, .window_count = 1, .selected_window = 0 };
        result.name = self.name;
        result.name_len = self.name_len;
        result.windows[0] = self.windows[source_window];
        for (self.tabs[0..self.tab_count], 0..) |saved_tab, old_tab_index| {
            if (saved_tab.window_index != source_window) continue;
            if (result.tab_count == MaxTabs) return error.InvalidWorkspace;
            var projector = Projector{ .source = self, .target = &result, .old_tab = @intCast(old_tab_index) };
            const root = try projector.copyNode(saved_tab.root_node, 1);
            const new_tab_index = result.tab_count;
            result.tabs[new_tab_index] = saved_tab;
            result.tabs[new_tab_index].window_index = 0;
            result.tabs[new_tab_index].root_node = root;
            result.tabs[new_tab_index].focused_pane = projector.focused_pane orelse return error.InvalidWorkspace;
            result.tab_count += 1;
            if (self.selected_window == source_window and self.selected_tab == old_tab_index) result.selected_tab = new_tab_index;
        }
        if (result.tab_count == 0) return error.InvalidWorkspace;
        try result.validate();
        return result;
    }

    /// Replace one saved native window with the current single-window capture,
    /// keeping all other window trees and their declarative metadata intact.
    pub fn replaceWindow(self: *const Workspace, window_index: u8, replacement: *const Workspace) Error!Workspace {
        try self.validate();
        try replacement.validate();
        if (window_index >= self.window_count or replacement.window_count != 1) return error.InvalidWorkspace;
        var result: Workspace = .{ .version = self.version, .window_count = 0, .selected_window = self.selected_window };
        result.name = self.name;
        result.name_len = self.name_len;
        for (0..self.window_count) |wi| {
            const is_replacement = wi == window_index;
            const source = if (is_replacement) replacement else self;
            const source_window: u8 = if (is_replacement) 0 else @intCast(wi);
            const selected_tab = try appendWindow(&result, source, source_window);
            if (wi == self.selected_window) {
                result.selected_window = @intCast(wi);
                if (is_replacement) {
                    result.selected_tab = selected_tab orelse return error.InvalidWorkspace;
                } else {
                    result.selected_tab = selected_tab orelse return error.InvalidWorkspace;
                }
            }
        }
        try result.validate();
        return result;
    }

    pub fn setName(self: *Workspace, value: []const u8) Error!void {
        if (!validText(value, MaxNameBytes) or !validWorkspaceName(value)) return error.UnsafeName;
        @memcpy(self.name[0..value.len], value);
        self.name_len = @intCast(value.len);
    }

    pub fn validate(self: *const Workspace) Error!void {
        if (self.version != SchemaVersion) return error.UnsupportedVersion;
        if (!validText(self.nameSlice(), MaxNameBytes) or !validWorkspaceName(self.nameSlice())) return error.UnsafeName;
        if (self.window_count == 0 or self.window_count > MaxWindows or
            self.tab_count == 0 or self.tab_count > MaxTabs or
            self.pane_count == 0 or self.pane_count > MaxPanes or
            self.node_count == 0 or self.node_count > MaxNodes) return error.InvalidWorkspace;
        if (self.selected_window >= self.window_count or self.selected_tab >= self.tab_count) return error.InvalidWorkspace;
        if (self.tabs[self.selected_tab].window_index != self.selected_window) return error.InvalidWorkspace;

        for (self.windows[0..self.window_count]) |w| {
            if (w.width < 320 or w.width > 4096 or w.height < 200 or w.height > 4096) return error.InvalidWorkspace;
        }
        var visited_nodes: [MaxNodes]bool = @splat(false);
        var visited_panes: [MaxPanes]bool = @splat(false);
        var tab_seen: [MaxTabs]bool = @splat(false);
        for (self.tabs[0..self.tab_count], 0..) |tab, tab_i| {
            if (tab.window_index >= self.window_count or tab.root_node >= self.node_count or tab.focused_pane >= self.pane_count) return error.InvalidWorkspace;
            if (!validText(tab.labelSlice(), MaxTabLabelBytes)) return error.InvalidWorkspace;
            if (tab_seen[tab_i]) return error.InvalidWorkspace;
            tab_seen[tab_i] = true;
            try self.visitNode(tab.root_node, @intCast(tab_i), 1, &visited_nodes, &visited_panes);
            var focus_found = false;
            for (self.panes[0..self.pane_count], 0..) |p, pane_i| {
                if (p.tab_index != tab_i) continue;
                if (pane_i == tab.focused_pane) focus_found = true;
            }
            if (!focus_found) return error.InvalidWorkspace;
        }
        for (self.nodes[0..self.node_count], 0..) |node, index| {
            _ = node;
            if (!visited_nodes[index]) return error.InvalidWorkspace;
        }
        for (self.panes[0..self.pane_count], 0..) |pane, index| {
            if (!visited_panes[index] or pane.tab_index >= self.tab_count or
                pane.profile_len == 0 or pane.profile_len > MaxProfileBytes or
                !validText(pane.profileSlice(), MaxProfileBytes) or
                pane.cwd_len > MaxPathBytes or !validText(pane.cwdSlice(), MaxPathBytes) or
                (pane.cwd_len > 0 and !validWorkspacePath(pane.cwdSlice()))) return error.InvalidWorkspace;
        }
    }

    fn visitNode(
        self: *const Workspace,
        index: u8,
        tab_index: u8,
        depth: usize,
        visited_nodes: *[MaxNodes]bool,
        visited_panes: *[MaxPanes]bool,
    ) Error!void {
        if (depth > MaxDepth or index >= self.node_count or visited_nodes[index]) return error.InvalidWorkspace;
        visited_nodes[index] = true;
        const node = self.nodes[index];
        if (node.tab_index != tab_index) return error.InvalidWorkspace;
        switch (node.kind) {
            .leaf => {
                if (node.pane_index >= self.pane_count or visited_panes[node.pane_index] or self.panes[node.pane_index].tab_index != tab_index) return error.InvalidWorkspace;
                visited_panes[node.pane_index] = true;
            },
            .split => {
                if (!std.math.isFinite(node.ratio) or node.ratio < 0.1 or node.ratio > 0.9 or node.first == index or node.second == index or node.first == node.second) return error.InvalidWorkspace;
                try self.visitNode(node.first, tab_index, depth + 1, visited_nodes, visited_panes);
                try self.visitNode(node.second, tab_index, depth + 1, visited_nodes, visited_panes);
            },
        }
    }
};

fn appendWindow(target: *Workspace, source: *const Workspace, source_window: u8) Error!?u8 {
    if (source_window >= source.window_count or target.window_count >= MaxWindows) return error.InvalidWorkspace;
    const target_window = target.window_count;
    target.windows[target_window] = source.windows[source_window];
    target.window_count += 1;
    var source_selected_tab: ?u8 = null;
    for (source.tabs[0..source.tab_count], 0..) |saved_tab, old_tab_index| {
        if (saved_tab.window_index != source_window) continue;
        if (target.tab_count >= MaxTabs) return error.InvalidWorkspace;
        var projector = Projector{ .source = source, .target = target, .old_tab = @intCast(old_tab_index) };
        const root = try projector.copyNode(saved_tab.root_node, 1);
        const new_tab_index = target.tab_count;
        target.tabs[new_tab_index] = saved_tab;
        target.tabs[new_tab_index].window_index = target_window;
        target.tabs[new_tab_index].root_node = root;
        target.tabs[new_tab_index].focused_pane = projector.focused_pane orelse return error.InvalidWorkspace;
        target.tab_count += 1;
        if (source.selected_window == source_window and source.selected_tab == old_tab_index) source_selected_tab = new_tab_index;
    }
    return source_selected_tab;
}

const Projector = struct {
    source: *const Workspace,
    target: *Workspace,
    old_tab: u8,
    focused_pane: ?u8 = null,

    fn copyNode(self: *Projector, old_index: u8, depth: usize) Error!u8 {
        if (depth > MaxDepth or old_index >= self.source.node_count or self.target.node_count >= MaxNodes) return error.InvalidWorkspace;
        const old = self.source.nodes[old_index];
        const index = self.target.node_count;
        self.target.node_count += 1;
        switch (old.kind) {
            .leaf => {
                if (old.pane_index >= self.source.pane_count or self.target.pane_count >= MaxPanes) return error.InvalidWorkspace;
                const new_pane: u8 = self.target.pane_count;
                self.target.panes[new_pane] = self.source.panes[old.pane_index];
                self.target.panes[new_pane].tab_index = self.target.tab_count;
                self.target.pane_count += 1;
                self.target.nodes[index] = .{ .kind = .leaf, .tab_index = self.target.tab_count, .pane_index = new_pane };
                if (old.pane_index == self.source.tabs[self.old_tab].focused_pane) self.focused_pane = new_pane;
            },
            .split => {
                const first = try self.copyNode(old.first, depth + 1);
                const second = try self.copyNode(old.second, depth + 1);
                self.target.nodes[index] = .{
                    .kind = .split,
                    .tab_index = self.target.tab_count,
                    .axis = old.axis,
                    .ratio = old.ratio,
                    .first = first,
                    .second = second,
                };
            },
        }
        return index;
    }
};

/// Capture only layout and known launch metadata. No terminal state, history,
/// environment, handles, or runtime IDs are copied.
pub fn capture(
    allocator: std.mem.Allocator,
    manager: *const sessions.TabManager,
    name: []const u8,
    width: u16,
    height: u16,
    maximized: bool,
) Error!Workspace {
    _ = allocator;
    if (manager.tabs.items.len == 0 or manager.tabs.items.len > MaxTabs) return error.InvalidWorkspace;
    var ws: Workspace = .{ .window_count = 1, .tab_count = @intCast(manager.tabs.items.len) };
    try ws.setName(name);
    ws.windows[0] = .{ .width = width, .height = height, .maximized = maximized };
    for (manager.tabs.items, 0..) |runtime_tab, tab_i| {
        const tab_index: u8 = @intCast(tab_i);
        var label_len: u8 = 0;
        var label: [MaxTabLabelBytes]u8 = @splat(0);
        if (runtime_tab.customName()) |custom| {
            if (!validText(custom, MaxTabLabelBytes)) return error.InvalidWorkspace;
            @memcpy(label[0..custom.len], custom);
            label_len = @intCast(custom.len);
        }
        var focused_pane: ?u8 = null;
        const root_index = try captureNode(&ws, manager, runtime_tab.root, tab_index, runtime_tab.active_pane_id, &focused_pane, 1);
        ws.tabs[tab_i] = .{
            .window_index = 0,
            .root_node = root_index,
            .focused_pane = focused_pane orelse return error.InvalidWorkspace,
            .label = label,
            .label_len = label_len,
        };
        if (runtime_tab.id == manager.active_tab_id) ws.selected_tab = tab_index;
    }
    ws.selected_window = 0;
    try ws.validate();
    return ws;
}

fn rejectExecutableFields(table: toml.toml_datum_t) Error!void {
    if (key(table, "startup_commands").type != toml.TOML_UNKNOWN or
        key(table, "commands").type != toml.TOML_UNKNOWN or
        key(table, "environment").type != toml.TOML_UNKNOWN or
        key(table, "env").type != toml.TOML_UNKNOWN) return error.CommandsNotSupported;
}

fn captureNode(
    ws: *Workspace,
    manager: *const sessions.TabManager,
    source: *const layout.SplitNode,
    tab_index: u8,
    active_pane_id: u64,
    focused_pane: *?u8,
    depth: usize,
) Error!u8 {
    if (depth > MaxDepth or ws.node_count >= MaxNodes) return error.InvalidWorkspace;
    const node_index = ws.node_count;
    ws.node_count += 1;
    switch (source.*) {
        .leaf => |leaf| {
            if (ws.pane_count >= MaxPanes) return error.InvalidWorkspace;
            const sess = manager.findSessionById(leaf.session_id) orelse return error.InvalidWorkspace;
            const profile = sess.profileName();
            if (!validText(profile, MaxProfileBytes) or profile.len == 0) return error.InvalidWorkspace;
            const pane_index = ws.pane_count;
            ws.pane_count += 1;
            var pane: Pane = .{ .tab_index = tab_index, .profile_len = @intCast(profile.len) };
            @memcpy(pane.profile[0..profile.len], profile);
            var cwd_buf: [MaxPathBytes]u8 = undefined;
            if (sess.getBestCwd(&cwd_buf)) |best| {
                if (best.kind != .unknown and validText(best.path, MaxPathBytes)) {
                    @memcpy(pane.cwd[0..best.path.len], best.path);
                    pane.cwd_len = @intCast(best.path.len);
                }
            }
            ws.panes[pane_index] = pane;
            ws.nodes[node_index] = .{ .kind = .leaf, .tab_index = tab_index, .pane_index = pane_index };
            if (leaf.pane_id == active_pane_id) focused_pane.* = pane_index;
        },
        .split => |branch| {
            if (!std.math.isFinite(branch.ratio)) return error.InvalidWorkspace;
            const first = try captureNode(ws, manager, branch.first, tab_index, active_pane_id, focused_pane, depth + 1);
            const second = try captureNode(ws, manager, branch.second, tab_index, active_pane_id, focused_pane, depth + 1);
            ws.nodes[node_index] = .{
                .kind = .split,
                .tab_index = tab_index,
                .axis = if (branch.axis == .horizontal) .horizontal else .vertical,
                .ratio = std.math.clamp(branch.ratio, 0.1, 0.9),
                .first = first,
                .second = second,
            };
        },
    }
    return node_index;
}

fn validText(s: []const u8, max_len: usize) bool {
    return s.len <= max_len and std.unicode.utf8ValidateSlice(s) and std.mem.indexOfScalar(u8, s, 0) == null;
}

pub fn validWorkspaceName(name: []const u8) bool {
    if (name.len == 0 or name.len > MaxNameBytes or !std.unicode.utf8ValidateSlice(name)) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or name[name.len - 1] == '.' or name[name.len - 1] == ' ') return false;
    for (name) |ch| {
        if (ch < 0x20 or ch == '/' or ch == '\\' or ch == ':' or ch == '*' or ch == '?' or ch == '"' or ch == '<' or ch == '>' or ch == '|') return false;
    }
    const base = if (std.mem.indexOfScalar(u8, name, '.')) |dot| name[0..dot] else name;
    const reserved = [_][]const u8{ "CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9", "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9" };
    for (reserved) |r| if (std.ascii.eqlIgnoreCase(base, r)) return false;
    const superscript_reserved = [_][]const u8{ "COM¹", "COM²", "COM³", "LPT¹", "LPT²", "LPT³" };
    for (superscript_reserved) |r| if (std.ascii.eqlIgnoreCase(base, r)) return false;
    return true;
}

pub fn isAbsoluteWorkspacePath(path: []const u8) bool {
    if (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and (path[2] == '\\' or path[2] == '/')) return true;
    return path.len > 0 and (path[0] == '/' or std.mem.startsWith(u8, path, "\\\\"));
}

pub fn isRelativeWorkspacePath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/' or path[0] == '\\') return false;
    if (path.len >= 2 and path[1] == ':') return false;
    return true;
}

pub fn validWorkspacePath(path: []const u8) bool {
    return isAbsoluteWorkspacePath(path) or isRelativeWorkspacePath(path);
}

fn key(table: toml.toml_datum_t, comptime name: [:0]const u8) toml.toml_datum_t {
    return toml.toml_get(table, name);
}

fn getInt(table: toml.toml_datum_t, comptime name: [:0]const u8) Error!i64 {
    const d = key(table, name);
    if (d.type == toml.TOML_UNKNOWN) return error.MissingField;
    if (d.type != toml.TOML_INT64) return error.WrongType;
    return d.u.int64;
}

fn getFloat(table: toml.toml_datum_t, comptime name: [:0]const u8) Error!f64 {
    const d = key(table, name);
    if (d.type == toml.TOML_UNKNOWN) return error.MissingField;
    return switch (d.type) {
        toml.TOML_FP64 => d.u.fp64,
        toml.TOML_INT64 => @floatFromInt(d.u.int64),
        else => error.WrongType,
    };
}

fn getBool(table: toml.toml_datum_t, comptime name: [:0]const u8) Error!bool {
    const d = key(table, name);
    if (d.type == toml.TOML_UNKNOWN) return error.MissingField;
    if (d.type != toml.TOML_BOOLEAN) return error.WrongType;
    return d.u.boolean;
}

fn getString(table: toml.toml_datum_t, comptime name: [:0]const u8, out: []u8) Error!usize {
    const d = key(table, name);
    if (d.type == toml.TOML_UNKNOWN) return error.MissingField;
    if (d.type != toml.TOML_STRING) return error.WrongType;
    const len: usize = @intCast(@max(0, d.u.str.len));
    if (len > out.len or d.u.str.ptr == null) return error.InvalidWorkspace;
    @memcpy(out[0..len], d.u.str.ptr[0..len]);
    if (!validText(out[0..len], out.len)) return error.InvalidWorkspace;
    return len;
}

fn toU8(value: i64) Error!u8 {
    if (value < 0 or value > std.math.maxInt(u8)) return error.InvalidWorkspace;
    return @intCast(value);
}

fn array(root: toml.toml_datum_t, comptime name: [:0]const u8) Error!toml.toml_datum_t {
    const result = key(root, name);
    if (result.type != toml.TOML_ARRAY) return error.MissingField;
    return result;
}

fn itemAt(arr: toml.toml_datum_t, i: usize) Error!toml.toml_datum_t {
    if (i >= @as(usize, @intCast(@max(0, arr.u.arr.size)))) return error.InvalidWorkspace;
    const item = arr.u.arr.elem[i];
    if (item.type != toml.TOML_TABLE) return error.WrongType;
    return item;
}

pub fn readWorkspaceFileAlloc(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    // Io.Limit is exclusive: reaching the limit reports StreamTooLong. Allow
    // one sentinel byte beyond the schema cap so an exactly-MaxFileBytes file
    // is accepted while larger inputs are still rejected before parsing.
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(MaxFileBytes + 2)) catch |err| switch (err) {
        error.StreamTooLong => return error.TooLarge,
        else => return err,
    };
    errdefer allocator.free(bytes);
    if (bytes.len > MaxFileBytes) return error.TooLarge;
    return bytes;
}

pub fn parse(allocator: std.mem.Allocator, source: []const u8) Error!Workspace {
    if (source.len > MaxFileBytes) return error.TooLarge;
    if (!std.unicode.utf8ValidateSlice(source)) return error.InvalidToml;
    const parsed = toml.toml_parse(source.ptr, @intCast(source.len));
    defer toml.toml_free(parsed);
    if (!parsed.ok or parsed.toptab.type != toml.TOML_TABLE) return error.InvalidToml;
    _ = allocator;

    var ws: Workspace = .{};
    const meta = key(parsed.toptab, "workspace");
    if (meta.type != toml.TOML_TABLE) return error.MissingField;
    try rejectExecutableFields(parsed.toptab);
    try rejectExecutableFields(meta);
    ws.version = try getInt(meta, "version");
    if (ws.version != SchemaVersion) return error.UnsupportedVersion;
    const name_len = try getString(meta, "name", &ws.name);
    ws.name_len = @intCast(name_len);
    ws.window_count = try parseWindows(&ws, try array(parsed.toptab, "windows"));
    ws.tab_count = try parseTabs(&ws, try array(parsed.toptab, "tabs"));
    ws.pane_count = try parsePanes(&ws, try array(parsed.toptab, "panes"));
    ws.node_count = try parseNodes(&ws, try array(parsed.toptab, "nodes"));
    const selection = key(parsed.toptab, "selection");
    if (selection.type != toml.TOML_TABLE) return error.MissingField;
    try rejectExecutableFields(selection);
    ws.selected_window = try toU8(try getInt(selection, "window"));
    ws.selected_tab = try toU8(try getInt(selection, "tab"));

    try ws.validate();
    return ws;
}

fn parseWindows(ws: *Workspace, arr: toml.toml_datum_t) Error!u8 {
    if (arr.u.arr.size <= 0 or arr.u.arr.size > MaxWindows) return error.InvalidWorkspace;
    for (0..@intCast(arr.u.arr.size)) |i| {
        const t = try itemAt(arr, i);
        try rejectExecutableFields(t);
        const w = try getInt(t, "width");
        const h = try getInt(t, "height");
        if (w < 320 or w > 4096 or h < 200 or h > 4096) return error.InvalidWorkspace;
        ws.windows[i] = .{ .width = @intCast(w), .height = @intCast(h), .maximized = try getBool(t, "maximized") };
    }
    return @intCast(arr.u.arr.size);
}

fn parseTabs(ws: *Workspace, arr: toml.toml_datum_t) Error!u8 {
    if (arr.u.arr.size <= 0 or arr.u.arr.size > MaxTabs) return error.InvalidWorkspace;
    for (0..@intCast(arr.u.arr.size)) |i| {
        const t = try itemAt(arr, i);
        try rejectExecutableFields(t);
        var tab = Tab{
            .window_index = try toU8(try getInt(t, "window")),
            .root_node = try toU8(try getInt(t, "root")),
            .focused_pane = try toU8(try getInt(t, "focused_pane")),
        };
        const d = key(t, "label");
        if (d.type != toml.TOML_UNKNOWN) tab.label_len = @intCast(try getString(t, "label", &tab.label));
        ws.tabs[i] = tab;
    }
    return @intCast(arr.u.arr.size);
}

fn parsePanes(ws: *Workspace, arr: toml.toml_datum_t) Error!u8 {
    if (arr.u.arr.size <= 0 or arr.u.arr.size > MaxPanes) return error.InvalidWorkspace;
    for (0..@intCast(arr.u.arr.size)) |i| {
        const t = try itemAt(arr, i);
        try rejectExecutableFields(t);
        var pane = Pane{ .tab_index = try toU8(try getInt(t, "tab")) };
        pane.profile_len = @intCast(try getString(t, "profile", &pane.profile));
        const cwd = key(t, "cwd");
        if (cwd.type != toml.TOML_UNKNOWN) pane.cwd_len = @intCast(try getString(t, "cwd", &pane.cwd));
        ws.panes[i] = pane;
    }
    return @intCast(arr.u.arr.size);
}

fn parseNodes(ws: *Workspace, arr: toml.toml_datum_t) Error!u8 {
    if (arr.u.arr.size <= 0 or arr.u.arr.size > MaxNodes) return error.InvalidWorkspace;
    for (0..@intCast(arr.u.arr.size)) |i| {
        const t = try itemAt(arr, i);
        try rejectExecutableFields(t);
        const kind_len_buf: [16]u8 = undefined;
        var kind_buf = kind_len_buf;
        const kind_len = try getString(t, "kind", &kind_buf);
        const tab = try toU8(try getInt(t, "tab"));
        if (std.mem.eql(u8, kind_buf[0..kind_len], "leaf")) {
            ws.nodes[i] = .{ .kind = .leaf, .tab_index = tab, .pane_index = try toU8(try getInt(t, "pane")) };
        } else if (std.mem.eql(u8, kind_buf[0..kind_len], "split")) {
            const axis_len_buf: [16]u8 = undefined;
            var axis_buf = axis_len_buf;
            const axis_len = try getString(t, "axis", &axis_buf);
            const axis: @FieldType(Node, "axis") = if (std.mem.eql(u8, axis_buf[0..axis_len], "horizontal")) .horizontal else if (std.mem.eql(u8, axis_buf[0..axis_len], "vertical")) .vertical else return error.InvalidWorkspace;
            const ratio = try getFloat(t, "ratio");
            if (!std.math.isFinite(ratio) or ratio < 0.1 or ratio > 0.9) return error.InvalidWorkspace;
            ws.nodes[i] = .{ .kind = .split, .tab_index = tab, .axis = axis, .ratio = @floatCast(ratio), .first = try toU8(try getInt(t, "first")), .second = try toU8(try getInt(t, "second")) };
        } else return error.InvalidWorkspace;
    }
    return @intCast(arr.u.arr.size);
}

pub fn serialize(allocator: std.mem.Allocator, ws: *const Workspace) Error![]u8 {
    try ws.validate();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "[workspace]\nversion = 1\nname = ");
    try appendQuoted(allocator, &out, ws.nameSlice());
    try out.appendSlice(allocator, "\n\n");
    for (ws.windows[0..ws.window_count]) |w| {
        try out.appendSlice(allocator, "[[windows]]\nwidth = ");
        try appendInt(allocator, &out, w.width);
        try out.appendSlice(allocator, "\nheight = ");
        try appendInt(allocator, &out, w.height);
        try out.appendSlice(allocator, "\nmaximized = ");
        try out.appendSlice(allocator, if (w.maximized) "true\n\n" else "false\n\n");
    }
    for (ws.tabs[0..ws.tab_count]) |t| {
        try out.appendSlice(allocator, "[[tabs]]\nwindow = ");
        try appendInt(allocator, &out, t.window_index);
        try out.appendSlice(allocator, "\nroot = ");
        try appendInt(allocator, &out, t.root_node);
        try out.appendSlice(allocator, "\nfocused_pane = ");
        try appendInt(allocator, &out, t.focused_pane);
        try out.appendSlice(allocator, "\nlabel = ");
        try appendQuoted(allocator, &out, t.labelSlice());
        try out.appendSlice(allocator, "\n\n");
    }
    for (ws.panes[0..ws.pane_count]) |p| {
        try out.appendSlice(allocator, "[[panes]]\ntab = ");
        try appendInt(allocator, &out, p.tab_index);
        try out.appendSlice(allocator, "\nprofile = ");
        try appendQuoted(allocator, &out, p.profileSlice());
        try out.appendSlice(allocator, "\ncwd = ");
        try appendQuoted(allocator, &out, p.cwdSlice());
        try out.appendSlice(allocator, "\n\n");
    }
    for (ws.nodes[0..ws.node_count]) |n| {
        try out.appendSlice(allocator, "[[nodes]]\ntab = ");
        try appendInt(allocator, &out, n.tab_index);
        switch (n.kind) {
            .leaf => {
                try out.appendSlice(allocator, "\nkind = \"leaf\"\npane = ");
                try appendInt(allocator, &out, n.pane_index);
            },
            .split => {
                try out.appendSlice(allocator, "\nkind = \"split\"\naxis = ");
                try appendQuoted(allocator, &out, if (n.axis == .horizontal) "horizontal" else "vertical");
                try out.appendSlice(allocator, "\nratio = ");
                var ratio_buf: [32]u8 = undefined;
                const ratio_text = std.fmt.bufPrint(&ratio_buf, "{d:.6}", .{n.ratio}) catch return error.InvalidWorkspace;
                try out.appendSlice(allocator, ratio_text);
                try out.appendSlice(allocator, "\nfirst = ");
                try appendInt(allocator, &out, n.first);
                try out.appendSlice(allocator, "\nsecond = ");
                try appendInt(allocator, &out, n.second);
            },
        }
        try out.appendSlice(allocator, "\n\n");
    }
    try out.appendSlice(allocator, "[selection]\nwindow = ");
    try appendInt(allocator, &out, ws.selected_window);
    try out.appendSlice(allocator, "\ntab = ");
    try appendInt(allocator, &out, ws.selected_tab);
    try out.append(allocator, '\n');
    if (out.items.len > MaxFileBytes) return error.TooLarge;
    return out.toOwnedSlice(allocator) catch error.OutOfMemory;
}

fn appendInt(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: anytype) Error!void {
    var buf: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{value}) catch return error.InvalidWorkspace;
    out.appendSlice(allocator, s) catch return error.OutOfMemory;
}

fn appendQuoted(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: []const u8) Error!void {
    out.append(allocator, '"') catch return error.OutOfMemory;
    for (value) |ch| {
        switch (ch) {
            '"' => out.appendSlice(allocator, "\\\"") catch return error.OutOfMemory,
            '\\' => out.appendSlice(allocator, "\\\\") catch return error.OutOfMemory,
            '\n' => out.appendSlice(allocator, "\\n") catch return error.OutOfMemory,
            '\r' => out.appendSlice(allocator, "\\r") catch return error.OutOfMemory,
            '\t' => out.appendSlice(allocator, "\\t") catch return error.OutOfMemory,
            else => if (ch < 0x20) return error.InvalidWorkspace else out.append(allocator, ch) catch return error.OutOfMemory,
        }
    }
    out.append(allocator, '"') catch return error.OutOfMemory;
}

test "workspace validates bounded nested topology and round trips Unicode TOML" {
    const allocator = std.testing.allocator;
    var ws = sample();
    const encoded = try serialize(allocator, &ws);
    defer allocator.free(encoded);
    const decoded = try parse(allocator, encoded);
    try std.testing.expectEqualStrings("研究", decoded.nameSlice());
    try std.testing.expectEqual(@as(usize, 2), decoded.pane_count);
    try std.testing.expectEqual(NodeKind.split, decoded.nodes[0].kind);
    try std.testing.expectEqualStrings("/home/東京", decoded.panes[1].cwdSlice());
}

test "workspace rejects unsupported versions, unsafe names, commands and inconsistent trees" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.UnsupportedVersion, parse(allocator, "[workspace]\nversion=2\nname=\"x\"\n"));
    try std.testing.expect(!validWorkspaceName("../escape"));
    try std.testing.expect(!validWorkspaceName("CON"));
    try std.testing.expect(!validWorkspaceName("COM¹"));
    try std.testing.expect(!validWorkspaceName("LPT³"));
    try std.testing.expect(!validWorkspaceName("com¹"));
    try std.testing.expect(!validWorkspaceName("lPt².notes"));
    try std.testing.expect(!validWorkspaceName("cOm³"));
    try std.testing.expect(validWorkspaceName("COM10"));
    try std.testing.expect(!isAbsoluteWorkspacePath("relative/path"));
    try std.testing.expect(isAbsoluteWorkspacePath("C:\\work"));
    try std.testing.expect(isAbsoluteWorkspacePath("/home/work"));
    var ws = sample();
    ws.nodes[0].first = 0;
    try std.testing.expectError(error.InvalidWorkspace, ws.validate());
    ws = sample();
    @memcpy(ws.panes[1].cwd[0..8], "relative");
    ws.panes[1].cwd_len = 8;
    try ws.validate();
    @memcpy(ws.panes[1].cwd[0..6], "1:path");
    ws.panes[1].cwd_len = 6;
    try std.testing.expectError(error.InvalidWorkspace, ws.validate());
    try std.testing.expectError(error.CommandsNotSupported, parse(allocator, sample_toml_with_commands));
    try std.testing.expectError(error.CommandsNotSupported, parse(allocator, sample_toml_with_pane_environment));
}

test "workspace file reader accepts the inclusive byte limit and rejects one byte over" {
    const allocator = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/workspace-limit.toml", .{temporary.sub_path});
    defer allocator.free(path);
    const at_limit = try allocator.alloc(u8, MaxFileBytes);
    defer allocator.free(at_limit);
    @memset(at_limit, '#');
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = at_limit });
    const loaded = try readWorkspaceFileAlloc(allocator, std.testing.io, path);
    defer allocator.free(loaded);
    try std.testing.expectEqual(MaxFileBytes, loaded.len);

    const over_limit = try allocator.alloc(u8, MaxFileBytes + 1);
    defer allocator.free(over_limit);
    @memset(over_limit, '#');
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = over_limit });
    try std.testing.expectError(error.TooLarge, readWorkspaceFileAlloc(allocator, std.testing.io, path));
}

const sample_toml_with_commands =
    "startup_commands=[]\n[workspace]\nversion=1\nname=\"x\"\n" ++
    "[[windows]]\nwidth=1080\nheight=660\nmaximized=false\n" ++
    "[[tabs]]\nwindow=0\nroot=0\nfocused_pane=0\n" ++
    "[[panes]]\ntab=0\nprofile=\"pwsh\"\n" ++
    "[[nodes]]\ntab=0\nkind=\"leaf\"\npane=0\n" ++
    "[selection]\nwindow=0\ntab=0\n";

const sample_toml_with_pane_environment =
    "[workspace]\nversion=1\nname=\"x\"\n" ++
    "[[windows]]\nwidth=1080\nheight=660\nmaximized=false\n" ++
    "[[tabs]]\nwindow=0\nroot=0\nfocused_pane=0\n" ++
    "[[panes]]\ntab=0\nprofile=\"pwsh\"\nenvironment={TOKEN=\"secret\"}\n" ++
    "[[nodes]]\ntab=0\nkind=\"leaf\"\npane=0\n" ++
    "[selection]\nwindow=0\ntab=0\n";

fn sample() Workspace {
    var ws: Workspace = .{ .window_count = 1, .tab_count = 1, .pane_count = 2, .node_count = 3, .selected_window = 0, .selected_tab = 0 };
    ws.setName("研究") catch unreachable;
    ws.tabs[0] = .{ .window_index = 0, .root_node = 0, .focused_pane = 1 };
    ws.panes[0] = .{ .tab_index = 0, .profile_len = 4, .cwd_len = 0 };
    @memcpy(ws.panes[0].profile[0..4], "pwsh");
    ws.panes[1] = .{ .tab_index = 0, .profile_len = 4, .cwd_len = 12 };
    @memcpy(ws.panes[1].profile[0..4], "fish");
    @memcpy(ws.panes[1].cwd[0..12], "/home/東京");
    ws.nodes[0] = .{ .kind = .split, .tab_index = 0, .axis = .vertical, .ratio = 0.4, .first = 1, .second = 2 };
    ws.nodes[1] = .{ .kind = .leaf, .tab_index = 0, .pane_index = 0 };
    ws.nodes[2] = .{ .kind = .leaf, .tab_index = 0, .pane_index = 1 };
    return ws;
}
