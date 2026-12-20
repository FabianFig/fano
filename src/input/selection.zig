const std = @import("std");
const c = @import("ghostty");
const w32 = @import("../platform/win32.zig");
const schema = @import("../config/schema.zig");
const Session = @import("../terminal/session.zig").Session;
const command_history = @import("../terminal/commands.zig");
const search_engine = @import("../search/engine.zig");

pub const AnchorPoint = struct {
    col: u16,
    screen_row: u32,
};

fn viewportToScreenRowLocked(sess: *Session, row: u16) u32 {
    var sb: c.GhosttyTerminalScrollbar = std.mem.zeroes(c.GhosttyTerminalScrollbar);
    if (c.ghostty_terminal_get(sess.term, c.GHOSTTY_TERMINAL_DATA_SCROLLBAR, &sb) == c.GHOSTTY_SUCCESS) {
        const clamped_row: u64 = @min(row, sess.rows -| 1);
        const abs_row: u64 = sb.offset + clamped_row;
        return @intCast(@min(abs_row, std.math.maxInt(u32)));
    }
    return @min(row, sess.rows -| 1);
}

pub fn getAnchorAtViewport(sess: *Session, col: u16, row: u16) ?AnchorPoint {
    sess.mutex.lock();
    defer sess.mutex.unlock();
    if (sess.term == null) return null;
    return .{
        .col = @min(col, sess.cols -| 1),
        .screen_row = viewportToScreenRowLocked(sess, row),
    };
}

pub fn setSelectionSpan(sess: *Session, col0: u16, row0: u16, col1: u16, row1: u16) void {
    sess.mutex.lock();
    defer sess.mutex.unlock();
    if (sess.term == null) return;

    const p0: c.GhosttyPoint = .{
        .tag = c.GHOSTTY_POINT_TAG_VIEWPORT,
        .value = .{ .coordinate = .{ .x = @min(col0, sess.cols -| 1), .y = @min(row0, sess.rows -| 1) } },
    };
    const p1: c.GhosttyPoint = .{
        .tag = c.GHOSTTY_POINT_TAG_VIEWPORT,
        .value = .{ .coordinate = .{ .x = @min(col1, sess.cols -| 1), .y = @min(row1, sess.rows -| 1) } },
    };
    var sel: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
    if (c.ghostty_terminal_grid_ref(sess.term, p0, &sel.start) == c.GHOSTTY_SUCCESS and
        c.ghostty_terminal_grid_ref(sess.term, p1, &sel.end) == c.GHOSTTY_SUCCESS)
    {
        _ = c.ghostty_terminal_set(sess.term, c.GHOSTTY_TERMINAL_OPT_SELECTION, &sel);
        sess.grid_dirty.store(true, .release);
    }
}

pub fn setSelectionScreenSpan(sess: *Session, anchor: AnchorPoint, col1: u16, row1_vp: u16) void {
    sess.mutex.lock();
    defer sess.mutex.unlock();
    if (sess.term == null) return;

    const end_row = viewportToScreenRowLocked(sess, row1_vp);
    const p0: c.GhosttyPoint = .{
        .tag = c.GHOSTTY_POINT_TAG_SCREEN,
        .value = .{ .coordinate = .{ .x = @min(anchor.col, sess.cols -| 1), .y = anchor.screen_row } },
    };
    const p1: c.GhosttyPoint = .{
        .tag = c.GHOSTTY_POINT_TAG_SCREEN,
        .value = .{ .coordinate = .{ .x = @min(col1, sess.cols -| 1), .y = end_row } },
    };
    var sel: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
    if (c.ghostty_terminal_grid_ref(sess.term, p0, &sel.start) == c.GHOSTTY_SUCCESS and
        c.ghostty_terminal_grid_ref(sess.term, p1, &sel.end) == c.GHOSTTY_SUCCESS)
    {
        _ = c.ghostty_terminal_set(sess.term, c.GHOSTTY_TERMINAL_OPT_SELECTION, &sel);
        sess.grid_dirty.store(true, .release);
    }
}

pub fn selectWordAt(sess: *Session, col: u16, row: u16) ?AnchorPoint {
    sess.mutex.lock();
    defer sess.mutex.unlock();
    if (sess.term == null) return null;

    const c_col = @min(col, sess.cols -| 1);
    const s_row = viewportToScreenRowLocked(sess, row);
    const pt: c.GhosttyPoint = .{
        .tag = c.GHOSTTY_POINT_TAG_SCREEN,
        .value = .{ .coordinate = .{ .x = c_col, .y = s_row } },
    };
    var ref: c.GhosttyGridRef = std.mem.zeroes(c.GhosttyGridRef);
    if (c.ghostty_terminal_grid_ref(sess.term, pt, &ref) != c.GHOSTTY_SUCCESS) return null;

    var opts: c.GhosttyTerminalSelectWordOptions = std.mem.zeroes(c.GhosttyTerminalSelectWordOptions);
    opts.size = @sizeOf(c.GhosttyTerminalSelectWordOptions);
    opts.ref = ref;
    var sel: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
    if (c.ghostty_terminal_select_word(sess.term, &opts, &sel) == c.GHOSTTY_SUCCESS) {
        _ = c.ghostty_terminal_set(sess.term, c.GHOSTTY_TERMINAL_OPT_SELECTION, &sel);
        sess.grid_dirty.store(true, .release);
    } else {
        sel.start = ref;
        sel.end = ref;
        _ = c.ghostty_terminal_set(sess.term, c.GHOSTTY_TERMINAL_OPT_SELECTION, &sel);
        sess.grid_dirty.store(true, .release);
    }
    return .{ .col = c_col, .screen_row = s_row };
}

