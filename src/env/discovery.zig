const std = @import("std");
const win32 = @import("../platform/win32.zig");
const schema = @import("../config/schema.zig");
const classify = @import("classify.zig");
const profiles = @import("../terminal/profiles.zig");

pub const MAX_DISCOVERED: usize = 32;

pub const DiscoveredEntry = struct {
    id_buf: [64]u8 = undefined,
    id_len: usize = 0,
    label_buf: [96]u8 = undefined,
    label_len: usize = 0,
    shell_spec_buf: [256]u8 = undefined,
    shell_spec_len: usize = 0,
    args_buf: [128]u8 = undefined,
    args_len: usize = 0,
    distro_buf: [64]u8 = undefined,
    distro_len: usize = 0,
    source_buf: [32]u8 = undefined,
    source_len: usize = 0,
    kind: classify.EnvironmentKind = .windows_native,
    is_default: bool = false,
    is_user_profile: bool = false,

    pub fn id(self: *const DiscoveredEntry) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    pub fn label(self: *const DiscoveredEntry) []const u8 {
        return self.label_buf[0..self.label_len];
    }

    pub fn shellSpec(self: *const DiscoveredEntry) []const u8 {
        return self.shell_spec_buf[0..self.shell_spec_len];
    }

    pub fn args(self: *const DiscoveredEntry) []const u8 {
        return self.args_buf[0..self.args_len];
    }

    pub fn distro(self: *const DiscoveredEntry) ?[]const u8 {
        if (self.distro_len == 0) return null;
        return self.distro_buf[0..self.distro_len];
    }

    pub fn source(self: *const DiscoveredEntry) []const u8 {
        return self.source_buf[0..self.source_len];
    }
};

pub const DiscoveredCatalog = struct {
    entries: [MAX_DISCOVERED]DiscoveredEntry = undefined,
    count: usize = 0,
    wsl_distro_count: usize = 0,
    has_wsl_exe: bool = false,
    discover_duration_us: f64 = 0,

    pub fn slice(self: *const DiscoveredCatalog) []const DiscoveredEntry {
        return self.entries[0..self.count];
    }

    pub fn addEntry(self: *DiscoveredCatalog, e: DiscoveredEntry) void {
        if (self.count >= MAX_DISCOVERED) return;
        for (self.entries[0..self.count]) |existing| {
            if (std.ascii.eqlIgnoreCase(existing.id(), e.id())) return;
        }
        self.entries[self.count] = e;
        self.count += 1;
    }

    pub fn findById(self: *const DiscoveredCatalog, target_id: []const u8) ?*const DiscoveredEntry {
        for (self.entries[0..self.count]) |*e| {
            if (std.ascii.eqlIgnoreCase(e.id(), target_id)) return e;
        }
        return null;
    }
};

fn readRegSzUtf8(hkey: win32.HANDLE, val_name_w: [*:0]const u16, out_buf: []u8) ?[]const u8 {
    var raw_bytes: [512]u8 = undefined;
    var byte_len: win32.DWORD = @intCast(raw_bytes.len);
    var val_type: win32.DWORD = 0;
    if (win32.RegQueryValueExW(hkey, val_name_w, null, &val_type, &raw_bytes, &byte_len) != 0) {
        return null;
    }
    if (byte_len < 2 or (val_type != 1 and val_type != 2)) return null; // REG_SZ or REG_EXPAND_SZ
    const u16_count = @min(@as(usize, @intCast(byte_len / 2)), 256);
    var u16_buf: [256]u16 = undefined;
    for (0..u16_count) |i| {
        u16_buf[i] = std.mem.readInt(u16, raw_bytes[i * 2 ..][0..2], .little);
    }
    var trimmed = u16_buf[0..u16_count];
    while (trimmed.len > 0 and trimmed[trimmed.len - 1] == 0) {
        trimmed = trimmed[0 .. trimmed.len - 1];
    }
    if (trimmed.len == 0) return null;
    const n = std.unicode.utf16LeToUtf8(out_buf, trimmed) catch return null;
    return out_buf[0..n];
}

