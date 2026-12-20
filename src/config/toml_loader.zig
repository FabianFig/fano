const std = @import("std");
const schema = @import("schema.zig");
const win32 = @import("../platform/win32.zig");
const c = @import("tomlc17");

fn datumKeySlice(tab: c.toml_datum_t, idx: usize) []const u8 {
    const ptr = tab.u.tab.key[idx];
    const klen: usize = @intCast(@max(0, tab.u.tab.len[idx]));
    return ptr[0..klen];
}

fn datumStrSlice(d: c.toml_datum_t) ?[]const u8 {
    if (d.type != c.TOML_STRING) return null;
    if (d.u.str.ptr == null) return "";
    const slen: usize = @intCast(@max(0, d.u.str.len));
    return d.u.str.ptr[0..slen];
}

fn datumAsFloat(d: c.toml_datum_t) ?f64 {
    return switch (d.type) {
        c.TOML_FP64 => d.u.fp64,
        c.TOML_INT64 => @floatFromInt(d.u.int64),
        else => null,
    };
}

fn addFmtDiag(
    diag: *schema.DiagnosticReport,
    sev: schema.DiagSeverity,
    d: c.toml_datum_t,
    comptime fmt: []const u8,
    args: anytype,
) void {
    var buf: [224]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch "configuration error";
    const line: u32 = @intCast(@max(0, d.lineno));
    const col: u32 = @intCast(@max(0, d.colno));
    diag.add(sev, line, col, msg);
}

pub fn parseTomlIntoConfig(
    source_name: [*:0]const u8,
    toml_bytes: []const u8,
    cfg: *schema.Config,
    diag: *schema.DiagnosticReport,
) void {
    const body = if (std.mem.startsWith(u8, toml_bytes, "\xEF\xBB\xBF")) toml_bytes[3..] else toml_bytes;
    if (body.len > std.math.maxInt(c_int)) {
        diag.syntax_ok = false;
        diag.add(.err, 0, 0, "configuration file exceeds supported size");
        return;
    }

    var opt = c.toml_default_option();
    opt.check_utf8 = true;
    c.toml_set_option(opt);

    const res = c.toml_parse_named(body.ptr, @intCast(body.len), source_name);
    defer c.toml_free(res);

    if (!res.ok) {
        diag.syntax_ok = false;
        const msg = std.mem.sliceTo(&res.errmsg, 0);
        diag.add(.err, 0, 0, if (msg.len > 0) msg else "TOML syntax error");
        return;
    }

    var draft = cfg.*;
    const root = res.toptab;
    if (root.type != c.TOML_TABLE) {
        diag.syntax_ok = false;
        diag.add(.err, 1, 1, "root TOML document must be a table");
        return;
    }

    const n_root: usize = @intCast(@max(0, root.u.tab.size));

    // Pass 1: parse [themes] and theme selector first so explicit [colors]/[cursor] override named themes regardless of key ordering
    var selected_theme: ?[]const u8 = null;
    var selected_theme_datum: c.toml_datum_t = .{ .type = c.TOML_UNKNOWN };
    for (0..n_root) |i| {
        const k = datumKeySlice(root, i);
        const v = root.u.tab.value[i];
        if (std.mem.eql(u8, k, "themes")) {
            parseThemesSection(v, &draft, diag);
        } else if (std.mem.eql(u8, k, "theme")) {
            if (datumStrSlice(v)) |s| {
                selected_theme = s;
                selected_theme_datum = v;
            } else {
                addFmtDiag(diag, .err, v, "theme must be a string", .{});
            }
        }
    }
    if (selected_theme) |t_name| {
        if (t_name.len > 0) {
            if (!draft.applyThemeByName(t_name)) {
                addFmtDiag(diag, .err, selected_theme_datum, "unknown theme '{s}'", .{t_name});
            }
        }
    }

    for (0..n_root) |i| {
        const k = datumKeySlice(root, i);
        const v = root.u.tab.value[i];

        if (schema.isUnsafeExecutableKey(k)) {
            addFmtDiag(diag, .err, v, "unsafe executable directive '{s}' rejected by configuration trust policy", .{k});
            continue;
        }
        if (std.mem.eql(u8, k, "themes") or std.mem.eql(u8, k, "theme")) {
            continue;
        } else if (std.mem.eql(u8, k, "default_profile")) {
            if (datumStrSlice(v)) |s| {
                if (s.len > 0) {
                    schema.setSlice(&draft.default_profile_buf, &draft.default_profile_len, s);
                } else {
                    addFmtDiag(diag, .err, v, "default_profile cannot be empty", .{});
                }
            } else {
                addFmtDiag(diag, .err, v, "default_profile must be a string", .{});
            }
        } else if (std.mem.eql(u8, k, "shell")) {
            if (datumStrSlice(v)) |s| {
                schema.setSlice(&draft.shell_override_buf, &draft.shell_override_len, s);
            } else {
                addFmtDiag(diag, .err, v, "shell must be a string", .{});
            }
        } else if (std.mem.eql(u8, k, "shell_args")) {
            if (datumStrSlice(v)) |s| {
                schema.setSlice(&draft.shell_args_override_buf, &draft.shell_args_override_len, s);
                draft.has_shell_args_override = true;
            } else {
                addFmtDiag(diag, .err, v, "shell_args must be a string", .{});
            }
        } else if (std.mem.eql(u8, k, "working_directory")) {
            if (datumStrSlice(v)) |s| {
                schema.setSlice(&draft.working_directory_buf, &draft.working_directory_len, s);
            } else {
                addFmtDiag(diag, .err, v, "working_directory must be a string", .{});
            }
        } else if (std.mem.eql(u8, k, "input")) {
            parseInputSection(v, &draft, diag);
        } else if (std.mem.eql(u8, k, "terminal")) {
            parseTerminalSection(v, &draft, diag);
        } else if (std.mem.eql(u8, k, "graphics")) {
            parseGraphicsSection(v, &draft, diag);
        } else if (std.mem.eql(u8, k, "shell_integration")) {
            parseShellIntegrationSection(v, &draft, diag);
        } else if (std.mem.eql(u8, k, "window")) {
            parseWindowSection(v, &draft, diag);
        } else if (std.mem.eql(u8, k, "font")) {
            parseFontSection(v, &draft, diag);
        } else if (std.mem.eql(u8, k, "cursor")) {
            parseCursorSection(v, &draft, diag);
        } else if (std.mem.eql(u8, k, "colors")) {
            parseColorsSection(v, &draft, diag);
        } else if (std.mem.eql(u8, k, "bell")) {
            parseBellSection(v, &draft, diag);
        } else if (std.mem.eql(u8, k, "security")) {
            parseSecuritySection(v, &draft, diag);
        } else if (std.mem.eql(u8, k, "tabs")) {
            parseTabsSection(v, &draft, diag);
        } else if (std.mem.eql(u8, k, "panes")) {
            parsePanesSection(v, &draft, diag);
        } else if (std.mem.eql(u8, k, "sessions")) {
            parseSessionsSection(v, &draft, diag);
        } else if (std.mem.eql(u8, k, "search")) {
            parseSearchSection(v, &draft, diag);
        } else if (std.mem.eql(u8, k, "interoperability")) {
            parseInteroperabilitySection(v, &draft, diag);
        } else if (std.mem.eql(u8, k, "desktop")) {
            parseDesktopSection(v, &draft, diag);
        } else if (std.mem.eql(u8, k, "keybindings")) {
            parseKeybindingsSection(v, &draft, diag);
        } else if (std.mem.eql(u8, k, "env")) {
            parseEnvSection(v, &draft.env, &draft.env_count, diag);
        } else if (std.mem.eql(u8, k, "profiles")) {
            parseProfilesSection(v, &draft, diag);
        } else {
            addFmtDiag(diag, .warning, v, "unknown top-level key '{s}' ignored", .{k});
        }
    }

    draft.base_font_size = draft.font_size;
    draft.base_background_opacity = draft.background_opacity;

    // Apply validated fields cleanly only when zero syntax/validation errors occurred;
    // when errors are present in a draft reload, caller retains prior valid config or valid defaults.
    cfg.* = draft;
}

