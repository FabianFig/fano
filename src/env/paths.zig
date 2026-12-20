const std = @import("std");
const classify = @import("classify.zig");

pub const PathForm = enum {
    windows_drive,
    windows_unc_wsl,
    windows_unc_other,
    wsl_mount,
    cygdrive,
    msys_drive,
    posix_root,
    relative_or_unknown,
};

pub const TranslationFailure = enum {
    none,
    empty_path,
    unsafe_control_char,
    no_drive_or_root_mapping,
    ambiguous_wsl_distro,
    msys_root_unknown,
    unsupported_unc,
    buffer_overflow,

    pub fn description(self: TranslationFailure) []const u8 {
        return switch (self) {
            .none => "",
            .empty_path => "empty path",
            .unsafe_control_char => "rejected control character in path",
            .no_drive_or_root_mapping => "path has no Windows/POSIX root mapping",
            .ambiguous_wsl_distro => "WSL distro name required or mismatches target UNC distro",
            .msys_root_unknown => "MSYS2/Git Bash root directory is unknown for POSIX '/' translation",
            .unsupported_unc => "non-WSL Windows UNC paths cannot be translated reliably to POSIX",
            .buffer_overflow => "translated path exceeds 511-byte limit",
        };
    }
};

pub const TranslationContext = struct {
    kind: classify.EnvironmentKind = .windows_native,
    distro_name: ?[]const u8 = null,
    msys_root: ?[]const u8 = null,
};

pub const TranslationResult = struct {
    ok: bool = false,
    path_buf: [512]u8 = undefined,
    path_len: usize = 0,
    lossy: bool = false,
    failure: TranslationFailure = .none,
    note_buf: [128]u8 = undefined,
    note_len: usize = 0,

    pub fn path(self: *const TranslationResult) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    pub fn note(self: *const TranslationResult) []const u8 {
        return self.note_buf[0..self.note_len];
    }

    fn setOk(p: []const u8, lossy: bool, n: []const u8) TranslationResult {
        var r: TranslationResult = .{ .ok = true, .lossy = lossy };
        if (p.len >= r.path_buf.len) {
            return setErr(.buffer_overflow, n);
        }
        @memcpy(r.path_buf[0..p.len], p);
        r.path_len = p.len;
        const nl = @min(n.len, r.note_buf.len);
        if (nl > 0) @memcpy(r.note_buf[0..nl], n[0..nl]);
        r.note_len = nl;
        return r;
    }

    fn setErr(f: TranslationFailure, n: []const u8) TranslationResult {
        var r: TranslationResult = .{ .ok = false, .failure = f };
        const msg = if (n.len > 0) n else f.description();
        const nl = @min(msg.len, r.note_buf.len);
        if (nl > 0) @memcpy(r.note_buf[0..nl], msg[0..nl]);
        r.note_len = nl;
        return r;
    }
};

fn hasUnsafeControl(s: []const u8) bool {
    for (s) |b| {
        if (b == 0 or b == '\r' or b == '\n' or b < 0x20 or b == 0x7F) return true;
    }
    return false;
}

const WslUncParts = struct {
    distro: []const u8,
    posix_tail: []const u8,
};

fn parseWslUnc(raw: []const u8) ?WslUncParts {
    const prefixes = [_][]const u8{ "\\\\wsl.localhost\\", "\\\\wsl$\\", "//wsl.localhost/", "//wsl$/" };
    for (prefixes) |pre| {
        if (raw.len > pre.len and std.ascii.startsWithIgnoreCase(raw, pre)) {
            const after = raw[pre.len..];
            if (std.mem.indexOfAny(u8, after, "\\/")) |sep| {
                const distro = after[0..sep];
                const tail = after[sep..];
                if (distro.len > 0) return .{ .distro = distro, .posix_tail = tail };
            } else if (after.len > 0) {
                return .{ .distro = after, .posix_tail = "/" };
            }
        }
    }
    return null;
}

