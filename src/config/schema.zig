const std = @import("std");
pub const actions = @import("actions.zig");
pub const search_engine = @import("../search/engine.zig");

pub const BackdropMode = enum(u32) {
    acrylic = 0,
    mica = 1,
    tabbed = 2,
    none = 3,
    opaque_mode = 4,

    pub fn fromString(s: []const u8) ?BackdropMode {
        if (std.ascii.eqlIgnoreCase(s, "acrylic")) return .acrylic;
        if (std.ascii.eqlIgnoreCase(s, "mica")) return .mica;
        if (std.ascii.eqlIgnoreCase(s, "tabbed")) return .tabbed;
        if (std.ascii.eqlIgnoreCase(s, "none")) return .none;
        if (std.ascii.eqlIgnoreCase(s, "opaque")) return .opaque_mode;
        return null;
    }

    pub fn toString(self: BackdropMode) []const u8 {
        return switch (self) {
            .acrylic => "acrylic",
            .mica => "mica",
            .tabbed => "tabbed",
            .none => "none",
            .opaque_mode => "opaque",
        };
    }
};

pub const ConptyBackend = enum {
    inbox,
    preview,

    pub fn fromString(s: []const u8) ?ConptyBackend {
        if (std.ascii.eqlIgnoreCase(s, "inbox")) return .inbox;
        if (std.ascii.eqlIgnoreCase(s, "preview")) return .preview;
        return null;
    }

    pub fn toString(self: ConptyBackend) []const u8 {
        return switch (self) {
            .inbox => "inbox",
            .preview => "preview",
        };
    }
};

pub const CursorStyle = enum {
    block,
    beam,
    underline,

    pub fn fromString(s: []const u8) ?CursorStyle {
        if (std.ascii.eqlIgnoreCase(s, "block")) return .block;
        if (std.ascii.eqlIgnoreCase(s, "beam")) return .beam;
        if (std.ascii.eqlIgnoreCase(s, "bar")) return .beam;
        if (std.ascii.eqlIgnoreCase(s, "underline")) return .underline;
        return null;
    }

    pub fn toString(self: CursorStyle) []const u8 {
        return switch (self) {
            .block => "block",
            .beam => "beam",
            .underline => "underline",
        };
    }
};

pub const ControlStyle = enum {
    circle,
    square,

    pub fn fromString(s: []const u8) ?ControlStyle {
        if (std.ascii.eqlIgnoreCase(s, "circle")) return .circle;
        if (std.ascii.eqlIgnoreCase(s, "square")) return .square;
        return null;
    }

    pub fn toString(self: ControlStyle) []const u8 {
        return switch (self) {
            .circle => "circle",
            .square => "square",
        };
    }
};

pub const TitleMode = enum {
    concise,
    shell_cwd,
    raw,
    static_mode,

    pub fn fromString(s: []const u8) ?TitleMode {
        if (std.ascii.eqlIgnoreCase(s, "concise")) return .concise;
        if (std.ascii.eqlIgnoreCase(s, "shell_cwd")) return .shell_cwd;
        if (std.ascii.eqlIgnoreCase(s, "raw")) return .raw;
        if (std.ascii.eqlIgnoreCase(s, "static")) return .static_mode;
        return null;
    }

    pub fn toString(self: TitleMode) []const u8 {
        return switch (self) {
            .concise => "concise",
            .shell_cwd => "shell_cwd",
            .raw => "raw",
            .static_mode => "static",
        };
    }
};

pub const DecorationsMode = enum {
    minimal,
    none,

    pub fn fromString(s: []const u8) ?DecorationsMode {
        if (std.ascii.eqlIgnoreCase(s, "minimal") or std.ascii.eqlIgnoreCase(s, "normal")) return .minimal;
        if (std.ascii.eqlIgnoreCase(s, "none") or std.ascii.eqlIgnoreCase(s, "hidden")) return .none;
        return null;
    }

    pub fn toString(self: DecorationsMode) []const u8 {
        return switch (self) {
            .minimal => "minimal",
            .none => "none",
        };
    }
};

