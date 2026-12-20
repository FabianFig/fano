const std = @import("std");
const schema = @import("schema.zig");
const win32 = @import("../platform/win32.zig");

pub const MAX_INCLUDE_DEPTH: usize = 8;
pub const MAX_INCLUDED_FILES: usize = 64;
pub const MAX_KITTY_FILE_BYTES: usize = 512 * 1024;

pub const ReportCategory = enum {
    imported,
    approximated,
    unsupported,
    conflicting,
    rejected,

    pub fn label(self: ReportCategory) []const u8 {
        return switch (self) {
            .imported => "Imported",
            .approximated => "Approximated",
            .unsupported => "Unsupported",
            .conflicting => "Conflicting",
            .rejected => "Rejected",
        };
    }
};

pub const ReportEntry = struct {
    category: ReportCategory,
    source_file: []u8,
    line_no: u32,
    directive: []u8,
    detail: []u8,

    pub fn deinit(self: *ReportEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.source_file);
        allocator.free(self.directive);
        allocator.free(self.detail);
    }
};

pub const DirectiveSite = struct {
    file: []u8,
    line: u32,
};

pub const ImportResult = struct {
    allocator: std.mem.Allocator,
    cfg: schema.Config,
    has_font_family: bool = false,
    has_font_fallback: bool = false,
    has_font_size: bool = false,
    has_ligatures: bool = false,
    has_cell_spacing_x: bool = false,
    has_cell_spacing_y: bool = false,
    has_foreground: bool = false,
    has_background: bool = false,
    has_sel_bg: bool = false,
    has_sel_fg: bool = false,
    has_cursor_color: bool = false,
    has_cursor_text_color: bool = false,
    has_cursor_style: bool = false,
    has_cursor_blink: bool = false,
    palette_set: [16]bool = @splat(false),
    has_opacity: bool = false,
    has_backdrop: bool = false,
    has_padding_x: bool = false,
    has_padding_y: bool = false,
    has_decorations: bool = false,
    has_scrollback: bool = false,
    has_shell: bool = false,
    has_bell: bool = false,
    audio_bell_opt: ?bool = null,
    visual_bell_dur: ?f32 = null,
    has_paste_policy: bool = false,

    files_read: usize = 0,
    had_fatal_error: bool = false,
    entries: std.ArrayList(ReportEntry) = .empty,
    seen_canonical: std.ArrayList([]u8) = .empty,
    active_stack: std.ArrayList([]u8) = .empty,
    seen_directives: std.StringHashMap(DirectiveSite),
    toml_preview: []u8 = &.{},

    pub fn init(allocator: std.mem.Allocator) ImportResult {
        return .{
            .allocator = allocator,
            .cfg = schema.Config.initDefault(),
            .seen_directives = std.StringHashMap(DirectiveSite).init(allocator),
        };
    }

    pub fn deinit(self: *ImportResult) void {
        for (self.entries.items) |*e| e.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        for (self.seen_canonical.items) |s| self.allocator.free(s);
        self.seen_canonical.deinit(self.allocator);
        self.active_stack.deinit(self.allocator);
        var it = self.seen_directives.iterator();
        while (it.next()) |kv| {
            self.allocator.free(kv.key_ptr.*);
            self.allocator.free(kv.value_ptr.file);
        }
        self.seen_directives.deinit();
        if (self.toml_preview.len > 0) self.allocator.free(self.toml_preview);
    }

    pub fn countCategory(self: *const ImportResult, cat: ReportCategory) usize {
        var n: usize = 0;
        for (self.entries.items) |e| {
            if (e.category == cat) n += 1;
        }
        return n;
    }

    fn addEntry(
        self: *ImportResult,
        cat: ReportCategory,
        file: []const u8,
        line_no: u32,
        directive: []const u8,
        detail: []const u8,
    ) void {
        const f_dup = self.allocator.dupe(u8, file) catch return;
        const d_dup = self.allocator.dupe(u8, directive) catch {
            self.allocator.free(f_dup);
            return;
        };
        const m_dup = self.allocator.dupe(u8, detail) catch {
            self.allocator.free(f_dup);
            self.allocator.free(d_dup);
            return;
        };
        self.entries.append(self.allocator, .{
            .category = cat,
            .source_file = f_dup,
            .line_no = line_no,
            .directive = d_dup,
            .detail = m_dup,
        }) catch {
            self.allocator.free(f_dup);
            self.allocator.free(d_dup);
            self.allocator.free(m_dup);
        };
    }

    fn noteDirective(self: *ImportResult, key: []const u8, file: []const u8, line_no: u32) void {
        if (self.seen_directives.get(key)) |prev| {
            var buf: [224]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "overrides earlier definition at {s}:{d}", .{ prev.file, prev.line }) catch "overrides earlier definition";
            self.addEntry(.conflicting, file, line_no, key, msg);
            self.allocator.free(prev.file);
            if (self.seen_directives.getPtr(key)) |ptr| {
                ptr.file = self.allocator.dupe(u8, file) catch @constCast("");
                ptr.line = line_no;
            }
            return;
        }
        const k_dup = self.allocator.dupe(u8, key) catch return;
        const f_dup = self.allocator.dupe(u8, file) catch {
            self.allocator.free(k_dup);
            return;
        };
        self.seen_directives.put(k_dup, .{ .file = f_dup, .line = line_no }) catch {
            self.allocator.free(k_dup);
            self.allocator.free(f_dup);
        };
    }

    pub fn formatReportAlloc(self: *const ImportResult, allocator: std.mem.Allocator) ![]u8 {
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(allocator);

        var buf: [512]u8 = undefined;
        const hdr = try std.fmt.bufPrint(&buf,
            \\Kitty Import Compatibility Report
            \\  Files processed : {d}
            \\  Imported        : {d}
            \\  Approximated    : {d}
            \\  Unsupported     : {d}
            \\  Conflicting     : {d}
            \\  Rejected        : {d}
            \\
        , .{
            self.files_read,
            self.countCategory(.imported),
            self.countCategory(.approximated),
            self.countCategory(.unsupported),
            self.countCategory(.conflicting),
            self.countCategory(.rejected),
        });
        try out.appendSlice(allocator, hdr);

        if (self.has_backdrop) {
            try out.appendSlice(allocator, "Windows note: window.backdrop=\"acrylic\" uses OS-controlled blur radius; arbitrary Kitty blur pixel radius and blurred inactive transparency are unavailable via DWM.\n");
        }
        if (self.has_decorations) {
            try out.appendSlice(allocator, "Windows note: window.decorations keeps Win32 resize borders and Snap; Linux Wayland/X11 frame behavior differs.\n");
        }

        try out.appendSlice(allocator, "\nDetails:\n");
        for (self.entries.items) |e| {
            const line = std.fmt.bufPrint(&buf, "  [{s}] {s}:{d} {s}: {s}\n", .{
                e.category.label(),
                e.source_file,
                e.line_no,
                e.directive,
                e.detail,
            }) catch continue;
            try out.appendSlice(allocator, line);
        }
        return out.toOwnedSlice(allocator);
    }
};

