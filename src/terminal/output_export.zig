const std = @import("std");
const w32 = @import("../platform/win32.zig");

pub const MaxBytes: usize = 1024 * 1024;

pub const WriteStatus = enum { written, invalid_path, invalid_utf8, too_large, already_exists, io_error };

pub const FileStamp = extern struct {
    attributes: u32,
    creation: w32.FILETIME,
    access: w32.FILETIME,
    write: w32.FILETIME,
    volume: u32,
    size_high: u32,
    size_low: u32,
    links: u32,
    index_high: u32,
    index_low: u32,

    pub fn same(self: FileStamp, other: FileStamp) bool {
        return self.volume == other.volume and self.index_high == other.index_high and self.index_low == other.index_low and
            self.size_high == other.size_high and self.size_low == other.size_low and
            std.meta.eql(self.write, other.write) and std.meta.eql(self.creation, other.creation) and self.attributes == other.attributes;
    }
};
extern "kernel32" fn GetFileInformationByHandle(w32.HANDLE, *FileStamp) callconv(.winapi) w32.BOOL;

/// Detect ordinary replacement/modification during a modal prompt. This is not
/// an atomic compare-and-replace against a hostile local writer.
pub fn fileStamp(allocator: std.mem.Allocator, path: []const u8) ?FileStamp {
    const wide = std.unicode.utf8ToUtf16LeAllocZ(allocator, path) catch return null;
    defer allocator.free(wide);
    const handle = w32.CreateFileW(wide.ptr, 0, 7, null, w32.OPEN_EXISTING, 0x00200000, null);
    if (handle == null or handle == @as(w32.HANDLE, @ptrFromInt(std.math.maxInt(usize)))) return null;
    defer _ = w32.CloseHandle(handle);
    var info: FileStamp = undefined;
    if (GetFileInformationByHandle(handle, &info) == 0) return null;
    return info;
}

/// Write a bounded UTF-8 snapshot beside the destination, then atomically move
/// it into place. An existing destination is replaced only after an explicit
/// caller confirmation.
pub fn writeAtomicUtf8(allocator: std.mem.Allocator, path: []const u8, bytes: []const u8, overwrite_confirmed: bool) WriteStatus {
    return writeAtomic(allocator, path, bytes, overwrite_confirmed, true);
}

pub fn writeAtomicBinary(allocator: std.mem.Allocator, path: []const u8, bytes: []const u8, overwrite_confirmed: bool) WriteStatus {
    return writeAtomic(allocator, path, bytes, overwrite_confirmed, false);
}

fn writeAtomic(allocator: std.mem.Allocator, path: []const u8, bytes: []const u8, overwrite_confirmed: bool, validate_text: bool) WriteStatus {
    if (path.len == 0 or path.len > 131_068 or std.mem.indexOfScalar(u8, path, 0) != null) return .invalid_path;
    if (!std.unicode.utf8ValidateSlice(path) or (validate_text and !std.unicode.utf8ValidateSlice(bytes))) return .invalid_utf8;
    if (bytes.len > MaxBytes) return .too_large;
    const path_w = std.unicode.utf8ToUtf16LeAllocZ(allocator, path) catch return .invalid_path;
    defer allocator.free(path_w);
    if (path_w.len > 32768) return .invalid_path;

    var temp_path: [32768]u16 = undefined;
    const target_len = path_w.len - 1;
    const pid = w32.GetCurrentProcessId();
    const ticks = w32.GetTickCount64();
    var temp_file: w32.HANDLE = null;
    var temp_len: usize = 0;
    for (0..8) |attempt| {
        var suffix_buf: [64]u8 = undefined;
        const suffix = std.fmt.bufPrint(&suffix_buf, ".fano-export-{d}-{d}-{d}.tmp", .{ pid, ticks, attempt }) catch return .invalid_path;
        if (target_len + suffix.len >= temp_path.len) return .invalid_path;
        @memcpy(temp_path[0..target_len], path_w[0..target_len]);
        for (suffix, 0..) |ch, i| temp_path[target_len + i] = ch;
        temp_len = target_len + suffix.len;
        temp_path[temp_len] = 0;
        temp_file = w32.CreateFileW(@ptrCast(&temp_path), w32.GENERIC_WRITE, 0, null, w32.CREATE_NEW, w32.FILE_ATTRIBUTE_NORMAL, null);
        if (temp_file != null and temp_file != @as(w32.HANDLE, @ptrFromInt(std.math.maxInt(usize)))) break;
        temp_file = null;
        const last_error = w32.GetLastError();
        if (last_error != w32.ERROR_FILE_EXISTS and last_error != w32.ERROR_ALREADY_EXISTS) return .io_error;
    }
    if (temp_file == null or temp_file == @as(w32.HANDLE, @ptrFromInt(std.math.maxInt(usize)))) return .io_error;
    defer {
        if (temp_file != null and temp_file != @as(w32.HANDLE, @ptrFromInt(std.math.maxInt(usize)))) _ = w32.CloseHandle(temp_file);
        _ = w32.DeleteFileW(@ptrCast(&temp_path));
    }

    var offset: usize = 0;
    while (offset < bytes.len) {
        const chunk_len = @min(bytes.len - offset, std.math.maxInt(w32.DWORD));
        var written: w32.DWORD = 0;
        if (w32.WriteFile(temp_file, bytes[offset..].ptr, @intCast(chunk_len), &written, null) == 0 or written == 0) return .io_error;
        offset += written;
    }
    if (w32.FlushFileBuffers(temp_file) == 0) return .io_error;
    if (w32.CloseHandle(temp_file) == 0) return .io_error;
    temp_file = null;

    var flags = w32.MOVEFILE_WRITE_THROUGH;
    if (overwrite_confirmed) flags |= w32.MOVEFILE_REPLACE_EXISTING;
    if (w32.MoveFileExW(@ptrCast(&temp_path), path_w, flags) == 0) {
        const last_error = w32.GetLastError();
        return if (last_error == w32.ERROR_FILE_EXISTS or last_error == w32.ERROR_ALREADY_EXISTS) .already_exists else .io_error;
    }
    return .written;
}

