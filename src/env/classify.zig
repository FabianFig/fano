const std = @import("std");
const schema = @import("../config/schema.zig");

pub const EnvironmentKind = enum(u8) {
    windows_native,
    git_bash,
    msys2,
    wsl,
    unknown,

    pub fn toString(self: EnvironmentKind) []const u8 {
        return switch (self) {
            .windows_native => "windows",
            .git_bash => "git-bash",
            .msys2 => "msys2",
            .wsl => "wsl",
            .unknown => "unknown",
        };
    }

    pub fn displayLabel(self: EnvironmentKind) []const u8 {
        return switch (self) {
            .windows_native => "Windows Native",
            .git_bash => "Git Bash",
            .msys2 => "MSYS2",
            .wsl => "WSL",
            .unknown => "Unknown",
        };
    }

    pub fn shortBadge(self: EnvironmentKind) []const u8 {
        return switch (self) {
            .windows_native => "Win",
            .git_bash => "Git",
            .msys2 => "MSYS2",
            .wsl => "WSL",
            .unknown => "?",
        };
    }

    pub fn prefersPosixPaths(self: EnvironmentKind) bool {
        return switch (self) {
            .wsl, .git_bash, .msys2 => true,
            else => false,
        };
    }
};

pub const SessionEnvironmentInfo = struct {
    kind: EnvironmentKind = .unknown,
    confidence: []const u8 = "explicit",
    shell_name_buf: [64]u8 = undefined,
    shell_name_len: usize = 0,
    distro_name_buf: [64]u8 = undefined,
    distro_name_len: usize = 0,
    msys_flavor_buf: [32]u8 = undefined,
    msys_flavor_len: usize = 0,
    msys_root_buf: [256]u8 = undefined,
    msys_root_len: usize = 0,

    pub fn shellName(self: *const SessionEnvironmentInfo) []const u8 {
        return self.shell_name_buf[0..self.shell_name_len];
    }

    pub fn distroName(self: *const SessionEnvironmentInfo) ?[]const u8 {
        if (self.distro_name_len == 0) return null;
        return self.distro_name_buf[0..self.distro_name_len];
    }

    pub fn msysFlavor(self: *const SessionEnvironmentInfo) ?[]const u8 {
        if (self.msys_flavor_len == 0) return null;
        return self.msys_flavor_buf[0..self.msys_flavor_len];
    }

    pub fn msysRoot(self: *const SessionEnvironmentInfo) ?[]const u8 {
        if (self.msys_root_len == 0) return null;
        return self.msys_root_buf[0..self.msys_root_len];
    }
};

pub fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub fn extractWslDistroFromCmdline(cmdline: []const u8, out_buf: *[64]u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, cmdline, " \t\"");
    while (it.next()) |tok| {
        if (std.ascii.eqlIgnoreCase(tok, "-d") or std.ascii.eqlIgnoreCase(tok, "--distribution")) {
            const val = it.next() orelse return null;
            if (val.len > 0 and val.len < out_buf.len) {
                @memcpy(out_buf[0..val.len], val);
                return out_buf[0..val.len];
            }
            return null;
        }
        if (std.ascii.startsWithIgnoreCase(tok, "--distribution=")) {
            const val = tok["--distribution=".len..];
            if (val.len > 0 and val.len < out_buf.len) {
                @memcpy(out_buf[0..val.len], val);
                return out_buf[0..val.len];
            }
            return null;
        }
    }
    return null;
}

pub fn extractWslTargetShell(cmdline: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, cmdline, " \t\"");
    while (it.next()) |tok| {
        if (std.ascii.eqlIgnoreCase(tok, "--exec") or std.mem.eql(u8, tok, "-e") or std.mem.eql(u8, tok, "--")) {
            if (it.next()) |sh| {
                const base = std.fs.path.basename(sh);
                if (base.len > 0) return base;
            }
        }
    }
    return null;
}

fn inferMsysRootFromExe(exe_path: []const u8, out_buf: *[256]u8) ?[]const u8 {
    const markers = [_][]const u8{ "\\usr\\bin\\", "/usr/bin/", "\\bin\\", "/bin/" };
    for (markers) |mk| {
        var i: usize = 0;
        while (i + mk.len <= exe_path.len) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(exe_path[i .. i + mk.len], mk)) {
                const root = exe_path[0..i];
                if (root.len >= 2 and root.len < out_buf.len) {
                    @memcpy(out_buf[0..root.len], root);
                    return out_buf[0..root.len];
                }
            }
        }
    }
    return null;
}