pub const ControlPlacement = enum {
    right,
    left,

    pub fn fromString(s: []const u8) ?ControlPlacement {
        if (std.ascii.eqlIgnoreCase(s, "right")) return .right;
        if (std.ascii.eqlIgnoreCase(s, "left")) return .left;
        return null;
    }

    pub fn toString(self: ControlPlacement) []const u8 {
        return switch (self) {
            .right => "right",
            .left => "left",
        };
    }
};

pub const BellMode = enum {
    none,
    visual,
    system,

    pub fn fromString(s: []const u8) ?BellMode {
        if (std.ascii.eqlIgnoreCase(s, "none") or std.ascii.eqlIgnoreCase(s, "off")) return .none;
        if (std.ascii.eqlIgnoreCase(s, "visual")) return .visual;
        if (std.ascii.eqlIgnoreCase(s, "system") or std.ascii.eqlIgnoreCase(s, "audio")) return .system;
        return null;
    }

    pub fn toString(self: BellMode) []const u8 {
        return switch (self) {
            .none => "none",
            .visual => "visual",
            .system => "system",
        };
    }
};

pub const PastePolicy = enum {
    allow,
    warn_multiline,
    warn_control,
    warn_all,

    pub fn fromString(s: []const u8) ?PastePolicy {
        if (std.ascii.eqlIgnoreCase(s, "allow")) return .allow;
        if (std.ascii.eqlIgnoreCase(s, "warn_multiline")) return .warn_multiline;
        if (std.ascii.eqlIgnoreCase(s, "warn_control")) return .warn_control;
        if (std.ascii.eqlIgnoreCase(s, "warn_all")) return .warn_all;
        return null;
    }

    pub fn toString(self: PastePolicy) []const u8 {
        return switch (self) {
            .allow => "allow",
            .warn_multiline => "warn_multiline",
            .warn_control => "warn_control",
            .warn_all => "warn_all",
        };
    }
};

pub const PasteMode = enum {
    auto,
    review,
    direct,

    pub fn fromString(value: []const u8) ?PasteMode {
        inline for (.{ "auto", "review", "direct" }) |name| {
            if (std.ascii.eqlIgnoreCase(value, name)) return @field(PasteMode, name);
        }
        return null;
    }

    pub fn toString(self: PasteMode) []const u8 {
        return @tagName(self);
    }
};

pub const TabVisibility = enum {
    auto,
    always,
    never,

    pub fn fromString(s: []const u8) ?TabVisibility {
        if (std.ascii.eqlIgnoreCase(s, "auto")) return .auto;
        if (std.ascii.eqlIgnoreCase(s, "always")) return .always;
        if (std.ascii.eqlIgnoreCase(s, "never")) return .never;
        return null;
    }

    pub fn toString(self: TabVisibility) []const u8 {
        return switch (self) {
            .auto => "auto",
            .always => "always",
            .never => "never",
        };
    }
};

pub const PathQuotingStyle = enum {
    auto,
    posix,
    powershell,
    cmd,

    pub fn fromString(s: []const u8) ?PathQuotingStyle {
        if (std.ascii.eqlIgnoreCase(s, "auto")) return .auto;
        if (std.ascii.eqlIgnoreCase(s, "posix")) return .posix;
        if (std.ascii.eqlIgnoreCase(s, "powershell") or std.ascii.eqlIgnoreCase(s, "pwsh")) return .powershell;
        if (std.ascii.eqlIgnoreCase(s, "cmd")) return .cmd;
        return null;
    }

    pub fn toString(self: PathQuotingStyle) []const u8 {
        return switch (self) {
            .auto => "auto",
            .posix => "posix",
            .powershell => "powershell",
            .cmd => "cmd",
        };
    }
};

pub const TabPlacement = enum {
    titlebar,
    top,
    bottom,

    pub fn fromString(s: []const u8) ?TabPlacement {
        if (std.ascii.eqlIgnoreCase(s, "titlebar")) return .titlebar;
        if (std.ascii.eqlIgnoreCase(s, "top")) return .top;
        if (std.ascii.eqlIgnoreCase(s, "bottom")) return .bottom;
        return null;
    }

    pub fn toString(self: TabPlacement) []const u8 {
        return switch (self) {
            .titlebar => "titlebar",
            .top => "top",
            .bottom => "bottom",
        };
    }
};

