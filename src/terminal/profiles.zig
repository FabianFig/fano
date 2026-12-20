const std = @import("std");
const win32 = @import("../platform/win32.zig");
const schema = @import("../config/schema.zig");

pub const ProfileStatus = struct {
    name: []const u8,
    shell_spec: []const u8,
    resolved_path: ?[]u8 = null,
    available: bool = false,
    note: []const u8 = "",

    pub fn deinit(self: *ProfileStatus, allocator: std.mem.Allocator) void {
        if (self.resolved_path) |p| allocator.free(p);
    }
};

pub const ResolvedLaunch = struct {
    allocator: std.mem.Allocator,
    profile_name: []u8,
    exe_path: []u8,
    cmdline_utf8: []u8,
    cwd_utf8: ?[]u8,
    env_entries: [40]schema.EnvEntry = @splat(schema.EnvEntry{}),
    env_count: usize = 0,

    pub fn deinit(self: *ResolvedLaunch) void {
        self.allocator.free(self.profile_name);
        self.allocator.free(self.exe_path);
        self.allocator.free(self.cmdline_utf8);
        if (self.cwd_utf8) |c| self.allocator.free(c);
    }
};

pub fn searchExe(allocator: std.mem.Allocator, exe_name_utf8: []const u8) ![]u8 {
    const exe_w = try std.unicode.utf8ToUtf16LeAllocZ(allocator, exe_name_utf8);
    defer allocator.free(exe_w);
    var out_w: [512]u16 = undefined;
    const len = win32.SearchPathW(null, exe_w.ptr, null, @intCast(out_w.len), &out_w, null);
    if (len == 0 or len >= out_w.len) return error.ExecutableNotFound;
    return std.unicode.utf16LeToUtf8Alloc(allocator, out_w[0..len]);
}

