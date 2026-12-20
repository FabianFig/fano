const std = @import("std");
const win32 = @import("platform/win32.zig");
const workspace_mod = @import("workspace.zig");
const output_export = @import("terminal/output_export.zig");

pub const MaxWorkspaces = 128;
pub const Fingerprint = [32]u8;

pub const StoreError = error{
    InvalidName,
    NameAlreadyExists,
    NotFound,
    MalformedWorkspace,
    TooManyWorkspaces,
    IoFailure,
    OutOfMemory,
    ConcurrentChange,
    ReparsePoint,
};

pub const Entry = struct {
    name: []u8,
    malformed: bool,

    pub fn deinit(self: *Entry, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        self.* = undefined;
    }
};

pub const Snapshot = struct {
    workspace: workspace_mod.Workspace,
    fingerprint: Fingerprint,
};

/// Managed storage must not silently follow an existing redirected directory or
/// file. This is a preflight policy, not a lock against equally privileged
/// processes replacing path components after the check. Portable files are
/// explicitly selected by the user and do not use this managed-store policy.
pub fn rejectReparseComponents(allocator: std.mem.Allocator, path: []const u8) StoreError!void {
    const wide = std.unicode.utf8ToUtf16LeAllocZ(allocator, path) catch return error.OutOfMemory;
    defer allocator.free(wide);
    var absolute: [32768]u16 = undefined;
    const len = win32.GetFullPathNameW(wide.ptr, absolute.len, &absolute, null);
    if (len == 0 or len >= absolute.len) return error.IoFailure;
    for (0..len + 1) |i| {
        if (i != len and absolute[i] != '\\' and absolute[i] != '/') continue;
        if (i < 3) continue;
        const saved = absolute[i];
        absolute[i] = 0;
        const attrs = win32.GetFileAttributesW(@ptrCast(&absolute));
        absolute[i] = saved;
        if (attrs != win32.INVALID_FILE_ATTRIBUTES and (attrs & 0x400) != 0) return error.ReparsePoint;
    }
}