pub fn extendWordSelection(sess: *Session, anchor: AnchorPoint, col1: u16, row1_vp: u16) void {
    sess.mutex.lock();
    defer sess.mutex.unlock();
    if (sess.term == null) return;

    const c1 = @min(col1, sess.cols -| 1);
    const r1 = viewportToScreenRowLocked(sess, row1_vp);
    const p0: c.GhosttyPoint = .{
        .tag = c.GHOSTTY_POINT_TAG_SCREEN,
        .value = .{ .coordinate = .{ .x = @min(anchor.col, sess.cols -| 1), .y = anchor.screen_row } },
    };
    const p1: c.GhosttyPoint = .{
        .tag = c.GHOSTTY_POINT_TAG_SCREEN,
        .value = .{ .coordinate = .{ .x = c1, .y = r1 } },
    };
    var ref0: c.GhosttyGridRef = std.mem.zeroes(c.GhosttyGridRef);
    var ref1: c.GhosttyGridRef = std.mem.zeroes(c.GhosttyGridRef);
    if (c.ghostty_terminal_grid_ref(sess.term, p0, &ref0) != c.GHOSTTY_SUCCESS or
        c.ghostty_terminal_grid_ref(sess.term, p1, &ref1) != c.GHOSTTY_SUCCESS)
    {
        return;
    }

    var w0: c.GhosttyTerminalSelectWordOptions = std.mem.zeroes(c.GhosttyTerminalSelectWordOptions);
    w0.size = @sizeOf(c.GhosttyTerminalSelectWordOptions);
    w0.ref = ref0;
    var s0: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
    if (c.ghostty_terminal_select_word(sess.term, &w0, &s0) != c.GHOSTTY_SUCCESS) {
        s0.start = ref0;
        s0.end = ref0;
    }

    var between: c.GhosttyTerminalSelectWordBetweenOptions = std.mem.zeroes(c.GhosttyTerminalSelectWordBetweenOptions);
    between.size = @sizeOf(c.GhosttyTerminalSelectWordBetweenOptions);
    between.start = ref0;
    between.end = ref1;
    var s_fwd: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
    const got_fwd = c.ghostty_terminal_select_word_between(sess.term, &between, &s_fwd) == c.GHOSTTY_SUCCESS;

    between.start = ref1;
    between.end = ref0;
    var s_rev: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
    const got_rev = c.ghostty_terminal_select_word_between(sess.term, &between, &s_rev) == c.GHOSTTY_SUCCESS;

    var combined: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
    if (got_fwd and got_rev) {
        combined.start = s_fwd.start;
        combined.end = s_rev.end;
    } else if (got_fwd) {
        combined = s_fwd;
    } else {
        combined = s0;
    }
    _ = c.ghostty_terminal_set(sess.term, c.GHOSTTY_TERMINAL_OPT_SELECTION, &combined);
    sess.grid_dirty.store(true, .release);
}

pub fn selectLineAt(sess: *Session, col: u16, row: u16) ?AnchorPoint {
    sess.mutex.lock();
    defer sess.mutex.unlock();
    if (sess.term == null) return null;

    const c_col = @min(col, sess.cols -| 1);
    const s_row = viewportToScreenRowLocked(sess, row);
    const pt: c.GhosttyPoint = .{
        .tag = c.GHOSTTY_POINT_TAG_SCREEN,
        .value = .{ .coordinate = .{ .x = c_col, .y = s_row } },
    };
    var ref: c.GhosttyGridRef = std.mem.zeroes(c.GhosttyGridRef);
    if (c.ghostty_terminal_grid_ref(sess.term, pt, &ref) != c.GHOSTTY_SUCCESS) return null;

    var opts: c.GhosttyTerminalSelectLineOptions = std.mem.zeroes(c.GhosttyTerminalSelectLineOptions);
    opts.size = @sizeOf(c.GhosttyTerminalSelectLineOptions);
    opts.ref = ref;
    var sel: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
    if (c.ghostty_terminal_select_line(sess.term, &opts, &sel) == c.GHOSTTY_SUCCESS) {
        _ = c.ghostty_terminal_set(sess.term, c.GHOSTTY_TERMINAL_OPT_SELECTION, &sel);
        sess.grid_dirty.store(true, .release);
    } else {
        var line_start = ref;
        var line_end = ref;
        const p_start: c.GhosttyPoint = .{ .tag = c.GHOSTTY_POINT_TAG_SCREEN, .value = .{ .coordinate = .{ .x = 0, .y = s_row } } };
        const p_end: c.GhosttyPoint = .{ .tag = c.GHOSTTY_POINT_TAG_SCREEN, .value = .{ .coordinate = .{ .x = sess.cols -| 1, .y = s_row } } };
        _ = c.ghostty_terminal_grid_ref(sess.term, p_start, &line_start);
        _ = c.ghostty_terminal_grid_ref(sess.term, p_end, &line_end);
        sel.start = line_start;
        sel.end = line_end;
        _ = c.ghostty_terminal_set(sess.term, c.GHOSTTY_TERMINAL_OPT_SELECTION, &sel);
        sess.grid_dirty.store(true, .release);
    }
    return .{ .col = 0, .screen_row = s_row };
}

