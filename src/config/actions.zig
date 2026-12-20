const std = @import("std");
const win32 = @import("../platform/win32.zig");

pub const ActionId = enum {
    none,
    copy,
    paste,
    font_increase,
    font_decrease,
    font_reset,
    opacity_increase,
    opacity_decrease,
    opacity_reset,
    reload_config,
    toggle_focus_mode,
    scroll_page_up,
    scroll_page_down,
    scroll_top,
    scroll_bottom,
    new_window,
    close_window,
    toggle_opaque_fallback,
    cycle_backdrop,
    simulate_device_loss,
    // Phase 4A: Tabs, Panes, Session & Chrome actions
    new_tab,
    close_tab,
    next_tab,
    prev_tab,
    select_tab_1,
    select_tab_2,
    select_tab_3,
    select_tab_4,
    select_tab_5,
    select_tab_6,
    select_tab_7,
    select_tab_8,
    select_tab_9,
    split_horizontal,
    split_vertical,
    close_pane,
    focus_pane_left,
    focus_pane_right,
    focus_pane_up,
    focus_pane_down,
    focus_next_pane,
    focus_prev_pane,
    toggle_pane_maximize,
    duplicate_session,
    rename_tab,
    toggle_tab_bar,
    toggle_fullscreen,
    // Phase 4B: Search, Environment Interoperability & Desktop Integration actions
    find,
    find_next,
    find_previous,
    close_search,
    toggle_search_case,
    toggle_search_regex,
    toggle_search_scope,
    choose_profile,
    new_tab_with_profile,
    split_with_profile,
    new_window_with_profile,
    open_equivalent_directory,
    inspect_environment,
    copy_current_directory,
    copy_path_as_windows,
    copy_path_as_wsl,
    copy_path_as_posix,
    insert_path,
    open_current_directory_in_explorer,
    refresh_discovered_profiles,
    open_selected_hyperlink,
    command_previous,
    command_next,
    command_latest,
    select_command_output,
    copy_command_output,
    copy_command_text,
    select_command_block,
    export_command_output,
    export_command_block,
    compare_command_outputs,
    inspect_history_selection,
    toggle_history_bookmarks,
    toggle_history_output_preview,
    mark_history_compare_anchor,
    edit_history_bookmark_label,
    bookmark_current_view,
    bookmark_current_command,
    bookmark_previous,
    bookmark_next,
    remove_bookmark,
    open_command_history,
    save_workspace,
    open_workspace_manager,
    // Phase 7 diagnostics and discoverability
    toggle_inspector,
    toggle_metrics,
    open_action_palette,
    start_capture,
    stop_capture,
    save_capture,
    discard_capture,
    export_metrics,
    copy_diagnostic_report,

    pub fn isReservedFuture(self: ActionId) bool {
        return switch (self) {
            .toggle_inspector, .toggle_metrics, .open_action_palette => false,
            else => false,
        };
    }

    pub fn toString(self: ActionId) []const u8 {
        return switch (self) {
            .none => "none",
            .copy => "copy",
            .paste => "paste",
            .font_increase => "font_increase",
            .font_decrease => "font_decrease",
            .font_reset => "font_reset",
            .opacity_increase => "opacity_increase",
            .opacity_decrease => "opacity_decrease",
            .opacity_reset => "opacity_reset",
            .reload_config => "reload_config",
            .toggle_focus_mode => "toggle_focus_mode",
            .scroll_page_up => "scroll_page_up",
            .scroll_page_down => "scroll_page_down",
            .scroll_top => "scroll_top",
            .scroll_bottom => "scroll_bottom",
            .new_window => "new_window",
            .close_window => "close_window",
            .toggle_opaque_fallback => "toggle_opaque_fallback",
            .cycle_backdrop => "cycle_backdrop",
            .simulate_device_loss => "simulate_device_loss",
            .new_tab => "new_tab",
            .close_tab => "close_tab",
            .next_tab => "next_tab",
            .prev_tab => "prev_tab",
            .select_tab_1 => "select_tab_1",
            .select_tab_2 => "select_tab_2",
            .select_tab_3 => "select_tab_3",
            .select_tab_4 => "select_tab_4",
            .select_tab_5 => "select_tab_5",
            .select_tab_6 => "select_tab_6",
            .select_tab_7 => "select_tab_7",
            .select_tab_8 => "select_tab_8",
            .select_tab_9 => "select_tab_9",
            .split_horizontal => "split_horizontal",
            .split_vertical => "split_vertical",
            .close_pane => "close_pane",
            .focus_pane_left => "focus_pane_left",
            .focus_pane_right => "focus_pane_right",
            .focus_pane_up => "focus_pane_up",
            .focus_pane_down => "focus_pane_down",
            .focus_next_pane => "focus_next_pane",
            .focus_prev_pane => "focus_prev_pane",
            .toggle_pane_maximize => "toggle_pane_maximize",
            .duplicate_session => "duplicate_session",
            .rename_tab => "rename_tab",
            .toggle_tab_bar => "toggle_tab_bar",
            .toggle_fullscreen => "toggle_fullscreen",
            .find => "find",
            .find_next => "find_next",
            .find_previous => "find_previous",
            .close_search => "close_search",
            .toggle_search_case => "toggle_search_case",
            .toggle_search_regex => "toggle_search_regex",
            .toggle_search_scope => "toggle_search_scope",
            .choose_profile => "choose_profile",
            .new_tab_with_profile => "new_tab_with_profile",
            .split_with_profile => "split_with_profile",
            .new_window_with_profile => "new_window_with_profile",
            .open_equivalent_directory => "open_equivalent_directory",
            .inspect_environment => "inspect_environment",
            .copy_current_directory => "copy_current_directory",
            .copy_path_as_windows => "copy_path_as_windows",
            .copy_path_as_wsl => "copy_path_as_wsl",
            .copy_path_as_posix => "copy_path_as_posix",
            .insert_path => "insert_path",
            .open_current_directory_in_explorer => "open_current_directory_in_explorer",
            .refresh_discovered_profiles => "refresh_discovered_profiles",
            .open_selected_hyperlink => "open_selected_hyperlink",
            .command_previous => "command_previous",
            .command_next => "command_next",
            .command_latest => "command_latest",
            .select_command_output => "select_command_output",
            .copy_command_output => "copy_command_output",
            .copy_command_text => "copy_command_text",
            .select_command_block => "select_command_block",
            .export_command_output => "export_command_output",
            .export_command_block => "export_command_block",
            .compare_command_outputs => "compare_command_outputs",
            .inspect_history_selection => "inspect_history_selection",
            .toggle_history_bookmarks => "toggle_history_bookmarks",
            .toggle_history_output_preview => "toggle_history_output_preview",
            .mark_history_compare_anchor => "mark_history_compare_anchor",
            .edit_history_bookmark_label => "edit_history_bookmark_label",
            .bookmark_current_view => "bookmark_current_view",
            .bookmark_current_command => "bookmark_current_command",
            .bookmark_previous => "bookmark_previous",
            .bookmark_next => "bookmark_next",
            .remove_bookmark => "remove_bookmark",
            .open_command_history => "open_command_history",
            .save_workspace => "save_workspace",
            .open_workspace_manager => "open_workspace_manager",
            .toggle_inspector => "toggle_inspector",
            .toggle_metrics => "toggle_metrics",
            .open_action_palette => "open_action_palette",
            .start_capture => "start_capture",
            .stop_capture => "stop_capture",
            .save_capture => "save_capture",
            .discard_capture => "discard_capture",
            .export_metrics => "export_metrics",
            .copy_diagnostic_report => "copy_diagnostic_report",
        };
    }

    pub fn fromString(raw: []const u8) ?ActionId {
        const s = std.mem.trim(u8, raw, " \t\r\n");
        const map = [_]struct { k: []const u8, v: ActionId }{
            .{ .k = "none", .v = .none },
            .{ .k = "unbind", .v = .none },
            .{ .k = "no_op", .v = .none },
            .{ .k = "copy", .v = .copy },
            .{ .k = "copy_to_clipboard", .v = .copy },
            .{ .k = "paste", .v = .paste },
            .{ .k = "paste_from_clipboard", .v = .paste },
            .{ .k = "font_increase", .v = .font_increase },
            .{ .k = "increase_font_size", .v = .font_increase },
            .{ .k = "font_decrease", .v = .font_decrease },
            .{ .k = "decrease_font_size", .v = .font_decrease },
            .{ .k = "font_reset", .v = .font_reset },
            .{ .k = "reset_font_size", .v = .font_reset },
            .{ .k = "opacity_increase", .v = .opacity_increase },
            .{ .k = "opacity_decrease", .v = .opacity_decrease },
            .{ .k = "opacity_reset", .v = .opacity_reset },
            .{ .k = "reload_config", .v = .reload_config },
            .{ .k = "toggle_focus_mode", .v = .toggle_focus_mode },
            .{ .k = "focus_mode", .v = .toggle_focus_mode },
            .{ .k = "scroll_page_up", .v = .scroll_page_up },
            .{ .k = "scroll_page_down", .v = .scroll_page_down },
            .{ .k = "scroll_top", .v = .scroll_top },
            .{ .k = "scroll_bottom", .v = .scroll_bottom },
            .{ .k = "new_window", .v = .new_window },
            .{ .k = "close_window", .v = .close_window },
            .{ .k = "toggle_opaque_fallback", .v = .toggle_opaque_fallback },
            .{ .k = "cycle_backdrop", .v = .cycle_backdrop },
            .{ .k = "simulate_device_loss", .v = .simulate_device_loss },
            .{ .k = "new_tab", .v = .new_tab },
            .{ .k = "close_tab", .v = .close_tab },
            .{ .k = "next_tab", .v = .next_tab },
            .{ .k = "prev_tab", .v = .prev_tab },
            .{ .k = "previous_tab", .v = .prev_tab },
            .{ .k = "select_tab_1", .v = .select_tab_1 },
            .{ .k = "select_tab_2", .v = .select_tab_2 },
            .{ .k = "select_tab_3", .v = .select_tab_3 },
            .{ .k = "select_tab_4", .v = .select_tab_4 },
            .{ .k = "select_tab_5", .v = .select_tab_5 },
            .{ .k = "select_tab_6", .v = .select_tab_6 },
            .{ .k = "select_tab_7", .v = .select_tab_7 },
            .{ .k = "select_tab_8", .v = .select_tab_8 },
            .{ .k = "select_tab_9", .v = .select_tab_9 },
            .{ .k = "split_horizontal", .v = .split_horizontal },
            .{ .k = "split_vertical", .v = .split_vertical },
            .{ .k = "close_pane", .v = .close_pane },
            .{ .k = "focus_pane_left", .v = .focus_pane_left },
            .{ .k = "focus_pane_right", .v = .focus_pane_right },
            .{ .k = "focus_pane_up", .v = .focus_pane_up },
            .{ .k = "focus_pane_down", .v = .focus_pane_down },
            .{ .k = "focus_next_pane", .v = .focus_next_pane },
            .{ .k = "focus_prev_pane", .v = .focus_prev_pane },
            .{ .k = "toggle_pane_maximize", .v = .toggle_pane_maximize },
            .{ .k = "duplicate_session", .v = .duplicate_session },
            .{ .k = "rename_tab", .v = .rename_tab },
            .{ .k = "toggle_tab_bar", .v = .toggle_tab_bar },
            .{ .k = "toggle_fullscreen", .v = .toggle_fullscreen },
            .{ .k = "fullscreen", .v = .toggle_fullscreen },
            .{ .k = "find", .v = .find },
            .{ .k = "search", .v = .find },
            .{ .k = "find_next", .v = .find_next },
            .{ .k = "find_previous", .v = .find_previous },
            .{ .k = "find_prev", .v = .find_previous },
            .{ .k = "close_search", .v = .close_search },
            .{ .k = "toggle_search_case", .v = .toggle_search_case },
            .{ .k = "toggle_search_regex", .v = .toggle_search_regex },
            .{ .k = "toggle_search_scope", .v = .toggle_search_scope },
            .{ .k = "choose_profile", .v = .choose_profile },
            .{ .k = "new_tab_with_profile", .v = .new_tab_with_profile },
            .{ .k = "split_with_profile", .v = .split_with_profile },
            .{ .k = "new_window_with_profile", .v = .new_window_with_profile },
            .{ .k = "open_equivalent_directory", .v = .open_equivalent_directory },
            .{ .k = "inspect_environment", .v = .inspect_environment },
            .{ .k = "copy_current_directory", .v = .copy_current_directory },
            .{ .k = "copy_path_as_windows", .v = .copy_path_as_windows },
            .{ .k = "copy_path_as_wsl", .v = .copy_path_as_wsl },
            .{ .k = "copy_path_as_posix", .v = .copy_path_as_posix },
            .{ .k = "insert_path", .v = .insert_path },
            .{ .k = "open_current_directory_in_explorer", .v = .open_current_directory_in_explorer },
            .{ .k = "refresh_discovered_profiles", .v = .refresh_discovered_profiles },
            .{ .k = "open_selected_hyperlink", .v = .open_selected_hyperlink },
            .{ .k = "command_previous", .v = .command_previous },
            .{ .k = "command_next", .v = .command_next },
            .{ .k = "command_latest", .v = .command_latest },
            .{ .k = "select_command_output", .v = .select_command_output },
            .{ .k = "copy_command_output", .v = .copy_command_output },
            .{ .k = "copy_command_text", .v = .copy_command_text },
            .{ .k = "select_command_block", .v = .select_command_block },
            .{ .k = "export_command_output", .v = .export_command_output },
            .{ .k = "export_command_block", .v = .export_command_block },
            .{ .k = "compare_command_outputs", .v = .compare_command_outputs },
            .{ .k = "inspect_history_selection", .v = .inspect_history_selection },
            .{ .k = "toggle_history_bookmarks", .v = .toggle_history_bookmarks },
            .{ .k = "toggle_history_output_preview", .v = .toggle_history_output_preview },
            .{ .k = "mark_history_compare_anchor", .v = .mark_history_compare_anchor },
            .{ .k = "edit_history_bookmark_label", .v = .edit_history_bookmark_label },
            .{ .k = "bookmark_current_view", .v = .bookmark_current_view },
            .{ .k = "bookmark_current_command", .v = .bookmark_current_command },
            .{ .k = "bookmark_previous", .v = .bookmark_previous },
            .{ .k = "bookmark_next", .v = .bookmark_next },
            .{ .k = "remove_bookmark", .v = .remove_bookmark },
            .{ .k = "open_command_history", .v = .open_command_history },
            .{ .k = "save_workspace", .v = .save_workspace },
            .{ .k = "open_workspace_manager", .v = .open_workspace_manager },
            .{ .k = "toggle_inspector", .v = .toggle_inspector },
            .{ .k = "toggle_metrics", .v = .toggle_metrics },
            .{ .k = "open_action_palette", .v = .open_action_palette },
            .{ .k = "action_palette", .v = .open_action_palette },
            .{ .k = "start_capture", .v = .start_capture },
            .{ .k = "stop_capture", .v = .stop_capture },
            .{ .k = "save_capture", .v = .save_capture },
            .{ .k = "discard_capture", .v = .discard_capture },
            .{ .k = "export_metrics", .v = .export_metrics },
            .{ .k = "copy_diagnostic_report", .v = .copy_diagnostic_report },
        };
        for (map) |e| {
            if (std.ascii.eqlIgnoreCase(s, e.k)) return e.v;
        }
        return null;
    }
};

