const std = @import("std");
const win32 = @import("../platform/win32.zig");
const schema = @import("../config/schema.zig");
const selection = @import("../input/selection.zig");
const Session = @import("../terminal/session.zig").Session;
const classify = @import("classify.zig");
const paths = @import("paths.zig");
const quoting = @import("quoting.zig");

pub const HyperlinkValidationError = error{
    EmptyUri,
    ControlCharacterInUri,
    UnsupportedOrUnsafeScheme,
    UriTooLong,
};

pub const HyperlinkCheck = struct {
    allowed: bool = false,
    scheme: []const u8 = "",
    reason: []const u8 = "",
};

/// Enforces an explicit safe-scheme allowlist (`https://`, `http://`, `mailto:`)
/// and rejects scriptable/local/SMB/arbitrary command URI schemes (`file://`,
/// `javascript:`, `ms-msdt:`, `search-ms:`, `vbscript:`, `data:`, `\\...`).
pub fn validateHyperlinkUri(raw_uri: []const u8) HyperlinkCheck {
    const uri = std.mem.trim(u8, raw_uri, " \t");
    if (uri.len == 0) {
        return .{ .allowed = false, .reason = "empty URI" };
    }
    if (uri.len > 2048) {
        return .{ .allowed = false, .reason = "URI exceeds 2048-byte safety bound" };
    }
    for (uri) |b| {
        if (b < 0x20 or b == 0x7F or b == '"' or b == '\r' or b == '\n') {
            return .{ .allowed = false, .reason = "URI contains unsafe control character or quote" };
        }
    }

    if (std.ascii.startsWithIgnoreCase(uri, "https://")) {
        if (uri.len <= "https://".len) return .{ .allowed = false, .reason = "missing HTTPS host" };
        return .{ .allowed = true, .scheme = "https" };
    }
    if (std.ascii.startsWithIgnoreCase(uri, "http://")) {
        if (uri.len <= "http://".len) return .{ .allowed = false, .reason = "missing HTTP host" };
        return .{ .allowed = true, .scheme = "http" };
    }
    if (std.ascii.startsWithIgnoreCase(uri, "mailto:")) {
        if (uri.len <= "mailto:".len) return .{ .allowed = false, .reason = "missing mailto address" };
        return .{ .allowed = true, .scheme = "mailto" };
    }

    return .{ .allowed = false, .reason = "blocked non-allowlisted URI scheme (only https, http, mailto allowed)" };
}

pub fn openHyperlinkSafe(allocator: std.mem.Allocator, hwnd: win32.HWND, raw_uri: []const u8, require_confirm: bool) HyperlinkCheck {
    const chk = validateHyperlinkUri(raw_uri);
    if (!chk.allowed) return chk;
    const uri = std.mem.trim(u8, raw_uri, " \t");

    if (require_confirm and hwnd != null) {
        var msg_buf: [512]u8 = undefined;
        const preview = if (uri.len > 180) uri[0..180] else uri;
        const msg = std.fmt.bufPrint(&msg_buf, "Open external {s} hyperlink?\n\n{s}", .{ chk.scheme, preview }) catch "Open external hyperlink?";
        var wmsg: [540:0]u16 = undefined;
        const wn = std.unicode.utf8ToUtf16Le(&wmsg, msg) catch 0;
        wmsg[wn] = 0;
        const wcap = std.unicode.utf8ToUtf16LeStringLiteral("Confirm External Hyperlink");
        if (win32.MessageBoxW(hwnd, @ptrCast(&wmsg), wcap, win32.MB_YESNO | win32.MB_ICONWARNING | win32.MB_DEFBUTTON2) != win32.IDYES) {
            return .{ .allowed = false, .scheme = chk.scheme, .reason = "cancelled by user" };
        }
    }

    const uri_w = std.unicode.utf8ToUtf16LeAllocZ(allocator, uri) catch {
        return .{ .allowed = false, .reason = "UTF-16 conversion failed" };
    };
    defer allocator.free(uri_w);
    const op_w = std.unicode.utf8ToUtf16LeStringLiteral("open");
    const rc = win32.ShellExecuteW(hwnd, op_w, uri_w.ptr, null, null, win32.SW_SHOW);
    if (rc <= 32) {
        return .{ .allowed = false, .scheme = chk.scheme, .reason = "ShellExecuteW rejected URI" };
    }
    return chk;
}