pub const ThemeDef = struct {
    name_buf: [64]u8 = undefined,
    name_len: usize = 0,
    foreground: ?Rgb = null,
    background: ?Rgb = null,
    selection_background: ?Rgb = null,
    selection_foreground: ?Rgb = null,
    cursor_color: ?Rgb = null,
    cursor_text_color: ?Rgb = null,
    palette_mask: u16 = 0,
    palette: [16]Rgb = default_palette_16,
    is_builtin: bool = false,

    pub fn name(self: *const ThemeDef) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn setName(self: *ThemeDef, s: []const u8) void {
        setSlice(&self.name_buf, &self.name_len, s);
    }
};

pub fn isUnsafeExecutableKey(k: []const u8) bool {
    const blocked = [_][]const u8{
        "exec",
        "command",
        "launch",
        "watcher",
        "hook",
        "hooks",
        "script",
        "run",
        "on_start",
        "allow_remote_control",
        "listen_on",
        "remote_control_password",
        "startup_session",
    };
    for (blocked) |b| {
        if (std.ascii.eqlIgnoreCase(k, b)) return true;
    }
    return false;
}

pub const Rgb = struct {
    r: u8,
    g: u8,
    b: u8,

    pub fn toRgbaU32(self: Rgb, a: u8) u32 {
        return @as(u32, self.r) |
            (@as(u32, self.g) << 8) |
            (@as(u32, self.b) << 16) |
            (@as(u32, a) << 24);
    }
};

pub const default_palette_16 = [16]Rgb{
    .{ .r = 0x1B, .g = 0x1E, .b = 0x26 },
    .{ .r = 0xE0, .g = 0x6C, .b = 0x75 },
    .{ .r = 0x8F, .g = 0xBC, .b = 0x8B },
    .{ .r = 0xE0, .g = 0xB8, .b = 0x72 },
    .{ .r = 0x7A, .g = 0xA2, .b = 0xF7 },
    .{ .r = 0xBB, .g = 0x9A, .b = 0xF7 },
    .{ .r = 0x73, .g = 0xDA, .b = 0xCA },
    .{ .r = 0xC0, .g = 0xCA, .b = 0xF5 },
    .{ .r = 0x56, .g = 0x5F, .b = 0x89 },
    .{ .r = 0xF7, .g = 0x76, .b = 0x8E },
    .{ .r = 0x9E, .g = 0xCE, .b = 0x6A },
    .{ .r = 0xE0, .g = 0xAF, .b = 0x68 },
    .{ .r = 0x89, .g = 0xB4, .b = 0xFA },
    .{ .r = 0xC6, .g = 0xA0, .b = 0xF6 },
    .{ .r = 0x7D, .g = 0xCF, .b = 0xFF },
    .{ .r = 0xDC, .g = 0xE2, .b = 0xEE },
};

pub fn parseHexColor(raw: []const u8) ?Rgb {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const s = if (trimmed.len > 0 and trimmed[0] == '#') trimmed[1..] else trimmed;
    if (s.len != 6) return null;
    const r = std.fmt.parseInt(u8, s[0..2], 16) catch return null;
    const g = std.fmt.parseInt(u8, s[2..4], 16) catch return null;
    const b = std.fmt.parseInt(u8, s[4..6], 16) catch return null;
    return .{ .r = r, .g = g, .b = b };
}

pub fn parseFontWeight(s: []const u8) ?u32 {
    if (std.ascii.eqlIgnoreCase(s, "thin")) return 100;
    if (std.ascii.eqlIgnoreCase(s, "extralight")) return 200;
    if (std.ascii.eqlIgnoreCase(s, "light")) return 300;
    if (std.ascii.eqlIgnoreCase(s, "regular") or std.ascii.eqlIgnoreCase(s, "normal")) return 400;
    if (std.ascii.eqlIgnoreCase(s, "medium")) return 500;
    if (std.ascii.eqlIgnoreCase(s, "semibold")) return 600;
    if (std.ascii.eqlIgnoreCase(s, "bold")) return 700;
    if (std.ascii.eqlIgnoreCase(s, "extrabold")) return 800;
    if (std.ascii.eqlIgnoreCase(s, "black")) return 900;
    const num = std.fmt.parseInt(u32, s, 10) catch return null;
    if (num >= 100 and num <= 999) return num;
    return null;
}