pub const MOD_CTRL: u8 = 1 << 0;
pub const MOD_SHIFT: u8 = 1 << 1;
pub const MOD_ALT: u8 = 1 << 2;
pub const MOD_SUPER: u8 = 1 << 3;

pub const KeyChord = struct {
    mods: u8 = 0,
    vk: u16 = 0,

    pub fn eql(a: KeyChord, b: KeyChord) bool {
        return a.mods == b.mods and a.vk == b.vk;
    }
};

pub const KeyBinding = struct {
    chord: KeyChord = .{},
    action: ActionId = .none,
    is_user: bool = false,
};

pub fn parseKeyName(raw: []const u8) ?u16 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return null;
    if (s.len == 1) {
        const ch = s[0];
        if (ch >= 'a' and ch <= 'z') return @as(u16, ch - 'a' + 'A');
        if (ch >= 'A' and ch <= 'Z') return @as(u16, ch);
        if (ch >= '0' and ch <= '9') return @as(u16, ch);
        return switch (ch) {
            '=', '+' => win32.VK_OEM_PLUS,
            '-' => win32.VK_OEM_MINUS,
            ',' => win32.VK_OEM_COMMA,
            '.' => win32.VK_OEM_PERIOD,
            ';' => 0xBA,
            '/' => 0xBF,
            '`' => 0xC0,
            '[' => 0xDB,
            '\\' => 0xDC,
            ']' => 0xDD,
            '\'' => 0xDE,
            else => null,
        };
    }

    const table = [_]struct { name: []const u8, vk: u16 }{
        .{ .name = "enter", .vk = win32.VK_RETURN },
        .{ .name = "return", .vk = win32.VK_RETURN },
        .{ .name = "esc", .vk = win32.VK_ESCAPE },
        .{ .name = "escape", .vk = win32.VK_ESCAPE },
        .{ .name = "tab", .vk = win32.VK_TAB },
        .{ .name = "space", .vk = win32.VK_SPACE },
        .{ .name = "backspace", .vk = win32.VK_BACK },
        .{ .name = "insert", .vk = win32.VK_INSERT },
        .{ .name = "delete", .vk = win32.VK_DELETE },
        .{ .name = "del", .vk = win32.VK_DELETE },
        .{ .name = "home", .vk = win32.VK_HOME },
        .{ .name = "end", .vk = win32.VK_END },
        .{ .name = "page_up", .vk = win32.VK_PRIOR },
        .{ .name = "pageup", .vk = win32.VK_PRIOR },
        .{ .name = "prior", .vk = win32.VK_PRIOR },
        .{ .name = "page_down", .vk = win32.VK_NEXT },
        .{ .name = "pagedown", .vk = win32.VK_NEXT },
        .{ .name = "next", .vk = win32.VK_NEXT },
        .{ .name = "up", .vk = win32.VK_UP },
        .{ .name = "down", .vk = win32.VK_DOWN },
        .{ .name = "left", .vk = win32.VK_LEFT },
        .{ .name = "right", .vk = win32.VK_RIGHT },
        .{ .name = "plus", .vk = win32.VK_OEM_PLUS },
        .{ .name = "equal", .vk = win32.VK_OEM_PLUS },
        .{ .name = "kp_add", .vk = win32.VK_ADD },
        .{ .name = "add", .vk = win32.VK_ADD },
        .{ .name = "minus", .vk = win32.VK_OEM_MINUS },
        .{ .name = "kp_subtract", .vk = win32.VK_SUBTRACT },
        .{ .name = "subtract", .vk = win32.VK_SUBTRACT },
        .{ .name = "comma", .vk = win32.VK_OEM_COMMA },
        .{ .name = "period", .vk = win32.VK_OEM_PERIOD },
        .{ .name = "slash", .vk = 0xBF },
        .{ .name = "backslash", .vk = 0xDC },
        .{ .name = "semicolon", .vk = 0xBA },
        .{ .name = "grave", .vk = 0xC0 },
        .{ .name = "backquote", .vk = 0xC0 },
        .{ .name = "numpad0", .vk = win32.VK_NUMPAD0 },
        .{ .name = "kp_0", .vk = win32.VK_NUMPAD0 },
    };
    for (table) |e| {
        if (std.ascii.eqlIgnoreCase(s, e.name)) return e.vk;
    }

    if ((s[0] == 'f' or s[0] == 'F') and s.len >= 2 and s.len <= 3) {
        const fnum = std.fmt.parseInt(u16, s[1..], 10) catch return null;
        if (fnum >= 1 and fnum <= 24) {
            return if (fnum <= 12) (win32.VK_F1 + (fnum - 1)) else (win32.VK_F13 + (fnum - 13));
        }
    }
    return null;
}