fn parseShellIntegrationSection(tab: c.toml_datum_t, draft: *schema.Config, diag: *schema.DiagnosticReport) void {
    if (tab.type != c.TOML_TABLE) {
        addFmtDiag(diag, .err, tab, "shell_integration must be a table", .{});
        return;
    }
    for (0..@as(usize, @intCast(@max(0, tab.u.tab.size)))) |i| {
        const name = datumKeySlice(tab, i);
        const value = tab.u.tab.value[i];
        if (std.mem.eql(u8, name, "enabled")) {
            if (value.type != c.TOML_BOOLEAN) {
                addFmtDiag(diag, .err, value, "shell_integration.enabled must be boolean", .{});
            } else {
                draft.shell_integration_enabled = value.u.boolean;
            }
        } else if (std.mem.eql(u8, name, "indicators")) {
            if (value.type != c.TOML_BOOLEAN) {
                addFmtDiag(diag, .err, value, "shell_integration.indicators must be boolean", .{});
            } else {
                draft.shell_integration_indicators = value.u.boolean;
            }
        } else if (std.mem.eql(u8, name, "command_text")) {
            if (value.type != c.TOML_BOOLEAN) {
                addFmtDiag(diag, .err, value, "shell_integration.command_text must be boolean", .{});
            } else {
                draft.shell_integration_command_text = value.u.boolean;
            }
        } else {
            addFmtDiag(diag, .warning, value, "unknown shell_integration key '{s}'", .{name});
        }
    }
}

fn parseGraphicsSection(tab: c.toml_datum_t, draft: *schema.Config, diag: *schema.DiagnosticReport) void {
    if (tab.type != c.TOML_TABLE) {
        addFmtDiag(diag, .err, tab, "graphics must be a table", .{});
        return;
    }
    for (0..@as(usize, @intCast(@max(0, tab.u.tab.size)))) |i| {
        const key = datumKeySlice(tab, i);
        const value = tab.u.tab.value[i];
        const size = if (std.mem.eql(u8, key, "session_cpu_mib")) &draft.graphics_session_cpu_mib else if (std.mem.eql(u8, key, "session_gpu_mib")) &draft.graphics_session_gpu_mib else if (std.mem.eql(u8, key, "process_cpu_mib")) &draft.graphics_process_cpu_mib else if (std.mem.eql(u8, key, "process_gpu_mib")) &draft.graphics_process_gpu_mib else null;
        if (size) |mib| {
            const maximum: i64 = if (std.mem.startsWith(u8, key, "session_")) 128 else 256;
            if (value.type == c.TOML_INT64 and value.u.int64 >= 1 and value.u.int64 <= maximum) {
                mib.* = @intCast(value.u.int64);
            } else {
                addFmtDiag(diag, .err, value, "graphics.{s} must be an integer in 1..{d}", .{ key, maximum });
            }
            continue;
        }
        const setting = if (std.mem.eql(u8, key, "enabled")) &draft.graphics_enabled else if (std.mem.eql(u8, key, "kitty")) &draft.graphics_kitty else if (std.mem.eql(u8, key, "iterm2")) &draft.graphics_iterm2 else {
            addFmtDiag(diag, .warning, value, "unknown graphics key '{s}'", .{key});
            continue;
        };
        if (value.type == c.TOML_BOOLEAN) {
            setting.* = value.u.boolean;
        } else {
            addFmtDiag(diag, .err, value, "graphics.{s} must be boolean", .{key});
        }
    }
}

fn parseTerminalSection(tab: c.toml_datum_t, draft: *schema.Config, diag: *schema.DiagnosticReport) void {
    if (tab.type != c.TOML_TABLE) {
        addFmtDiag(diag, .err, tab, "[terminal] must be a table", .{});
        return;
    }
    const n: usize = @intCast(@max(0, tab.u.tab.size));
    for (0..n) |i| {
        const k = datumKeySlice(tab, i);
        const v = tab.u.tab.value[i];
        if (std.mem.eql(u8, k, "scrollback_lines")) {
            if (v.type == c.TOML_INT64) {
                if (v.u.int64 < 0 or v.u.int64 > 100000) {
                    addFmtDiag(diag, .warning, v, "terminal.scrollback_lines={d} clamped to 0..100000", .{v.u.int64});
                }
                const clamped: i64 = std.math.clamp(v.u.int64, 0, 100000);
                draft.scrollback_lines = @intCast(clamped);
            } else {
                addFmtDiag(diag, .err, v, "terminal.scrollback_lines must be an integer", .{});
            }
        } else if (std.mem.eql(u8, k, "conpty_backend")) {
            if (datumStrSlice(v)) |s| {
                if (schema.ConptyBackend.fromString(s)) |be| {
                    draft.conpty_backend = be;
                } else {
                    addFmtDiag(diag, .err, v, "unknown terminal.conpty_backend '{s}' (expected inbox|preview)", .{s});
                }
            } else {
                addFmtDiag(diag, .err, v, "terminal.conpty_backend must be a string", .{});
            }
        } else {
            addFmtDiag(diag, .warning, v, "unknown key terminal.{s} ignored", .{k});
        }
    }
}

