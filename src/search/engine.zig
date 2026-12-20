const std = @import("std");
const c = @import("ghostty");
const regex = @import("regex.zig");

pub const MAX_TRACKED_MATCHES: usize = 2048;
pub const MAX_VIEWPORT_HIGHLIGHTS: usize = 512;
pub const MAX_COMMAND_SEARCH_ROWS: u32 = 16_384;

pub const CommandSearchBounds = struct {
    start: c.GhosttyPointCoordinate,
    end: c.GhosttyPointCoordinate,
};

pub const SearchScope = enum(u8) {
    pane,
    tab,
    window,
    command,

    pub fn fromString(s: []const u8) ?SearchScope {
        if (std.ascii.eqlIgnoreCase(s, "pane")) return .pane;
        if (std.ascii.eqlIgnoreCase(s, "tab")) return .tab;
        if (std.ascii.eqlIgnoreCase(s, "window")) return .window;
        if (std.ascii.eqlIgnoreCase(s, "command")) return .command;
        return null;
    }

    pub fn toString(self: SearchScope) []const u8 {
        return switch (self) {
            .pane => "pane",
            .tab => "tab",
            .window => "window",
            .command => "command",
        };
    }

    pub fn next(self: SearchScope) SearchScope {
        return switch (self) {
            .pane => .tab,
            .tab => .window,
            .window => .command,
            .command => .pane,
        };
    }
};

pub const ViewportMatchRect = struct {
    row: u16,
    start_col: u16,
    span: u16,
    is_current: bool,
};

const TrackedMatch = struct {
    start: c.GhosttyTrackedGridRef,
    end: c.GhosttyTrackedGridRef,
    abs_row: u32,
};

const ByteCellAnchor = struct {
    byte_off: usize,
    screen_row: u32,
    col: u16,
};

pub const SearchStatus = enum {
    idle,
    running,
    complete,
    regex_error,
};