pub fn parseChord(raw: []const u8) ?KeyChord {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;

    var mods: u8 = 0;
    var vk: ?u16 = null;
    var it = std.mem.splitScalar(u8, trimmed, '+');
    var tokens: usize = 0;
    while (it.next()) |raw_tok| {
        const tok = std.mem.trim(u8, raw_tok, " \t");
        if (tok.len == 0) {
            // Handle trailing '+' such as "ctrl++"
            if (it.rest().len == 0 and vk == null) {
                vk = win32.VK_OEM_PLUS;
                tokens += 1;
                break;
            }
            return null;
        }
        tokens += 1;
        if (std.ascii.eqlIgnoreCase(tok, "ctrl") or std.ascii.eqlIgnoreCase(tok, "control")) {
            mods |= MOD_CTRL;
        } else if (std.ascii.eqlIgnoreCase(tok, "shift")) {
            mods |= MOD_SHIFT;
        } else if (std.ascii.eqlIgnoreCase(tok, "alt")) {
            mods |= MOD_ALT;
        } else if (std.ascii.eqlIgnoreCase(tok, "super") or std.ascii.eqlIgnoreCase(tok, "win") or std.ascii.eqlIgnoreCase(tok, "meta") or std.ascii.eqlIgnoreCase(tok, "kitty_mod")) {
            if (std.ascii.eqlIgnoreCase(tok, "kitty_mod")) {
                mods |= MOD_CTRL | MOD_SHIFT;
            } else {
                mods |= MOD_SUPER;
            }
        } else {
            if (vk != null) return null; // more than one primary key
            vk = parseKeyName(tok) orelse return null;
        }
    }
    if (tokens == 0 or vk == null) return null;
    return .{ .mods = mods, .vk = vk.? };
}