fn canonicalizePathLowerAlloc(allocator: std.mem.Allocator, raw_path: []const u8) ![]u8 {
    const w_in = try std.unicode.utf8ToUtf16LeAllocZ(allocator, raw_path);
    defer allocator.free(w_in);
    var w_out: [1024]u16 = undefined;
    const n = win32.GetFullPathNameW(w_in.ptr, @intCast(w_out.len), &w_out, null);
    if (n == 0 or n >= w_out.len) {
        const dup = try allocator.dupe(u8, raw_path);
        for (dup) |*c| c.* = std.ascii.toLower(c.*);
        return dup;
    }
    const utf8 = try std.unicode.utf16LeToUtf8Alloc(allocator, w_out[0..n]);
    for (utf8) |*c| c.* = std.ascii.toLower(c.*);
    return utf8;
}

fn unquoteSimple(raw: []const u8) []const u8 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len >= 2 and ((s[0] == '"' and s[s.len - 1] == '"') or (s[0] == '\'' and s[s.len - 1] == '\''))) {
        return s[1 .. s.len - 1];
    }
    return s;
}

fn parseKittyLineSplit(raw_line: []const u8) ?struct { key: []const u8, val: []const u8 } {
    const trimmed = std.mem.trim(u8, raw_line, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] == '#') return null;

    var sep_idx: ?usize = null;
    for (trimmed, 0..) |ch, i| {
        if (ch == ' ' or ch == '\t') {
            sep_idx = i;
            break;
        }
    }
    if (sep_idx) |idx| {
        const k = trimmed[0..idx];
        const v = std.mem.trim(u8, trimmed[idx + 1 ..], " \t");
        return .{ .key = k, .val = v };
    }
    return .{ .key = trimmed, .val = "" };
}

fn isKittyUnsafeOrExecutableDirective(k: []const u8, v: []const u8) ?[]const u8 {
    const blocked = [_][]const u8{
        "allow_remote_control",
        "listen_on",
        "remote_control_password",
        "startup_session",
        "watcher",
        "launch",
        "kitten",
        "exe_search_path",
    };
    for (blocked) |b| {
        if (std.ascii.eqlIgnoreCase(k, b)) return "executable/remote-control directive rejected for safety";
    }
    if (std.ascii.eqlIgnoreCase(k, "map")) {
        var it = std.mem.tokenizeAny(u8, v, " \t");
        _ = it.next();
        const act = it.next() orelse "";
        if (std.ascii.eqlIgnoreCase(act, "launch") or std.ascii.eqlIgnoreCase(act, "kitten") or std.ascii.eqlIgnoreCase(act, "remote_control") or std.ascii.eqlIgnoreCase(act, "combine")) {
            return "executable keybinding action (launch/kitten/remote_control) rejected";
        }
    }
    return null;
}

fn parseFloatTrim(s: []const u8) ?f32 {
    return std.fmt.parseFloat(f32, std.mem.trim(u8, s, " \t")) catch null;
}