pub fn formatTranslatedPathsForSession(
    allocator: std.mem.Allocator,
    sess: *Session,
    raw_paths: []const []const u8,
    quoting_style: schema.PathQuotingStyle,
    quote_paths: bool,
) ![]u8 {
    if (raw_paths.len == 0) return error.EmptyPaths;
    const env_snap = sess.getEnvironmentSnapshot();
    const target_ctx: paths.TranslationContext = .{
        .kind = env_snap.kind,
        .distro_name = env_snap.distroName(),
        .msys_root = env_snap.msysRoot(),
    };
    const src_ctx: paths.TranslationContext = .{ .kind = .windows_native };

    var translated_list = std.ArrayList([]u8).empty;
    defer {
        for (translated_list.items) |it| allocator.free(it);
        translated_list.deinit(allocator);
    }

    for (raw_paths) |rp| {
        const tr = paths.translateForEnvironment(rp, src_ctx, target_ctx);
        if (!tr.ok) return error.PathTranslationFailed;
        const duped = try allocator.dupe(u8, tr.path());
        try translated_list.append(allocator, duped);
    }

    if (!quote_paths) {
        var joined = std.ArrayList(u8).empty;
        errdefer joined.deinit(allocator);
        for (translated_list.items, 0..) |item, i| {
            if (i > 0) try joined.append(allocator, ' ');
            try joined.appendSlice(allocator, item);
        }
        return joined.toOwnedSlice(allocator);
    }

    const qt = quoting.resolveEffectiveQuoting(quoting_style, env_snap.kind, env_snap.shellName());
    return quoting.quoteMultiplePaths(allocator, translated_list.items, qt);
}

pub fn preparePathsPasteChecked(
    allocator: std.mem.Allocator,
    hwnd: win32.HWND,
    sess: *Session,
    raw_paths: []const []const u8,
    quoting_style: schema.PathQuotingStyle,
) ![]u8 {
    const formatted = try formatTranslatedPathsForSession(allocator, sess, raw_paths, quoting_style, true);
    errdefer allocator.free(formatted);

    // Apply Phase 3B/4B paste inspection before delivering to shell; NEVER appends Enter.
    // Callers MUST revalidate session lifetime via stable session ID after this modal return.
    const policy = sess.cfg.paste_policy;
    const confirm = sess.cfg.confirm_unsafe_paste;
    if (!selection.confirmUnsafePasteDialog(hwnd, policy, confirm, formatted)) {
        return error.PasteCancelled;
    }
    return formatted;
}

pub fn insertPathsIntoSessionChecked(
    allocator: std.mem.Allocator,
    hwnd: win32.HWND,
    sess: *Session,
    raw_paths: []const []const u8,
    quoting_style: schema.PathQuotingStyle,
) ![]u8 {
    const formatted = try preparePathsPasteChecked(allocator, hwnd, sess, raw_paths, quoting_style);
    errdefer allocator.free(formatted);
    selection.pasteTextUtf8(sess, formatted);
    return formatted;
}

pub const ExplorerLaunchResult = struct {
    ok: bool = false,
    resolved_buf: [512]u8 = undefined,
    resolved_len: usize = 0,
    error_msg: []const u8 = "",

    pub fn resolvedPath(self: *const ExplorerLaunchResult) []const u8 {
        return self.resolved_buf[0..self.resolved_len];
    }
};