test "atomic export writes UTF-8, protects existing files and honors explicit overwrite" {
    const allocator = std.testing.allocator;
    const path = "fano_phase6b_export_東京.txt";
    const path_w = try std.unicode.utf8ToUtf16LeAllocZ(allocator, path);
    _ = w32.DeleteFileW(path_w);
    defer allocator.free(path_w);
    defer _ = w32.DeleteFileW(path_w);

    try std.testing.expectEqual(WriteStatus.written, writeAtomicUtf8(allocator, path, "line one\n東京  \n", false));
    {
        const read_file = w32.CreateFileW(path_w, w32.GENERIC_READ, w32.FILE_SHARE_READ, null, w32.OPEN_EXISTING, w32.FILE_ATTRIBUTE_NORMAL, null);
        const read_file_handle = read_file orelse return error.TestFileOpenFailed;
        try std.testing.expect(read_file_handle != @as(w32.HANDLE, @ptrFromInt(std.math.maxInt(usize))));
        defer _ = w32.CloseHandle(read_file_handle);
        var read_buf: [128]u8 = undefined;
        var read_len: w32.DWORD = 0;
        try std.testing.expect(w32.ReadFile(read_file_handle, &read_buf, read_buf.len, &read_len, null) != 0);
        try std.testing.expectEqualStrings("line one\n東京  \n", read_buf[0..read_len]);
    }
    try std.testing.expectEqual(WriteStatus.already_exists, writeAtomicUtf8(allocator, path, "replacement", false));
    try std.testing.expectEqual(WriteStatus.written, writeAtomicUtf8(allocator, path, "replacement\n", true));
    try std.testing.expectEqual(WriteStatus.written, writeAtomicUtf8(allocator, path, "", true));
    {
        const empty_file = w32.CreateFileW(path_w, w32.GENERIC_READ, w32.FILE_SHARE_READ, null, w32.OPEN_EXISTING, w32.FILE_ATTRIBUTE_NORMAL, null);
        const empty_handle = empty_file orelse return error.TestFileOpenFailed;
        try std.testing.expect(empty_handle != @as(w32.HANDLE, @ptrFromInt(std.math.maxInt(usize))));
        defer _ = w32.CloseHandle(empty_handle);
        var empty_buf: [1]u8 = undefined;
        var empty_len: w32.DWORD = 0;
        try std.testing.expect(w32.ReadFile(empty_handle, &empty_buf, empty_buf.len, &empty_len, null) != 0);
        try std.testing.expectEqual(@as(w32.DWORD, 0), empty_len);
    }
    const too_long = try allocator.alloc(u8, MaxBytes + 1);
    defer allocator.free(too_long);
    @memset(too_long, 'x');
    try std.testing.expectEqual(WriteStatus.too_large, writeAtomicUtf8(allocator, path, too_long, true));
}