fn importFileRecursive(
    res: *ImportResult,
    io: std.Io,
    path: []const u8,
    depth: usize,
    caller_file: ?[]const u8,
    caller_line: u32,
) void {
    if (depth > MAX_INCLUDE_DEPTH) {
        res.had_fatal_error = true;
        res.addEntry(.rejected, caller_file orelse path, caller_line, "include", "include depth exceeded limit (max 8)");
        return;
    }
    if (res.files_read >= MAX_INCLUDED_FILES) {
        res.had_fatal_error = true;
        res.addEntry(.rejected, caller_file orelse path, caller_line, "include", "included file count exceeded limit (max 64)");
        return;
    }

    const canon = canonicalizePathLowerAlloc(res.allocator, path) catch {
        res.had_fatal_error = true;
        return;
    };
    defer res.allocator.free(canon);

    for (res.active_stack.items) |anc| {
        if (std.mem.eql(u8, anc, canon)) {
            res.had_fatal_error = true;
            res.addEntry(.rejected, caller_file orelse path, caller_line, "include", "circular include cycle detected");
            return;
        }
    }

    const stack_item = res.allocator.dupe(u8, canon) catch return;
    res.active_stack.append(res.allocator, stack_item) catch {
        res.allocator.free(stack_item);
        return;
    };
    defer {
        _ = res.active_stack.pop();
        res.allocator.free(stack_item);
    }

    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, res.allocator, .limited(MAX_KITTY_FILE_BYTES)) catch |err| {
        res.had_fatal_error = true;
        var msg_buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "unable to open '{s}' ({s})", .{ path, @errorName(err) }) catch "unable to open file";
        res.addEntry(.unsupported, caller_file orelse path, caller_line, "include", msg);
        return;
    };
    defer res.allocator.free(bytes);
    res.files_read += 1;

    const body = if (std.mem.startsWith(u8, bytes, "\xEF\xBB\xBF")) bytes[3..] else bytes;
    const base_dir = std.fs.path.dirname(path) orelse ".";

    var lines_it = std.mem.splitScalar(u8, body, '\n');
    var line_no: u32 = 0;
    while (lines_it.next()) |raw_line| {
        line_no += 1;
        const kv = parseKittyLineSplit(raw_line) orelse continue;
        const k = kv.key;
        const v = kv.val;

        if (isKittyUnsafeOrExecutableDirective(k, v)) |reason| {
            res.addEntry(.rejected, path, line_no, k, reason);
            continue;
        }

        if (std.ascii.eqlIgnoreCase(k, "include")) {
            const rel = unquoteSimple(v);
            if (rel.len == 0) {
                res.addEntry(.unsupported, path, line_no, k, "empty include path");
                continue;
            }
            const child_path = std.fs.path.join(res.allocator, &.{ base_dir, rel }) catch continue;
            defer res.allocator.free(child_path);
            importFileRecursive(res, io, child_path, depth + 1, path, line_no);
            continue;
        }

        if (std.ascii.eqlIgnoreCase(k, "globinclude")) {
            const pattern_raw = unquoteSimple(v);
            if (std.mem.indexOfScalar(u8, pattern_raw, '*')) |star| {
                const pat_dir_part = std.fs.path.dirname(pattern_raw) orelse ".";
                const pat_file = std.fs.path.basename(pattern_raw);
                const star_in_file = std.mem.indexOfScalar(u8, pat_file, '*') orelse {
                    _ = star;
                    continue;
                };
                const prefix = pat_file[0..star_in_file];
                const suffix = pat_file[star_in_file + 1 ..];
                const dir_joined = std.fs.path.join(res.allocator, &.{ base_dir, pat_dir_part }) catch continue;
                defer res.allocator.free(dir_joined);
                var d_handle = std.Io.Dir.cwd().openDir(io, dir_joined, .{ .iterate = true }) catch {
                    res.addEntry(.unsupported, path, line_no, k, "globinclude directory missing");
                    continue;
                };
                defer d_handle.close(io);
                var it_dir = d_handle.iterate();
                while (it_dir.next(io) catch null) |ent| {
                    if (ent.kind != .file) continue;
                    if (std.mem.startsWith(u8, ent.name, prefix) and std.mem.endsWith(u8, ent.name, suffix)) {
                        const match_path = std.fs.path.join(res.allocator, &.{ dir_joined, ent.name }) catch continue;
                        defer res.allocator.free(match_path);
                        importFileRecursive(res, io, match_path, depth + 1, path, line_no);
                    }
                }
            } else {
                const child_path = std.fs.path.join(res.allocator, &.{ base_dir, pattern_raw }) catch continue;
                defer res.allocator.free(child_path);
                importFileRecursive(res, io, child_path, depth + 1, path, line_no);
            }
            continue;
        }

        if (std.ascii.eqlIgnoreCase(k, "font_family")) {
            const fam = unquoteSimple(v);
            if (fam.len > 0) {
                res.noteDirective("font_family", path, line_no);
                schema.setSlice(&res.cfg.font_family_buf, &res.cfg.font_family_len, fam);
                res.has_font_family = true;
                res.addEntry(.imported, path, line_no, k, fam);
            }
        } else if (std.ascii.eqlIgnoreCase(k, "bold_font") or
            std.ascii.eqlIgnoreCase(k, "italic_font") or
            std.ascii.eqlIgnoreCase(k, "bold_italic_font"))
        {
            res.noteDirective(k, path, line_no);
            const val = unquoteSimple(v);
            if (std.ascii.eqlIgnoreCase(val, "auto")) {
                res.addEntry(.imported, path, line_no, k, "DirectWrite resolves bold/italic family faces automatically from font.family");
            } else {
                res.addEntry(.unsupported, path, line_no, k, "explicit custom per-style font faces are not configurable; DirectWrite uses font.family");
            }
        } else if (std.ascii.eqlIgnoreCase(k, "font_size")) {
            if (parseFloatTrim(v)) |f| {
                res.noteDirective("font_size", path, line_no);
                res.cfg.font_size = std.math.clamp(f, 6.0, 48.0);
                res.cfg.base_font_size = res.cfg.font_size;
                res.has_font_size = true;
                res.addEntry(.imported, path, line_no, k, "mapped to font.size");
            } else {
                res.addEntry(.unsupported, path, line_no, k, "invalid numeric font_size");
            }
        } else if (std.ascii.eqlIgnoreCase(k, "disable_ligatures")) {
            res.noteDirective("disable_ligatures", path, line_no);
            if (std.ascii.eqlIgnoreCase(v, "never")) {
                res.cfg.enable_ligatures = true;
                res.has_ligatures = true;
                res.addEntry(.imported, path, line_no, k, "font.ligatures = true");
            } else {
                res.cfg.enable_ligatures = false;
                res.has_ligatures = true;
                res.addEntry(.approximated, path, line_no, k, "mapped to boolean font.ligatures = false (per-cursor mode not supported)");
            }
        } else if (std.ascii.eqlIgnoreCase(k, "symbol_map")) {
            var it = std.mem.tokenizeAny(u8, v, " \t");
            _ = it.next();
            const rest = std.mem.trim(u8, it.rest(), " \t\"'");
            if (rest.len > 0) {
                res.noteDirective("symbol_map", path, line_no);
                schema.setSlice(&res.cfg.font_fallback_buf, &res.cfg.font_fallback_len, rest);
                res.has_font_fallback = true;
                res.addEntry(.approximated, path, line_no, k, "mapped font family to font.fallback (codepoint ranges are ignored)");
            } else {
                res.addEntry(.unsupported, path, line_no, k, "missing fallback font family");
            }
        } else if (std.ascii.eqlIgnoreCase(k, "foreground")) {
            if (schema.parseHexColor(v)) |rgb| {
                res.noteDirective("foreground", path, line_no);
                res.cfg.foreground_color = rgb;
                res.has_foreground = true;
                res.addEntry(.imported, path, line_no, k, "colors.foreground");
            } else res.addEntry(.unsupported, path, line_no, k, "invalid color");
        } else if (std.ascii.eqlIgnoreCase(k, "background")) {
            if (schema.parseHexColor(v)) |rgb| {
                res.noteDirective("background", path, line_no);
                res.cfg.background_color = rgb;
                res.has_background = true;
                res.addEntry(.imported, path, line_no, k, "colors.background");
            } else res.addEntry(.unsupported, path, line_no, k, "invalid color");
        } else if (std.ascii.eqlIgnoreCase(k, "selection_background")) {
            if (schema.parseHexColor(v)) |rgb| {
                res.noteDirective("selection_background", path, line_no);
                res.cfg.selection_background = rgb;
                res.has_sel_bg = true;
                res.addEntry(.imported, path, line_no, k, "colors.selection_background");
            } else res.addEntry(.unsupported, path, line_no, k, "invalid color");
        } else if (std.ascii.eqlIgnoreCase(k, "selection_foreground")) {
            if (std.ascii.eqlIgnoreCase(v, "none")) {
                res.noteDirective("selection_foreground", path, line_no);
                res.cfg.selection_foreground = null;
                res.has_sel_fg = false;
                res.addEntry(.imported, path, line_no, k, "colors.selection_foreground cleared");
            } else if (schema.parseHexColor(v)) |rgb| {
                res.noteDirective("selection_foreground", path, line_no);
                res.cfg.selection_foreground = rgb;
                res.has_sel_fg = true;
                res.addEntry(.imported, path, line_no, k, "colors.selection_foreground");
            } else res.addEntry(.unsupported, path, line_no, k, "invalid color");
        } else if (std.ascii.eqlIgnoreCase(k, "cursor")) {
            if (schema.parseHexColor(v)) |rgb| {
                res.noteDirective("cursor", path, line_no);
                res.cfg.cursor_color = rgb;
                res.has_cursor_color = true;
                res.addEntry(.imported, path, line_no, k, "cursor.color");
            } else res.addEntry(.unsupported, path, line_no, k, "invalid color");
        } else if (std.ascii.eqlIgnoreCase(k, "cursor_text_color")) {
            if (std.ascii.eqlIgnoreCase(v, "background")) {
                res.noteDirective("cursor_text_color", path, line_no);
                res.cfg.cursor_text_color = null;
                res.addEntry(.imported, path, line_no, k, "defaults to background color");
            } else if (schema.parseHexColor(v)) |rgb| {
                res.noteDirective("cursor_text_color", path, line_no);
                res.cfg.cursor_text_color = rgb;
                res.has_cursor_text_color = true;
                res.addEntry(.imported, path, line_no, k, "cursor.text_color");
            } else res.addEntry(.unsupported, path, line_no, k, "invalid color");
        } else if (std.ascii.eqlIgnoreCase(k, "cursor_shape")) {
            if (schema.CursorStyle.fromString(v)) |cs| {
                res.noteDirective("cursor_shape", path, line_no);
                res.cfg.cursor_style = cs;
                res.has_cursor_style = true;
                res.addEntry(.imported, path, line_no, k, "cursor.style");
            } else res.addEntry(.unsupported, path, line_no, k, "unsupported cursor_shape");
        } else if (std.ascii.eqlIgnoreCase(k, "cursor_blink_interval")) {
            if (parseFloatTrim(v)) |f| {
                res.noteDirective("cursor_blink_interval", path, line_no);
                res.cfg.cursor_blink = (f > 0.0);
                res.has_cursor_blink = true;
                res.addEntry(.approximated, path, line_no, k, "mapped to boolean cursor.blink (uses 530ms Windows interval)");
            } else res.addEntry(.unsupported, path, line_no, k, "invalid numeric cursor_blink_interval");
        } else if (std.ascii.startsWithIgnoreCase(k, "color") and k.len > 5) {
            const c_idx = std.fmt.parseInt(u16, k[5..], 10) catch 999;
            if (c_idx < 16) {
                if (schema.parseHexColor(v)) |rgb| {
                    res.noteDirective(k, path, line_no);
                    res.cfg.palette[c_idx] = rgb;
                    res.palette_set[c_idx] = true;
                    res.addEntry(.imported, path, line_no, k, "colors.palette entry");
                } else res.addEntry(.unsupported, path, line_no, k, "invalid hex color");
            } else {
                res.addEntry(.unsupported, path, line_no, k, "custom palette indices > 15 are not exposed in colors.palette");
            }
        } else if (std.ascii.eqlIgnoreCase(k, "background_opacity")) {
            if (parseFloatTrim(v)) |f| {
                res.noteDirective("background_opacity", path, line_no);
                res.cfg.background_opacity = std.math.clamp(f, 0.05, 1.0);
                res.cfg.base_background_opacity = res.cfg.background_opacity;
                res.has_opacity = true;
                res.addEntry(.imported, path, line_no, k, "window.background_opacity");
            } else res.addEntry(.unsupported, path, line_no, k, "invalid numeric background_opacity");
        } else if (std.ascii.eqlIgnoreCase(k, "dynamic_background_opacity")) {
            res.noteDirective("dynamic_background_opacity", path, line_no);
            if (std.ascii.eqlIgnoreCase(v, "yes") or std.ascii.eqlIgnoreCase(v, "true")) {
                res.addEntry(.approximated, path, line_no, k, "runtime opacity adjustment is built in (ctrl+shift+up/down/0); no toggle field needed");
            } else if (std.ascii.eqlIgnoreCase(v, "no") or std.ascii.eqlIgnoreCase(v, "false")) {
                res.addEntry(.approximated, path, line_no, k, "runtime opacity shortcuts remain enabled unless unbound in [keybindings]");
            } else {
                res.addEntry(.unsupported, path, line_no, k, "invalid dynamic_background_opacity value");
            }
        } else if (std.ascii.eqlIgnoreCase(k, "background_blur")) {
            const blur_v = std.fmt.parseInt(i32, v, 10) catch 0;
            res.noteDirective("background_blur", path, line_no);
            res.cfg.backdrop_mode = if (blur_v > 0) .acrylic else .none;
            res.cfg.opaque_fallback = false;
            res.has_backdrop = true;
            res.addEntry(.approximated, path, line_no, k, "mapped to window.backdrop = \"acrylic\" (Windows 11 DWM blur radius is OS-controlled)");
        } else if (std.ascii.eqlIgnoreCase(k, "window_padding_width")) {
            res.noteDirective("window_padding_width", path, line_no);
            var it = std.mem.tokenizeAny(u8, v, " \t");
            var vals: [4]i32 = @splat(0);
            var cnt: usize = 0;
            while (it.next()) |tok| {
                if (cnt >= 4) break;
                const pf = std.fmt.parseFloat(f32, tok) catch 0;
                vals[cnt] = std.math.clamp(@as(i32, @intFromFloat(@round(pf))), 0, 64);
                cnt += 1;
            }
            if (cnt == 1) {
                res.cfg.padding_x = vals[0];
                res.cfg.padding_y = vals[0];
                res.has_padding_x = true;
                res.has_padding_y = true;
                res.addEntry(.imported, path, line_no, k, "window.padding_x and window.padding_y");
            } else if (cnt == 2) {
                res.cfg.padding_y = vals[0];
                res.cfg.padding_x = vals[1];
                res.has_padding_x = true;
                res.has_padding_y = true;
                res.addEntry(.imported, path, line_no, k, "window.padding_y / window.padding_x");
            } else if (cnt >= 3) {
                res.cfg.padding_y = @divTrunc(vals[0] + vals[2], 2);
                res.cfg.padding_x = @divTrunc(vals[1] + (if (cnt == 4) vals[3] else vals[1]), 2);
                res.has_padding_x = true;
                res.has_padding_y = true;
                res.addEntry(.approximated, path, line_no, k, "4-sided asymmetric padding collapsed to symmetric padding_x / padding_y");
            } else {
                res.addEntry(.unsupported, path, line_no, k, "invalid window_padding_width");
            }
        } else if (std.ascii.eqlIgnoreCase(k, "adjust_line_height")) {
            res.noteDirective("adjust_line_height", path, line_no);
            if (std.mem.endsWith(u8, v, "%")) {
                const pct = parseFloatTrim(v[0 .. v.len - 1]) orelse 100.0;
                res.cfg.cell_spacing_y = std.math.clamp(@as(i32, @intFromFloat(@round((pct - 100.0) * 0.18))), -4, 24);
                res.has_cell_spacing_y = true;
                res.addEntry(.approximated, path, line_no, k, "percentage converted approx to pixel font.cell_spacing_y");
            } else if (std.fmt.parseInt(i32, v, 10)) |px| {
                res.cfg.cell_spacing_y = std.math.clamp(px, -4, 24);
                res.has_cell_spacing_y = true;
                res.addEntry(.imported, path, line_no, k, "font.cell_spacing_y");
            } else |_| res.addEntry(.unsupported, path, line_no, k, "invalid adjust_line_height");
        } else if (std.ascii.eqlIgnoreCase(k, "adjust_column_width")) {
            res.noteDirective("adjust_column_width", path, line_no);
            if (std.mem.endsWith(u8, v, "%")) {
                const pct = parseFloatTrim(v[0 .. v.len - 1]) orelse 100.0;
                res.cfg.cell_spacing_x = std.math.clamp(@as(i32, @intFromFloat(@round((pct - 100.0) * 0.10))), -4, 16);
                res.has_cell_spacing_x = true;
                res.addEntry(.approximated, path, line_no, k, "percentage converted approx to pixel font.cell_spacing_x");
            } else if (std.fmt.parseInt(i32, v, 10)) |px| {
                res.cfg.cell_spacing_x = std.math.clamp(px, -4, 16);
                res.has_cell_spacing_x = true;
                res.addEntry(.imported, path, line_no, k, "font.cell_spacing_x");
            } else |_| res.addEntry(.unsupported, path, line_no, k, "invalid adjust_column_width");
        } else if (std.ascii.eqlIgnoreCase(k, "scrollback_lines")) {
            if (std.fmt.parseInt(i64, v, 10)) |sl| {
                res.noteDirective("scrollback_lines", path, line_no);
                res.cfg.scrollback_lines = @intCast(std.math.clamp(sl, 0, 100000));
                res.has_scrollback = true;
                res.addEntry(.imported, path, line_no, k, "terminal.scrollback_lines");
            } else |_| res.addEntry(.unsupported, path, line_no, k, "invalid integer scrollback_lines");
        } else if (std.ascii.eqlIgnoreCase(k, "shell")) {
            const sh = unquoteSimple(v);
            if (sh.len > 0 and !std.mem.eql(u8, sh, ".")) {
                res.noteDirective("shell", path, line_no);
                schema.setSlice(&res.cfg.shell_override_buf, &res.cfg.shell_override_len, sh);
                res.has_shell = true;
                res.addEntry(.imported, path, line_no, k, sh);
            }
        } else if (std.ascii.eqlIgnoreCase(k, "hide_window_decorations")) {
            res.noteDirective("hide_window_decorations", path, line_no);
            res.has_decorations = true;
            if (std.ascii.eqlIgnoreCase(v, "yes") or std.ascii.eqlIgnoreCase(v, "titlebar-only") or std.ascii.eqlIgnoreCase(v, "titlebar-and-corners")) {
                res.cfg.decorations = .none;
                res.addEntry(.approximated, path, line_no, k, "mapped to window.decorations = \"none\" (keeps Win32 resize borders and Snap)");
            } else {
                res.cfg.decorations = .minimal;
                res.addEntry(.approximated, path, line_no, k, "mapped to window.decorations = \"minimal\"");
            }
        } else if (std.ascii.eqlIgnoreCase(k, "enable_audio_bell")) {
            res.noteDirective("enable_audio_bell", path, line_no);
            res.has_bell = true;
            if (std.ascii.eqlIgnoreCase(v, "yes") or std.ascii.eqlIgnoreCase(v, "true")) {
                res.audio_bell_opt = true;
                res.addEntry(.imported, path, line_no, k, "bell.mode = \"system\"");
            } else if (std.ascii.eqlIgnoreCase(v, "no") or std.ascii.eqlIgnoreCase(v, "false")) {
                res.audio_bell_opt = false;
                res.addEntry(.imported, path, line_no, k, "audio bell disabled (bell.mode resolves to \"none\" unless visual_bell_duration > 0)");
            } else {
                res.addEntry(.unsupported, path, line_no, k, "invalid enable_audio_bell value");
            }
        } else if (std.ascii.eqlIgnoreCase(k, "visual_bell_duration")) {
            res.noteDirective("visual_bell_duration", path, line_no);
            res.has_bell = true;
            if (parseFloatTrim(v)) |sec| {
                res.visual_bell_dur = sec;
                if (sec > 0.0) {
                    res.cfg.bell_duration_ms = std.math.clamp(@as(u32, @intFromFloat(@round(sec * 1000.0))), 20, 1000);
                    res.addEntry(.imported, path, line_no, k, "bell.mode = \"visual\"");
                } else {
                    res.addEntry(.imported, path, line_no, k, "visual bell disabled");
                }
            } else res.addEntry(.unsupported, path, line_no, k, "invalid visual_bell_duration");
        } else if (std.ascii.eqlIgnoreCase(k, "paste_actions")) {
            res.noteDirective("paste_actions", path, line_no);
            res.has_paste_policy = true;
            if (std.mem.indexOf(u8, v, "confirm") != null or std.mem.indexOf(u8, v, "filter") != null) {
                res.cfg.paste_policy = .warn_multiline;
                res.cfg.confirm_unsafe_paste = true;
                res.addEntry(.approximated, path, line_no, k, "mapped to security.paste_policy = \"warn_multiline\", confirm_unsafe_paste = true");
            } else {
                res.cfg.paste_policy = .allow;
                res.cfg.confirm_unsafe_paste = false;
                res.addEntry(.imported, path, line_no, k, "security.paste_policy = \"allow\", confirm_unsafe_paste = false (disables paste prompt; app default remains warn_control)");
            }
        } else if (std.ascii.eqlIgnoreCase(k, "map")) {
            var it = std.mem.tokenizeAny(u8, v, " \t");
            const chord_str = it.next() orelse {
                res.addEntry(.unsupported, path, line_no, k, "missing key chord in map");
                continue;
            };
            const act_raw = std.mem.trim(u8, it.rest(), " \t");
            const chord = schema.actions.parseChord(chord_str) orelse {
                res.addEntry(.unsupported, path, line_no, k, "unsupported key chord syntax");
                continue;
            };
            var mapped_act: ?schema.actions.ActionId = null;
            var act_it = std.mem.tokenizeAny(u8, act_raw, " \t");
            const act_head = act_it.next() orelse "";
            if (std.ascii.eqlIgnoreCase(act_head, "copy_to_clipboard")) {
                mapped_act = .copy;
            } else if (std.ascii.eqlIgnoreCase(act_head, "paste_from_clipboard")) {
                mapped_act = .paste;
            } else if (std.ascii.eqlIgnoreCase(act_head, "load_config_file")) {
                mapped_act = .reload_config;
            } else if (std.ascii.eqlIgnoreCase(act_head, "scroll_page_up")) {
                mapped_act = .scroll_page_up;
            } else if (std.ascii.eqlIgnoreCase(act_head, "scroll_page_down")) {
                mapped_act = .scroll_page_down;
            } else if (std.ascii.eqlIgnoreCase(act_head, "scroll_home")) {
                mapped_act = .scroll_top;
            } else if (std.ascii.eqlIgnoreCase(act_head, "scroll_end")) {
                mapped_act = .scroll_bottom;
            } else if (std.ascii.eqlIgnoreCase(act_head, "new_os_window")) {
                mapped_act = .new_window;
            } else if (std.ascii.eqlIgnoreCase(act_head, "close_os_window")) {
                mapped_act = .close_window;
            } else if (std.ascii.eqlIgnoreCase(act_head, "new_tab")) {
                mapped_act = .new_tab;
            } else if (std.ascii.eqlIgnoreCase(act_head, "close_tab")) {
                mapped_act = .close_tab;
            } else if (std.ascii.eqlIgnoreCase(act_head, "next_tab")) {
                mapped_act = .next_tab;
            } else if (std.ascii.eqlIgnoreCase(act_head, "previous_tab")) {
                mapped_act = .prev_tab;
            } else if (std.ascii.eqlIgnoreCase(act_head, "close_window")) {
                mapped_act = .close_pane;
            } else if (std.ascii.eqlIgnoreCase(act_head, "toggle_fullscreen")) {
                mapped_act = .toggle_fullscreen;
            } else if (std.ascii.eqlIgnoreCase(act_head, "no_op")) {
                mapped_act = .none;
            } else if (std.ascii.eqlIgnoreCase(act_head, "change_font_size")) {
                _ = act_it.next(); // "all" or "current"
                const amt = act_it.next() orelse "0";
                if (std.mem.startsWith(u8, amt, "+")) {
                    mapped_act = .font_increase;
                } else if (std.mem.startsWith(u8, amt, "-")) {
                    mapped_act = .font_decrease;
                } else if (std.mem.eql(u8, amt, "0")) {
                    mapped_act = .font_reset;
                }
            } else if (std.ascii.eqlIgnoreCase(act_head, "set_background_opacity")) {
                const amt = act_it.next() orelse "";
                if (std.mem.startsWith(u8, amt, "+")) {
                    mapped_act = .opacity_increase;
                } else if (std.mem.startsWith(u8, amt, "-")) {
                    mapped_act = .opacity_decrease;
                } else if (std.ascii.eqlIgnoreCase(amt, "default")) {
                    mapped_act = .opacity_reset;
                }
            }

            if (mapped_act) |act| {
                var cbuf: [64]u8 = undefined;
                const cnorm = schema.actions.formatChord(chord, &cbuf);
                switch (res.cfg.upsertKeyBinding(chord, act, true)) {
                    .conflict => res.addEntry(.conflicting, path, line_no, "map", "duplicate key chord overrides earlier map"),
                    .added, .replaced_default => {
                        var msg_buf: [160]u8 = undefined;
                        const msg = std.fmt.bufPrint(&msg_buf, "{s} -> {s}", .{ cnorm, act.toString() }) catch "mapped";
                        res.addEntry(.imported, path, line_no, "map", msg);
                    },
                    .capacity_full => res.addEntry(.unsupported, path, line_no, "map", "keybinding capacity reached"),
                }
            } else {
                res.addEntry(.unsupported, path, line_no, "map", act_raw);
            }
        } else {
            res.addEntry(.unsupported, path, line_no, k, "unsupported or platform-specific Kitty directive");
        }
    }
}