pub fn extendLineSelection(sess: *Session, anchor: AnchorPoint, row1_vp: u16) void {
    sess.mutex.lock();
    defer sess.mutex.unlock();
    if (sess.term == null) return;

    const r1 = viewportToScreenRowLocked(sess, row1_vp);
    const forward = r1 >= anchor.screen_row;
    const min_row = if (forward) anchor.screen_row else r1;
    const max_row = if (forward) r1 else anchor.screen_row;

    const p0: c.GhosttyPoint = .{ .tag = c.GHOSTTY_POINT_TAG_SCREEN, .value = .{ .coordinate = .{ .x = 0, .y = min_row } } };
    const p1: c.GhosttyPoint = .{ .tag = c.GHOSTTY_POINT_TAG_SCREEN, .value = .{ .coordinate = .{ .x = sess.cols -| 1, .y = max_row } } };
    var ref0: c.GhosttyGridRef = std.mem.zeroes(c.GhosttyGridRef);
    var ref1: c.GhosttyGridRef = std.mem.zeroes(c.GhosttyGridRef);
    if (c.ghostty_terminal_grid_ref(sess.term, p0, &ref0) != c.GHOSTTY_SUCCESS or
        c.ghostty_terminal_grid_ref(sess.term, p1, &ref1) != c.GHOSTTY_SUCCESS)
    {
        return;
    }

    var o0: c.GhosttyTerminalSelectLineOptions = std.mem.zeroes(c.GhosttyTerminalSelectLineOptions);
    o0.size = @sizeOf(c.GhosttyTerminalSelectLineOptions);
    o0.ref = ref0;
    var s0: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
    if (c.ghostty_terminal_select_line(sess.term, &o0, &s0) != c.GHOSTTY_SUCCESS) {
        s0.start = ref0;
        s0.end = ref0;
    }

    var o1: c.GhosttyTerminalSelectLineOptions = std.mem.zeroes(c.GhosttyTerminalSelectLineOptions);
    o1.size = @sizeOf(c.GhosttyTerminalSelectLineOptions);
    o1.ref = ref1;
    var s1: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
    if (c.ghostty_terminal_select_line(sess.term, &o1, &s1) != c.GHOSTTY_SUCCESS) {
        s1.start = ref1;
        s1.end = ref1;
    }

    var sel: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
    sel.start = if (forward) s0.start else s1.end;
    sel.end = if (forward) s1.end else s0.start;
    _ = c.ghostty_terminal_set(sess.term, c.GHOSTTY_TERMINAL_OPT_SELECTION, &sel);
    sess.grid_dirty.store(true, .release);
}

pub fn clearSelection(sess: *Session) void {
    sess.mutex.lock();
    defer sess.mutex.unlock();
    if (sess.term == null) return;
    _ = c.ghostty_terminal_set(sess.term, c.GHOSTTY_TERMINAL_OPT_SELECTION, null);
    sess.grid_dirty.store(true, .release);
}

pub fn hasActiveSelection(sess: *Session) bool {
    sess.mutex.lock();
    defer sess.mutex.unlock();
    if (sess.term == null) return false;
    var sel: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
    return c.ghostty_terminal_get(sess.term, c.GHOSTTY_TERMINAL_DATA_SELECTION, &sel) == c.GHOSTTY_SUCCESS;
}

fn isAlternateScreenLocked(sess: *Session) bool {
    inline for (.{
        c.GHOSTTY_MODE_ALT_SCREEN_LEGACY,
        c.GHOSTTY_MODE_ALT_SCREEN,
        c.GHOSTTY_MODE_ALT_SCREEN_SAVE_CURSOR_CLEAR_ENTER,
    }) |mode| {
        var value: c.GhosttyTerminalModeConfig = .{ .mode = mode, .value = false };
        if (c.ghostty_terminal_get(sess.term, c.GHOSTTY_TERMINAL_DATA_MODE, &value) == c.GHOSTTY_SUCCESS and value.value) return true;
    }
    return false;
}

fn hasCommandData(record: anytype) bool {
    return record.command_start != null or record.output_start != null or record.text_len != 0 or
        record.state == .running or record.state == .complete or record.state == .interrupted;
}

fn referenceVisibleLocked(sess: *Session, reference: c.GhosttyTrackedGridRef) bool {
    if (reference == null or !c.ghostty_tracked_grid_ref_has_value(reference)) return false;
    var point: c.GhosttyPointCoordinate = undefined;
    if (c.ghostty_tracked_grid_ref_point(reference, c.GHOSTTY_POINT_TAG_SCREEN, &point) != c.GHOSTTY_SUCCESS) return false;
    var scrollbar: c.GhosttyTerminalScrollbar = std.mem.zeroes(c.GhosttyTerminalScrollbar);
    if (c.ghostty_terminal_get(sess.term, c.GHOSTTY_TERMINAL_DATA_SCROLLBAR, &scrollbar) != c.GHOSTTY_SUCCESS) return false;
    const row: u64 = point.y;
    const first = scrollbar.offset;
    const end = first +| @as(u64, sess.rows);
    return row >= first and row < end;
}

fn recordVisibleLocked(sess: *Session, record: *const command_history.Record) bool {
    return referenceVisibleLocked(sess, record.prompt) or referenceVisibleLocked(sess, record.command_start) or
        referenceVisibleLocked(sess, record.output_start) or referenceVisibleLocked(sess, record.output_end);
}

fn currentCommandLocked(sess: *Session) ?*command_history.Record {
    if (sess.term == null or !sess.cfg.shell_integration_enabled) return null;
    if (isAlternateScreenLocked(sess)) return null;
    const history = sess.commands orelse return null;
    const index = history.current orelse return null;
    if (index >= history.len) return null;
    const current = &history.records[index];
    if (current.session_id != sess.id) return null;

    // Navigation scrolls the VT viewport rather than changing a separate
    // application index. Prefer the newest command whose tracked locations
    // are visible there; otherwise retain the current/latest-record behavior.
    var i = history.len;
    while (i > 0) {
        i -= 1;
        const candidate = &history.records[i];
        if (candidate.session_id == sess.id and hasCommandData(candidate) and recordVisibleLocked(sess, candidate)) return candidate;
    }

    if (current.state != .prompt or hasCommandData(current)) return current;

    // A new prompt record is created after the most recent command completes.
    // Resolve that prompt to the preceding command, but never skip an input,
    // running, or completed record whose boundaries/text are unavailable.
    var search = index;
    while (search > 0) {
        search -= 1;
        const candidate = &history.records[search];
        if (candidate.session_id == sess.id and hasCommandData(candidate)) return candidate;
    }
    return null;
}

fn trackedPointLocked(term: c.GhosttyTerminal, tracked: c.GhosttyTrackedGridRef) ?c.GhosttyGridRef {
    if (tracked == null or !c.ghostty_tracked_grid_ref_has_value(tracked)) return null;
    var point: c.GhosttyPointCoordinate = undefined;
    if (c.ghostty_tracked_grid_ref_point(tracked, c.GHOSTTY_POINT_TAG_SCREEN, &point) != c.GHOSTTY_SUCCESS) return null;
    var grid_ref: c.GhosttyGridRef = std.mem.zeroes(c.GhosttyGridRef);
    if (c.ghostty_terminal_grid_ref(term, .{ .tag = c.GHOSTTY_POINT_TAG_SCREEN, .value = .{ .coordinate = point } }, &grid_ref) != c.GHOSTTY_SUCCESS) return null;
    return grid_ref;
}