pub fn classifyPath(raw_in: []const u8) PathForm {
    const raw = std.mem.trim(u8, raw_in, " \t");
    if (raw.len == 0) return .relative_or_unknown;

    if (parseWslUnc(raw) != null) return .windows_unc_wsl;
    if (std.mem.startsWith(u8, raw, "\\\\") or std.mem.startsWith(u8, raw, "//")) return .windows_unc_other;

    if (raw.len >= 2 and std.ascii.isAlphabetic(raw[0]) and raw[1] == ':') {
        if (raw.len == 2 or raw[2] == '\\' or raw[2] == '/') return .windows_drive;
    }

    if (std.ascii.startsWithIgnoreCase(raw, "/mnt/") and raw.len >= 6 and std.ascii.isAlphabetic(raw[5])) {
        if (raw.len == 6 or raw[6] == '/') return .wsl_mount;
    }
    if (std.ascii.startsWithIgnoreCase(raw, "/cygdrive/") and raw.len >= 11 and std.ascii.isAlphabetic(raw[10])) {
        if (raw.len == 11 or raw[11] == '/') return .cygdrive;
    }
    if (raw.len >= 2 and raw[0] == '/' and std.ascii.isAlphabetic(raw[1])) {
        if (raw.len == 2 or raw[2] == '/') return .msys_drive;
    }
    if (raw[0] == '/') return .posix_root;
    return .relative_or_unknown;
}

fn formatWindowsDriveWithRest(drive_ch: u8, rest_in: []const u8, note: []const u8) TranslationResult {
    var buf: [512]u8 = undefined;
    buf[0] = std.ascii.toUpper(drive_ch);
    buf[1] = ':';
    var len: usize = 2;
    const trimmed_rest = std.mem.trimStart(u8, rest_in, "\\/");
    if (trimmed_rest.len == 0) {
        buf[2] = '\\';
        len = 3;
    } else {
        buf[2] = '\\';
        len = 3;
        var prev_sep = true;
        for (trimmed_rest) |ch| {
            const mapped: u8 = if (ch == '/') '\\' else ch;
            if (mapped == '\\' and prev_sep) continue;
            prev_sep = (mapped == '\\');
            if (len + 1 >= buf.len) return TranslationResult.setErr(.buffer_overflow, "");
            buf[len] = mapped;
            len += 1;
        }
        if (len > 3 and buf[len - 1] == '\\') len -= 1;
    }
    return TranslationResult.setOk(buf[0..len], false, note);
}

fn formatPosixMountWithRest(prefix: []const u8, drive_ch: u8, rest_in: []const u8, note: []const u8) TranslationResult {
    var buf: [512]u8 = undefined;
    var pos: usize = 0;
    if (prefix.len + 2 >= buf.len) return TranslationResult.setErr(.buffer_overflow, "");
    @memcpy(buf[pos .. pos + prefix.len], prefix);
    pos += prefix.len;
    buf[pos] = std.ascii.toLower(drive_ch);
    pos += 1;

    const trimmed = std.mem.trimStart(u8, rest_in, "\\/");
    if (trimmed.len > 0) {
        buf[pos] = '/';
        pos += 1;
        var prev_sep = true;
        for (trimmed) |ch| {
            const mapped: u8 = if (ch == '\\') '/' else ch;
            if (mapped == '/' and prev_sep) continue;
            prev_sep = (mapped == '/');
            if (pos + 1 >= buf.len) return TranslationResult.setErr(.buffer_overflow, "");
            buf[pos] = mapped;
            pos += 1;
        }
        if (pos > prefix.len + 2 and buf[pos - 1] == '/') pos -= 1;
    }
    return TranslationResult.setOk(buf[0..pos], false, note);
}

fn normalizePosixSeparators(raw: []const u8, out_buf: *[512]u8) ?[]const u8 {
    if (raw.len == 0 or raw.len >= out_buf.len) return null;
    var pos: usize = 0;
    var prev_slash = false;
    for (raw) |ch| {
        const m: u8 = if (ch == '\\') '/' else ch;
        if (m == '/' and prev_slash) continue;
        prev_slash = (m == '/');
        out_buf[pos] = m;
        pos += 1;
    }
    if (pos > 1 and out_buf[pos - 1] == '/') pos -= 1;
    return out_buf[0..pos];
}