pub const EnvEntry = struct {
    key_buf: [128]u8 = undefined,
    key_len: usize = 0,
    val_buf: [512]u8 = undefined,
    val_len: usize = 0,

    pub fn key(self: *const EnvEntry) []const u8 {
        return self.key_buf[0..self.key_len];
    }

    pub fn value(self: *const EnvEntry) []const u8 {
        return self.val_buf[0..self.val_len];
    }

    pub fn set(self: *EnvEntry, k: []const u8, v: []const u8) bool {
        if (k.len == 0 or k.len >= self.key_buf.len or v.len >= self.val_buf.len) return false;
        @memcpy(self.key_buf[0..k.len], k);
        self.key_buf[k.len] = 0;
        self.key_len = k.len;
        if (v.len > 0) @memcpy(self.val_buf[0..v.len], v);
        self.val_buf[v.len] = 0;
        self.val_len = v.len;
        return true;
    }
};

pub const ShellProfileConfig = struct {
    paste_mode: ?PasteMode = null,
    name_buf: [64]u8 = undefined,
    name_len: usize = 0,
    shell_buf: [512]u8 = undefined,
    shell_len: usize = 0,
    args_bufs: [16][256]u8 = undefined,
    args_lens: [16]usize = @splat(0),
    args_count: usize = 0,
    raw_args_buf: [1024]u8 = undefined,
    raw_args_len: usize = 0,
    has_raw_args: bool = false,
    cwd_buf: [512]u8 = undefined,
    cwd_len: usize = 0,
    env: [8]EnvEntry = @splat(EnvEntry{}),
    env_count: usize = 0,
    is_builtin: bool = false,

    pub fn name(self: *const ShellProfileConfig) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn shell(self: *const ShellProfileConfig) []const u8 {
        return self.shell_buf[0..self.shell_len];
    }

    pub fn cwd(self: *const ShellProfileConfig) []const u8 {
        return self.cwd_buf[0..self.cwd_len];
    }

    pub fn setName(self: *ShellProfileConfig, s: []const u8) void {
        setSlice(&self.name_buf, &self.name_len, s);
    }

    pub fn setShell(self: *ShellProfileConfig, s: []const u8) void {
        setSlice(&self.shell_buf, &self.shell_len, s);
    }

    pub fn setCwd(self: *ShellProfileConfig, s: []const u8) void {
        setSlice(&self.cwd_buf, &self.cwd_len, s);
    }

    pub fn clearArgs(self: *ShellProfileConfig) void {
        self.args_count = 0;
        self.has_raw_args = false;
        self.raw_args_len = 0;
    }

    pub fn addArg(self: *ShellProfileConfig, a: []const u8) bool {
        if (self.args_count >= self.args_bufs.len or a.len >= self.args_bufs[0].len) return false;
        setSlice(&self.args_bufs[self.args_count], &self.args_lens[self.args_count], a);
        self.args_count += 1;
        self.has_raw_args = false;
        return true;
    }

    pub fn setRawArgs(self: *ShellProfileConfig, raw: []const u8) void {
        setSlice(&self.raw_args_buf, &self.raw_args_len, raw);
        self.has_raw_args = (raw.len > 0);
        self.args_count = 0;
    }

    pub fn setEnv(self: *ShellProfileConfig, k: []const u8, v: []const u8) bool {
        return upsertEnv(&self.env, &self.env_count, k, v);
    }
};

pub const DiagSeverity = enum {
    warning,
    err,
};

pub const ValidationDiag = struct {
    line: u32 = 0,
    col: u32 = 0,
    severity: DiagSeverity = .warning,
    msg_buf: [224]u8 = undefined,
    msg_len: usize = 0,

    pub fn message(self: *const ValidationDiag) []const u8 {
        return self.msg_buf[0..self.msg_len];
    }
};