const CommandInterval = struct {
    start: u64,
    end: u64,
};

// OSC boundaries denote cursor edges; Ghostty selections/search use inclusive
// cells. Pending wrap places the edge after, rather than before, the pinned cell.
fn commandIntervalLocked(sess: *Session, record: *const command_history.Record, block: bool) ?CommandInterval {
    if (record.output_start == null or record.output_end == null) return null;
    if (block) {
        if ((record.state != .complete and record.state != .interrupted) or
            record.prompt == null or record.command_start == null) return null;
    }
    var first: c.GhosttyPointCoordinate = undefined;
    var last: c.GhosttyPointCoordinate = undefined;
    if (c.ghostty_tracked_grid_ref_point(record.output_start, c.GHOSTTY_POINT_TAG_SCREEN, &first) != c.GHOSTTY_SUCCESS or
        c.ghostty_tracked_grid_ref_point(record.output_end, c.GHOSTTY_POINT_TAG_SCREEN, &last) != c.GHOSTTY_SUCCESS) return null;
    const cols: u64 = sess.cols;
    if (cols == 0) return null;
    var start = @as(u64, first.y) * cols + first.x + @as(u64, @intFromBool(record.output_start_after_cell));
    const end = @as(u64, last.y) * cols + last.x + @as(u64, @intFromBool(record.output_end_after_cell));
    if (start > end) return null;
    if (block) {
        var prompt: c.GhosttyPointCoordinate = undefined;
        if (c.ghostty_tracked_grid_ref_point(record.prompt, c.GHOSTTY_POINT_TAG_SCREEN, &prompt) != c.GHOSTTY_SUCCESS) return null;
        const prompt_start = @as(u64, prompt.y) * cols + prompt.x;
        if (prompt_start > start) return null;
        start = prompt_start;
    }
    return .{ .start = start, .end = end };
}

fn commandRangeForRecordLocked(sess: *Session, record: *const command_history.Record, block: bool) ?c.GhosttySelection {
    const interval = commandIntervalLocked(sess, record, block) orelse return null;
    if (interval.start == interval.end) return null;
    const cols: u64 = sess.cols;
    var start: c.GhosttyGridRef = std.mem.zeroes(c.GhosttyGridRef);
    var end: c.GhosttyGridRef = std.mem.zeroes(c.GhosttyGridRef);
    if (c.ghostty_terminal_grid_ref(sess.term, .{ .tag = c.GHOSTTY_POINT_TAG_SCREEN, .value = .{ .coordinate = .{ .x = @intCast(interval.start % cols), .y = @intCast(interval.start / cols) } } }, &start) != c.GHOSTTY_SUCCESS or
        c.ghostty_terminal_grid_ref(sess.term, .{ .tag = c.GHOSTTY_POINT_TAG_SCREEN, .value = .{ .coordinate = .{ .x = @intCast((interval.end - 1) % cols), .y = @intCast((interval.end - 1) / cols) } } }, &end) != c.GHOSTTY_SUCCESS) return null;
    return .{ .start = start, .end = end };
}

fn commandRangeLocked(sess: *Session, block: bool) ?c.GhosttySelection {
    const record = currentCommandLocked(sess) orelse return null;
    return commandRangeForRecordLocked(sess, record, block);
}

fn commandRecordByIdLocked(sess: *Session, id: u64) ?*command_history.Record {
    if (sess.term == null or !sess.cfg.shell_integration_enabled or isAlternateScreenLocked(sess)) return null;
    const history = sess.commands orelse return null;
    for (history.records[0..history.len]) |*record| {
        if (record.session_id == sess.id and record.id == id) return record;
    }
    return null;
}

pub fn currentCommandId(sess: *Session) ?u64 {
    sess.mutex.lock();
    defer sess.mutex.unlock();
    const record = currentCommandLocked(sess) orelse return null;
    return record.id;
}

pub fn commandOutputAvailableById(sess: *Session, id: u64) bool {
    sess.mutex.lock();
    defer sess.mutex.unlock();
    return commandOutputAvailableLocked(sess, id);
}

/// Call only while `sess.mutex` is held.
pub fn commandOutputAvailableLocked(sess: *Session, id: u64) bool {
    const record = commandRecordByIdLocked(sess, id) orelse return false;
    return commandIntervalLocked(sess, record, false) != null;
}

/// Resolve command output boundaries under the session lock for bounded search.
pub fn currentCommandOutputSearchBounds(sess: *Session) ?search_engine.CommandSearchBounds {
    sess.mutex.lock();
    defer sess.mutex.unlock();
    return currentCommandOutputSearchBoundsLocked(sess);
}

fn currentCommandOutputSearchBoundsLocked(sess: *Session) ?search_engine.CommandSearchBounds {
    const record = currentCommandLocked(sess) orelse return null;
    const interval = commandIntervalLocked(sess, record, false) orelse return null;
    if (interval.start == interval.end) return null;
    const cols: u64 = sess.cols;
    return .{ .start = .{ .x = @intCast(interval.start % cols), .y = @intCast(interval.start / cols) }, .end = .{ .x = @intCast((interval.end - 1) % cols), .y = @intCast((interval.end - 1) / cols) } };
}

pub fn runCurrentCommandSearchQuery(
    sess: *Session,
    query: []const u8,
    case_sensitive: bool,
    use_regex: bool,
    auto_select: bool,
) Session.SearchSummary {
    sess.mutex.lock();
    defer sess.mutex.unlock();
    return sess.runCommandSearchQueryLocked(
        query,
        case_sensitive,
        use_regex,
        auto_select,
        currentCommandOutputSearchBoundsLocked(sess),
    );
}