pub fn toWindowsPath(raw_in: []const u8, src_ctx: TranslationContext) TranslationResult {
    const raw = std.mem.trim(u8, raw_in, " \t");
    if (raw.len == 0) return TranslationResult.setErr(.empty_path, "");
    if (hasUnsafeControl(raw)) return TranslationResult.setErr(.unsafe_control_char, "");

    switch (classifyPath(raw)) {
        .windows_drive => return formatWindowsDriveWithRest(raw[0], raw[2..], "normalized Windows path"),
        .windows_unc_wsl => {
            const parts = parseWslUnc(raw).?;
            var buf: [512]u8 = undefined;
            const head = std.fmt.bufPrint(&buf, "\\\\wsl.localhost\\{s}", .{parts.distro}) catch return TranslationResult.setErr(.buffer_overflow, "");
            var pos = head.len;
            for (parts.posix_tail) |ch| {
                const m: u8 = if (ch == '/') '\\' else ch;
                if (pos + 1 >= buf.len) return TranslationResult.setErr(.buffer_overflow, "");
                buf[pos] = m;
                pos += 1;
            }
            if (pos > head.len + 1 and buf[pos - 1] == '\\') pos -= 1;
            return TranslationResult.setOk(buf[0..pos], false, "normalized WSL UNC path");
        },
        .windows_unc_other => {
            var buf: [512]u8 = undefined;
            if (raw.len >= buf.len) return TranslationResult.setErr(.buffer_overflow, "");
            for (raw, 0..) |ch, i| buf[i] = if (ch == '/') '\\' else ch;
            return TranslationResult.setOk(buf[0..raw.len], false, "normalized UNC path");
        },
        .wsl_mount => return formatWindowsDriveWithRest(raw[5], raw[6..], "mapped /mnt/<drive> to Windows drive"),
        .cygdrive => return formatWindowsDriveWithRest(raw[10], raw[11..], "mapped /cygdrive/<drive> to Windows drive"),
        .msys_drive => return formatWindowsDriveWithRest(raw[1], raw[2..], "mapped MSYS /<drive> to Windows drive"),
        .posix_root => {
            if (src_ctx.kind == .wsl) {
                const d = src_ctx.distro_name orelse return TranslationResult.setErr(.ambiguous_wsl_distro, "specify WSL distro to map Linux root to \\\\wsl.localhost\\<distro>");
                var buf: [512]u8 = undefined;
                const head = std.fmt.bufPrint(&buf, "\\\\wsl.localhost\\{s}", .{d}) catch return TranslationResult.setErr(.buffer_overflow, "");
                var pos = head.len;
                for (raw) |ch| {
                    const m: u8 = if (ch == '/') '\\' else ch;
                    if (pos + 1 >= buf.len) return TranslationResult.setErr(.buffer_overflow, "");
                    buf[pos] = m;
                    pos += 1;
                }
                if (pos > head.len + 1 and buf[pos - 1] == '\\') pos -= 1;
                return TranslationResult.setOk(buf[0..pos], true, "mapped WSL root via \\\\wsl.localhost");
            }
            if (src_ctx.kind == .msys2 or src_ctx.kind == .git_bash) {
                const root = src_ctx.msys_root orelse return TranslationResult.setErr(.msys_root_unknown, "");
                var buf: [512]u8 = undefined;
                const clean_root = std.mem.trimEnd(u8, root, "\\/");
                var pos: usize = clean_root.len;
                if (pos + raw.len + 2 >= buf.len) return TranslationResult.setErr(.buffer_overflow, "");
                @memcpy(buf[0..clean_root.len], clean_root);
                for (raw) |ch| {
                    buf[pos] = if (ch == '/') '\\' else ch;
                    pos += 1;
                }
                if (pos > clean_root.len + 1 and buf[pos - 1] == '\\') pos -= 1;
                return TranslationResult.setOk(buf[0..pos], true, "mapped MSYS/Git virtual POSIX root");
            }
            return TranslationResult.setErr(.no_drive_or_root_mapping, "");
        },
        .relative_or_unknown => return TranslationResult.setErr(.no_drive_or_root_mapping, ""),
    }
}