pub const WslDistroInfo = struct {
    name_buf: [64]u8 = undefined,
    name_len: usize = 0,
    is_default: bool = false,

    pub fn name(self: *const WslDistroInfo) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

/// Discovers registered WSL distributions passively from HKCU\...\Lxss without starting stopped distros.
pub fn discoverWslDistrosFromRegistry(out_list: []WslDistroInfo) usize {
    const lxss_w = std.unicode.utf8ToUtf16LeStringLiteral("Software\\Microsoft\\Windows\\CurrentVersion\\Lxss");
    var root_key: win32.HANDLE = null;
    if (win32.RegOpenKeyExW(win32.HKEY_CURRENT_USER, lxss_w, 0, win32.KEY_READ, &root_key) != 0) {
        return 0;
    }
    defer _ = win32.RegCloseKey(root_key);

    var def_guid_buf: [96]u8 = undefined;
    const def_guid = readRegSzUtf8(
        root_key,
        std.unicode.utf8ToUtf16LeStringLiteral("DefaultDistribution"),
        &def_guid_buf,
    ) orelse "";

    var count: usize = 0;
    var sub_idx: win32.DWORD = 0;
    var sub_w: [128]u16 = undefined;
    while (sub_idx < 64 and count < out_list.len) : (sub_idx += 1) {
        var sub_len: win32.DWORD = @intCast(sub_w.len);
        const rc = win32.RegEnumKeyExW(root_key, sub_idx, &sub_w, &sub_len, null, null, null, null);
        if (rc != 0) break;

        if (sub_len == 0 or sub_len >= sub_w.len) continue;
        sub_w[sub_len] = 0;

        var sub_key: win32.HANDLE = null;
        if (win32.RegOpenKeyExW(root_key, @ptrCast(&sub_w), 0, win32.KEY_READ, &sub_key) != 0) {
            continue;
        }
        defer _ = win32.RegCloseKey(sub_key);

        var dname_buf: [64]u8 = undefined;
        const dname = readRegSzUtf8(
            sub_key,
            std.unicode.utf8ToUtf16LeStringLiteral("DistributionName"),
            &dname_buf,
        ) orelse continue;

        var sub_utf8_buf: [128]u8 = undefined;
        const sub_u8_n = std.unicode.utf16LeToUtf8(&sub_utf8_buf, sub_w[0..sub_len]) catch 0;
        const sub_u8 = sub_utf8_buf[0..sub_u8_n];

        var item: WslDistroInfo = .{
            .is_default = (def_guid.len > 0 and std.ascii.eqlIgnoreCase(sub_u8, def_guid)),
        };
        schema.setSlice(&item.name_buf, &item.name_len, dname);
        out_list[count] = item;
        count += 1;
    }
    return count;
}

/// Parses raw `wsl.exe --list --quiet` output (UTF-16LE with optional BOM, or UTF-8) cleanly.
pub fn parseWslQuietOutput(raw: []const u8, out_list: []WslDistroInfo) usize {
    if (raw.len == 0 or out_list.len == 0) return 0;

    var clean_buf: [4096]u8 = undefined;
    var clean_len: usize = 0;

    // Heuristic: UTF-16LE from Windows wsl.exe has BOM FF FE or NUL high bytes
    var has_nul = false;
    for (raw[0..@min(raw.len, 64)]) |b| {
        if (b == 0) {
            has_nul = true;
            break;
        }
    }

    if (has_nul or (raw.len >= 2 and raw[0] == 0xFF and raw[1] == 0xFE)) {
        const start: usize = if (raw.len >= 2 and raw[0] == 0xFF and raw[1] == 0xFE) 2 else 0;
        var i = start;
        while (i + 1 < raw.len and clean_len < clean_buf.len) : (i += 2) {
            const unit = std.mem.readInt(u16, raw[i..][0..2], .little);
            if (unit == 0) continue;
            if (unit < 0x80) {
                clean_buf[clean_len] = @intCast(unit);
                clean_len += 1;
            } else {
                var u8b: [4]u8 = undefined;
                const un = std.unicode.utf8Encode(@intCast(unit), &u8b) catch continue;
                if (clean_len + un <= clean_buf.len) {
                    @memcpy(clean_buf[clean_len..][0..un], u8b[0..un]);
                    clean_len += un;
                }
            }
        }
    } else {
        const n = @min(raw.len, clean_buf.len);
        @memcpy(clean_buf[0..n], raw[0..n]);
        clean_len = n;
    }

    var count: usize = 0;
    var it = std.mem.tokenizeAny(u8, clean_buf[0..clean_len], "\r\n");
    while (it.next()) |line| {
        if (count >= out_list.len) break;
        const trimmed = std.mem.trim(u8, line, " \t\x00");
        if (trimmed.len == 0) continue;
        var item: WslDistroInfo = .{ .is_default = (count == 0) };
        schema.setSlice(&item.name_buf, &item.name_len, trimmed);
        out_list[count] = item;
        count += 1;
    }
    return count;
}

pub fn buildDiscoveredEntry(
    id: []const u8,
    label: []const u8,
    shell_spec: []const u8,
    args: []const u8,
    distro: []const u8,
    source: []const u8,
    kind: classify.EnvironmentKind,
    is_default: bool,
    is_user_profile: bool,
) DiscoveredEntry {
    var e: DiscoveredEntry = .{
        .kind = kind,
        .is_default = is_default,
        .is_user_profile = is_user_profile,
    };
    schema.setSlice(&e.id_buf, &e.id_len, id);
    schema.setSlice(&e.label_buf, &e.label_len, label);
    schema.setSlice(&e.shell_spec_buf, &e.shell_spec_len, shell_spec);
    schema.setSlice(&e.args_buf, &e.args_len, args);
    schema.setSlice(&e.distro_buf, &e.distro_len, distro);
    schema.setSlice(&e.source_buf, &e.source_len, source);
    return e;
}

pub fn discoverAvailableCatalog(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: *const schema.Config,
) DiscoveredCatalog {
    var freq: i64 = 1;
    var t0: i64 = 0;
    var t1: i64 = 0;
    _ = win32.QueryPerformanceFrequency(&freq);
    _ = win32.QueryPerformanceCounter(&t0);

    var cat: DiscoveredCatalog = .{};

    // 1. User-configured & built-in [profiles.*] that actually resolve cleanly on this machine
    for (cfg.profiles[0..cfg.profile_count]) |*p| {
        const pname = p.name();
        if (pname.len == 0) continue;
        const spec = if (p.shell_len > 0) p.shell() else pname;
        const resolved = profiles.resolveShellExecutable(allocator, io, spec) catch continue;
        defer allocator.free(resolved);

        var cmd_tmp: [256]u8 = undefined;
        var cmd_len: usize = 0;
        if (p.has_raw_args) {
            schema.setSlice(&cmd_tmp, &cmd_len, p.raw_args_buf[0..p.raw_args_len]);
        } else {
            for (0..p.args_count) |ai| {
                const a = p.args_bufs[ai][0..p.args_lens[ai]];
                if (cmd_len > 0 and cmd_len < cmd_tmp.len) {
                    cmd_tmp[cmd_len] = ' ';
                    cmd_len += 1;
                }
                const cp = @min(a.len, cmd_tmp.len - cmd_len);
                if (cp > 0) {
                    @memcpy(cmd_tmp[cmd_len..][0..cp], a[0..cp]);
                    cmd_len += cp;
                }
            }
        }
        const env_info = classify.classifyProfileAndExecutable(pname, resolved, cmd_tmp[0..cmd_len], p.env[0..p.env_count]);
        var lbl_buf: [96]u8 = undefined;
        const lbl = std.fmt.bufPrint(&lbl_buf, "{s} [{s}]", .{ pname, env_info.kind.shortBadge() }) catch pname;
        cat.addEntry(buildDiscoveredEntry(
            pname,
            lbl,
            spec,
            cmd_tmp[0..cmd_len],
            env_info.distroName() orelse "",
            "profile",
            env_info.kind,
            std.ascii.eqlIgnoreCase(pname, cfg.defaultProfile()),
            true,
        ));
    }

    if (!cfg.interop_enabled) {
        _ = win32.QueryPerformanceCounter(&t1);
        cat.discover_duration_us = (@as(f64, @floatFromInt(t1 - t0)) * 1_000_000.0) / @as(f64, @floatFromInt(@max(1, freq)));
        return cat;
    }

    // 2. Discover local native Windows & Unix-layer shells when discover_shells is enabled
    if (cfg.interop_discover_shells) {
        if (profiles.resolveShellExecutable(allocator, io, "pwsh")) |rp| {
            defer allocator.free(rp);
            const is_pwsh7 = classify.containsAsciiIgnoreCase(std.fs.path.basename(rp), "pwsh");
            cat.addEntry(buildDiscoveredEntry(
                if (is_pwsh7) "pwsh" else "powershell",
                if (is_pwsh7) "PowerShell 7 [Win]" else "Windows PowerShell [Win]",
                rp,
                "-NoLogo",
                "",
                "path",
                .windows_native,
                false,
                false,
            ));
        } else |_| {}

        if (profiles.resolveShellExecutable(allocator, io, "powershell")) |rp| {
            defer allocator.free(rp);
            cat.addEntry(buildDiscoveredEntry("powershell", "Windows PowerShell [Win]", rp, "-NoLogo", "", "path", .windows_native, false, false));
        } else |_| {}

        if (profiles.resolveShellExecutable(allocator, io, "cmd")) |rp| {
            defer allocator.free(rp);
            cat.addEntry(buildDiscoveredEntry("cmd", "Command Prompt [Win]", rp, "/d", "", "path", .windows_native, false, false));
        } else |_| {}

        if (profiles.resolveShellExecutable(allocator, io, "git-bash")) |rp| {
            defer allocator.free(rp);
            cat.addEntry(buildDiscoveredEntry("git-bash", "Git Bash [Git]", rp, "--login -i", "", "install", .git_bash, false, false));
        } else |_| {}

        if (profiles.resolveShellExecutable(allocator, io, "msys2-bash")) |rp| {
            defer allocator.free(rp);
            cat.addEntry(buildDiscoveredEntry("msys2-bash", "MSYS2 Bash [MSYS2]", rp, "--login -i", "", "msys64", .msys2, false, false));
        } else |_| {}

        if (profiles.resolveShellExecutable(allocator, io, "msys2-fish")) |rp| {
            defer allocator.free(rp);
            cat.addEntry(buildDiscoveredEntry("msys2-fish", "MSYS2 Fish [MSYS2]", rp, "-l", "", "msys64", .msys2, false, false));
        } else |_| {}
    }

    // 3. Discover WSL distributions passively from HKCU Lxss registry
    if (cfg.interop_discover_wsl) {
        if (profiles.searchExe(allocator, "wsl.exe")) |wsl_exe| {
            defer allocator.free(wsl_exe);
            cat.has_wsl_exe = true;
            var wsl_distros: [16]WslDistroInfo = undefined;
            const n_wsl = discoverWslDistrosFromRegistry(&wsl_distros);
            cat.wsl_distro_count = n_wsl;
            for (wsl_distros[0..n_wsl]) |wd| {
                const dname = wd.name();
                var id_b: [64]u8 = undefined;
                var lbl_b: [96]u8 = undefined;
                var arg_b: [128]u8 = undefined;
                const did = std.fmt.bufPrint(&id_b, "wsl:{s}", .{dname}) catch continue;
                const dlbl = if (wd.is_default)
                    (std.fmt.bufPrint(&lbl_b, "WSL {s} (default) [WSL]", .{dname}) catch dname)
                else
                    (std.fmt.bufPrint(&lbl_b, "WSL {s} [WSL]", .{dname}) catch dname);
                const darg = std.fmt.bufPrint(&arg_b, "-d {s}", .{dname}) catch "";
                cat.addEntry(buildDiscoveredEntry(
                    did,
                    dlbl,
                    wsl_exe,
                    darg,
                    dname,
                    "registry-lxss",
                    .wsl,
                    wd.is_default,
                    false,
                ));
            }
        } else |_| {}
    }

    _ = win32.QueryPerformanceCounter(&t1);
    cat.discover_duration_us = (@as(f64, @floatFromInt(t1 - t0)) * 1_000_000.0) / @as(f64, @floatFromInt(@max(1, freq)));
    return cat;
}