pub fn createBookmarkAtCurrentCommand(sess: *Session, label: []const u8) ?u64 {
    sess.mutex.lock();
    defer sess.mutex.unlock();
    const record = currentCommandLocked(sess) orelse return null;
    const reference = if (record.prompt != null) record.prompt else record.output_start;
    if (reference == null or !c.ghostty_tracked_grid_ref_has_value(reference)) return null;
    var point: c.GhosttyPointCoordinate = undefined;
    if (c.ghostty_tracked_grid_ref_point(reference, c.GHOSTTY_POINT_TAG_SCREEN, &point) != c.GHOSTTY_SUCCESS) return null;
    return sess.addBookmarkAtScreenPointLocked(point, record.id, label);
}

pub const CommandTextKind = enum { output, block };
pub const CommandTextStatus = enum { complete, empty, unavailable, too_large, formatting_failed, out_of_memory };

pub const CommandTextResult = struct {
    status: CommandTextStatus,
    bytes: ?[]u8 = null,

    pub fn deinit(self: *CommandTextResult, allocator: std.mem.Allocator) void {
        if (self.bytes) |bytes| allocator.free(bytes);
        self.bytes = null;
    }
};

fn formatSelectionLimitedLocked(sess: *Session, sel: *const c.GhosttySelection, max_bytes: usize, trim_trailing_spaces: bool) CommandTextResult {
    var fmt: c.GhosttyFormatter = null;
    if (c.ghostty_formatter_terminal_new(null, &fmt, sess.term) != c.GHOSTTY_SUCCESS) return .{ .status = .formatting_failed };
    defer c.ghostty_formatter_free(fmt);

    var emit: c.GhosttyFormatterFormat = c.GHOSTTY_FORMATTER_FORMAT_PLAIN;
    var unwrap: bool = true;
    var trim = trim_trailing_spaces;
    _ = c.ghostty_formatter_set(fmt, c.GHOSTTY_FORMATTER_OPT_EMIT, &emit);
    _ = c.ghostty_formatter_set(fmt, c.GHOSTTY_FORMATTER_OPT_UNWRAP, &unwrap);
    _ = c.ghostty_formatter_set(fmt, c.GHOSTTY_FORMATTER_OPT_TRIM, &trim);
    _ = c.ghostty_formatter_set(fmt, c.GHOSTTY_FORMATTER_OPT_SELECTION, @constCast(sel));

    var needed: usize = 0;
    const sizing = c.ghostty_formatter_format_buf(fmt, null, 0, &needed);
    if (sizing == c.GHOSTTY_SUCCESS and needed == 0) return .{ .status = .empty };
    if (sizing != c.GHOSTTY_OUT_OF_SPACE) return .{ .status = .formatting_failed };
    if (needed > max_bytes) return .{ .status = .too_large };
    const bytes = sess.allocator.alloc(u8, needed) catch return .{ .status = .out_of_memory };
    var written: usize = 0;
    if (c.ghostty_formatter_format_buf(fmt, bytes.ptr, bytes.len, &written) != c.GHOSTTY_SUCCESS or written != needed) {
        sess.allocator.free(bytes);
        return .{ .status = .formatting_failed };
    }
    return .{ .status = .complete, .bytes = bytes };
}

fn formatSelectionLocked(sess: *Session, sel: *const c.GhosttySelection) ?[]u8 {
    var result = formatSelectionLimitedLocked(sess, sel, 1024 * 1024, true);
    if (result.status != .complete) {
        result.deinit(sess.allocator);
        return null;
    }
    const bytes = result.bytes.?;
    result.bytes = null;
    return bytes;
}

/// Snapshot selected command text with a size query before allocation.
/// A stale/missing endpoint rejects the entire range; partial output is never
/// presented as a complete command.
pub fn commandTextSnapshotById(sess: *Session, id: u64, kind: CommandTextKind, max_bytes: usize) CommandTextResult {
    sess.mutex.lock();
    defer sess.mutex.unlock();
    if (sess.term == null) return .{ .status = .unavailable };
    const record = commandRecordByIdLocked(sess, id) orelse return .{ .status = .unavailable };
    const interval = commandIntervalLocked(sess, record, kind == .block) orelse return .{ .status = .unavailable };
    if (interval.start == interval.end) return .{ .status = .empty };
    const range = commandRangeForRecordLocked(sess, record, kind == .block) orelse return .{ .status = .unavailable };
    return formatSelectionLimitedLocked(sess, &range, max_bytes, false);
}

pub fn selectCurrentCommandOutput(sess: *Session) bool {
    sess.mutex.lock();
    defer sess.mutex.unlock();
    if (sess.term == null) return false;
    const range = commandRangeLocked(sess, false) orelse return false;
    if (c.ghostty_terminal_set(sess.term, c.GHOSTTY_TERMINAL_OPT_SELECTION, @constCast(&range)) != c.GHOSTTY_SUCCESS) return false;
    sess.grid_dirty.store(true, .release);
    return true;
}

pub fn selectCommandOutputById(sess: *Session, id: u64) bool {
    sess.mutex.lock();
    defer sess.mutex.unlock();
    if (sess.term == null) return false;
    const record = commandRecordByIdLocked(sess, id) orelse return false;
    const range = commandRangeForRecordLocked(sess, record, false) orelse return false;
    if (c.ghostty_terminal_set(sess.term, c.GHOSTTY_TERMINAL_OPT_SELECTION, @constCast(&range)) != c.GHOSTTY_SUCCESS) return false;
    sess.grid_dirty.store(true, .release);
    return true;
}

pub fn selectCurrentCommandBlock(sess: *Session) bool {
    sess.mutex.lock();
    defer sess.mutex.unlock();
    if (sess.term == null) return false;
    const range = commandRangeLocked(sess, true) orelse return false;
    if (c.ghostty_terminal_set(sess.term, c.GHOSTTY_TERMINAL_OPT_SELECTION, @constCast(&range)) != c.GHOSTTY_SUCCESS) return false;
    sess.grid_dirty.store(true, .release);
    return true;
}