fn parseWindowSection(tab: c.toml_datum_t, draft: *schema.Config, diag: *schema.DiagnosticReport) void {
    if (tab.type != c.TOML_TABLE) {
        addFmtDiag(diag, .err, tab, "[window] must be a table", .{});
        return;
    }
    const n: usize = @intCast(@max(0, tab.u.tab.size));
    for (0..n) |i| {
        const k = datumKeySlice(tab, i);
        const v = tab.u.tab.value[i];
        if (std.mem.eql(u8, k, "width")) {
            if (v.type == c.TOML_INT64) {
                draft.width_dip = @intCast(std.math.clamp(v.u.int64, 320, 8192));
            } else {
                addFmtDiag(diag, .err, v, "window.width must be an integer", .{});
            }
        } else if (std.mem.eql(u8, k, "height")) {
            if (v.type == c.TOML_INT64) {
                draft.height_dip = @intCast(std.math.clamp(v.u.int64, 200, 4320));
            } else {
                addFmtDiag(diag, .err, v, "window.height must be an integer", .{});
            }
        } else if (std.mem.eql(u8, k, "maximized")) {
            if (v.type == c.TOML_BOOLEAN) {
                draft.start_maximized = v.u.boolean;
            } else {
                addFmtDiag(diag, .err, v, "window.maximized must be a boolean", .{});
            }
        } else if (std.mem.eql(u8, k, "padding_x")) {
            if (v.type == c.TOML_INT64) {
                draft.padding_x = @intCast(std.math.clamp(v.u.int64, 0, 64));
            } else {
                addFmtDiag(diag, .err, v, "window.padding_x must be an integer", .{});
            }
        } else if (std.mem.eql(u8, k, "padding_y")) {
            if (v.type == c.TOML_INT64) {
                draft.padding_y = @intCast(std.math.clamp(v.u.int64, 0, 64));
            } else {
                addFmtDiag(diag, .err, v, "window.padding_y must be an integer", .{});
            }
        } else if (std.mem.eql(u8, k, "title_bar_height")) {
            if (v.type == c.TOML_INT64) {
                draft.title_bar_height = @intCast(std.math.clamp(v.u.int64, 18, 64));
            } else {
                addFmtDiag(diag, .err, v, "window.title_bar_height must be an integer", .{});
            }
        } else if (std.mem.eql(u8, k, "control_size")) {
            if (v.type == c.TOML_INT64) {
                draft.window_control_size = @intCast(std.math.clamp(v.u.int64, 6, 24));
            } else {
                addFmtDiag(diag, .err, v, "window.control_size must be an integer", .{});
            }
        } else if (std.mem.eql(u8, k, "control_style")) {
            if (datumStrSlice(v)) |s| {
                if (schema.ControlStyle.fromString(s)) |cs| {
                    draft.window_control_style = cs;
                } else {
                    addFmtDiag(diag, .err, v, "unknown window.control_style '{s}'", .{s});
                }
            } else {
                addFmtDiag(diag, .err, v, "window.control_style must be a string", .{});
            }
        } else if (std.mem.eql(u8, k, "backdrop")) {
            if (datumStrSlice(v)) |s| {
                if (schema.BackdropMode.fromString(s)) |bm| {
                    draft.backdrop_mode = bm;
                    draft.opaque_fallback = (bm == .opaque_mode);
                } else {
                    addFmtDiag(diag, .err, v, "unknown window.backdrop '{s}'", .{s});
                }
            } else {
                addFmtDiag(diag, .err, v, "window.backdrop must be a string", .{});
            }
        } else if (std.mem.eql(u8, k, "background_opacity")) {
            if (datumAsFloat(v)) |f| {
                if (f < 0.05 or f > 1.0) {
                    addFmtDiag(diag, .warning, v, "window.background_opacity clamped to 0.05..1.0", .{});
                }
                draft.background_opacity = @floatCast(std.math.clamp(f, 0.05, 1.0));
            } else {
                addFmtDiag(diag, .err, v, "window.background_opacity must be a number", .{});
            }
        } else if (std.mem.eql(u8, k, "title_mode")) {
            if (datumStrSlice(v)) |s| {
                if (schema.TitleMode.fromString(s)) |tm| {
                    draft.title_mode = tm;
                } else {
                    addFmtDiag(diag, .err, v, "unknown window.title_mode '{s}'", .{s});
                }
            } else {
                addFmtDiag(diag, .err, v, "window.title_mode must be a string", .{});
            }
        } else if (std.mem.eql(u8, k, "title")) {
            if (datumStrSlice(v)) |s| {
                schema.setSlice(&draft.window_title_buf, &draft.window_title_len, s);
            } else {
                addFmtDiag(diag, .err, v, "window.title must be a string", .{});
            }
        } else if (std.mem.eql(u8, k, "decorations")) {
            if (datumStrSlice(v)) |s| {
                if (schema.DecorationsMode.fromString(s)) |dm| {
                    draft.decorations = dm;
                } else {
                    addFmtDiag(diag, .err, v, "unknown window.decorations '{s}' (expected minimal|none)", .{s});
                }
            } else {
                addFmtDiag(diag, .err, v, "window.decorations must be a string", .{});
            }
        } else if (std.mem.eql(u8, k, "focus_mode")) {
            if (v.type == c.TOML_BOOLEAN) {
                draft.focus_mode = v.u.boolean;
            } else {
                addFmtDiag(diag, .err, v, "window.focus_mode must be a boolean", .{});
            }
        } else if (std.mem.eql(u8, k, "control_placement")) {
            if (datumStrSlice(v)) |s| {
                if (schema.ControlPlacement.fromString(s)) |cp| {
                    draft.control_placement = cp;
                } else {
                    addFmtDiag(diag, .err, v, "unknown window.control_placement '{s}' (expected right|left)", .{s});
                }
            } else {
                addFmtDiag(diag, .err, v, "window.control_placement must be a string", .{});
            }
        } else {
            addFmtDiag(diag, .warning, v, "unknown key window.{s} ignored", .{k});
        }
    }
}

fn parseFontSection(tab: c.toml_datum_t, draft: *schema.Config, diag: *schema.DiagnosticReport) void {
    if (tab.type != c.TOML_TABLE) {
        addFmtDiag(diag, .err, tab, "[font] must be a table", .{});
        return;
    }
    const n: usize = @intCast(@max(0, tab.u.tab.size));
    for (0..n) |i| {
        const k = datumKeySlice(tab, i);
        const v = tab.u.tab.value[i];
        if (std.mem.eql(u8, k, "family")) {
            if (datumStrSlice(v)) |s| {
                if (s.len > 0) schema.setSlice(&draft.font_family_buf, &draft.font_family_len, s);
            } else {
                addFmtDiag(diag, .err, v, "font.family must be a string", .{});
            }
        } else if (std.mem.eql(u8, k, "fallback")) {
            if (datumStrSlice(v)) |s| {
                schema.setSlice(&draft.font_fallback_buf, &draft.font_fallback_len, s);
            } else {
                addFmtDiag(diag, .err, v, "font.fallback must be a string", .{});
            }
        } else if (std.mem.eql(u8, k, "size")) {
            if (datumAsFloat(v)) |f| {
                if (f < 6.0 or f > 48.0) {
                    addFmtDiag(diag, .warning, v, "font.size clamped to 6.0..48.0", .{});
                }
                draft.font_size = @floatCast(std.math.clamp(f, 6.0, 48.0));
            } else {
                addFmtDiag(diag, .err, v, "font.size must be a number", .{});
            }
        } else if (std.mem.eql(u8, k, "weight")) {
            if (datumStrSlice(v)) |s| {
                if (schema.parseFontWeight(s)) |w| {
                    draft.font_weight = w;
                } else {
                    addFmtDiag(diag, .err, v, "unknown font.weight '{s}'", .{s});
                }
            } else if (v.type == c.TOML_INT64) {
                draft.font_weight = @intCast(std.math.clamp(v.u.int64, 100, 999));
            } else {
                addFmtDiag(diag, .err, v, "font.weight must be a string or integer 100..999", .{});
            }
        } else if (std.mem.eql(u8, k, "ligatures")) {
            if (v.type == c.TOML_BOOLEAN) {
                draft.enable_ligatures = v.u.boolean;
            } else {
                addFmtDiag(diag, .err, v, "font.ligatures must be a boolean", .{});
            }
        } else if (std.mem.eql(u8, k, "cell_spacing_x")) {
            if (v.type == c.TOML_INT64) {
                draft.cell_spacing_x = @intCast(std.math.clamp(v.u.int64, -4, 16));
            } else {
                addFmtDiag(diag, .err, v, "font.cell_spacing_x must be an integer", .{});
            }
        } else if (std.mem.eql(u8, k, "cell_spacing_y")) {
            if (v.type == c.TOML_INT64) {
                draft.cell_spacing_y = @intCast(std.math.clamp(v.u.int64, -4, 24));
            } else {
                addFmtDiag(diag, .err, v, "font.cell_spacing_y must be an integer", .{});
            }
        } else {
            addFmtDiag(diag, .warning, v, "unknown key font.{s} ignored", .{k});
        }
    }
}