pub fn classifyProfileAndExecutable(
    profile_name: []const u8,
    exe_path: []const u8,
    cmdline: []const u8,
    env_entries: []const schema.EnvEntry,
) SessionEnvironmentInfo {
    var info: SessionEnvironmentInfo = .{};
    const base_exe = std.fs.path.basename(exe_path);

    // Determine kind cleanly from resolved executable path first, then explicit profile hints
    if (std.ascii.eqlIgnoreCase(base_exe, "wsl.exe") or std.ascii.eqlIgnoreCase(base_exe, "wsl")) {
        info.kind = .wsl;
        info.confidence = "verified-exe";
        if (extractWslDistroFromCmdline(cmdline, &info.distro_name_buf)) |d| {
            info.distro_name_len = d.len;
        }
        const sh = extractWslTargetShell(cmdline) orelse if (containsAsciiIgnoreCase(profile_name, "fish"))
            "fish"
        else
            "bash";
        schema.setSlice(&info.shell_name_buf, &info.shell_name_len, sh);
        return info;
    }

    if (containsAsciiIgnoreCase(exe_path, "\\Git\\bin\\") or
        containsAsciiIgnoreCase(exe_path, "\\Git\\usr\\bin\\") or
        containsAsciiIgnoreCase(exe_path, "/Git/bin/") or
        containsAsciiIgnoreCase(exe_path, "/Git/usr/bin/") or
        std.ascii.eqlIgnoreCase(profile_name, "git-bash"))
    {
        info.kind = .git_bash;
        info.confidence = if (exe_path.len > 0) "verified-exe" else "profile-hint";
        schema.setSlice(&info.shell_name_buf, &info.shell_name_len, "bash");
        if (inferMsysRootFromExe(exe_path, &info.msys_root_buf)) |r| {
            info.msys_root_len = r.len;
        }
        return info;
    }

    if (containsAsciiIgnoreCase(exe_path, "\\msys64\\") or
        containsAsciiIgnoreCase(exe_path, "\\msys32\\") or
        containsAsciiIgnoreCase(exe_path, "/msys64/") or
        containsAsciiIgnoreCase(exe_path, "/msys32/") or
        std.ascii.startsWithIgnoreCase(profile_name, "msys2"))
    {
        info.kind = .msys2;
        info.confidence = if (exe_path.len > 0) "verified-exe" else "profile-hint";
        const sh = if (containsAsciiIgnoreCase(base_exe, "fish") or containsAsciiIgnoreCase(profile_name, "fish"))
            "fish"
        else if (containsAsciiIgnoreCase(base_exe, "zsh"))
            "zsh"
        else
            "bash";
        schema.setSlice(&info.shell_name_buf, &info.shell_name_len, sh);
        if (inferMsysRootFromExe(exe_path, &info.msys_root_buf)) |r| {
            info.msys_root_len = r.len;
        }
        for (env_entries) |e| {
            if (std.ascii.eqlIgnoreCase(e.key(), "MSYSTEM")) {
                schema.setSlice(&info.msys_flavor_buf, &info.msys_flavor_len, e.value());
                break;
            }
        }
        if (info.msys_flavor_len == 0) {
            schema.setSlice(&info.msys_flavor_buf, &info.msys_flavor_len, "MSYS");
        }
        return info;
    }

    if (std.ascii.eqlIgnoreCase(base_exe, "pwsh.exe") or
        std.ascii.eqlIgnoreCase(base_exe, "powershell.exe") or
        std.ascii.eqlIgnoreCase(base_exe, "cmd.exe") or
        std.ascii.eqlIgnoreCase(profile_name, "pwsh") or
        std.ascii.eqlIgnoreCase(profile_name, "powershell") or
        std.ascii.eqlIgnoreCase(profile_name, "cmd"))
    {
        info.kind = .windows_native;
        info.confidence = if (exe_path.len > 0) "verified-exe" else "profile-hint";
        const sh = if (base_exe.len > 0) blk: {
            if (base_exe.len > 4 and std.ascii.eqlIgnoreCase(base_exe[base_exe.len - 4 ..], ".exe")) {
                break :blk base_exe[0 .. base_exe.len - 4];
            }
            break :blk base_exe;
        } else profile_name;
        schema.setSlice(&info.shell_name_buf, &info.shell_name_len, sh);
        return info;
    }

    // Generic Windows native fallback if executable ends in .exe or has Windows drive prefix
    if (exe_path.len >= 2 and std.ascii.isAlphabetic(exe_path[0]) and exe_path[1] == ':') {
        info.kind = .windows_native;
        info.confidence = "windows-exe-path";
        const sh = if (base_exe.len > 4 and std.ascii.eqlIgnoreCase(base_exe[base_exe.len - 4 ..], ".exe"))
            base_exe[0 .. base_exe.len - 4]
        else
            base_exe;
        schema.setSlice(&info.shell_name_buf, &info.shell_name_len, sh);
        return info;
    }

    info.kind = .unknown;
    info.confidence = "unclassified";
    schema.setSlice(&info.shell_name_buf, &info.shell_name_len, if (base_exe.len > 0) base_exe else profile_name);
    return info;
}