pub fn currentCommandOutputText(sess: *Session) ?[]u8 {
    sess.mutex.lock();
    defer sess.mutex.unlock();
    if (sess.term == null) return null;
    const range = commandRangeLocked(sess, false) orelse return null;
    return formatSelectionLocked(sess, &range);
}

pub fn commandOutputTextById(sess: *Session, id: u64) ?[]u8 {
    sess.mutex.lock();
    defer sess.mutex.unlock();
    if (sess.term == null) return null;
    const record = commandRecordByIdLocked(sess, id) orelse return null;
    const range = commandRangeForRecordLocked(sess, record, false) orelse return null;
    return formatSelectionLocked(sess, &range);
}

pub fn currentCommandText(sess: *Session) ?[]u8 {
    sess.mutex.lock();
    defer sess.mutex.unlock();
    const record = currentCommandLocked(sess) orelse return null;
    if (record.text_len == 0 or record.text_len > record.text.len) return null;
    return sess.allocator.dupe(u8, record.text[0..record.text_len]) catch null;
}

pub fn commandTextById(sess: *Session, id: u64) ?[]u8 {
    sess.mutex.lock();
    defer sess.mutex.unlock();
    const record = commandRecordByIdLocked(sess, id) orelse return null;
    if (record.text_len == 0 or record.text_len > record.text.len) return null;
    return sess.allocator.dupe(u8, record.text[0..record.text_len]) catch null;
}

pub const ClipboardSink = struct {
    context: ?*anyopaque,
    write: *const fn (?*anyopaque, []const u8) bool,
};

const NativeClipboardTarget = struct { allocator: std.mem.Allocator, hwnd: w32.HWND };

fn nativeClipboardWrite(context: ?*anyopaque, text: []const u8) bool {
    const target: *const NativeClipboardTarget = @ptrCast(@alignCast(context orelse return false));
    return copyUtf8ToClipboard(target.allocator, target.hwnd, text);
}

fn writeClipboardTextWithSink(text: []const u8, sink: ClipboardSink) bool {
    if (text.len == 0) return false;
    return sink.write(sink.context, text);
}

pub fn copyCurrentCommandOutputWithSink(sess: *Session, sink: ClipboardSink) bool {
    const text = currentCommandOutputText(sess) orelse return false;
    defer sess.allocator.free(text);
    return writeClipboardTextWithSink(text, sink);
}

pub fn copyCurrentCommandTextWithSink(sess: *Session, sink: ClipboardSink) bool {
    const text = currentCommandText(sess) orelse return false;
    defer sess.allocator.free(text);
    return writeClipboardTextWithSink(text, sink);
}

pub fn copyCommandOutputByIdWithSink(sess: *Session, id: u64, sink: ClipboardSink) bool {
    const text = commandOutputTextById(sess, id) orelse return false;
    defer sess.allocator.free(text);
    return writeClipboardTextWithSink(text, sink);
}

pub fn copyCommandTextByIdWithSink(sess: *Session, id: u64, sink: ClipboardSink) bool {
    const text = commandTextById(sess, id) orelse return false;
    defer sess.allocator.free(text);
    return writeClipboardTextWithSink(text, sink);
}

pub fn copyCommandOutputByIdToClipboard(sess: *Session, id: u64, hwnd: w32.HWND) bool {
    var target = NativeClipboardTarget{ .allocator = sess.allocator, .hwnd = hwnd };
    return copyCommandOutputByIdWithSink(sess, id, .{ .context = &target, .write = &nativeClipboardWrite });
}

pub fn copyCommandTextByIdToClipboard(sess: *Session, id: u64, hwnd: w32.HWND) bool {
    var target = NativeClipboardTarget{ .allocator = sess.allocator, .hwnd = hwnd };
    return copyCommandTextByIdWithSink(sess, id, .{ .context = &target, .write = &nativeClipboardWrite });
}

pub fn copyCurrentCommandOutputToClipboard(sess: *Session, hwnd: w32.HWND) bool {
    var target = NativeClipboardTarget{ .allocator = sess.allocator, .hwnd = hwnd };
    return copyCurrentCommandOutputWithSink(sess, .{ .context = &target, .write = &nativeClipboardWrite });
}

pub fn copyCurrentCommandTextToClipboard(sess: *Session, hwnd: w32.HWND) bool {
    var target = NativeClipboardTarget{ .allocator = sess.allocator, .hwnd = hwnd };
    return copyCurrentCommandTextWithSink(sess, .{ .context = &target, .write = &nativeClipboardWrite });
}

pub fn activeSelectionText(sess: *Session) ?[]u8 {
    sess.mutex.lock();
    defer sess.mutex.unlock();
    if (sess.term == null) return null;
    var sel: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
    if (c.ghostty_terminal_get(sess.term, c.GHOSTTY_TERMINAL_DATA_SELECTION, &sel) != c.GHOSTTY_SUCCESS) return null;
    return formatSelectionLocked(sess, &sel);
}

fn openClipboardWithRetry(hwnd: w32.HWND) bool {
    var attempt: u32 = 0;
    while (attempt < 4) : (attempt += 1) {
        if (w32.OpenClipboard(hwnd) != 0) return true;
        w32.Sleep(5);
    }
    return false;
}

pub fn copySelectionToClipboard(sess: *Session, hwnd: w32.HWND) bool {
    const text_utf8 = activeSelectionText(sess) orelse return false;
    defer sess.allocator.free(text_utf8);
    if (text_utf8.len == 0) return false;
    return copyUtf8ToClipboard(sess.allocator, hwnd, text_utf8);
}