fn parseCursorSection(tab: c.toml_datum_t, draft: *schema.Config, diag: *schema.DiagnosticReport) void {
    if (tab.type != c.TOML_TABLE) {
        addFmtDiag(diag, .err, tab, "[cursor] must be a table", .{});
        return;
    }
    const n: usize = @intCast(@max(0, tab.u.tab.size));
    for (0..n) |i| {
        const k = datumKeySlice(tab, i);
        const v = tab.u.tab.value[i];
        if (std.mem.eql(u8, k, "style")) {
            if (datumStrSlice(v)) |s| {
                if (schema.CursorStyle.fromString(s)) |cs| {
                    draft.cursor_style = cs;
                } else {
                    addFmtDiag(diag, .err, v, "unknown cursor.style '{s}'", .{s});
                }
            } else {
                addFmtDiag(diag, .err, v, "cursor.style must be a string", .{});
            }
        } else if (std.mem.eql(u8, k, "blink")) {
            if (v.type == c.TOML_BOOLEAN) {
                draft.cursor_blink = v.u.boolean;
            } else {
                addFmtDiag(diag, .err, v, "cursor.blink must be a boolean", .{});
            }
        } else if (std.mem.eql(u8, k, "color")) {
            if (datumStrSlice(v)) |s| {
                if (schema.parseHexColor(s)) |rgb| {
                    draft.cursor_color = rgb;
                } else {
                    addFmtDiag(diag, .err, v, "invalid hex color '{s}' for cursor.color", .{s});
                }
            } else {
                addFmtDiag(diag, .err, v, "cursor.color must be a string", .{});
            }
        } else if (std.mem.eql(u8, k, "text_color")) {
            if (datumStrSlice(v)) |s| {
                if (s.len == 0) {
                    draft.cursor_text_color = null;
                } else if (schema.parseHexColor(s)) |rgb| {
                    draft.cursor_text_color = rgb;
                } else {
                    addFmtDiag(diag, .err, v, "invalid hex color '{s}' for cursor.text_color", .{s});
                }
            } else {
                addFmtDiag(diag, .err, v, "cursor.text_color must be a string", .{});
            }
        } else {
            addFmtDiag(diag, .warning, v, "unknown key cursor.{s} ignored", .{k});
        }
    }
}

fn parseColorsSection(tab: c.toml_datum_t, draft: *schema.Config, diag: *schema.DiagnosticReport) void {
    if (tab.type != c.TOML_TABLE) {
        addFmtDiag(diag, .err, tab, "[colors] must be a table", .{});
        return;
    }
    const n: usize = @intCast(@max(0, tab.u.tab.size));
    for (0..n) |i| {
        const k = datumKeySlice(tab, i);
        const v = tab.u.tab.value[i];
        if (std.mem.eql(u8, k, "foreground")) {
            parseColorKey(v, "colors.foreground", &draft.foreground_color, diag);
        } else if (std.mem.eql(u8, k, "background")) {
            parseColorKey(v, "colors.background", &draft.background_color, diag);
        } else if (std.mem.eql(u8, k, "selection_background")) {
            parseColorKey(v, "colors.selection_background", &draft.selection_background, diag);
        } else if (std.mem.eql(u8, k, "selection_foreground")) {
            if (datumStrSlice(v)) |s| {
                if (s.len == 0) {
                    draft.selection_foreground = null;
                } else if (schema.parseHexColor(s)) |rgb| {
                    draft.selection_foreground = rgb;
                } else {
                    addFmtDiag(diag, .err, v, "invalid hex color '{s}' for colors.selection_foreground", .{s});
                }
            } else {
                addFmtDiag(diag, .err, v, "colors.selection_foreground must be a string", .{});
            }
        } else if (std.mem.eql(u8, k, "cursor")) {
            parseColorKey(v, "colors.cursor", &draft.cursor_color, diag);
        } else if (std.mem.eql(u8, k, "palette")) {
            if (v.type != c.TOML_ARRAY) {
                addFmtDiag(diag, .err, v, "colors.palette must be an array of 16 hex strings", .{});
            } else {
                const sz: usize = @intCast(@max(0, v.u.arr.size));
                if (sz != 16) {
                    addFmtDiag(diag, .warning, v, "colors.palette has {d} entries (expected 16)", .{sz});
                }
                const limit = @min(sz, 16);
                for (0..limit) |pi| {
                    const elem = v.u.arr.elem[pi];
                    if (datumStrSlice(elem)) |s| {
                        if (schema.parseHexColor(s)) |rgb| {
                            draft.palette[pi] = rgb;
                        } else {
                            addFmtDiag(diag, .err, elem, "invalid hex color '{s}' at palette[{d}]", .{ s, pi });
                        }
                    } else {
                        addFmtDiag(diag, .err, elem, "palette[{d}] must be a string", .{pi});
                    }
                }
            }
        } else {
            addFmtDiag(diag, .warning, v, "unknown key colors.{s} ignored", .{k});
        }
    }
}

fn parseBellSection(tab: c.toml_datum_t, draft: *schema.Config, diag: *schema.DiagnosticReport) void {
    if (tab.type != c.TOML_TABLE) {
        addFmtDiag(diag, .err, tab, "[bell] must be a table", .{});
        return;
    }
    const n: usize = @intCast(@max(0, tab.u.tab.size));
    for (0..n) |i| {
        const k = datumKeySlice(tab, i);
        const v = tab.u.tab.value[i];
        if (schema.isUnsafeExecutableKey(k)) {
            addFmtDiag(diag, .err, v, "unsafe executable directive 'bell.{s}' rejected", .{k});
            continue;
        }
        if (std.mem.eql(u8, k, "mode")) {
            if (datumStrSlice(v)) |s| {
                if (schema.BellMode.fromString(s)) |bm| {
                    draft.bell_mode = bm;
                } else {
                    addFmtDiag(diag, .err, v, "unknown bell.mode '{s}' (expected none|visual|system)", .{s});
                }
            } else {
                addFmtDiag(diag, .err, v, "bell.mode must be a string", .{});
            }
        } else if (std.mem.eql(u8, k, "duration_ms")) {
            if (v.type == c.TOML_INT64) {
                draft.bell_duration_ms = @intCast(std.math.clamp(v.u.int64, 20, 1000));
            } else {
                addFmtDiag(diag, .err, v, "bell.duration_ms must be an integer", .{});
            }
        } else {
            addFmtDiag(diag, .warning, v, "unknown key bell.{s} ignored", .{k});
        }
    }
}

fn parseSecuritySection(tab: c.toml_datum_t, draft: *schema.Config, diag: *schema.DiagnosticReport) void {
    if (tab.type != c.TOML_TABLE) {
        addFmtDiag(diag, .err, tab, "[security] must be a table", .{});
        return;
    }
    const n: usize = @intCast(@max(0, tab.u.tab.size));
    for (0..n) |i| {
        const k = datumKeySlice(tab, i);
        const v = tab.u.tab.value[i];
        if (schema.isUnsafeExecutableKey(k)) {
            addFmtDiag(diag, .err, v, "unsafe executable directive 'security.{s}' rejected", .{k});
            continue;
        }
        if (std.mem.eql(u8, k, "paste_policy")) {
            if (datumStrSlice(v)) |s| {
                if (schema.PastePolicy.fromString(s)) |pp| {
                    draft.paste_policy = pp;
                } else {
                    addFmtDiag(diag, .err, v, "unknown security.paste_policy '{s}'", .{s});
                }
            } else {
                addFmtDiag(diag, .err, v, "security.paste_policy must be a string", .{});
            }
        } else if (std.mem.eql(u8, k, "confirm_unsafe_paste")) {
            if (v.type == c.TOML_BOOLEAN) {
                draft.confirm_unsafe_paste = v.u.boolean;
            } else {
                addFmtDiag(diag, .err, v, "security.confirm_unsafe_paste must be a boolean", .{});
            }
        } else if (std.mem.eql(u8, k, "allow_project_config")) {
            if (v.type == c.TOML_BOOLEAN) {
                draft.allow_project_config = v.u.boolean;
            } else {
                addFmtDiag(diag, .err, v, "security.allow_project_config must be a boolean", .{});
            }
        } else {
            addFmtDiag(diag, .warning, v, "unknown key security.{s} ignored", .{k});
        }
    }
}