pub fn resolveSessionDirectoryForExplorer(sess: *Session) ExplorerLaunchResult {
    var out: ExplorerLaunchResult = .{};
    var cwd_buf: [512]u8 = undefined;
    const best = sess.getBestCwd(&cwd_buf) orelse {
        out.error_msg = "session working directory unavailable";
        return out;
    };
    const env_snap = sess.getEnvironmentSnapshot();
    const tr = paths.toWindowsPath(best.path, .{
        .kind = env_snap.kind,
        .distro_name = env_snap.distroName(),
        .msys_root = env_snap.msysRoot(),
    });
    if (!tr.ok) {
        out.error_msg = if (tr.note().len > 0) tr.note() else tr.failure.description();
        return out;
    }

    const win_path = tr.path();
    // Allow local validated directories OR valid local UNC \\wsl.localhost\<distro>\... directories
    const is_wsl_unc = paths.classifyPath(win_path) == .windows_unc_wsl;
    var wbuf: [512:0]u16 = undefined;
    const wn = std.unicode.utf8ToUtf16Le(&wbuf, win_path) catch {
        out.error_msg = "UTF-16 conversion error";
        return out;
    };
    wbuf[wn] = 0;
    const attr = win32.GetFileAttributesW(@ptrCast(&wbuf));
    if (!is_wsl_unc and (attr == win32.INVALID_FILE_ATTRIBUTES or (attr & win32.FILE_ATTRIBUTE_DIRECTORY) == 0)) {
        out.error_msg = "target directory does not exist locally";
        return out;
    }

    out.ok = true;
    schema.setSlice(&out.resolved_buf, &out.resolved_len, win_path);
    return out;
}

pub fn openSessionDirectoryInExplorer(allocator: std.mem.Allocator, hwnd: win32.HWND, sess: *Session) ExplorerLaunchResult {
    const res = resolveSessionDirectoryForExplorer(sess);
    if (!res.ok) return res;
    const dir_w = std.unicode.utf8ToUtf16LeAllocZ(allocator, res.resolvedPath()) catch {
        var fail = res;
        fail.ok = false;
        fail.error_msg = "UTF-16 allocation failed";
        return fail;
    };
    defer allocator.free(dir_w);
    const op_w = std.unicode.utf8ToUtf16LeStringLiteral("explore");
    const rc = win32.ShellExecuteW(hwnd, op_w, dir_w.ptr, null, null, win32.SW_SHOW);
    if (rc <= 32) {
        var fail = res;
        fail.ok = false;
        fail.error_msg = "ShellExecuteW failed to open Explorer";
        return fail;
    }
    return res;
}

pub fn copyPathTranslatedToClipboard(
    allocator: std.mem.Allocator,
    hwnd: win32.HWND,
    raw_path: []const u8,
    src_ctx: paths.TranslationContext,
    target_ctx: paths.TranslationContext,
) paths.TranslationResult {
    const tr = paths.translateForEnvironment(raw_path, src_ctx, target_ctx);
    if (!tr.ok) return tr;
    _ = selection.copyUtf8ToClipboard(allocator, hwnd, tr.path());
    return tr;
}

pub fn promptUserForFileUtf8(allocator: std.mem.Allocator, hwnd: win32.HWND) ?[]u8 {
    var file_buf: [512]u16 = std.mem.zeroes([512]u16);
    var ofn: win32.OPENFILENAMEW = .{
        .hwndOwner = hwnd,
        .lpstrFile = &file_buf,
        .nMaxFile = @intCast(file_buf.len),
        .lpstrTitle = std.unicode.utf8ToUtf16LeStringLiteral("Insert Path"),
        .Flags = win32.OFN_FILEMUSTEXIST | win32.OFN_PATHMUSTEXIST | win32.OFN_NOCHANGEDIR,
    };
    if (win32.GetOpenFileNameW(&ofn) == 0) return null;
    const len = std.mem.indexOfScalar(u16, &file_buf, 0) orelse return null;
    if (len == 0) return null;
    return std.unicode.utf16LeToUtf8Alloc(allocator, file_buf[0..len]) catch null;
}