pub fn copyUtf8ToClipboard(allocator: std.mem.Allocator, hwnd: w32.HWND, text_utf8: []const u8) bool {
    if (text_utf8.len == 0) return false;
    const text_u16 = std.unicode.utf8ToUtf16LeAllocZ(allocator, text_utf8) catch return false;
    defer allocator.free(text_u16);

    const byte_len = (text_u16.len + 1) * 2;
    const hmem = w32.GlobalAlloc(w32.GMEM_MOVEABLE, byte_len) orelse return false;
    const locked = w32.GlobalLock(hmem) orelse {
        _ = w32.GlobalFree(hmem);
        return false;
    };
    const dst: [*]u16 = @ptrCast(@alignCast(locked));
    @memcpy(dst[0..text_u16.len], text_u16);
    dst[text_u16.len] = 0;
    _ = w32.GlobalUnlock(hmem);

    if (!openClipboardWithRetry(hwnd)) {
        _ = w32.GlobalFree(hmem);
        return false;
    }
    defer _ = w32.CloseClipboard();
    _ = w32.EmptyClipboard();
    if (w32.SetClipboardData(w32.CF_UNICODETEXT, hmem) == null) {
        _ = w32.GlobalFree(hmem);
        return false;
    }
    return true;
}

pub fn pasteTextUtf8(sess: *Session, text_utf8: []const u8) void {
    if (text_utf8.len == 0) return;
    const mutable_in = sess.allocator.dupe(u8, text_utf8) catch return;
    defer sess.allocator.free(mutable_in);

    var bracketed: bool = false;
    {
        sess.mutex.lock();
        if (sess.term != null) {
            var mc: c.GhosttyTerminalModeConfig = .{ .mode = c.GHOSTTY_MODE_BRACKETED_PASTE, .value = false };
            if (c.ghostty_terminal_get(sess.term, c.GHOSTTY_TERMINAL_DATA_MODE, &mc) == c.GHOSTTY_SUCCESS) {
                bracketed = mc.value;
            }
        }
        sess.mutex.unlock();
    }

    var needed: usize = 0;
    const r1 = c.ghostty_paste_encode(mutable_in.ptr, mutable_in.len, bracketed, null, 0, &needed);
    if (r1 == c.GHOSTTY_SUCCESS and needed == 0) return;
    if (r1 != c.GHOSTTY_OUT_OF_SPACE and r1 != c.GHOSTTY_SUCCESS) return;
    const cap = @max(needed, mutable_in.len + 32);
    const enc = sess.allocator.alloc(u8, cap) catch return;
    defer sess.allocator.free(enc);
    var written: usize = 0;
    if (c.ghostty_paste_encode(mutable_in.ptr, mutable_in.len, bracketed, enc.ptr, enc.len, &written) == c.GHOSTTY_SUCCESS and written > 0) {
        sess.scrollViewportBottom();
        if (sess.pty) |p| _ = p.writePaste(enc[0..written]);
    }
}

pub fn bracketedPasteLocked(sess: *Session) bool {
    if (sess.term == null) return false;
    var mode: c.GhosttyTerminalModeConfig = .{ .mode = c.GHOSTTY_MODE_BRACKETED_PASTE, .value = false };
    return c.ghostty_terminal_get(sess.term, c.GHOSTTY_TERMINAL_DATA_MODE, &mode) == c.GHOSTTY_SUCCESS and mode.value;
}

pub const PasteResult = enum { accepted, full, closed, mode_changed, too_large, failed };

/// The checked UI path owns a bounded normalized block. Encode under the mode
/// lock, then admit the WHOLE result without blocking or partial duplication.
pub fn pasteAtomic(sess: *Session, text: []const u8, expected_bracketed: ?bool, final_enter: bool) PasteResult {
    if (text.len > @import("paste.zig").MaxBytes) return .too_large;
    sess.mutex.lock();
    defer sess.mutex.unlock();
    const pty = sess.pty orelse return .closed;
    if (pty.stopping.load(.acquire) or pty.child_exited.load(.acquire)) return .closed;
    const bracketed = bracketedPasteLocked(sess);
    if (expected_bracketed) |expected| if (expected != bracketed) return .mode_changed;
    const input = sess.allocator.alloc(u8, text.len + @intFromBool(final_enter)) catch return .failed;
    defer {
        @memset(input, 0);
        sess.allocator.free(input);
    }
    var input_len: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\r') {
            input[input_len] = '\n';
            if (i + 1 < text.len and text[i + 1] == '\n') i += 1;
        } else input[input_len] = text[i];
        input_len += 1;
    }
    if (final_enter) {
        input[input_len] = '\n';
        input_len += 1;
    }
    var needed: usize = 0;
    const size = c.ghostty_paste_encode(input.ptr, input_len, bracketed, null, 0, &needed);
    if (needed == 0 and size == c.GHOSTTY_SUCCESS) return .accepted;
    if (size != c.GHOSTTY_OUT_OF_SPACE) return .failed;
    const output = sess.allocator.alloc(u8, needed) catch return .failed;
    defer {
        @memset(output, 0);
        sess.allocator.free(output);
    }
    var written: usize = 0;
    if (c.ghostty_paste_encode(input.ptr, input_len, bracketed, output.ptr, output.len, &written) != c.GHOSTTY_SUCCESS or written != needed) return .failed;
    return switch (pty.in_queue.tryPushPaste(output)) {
        .accepted => .accepted,
        .full => .full,
        .closed => .closed,
    };
}

pub const PasteHazardKind = enum {
    none,
    multiline,
    control_chars,
    bracketed_delimiter,
    confirm_all,
};

pub const PasteInspection = struct {
    requires_confirm: bool = false,
    kind: PasteHazardKind = .none,
    line_count: usize = 1,
    has_control: bool = false,
    has_bracketed_escape: bool = false,
};