fn parseThemesSection(tab: c.toml_datum_t, draft: *schema.Config, diag: *schema.DiagnosticReport) void {
    if (tab.type != c.TOML_TABLE) {
        addFmtDiag(diag, .err, tab, "[themes] must be a table", .{});
        return;
    }
    const n: usize = @intCast(@max(0, tab.u.tab.size));
    for (0..n) |i| {
        const t_name = datumKeySlice(tab, i);
        const t_tab = tab.u.tab.value[i];
        if (t_tab.type != c.TOML_TABLE) {
            addFmtDiag(diag, .err, t_tab, "[themes.{s}] must be a table", .{t_name});
            continue;
        }
        const th = draft.getOrCreateTheme(t_name) orelse {
            addFmtDiag(diag, .warning, t_tab, "theme capacity (16) exceeded at '{s}'", .{t_name});
            continue;
        };
        const tn: usize = @intCast(@max(0, t_tab.u.tab.size));
        for (0..tn) |j| {
            const tk = datumKeySlice(t_tab, j);
            const tv = t_tab.u.tab.value[j];
            if (schema.isUnsafeExecutableKey(tk)) {
                addFmtDiag(diag, .err, tv, "unsafe executable directive 'themes.{s}.{s}' rejected", .{ t_name, tk });
                continue;
            }
            if (std.mem.eql(u8, tk, "foreground")) {
                var c_rgb: schema.Rgb = .{ .r = 0, .g = 0, .b = 0 };
                parseColorKey(tv, "themes.foreground", &c_rgb, diag);
                if (datumStrSlice(tv)) |s| {
                    if (schema.parseHexColor(s) != null) th.foreground = c_rgb;
                }
            } else if (std.mem.eql(u8, tk, "background")) {
                var c_rgb: schema.Rgb = .{ .r = 0, .g = 0, .b = 0 };
                parseColorKey(tv, "themes.background", &c_rgb, diag);
                if (datumStrSlice(tv)) |s| {
                    if (schema.parseHexColor(s) != null) th.background = c_rgb;
                }
            } else if (std.mem.eql(u8, tk, "selection_background")) {
                var c_rgb: schema.Rgb = .{ .r = 0, .g = 0, .b = 0 };
                parseColorKey(tv, "themes.selection_background", &c_rgb, diag);
                if (datumStrSlice(tv)) |s| {
                    if (schema.parseHexColor(s) != null) th.selection_background = c_rgb;
                }
            } else if (std.mem.eql(u8, tk, "selection_foreground")) {
                if (datumStrSlice(tv)) |s| {
                    if (schema.parseHexColor(s)) |rgb| th.selection_foreground = rgb else addFmtDiag(diag, .err, tv, "invalid hex color '{s}'", .{s});
                } else addFmtDiag(diag, .err, tv, "themes.selection_foreground must be a string", .{});
            } else if (std.mem.eql(u8, tk, "cursor") or std.mem.eql(u8, tk, "cursor_color")) {
                var c_rgb: schema.Rgb = .{ .r = 0, .g = 0, .b = 0 };
                parseColorKey(tv, "themes.cursor", &c_rgb, diag);
                if (datumStrSlice(tv)) |s| {
                    if (schema.parseHexColor(s) != null) th.cursor_color = c_rgb;
                }
            } else if (std.mem.eql(u8, tk, "cursor_text_color")) {
                if (datumStrSlice(tv)) |s| {
                    if (schema.parseHexColor(s)) |rgb| th.cursor_text_color = rgb else addFmtDiag(diag, .err, tv, "invalid hex color '{s}'", .{s});
                } else addFmtDiag(diag, .err, tv, "themes.cursor_text_color must be a string", .{});
            } else if (std.mem.eql(u8, tk, "palette")) {
                if (tv.type != c.TOML_ARRAY) {
                    addFmtDiag(diag, .err, tv, "themes.{s}.palette must be an array", .{t_name});
                } else {
                    const limit = @min(@as(usize, @intCast(@max(0, tv.u.arr.size))), 16);
                    for (0..limit) |pi| {
                        const elem = tv.u.arr.elem[pi];
                        if (datumStrSlice(elem)) |s| {
                            if (schema.parseHexColor(s)) |rgb| {
                                th.palette[pi] = rgb;
                                th.palette_mask |= @as(u16, 1) << @intCast(pi);
                            } else {
                                addFmtDiag(diag, .err, elem, "invalid hex color '{s}' in theme palette", .{s});
                            }
                        } else {
                            addFmtDiag(diag, .err, elem, "theme palette entry must be a string", .{});
                        }
                    }
                }
            } else {
                addFmtDiag(diag, .warning, tv, "unknown key themes.{s}.{s} ignored", .{ t_name, tk });
            }
        }
    }
}

fn parseTabsSection(tab: c.toml_datum_t, draft: *schema.Config, diag: *schema.DiagnosticReport) void {
    if (tab.type != c.TOML_TABLE) {
        addFmtDiag(diag, .err, tab, "[tabs] must be a table", .{});
        return;
    }
    const n: usize = @intCast(@max(0, tab.u.tab.size));
    for (0..n) |i| {
        const k = datumKeySlice(tab, i);
        const v = tab.u.tab.value[i];
        if (schema.isUnsafeExecutableKey(k)) {
            addFmtDiag(diag, .err, v, "unsafe executable directive 'tabs.{s}' rejected", .{k});
            continue;
        }
        if (std.mem.eql(u8, k, "visibility")) {
            if (datumStrSlice(v)) |s| {
                if (schema.TabVisibility.fromString(s)) |tv| {
                    draft.tab_visibility = tv;
                } else {
                    addFmtDiag(diag, .err, v, "unknown tabs.visibility '{s}' (expected auto|always|never)", .{s});
                }
            } else addFmtDiag(diag, .err, v, "tabs.visibility must be a string", .{});
        } else if (std.mem.eql(u8, k, "placement")) {
            if (datumStrSlice(v)) |s| {
                if (schema.TabPlacement.fromString(s)) |tp| {
                    draft.tab_placement = tp;
                } else {
                    addFmtDiag(diag, .err, v, "unknown tabs.placement '{s}' (expected titlebar|top|bottom)", .{s});
                }
            } else addFmtDiag(diag, .err, v, "tabs.placement must be a string", .{});
        } else if (std.mem.eql(u8, k, "strip_height")) {
            if (v.type == c.TOML_INT64) {
                draft.tab_strip_height = @intCast(std.math.clamp(v.u.int64, 18, 48));
            } else addFmtDiag(diag, .err, v, "tabs.strip_height must be an integer", .{});
        } else if (std.mem.eql(u8, k, "tab_max_width")) {
            if (v.type == c.TOML_INT64) {
                draft.tab_max_width = @intCast(std.math.clamp(v.u.int64, 80, 400));
            } else addFmtDiag(diag, .err, v, "tabs.tab_max_width must be an integer", .{});
        } else if (std.mem.eql(u8, k, "show_activity_indicators")) {
            if (v.type == c.TOML_BOOLEAN) {
                draft.show_activity_indicators = v.u.boolean;
            } else addFmtDiag(diag, .err, v, "tabs.show_activity_indicators must be a boolean", .{});
        } else if (std.mem.eql(u8, k, "show_unread_indicator")) {
            if (v.type == c.TOML_BOOLEAN) {
                draft.show_unread_indicator = v.u.boolean;
            } else addFmtDiag(diag, .err, v, "tabs.show_unread_indicator must be a boolean", .{});
        } else {
            addFmtDiag(diag, .warning, v, "unknown key tabs.{s} ignored", .{k});
        }
    }
}