pub fn fileExists(io: std.Io, path: []const u8) bool {
    if (path.len == 0) return false;
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

pub fn hasRegisteredWslDistro() bool {
    const subkey = std.unicode.utf8ToUtf16LeStringLiteral("Software\\Microsoft\\Windows\\CurrentVersion\\Lxss");
    var hkey: win32.HANDLE = null;
    if (win32.RegOpenKeyExW(win32.HKEY_CURRENT_USER, subkey, 0, win32.KEY_READ, &hkey) != 0) {
        return false;
    }
    defer _ = win32.RegCloseKey(hkey);

    var name_buf: [256]u16 = undefined;
    var name_len: win32.DWORD = @intCast(name_buf.len);
    const res = win32.RegEnumKeyExW(hkey, 0, &name_buf, &name_len, null, null, null, null);
    return res == 0;
}

pub fn resolveShellExecutable(allocator: std.mem.Allocator, io: std.Io, shell_spec: []const u8) ![]u8 {
    if (std.ascii.eqlIgnoreCase(shell_spec, "pwsh")) {
        return searchExe(allocator, "pwsh.exe") catch searchExe(allocator, "powershell.exe");
    } else if (std.ascii.eqlIgnoreCase(shell_spec, "powershell")) {
        return searchExe(allocator, "powershell.exe");
    } else if (std.ascii.eqlIgnoreCase(shell_spec, "cmd")) {
        return searchExe(allocator, "cmd.exe");
    } else if (std.ascii.eqlIgnoreCase(shell_spec, "git-bash") or std.ascii.eqlIgnoreCase(shell_spec, "gitbash")) {
        const candidates = [_][]const u8{
            "C:\\Program Files\\Git\\bin\\bash.exe",
            "C:\\Program Files (x86)\\Git\\bin\\bash.exe",
        };
        for (candidates) |cand| {
            if (fileExists(io, cand)) return allocator.dupe(u8, cand);
        }
        return error.ExecutableNotFound;
    } else if (std.ascii.eqlIgnoreCase(shell_spec, "msys2-bash")) {
        const candidates = [_][]const u8{
            "C:\\msys64\\usr\\bin\\bash.exe",
            "D:\\msys64\\usr\\bin\\bash.exe",
        };
        for (candidates) |cand| {
            if (fileExists(io, cand)) return allocator.dupe(u8, cand);
        }
        return error.ExecutableNotFound;
    } else if (std.ascii.eqlIgnoreCase(shell_spec, "msys2-fish")) {
        const candidates = [_][]const u8{
            "C:\\msys64\\usr\\bin\\fish.exe",
            "D:\\msys64\\usr\\bin\\fish.exe",
        };
        for (candidates) |cand| {
            if (fileExists(io, cand)) return allocator.dupe(u8, cand);
        }
        return error.ExecutableNotFound;
    } else if (std.ascii.eqlIgnoreCase(shell_spec, "wsl") or
        std.ascii.eqlIgnoreCase(shell_spec, "wsl-bash") or
        std.ascii.eqlIgnoreCase(shell_spec, "wsl-fish") or
        std.ascii.startsWithIgnoreCase(shell_spec, "wsl:") or
        std.ascii.startsWithIgnoreCase(shell_spec, "wsl-fish:"))
    {
        if (!hasRegisteredWslDistro()) return error.WslDistroNotFound;
        return searchExe(allocator, "wsl.exe");
    }

    if (std.mem.indexOfAny(u8, shell_spec, "\\/") != null) {
        if (fileExists(io, shell_spec)) {
            return allocator.dupe(u8, shell_spec);
        }
        return error.ExecutableNotFound;
    }
    return searchExe(allocator, shell_spec);
}

/// Quotes a single argument according to Windows CommandLineToArgvW / CRT rules.
pub fn appendWin32QuotedArg(allocator: std.mem.Allocator, out: *std.ArrayList(u8), arg: []const u8) !void {
    const needs_quotes = arg.len == 0 or std.mem.indexOfAny(u8, arg, " \t\n\x0b\"") != null;
    if (!needs_quotes) {
        try out.appendSlice(allocator, arg);
        return;
    }

    try out.append(allocator, '"');
    var i: usize = 0;
    while (i < arg.len) {
        var backslashes: usize = 0;
        while (i < arg.len and arg[i] == '\\') : (i += 1) {
            backslashes += 1;
        }
        if (i == arg.len) {
            try out.appendNTimes(allocator, '\\', backslashes * 2);
            break;
        } else if (arg[i] == '"') {
            try out.appendNTimes(allocator, '\\', backslashes * 2 + 1);
            try out.append(allocator, '"');
            i += 1;
        } else {
            try out.appendNTimes(allocator, '\\', backslashes);
            try out.append(allocator, arg[i]);
            i += 1;
        }
    }
    try out.append(allocator, '"');
}

pub fn resolveLaunch(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: *const schema.Config,
    cli_profile: ?[]const u8,
) !ResolvedLaunch {
    var prof_name: []const u8 = cli_profile orelse cfg.defaultProfile();
    const prof = cfg.findProfile(prof_name);

    const shell_spec: []const u8 = if (cfg.shell_override_len > 0)
        cfg.shell_override_buf[0..cfg.shell_override_len]
    else if (prof) |p|
        (if (p.shell_len > 0) p.shell() else p.name())
    else
        prof_name;

    if (cfg.shell_override_len > 0) {
        prof_name = std.fs.path.basename(shell_spec);
    }

    const exe_path = try resolveShellExecutable(allocator, io, shell_spec);
    errdefer allocator.free(exe_path);

    var cmd_buf = std.ArrayList(u8).empty;
    defer cmd_buf.deinit(allocator);
    try appendWin32QuotedArg(allocator, &cmd_buf, exe_path);

    const is_wsl_distro_spec = std.ascii.startsWithIgnoreCase(shell_spec, "wsl:") or
        std.ascii.startsWithIgnoreCase(shell_spec, "wsl-fish:");
    if (is_wsl_distro_spec) {
        const colon_idx = std.mem.indexOfScalar(u8, shell_spec, ':').?;
        const distro_name = shell_spec[colon_idx + 1 ..];
        if (distro_name.len > 0) {
            try cmd_buf.appendSlice(allocator, " -d ");
            try appendWin32QuotedArg(allocator, &cmd_buf, distro_name);
        }
        if (std.ascii.startsWithIgnoreCase(shell_spec, "wsl-fish:")) {
            try cmd_buf.appendSlice(allocator, " --exec fish -l");
        }
    } else if (cfg.has_shell_args_override) {
        const raw = cfg.shell_args_override_buf[0..cfg.shell_args_override_len];
        if (raw.len > 0) {
            try cmd_buf.append(allocator, ' ');
            try cmd_buf.appendSlice(allocator, raw);
        }
    } else if (cfg.shell_override_len == 0) {
        if (prof) |p| {
            if (p.has_raw_args and p.raw_args_len > 0) {
                try cmd_buf.append(allocator, ' ');
                try cmd_buf.appendSlice(allocator, p.raw_args_buf[0..p.raw_args_len]);
            } else {
                for (0..p.args_count) |ai| {
                    try cmd_buf.append(allocator, ' ');
                    try appendWin32QuotedArg(allocator, &cmd_buf, p.args_bufs[ai][0..p.args_lens[ai]]);
                }
            }
        }
    }

    const cwd_src: []const u8 = blk: {
        if (cfg.working_directory_len > 0) break :blk cfg.workingDirectory();
        if (prof) |p| {
            if (p.cwd_len > 0) break :blk p.cwd();
        }
        break :blk "";
    };
    const is_wsl_exe = std.ascii.eqlIgnoreCase(std.fs.path.basename(exe_path), "wsl.exe");
    const is_posix_cwd = cwd_src.len > 0 and cwd_src[0] == '/';
    if (is_wsl_exe and is_posix_cwd) {
        // Pass native Linux path via --cd instead of Win32 CreateProcessW lpCurrentDirectory
        var prefix_buf = std.ArrayList(u8).empty;
        defer prefix_buf.deinit(allocator);
        try appendWin32QuotedArg(allocator, &prefix_buf, exe_path);
        const tail = cmd_buf.items[prefix_buf.items.len..];
        var rebuilt = std.ArrayList(u8).empty;
        errdefer rebuilt.deinit(allocator);
        try rebuilt.appendSlice(allocator, prefix_buf.items);
        try rebuilt.appendSlice(allocator, " --cd ");
        try appendWin32QuotedArg(allocator, &rebuilt, cwd_src);
        try rebuilt.appendSlice(allocator, tail);
        cmd_buf.clearRetainingCapacity();
        try cmd_buf.appendSlice(allocator, rebuilt.items);
        rebuilt.deinit(allocator);
    }

    const cwd_utf8: ?[]u8 = if (cwd_src.len > 0 and !is_posix_cwd) try allocator.dupe(u8, cwd_src) else null;
    errdefer if (cwd_utf8) |c| allocator.free(c);

    const owned_profile_name = try allocator.dupe(u8, prof_name);
    errdefer allocator.free(owned_profile_name);
    var res: ResolvedLaunch = .{
        .allocator = allocator,
        .profile_name = owned_profile_name,
        .exe_path = exe_path,
        .cmdline_utf8 = try cmd_buf.toOwnedSlice(allocator),
        .cwd_utf8 = cwd_utf8,
    };

    // MSYS2 / Git Bash shell defaults before config overrides so lpCurrentDirectory is respected by /etc/profile
    if (std.ascii.eqlIgnoreCase(shell_spec, "msys2-bash") or
        std.ascii.eqlIgnoreCase(shell_spec, "msys2-fish") or
        std.ascii.eqlIgnoreCase(shell_spec, "git-bash") or
        std.ascii.eqlIgnoreCase(shell_spec, "gitbash") or
        std.ascii.endsWithIgnoreCase(exe_path, "\\Git\\bin\\bash.exe") or
        std.ascii.endsWithIgnoreCase(exe_path, "\\Git\\usr\\bin\\bash.exe"))
    {
        if (std.ascii.eqlIgnoreCase(shell_spec, "msys2-bash") or std.ascii.eqlIgnoreCase(shell_spec, "msys2-fish")) {
            _ = schema.upsertEnv(&res.env_entries, &res.env_count, "MSYSTEM", "UCRT64");
        }
        _ = schema.upsertEnv(&res.env_entries, &res.env_count, "CHERE_INVOKING", "1");
    }

    // Global [env] overrides, then profile-specific [profiles.<name>.env] overrides
    for (cfg.env[0..cfg.env_count]) |e| {
        _ = schema.upsertEnv(&res.env_entries, &res.env_count, e.key(), e.value());
    }
    if (prof) |p| {
        for (p.env[0..p.env_count]) |e| {
            _ = schema.upsertEnv(&res.env_entries, &res.env_count, e.key(), e.value());
        }
    }

    return res;
}

pub fn probeProfileStatus(
    allocator: std.mem.Allocator,
    io: std.Io,
    p: *const schema.ShellProfileConfig,
) ProfileStatus {
    const spec = if (p.shell_len > 0) p.shell() else p.name();
    var st: ProfileStatus = .{
        .name = p.name(),
        .shell_spec = spec,
    };

    if (std.ascii.eqlIgnoreCase(spec, "pwsh")) {
        if (searchExe(allocator, "pwsh.exe")) |path| {
            st.resolved_path = path;
            st.available = true;
            st.note = "PowerShell 7+";
            return st;
        } else |_| {
            if (searchExe(allocator, "powershell.exe")) |path| {
                st.resolved_path = path;
                st.available = true;
                st.note = "fallback to Windows PowerShell (pwsh.exe absent)";
                return st;
            } else |_| {
                st.note = "neither pwsh.exe nor powershell.exe found";
                return st;
            }
        }
    }

    if (resolveShellExecutable(allocator, io, spec)) |path| {
        st.resolved_path = path;
        st.available = true;
        if (std.ascii.eqlIgnoreCase(spec, "wsl-fish")) {
            st.note = "wsl.exe and WSL distro registered (requires fish inside distro)";
        } else if (std.ascii.eqlIgnoreCase(spec, "wsl-bash")) {
            st.note = "wsl.exe and WSL distro registered";
        }
    } else |err| {
        st.available = false;
        st.note = switch (err) {
            error.WslDistroNotFound => "no WSL distribution registered under HKCU\\...\\Lxss",
            else => "required executable not found",
        };
    }
    return st;
}