pub fn formatChord(chord: KeyChord, buf: []u8) []const u8 {
    var pos: usize = 0;
    const appendPart = struct {
        fn add(b: []u8, p: *usize, txt: []const u8) void {
            if (p.* + txt.len >= b.len) return;
            @memcpy(b[p.*..][0..txt.len], txt);
            p.* += txt.len;
        }
    }.add;

    if ((chord.mods & MOD_CTRL) != 0) appendPart(buf, &pos, "ctrl+");
    if ((chord.mods & MOD_SHIFT) != 0) appendPart(buf, &pos, "shift+");
    if ((chord.mods & MOD_ALT) != 0) appendPart(buf, &pos, "alt+");
    if ((chord.mods & MOD_SUPER) != 0) appendPart(buf, &pos, "super+");

    if (chord.vk >= 'A' and chord.vk <= 'Z') {
        const ch = [_]u8{@intCast(chord.vk - 'A' + 'a')};
        appendPart(buf, &pos, &ch);
    } else if (chord.vk >= '0' and chord.vk <= '9') {
        const ch = [_]u8{@intCast(chord.vk)};
        appendPart(buf, &pos, &ch);
    } else if (chord.vk >= win32.VK_F1 and chord.vk <= win32.VK_F12) {
        var fbuf: [8]u8 = undefined;
        const txt = std.fmt.bufPrint(&fbuf, "f{d}", .{chord.vk - win32.VK_F1 + 1}) catch "f?";
        appendPart(buf, &pos, txt);
    } else if (chord.vk >= win32.VK_F13 and chord.vk <= win32.VK_F24) {
        var fbuf: [8]u8 = undefined;
        const txt = std.fmt.bufPrint(&fbuf, "f{d}", .{chord.vk - win32.VK_F13 + 13}) catch "f?";
        appendPart(buf, &pos, txt);
    } else {
        const name: []const u8 = switch (chord.vk) {
            win32.VK_OEM_PLUS => "equal",
            win32.VK_OEM_MINUS => "minus",
            win32.VK_OEM_COMMA => "comma",
            win32.VK_OEM_PERIOD => "period",
            win32.VK_ADD => "add",
            win32.VK_SUBTRACT => "subtract",
            win32.VK_NUMPAD0 => "numpad0",
            win32.VK_BACK => "backspace",
            win32.VK_INSERT => "insert",
            win32.VK_DELETE => "delete",
            win32.VK_PRIOR => "page_up",
            win32.VK_NEXT => "page_down",
            win32.VK_HOME => "home",
            win32.VK_END => "end",
            win32.VK_UP => "up",
            win32.VK_DOWN => "down",
            win32.VK_LEFT => "left",
            win32.VK_RIGHT => "right",
            win32.VK_RETURN => "enter",
            win32.VK_ESCAPE => "escape",
            win32.VK_TAB => "tab",
            win32.VK_SPACE => "space",
            0xBA => "semicolon",
            0xBF => "slash",
            0xC0 => "backquote",
            0xDB => "[",
            0xDC => "backslash",
            0xDD => "]",
            else => "key",
        };
        appendPart(buf, &pos, name);
    }
    return buf[0..pos];
}