pub const Store = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    root: []u8,
    mutex_name: [64]u16 = @splat(0),
    mutex_name_len: usize = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, root: []const u8, create: bool) StoreError!Store {
        if (root.len == 0 or !std.unicode.utf8ValidateSlice(root)) return error.IoFailure;
        try rejectReparseComponents(allocator, root);
        if (create) std.Io.Dir.cwd().createDirPath(io, root) catch return error.IoFailure;
        try rejectReparseComponents(allocator, root);
        var self: Store = .{ .allocator = allocator, .io = io, .root = allocator.dupe(u8, root) catch return error.OutOfMemory };
        errdefer allocator.free(self.root);
        try self.initMutexName();
        return self;
    }

    pub fn deinit(self: *Store) void {
        self.allocator.free(self.root);
        self.* = undefined;
    }

    fn initMutexName(self: *Store) StoreError!void {
        // One named mutex also serializes aliases of the same Windows path
        // whose Unicode case or path spelling differs.
        const name = "Local\\Fano.Workspaces";
        const utf16_name = std.unicode.utf8ToUtf16LeAllocZ(self.allocator, name) catch return error.OutOfMemory;
        defer self.allocator.free(utf16_name);
        if (utf16_name.len > self.mutex_name.len) return error.IoFailure;
        @memcpy(self.mutex_name[0..utf16_name.len], utf16_name);
        self.mutex_name_len = utf16_name.len;
    }

    fn lock(self: *const Store) StoreError!win32.HANDLE {
        try rejectReparseComponents(self.allocator, self.root);
        if (self.mutex_name_len == 0) return error.IoFailure;
        const handle = win32.CreateMutexW(null, 0, @ptrCast(&self.mutex_name)) orelse return error.IoFailure;
        // Manager operations run on the UI thread. Another process may hold
        // this mutex while stalled in filesystem I/O; never wait for it here.
        const wait = win32.WaitForSingleObject(handle, 0);
        if (wait != win32.WAIT_OBJECT_0 and wait != win32.WAIT_ABANDONED) {
            _ = win32.CloseHandle(handle);
            return error.IoFailure;
        }
        return handle;
    }

    fn unlock(handle: win32.HANDLE) void {
        _ = win32.ReleaseMutex(handle);
        _ = win32.CloseHandle(handle);
    }

    fn path(self: *const Store, name: []const u8) StoreError![]u8 {
        if (!workspace_mod.validWorkspaceName(name)) return error.InvalidName;
        var file_name = self.allocator.alloc(u8, name.len + 5) catch return error.OutOfMemory;
        @memcpy(file_name[0..name.len], name);
        @memcpy(file_name[name.len..][0..5], ".toml");
        defer self.allocator.free(file_name);
        const result = std.fs.path.join(self.allocator, &.{ self.root, file_name }) catch return error.OutOfMemory;
        errdefer self.allocator.free(result);
        try rejectReparseComponents(self.allocator, result);
        return result;
    }

    pub fn pathForName(self: *const Store, name: []const u8) StoreError![]u8 {
        return self.path(name);
    }

    fn namesEqual(self: *const Store, a: []const u8, b: []const u8) StoreError!bool {
        const aw = std.unicode.utf8ToUtf16LeAllocZ(self.allocator, a) catch return error.OutOfMemory;
        defer self.allocator.free(aw);
        const bw = std.unicode.utf8ToUtf16LeAllocZ(self.allocator, b) catch return error.OutOfMemory;
        defer self.allocator.free(bw);
        return win32.CompareStringOrdinal(aw.ptr, @intCast(aw.len), bw.ptr, @intCast(bw.len), 1) == win32.CSTR_EQUAL;
    }

    fn findCollisionLocked(self: *Store, name: []const u8, except_name: ?[]const u8) StoreError!bool {
        var dir = std.Io.Dir.cwd().openDir(self.io, self.root, .{ .iterate = true }) catch return error.IoFailure;
        defer dir.close(self.io);
        var iter = dir.iterate();
        while (iter.next(self.io) catch return error.IoFailure) |entry| {
            if (entry.kind != .file or !std.ascii.endsWithIgnoreCase(entry.name, ".toml")) continue;
            const existing = entry.name[0 .. entry.name.len - 5];
            if (except_name) |except| if (try self.namesEqual(existing, except)) continue;
            if (try self.namesEqual(existing, name)) return true;
        }
        return false;
    }

    fn countLocked(self: *Store) StoreError!usize {
        var dir = std.Io.Dir.cwd().openDir(self.io, self.root, .{ .iterate = true }) catch return error.IoFailure;
        defer dir.close(self.io);
        var count: usize = 0;
        var iter = dir.iterate();
        while (iter.next(self.io) catch return error.IoFailure) |entry| {
            if (entry.kind != .file or !std.ascii.endsWithIgnoreCase(entry.name, ".toml")) continue;
            if (!workspace_mod.validWorkspaceName(entry.name[0 .. entry.name.len - 5])) continue;
            count += 1;
            if (count > MaxWorkspaces) return error.TooManyWorkspaces;
        }
        return count;
    }

    fn writeLocked(self: *Store, name: []const u8, ws: *const workspace_mod.Workspace, overwrite: bool) StoreError!void {
        var named = ws.*;
        named.setName(name) catch return error.InvalidName;
        const bytes = workspace_mod.serialize(self.allocator, &named) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.MalformedWorkspace,
        };
        defer self.allocator.free(bytes);
        const target = try self.path(name);
        defer self.allocator.free(target);
        const status = output_export.writeAtomicUtf8(self.allocator, target, bytes, overwrite);
        switch (status) {
            .written => {},
            .already_exists => return error.NameAlreadyExists,
            else => return error.IoFailure,
        }
    }

    fn readLocked(self: *Store, name: []const u8) StoreError![]u8 {
        const p = try self.path(name);
        defer self.allocator.free(p);
        return workspace_mod.readWorkspaceFileAlloc(self.allocator, self.io, p) catch |err| switch (err) {
            error.TooLarge => return error.MalformedWorkspace,
            else => return error.NotFound,
        };
    }

    fn fingerprintBytes(bytes: []const u8) Fingerprint {
        var digest: Fingerprint = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        return digest;
    }

    pub fn fingerprint(self: *Store, name: []const u8) StoreError!Fingerprint {
        if (!workspace_mod.validWorkspaceName(name)) return error.InvalidName;
        const mutex = try self.lock();
        defer unlock(mutex);
        const bytes = try self.readLocked(name);
        defer self.allocator.free(bytes);
        return fingerprintBytes(bytes);
    }

    pub fn saveNew(self: *Store, name: []const u8, ws: *const workspace_mod.Workspace) StoreError!void {
        const mutex = try self.lock();
        defer unlock(mutex);
        if (!workspace_mod.validWorkspaceName(name)) return error.InvalidName;
        if (try self.findCollisionLocked(name, null)) return error.NameAlreadyExists;
        if (try self.countLocked() >= MaxWorkspaces) return error.TooManyWorkspaces;
        try self.writeLocked(name, ws, false);
    }

    pub fn update(self: *Store, name: []const u8, ws: *const workspace_mod.Workspace) StoreError!void {
        const mutex = try self.lock();
        defer unlock(mutex);
        if (!workspace_mod.validWorkspaceName(name)) return error.InvalidName;
        if (!try self.findCollisionLocked(name, null)) return error.NotFound;
        try self.writeLocked(name, ws, true);
    }

    pub fn updateIfUnchanged(self: *Store, name: []const u8, ws: *const workspace_mod.Workspace, expected: Fingerprint) StoreError!void {
        const mutex = try self.lock();
        defer unlock(mutex);
        if (!workspace_mod.validWorkspaceName(name)) return error.InvalidName;
        const current = try self.readLocked(name);
        defer self.allocator.free(current);
        const current_fingerprint = fingerprintBytes(current);
        if (!std.mem.eql(u8, &current_fingerprint, &expected)) return error.ConcurrentChange;
        try self.writeLocked(name, ws, true);
    }

    pub fn open(self: *Store, name: []const u8) StoreError!workspace_mod.Workspace {
        const snapshot = try self.openSnapshot(name);
        return snapshot.workspace;
    }

    pub fn openSnapshot(self: *Store, name: []const u8) StoreError!Snapshot {
        if (!workspace_mod.validWorkspaceName(name)) return error.InvalidName;
        const mutex = try self.lock();
        defer unlock(mutex);
        const bytes = try self.readLocked(name);
        defer self.allocator.free(bytes);
        const parsed = workspace_mod.parse(self.allocator, bytes) catch return error.MalformedWorkspace;
        if (!try self.namesEqual(parsed.nameSlice(), name)) return error.MalformedWorkspace;
        return .{ .workspace = parsed, .fingerprint = fingerprintBytes(bytes) };
    }

    pub fn duplicate(self: *Store, source_name: []const u8, new_name: []const u8) StoreError!void {
        const ws = try self.open(source_name);
        return self.saveNew(new_name, &ws);
    }

    pub fn rename(self: *Store, old_name: []const u8, new_name: []const u8) StoreError!void {
        return self.renameChecked(old_name, new_name, null);
    }

    pub fn renameIfUnchanged(self: *Store, old_name: []const u8, new_name: []const u8, expected: Fingerprint) StoreError!void {
        return self.renameChecked(old_name, new_name, expected);
    }

    pub fn duplicateIfUnchanged(self: *Store, old_name: []const u8, new_name: []const u8, expected: Fingerprint) StoreError!void {
        const snapshot = try self.openSnapshot(old_name);
        if (!std.mem.eql(u8, &snapshot.fingerprint, &expected)) return error.ConcurrentChange;
        try self.saveNew(new_name, &snapshot.workspace);
    }

    fn renameChecked(self: *Store, old_name: []const u8, new_name: []const u8, expected: ?Fingerprint) StoreError!void {
        const mutex = try self.lock();
        defer unlock(mutex);
        if (!workspace_mod.validWorkspaceName(old_name) or !workspace_mod.validWorkspaceName(new_name)) return error.InvalidName;
        if (!try self.findCollisionLocked(old_name, null)) return error.NotFound;
        if (try self.findCollisionLocked(new_name, old_name)) return error.NameAlreadyExists;
        const old_path = try self.path(old_name);
        defer self.allocator.free(old_path);
        const new_path = try self.path(new_name);
        defer self.allocator.free(new_path);
        const bytes = workspace_mod.readWorkspaceFileAlloc(self.allocator, self.io, old_path) catch |err| switch (err) {
            error.TooLarge => return error.MalformedWorkspace,
            else => return error.NotFound,
        };
        defer self.allocator.free(bytes);
        if (expected) |fingerprint_value| {
            const actual = fingerprintBytes(bytes);
            if (!std.mem.eql(u8, &actual, &fingerprint_value)) return error.ConcurrentChange;
        }
        var ws = workspace_mod.parse(self.allocator, bytes) catch return error.MalformedWorkspace;
        ws.setName(new_name) catch return error.InvalidName;
        const encoded = workspace_mod.serialize(self.allocator, &ws) catch return error.MalformedWorkspace;
        defer self.allocator.free(encoded);
        const status = output_export.writeAtomicUtf8(self.allocator, new_path, encoded, false);
        if (status == .already_exists) return error.NameAlreadyExists;
        if (status != .written) return error.IoFailure;
        std.Io.Dir.cwd().deleteFile(self.io, old_path) catch {
            // Both files contain a valid snapshot if cleanup is interrupted.
            return error.IoFailure;
        };
    }

    pub fn delete(self: *Store, name: []const u8) StoreError!void {
        const mutex = try self.lock();
        defer unlock(mutex);
        const p = try self.path(name);
        defer self.allocator.free(p);
        std.Io.Dir.cwd().deleteFile(self.io, p) catch return error.NotFound;
    }

    pub fn deleteIfUnchanged(self: *Store, name: []const u8, expected: Fingerprint) StoreError!void {
        const mutex = try self.lock();
        defer unlock(mutex);
        if (!workspace_mod.validWorkspaceName(name)) return error.InvalidName;
        const current = try self.readLocked(name);
        defer self.allocator.free(current);
        const current_fingerprint = fingerprintBytes(current);
        if (!std.mem.eql(u8, &current_fingerprint, &expected)) return error.ConcurrentChange;
        const p = try self.path(name);
        defer self.allocator.free(p);
        std.Io.Dir.cwd().deleteFile(self.io, p) catch return error.NotFound;
    }

    pub fn list(self: *Store) StoreError![]Entry {
        const mutex = try self.lock();
        defer unlock(mutex);
        var dir = std.Io.Dir.cwd().openDir(self.io, self.root, .{ .iterate = true }) catch return error.IoFailure;
        defer dir.close(self.io);
        var entries: std.ArrayList(Entry) = .empty;
        errdefer {
            for (entries.items) |*entry| entry.deinit(self.allocator);
            entries.deinit(self.allocator);
        }
        var iter = dir.iterate();
        while (iter.next(self.io) catch return error.IoFailure) |file| {
            if (file.kind != .file or !std.ascii.endsWithIgnoreCase(file.name, ".toml")) continue;
            const name = file.name[0 .. file.name.len - 5];
            if (!workspace_mod.validWorkspaceName(name)) continue;
            if (entries.items.len == MaxWorkspaces) return error.TooManyWorkspaces;
            const p = try self.path(name);
            defer self.allocator.free(p);
            const bytes = workspace_mod.readWorkspaceFileAlloc(self.allocator, self.io, p) catch {
                try self.appendEntry(&entries, name, true);
                continue;
            };
            defer self.allocator.free(bytes);
            const parsed = workspace_mod.parse(self.allocator, bytes) catch {
                try self.appendEntry(&entries, name, true);
                continue;
            };
            if (!(try self.namesEqual(parsed.nameSlice(), name))) {
                try self.appendEntry(&entries, name, true);
            } else {
                try self.appendEntry(&entries, name, false);
            }
        }
        return entries.toOwnedSlice(self.allocator) catch error.OutOfMemory;
    }

    pub fn freeList(self: *const Store, entries: []Entry) void {
        for (entries) |*entry| entry.deinit(self.allocator);
        self.allocator.free(entries);
    }

    fn appendEntry(self: *Store, entries: *std.ArrayList(Entry), name: []const u8, malformed: bool) StoreError!void {
        const owned = self.allocator.dupe(u8, name) catch return error.OutOfMemory;
        errdefer self.allocator.free(owned);
        try entries.append(self.allocator, .{ .name = owned, .malformed = malformed });
    }
};