/// Session-owned search controller wrapping libghostty-vt's native incremental
/// search engine (ASCII case-insensitive literal) plus validated tracked-ref
/// exact-case literal filtering and bounded Thompson NFA regex search.
pub const SessionSearch = struct {
    allocator: std.mem.Allocator,
    term: c.GhosttyTerminal,
    native: c.GhosttySearch = null,

    query_buf: [256]u8 = undefined,
    query_len: usize = 0,
    case_sensitive: bool = false,
    use_regex: bool = false,
    status: SearchStatus = .idle,
    regex_err_buf: [96]u8 = undefined,
    regex_err_len: usize = 0,

    // Native GhosttySearch mode (when !case_sensitive and !use_regex)
    using_native_direct: bool = true,
    native_total: usize = 0,
    native_selected_idx: ?usize = null,

    // Filtered exact-case / bounded-regex tracked matches (ordered newest -> oldest)
    tracked: std.ArrayListUnmanaged(TrackedMatch) = .empty,
    tracked_selected_idx: ?usize = null,
    results_truncated: bool = false,
    command_scoped: bool = false,
    command_start: c.GhosttyTrackedGridRef = null,
    command_end: c.GhosttyTrackedGridRef = null,

    pub fn init(allocator: std.mem.Allocator, term: c.GhosttyTerminal) !SessionSearch {
        var gs: c.GhosttySearch = null;
        if (term != null) {
            if (c.ghostty_search_new(null, &gs, term) != c.GHOSTTY_SUCCESS) {
                return error.SearchInitFailed;
            }
        }
        return .{
            .allocator = allocator,
            .term = term,
            .native = gs,
        };
    }

    /// Free all search handles. Must be serialized under owning Session mutex if terminal is live.
    pub fn deinit(self: *SessionSearch) void {
        self.clearTracked();
        self.clearCommandBounds();
        self.tracked.deinit(self.allocator);
        if (self.native != null) {
            c.ghostty_search_free(self.native);
            self.native = null;
        }
    }

    pub fn query(self: *const SessionSearch) []const u8 {
        return self.query_buf[0..self.query_len];
    }

    pub fn regexError(self: *const SessionSearch) ?[]const u8 {
        if (self.status != .regex_error or self.regex_err_len == 0) return null;
        return self.regex_err_buf[0..self.regex_err_len];
    }

    pub fn clearTracked(self: *SessionSearch) void {
        for (self.tracked.items) |tm| {
            c.ghostty_tracked_grid_ref_free(tm.start);
            c.ghostty_tracked_grid_ref_free(tm.end);
        }
        self.tracked.clearRetainingCapacity();
        self.tracked_selected_idx = null;
        self.results_truncated = false;
    }

    pub fn clear(self: *SessionSearch) void {
        self.query_len = 0;
        self.status = .idle;
        self.regex_err_len = 0;
        self.native_total = 0;
        self.native_selected_idx = null;
        self.clearTracked();
        self.clearCommandBounds();
        self.command_scoped = false;
        if (self.native != null and self.term != null) {
            var empty_s: c.GhosttyString = .{ .ptr = null, .len = 0 };
            _ = c.ghostty_search_set(self.native, c.GHOSTTY_SEARCH_OPT_NEEDLE, &empty_s);
        }
    }

    pub fn totalMatches(self: *const SessionSearch) usize {
        if (self.query_len == 0 or self.status == .regex_error) return 0;
        if (self.using_native_direct) return self.native_total;
        return self.tracked.items.len;
    }

    pub fn selectedIndex(self: *const SessionSearch) ?usize {
        if (self.query_len == 0 or self.status == .regex_error) return null;
        if (self.using_native_direct) return self.native_selected_idx;
        return self.tracked_selected_idx;
    }

    /// Execute/update search under owning Session mutex.
    pub fn setQueryAndRun(
        self: *SessionSearch,
        new_query: []const u8,
        case_sensitive: bool,
        use_regex: bool,
        auto_select: bool,
    ) void {
        const capped = @min(new_query.len, self.query_buf.len);
        if (capped > 0) @memcpy(self.query_buf[0..capped], new_query[0..capped]);
        self.query_len = capped;
        self.case_sensitive = case_sensitive;
        self.use_regex = use_regex;
        self.command_scoped = false;
        self.clearCommandBounds();
        self.regex_err_len = 0;

        if (self.query_len == 0 or self.term == null) {
            self.clear();
            return;
        }

        if (use_regex) {
            self.using_native_direct = false;
            self.runRegexSearch(auto_select);
            return;
        }

        if (!case_sensitive and self.native != null) {
            self.using_native_direct = true;
            self.clearTracked();
            var gs_str: c.GhosttyString = .{
                .ptr = self.query_buf[0..self.query_len].ptr,
                .len = self.query_len,
            };
            if (c.ghostty_search_set(self.native, c.GHOSTTY_SEARCH_OPT_NEEDLE, &gs_str) != c.GHOSTTY_SUCCESS) {
                self.status = .idle;
                self.native_total = 0;
                self.native_selected_idx = null;
                return;
            }
            _ = c.ghostty_search_run(self.native);
            self.syncNativeCounts();
            if (auto_select and self.native_total > 0 and self.native_selected_idx == null) {
                _ = c.ghostty_search_select_next(self.native);
                self.syncNativeCounts();
            }
            return;
        }

        // Exact case-sensitive literal: use native GhosttySearch as fast ASCII prefilter,
        // then verify exact UTF-8 byte content via GhosttyFormatter selection extraction.
        self.using_native_direct = false;
        self.runCaseSensitivePrefilteredSearch(auto_select);
    }

    /// Run existing literal/regex matching inside a bounded command output interval.
    /// Bounds are retained as terminal references so reflow updates their positions.
    pub fn setCommandQueryAndRun(
        self: *SessionSearch,
        new_query: []const u8,
        case_sensitive: bool,
        use_regex: bool,
        auto_select: bool,
        bounds: ?CommandSearchBounds,
    ) void {
        const capped = @min(new_query.len, self.query_buf.len);
        if (capped > 0) @memcpy(self.query_buf[0..capped], new_query[0..capped]);
        self.query_len = capped;
        self.case_sensitive = case_sensitive;
        self.use_regex = use_regex;
        self.command_scoped = true;
        self.regex_err_len = 0;
        self.clearCommandBounds();
        self.clearTracked();
        self.using_native_direct = false;
        self.native_total = 0;
        self.native_selected_idx = null;
        if (self.query_len == 0 or self.term == null) {
            self.status = .complete;
            return;
        }
        const range = bounds orelse {
            self.status = .complete;
            return;
        };
        if (c.ghostty_terminal_grid_ref_track(self.term, .{ .tag = c.GHOSTTY_POINT_TAG_SCREEN, .value = .{ .coordinate = range.start } }, &self.command_start) != c.GHOSTTY_SUCCESS) {
            self.status = .complete;
            return;
        }
        if (c.ghostty_terminal_grid_ref_track(self.term, .{ .tag = c.GHOSTTY_POINT_TAG_SCREEN, .value = .{ .coordinate = range.end } }, &self.command_end) != c.GHOSTTY_SUCCESS) {
            self.clearCommandBounds();
            self.status = .complete;
            return;
        }
        self.runRegexSearch(auto_select);
    }

    fn clearCommandBounds(self: *SessionSearch) void {
        if (self.command_start != null) c.ghostty_tracked_grid_ref_free(self.command_start);
        if (self.command_end != null) c.ghostty_tracked_grid_ref_free(self.command_end);
        self.command_start = null;
        self.command_end = null;
    }

    pub fn refreshIfActive(self: *SessionSearch) void {
        if (self.query_len == 0 or self.term == null) return;
        const had_idx = self.selectedIndex();
        if (self.command_scoped) {
            self.runRegexSearch(false);
            if (had_idx) |oi| {
                if (self.tracked.items.len > 0) self.tracked_selected_idx = @min(oi, self.tracked.items.len - 1);
            }
        } else if (self.using_native_direct and self.native != null) {
            _ = c.ghostty_search_run(self.native);
            self.syncNativeCounts();
        } else if (self.use_regex) {
            self.runRegexSearch(false);
            if (had_idx) |oi| {
                if (self.tracked.items.len > 0) {
                    self.tracked_selected_idx = @min(oi, self.tracked.items.len - 1);
                }
            }
        } else {
            self.runCaseSensitivePrefilteredSearch(false);
            if (had_idx) |oi| {
                if (self.tracked.items.len > 0) {
                    self.tracked_selected_idx = @min(oi, self.tracked.items.len - 1);
                }
            }
        }
    }

    pub fn selectNext(self: *SessionSearch, wrap: bool) bool {
        if (self.query_len == 0 or self.term == null or self.status == .regex_error) return false;
        if (self.using_native_direct and self.native != null) {
            if (!wrap) {
                if (self.native_selected_idx) |cur| {
                    if (cur + 1 >= self.native_total) return false;
                }
            }
            const res = c.ghostty_search_select_next(self.native);
            self.syncNativeCounts();
            return res == c.GHOSTTY_SUCCESS;
        }
        if (self.tracked.items.len == 0) {
            self.tracked_selected_idx = null;
            return false;
        }
        const n = self.tracked.items.len;
        const next_i = if (self.tracked_selected_idx) |cur| blk: {
            if (cur + 1 >= n) {
                if (!wrap) return false;
                break :blk @as(usize, 0);
            }
            break :blk cur + 1;
        } else 0;
        self.tracked_selected_idx = next_i;
        self.scrollToTrackedIndex(next_i);
        return true;
    }

    pub fn selectPrev(self: *SessionSearch, wrap: bool) bool {
        if (self.query_len == 0 or self.term == null or self.status == .regex_error) return false;
        if (self.using_native_direct and self.native != null) {
            if (!wrap) {
                if (self.native_selected_idx) |cur| {
                    if (cur == 0) return false;
                }
            }
            const res = c.ghostty_search_select_prev(self.native);
            self.syncNativeCounts();
            return res == c.GHOSTTY_SUCCESS;
        }
        if (self.tracked.items.len == 0) {
            self.tracked_selected_idx = null;
            return false;
        }
        const n = self.tracked.items.len;
        const prev_i = if (self.tracked_selected_idx) |cur| blk: {
            if (cur == 0) {
                if (!wrap) return false;
                break :blk n - 1;
            }
            break :blk cur - 1;
        } else n - 1;
        self.tracked_selected_idx = prev_i;
        self.scrollToTrackedIndex(prev_i);
        return true;
    }

    /// Jump directly to either newest (idx 0) or oldest (idx len-1) match in this session.
    pub fn selectEdge(self: *SessionSearch, oldest: bool) bool {
        if (self.query_len == 0 or self.term == null or self.status == .regex_error) return false;
        if (self.using_native_direct and self.native != null) {
            if (self.native_total == 0) return false;
            var empty_s: c.GhosttyString = .{ .ptr = null, .len = 0 };
            var q_s: c.GhosttyString = .{ .ptr = self.query_buf[0..self.query_len].ptr, .len = self.query_len };
            _ = c.ghostty_search_set(self.native, c.GHOSTTY_SEARCH_OPT_NEEDLE, &empty_s);
            _ = c.ghostty_search_set(self.native, c.GHOSTTY_SEARCH_OPT_NEEDLE, &q_s);
            _ = c.ghostty_search_run(self.native);
            const res = if (oldest)
                c.ghostty_search_select_prev(self.native)
            else
                c.ghostty_search_select_next(self.native);
            self.syncNativeCounts();
            return res == c.GHOSTTY_SUCCESS;
        }
        if (self.tracked.items.len == 0) return false;
        const target: usize = if (oldest) self.tracked.items.len - 1 else 0;
        self.tracked_selected_idx = target;
        self.scrollToTrackedIndex(target);
        return true;
    }

    pub fn selectSpecificTracked(self: *SessionSearch, idx: usize) bool {
        if (self.using_native_direct) {
            if (self.native_total == 0) return false;
            return self.selectNext(true);
        }
        if (idx >= self.tracked.items.len) return false;
        self.tracked_selected_idx = idx;
        self.scrollToTrackedIndex(idx);
        return true;
    }

    /// Collect viewport highlight spans in screen-row/column coordinates.
    pub fn collectViewportHighlightSpans(
        self: *SessionSearch,
        cols: u16,
        rows: u16,
        is_focused_session: bool,
        out: *std.ArrayListUnmanaged(ViewportMatchRect),
    ) void {
        out.clearRetainingCapacity();
        if (self.query_len == 0 or self.term == null or self.status == .regex_error) return;
        if (cols == 0 or rows == 0) return;

        if (self.using_native_direct and self.native != null) {
            var selected_ok = false;
            var sel_match: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
            if (is_focused_session) {
                selected_ok = (c.ghostty_search_get(self.native, c.GHOSTTY_SEARCH_DATA_SELECTED_MATCH, &sel_match) == c.GHOSTTY_SUCCESS);
            }

            var sb: c.GhosttySelectionBuffer = .{ .ptr = null, .cap = 0, .len = 0 };
            _ = c.ghostty_search_get(self.native, c.GHOSTTY_SEARCH_DATA_VIEWPORT_MATCHES, &sb);
            const needed = sb.len;
            if (needed == 0) return;
            if (needed > MAX_VIEWPORT_HIGHLIGHTS) {
                if (selected_ok) self.appendSelectionViewportSpans(sel_match, cols, rows, true, out);
                return;
            }

            const cap = @min(needed, MAX_VIEWPORT_HIGHLIGHTS);
            var stack_buf: [MAX_VIEWPORT_HIGHLIGHTS]c.GhosttySelection = undefined;
            sb = .{ .ptr = &stack_buf, .cap = cap, .len = 0 };
            const res = c.ghostty_search_get(self.native, c.GHOSTTY_SEARCH_DATA_VIEWPORT_MATCHES, &sb);
            if (res != c.GHOSTTY_SUCCESS) return;

            const n_items = @min(sb.len, cap);
            for (stack_buf[0..n_items]) |m| {
                const is_cur = selected_ok and selectionsEqual(m, sel_match);
                self.appendSelectionViewportSpans(m, cols, rows, is_cur, out);
            }
            return;
        }

        for (self.tracked.items, 0..) |tm, idx| {
            var ref0: c.GhosttyGridRef = std.mem.zeroes(c.GhosttyGridRef);
            var ref1: c.GhosttyGridRef = std.mem.zeroes(c.GhosttyGridRef);
            if (c.ghostty_tracked_grid_ref_snapshot(tm.start, &ref0) != c.GHOSTTY_SUCCESS) continue;
            if (c.ghostty_tracked_grid_ref_snapshot(tm.end, &ref1) != c.GHOSTTY_SUCCESS) continue;
            const is_cur = is_focused_session and (self.tracked_selected_idx != null and self.tracked_selected_idx.? == idx);
            self.appendSelectionViewportSpans(.{ .start = ref0, .end = ref1, .rectangle = false }, cols, rows, is_cur, out);
        }
    }

    fn selectionsEqual(a: c.GhosttySelection, b: c.GhosttySelection) bool {
        return a.start.node == b.start.node and a.start.x == b.start.x and a.start.y == b.start.y and
            a.end.node == b.end.node and a.end.x == b.end.x and a.end.y == b.end.y;
    }

    fn appendSelectionViewportSpans(
        self: *const SessionSearch,
        sel: c.GhosttySelection,
        cols: u16,
        rows: u16,
        is_current: bool,
        out: *std.ArrayListUnmanaged(ViewportMatchRect),
    ) void {
        var p0: c.GhosttyPointCoordinate = undefined;
        var p1: c.GhosttyPointCoordinate = undefined;
        const ok0 = (c.ghostty_terminal_point_from_grid_ref(self.term, &sel.start, c.GHOSTTY_POINT_TAG_VIEWPORT, &p0) == c.GHOSTTY_SUCCESS);
        const ok1 = (c.ghostty_terminal_point_from_grid_ref(self.term, &sel.end, c.GHOSTTY_POINT_TAG_VIEWPORT, &p1) == c.GHOSTTY_SUCCESS);
        if (!ok0 and !ok1) {
            // Check whether selection spans across the entire viewport (start above, end below)
            var s0: c.GhosttyPointCoordinate = undefined;
            var s1: c.GhosttyPointCoordinate = undefined;
            var vtop_ref: c.GhosttyGridRef = std.mem.zeroes(c.GhosttyGridRef);
            var vtop_sc: c.GhosttyPointCoordinate = undefined;
            if (c.ghostty_terminal_point_from_grid_ref(self.term, &sel.start, c.GHOSTTY_POINT_TAG_SCREEN, &s0) == c.GHOSTTY_SUCCESS and
                c.ghostty_terminal_point_from_grid_ref(self.term, &sel.end, c.GHOSTTY_POINT_TAG_SCREEN, &s1) == c.GHOSTTY_SUCCESS and
                c.ghostty_terminal_grid_ref(self.term, .{ .tag = c.GHOSTTY_POINT_TAG_VIEWPORT, .value = .{ .coordinate = .{ .x = 0, .y = 0 } } }, &vtop_ref) == c.GHOSTTY_SUCCESS and
                c.ghostty_terminal_point_from_grid_ref(self.term, &vtop_ref, c.GHOSTTY_POINT_TAG_SCREEN, &vtop_sc) == c.GHOSTTY_SUCCESS)
            {
                const vbot_y = vtop_sc.y + @as(u32, rows) - 1;
                if (s0.y < vtop_sc.y and s1.y > vbot_y) {
                    var r: u16 = 0;
                    while (r < rows) : (r += 1) {
                        out.append(self.allocator, .{ .row = r, .start_col = 0, .span = cols, .is_current = is_current }) catch return;
                    }
                }
            }
            return;
        }

        const r_start: u16 = if (ok0) @intCast(@min(p0.y, rows - 1)) else 0;
        const r_end: u16 = if (ok1) @intCast(@min(p1.y, rows - 1)) else rows - 1;
        var r = r_start;
        while (r <= r_end) : (r += 1) {
            const c0: u16 = if (ok0 and r == r_start) @min(p0.x, cols - 1) else 0;
            var c1: u16 = if (ok1 and r == r_end) @min(p1.x, cols - 1) else cols - 1;
            // Expand right end across wide spacer tail if end cell is a wide char
            if (ok1 and r == r_end and c1 + 1 < cols) {
                var end_cell: c.GhosttyCell = 0;
                if (c.ghostty_grid_ref_cell(&sel.end, &end_cell) == c.GHOSTTY_SUCCESS) {
                    var w: c.GhosttyCellWide = c.GHOSTTY_CELL_WIDE_NARROW;
                    _ = c.ghostty_cell_get(end_cell, c.GHOSTTY_CELL_DATA_WIDE, &w);
                    if (w == c.GHOSTTY_CELL_WIDE_WIDE) c1 += 1;
                }
            }
            if (c1 >= c0) {
                out.append(self.allocator, .{
                    .row = r,
                    .start_col = c0,
                    .span = (c1 - c0) + 1,
                    .is_current = is_current,
                }) catch return;
            }
        }
    }

    fn syncNativeCounts(self: *SessionSearch) void {
        if (self.native == null) return;
        var st: c.GhosttySearchStatus = c.GHOSTTY_SEARCH_STATUS_COMPLETE;
        var tot: usize = 0;
        var idx: usize = 0;
        _ = c.ghostty_search_get(self.native, c.GHOSTTY_SEARCH_DATA_STATUS, &st);
        _ = c.ghostty_search_get(self.native, c.GHOSTTY_SEARCH_DATA_TOTAL_MATCHES, &tot);
        const idx_res = c.ghostty_search_get(self.native, c.GHOSTTY_SEARCH_DATA_SELECTED_INDEX, &idx);
        self.native_total = tot;
        self.native_selected_idx = if (idx_res == c.GHOSTTY_SUCCESS) idx else null;
        self.status = switch (st) {
            c.GHOSTTY_SEARCH_STATUS_RUNNING, c.GHOSTTY_SEARCH_STATUS_FEED_REQUIRED => .running,
            else => .complete,
        };
        self.results_truncated = self.status == .running;
    }

    fn scrollToTrackedIndex(self: *SessionSearch, idx: usize) void {
        if (idx >= self.tracked.items.len or self.term == null) return;
        var pt: c.GhosttyPointCoordinate = undefined;
        if (c.ghostty_tracked_grid_ref_point(self.tracked.items[idx].start, c.GHOSTTY_POINT_TAG_SCREEN, &pt) != c.GHOSTTY_SUCCESS) {
            return;
        }
        var vp_pt: c.GhosttyPointCoordinate = undefined;
        if (c.ghostty_tracked_grid_ref_point(self.tracked.items[idx].start, c.GHOSTTY_POINT_TAG_VIEWPORT, &vp_pt) == c.GHOSTTY_SUCCESS) {
            return; // Already visible in current viewport
        }
        var sb: c.GhosttyTerminalScrollbar = .{ .total = 0, .offset = 0, .len = 0 };
        if (c.ghostty_terminal_get(self.term, c.GHOSTTY_TERMINAL_DATA_SCROLLBAR, &sb) != c.GHOSTTY_SUCCESS) return;
        const half_vp = @divFloor(sb.len, 3);
        const target_row: usize = if (pt.y > half_vp) @intCast(pt.y - half_vp) else 0;
        const max_off: usize = if (sb.total > sb.len) @intCast(sb.total - sb.len) else 0;
        const beh: c.GhosttyTerminalScrollViewport = .{
            .tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW,
            .value = .{ .row = @min(target_row, max_off) },
        };
        _ = c.ghostty_terminal_scroll_viewport(self.term, beh);
    }

    fn runCaseSensitivePrefilteredSearch(self: *SessionSearch, auto_select: bool) void {
        self.clearTracked();
        if (self.native == null or self.term == null) {
            self.status = .complete;
            return;
        }

        const needle = self.query_buf[0..self.query_len];
        var gs_str: c.GhosttyString = .{ .ptr = needle.ptr, .len = needle.len };
        if (c.ghostty_search_set(self.native, c.GHOSTTY_SEARCH_OPT_NEEDLE, &gs_str) != c.GHOSTTY_SUCCESS) {
            self.status = .complete;
            return;
        }
        _ = c.ghostty_search_run(self.native);

        var sb: c.GhosttySelectionBuffer = .{ .ptr = null, .cap = 0, .len = 0 };
        _ = c.ghostty_search_get(self.native, c.GHOSTTY_SEARCH_DATA_MATCHES, &sb);
        if (sb.len == 0) {
            self.status = .complete;
            return;
        }
        if (sb.len > MAX_TRACKED_MATCHES) {
            // MATCHES requires a fully sized output buffer in the pinned C
            // ABI. Reuse the bounded logical-line scanner rather than read an
            // untouched undersized buffer or allocate unbounded candidates.
            self.runRegexSearch(auto_select);
            return;
        }

        const raw_buf = self.allocator.alloc(c.GhosttySelection, @min(sb.len, MAX_TRACKED_MATCHES)) catch {
            self.results_truncated = true;
            self.status = .complete;
            return;
        };
        defer self.allocator.free(raw_buf);
        sb = .{ .ptr = raw_buf.ptr, .cap = raw_buf.len, .len = 0 };
        const res = c.ghostty_search_get(self.native, c.GHOSTTY_SEARCH_DATA_MATCHES, &sb);
        if (res == c.GHOSTTY_OUT_OF_SPACE or sb.len > raw_buf.len) {
            self.results_truncated = true;
            self.status = .complete;
            return;
        }
        if (res != c.GHOSTTY_SUCCESS and res != c.GHOSTTY_OUT_OF_SPACE) {
            self.status = .complete;
            return;
        }

        var fmt: c.GhosttyFormatter = null;
        if (c.ghostty_formatter_terminal_new(null, &fmt, self.term) != c.GHOSTTY_SUCCESS) {
            self.results_truncated = true;
            self.status = .complete;
            return;
        }
        defer c.ghostty_formatter_free(fmt);
        var emit: c.GhosttyFormatterFormat = c.GHOSTTY_FORMATTER_FORMAT_PLAIN;
        var unwrap: bool = true;
        var trim: bool = false;
        _ = c.ghostty_formatter_set(fmt, c.GHOSTTY_FORMATTER_OPT_EMIT, &emit);
        _ = c.ghostty_formatter_set(fmt, c.GHOSTTY_FORMATTER_OPT_UNWRAP, &unwrap);
        _ = c.ghostty_formatter_set(fmt, c.GHOSTTY_FORMATTER_OPT_TRIM, &trim);

        const count = @min(sb.len, raw_buf.len);
        for (raw_buf[0..count]) |cand| {
            var mut_cand = cand;
            _ = c.ghostty_formatter_set(fmt, c.GHOSTTY_FORMATTER_OPT_SELECTION, &mut_cand);
            var txt_ptr: [*c]u8 = null;
            var txt_len: usize = 0;
            if (c.ghostty_formatter_format_alloc(fmt, null, &txt_ptr, &txt_len) != c.GHOSTTY_SUCCESS or txt_ptr == null) {
                self.results_truncated = true;
                continue;
            }
            defer c.ghostty_free(null, txt_ptr, txt_len);

            if (!std.mem.eql(u8, txt_ptr[0..txt_len], needle)) continue;

            if (self.tracked.items.len >= MAX_TRACKED_MATCHES) {
                self.results_truncated = true;
                break;
            }
            self.appendTrackedFromGridRefs(cand.start, cand.end);
        }

        self.status = .complete;
        if (auto_select and self.tracked.items.len > 0) {
            self.tracked_selected_idx = 0;
            self.scrollToTrackedIndex(0);
        }
    }

    fn appendTrackedFromGridRefs(self: *SessionSearch, r0: c.GhosttyGridRef, r1: c.GhosttyGridRef) void {
        var p0: c.GhosttyPointCoordinate = undefined;
        var p1: c.GhosttyPointCoordinate = undefined;
        if (c.ghostty_terminal_point_from_grid_ref(self.term, &r0, c.GHOSTTY_POINT_TAG_SCREEN, &p0) != c.GHOSTTY_SUCCESS) return;
        if (c.ghostty_terminal_point_from_grid_ref(self.term, &r1, c.GHOSTTY_POINT_TAG_SCREEN, &p1) != c.GHOSTTY_SUCCESS) return;
        var tr0: c.GhosttyTrackedGridRef = null;
        var tr1: c.GhosttyTrackedGridRef = null;
        if (c.ghostty_terminal_grid_ref_track(self.term, .{
            .tag = c.GHOSTTY_POINT_TAG_SCREEN,
            .value = .{ .coordinate = p0 },
        }, &tr0) != c.GHOSTTY_SUCCESS) return;
        if (c.ghostty_terminal_grid_ref_track(self.term, .{
            .tag = c.GHOSTTY_POINT_TAG_SCREEN,
            .value = .{ .coordinate = p1 },
        }, &tr1) != c.GHOSTTY_SUCCESS) {
            c.ghostty_tracked_grid_ref_free(tr0);
            return;
        }
        self.tracked.append(self.allocator, .{ .start = tr0, .end = tr1, .abs_row = p0.y }) catch {
            self.results_truncated = true;
            c.ghostty_tracked_grid_ref_free(tr0);
            c.ghostty_tracked_grid_ref_free(tr1);
        };
    }

    fn runRegexSearch(self: *SessionSearch, auto_select: bool) void {
        self.clearTracked();
        var escaped_query: [512]u8 = undefined;
        const pattern = if (!self.use_regex)
            escapeLiteral(self.query_buf[0..self.query_len], &escaped_query)
        else
            self.query_buf[0..self.query_len];
        const compiled = regex.CompiledRegex.compile(pattern, self.case_sensitive) catch |err| {
            self.status = .regex_error;
            const msg = regex.errorDescription(err);
            const n = @min(msg.len, self.regex_err_buf.len);
            @memcpy(self.regex_err_buf[0..n], msg[0..n]);
            self.regex_err_len = n;
            return;
        };

        var sb: c.GhosttyTerminalScrollbar = .{ .total = 0, .offset = 0, .len = 0 };
        if (c.ghostty_terminal_get(self.term, c.GHOSTTY_TERMINAL_DATA_SCROLLBAR, &sb) != c.GHOSTTY_SUCCESS or sb.total == 0) {
            self.status = .complete;
            return;
        }
        var cols: u16 = 0;
        _ = c.ghostty_terminal_get(self.term, c.GHOSTTY_TERMINAL_DATA_COLS, &cols);
        if (cols == 0) {
            self.status = .complete;
            return;
        }

        const total_rows: u32 = @intCast(@min(sb.total, 200_000));
        if (sb.total > total_rows) self.results_truncated = true;
        var first_row: u32 = 0;
        var last_row: u32 = total_rows - 1;
        var first_col: u16 = 0;
        var last_col: u16 = cols - 1;
        if (self.command_scoped) {
            var first: c.GhosttyPointCoordinate = undefined;
            var last: c.GhosttyPointCoordinate = undefined;
            if (self.command_start == null or self.command_end == null or
                c.ghostty_tracked_grid_ref_point(self.command_start, c.GHOSTTY_POINT_TAG_SCREEN, &first) != c.GHOSTTY_SUCCESS or
                c.ghostty_tracked_grid_ref_point(self.command_end, c.GHOSTTY_POINT_TAG_SCREEN, &last) != c.GHOSTTY_SUCCESS or
                first.y > last.y or last.y >= total_rows or
                (first.y == last.y and first.x > last.x))
            {
                self.status = .complete;
                return;
            }
            if (last.y - first.y >= MAX_COMMAND_SEARCH_ROWS) {
                self.results_truncated = true;
                self.status = .complete;
                return;
            }
            first_row = first.y;
            last_row = last.y;
            first_col = @min(first.x, cols - 1);
            last_col = @min(last.x, cols - 1);
        }
        var line_bytes = std.ArrayListUnmanaged(u8).empty;
        defer line_bytes.deinit(self.allocator);
        var anchors = std.ArrayListUnmanaged(ByteCellAnchor).empty;
        defer anchors.deinit(self.allocator);

        var row_matches: [256]regex.MatchSpan = undefined;
        var work_budget: regex.WorkBudget = .{};
        var cells_remaining: usize = 2_000_000;
        // Scan top-to-bottom building logical wrapped lines, then reverse match order -> newest to oldest
        var r_idx: u32 = first_row;
        while (r_idx <= last_row) {
            line_bytes.clearRetainingCapacity();
            anchors.clearRetainingCapacity();

            var logical_done = false;
            var line_incomplete = false;
            var trailing_spaces: usize = 0;
            while (r_idx <= last_row and !logical_done) {
                var row_ref: c.GhosttyGridRef = std.mem.zeroes(c.GhosttyGridRef);
                var wrapped = false;
                if (c.ghostty_terminal_grid_ref(self.term, .{
                    .tag = c.GHOSTTY_POINT_TAG_SCREEN,
                    .value = .{ .coordinate = .{ .x = 0, .y = r_idx } },
                }, &row_ref) == c.GHOSTTY_SUCCESS) {
                    var row_handle: c.GhosttyRow = 0;
                    if (c.ghostty_grid_ref_row(&row_ref, &row_handle) == c.GHOSTTY_SUCCESS) {
                        _ = c.ghostty_row_get(row_handle, c.GHOSTTY_ROW_DATA_WRAP, &wrapped);
                    }
                }

                var col: u16 = if (self.command_scoped and r_idx == first_row) first_col else 0;
                const row_last_col: u16 = if (self.command_scoped and r_idx == last_row) last_col else cols - 1;
                while (col <= row_last_col) : (col += 1) {
                    if (cells_remaining == 0) {
                        self.results_truncated = true;
                        line_incomplete = true;
                        break;
                    }
                    cells_remaining -= 1;
                    if (line_bytes.items.len >= 64 * 1024) {
                        self.results_truncated = true;
                        line_incomplete = true;
                        break;
                    }
                    var cref: c.GhosttyGridRef = std.mem.zeroes(c.GhosttyGridRef);
                    if (c.ghostty_terminal_grid_ref(self.term, .{
                        .tag = c.GHOSTTY_POINT_TAG_SCREEN,
                        .value = .{ .coordinate = .{ .x = col, .y = r_idx } },
                    }, &cref) != c.GHOSTTY_SUCCESS) continue;

                    var cell: c.GhosttyCell = 0;
                    if (c.ghostty_grid_ref_cell(&cref, &cell) != c.GHOSTTY_SUCCESS) continue;
                    var wide: c.GhosttyCellWide = c.GHOSTTY_CELL_WIDE_NARROW;
                    _ = c.ghostty_cell_get(cell, c.GHOSTTY_CELL_DATA_WIDE, &wide);
                    if (wide == c.GHOSTTY_CELL_WIDE_SPACER_TAIL or wide == c.GHOSTTY_CELL_WIDE_SPACER_HEAD) continue;

                    var has_text: bool = false;
                    _ = c.ghostty_cell_get(cell, c.GHOSTTY_CELL_DATA_HAS_TEXT, &has_text);
                    if (!has_text) {
                        anchors.append(self.allocator, .{ .byte_off = line_bytes.items.len, .screen_row = r_idx, .col = col }) catch {
                            self.results_truncated = true;
                            line_incomplete = true;
                            break;
                        };
                        line_bytes.append(self.allocator, ' ') catch {
                            self.results_truncated = true;
                            line_incomplete = true;
                            break;
                        };
                        trailing_spaces += 1;
                        continue;
                    }

                    var cps: [16]u32 = undefined;
                    var n_cp: usize = 0;
                    if (c.ghostty_grid_ref_graphemes(&cref, &cps, cps.len, &n_cp) != c.GHOSTTY_SUCCESS or n_cp == 0) {
                        self.results_truncated = true;
                        line_incomplete = true;
                        anchors.append(self.allocator, .{ .byte_off = line_bytes.items.len, .screen_row = r_idx, .col = col }) catch {
                            self.results_truncated = true;
                            line_incomplete = true;
                            break;
                        };
                        line_bytes.append(self.allocator, ' ') catch {
                            self.results_truncated = true;
                            line_incomplete = true;
                            break;
                        };
                        trailing_spaces += 1;
                        continue;
                    }
                    trailing_spaces = 0;
                    anchors.append(self.allocator, .{ .byte_off = line_bytes.items.len, .screen_row = r_idx, .col = col }) catch {
                        self.results_truncated = true;
                        line_incomplete = true;
                        break;
                    };
                    for (cps[0..n_cp]) |cp_u32| {
                        var enc: [4]u8 = undefined;
                        const cp: u21 = @intCast(@min(cp_u32, 0x10FFFF));
                        const en = std.unicode.utf8Encode(cp, &enc) catch continue;
                        if (en > 64 * 1024 - line_bytes.items.len) {
                            self.results_truncated = true;
                            line_incomplete = true;
                            break;
                        }
                        line_bytes.appendSlice(self.allocator, enc[0..en]) catch {
                            self.results_truncated = true;
                            line_incomplete = true;
                            break;
                        };
                    }
                }
                r_idx += 1;
                if (!wrapped or r_idx > last_row) logical_done = true;
            }

            if (trailing_spaces > 0 and trailing_spaces <= line_bytes.items.len and trailing_spaces <= anchors.items.len) {
                line_bytes.items.len -= trailing_spaces;
                anchors.items.len -= trailing_spaces;
            }
            if (line_bytes.items.len == 0 or anchors.items.len == 0) continue;

            // Never apply end-of-line anchors to a truncated logical prefix.
            if (line_incomplete) break;
            const n_hits = compiled.findAllLineMatchesBounded(line_bytes.items, &row_matches, &work_budget);
            if (work_budget.exhausted) self.results_truncated = true;
            // Capacity exhaustion is conservatively incomplete, including an
            // exact-capacity line. Navigation covers only retained matches.
            if (n_hits == row_matches.len) self.results_truncated = true;
            for (row_matches[0..n_hits]) |hm| {
                if (self.tracked.items.len >= MAX_TRACKED_MATCHES) {
                    self.results_truncated = true;
                    break;
                }
                const start_a = anchorForStartByte(anchors.items, hm.start_byte) orelse continue;
                const end_byte_inc = if (hm.end_byte > hm.start_byte) hm.end_byte - 1 else hm.start_byte;
                const end_a = anchorForEndByte(anchors.items, end_byte_inc) orelse start_a;
                var tr0: c.GhosttyTrackedGridRef = null;
                var tr1: c.GhosttyTrackedGridRef = null;
                if (c.ghostty_terminal_grid_ref_track(self.term, .{
                    .tag = c.GHOSTTY_POINT_TAG_SCREEN,
                    .value = .{ .coordinate = .{ .x = start_a.col, .y = start_a.screen_row } },
                }, &tr0) != c.GHOSTTY_SUCCESS) continue;
                if (c.ghostty_terminal_grid_ref_track(self.term, .{
                    .tag = c.GHOSTTY_POINT_TAG_SCREEN,
                    .value = .{ .coordinate = .{ .x = end_a.col, .y = end_a.screen_row } },
                }, &tr1) != c.GHOSTTY_SUCCESS) {
                    c.ghostty_tracked_grid_ref_free(tr0);
                    continue;
                }
                self.tracked.append(self.allocator, .{
                    .start = tr0,
                    .end = tr1,
                    .abs_row = start_a.screen_row,
                }) catch {
                    self.results_truncated = true;
                    c.ghostty_tracked_grid_ref_free(tr0);
                    c.ghostty_tracked_grid_ref_free(tr1);
                };
            }
            if (self.results_truncated) break;
        }

        // Order newest -> oldest matching GhosttySearch ordering (index 0 = newest bottom match)
        std.mem.reverse(TrackedMatch, self.tracked.items);
        self.status = .complete;
        if (auto_select and self.tracked.items.len > 0) {
            self.tracked_selected_idx = 0;
            self.scrollToTrackedIndex(0);
        }
    }

    fn escapeLiteral(input: []const u8, out: *[512]u8) []const u8 {
        var len: usize = 0;
        for (input) |byte| {
            if (std.mem.indexOfScalar(u8, ".[](){}*+?|^$\\", byte) != null) out[len] = '\\' else {
                out[len] = byte;
                len += 1;
                continue;
            }
            len += 1;
            out[len] = byte;
            len += 1;
        }
        return out[0..len];
    }

    fn anchorForStartByte(anchors: []const ByteCellAnchor, target_b: usize) ?ByteCellAnchor {
        var best: ?ByteCellAnchor = null;
        for (anchors) |a| {
            if (a.byte_off <= target_b) best = a else break;
        }
        return best;
    }

    fn anchorForEndByte(anchors: []const ByteCellAnchor, inc_b: usize) ?ByteCellAnchor {
        var best: ?ByteCellAnchor = null;
        for (anchors) |a| {
            if (a.byte_off <= inc_b) best = a else break;
        }
        return best;
    }
};