fn parsePanesSection(tab: c.toml_datum_t, draft: *schema.Config, diag: *schema.DiagnosticReport) void {
    if (tab.type != c.TOML_TABLE) {
        addFmtDiag(diag, .err, tab, "[panes] must be a table", .{});
        return;
    }
    const n: usize = @intCast(@max(0, tab.u.tab.size));
    for (0..n) |i| {
        const k = datumKeySlice(tab, i);
        const v = tab.u.tab.value[i];
        if (schema.isUnsafeExecutableKey(k)) {
            addFmtDiag(diag, .err, v, "unsafe executable directive 'panes.{s}' rejected", .{k});
            continue;
        }
        if (std.mem.eql(u8, k, "min_cols")) {
            if (v.type == c.TOML_INT64) {
                draft.pane_min_cols = @intCast(std.math.clamp(v.u.int64, 4, 80));
            } else addFmtDiag(diag, .err, v, "panes.min_cols must be an integer", .{});
        } else if (std.mem.eql(u8, k, "min_rows")) {
            if (v.type == c.TOML_INT64) {
                draft.pane_min_rows = @intCast(std.math.clamp(v.u.int64, 2, 40));
            } else addFmtDiag(diag, .err, v, "panes.min_rows must be an integer", .{});
        } else if (std.mem.eql(u8, k, "splitter_width")) {
            if (v.type == c.TOML_INT64) {
                draft.pane_splitter_width = @intCast(std.math.clamp(v.u.int64, 1, 8));
            } else addFmtDiag(diag, .err, v, "panes.splitter_width must be an integer", .{});
        } else if (std.mem.eql(u8, k, "inactive_dim")) {
            if (datumAsFloat(v)) |f| {
                draft.pane_inactive_dim = @floatCast(std.math.clamp(f, 0.0, 0.60));
            } else addFmtDiag(diag, .err, v, "panes.inactive_dim must be a number", .{});
        } else if (std.mem.eql(u8, k, "active_border_color")) {
            if (datumStrSlice(v)) |s| {
                if (s.len == 0) {
                    draft.pane_active_border_color = null;
                } else if (schema.parseHexColor(s)) |rgb| {
                    draft.pane_active_border_color = rgb;
                } else addFmtDiag(diag, .err, v, "invalid hex color '{s}' for panes.active_border_color", .{s});
            } else addFmtDiag(diag, .err, v, "panes.active_border_color must be a string", .{});
        } else if (std.mem.eql(u8, k, "inactive_border_color")) {
            if (datumStrSlice(v)) |s| {
                if (s.len == 0) {
                    draft.pane_inactive_border_color = null;
                } else if (schema.parseHexColor(s)) |rgb| {
                    draft.pane_inactive_border_color = rgb;
                } else addFmtDiag(diag, .err, v, "invalid hex color '{s}' for panes.inactive_border_color", .{s});
            } else addFmtDiag(diag, .err, v, "panes.inactive_border_color must be a string", .{});
        } else {
            addFmtDiag(diag, .warning, v, "unknown key panes.{s} ignored", .{k});
        }
    }
}

fn parseSessionsSection(tab: c.toml_datum_t, draft: *schema.Config, diag: *schema.DiagnosticReport) void {
    if (tab.type != c.TOML_TABLE) {
        addFmtDiag(diag, .err, tab, "[sessions] must be a table", .{});
        return;
    }
    const n: usize = @intCast(@max(0, tab.u.tab.size));
    for (0..n) |i| {
        const k = datumKeySlice(tab, i);
        const v = tab.u.tab.value[i];
        if (schema.isUnsafeExecutableKey(k)) {
            addFmtDiag(diag, .err, v, "unsafe executable directive 'sessions.{s}' rejected", .{k});
            continue;
        }
        if (std.mem.eql(u8, k, "max_sessions")) {
            if (v.type == c.TOML_INT64) {
                draft.max_sessions = @intCast(std.math.clamp(v.u.int64, 1, 64));
            } else addFmtDiag(diag, .err, v, "sessions.max_sessions must be an integer", .{});
        } else if (std.mem.eql(u8, k, "max_tabs")) {
            if (v.type == c.TOML_INT64) {
                draft.max_tabs = @intCast(std.math.clamp(v.u.int64, 1, 32));
            } else addFmtDiag(diag, .err, v, "sessions.max_tabs must be an integer", .{});
        } else if (std.mem.eql(u8, k, "max_panes_per_tab")) {
            if (v.type == c.TOML_INT64) {
                draft.max_panes_per_tab = @intCast(std.math.clamp(v.u.int64, 1, 32));
            } else addFmtDiag(diag, .err, v, "sessions.max_panes_per_tab must be an integer", .{});
        } else if (std.mem.eql(u8, k, "confirm_close_busy")) {
            if (v.type == c.TOML_BOOLEAN) {
                draft.confirm_close_busy = v.u.boolean;
            } else addFmtDiag(diag, .err, v, "sessions.confirm_close_busy must be a boolean", .{});
        } else if (std.mem.eql(u8, k, "activity_cooldown_ms")) {
            if (v.type == c.TOML_INT64) {
                draft.activity_cooldown_ms = @intCast(std.math.clamp(v.u.int64, 200, 10000));
            } else addFmtDiag(diag, .err, v, "sessions.activity_cooldown_ms must be an integer", .{});
        } else {
            addFmtDiag(diag, .warning, v, "unknown key sessions.{s} ignored", .{k});
        }
    }
}

fn parseSearchSection(tab: c.toml_datum_t, draft: *schema.Config, diag: *schema.DiagnosticReport) void {
    if (tab.type != c.TOML_TABLE) {
        addFmtDiag(diag, .err, tab, "[search] must be a table", .{});
        return;
    }
    const n: usize = @intCast(@max(0, tab.u.tab.size));
    for (0..n) |i| {
        const k = datumKeySlice(tab, i);
        const v = tab.u.tab.value[i];
        if (std.mem.eql(u8, k, "case_sensitive")) {
            if (v.type == c.TOML_BOOLEAN) {
                draft.search_case_sensitive = v.u.boolean;
            } else {
                addFmtDiag(diag, .err, v, "search.case_sensitive must be a boolean", .{});
            }
        } else if (std.mem.eql(u8, k, "regex")) {
            if (v.type == c.TOML_BOOLEAN) {
                draft.search_regex = v.u.boolean;
            } else {
                addFmtDiag(diag, .err, v, "search.regex must be a boolean", .{});
            }
        } else if (std.mem.eql(u8, k, "wrap")) {
            if (v.type == c.TOML_BOOLEAN) {
                draft.search_wrap = v.u.boolean;
            } else {
                addFmtDiag(diag, .err, v, "search.wrap must be a boolean", .{});
            }
        } else if (std.mem.eql(u8, k, "scope")) {
            if (datumStrSlice(v)) |s| {
                if (schema.search_engine.SearchScope.fromString(s)) |sc| {
                    draft.search_scope = sc;
                } else {
                    addFmtDiag(diag, .err, v, "invalid search.scope '{s}'", .{s});
                }
            } else {
                addFmtDiag(diag, .err, v, "search.scope must be a string", .{});
            }
        } else if (std.mem.eql(u8, k, "highlight_color")) {
            parseColorKey(v, "search.highlight_color", &draft.search_highlight_color, diag);
        } else if (std.mem.eql(u8, k, "active_highlight_color")) {
            parseColorKey(v, "search.active_highlight_color", &draft.search_active_highlight_color, diag);
        } else {
            addFmtDiag(diag, .warning, v, "unknown key search.{s} ignored", .{k});
        }
    }
}