pub fn toWslPath(raw_in: []const u8, target_ctx: TranslationContext) TranslationResult {
    const raw = std.mem.trim(u8, raw_in, " \t");
    if (raw.len == 0) return TranslationResult.setErr(.empty_path, "");
    if (hasUnsafeControl(raw)) return TranslationResult.setErr(.unsafe_control_char, "");

    switch (classifyPath(raw)) {
        .windows_drive => return formatPosixMountWithRest("/mnt/", raw[0], raw[2..], "mapped Windows drive to /mnt/<drive>"),
        .wsl_mount => return formatPosixMountWithRest("/mnt/", raw[5], raw[6..], "normalized WSL /mnt path"),
        .cygdrive => return formatPosixMountWithRest("/mnt/", raw[10], raw[11..], "mapped /cygdrive to /mnt"),
        .msys_drive => return formatPosixMountWithRest("/mnt/", raw[1], raw[2..], "mapped MSYS drive to /mnt"),
        .windows_unc_wsl => {
            const parts = parseWslUnc(raw).?;
            if (target_ctx.distro_name) |td| {
                if (!std.ascii.eqlIgnoreCase(parts.distro, td)) {
                    return TranslationResult.setErr(.ambiguous_wsl_distro, "UNC distro does not match target WSL distro");
                }
            }
            var buf: [512]u8 = undefined;
            const norm = normalizePosixSeparators(parts.posix_tail, &buf) orelse "/";
            return TranslationResult.setOk(norm, false, "extracted native WSL path from UNC");
        },
        .windows_unc_other => return TranslationResult.setErr(.unsupported_unc, ""),
        .posix_root => {
            var buf: [512]u8 = undefined;
            const norm = normalizePosixSeparators(raw, &buf) orelse return TranslationResult.setErr(.buffer_overflow, "");
            return TranslationResult.setOk(norm, false, "preserved POSIX path");
        },
        .relative_or_unknown => return TranslationResult.setErr(.no_drive_or_root_mapping, ""),
    }
}

pub fn toMsysPosixPath(raw_in: []const u8, use_cygdrive: bool) TranslationResult {
    const raw = std.mem.trim(u8, raw_in, " \t");
    if (raw.len == 0) return TranslationResult.setErr(.empty_path, "");
    if (hasUnsafeControl(raw)) return TranslationResult.setErr(.unsafe_control_char, "");

    const prefix: []const u8 = if (use_cygdrive) "/cygdrive/" else "/";
    switch (classifyPath(raw)) {
        .windows_drive => return formatPosixMountWithRest(prefix, raw[0], raw[2..], "mapped Windows drive to MSYS/Git POSIX"),
        .wsl_mount => return formatPosixMountWithRest(prefix, raw[5], raw[6..], "mapped WSL /mnt to MSYS/Git POSIX"),
        .cygdrive => return formatPosixMountWithRest(prefix, raw[10], raw[11..], "normalized /cygdrive path"),
        .msys_drive => return formatPosixMountWithRest(prefix, raw[1], raw[2..], "normalized MSYS drive path"),
        .posix_root => {
            var buf: [512]u8 = undefined;
            const norm = normalizePosixSeparators(raw, &buf) orelse return TranslationResult.setErr(.buffer_overflow, "");
            return TranslationResult.setOk(norm, false, "preserved MSYS virtual POSIX path");
        },
        .windows_unc_wsl, .windows_unc_other => return TranslationResult.setErr(.unsupported_unc, ""),
        .relative_or_unknown => return TranslationResult.setErr(.no_drive_or_root_mapping, ""),
    }
}

pub fn translateForEnvironment(
    raw_in: []const u8,
    src_ctx: TranslationContext,
    target_ctx: TranslationContext,
) TranslationResult {
    return switch (target_ctx.kind) {
        .windows_native => toWindowsPath(raw_in, src_ctx),
        .wsl => toWslPath(raw_in, target_ctx),
        .git_bash, .msys2 => toMsysPosixPath(raw_in, false),
        .unknown => toWindowsPath(raw_in, src_ctx),
    };
}