pub fn inspectPasteHazard(text_utf8: []const u8, policy: schema.PastePolicy) PasteInspection {
    var insp: PasteInspection = .{};
    if (text_utf8.len == 0) return insp;

    var idx: usize = 0;
    var ends_nl = false;
    while (idx < text_utf8.len) {
        const b = text_utf8[idx];
        if (b == '\n') {
            insp.line_count += 1;
            if (idx == text_utf8.len - 1) ends_nl = true;
            idx += 1;
            continue;
        }
        if (b == '\r') {
            insp.line_count += 1;
            if (idx + 1 < text_utf8.len and text_utf8[idx + 1] == '\n') {
                if (idx + 2 == text_utf8.len) ends_nl = true;
                idx += 2;
            } else {
                if (idx + 1 == text_utf8.len) ends_nl = true;
                idx += 1;
            }
            continue;
        }
        if ((b < 0x20 and b != '\t') or b == 0x7F) {
            insp.has_control = true;
        } else if (b == 0xC2 and idx + 1 < text_utf8.len and text_utf8[idx + 1] >= 0x80 and text_utf8[idx + 1] <= 0x9F) {
            insp.has_control = true;
        }
        idx += 1;
    }

    if (std.mem.indexOf(u8, text_utf8, "\x1b[200~") != null or std.mem.indexOf(u8, text_utf8, "\x1b[201~") != null) {
        insp.has_bracketed_escape = true;
    }

    // Never treat bracketed paste mode as a security boundary; inspect payload regardless of terminal mode.
    switch (policy) {
        .allow => {
            insp.requires_confirm = false;
            insp.kind = .none;
        },
        .warn_control => {
            if (insp.has_bracketed_escape) {
                insp.requires_confirm = true;
                insp.kind = .bracketed_delimiter;
            } else if (insp.has_control) {
                insp.requires_confirm = true;
                insp.kind = .control_chars;
            }
        },
        .warn_multiline => {
            if (insp.has_bracketed_escape) {
                insp.requires_confirm = true;
                insp.kind = .bracketed_delimiter;
            } else if (insp.has_control) {
                insp.requires_confirm = true;
                insp.kind = .control_chars;
            } else if (insp.line_count > 1 or ends_nl) {
                insp.requires_confirm = true;
                insp.kind = .multiline;
            }
        },
        .warn_all => {
            insp.requires_confirm = true;
            if (insp.has_bracketed_escape) {
                insp.kind = .bracketed_delimiter;
            } else if (insp.has_control) {
                insp.kind = .control_chars;
            } else if (insp.line_count > 1 or ends_nl) {
                insp.kind = .multiline;
            } else {
                insp.kind = .confirm_all;
            }
        },
    }
    return insp;
}

pub fn readClipboardUtf8(allocator: std.mem.Allocator, hwnd: w32.HWND) ?[]u8 {
    return readClipboardUtf8Limited(allocator, hwnd, 4 * 1024 * 1024);
}

pub fn readClipboardUtf8Limited(allocator: std.mem.Allocator, hwnd: w32.HWND, max_bytes: usize) ?[]u8 {
    if (max_bytes > 4 * 1024 * 1024) return null;
    if (w32.IsClipboardFormatAvailable(w32.CF_UNICODETEXT) == 0) return null;
    if (!openClipboardWithRetry(hwnd)) return null;
    defer _ = w32.CloseClipboard();

    const hmem = w32.GetClipboardData(w32.CF_UNICODETEXT) orelse return null;
    const locked = w32.GlobalLock(hmem) orelse return null;
    defer _ = w32.GlobalUnlock(hmem);

    // Do not search beyond the allocation or allocate from an unbounded
    // clipboard. UI paste admission applies its stricter 64 KiB byte bound.
    const byte_size = w32.GlobalSize(hmem);
    if (byte_size < 2 or byte_size > 8 * 1024 * 1024 or byte_size % 2 != 0) return null;
    const wptr: [*]const u16 = @ptrCast(@alignCast(locked));
    const count = std.mem.indexOfScalar(u16, wptr[0..@min(byte_size / 2, max_bytes + 1)], 0) orelse return null;
    if (count > max_bytes) return null;
    const u16_slice = wptr[0..count];
    if (u16_slice.len == 0) return null;
    return decodeClipboardUtf16(allocator, u16_slice, max_bytes);
}

pub fn decodeClipboardUtf16(allocator: std.mem.Allocator, units: []const u16, max_bytes: usize) ?[]u8 {
    if (units.len > max_bytes or max_bytes > 4 * 1024 * 1024) return null;
    const result = std.unicode.utf16LeToUtf8Alloc(allocator, units) catch return null;
    if (result.len > max_bytes) {
        @memset(result, 0);
        allocator.free(result);
        return null;
    }
    return result;
}

pub fn confirmUnsafePasteDialog(hwnd: w32.HWND, policy: schema.PastePolicy, confirm_unsafe: bool, utf8: []const u8) bool {
    const insp = inspectPasteHazard(utf8, policy);
    if (!insp.requires_confirm or !confirm_unsafe or hwnd == null) return true;

    var msg_buf: [256]u8 = undefined;
    const reason = switch (insp.kind) {
        .bracketed_delimiter => "Clipboard text contains embedded bracketed-paste delimiters (ESC[200~/201~).",
        .control_chars => "Clipboard text contains embedded control/escape characters.",
        .multiline => "Clipboard text contains multiple lines or trailing newlines.",
        .confirm_all => "Confirm pasting clipboard text.",
        .none => "",
    };
    const txt = std.fmt.bufPrint(&msg_buf, "{s}\n\nLength: {d} bytes, lines: {d}.\nPaste anyway?", .{ reason, utf8.len, insp.line_count }) catch "Confirm potentially unsafe paste?";
    var wmsg: [280:0]u16 = undefined;
    const wn = std.unicode.utf8ToUtf16Le(&wmsg, txt) catch 0;
    wmsg[wn] = 0;
    const cap_w = std.unicode.utf8ToUtf16LeStringLiteral("Confirm Paste");
    return w32.MessageBoxW(hwnd, @ptrCast(&wmsg), cap_w, w32.MB_YESNO | w32.MB_ICONWARNING | w32.MB_DEFBUTTON2) == w32.IDYES;
}

pub fn pasteFromClipboard(sess: *Session, hwnd: w32.HWND) void {
    const utf8 = readClipboardUtf8(sess.allocator, hwnd) orelse return;
    defer sess.allocator.free(utf8);
    if (!confirmUnsafePasteDialog(hwnd, sess.cfg.paste_policy, sess.cfg.confirm_unsafe_paste, utf8)) return;
    pasteTextUtf8(sess, utf8);
}