fn parseInteroperabilitySection(tab: c.toml_datum_t, draft: *schema.Config, diag: *schema.DiagnosticReport) void {
    if (tab.type != c.TOML_TABLE) {
        addFmtDiag(diag, .err, tab, "[interoperability] must be a table", .{});
        return;
    }
    const n: usize = @intCast(@max(0, tab.u.tab.size));
    for (0..n) |i| {
        const k = datumKeySlice(tab, i);
        const v = tab.u.tab.value[i];
        if (std.mem.eql(u8, k, "enabled")) {
            if (v.type == c.TOML_BOOLEAN) {
                draft.interop_enabled = v.u.boolean;
            } else {
                addFmtDiag(diag, .err, v, "interoperability.enabled must be a boolean", .{});
            }
        } else if (std.mem.eql(u8, k, "discover_shells")) {
            if (v.type == c.TOML_BOOLEAN) {
                draft.interop_discover_shells = v.u.boolean;
            } else {
                addFmtDiag(diag, .err, v, "interoperability.discover_shells must be a boolean", .{});
            }
        } else if (std.mem.eql(u8, k, "discover_wsl")) {
            if (v.type == c.TOML_BOOLEAN) {
                draft.interop_discover_wsl = v.u.boolean;
            } else {
                addFmtDiag(diag, .err, v, "interoperability.discover_wsl must be a boolean", .{});
            }
        } else if (std.mem.eql(u8, k, "wsl_translation_timeout_ms")) {
            if (v.type == c.TOML_INT64) {
                draft.interop_wsl_translation_timeout_ms = @intCast(@max(50, @min(3000, v.u.int64)));
            } else {
                addFmtDiag(diag, .err, v, "interoperability.wsl_translation_timeout_ms must be an integer", .{});
            }
        } else {
            addFmtDiag(diag, .warning, v, "unknown key interoperability.{s} ignored", .{k});
        }
    }
}

fn parseDesktopSection(tab: c.toml_datum_t, draft: *schema.Config, diag: *schema.DiagnosticReport) void {
    if (tab.type != c.TOML_TABLE) {
        addFmtDiag(diag, .err, tab, "[desktop] must be a table", .{});
        return;
    }
    const n: usize = @intCast(@max(0, tab.u.tab.size));
    for (0..n) |i| {
        const k = datumKeySlice(tab, i);
        const v = tab.u.tab.value[i];
        if (std.mem.eql(u8, k, "file_drop")) {
            if (v.type == c.TOML_BOOLEAN) {
                draft.desktop_file_drop = v.u.boolean;
            } else {
                addFmtDiag(diag, .err, v, "desktop.file_drop must be a boolean", .{});
            }
        } else if (std.mem.eql(u8, k, "path_quoting")) {
            if (datumStrSlice(v)) |s| {
                if (schema.PathQuotingStyle.fromString(s)) |qs| {
                    draft.desktop_path_quoting = qs;
                } else {
                    addFmtDiag(diag, .err, v, "invalid desktop.path_quoting '{s}'", .{s});
                }
            } else {
                addFmtDiag(diag, .err, v, "desktop.path_quoting must be a string", .{});
            }
        } else if (std.mem.eql(u8, k, "confirm_external_links")) {
            if (v.type == c.TOML_BOOLEAN) {
                draft.desktop_confirm_external_links = v.u.boolean;
            } else {
                addFmtDiag(diag, .err, v, "desktop.confirm_external_links must be a boolean", .{});
            }
        } else {
            addFmtDiag(diag, .warning, v, "unknown key desktop.{s} ignored", .{k});
        }
    }
}

fn applyKeybindingEntry(
    draft: *schema.Config,
    diag: *schema.DiagnosticReport,
    datum: c.toml_datum_t,
    key_str: []const u8,
    act_str: []const u8,
) void {
    const chord = schema.actions.parseChord(key_str) orelse {
        addFmtDiag(diag, .err, datum, "invalid keybinding chord '{s}'", .{key_str});
        return;
    };
    const act = schema.actions.ActionId.fromString(act_str) orelse {
        addFmtDiag(diag, .err, datum, "unknown keybinding action '{s}'", .{act_str});
        return;
    };
    if (act.isReservedFuture()) {
        addFmtDiag(diag, .warning, datum, "action '{s}' is reserved for a future milestone and currently inactive", .{act.toString()});
    }
    var nbuf: [64]u8 = undefined;
    const norm = schema.actions.formatChord(chord, &nbuf);
    switch (draft.upsertKeyBinding(chord, act, true)) {
        .added, .replaced_default => {},
        .conflict => addFmtDiag(diag, .err, datum, "conflicting duplicate user keybinding for '{s}' (-> '{s}')", .{ norm, act.toString() }),
        .capacity_full => addFmtDiag(diag, .warning, datum, "keybinding table limit (128) exceeded at '{s}'", .{norm}),
    }
}

fn parseKeybindingsSection(node: c.toml_datum_t, draft: *schema.Config, diag: *schema.DiagnosticReport) void {
    if (node.type == c.TOML_TABLE) {
        const n: usize = @intCast(@max(0, node.u.tab.size));
        for (0..n) |i| {
            const k = datumKeySlice(node, i);
            const v = node.u.tab.value[i];
            if (datumStrSlice(v)) |act_str| {
                applyKeybindingEntry(draft, diag, v, k, act_str);
            } else {
                addFmtDiag(diag, .err, v, "keybindings['{s}'] action must be a string", .{k});
            }
        }
    } else if (node.type == c.TOML_ARRAY) {
        const n: usize = @intCast(@max(0, node.u.arr.size));
        for (0..n) |i| {
            const elem = node.u.arr.elem[i];
            if (elem.type != c.TOML_TABLE) {
                addFmtDiag(diag, .err, elem, "[[keybindings]] entry must be a table with key and action", .{});
                continue;
            }
            var k_str: ?[]const u8 = null;
            var a_str: ?[]const u8 = null;
            const en: usize = @intCast(@max(0, elem.u.tab.size));
            for (0..en) |j| {
                const fk = datumKeySlice(elem, j);
                const fv = elem.u.tab.value[j];
                if (std.mem.eql(u8, fk, "key")) {
                    k_str = datumStrSlice(fv);
                } else if (std.mem.eql(u8, fk, "action")) {
                    a_str = datumStrSlice(fv);
                }
            }
            if (k_str == null or a_str == null) {
                addFmtDiag(diag, .err, elem, "[[keybindings]] entry requires 'key' and 'action' strings", .{});
                continue;
            }
            applyKeybindingEntry(draft, diag, elem, k_str.?, a_str.?);
        }
    } else {
        addFmtDiag(diag, .err, node, "[keybindings] must be a table or [[keybindings]] array", .{});
    }
}

fn parseColorKey(v: c.toml_datum_t, name: []const u8, out_rgb: *schema.Rgb, diag: *schema.DiagnosticReport) void {
    if (datumStrSlice(v)) |s| {
        if (schema.parseHexColor(s)) |rgb| {
            out_rgb.* = rgb;
        } else {
            addFmtDiag(diag, .err, v, "invalid hex color '{s}' for {s}", .{ s, name });
        }
    } else {
        addFmtDiag(diag, .err, v, "{s} must be a hex color string", .{name});
    }
}

fn parseEnvSection(
    tab: c.toml_datum_t,
    entries: []schema.EnvEntry,
    count: *usize,
    diag: *schema.DiagnosticReport,
) void {
    if (tab.type != c.TOML_TABLE) {
        addFmtDiag(diag, .err, tab, "[env] must be a table", .{});
        return;
    }
    const n: usize = @intCast(@max(0, tab.u.tab.size));
    for (0..n) |i| {
        const k = datumKeySlice(tab, i);
        const v = tab.u.tab.value[i];
        if (datumStrSlice(v)) |s| {
            if (!schema.upsertEnv(entries, count, k, s)) {
                addFmtDiag(diag, .warning, v, "env entry '{s}' skipped (capacity or length limit)", .{k});
            }
        } else {
            addFmtDiag(diag, .err, v, "env.{s} value must be a string", .{k});
        }
    }
}