pub const DiagnosticReport = struct {
    syntax_ok: bool = true,
    validation_errors: u32 = 0,
    warnings: u32 = 0,
    count: usize = 0,
    items: [32]ValidationDiag = undefined,

    pub fn add(self: *DiagnosticReport, severity: DiagSeverity, line: u32, col: u32, msg: []const u8) void {
        if (severity == .err) self.validation_errors += 1 else self.warnings += 1;
        if (self.count >= self.items.len) return;
        var d: ValidationDiag = .{
            .line = line,
            .col = col,
            .severity = severity,
        };
        setSlice(&d.msg_buf, &d.msg_len, msg);
        self.items[self.count] = d;
        self.count += 1;
    }

    pub fn hasErrors(self: *const DiagnosticReport) bool {
        return !self.syntax_ok or self.validation_errors > 0;
    }
};

pub fn setSlice(buf: []u8, len_out: *usize, s: []const u8) void {
    const n = @min(s.len, buf.len - 1);
    if (n > 0) @memcpy(buf[0..n], s[0..n]);
    buf[n] = 0;
    len_out.* = n;
}

pub fn upsertEnv(entries: []EnvEntry, count: *usize, k: []const u8, v: []const u8) bool {
    for (entries[0..count.*]) |*e| {
        if (std.ascii.eqlIgnoreCase(e.key(), k)) {
            return e.set(k, v);
        }
    }
    if (count.* >= entries.len) return false;
    if (!entries[count.*].set(k, v)) return false;
    count.* += 1;
    return true;
}