pub const default_bindings = [_]struct { chord: []const u8, action: ActionId }{
    .{ .chord = "ctrl+shift+c", .action = .copy },
    .{ .chord = "ctrl+shift+v", .action = .paste },
    .{ .chord = "ctrl+equal", .action = .font_increase },
    .{ .chord = "ctrl+add", .action = .font_increase },
    .{ .chord = "ctrl+minus", .action = .font_decrease },
    .{ .chord = "ctrl+subtract", .action = .font_decrease },
    .{ .chord = "ctrl+0", .action = .font_reset },
    .{ .chord = "ctrl+numpad0", .action = .font_reset },
    .{ .chord = "ctrl+shift+up", .action = .opacity_increase },
    .{ .chord = "ctrl+shift+down", .action = .opacity_decrease },
    .{ .chord = "ctrl+shift+0", .action = .opacity_reset },
    .{ .chord = "ctrl+shift+r", .action = .reload_config },
    .{ .chord = "ctrl+shift+z", .action = .toggle_focus_mode },
    .{ .chord = "f11", .action = .toggle_fullscreen },
    .{ .chord = "ctrl+shift+n", .action = .new_window },
    .{ .chord = "ctrl+shift+q", .action = .close_window },
    .{ .chord = "ctrl+shift+t", .action = .new_tab },
    .{ .chord = "ctrl+shift+f4", .action = .close_tab },
    .{ .chord = "ctrl+tab", .action = .next_tab },
    .{ .chord = "ctrl+shift+tab", .action = .prev_tab },
    .{ .chord = "ctrl+shift+1", .action = .select_tab_1 },
    .{ .chord = "ctrl+shift+2", .action = .select_tab_2 },
    .{ .chord = "ctrl+shift+3", .action = .select_tab_3 },
    .{ .chord = "ctrl+shift+4", .action = .select_tab_4 },
    .{ .chord = "ctrl+shift+5", .action = .select_tab_5 },
    .{ .chord = "ctrl+shift+6", .action = .select_tab_6 },
    .{ .chord = "ctrl+shift+7", .action = .select_tab_7 },
    .{ .chord = "ctrl+shift+8", .action = .select_tab_8 },
    .{ .chord = "ctrl+shift+9", .action = .select_tab_9 },
    .{ .chord = "ctrl+shift+o", .action = .split_horizontal },
    .{ .chord = "ctrl+shift+e", .action = .split_vertical },
    .{ .chord = "ctrl+shift+w", .action = .close_pane },
    .{ .chord = "alt+shift+left", .action = .focus_pane_left },
    .{ .chord = "alt+shift+right", .action = .focus_pane_right },
    .{ .chord = "alt+shift+up", .action = .focus_pane_up },
    .{ .chord = "alt+shift+down", .action = .focus_pane_down },
    .{ .chord = "ctrl+shift+m", .action = .toggle_pane_maximize },
    .{ .chord = "ctrl+shift+d", .action = .duplicate_session },
    .{ .chord = "ctrl+alt+t", .action = .rename_tab },
    .{ .chord = "ctrl+shift+b", .action = .toggle_tab_bar },
    .{ .chord = "shift+page_up", .action = .scroll_page_up },
    .{ .chord = "shift+page_down", .action = .scroll_page_down },
    .{ .chord = "shift+home", .action = .scroll_top },
    .{ .chord = "shift+end", .action = .scroll_bottom },
    .{ .chord = "ctrl+shift+f1", .action = .toggle_opaque_fallback },
    .{ .chord = "ctrl+shift+f2", .action = .cycle_backdrop },
    .{ .chord = "ctrl+shift+f5", .action = .simulate_device_loss },
    .{ .chord = "ctrl+shift+f", .action = .find },
    .{ .chord = "f3", .action = .find_next },
    .{ .chord = "shift+f3", .action = .find_previous },
    .{ .chord = "ctrl+shift+p", .action = .choose_profile },
    .{ .chord = "ctrl+shift+g", .action = .open_equivalent_directory },
    .{ .chord = "ctrl+shift+i", .action = .inspect_environment },
    .{ .chord = "ctrl+shift+l", .action = .open_selected_hyperlink },
    .{ .chord = "ctrl+alt+up", .action = .command_previous },
    .{ .chord = "ctrl+alt+down", .action = .command_next },
    .{ .chord = "ctrl+alt+home", .action = .command_latest },
    .{ .chord = "ctrl+alt+o", .action = .select_command_output },
    .{ .chord = "ctrl+alt+shift+o", .action = .copy_command_output },
    .{ .chord = "ctrl+alt+shift+c", .action = .copy_command_text },
    .{ .chord = "ctrl+alt+shift+b", .action = .select_command_block },
    .{ .chord = "ctrl+alt+shift+e", .action = .export_command_output },
    .{ .chord = "ctrl+alt+shift+l", .action = .export_command_block },
    .{ .chord = "ctrl+alt+shift+d", .action = .compare_command_outputs },
    .{ .chord = "ctrl+alt+shift+i", .action = .inspect_history_selection },
    .{ .chord = "ctrl+alt+shift+j", .action = .toggle_history_bookmarks },
    .{ .chord = "ctrl+alt+shift+p", .action = .toggle_history_output_preview },
    .{ .chord = "ctrl+alt+shift+a", .action = .mark_history_compare_anchor },
    .{ .chord = "ctrl+alt+shift+n", .action = .edit_history_bookmark_label },
    .{ .chord = "ctrl+alt+pageup", .action = .bookmark_previous },
    .{ .chord = "ctrl+alt+pagedown", .action = .bookmark_next },
    .{ .chord = "ctrl+alt+shift+m", .action = .bookmark_current_view },
    .{ .chord = "ctrl+alt+shift+k", .action = .bookmark_current_command },
    .{ .chord = "ctrl+alt+shift+backspace", .action = .remove_bookmark },
    .{ .chord = "ctrl+shift+h", .action = .open_command_history },
    .{ .chord = "ctrl+alt+shift+q", .action = .open_workspace_manager },
    .{ .chord = "ctrl+alt+shift+w", .action = .save_workspace },
    .{ .chord = "ctrl+alt+shift+f", .action = .open_action_palette },
    .{ .chord = "ctrl+alt+shift+u", .action = .toggle_inspector },
};

pub fn ghosttyModsToActionMods(mods: u16) u8 {
    // GHOSTTY_MODS_SHIFT=1, CTRL=2, ALT=4, SUPER=8
    var out: u8 = 0;
    if ((mods & 2) != 0) out |= MOD_CTRL;
    if ((mods & 1) != 0) out |= MOD_SHIFT;
    if ((mods & 4) != 0) out |= MOD_ALT;
    if ((mods & 8) != 0) out |= MOD_SUPER;
    return out;
}