fn parseInputSection(tab: c.toml_datum_t, draft: *schema.Config, diag: *schema.DiagnosticReport) void {
    if (tab.type != c.TOML_TABLE) {
        addFmtDiag(diag, .err, tab, "[input] must be a table", .{});
        return;
    }
    const n: usize = @intCast(@max(0, tab.u.tab.size));
    for (0..n) |i| {
        const key = datumKeySlice(tab, i);
        const value = tab.u.tab.value[i];
        if (std.mem.eql(u8, key, "paste_mode")) {
            const mode = if (datumStrSlice(value)) |text| schema.PasteMode.fromString(text) else null;
            if (mode) |m| draft.paste_mode = m else addFmtDiag(diag, .err, value, "input.paste_mode must be auto, review or direct", .{});
        } else addFmtDiag(diag, .warning, value, "unknown key input.{s} ignored", .{key});
    }
}

fn parseProfilesSection(tab: c.toml_datum_t, draft: *schema.Config, diag: *schema.DiagnosticReport) void {
    if (tab.type != c.TOML_TABLE) {
        addFmtDiag(diag, .err, tab, "[profiles] must be a table", .{});
        return;
    }
    const n: usize = @intCast(@max(0, tab.u.tab.size));
    for (0..n) |i| {
        const prof_name = datumKeySlice(tab, i);
        const prof_tab = tab.u.tab.value[i];
        if (prof_tab.type != c.TOML_TABLE) {
            addFmtDiag(diag, .err, prof_tab, "[profiles.{s}] must be a table", .{prof_name});
            continue;
        }
        const prof = draft.getOrCreateProfile(prof_name) orelse {
            addFmtDiag(diag, .warning, prof_tab, "profile limit (16) exceeded at '{s}'", .{prof_name});
            continue;
        };

        const pn: usize = @intCast(@max(0, prof_tab.u.tab.size));
        for (0..pn) |j| {
            const pk = datumKeySlice(prof_tab, j);
            const pv = prof_tab.u.tab.value[j];
            if (std.mem.eql(u8, pk, "paste_mode")) {
                const mode = if (datumStrSlice(pv)) |text| schema.PasteMode.fromString(text) else null;
                if (mode) |m| prof.paste_mode = m else addFmtDiag(diag, .err, pv, "profiles.{s}.paste_mode must be auto, review or direct", .{prof_name});
            } else if (std.mem.eql(u8, pk, "shell")) {
                if (datumStrSlice(pv)) |s| {
                    prof.setShell(s);
                } else {
                    addFmtDiag(diag, .err, pv, "profiles.{s}.shell must be a string", .{prof_name});
                }
            } else if (std.mem.eql(u8, pk, "args")) {
                if (pv.type == c.TOML_ARRAY) {
                    prof.clearArgs();
                    const an: usize = @intCast(@max(0, pv.u.arr.size));
                    for (0..an) |ai| {
                        const ae = pv.u.arr.elem[ai];
                        if (datumStrSlice(ae)) |as| {
                            if (!prof.addArg(as)) {
                                addFmtDiag(diag, .warning, ae, "profiles.{s}.args truncated (max 16 args)", .{prof_name});
                                break;
                            }
                        } else {
                            addFmtDiag(diag, .err, ae, "profiles.{s}.args[{d}] must be a string", .{ prof_name, ai });
                        }
                    }
                } else if (datumStrSlice(pv)) |s| {
                    prof.setRawArgs(s);
                } else {
                    addFmtDiag(diag, .err, pv, "profiles.{s}.args must be an array of strings or string", .{prof_name});
                }
            } else if (std.mem.eql(u8, pk, "working_directory")) {
                if (datumStrSlice(pv)) |s| {
                    prof.setCwd(s);
                } else {
                    addFmtDiag(diag, .err, pv, "profiles.{s}.working_directory must be a string", .{prof_name});
                }
            } else if (std.mem.eql(u8, pk, "env")) {
                parseEnvSection(pv, &prof.env, &prof.env_count, diag);
            } else {
                addFmtDiag(diag, .warning, pv, "unknown key profiles.{s}.{s} ignored", .{ prof_name, pk });
            }
        }
    }
}

pub fn loadConfigFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    cfg: *schema.Config,
    diag: *schema.DiagnosticReport,
) bool {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(512 * 1024)) catch return false;
    defer allocator.free(bytes);
    const name_z = allocator.allocSentinel(u8, path.len, 0) catch return false;
    @memcpy(name_z, path);
    defer allocator.free(name_z);
    parseTomlIntoConfig(name_z.ptr, bytes, cfg, diag);
    return true;
}

fn getAppDataConfigPathFor(allocator: std.mem.Allocator, namespace: []const u8) ?[]u8 {
    const var_name = std.unicode.utf8ToUtf16LeStringLiteral("APPDATA");
    var buf: [512]u16 = undefined;
    const wlen = win32.GetEnvironmentVariableW(var_name, &buf, @intCast(buf.len));
    if (wlen == 0 or wlen >= buf.len) return null;
    const appdata_utf8 = std.unicode.utf16LeToUtf8Alloc(allocator, buf[0..wlen]) catch return null;
    defer allocator.free(appdata_utf8);
    return std.fs.path.join(allocator, &.{ appdata_utf8, namespace, "config.toml" }) catch null;
}

pub fn loadStartupConfig(
    allocator: std.mem.Allocator,
    io: std.Io,
    explicit_path: ?[]const u8,
    skip_user_config: bool,
    cfg: *schema.Config,
    diag: *schema.DiagnosticReport,
    loaded_path_buf: []u8,
    loaded_path_len: *usize,
) void {
    loaded_path_len.* = 0;

    if (explicit_path) |p| {
        if (loadConfigFile(allocator, io, p, cfg, diag)) {
            schema.setSlice(loaded_path_buf, loaded_path_len, p);
        } else {
            diag.add(.err, 0, 0, "unable to read specified --config file; retaining defaults");
        }
        return;
    }

    if (skip_user_config) return;

    var exe_w: [512]u16 = undefined;
    const wlen = win32.GetModuleFileNameW(null, &exe_w, @intCast(exe_w.len));
    if (wlen > 0) {
        if (std.unicode.utf16LeToUtf8Alloc(allocator, exe_w[0..wlen])) |exe_utf8| {
            defer allocator.free(exe_utf8);
            if (std.fs.path.dirname(exe_utf8)) |dir| {
                // First load portable distributed default.toml beside exe if present
                if (std.fs.path.join(allocator, &.{ dir, "default.toml" })) |p| {
                    defer allocator.free(p);
                    if (loadConfigFile(allocator, io, p, cfg, diag)) {
                        schema.setSlice(loaded_path_buf, loaded_path_len, p);
                    }
                } else |_| {}

                // Portable override config.toml beside exe takes precedence over default.toml
                if (std.fs.path.join(allocator, &.{ dir, "config.toml" })) |p| {
                    defer allocator.free(p);
                    if (loadConfigFile(allocator, io, p, cfg, diag)) {
                        schema.setSlice(loaded_path_buf, loaded_path_len, p);
                        return;
                    }
                } else |_| {}
            }
        } else |_| {}
    }

    // Prefer Fano's namespace. Read the prior namespace as a compatibility fallback;
    // configuration discovery is read-only and never creates or migrates user files.
    if (getAppDataConfigPathFor(allocator, "fano")) |app_p| {
        defer allocator.free(app_p);
        if (loadConfigFile(allocator, io, app_p, cfg, diag)) {
            schema.setSlice(loaded_path_buf, loaded_path_len, app_p);
            return;
        }
    }
    if (getAppDataConfigPathFor(allocator, "terminal")) |legacy_p| {
        defer allocator.free(legacy_p);
        if (loadConfigFile(allocator, io, legacy_p, cfg, diag)) {
            schema.setSlice(loaded_path_buf, loaded_path_len, legacy_p);
            return;
        }
    }

    if (loaded_path_len.* == 0) {
        if (loadConfigFile(allocator, io, "config/default.toml", cfg, diag)) {
            schema.setSlice(loaded_path_buf, loaded_path_len, "config/default.toml");
        }
    }
}