pub fn appDataRoot(allocator: std.mem.Allocator) ?[]u8 {
    const var_name = std.unicode.utf8ToUtf16LeStringLiteral("APPDATA");
    var buf: [512]u16 = undefined;
    const len = win32.GetEnvironmentVariableW(var_name, &buf, @intCast(buf.len));
    if (len == 0 or len >= buf.len) return null;
    const appdata = std.unicode.utf16LeToUtf8Alloc(allocator, buf[0..len]) catch return null;
    defer allocator.free(appdata);
    return std.fs.path.join(allocator, &.{ appdata, "fano", "workspaces" }) catch null;
}

test "workspace mutex contention fails without waiting for the owning thread" {
    var store = try Store.init(std.testing.allocator, std.testing.io, ".", false);
    defer store.deinit();
    const held = try store.lock();
    const Probe = struct {
        store: *Store,
        rejected: bool = false,
        fn run(self: *@This()) void {
            const handle = self.store.lock() catch {
                self.rejected = true;
                return;
            };
            Store.unlock(handle);
        }
    };
    var probe: Probe = .{ .store = &store };
    {
        defer Store.unlock(held);
        const thread = try std.Thread.spawn(.{}, Probe.run, .{&probe});
        thread.join();
        try std.testing.expect(probe.rejected);
    }
    const recovered = try store.lock();
    Store.unlock(recovered);
}
