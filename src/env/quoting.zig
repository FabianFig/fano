const std = @import("std");
const schema = @import("../config/schema.zig");
const classify = @import("classify.zig");

pub const QuotingTarget = enum {
    posix_sh,
    powershell,
    cmd,
};

pub fn resolveEffectiveQuoting(
    cfg_style: schema.PathQuotingStyle,
    env_kind: classify.EnvironmentKind,
    shell_name: []const u8,
) QuotingTarget {
    return switch (cfg_style) {
        .posix => .posix_sh,
        .powershell => .powershell,
        .cmd => .cmd,
        .auto => switch (env_kind) {
            .wsl, .git_bash, .msys2 => .posix_sh,
            .windows_native, .unknown => if (std.ascii.eqlIgnoreCase(shell_name, "cmd")) .cmd else .powershell,
        },
    };
}

fn containsUnsafeControl(s: []const u8) bool {
    for (s) |b| {
        if (b == 0 or b == '\r' or b == '\n' or (b < 0x20 and b != '\t') or b == 0x7F) return true;
    }
    return false;
}

/// Quotes a single path safely for interactive shell insertion without trailing newlines or execution.
pub fn quoteSinglePath(allocator: std.mem.Allocator, raw_path: []const u8, target: QuotingTarget) ![]u8 {
    if (containsUnsafeControl(raw_path)) return error.UnsafeControlCharacter;

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    switch (target) {
        .posix_sh => {
            // Safe POSIX single-quoting: abc'def -> 'abc'\''def'
            const safe_unquoted = raw_path.len > 0 and blk: {
                for (raw_path) |b| {
                    const ok = std.ascii.isAlphanumeric(b) or b == '/' or b == '.' or b == '_' or b == '-' or b == ':';
                    if (!ok) break :blk false;
                }
                break :blk true;
            };
            if (safe_unquoted) {
                try out.appendSlice(allocator, raw_path);
            } else {
                try out.append(allocator, '\'');
                for (raw_path) |b| {
                    if (b == '\'') {
                        try out.appendSlice(allocator, "'\\''");
                    } else {
                        try out.append(allocator, b);
                    }
                }
                try out.append(allocator, '\'');
            }
        },
        .powershell => {
            // PowerShell literal single-quoted string: ' is escaped as '', everything else is literal
            try out.append(allocator, '\'');
            for (raw_path) |b| {
                if (b == '\'') {
                    try out.appendSlice(allocator, "''");
                } else {
                    try out.append(allocator, b);
                }
            }
            try out.append(allocator, '\'');
        },
        .cmd => {
            // Reject embedded double quotes for cmd.exe path safety (disallowed in Windows filenames)
            if (std.mem.indexOfScalar(u8, raw_path, '"') != null) return error.InvalidWindowsPathQuote;
            try out.append(allocator, '"');
            try out.appendSlice(allocator, raw_path);
            try out.append(allocator, '"');
        },
    }

    return out.toOwnedSlice(allocator);
}

pub fn quoteMultiplePaths(allocator: std.mem.Allocator, paths: []const []const u8, target: QuotingTarget) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    for (paths, 0..) |p, i| {
        if (i > 0) try out.append(allocator, ' ');
        const q = try quoteSinglePath(allocator, p, target);
        defer allocator.free(q);
        try out.appendSlice(allocator, q);
    }
    return out.toOwnedSlice(allocator);
}