pub const Config = struct {
    paste_mode: PasteMode = .auto,

    // Active shell/profile selection
    default_profile_buf: [64]u8 = undefined,
    default_profile_len: usize = 0,
    shell_override_buf: [512]u8 = undefined,
    shell_override_len: usize = 0,
    shell_args_override_buf: [1024]u8 = undefined,
    shell_args_override_len: usize = 0,
    has_shell_args_override: bool = false,
    working_directory_buf: [512]u8 = undefined,
    working_directory_len: usize = 0,

    env: [32]EnvEntry = @splat(EnvEntry{}),
    env_count: usize = 0,

    profiles: [16]ShellProfileConfig = undefined,
    profile_count: usize = 0,

    // Terminal settings
    conpty_backend: ConptyBackend = .inbox,
    graphics_enabled: bool = false,
    graphics_kitty: bool = true,
    graphics_iterm2: bool = true,
    graphics_session_cpu_mib: u16 = 48,
    graphics_session_gpu_mib: u16 = 32,
    graphics_process_cpu_mib: u16 = 128,
    graphics_process_gpu_mib: u16 = 96,
    shell_integration_enabled: bool = false,
    shell_integration_indicators: bool = false,
    shell_integration_command_text: bool = false,
    scrollback_lines: usize = 10000,
    scrollback_max_bytes: usize = 64 * 1024 * 1024,

    // Font settings
    font_family_buf: [128]u8 = undefined,
    font_family_len: usize = 0,
    font_fallback_buf: [128]u8 = undefined,
    font_fallback_len: usize = 0,
    font_size: f32 = 11.0,
    base_font_size: f32 = 11.0,
    font_weight: u32 = 400,
    enable_ligatures: bool = true,
    cell_spacing_x: i32 = 0,
    cell_spacing_y: i32 = 0,

    // Color & theme settings
    theme_buf: [64]u8 = undefined,
    theme_len: usize = 0,
    themes: [16]ThemeDef = undefined,
    theme_count: usize = 0,
    foreground_color: Rgb = .{ .r = 0xDC, .g = 0xE2, .b = 0xEE },
    background_color: Rgb = .{ .r = 0x11, .g = 0x13, .b = 0x18 },
    selection_background: Rgb = .{ .r = 0x3D, .g = 0x59, .b = 0xA1 },
    selection_foreground: ?Rgb = null,
    cursor_color: Rgb = .{ .r = 0x7A, .g = 0xA2, .b = 0xF7 },
    cursor_text_color: ?Rgb = null,
    palette: [16]Rgb = default_palette_16,

    // Cursor & bell settings
    cursor_style: CursorStyle = .block,
    cursor_blink: bool = false,
    bell_mode: BellMode = .visual,
    bell_duration_ms: u32 = 120,

    // Window & chrome settings
    width_dip: i32 = 1080,
    height_dip: i32 = 660,
    pos_x: ?i32 = null,
    pos_y: ?i32 = null,
    start_maximized: bool = false,
    padding_x: i32 = 8,
    padding_y: i32 = 6,
    title_bar_height: i32 = 28,
    window_control_size: i32 = 10,
    window_control_style: ControlStyle = .circle,
    decorations: DecorationsMode = .minimal,
    focus_mode: bool = false,
    fullscreen_start: bool = false,
    control_placement: ControlPlacement = .right,
    backdrop_mode: BackdropMode = .acrylic,
    background_opacity: f32 = 0.78,
    base_background_opacity: f32 = 0.78,
    title_mode: TitleMode = .concise,
    window_title_buf: [256]u8 = undefined,
    window_title_len: usize = 0,
    opaque_fallback: bool = false,

    // Security & keybinding settings
    paste_policy: PastePolicy = .warn_control,
    confirm_unsafe_paste: bool = true,
    allow_project_config: bool = false,
    key_bindings: [128]actions.KeyBinding = @splat(.{}),
    key_binding_count: usize = 0,

    // Tabs, panes & session management settings (Phase 4A)
    tab_visibility: TabVisibility = .auto,
    tab_placement: TabPlacement = .titlebar,
    tab_strip_height: i32 = 26,
    tab_max_width: i32 = 200,
    show_activity_indicators: bool = true,
    show_unread_indicator: bool = true,
    pane_min_cols: u16 = 16,
    pane_min_rows: u16 = 6,
    pane_splitter_width: i32 = 2,
    pane_inactive_dim: f32 = 0.14,
    pane_active_border_color: ?Rgb = null,
    pane_inactive_border_color: ?Rgb = null,
    max_sessions: u32 = 32,
    max_tabs: u32 = 16,
    max_panes_per_tab: u32 = 16,
    confirm_close_busy: bool = true,
    activity_cooldown_ms: u32 = 1500,

    // Search settings (Phase 4B)
    search_case_sensitive: bool = false,
    search_regex: bool = false,
    search_wrap: bool = true,
    search_scope: search_engine.SearchScope = .pane,
    search_highlight_color: Rgb = .{ .r = 0xE0, .g = 0xB8, .b = 0x72 },
    search_active_highlight_color: Rgb = .{ .r = 0x7A, .g = 0xA2, .b = 0xF7 },

    // Environment interoperability & desktop integration settings (Phase 4B)
    interop_enabled: bool = true,
    interop_discover_shells: bool = true,
    interop_discover_wsl: bool = true,
    interop_wsl_translation_timeout_ms: u32 = 400,
    desktop_file_drop: bool = true,
    desktop_path_quoting: PathQuotingStyle = .auto,
    desktop_confirm_external_links: bool = true,

    // Runtime / diagnostics options
    exit_on_child_exit: bool = true,
    diag_out_buf: [512]u8 = undefined,
    diag_out_len: usize = 0,

    pub fn initDefault() Config {
        // Paste policy remains independent of the optional review interaction.
        var cfg: Config = .{};
        setSlice(&cfg.default_profile_buf, &cfg.default_profile_len, "pwsh");
        setSlice(&cfg.font_family_buf, &cfg.font_family_len, "Cascadia Code");
        setSlice(&cfg.font_fallback_buf, &cfg.font_fallback_len, "JetBrainsMono NF");

        if (cfg.getOrCreateTheme("default")) |t| {
            t.foreground = cfg.foreground_color;
            t.background = cfg.background_color;
            t.selection_background = cfg.selection_background;
            t.cursor_color = cfg.cursor_color;
            t.palette_mask = 0xFFFF;
            t.palette = default_palette_16;
            t.is_builtin = true;
        }
        if (cfg.getOrCreateTheme("high_contrast")) |t| {
            t.foreground = .{ .r = 0xFF, .g = 0xFF, .b = 0xFF };
            t.background = .{ .r = 0x00, .g = 0x00, .b = 0x00 };
            t.selection_background = .{ .r = 0xFF, .g = 0xFF, .b = 0x00 };
            t.selection_foreground = .{ .r = 0x00, .g = 0x00, .b = 0x00 };
            t.cursor_color = .{ .r = 0x00, .g = 0xFF, .b = 0xFF };
            t.cursor_text_color = .{ .r = 0x00, .g = 0x00, .b = 0x00 };
            t.is_builtin = true;
        }

        for (actions.default_bindings) |db| {
            if (actions.parseChord(db.chord)) |chord| {
                _ = cfg.upsertKeyBinding(chord, db.action, false);
            }
        }

        cfg.addBuiltinProfile("pwsh", "pwsh", &.{"-NoLogo"});
        cfg.addBuiltinProfile("cmd", "cmd", &.{"/d"});
        cfg.addBuiltinProfile("git-bash", "git-bash", &.{ "--login", "-i" });
        cfg.addBuiltinProfile("msys2-bash", "msys2-bash", &.{ "--login", "-i" });
        cfg.addBuiltinProfile("msys2-fish", "msys2-fish", &.{"-l"});
        cfg.addBuiltinProfile("wsl-bash", "wsl-bash", &.{ "--exec", "bash", "-l" });
        cfg.addBuiltinProfile("wsl-fish", "wsl-fish", &.{ "--exec", "fish", "-l" });
        return cfg;
    }

    pub fn pasteModeForProfile(self: *const Config, profile_name: []const u8) PasteMode {
        if (self.findProfile(profile_name)) |profile| if (profile.paste_mode) |mode| return mode;
        return self.paste_mode;
    }

    fn addBuiltinProfile(self: *Config, p_name: []const u8, p_shell: []const u8, p_args: []const []const u8) void {
        const prof = self.getOrCreateProfile(p_name) orelse return;
        prof.setShell(p_shell);
        prof.clearArgs();
        for (p_args) |a| {
            _ = prof.addArg(a);
        }
        prof.is_builtin = true;
    }

    pub fn getOrCreateProfile(self: *Config, p_name: []const u8) ?*ShellProfileConfig {
        for (self.profiles[0..self.profile_count]) |*p| {
            if (std.ascii.eqlIgnoreCase(p.name(), p_name)) return p;
        }
        if (self.profile_count >= self.profiles.len) return null;
        var np: ShellProfileConfig = .{};
        np.setName(p_name);
        self.profiles[self.profile_count] = np;
        self.profile_count += 1;
        return &self.profiles[self.profile_count - 1];
    }

    pub fn findProfile(self: *const Config, p_name: []const u8) ?*const ShellProfileConfig {
        for (self.profiles[0..self.profile_count]) |*p| {
            if (std.ascii.eqlIgnoreCase(p.name(), p_name)) return p;
        }
        return null;
    }

    pub fn defaultProfile(self: *const Config) []const u8 {
        return self.default_profile_buf[0..self.default_profile_len];
    }

    pub fn workingDirectory(self: *const Config) []const u8 {
        return self.working_directory_buf[0..self.working_directory_len];
    }

    pub fn fontFamily(self: *const Config) []const u8 {
        return self.font_family_buf[0..self.font_family_len];
    }

    pub fn fontFallback(self: *const Config) ?[]const u8 {
        if (self.font_fallback_len == 0) return null;
        return self.font_fallback_buf[0..self.font_fallback_len];
    }

    pub fn windowTitle(self: *const Config) ?[]const u8 {
        if (self.window_title_len == 0) return null;
        return self.window_title_buf[0..self.window_title_len];
    }

    pub fn diagOut(self: *const Config) ?[]const u8 {
        if (self.diag_out_len == 0) return null;
        return self.diag_out_buf[0..self.diag_out_len];
    }

    pub fn setEnvKv(self: *Config, kv: []const u8) bool {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse return false;
        if (eq == 0) return false;
        return upsertEnv(&self.env, &self.env_count, kv[0..eq], kv[eq + 1 ..]);
    }

    pub fn showTitleBar(self: *const Config) bool {
        return !self.focus_mode and self.decorations != .none;
    }

    pub fn showTabBar(self: *const Config, tab_count: usize, runtime_tab_bar_hidden: bool) bool {
        if (self.focus_mode or runtime_tab_bar_hidden) return false;
        return switch (self.tab_visibility) {
            .always => true,
            .never => false,
            .auto => tab_count > 1,
        };
    }

    pub fn effectiveTabPlacement(self: *const Config) TabPlacement {
        if (self.tab_placement == .titlebar and !self.showTitleBar()) return .top;
        return self.tab_placement;
    }

    pub fn themeName(self: *const Config) ?[]const u8 {
        if (self.theme_len == 0) return null;
        return self.theme_buf[0..self.theme_len];
    }

    pub fn getOrCreateTheme(self: *Config, t_name: []const u8) ?*ThemeDef {
        for (self.themes[0..self.theme_count]) |*t| {
            if (std.ascii.eqlIgnoreCase(t.name(), t_name)) return t;
        }
        if (self.theme_count >= self.themes.len) return null;
        var nt: ThemeDef = .{};
        nt.setName(t_name);
        self.themes[self.theme_count] = nt;
        self.theme_count += 1;
        return &self.themes[self.theme_count - 1];
    }

    pub fn findTheme(self: *const Config, t_name: []const u8) ?*const ThemeDef {
        for (self.themes[0..self.theme_count]) |*t| {
            if (std.ascii.eqlIgnoreCase(t.name(), t_name)) return t;
        }
        return null;
    }

    pub fn applyThemeByName(self: *Config, t_name: []const u8) bool {
        const th = self.findTheme(t_name) orelse return false;
        if (th.foreground) |c| self.foreground_color = c;
        if (th.background) |c| self.background_color = c;
        if (th.selection_background) |c| self.selection_background = c;
        if (th.selection_foreground) |c| self.selection_foreground = c;
        if (th.cursor_color) |c| self.cursor_color = c;
        if (th.cursor_text_color) |c| self.cursor_text_color = c;
        for (0..16) |idx| {
            if ((th.palette_mask & (@as(u16, 1) << @intCast(idx))) != 0) {
                self.palette[idx] = th.palette[idx];
            }
        }
        setSlice(&self.theme_buf, &self.theme_len, t_name);
        return true;
    }

    pub const BindInsertStatus = enum { added, replaced_default, conflict, capacity_full };

    pub fn upsertKeyBinding(self: *Config, chord: actions.KeyChord, action: actions.ActionId, is_user: bool) BindInsertStatus {
        for (self.key_bindings[0..self.key_binding_count]) |*b| {
            if (b.chord.eql(chord)) {
                if (is_user and b.is_user) {
                    return .conflict;
                }
                b.action = action;
                b.is_user = is_user;
                return .replaced_default;
            }
        }
        if (self.key_binding_count >= self.key_bindings.len) return .capacity_full;
        self.key_bindings[self.key_binding_count] = .{
            .chord = chord,
            .action = action,
            .is_user = is_user,
        };
        self.key_binding_count += 1;
        return .added;
    }

    pub fn matchKeyBinding(self: *const Config, ghostty_mods: u16, vk: u16) ?actions.ActionId {
        const amods = actions.ghosttyModsToActionMods(ghostty_mods);
        const target: actions.KeyChord = .{ .mods = amods, .vk = vk };
        for (self.key_bindings[0..self.key_binding_count]) |b| {
            if (b.chord.eql(target) and b.action != .none and !b.action.isReservedFuture()) {
                return b.action;
            }
        }
        return null;
    }

    pub fn isExplicitlyUnbound(self: *const Config, ghostty_mods: u16, vk: u16) bool {
        const target: actions.KeyChord = .{ .mods = actions.ghosttyModsToActionMods(ghostty_mods), .vk = vk };
        for (self.key_bindings[0..self.key_binding_count]) |b| {
            if (b.chord.eql(target)) return b.is_user and b.action == .none;
        }
        return false;
    }
};