fn formatHexRgb(rgb: schema.Rgb, buf: *[8]u8) []const u8 {
    return std.fmt.bufPrint(buf, "#{X:0>2}{X:0>2}{X:0>2}", .{ rgb.r, rgb.g, rgb.b }) catch "#000000";
}

fn appendEscapedTomlStr(out: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |ch| {
        switch (ch) {
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '"' => try out.appendSlice(allocator, "\\\""),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => try out.append(allocator, ch),
        }
    }
    try out.append(allocator, '"');
}

pub fn renderTomlAlloc(res: *const ImportResult, allocator: std.mem.Allocator) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    var line_buf: [512]u8 = undefined;
    var h1: [8]u8 = undefined;

    try out.appendSlice(allocator, "# Generated by terminal --import-kitty (static read-only migration)\n\n");
    if (res.has_shell) {
        try out.appendSlice(allocator, "shell = ");
        try appendEscapedTomlStr(&out, allocator, res.cfg.shell_override_buf[0..res.cfg.shell_override_len]);
        try out.append(allocator, '\n');
    }

    if (res.has_scrollback) {
        try out.appendSlice(allocator, "\n[terminal]\n");
        const s = try std.fmt.bufPrint(&line_buf, "scrollback_lines = {d}\n", .{res.cfg.scrollback_lines});
        try out.appendSlice(allocator, s);
    }

    if (res.has_opacity or res.has_backdrop or res.has_padding_x or res.has_padding_y or res.has_decorations) {
        try out.appendSlice(allocator, "\n[window]\n");
        if (res.has_backdrop) {
            const s = try std.fmt.bufPrint(&line_buf, "backdrop = \"{s}\"\n", .{res.cfg.backdrop_mode.toString()});
            try out.appendSlice(allocator, s);
        }
        if (res.has_opacity) {
            const s = try std.fmt.bufPrint(&line_buf, "background_opacity = {d:.2}\n", .{res.cfg.background_opacity});
            try out.appendSlice(allocator, s);
        }
        if (res.has_padding_x) {
            const s = try std.fmt.bufPrint(&line_buf, "padding_x = {d}\n", .{res.cfg.padding_x});
            try out.appendSlice(allocator, s);
        }
        if (res.has_padding_y) {
            const s = try std.fmt.bufPrint(&line_buf, "padding_y = {d}\n", .{res.cfg.padding_y});
            try out.appendSlice(allocator, s);
        }
        if (res.has_decorations) {
            const s = try std.fmt.bufPrint(&line_buf, "decorations = \"{s}\"\n", .{res.cfg.decorations.toString()});
            try out.appendSlice(allocator, s);
        }
    }

    if (res.has_font_family or res.has_font_fallback or res.has_font_size or res.has_ligatures or res.has_cell_spacing_x or res.has_cell_spacing_y) {
        try out.appendSlice(allocator, "\n[font]\n");
        if (res.has_font_family) {
            try out.appendSlice(allocator, "family = ");
            try appendEscapedTomlStr(&out, allocator, res.cfg.fontFamily());
            try out.append(allocator, '\n');
        }
        if (res.has_font_fallback) {
            if (res.cfg.fontFallback()) |fb| {
                try out.appendSlice(allocator, "fallback = ");
                try appendEscapedTomlStr(&out, allocator, fb);
                try out.append(allocator, '\n');
            }
        }
        if (res.has_font_size) {
            const s = try std.fmt.bufPrint(&line_buf, "size = {d:.1}\n", .{res.cfg.font_size});
            try out.appendSlice(allocator, s);
        }
        if (res.has_ligatures) {
            const s = try std.fmt.bufPrint(&line_buf, "ligatures = {any}\n", .{res.cfg.enable_ligatures});
            try out.appendSlice(allocator, s);
        }
        if (res.has_cell_spacing_x) {
            const s = try std.fmt.bufPrint(&line_buf, "cell_spacing_x = {d}\n", .{res.cfg.cell_spacing_x});
            try out.appendSlice(allocator, s);
        }
        if (res.has_cell_spacing_y) {
            const s = try std.fmt.bufPrint(&line_buf, "cell_spacing_y = {d}\n", .{res.cfg.cell_spacing_y});
            try out.appendSlice(allocator, s);
        }
    }

    if (res.has_cursor_style or res.has_cursor_blink or res.has_cursor_color or res.has_cursor_text_color) {
        try out.appendSlice(allocator, "\n[cursor]\n");
        if (res.has_cursor_style) {
            const s = try std.fmt.bufPrint(&line_buf, "style = \"{s}\"\n", .{res.cfg.cursor_style.toString()});
            try out.appendSlice(allocator, s);
        }
        if (res.has_cursor_blink) {
            const s = try std.fmt.bufPrint(&line_buf, "blink = {any}\n", .{res.cfg.cursor_blink});
            try out.appendSlice(allocator, s);
        }
        if (res.has_cursor_color) {
            const s = try std.fmt.bufPrint(&line_buf, "color = \"{s}\"\n", .{formatHexRgb(res.cfg.cursor_color, &h1)});
            try out.appendSlice(allocator, s);
        }
        if (res.has_cursor_text_color) {
            if (res.cfg.cursor_text_color) |tc| {
                const s = try std.fmt.bufPrint(&line_buf, "text_color = \"{s}\"\n", .{formatHexRgb(tc, &h1)});
                try out.appendSlice(allocator, s);
            }
        }
    }

    if (res.has_bell) {
        try out.appendSlice(allocator, "\n[bell]\n");
        const s = try std.fmt.bufPrint(&line_buf, "mode = \"{s}\"\nduration_ms = {d}\n", .{ res.cfg.bell_mode.toString(), res.cfg.bell_duration_ms });
        try out.appendSlice(allocator, s);
    }

    if (res.has_paste_policy) {
        try out.appendSlice(allocator, "\n[security]\n");
        const s = try std.fmt.bufPrint(&line_buf, "paste_policy = \"{s}\"\nconfirm_unsafe_paste = {any}\n", .{ res.cfg.paste_policy.toString(), res.cfg.confirm_unsafe_paste });
        try out.appendSlice(allocator, s);
    }

    var any_pal = false;
    for (res.palette_set) |p| {
        if (p) {
            any_pal = true;
            break;
        }
    }
    if (res.has_foreground or res.has_background or res.has_sel_bg or res.has_sel_fg or any_pal) {
        try out.appendSlice(allocator, "\n[colors]\n");
        if (res.has_foreground) {
            const s = try std.fmt.bufPrint(&line_buf, "foreground = \"{s}\"\n", .{formatHexRgb(res.cfg.foreground_color, &h1)});
            try out.appendSlice(allocator, s);
        }
        if (res.has_background) {
            const s = try std.fmt.bufPrint(&line_buf, "background = \"{s}\"\n", .{formatHexRgb(res.cfg.background_color, &h1)});
            try out.appendSlice(allocator, s);
        }
        if (res.has_sel_bg) {
            const s = try std.fmt.bufPrint(&line_buf, "selection_background = \"{s}\"\n", .{formatHexRgb(res.cfg.selection_background, &h1)});
            try out.appendSlice(allocator, s);
        }
        if (res.has_sel_fg) {
            if (res.cfg.selection_foreground) |sf| {
                const s = try std.fmt.bufPrint(&line_buf, "selection_foreground = \"{s}\"\n", .{formatHexRgb(sf, &h1)});
                try out.appendSlice(allocator, s);
            }
        }
        if (any_pal) {
            try out.appendSlice(allocator, "palette = [\n  ");
            for (0..16) |pi| {
                const sep = if (pi == 15) "\n" else if (pi % 4 == 3) ",\n  " else ", ";
                const s = try std.fmt.bufPrint(&line_buf, "\"{s}\"{s}", .{ formatHexRgb(res.cfg.palette[pi], &h1), sep });
                try out.appendSlice(allocator, s);
            }
            try out.appendSlice(allocator, "]\n");
        }
    }

    var any_user_bind = false;
    for (res.cfg.key_bindings[0..res.cfg.key_binding_count]) |b| {
        if (b.is_user) {
            any_user_bind = true;
            break;
        }
    }
    if (any_user_bind) {
        try out.appendSlice(allocator, "\n[keybindings]\n");
        for (res.cfg.key_bindings[0..res.cfg.key_binding_count]) |b| {
            if (!b.is_user) continue;
            var cbuf: [64]u8 = undefined;
            const cstr = schema.actions.formatChord(b.chord, &cbuf);
            const s = try std.fmt.bufPrint(&line_buf, "\"{s}\" = \"{s}\"\n", .{ cstr, b.action.toString() });
            try out.appendSlice(allocator, s);
        }
    }

    return out.toOwnedSlice(allocator);
}

pub fn importKittyConfig(allocator: std.mem.Allocator, io: std.Io, entry_path: []const u8) !ImportResult {
    var res = ImportResult.init(allocator);
    errdefer res.deinit();
    importFileRecursive(&res, io, entry_path, 0, null, 0);
    if (res.has_bell) {
        if (res.audio_bell_opt == true) {
            res.cfg.bell_mode = .system;
        } else if (res.visual_bell_dur != null and res.visual_bell_dur.? > 0.0) {
            res.cfg.bell_mode = .visual;
        } else if (res.audio_bell_opt == false or (res.visual_bell_dur != null and res.visual_bell_dur.? <= 0.0)) {
            res.cfg.bell_mode = .none;
        }
    }
    res.toml_preview = try renderTomlAlloc(&res, allocator);
    return res;
}
