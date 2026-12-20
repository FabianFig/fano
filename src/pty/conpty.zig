const std = @import("std");
const WorkerThread = @import("../platform/thread.zig").Thread;
const win32 = @import("../platform/win32.zig");
const schema = @import("../config/schema.zig");
const profiles = @import("../terminal/profiles.zig");
const build_options = @import("build_options");

pub const TestFailure = enum { none, job_create, job_configure, process_create, job_assign, process_resume, reader_worker, writer_worker, waiter_worker };
pub var test_failure: TestFailure = .none;
pub var hidden_test_failures_enabled: bool = false;
pub var test_failed_child_reaped: bool = false;
pub fn injectFailure(stage: TestFailure) bool {
    return (@import("builtin").is_test or hidden_test_failures_enabled) and test_failure == stage;
}

pub const CreatePseudoConsoleFn = *const fn (win32.COORD, win32.HANDLE, win32.HANDLE, win32.DWORD, *win32.HPCON) callconv(.winapi) win32.HRESULT;
pub const ResizePseudoConsoleFn = *const fn (win32.HPCON, win32.COORD) callconv(.winapi) win32.HRESULT;
pub const ClosePseudoConsoleFn = *const fn (win32.HPCON) callconv(.winapi) void;

pub const PREVIEW_CONPTY_SHA256 = "82AED4CFB0BED1152FA144EBE8E71AD47B49B6C61586F2DAE8F0EA58947BADFD";
pub const PREVIEW_OPENCONSOLE_SHA256 = "7E04EC7E4691ABF5308831D531CC2B7B8AC61E2B2F3EA52B51BDA810DDF7FF6A";

pub const ConptyApi = struct {
    backend: schema.ConptyBackend,
    module: win32.HMODULE = null,
    owns_module: bool = false,
    create: CreatePseudoConsoleFn,
    resize: ResizePseudoConsoleFn,
    close: ClosePseudoConsoleFn,

    pub fn load(allocator: std.mem.Allocator, io: std.Io, backend: schema.ConptyBackend) !ConptyApi {
        switch (backend) {
            .inbox => {
                const k32_name = std.unicode.utf8ToUtf16LeStringLiteral("kernel32.dll");
                const hmod = win32.GetModuleHandleW(k32_name) orelse return error.MissingKernel32;
                const p_create = win32.GetProcAddress(hmod, "CreatePseudoConsole") orelse return error.MissingConptyExport;
                const p_resize = win32.GetProcAddress(hmod, "ResizePseudoConsole") orelse return error.MissingConptyExport;
                const p_close = win32.GetProcAddress(hmod, "ClosePseudoConsole") orelse return error.MissingConptyExport;
                return .{
                    .backend = .inbox,
                    .module = hmod,
                    .owns_module = false,
                    .create = @ptrCast(p_create),
                    .resize = @ptrCast(p_resize),
                    .close = @ptrCast(p_close),
                };
            },
            .preview => {
                const dir_utf8 = try findVerifiedPreviewDir(allocator, io);
                defer allocator.free(dir_utf8);

                const dll_path = try std.fs.path.join(allocator, &.{ dir_utf8, "conpty.dll" });
                defer allocator.free(dll_path);
                const oc_path = try std.fs.path.join(allocator, &.{ dir_utf8, "OpenConsole.exe" });
                defer allocator.free(oc_path);

                try verifyFileSha256(allocator, io, dll_path, PREVIEW_CONPTY_SHA256);
                try verifyFileSha256(allocator, io, oc_path, PREVIEW_OPENCONSOLE_SHA256);

                const dll_raw_w = try std.unicode.utf8ToUtf16LeAllocZ(allocator, dll_path);
                defer allocator.free(dll_raw_w);
                var dll_abs_w: [1024]u16 = undefined;
                const abs_len = win32.GetFullPathNameW(dll_raw_w.ptr, @intCast(dll_abs_w.len), &dll_abs_w, null);
                if (abs_len == 0 or abs_len >= dll_abs_w.len) return error.PreviewLoadFailed;
                dll_abs_w[abs_len] = 0;

                const hmod = win32.LoadLibraryExW(
                    @ptrCast(&dll_abs_w),
                    null,
                    win32.LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | win32.LOAD_LIBRARY_SEARCH_SYSTEM32,
                ) orelse return error.PreviewLoadFailed;
                errdefer _ = win32.FreeLibrary(hmod);

                const p_create = win32.GetProcAddress(hmod, "CreatePseudoConsole") orelse return error.MissingConptyExport;
                const p_resize = win32.GetProcAddress(hmod, "ResizePseudoConsole") orelse return error.MissingConptyExport;
                const p_close = win32.GetProcAddress(hmod, "ClosePseudoConsole") orelse return error.MissingConptyExport;
                return .{
                    .backend = .preview,
                    .module = hmod,
                    .owns_module = true,
                    .create = @ptrCast(p_create),
                    .resize = @ptrCast(p_resize),
                    .close = @ptrCast(p_close),
                };
            },
        }
    }

    pub fn deinit(self: *ConptyApi) void {
        if (self.owns_module and self.module != null) {
            _ = win32.FreeLibrary(self.module);
        }
        self.module = null;
        self.owns_module = false;
    }
};

fn verifyFileSha256(allocator: std.mem.Allocator, io: std.Io, path: []const u8, expected_hex: []const u8) !void {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(16 * 1024 * 1024)) catch return error.PreviewFileMissing;
    defer allocator.free(bytes);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    var expected: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&expected, expected_hex) catch return error.InvalidDigest;
    if (!std.mem.eql(u8, &digest, &expected)) {
        return error.PreviewDigestMismatch;
    }
}

fn findVerifiedPreviewDir(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    var candidates = std.ArrayList([]const u8).empty;
    defer candidates.deinit(allocator);

    var owned_paths = std.ArrayList([]u8).empty;
    defer {
        for (owned_paths.items) |p| allocator.free(p);
        owned_paths.deinit(allocator);
    }

    var exe_w: [512]u16 = undefined;
    const wlen = win32.GetModuleFileNameW(null, &exe_w, @intCast(exe_w.len));
    if (wlen > 0) {
        if (std.unicode.utf16LeToUtf8Alloc(allocator, exe_w[0..wlen])) |exe_utf8| {
            defer allocator.free(exe_utf8);
            if (std.fs.path.dirname(exe_utf8)) |dir| {
                const p1 = try std.fs.path.join(allocator, &.{ dir, "backend", "1.26.261109003-preview" });
                try owned_paths.append(allocator, p1);
                try candidates.append(allocator, p1);

                const p2 = try std.fs.path.join(allocator, &.{ dir, "..", "..", "experiments", "B1", "backend", "1.26.261109003-preview" });
                try owned_paths.append(allocator, p2);
                try candidates.append(allocator, p2);

                const p3 = try std.fs.path.join(allocator, &.{ dir, "..", "..", "..", "experiments", "B1", "backend", "1.26.261109003-preview" });
                try owned_paths.append(allocator, p3);
                try candidates.append(allocator, p3);

                if (comptime @import("build_options").enable_graphics) {
                    const candidate_path = try std.fs.path.join(allocator, &.{ dir, "..", "..", "..", "..", "experiments", "B1", "backend", "1.26.261109003-preview" });
                    try owned_paths.append(allocator, candidate_path);
                    try candidates.append(allocator, candidate_path);
                }
            }
        } else |_| {}
    }

    try candidates.append(allocator, "experiments/B1/backend/1.26.261109003-preview");

    for (candidates.items) |cand| {
        const probe = try std.fs.path.join(allocator, &.{ cand, "conpty.dll" });
        defer allocator.free(probe);
        if (std.Io.Dir.cwd().access(io, probe, .{})) |_| {
            return allocator.dupe(u8, cand);
        } else |_| {}
    }
    return error.PreviewBackendNotFound;
}

pub const ByteRingQueue = struct {
    pub const Telemetry = struct { capacity: usize, occupancy: usize, high_water: usize, total_bytes: u64, backpressure_waits: u64, dropped_bytes: u64 };
    allocator: std.mem.Allocator,
    buf: []u8,
    head: usize = 0,
    tail: usize = 0,
    len: usize = 0,
    closed: bool = false,
    high_water: usize = 0,
    total_pushed: u64 = 0,
    backpressure_waits: u64 = 0,
    dropped_bytes: u64 = 0,
    mutex: win32.WinMutex = .{},
    not_empty: win32.WinCondition = .{},
    not_full: win32.WinCondition = .{},
    reply_wake_at: usize = 0,
    test_reply_gate: enum { open, held, open_on_read } = .open,

    pub fn init(allocator: std.mem.Allocator, capacity: usize) !ByteRingQueue {
        const buf = try allocator.alloc(u8, capacity);
        return .{
            .allocator = allocator,
            .buf = buf,
        };
    }

    pub fn deinit(self: *ByteRingQueue) void {
        self.allocator.free(self.buf);
    }

    pub fn telemetry(self: *ByteRingQueue) Telemetry {
        self.mutex.lock();
        defer self.mutex.unlock();
        return .{ .capacity = self.buf.len, .occupancy = self.len, .high_water = self.high_water, .total_bytes = self.total_pushed, .backpressure_waits = self.backpressure_waits, .dropped_bytes = self.dropped_bytes };
    }

    pub fn close(self: *ByteRingQueue) void {
        self.mutex.lock();
        self.closed = true;
        self.not_empty.broadcast();
        self.not_full.broadcast();
        self.mutex.unlock();
    }

    pub fn pushBlocking(self: *ByteRingQueue, data: []const u8) bool {
        var offset: usize = 0;
        self.mutex.lock();
        defer self.mutex.unlock();

        while (offset < data.len) {
            if (self.closed) return false;
            const free_space = self.buf.len - self.len;
            if (free_space == 0) {
                self.backpressure_waits += 1;
                self.not_full.wait(&self.mutex);
                continue;
            }
            const chunk = @min(free_space, data.len - offset);
            const first = @min(chunk, self.buf.len - self.head);
            @memcpy(self.buf[self.head..][0..first], data[offset..][0..first]);
            if (chunk > first) {
                @memcpy(self.buf[0 .. chunk - first], data[offset + first ..][0 .. chunk - first]);
            }
            self.head = (self.head + chunk) % self.buf.len;
            self.len += chunk;
            self.total_pushed += chunk;
            if (self.len > self.high_water) self.high_water = self.len;
            offset += chunk;
            self.not_empty.signal();
        }
        return true;
    }

    pub fn pushBounded(self: *ByteRingQueue, data: []const u8) bool {
        var offset: usize = 0;
        self.mutex.lock();
        defer self.mutex.unlock();

        var retries: u32 = 0;
        while (offset < data.len) {
            if (self.closed) return false;
            const free_space = self.buf.len - self.len;
            if (free_space == 0) {
                self.backpressure_waits += 1;
                if (retries >= 20) {
                    self.dropped_bytes += (data.len - offset);
                    return false;
                }
                retries += 1;
                self.not_full.timedWait(&self.mutex, 5);
                continue;
            }
            const chunk = @min(free_space, data.len - offset);
            const first = @min(chunk, self.buf.len - self.head);
            @memcpy(self.buf[self.head..][0..first], data[offset..][0..first]);
            if (chunk > first) {
                @memcpy(self.buf[0 .. chunk - first], data[offset + first ..][0 .. chunk - first]);
            }
            self.head = (self.head + chunk) % self.buf.len;
            self.len += chunk;
            self.total_pushed += chunk;
            if (self.len > self.high_water) self.high_water = self.len;
            offset += chunk;
            self.not_empty.signal();
        }
        return true;
    }

    pub const ReplyAdmission = enum { accepted, full, closed };

    /// UI paste admission is all-or-nothing and never waits while holding up
    /// the message loop. A retry cannot duplicate an already admitted prefix.
    pub fn tryPushPaste(self: *ByteRingQueue, bytes: []const u8) ReplyAdmission {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.closed) return .closed;
        if (bytes.len > self.buf.len - self.len) return .full;
        if (bytes.len != 0) self.pushWholeLocked(bytes);
        return .accepted;
    }

    pub fn tryPushReply(self: *ByteRingQueue, data: []const u8) ReplyAdmission {
        std.debug.assert(data.len != 0 and data.len <= self.buf.len);
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.closed) return .closed;
        const available = self.buf.len - self.len;
        const reply_space = if (self.test_reply_gate == .open) available else @min(1, available);
        if (reply_space < data.len) {
            self.reply_wake_at = data.len;
            return .full;
        }
        self.reply_wake_at = 0;
        self.pushWholeLocked(data);
        return .accepted;
    }

    fn pushWholeLocked(self: *ByteRingQueue, data: []const u8) void {
        const first = @min(data.len, self.buf.len - self.head);
        @memcpy(self.buf[self.head..][0..first], data[0..first]);
        @memcpy(self.buf[0 .. data.len - first], data[first..]);
        self.head = (self.head + data.len) % self.buf.len;
        self.len += data.len;
        self.total_pushed += data.len;
        self.high_water = @max(self.high_water, self.len);
        self.not_empty.signal();
    }

    // Only the explicit candidate test script calls these. The writer's real
    // dequeue, rather than the script request itself, restores reply capacity.
    pub fn holdTestReplies(self: *ByteRingQueue) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.test_reply_gate = .held;
        return self.total_pushed;
    }

    pub fn releaseTestReplies(self: *ByteRingQueue) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.closed or self.len == self.buf.len or self.test_reply_gate != .held) return false;
        self.test_reply_gate = .open_on_read;
        self.pushWholeLocked("!");
        return true;
    }

    pub fn popWait(self: *ByteRingQueue, dst: []u8) usize {
        return self.popWaitNotify(dst, null);
    }

    pub fn popWaitNotify(self: *ByteRingQueue, dst: []u8, reply_wake: ?*bool) usize {
        self.mutex.lock();
        defer self.mutex.unlock();

        while (self.len == 0 and !self.closed) {
            self.not_empty.wait(&self.mutex);
        }
        if (self.len == 0) return 0;

        const n = @min(self.len, dst.len);
        const first = @min(n, self.buf.len - self.tail);
        @memcpy(dst[0..first], self.buf[self.tail..][0..first]);
        if (n > first) {
            @memcpy(dst[first..n], self.buf[0 .. n - first]);
        }
        self.tail = (self.tail + n) % self.buf.len;
        self.len -= n;
        if (reply_wake) |wake| {
            if (self.test_reply_gate == .open_on_read) self.test_reply_gate = .open;
            if (self.test_reply_gate == .open and self.reply_wake_at != 0 and self.buf.len - self.len >= self.reply_wake_at) {
                self.reply_wake_at = 0;
                wake.* = true;
            }
        }
        self.not_full.signal();
        return n;
    }
};

fn u16EntryMatchesPrefix(entry: []const u16, ascii_prefix: []const u8) bool {
    if (entry.len < ascii_prefix.len) return false;
    for (ascii_prefix, 0..) |ch, i| {
        const u = entry[i];
        if (u > 127) return false;
        if (std.ascii.toLower(@intCast(u)) != std.ascii.toLower(ch)) return false;
    }
    return true;
}

fn u16EntryMatchesKeyEq(entry: []const u16, key_utf8: []const u8) bool {
    if (entry.len <= key_utf8.len) return false;
    if (!u16EntryMatchesPrefix(entry, key_utf8)) return false;
    return entry[key_utf8.len] == '=';
}

fn appendAsciiEnvEntry(list: *std.ArrayList(u16), allocator: std.mem.Allocator, entry: []const u8) !void {
    for (entry) |ch| {
        try list.append(allocator, ch);
    }
    try list.append(allocator, 0);
}

fn appendUtf8EnvPair(list: *std.ArrayList(u16), allocator: std.mem.Allocator, k: []const u8, v: []const u8) !void {
    const kw = try std.unicode.utf8ToUtf16LeAlloc(allocator, k);
    defer allocator.free(kw);
    const vw = try std.unicode.utf8ToUtf16LeAlloc(allocator, v);
    defer allocator.free(vw);
    try list.appendSlice(allocator, kw);
    try list.append(allocator, '=');
    try list.appendSlice(allocator, vw);
    try list.append(allocator, 0);
}

pub fn buildChildEnvironment(allocator: std.mem.Allocator, launch: *const profiles.ResolvedLaunch) !?[]u16 {
    const raw_opt = win32.GetEnvironmentStringsW() orelse return null;
    defer _ = win32.FreeEnvironmentStringsW(@ptrCast(raw_opt));

    var out = std.ArrayList(u16).empty;
    errdefer out.deinit(allocator);

    const ptr: [*]const u16 = @ptrCast(raw_opt);
    var idx: usize = 0;
    while (ptr[idx] != 0) {
        const start = idx;
        while (ptr[idx] != 0) : (idx += 1) {}
        const entry = ptr[start..idx];
        idx += 1;

        var skip = u16EntryMatchesPrefix(entry, "TERM=") or
            u16EntryMatchesPrefix(entry, "COLORTERM=") or
            u16EntryMatchesPrefix(entry, "TERM_PROGRAM=") or
            u16EntryMatchesPrefix(entry, "TERM_PROGRAM_VERSION=") or
            u16EntryMatchesPrefix(entry, "WEZTERM_") or
            u16EntryMatchesPrefix(entry, "WT_SESSION=") or
            u16EntryMatchesPrefix(entry, "WT_PROFILE_ID=") or
            u16EntryMatchesPrefix(entry, "KITTY_") or
            u16EntryMatchesPrefix(entry, "GHOSTTY_") or
            u16EntryMatchesPrefix(entry, "ITERM_");
        if (!skip) {
            for (launch.env_entries[0..launch.env_count]) |e| {
                if (u16EntryMatchesKeyEq(entry, e.key())) {
                    skip = true;
                    break;
                }
            }
        }
        if (skip) continue;

        try out.appendSlice(allocator, entry);
        try out.append(allocator, 0);
    }

    try appendAsciiEnvEntry(&out, allocator, "TERM=xterm-256color");
    try appendAsciiEnvEntry(&out, allocator, "COLORTERM=truecolor");
    try appendAsciiEnvEntry(&out, allocator, "TERM_PROGRAM=fano");
    const program_version = try std.fmt.allocPrint(allocator, "TERM_PROGRAM_VERSION={s}", .{build_options.version});
    defer allocator.free(program_version);
    try appendAsciiEnvEntry(&out, allocator, program_version);
    for (launch.env_entries[0..launch.env_count]) |e| {
        try appendUtf8EnvPair(&out, allocator, e.key(), e.value());
    }
    try out.append(allocator, 0);
    return try out.toOwnedSlice(allocator);
}

pub const PtySession = struct {
    allocator: std.mem.Allocator,
    api: ConptyApi,
    hpc: win32.HPCON = null,
    job_handle: win32.HANDLE = null,
    pty_in_write: win32.HANDLE = null,
    pty_out_read: win32.HANDLE = null,
    child_process: win32.HANDLE = null,
    child_pid: u32 = 0,
    session_id: u64 = 0,
    hwnd: win32.HWND = null,
    exe_path: []u8,

    in_queue: ByteRingQueue,
    out_queue: ByteRingQueue,

    ctrl_mutex: win32.WinMutex = .{},
    hpc_closed: bool = false,
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    eof_reached: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    child_exited: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    child_exit_code: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    forced_termination: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    first_byte_qpc: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    launch_start_qpc: i64 = 0,
    child_created_qpc: i64 = 0,

    reader_thread: ?WorkerThread = null,
    writer_thread: ?WorkerThread = null,
    waiter_thread: ?WorkerThread = null,
    reader_tid: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    writer_tid: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    on_output_ctx: ?*anyopaque = null,
    on_output_fn: ?*const fn (?*anyopaque) void = null,

    pub fn spawn(
        allocator: std.mem.Allocator,
        io: std.Io,
        cfg: *const schema.Config,
        launch: *const profiles.ResolvedLaunch,
        cols: u16,
        rows: u16,
        hwnd: win32.HWND,
        session_id: u64,
    ) !*PtySession {
        var api = try ConptyApi.load(allocator, io, cfg.conpty_backend);
        errdefer api.deinit();

        const exe_copy = try allocator.dupe(u8, launch.exe_path);
        errdefer allocator.free(exe_copy);

        var in_queue = try ByteRingQueue.init(allocator, 256 * 1024);
        errdefer in_queue.deinit();
        var out_queue = try ByteRingQueue.init(allocator, 1024 * 1024);
        errdefer out_queue.deinit();

        const sess = try allocator.create(PtySession);
        errdefer allocator.destroy(sess);
        sess.* = .{
            .allocator = allocator,
            .api = api,
            .session_id = session_id,
            .hwnd = hwnd,
            .exe_path = exe_copy,
            .in_queue = in_queue,
            .out_queue = out_queue,
        };

        var pty_in_read: win32.HANDLE = null;
        var pty_in_write: win32.HANDLE = null;
        var pty_out_read: win32.HANDLE = null;
        var pty_out_write: win32.HANDLE = null;
        var sa: win32.SECURITY_ATTRIBUTES = .{ .bInheritHandle = 0 };

        if (win32.CreatePipe(&pty_in_read, &pty_in_write, &sa, 64 * 1024) == 0) {
            return error.CreatePipeFailed;
        }
        errdefer if (pty_in_write != null) {
            _ = win32.CloseHandle(pty_in_write);
        };
        errdefer if (pty_in_read != null) {
            _ = win32.CloseHandle(pty_in_read);
        };

        if (win32.CreatePipe(&pty_out_read, &pty_out_write, &sa, 64 * 1024) == 0) {
            return error.CreatePipeFailed;
        }
        errdefer if (pty_out_read != null) {
            _ = win32.CloseHandle(pty_out_read);
        };
        errdefer if (pty_out_write != null) {
            _ = win32.CloseHandle(pty_out_write);
        };

        var hpc: win32.HPCON = null;
        const size: win32.COORD = .{
            .X = @intCast(@max(2, cols)),
            .Y = @intCast(@max(1, rows)),
        };
        const hr = api.create(size, pty_in_read, pty_out_write, 0, &hpc);
        if (hr < 0 or hpc == null) {
            return error.CreatePseudoConsoleFailed;
        }
        sess.hpc = hpc;
        sess.pty_in_write = pty_in_write;
        sess.pty_out_read = pty_out_read;

        _ = win32.CloseHandle(pty_in_read);
        pty_in_read = null;
        _ = win32.CloseHandle(pty_out_write);
        pty_out_write = null;

        errdefer {
            api.close(hpc);
            sess.hpc_closed = true;
            sess.hpc = null;
        }

        var attr_size: usize = 0;
        _ = win32.InitializeProcThreadAttributeList(null, 1, 0, &attr_size);
        if (attr_size == 0) return error.AttributeListFailed;
        const attr_buf = try allocator.alloc(u8, attr_size);
        defer allocator.free(attr_buf);

        if (win32.InitializeProcThreadAttributeList(attr_buf.ptr, 1, 0, &attr_size) == 0) {
            return error.AttributeListFailed;
        }
        defer win32.DeleteProcThreadAttributeList(attr_buf.ptr);

        if (win32.UpdateProcThreadAttribute(
            attr_buf.ptr,
            0,
            win32.PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
            hpc,
            @sizeOf(win32.HPCON),
            null,
            null,
        ) == 0) {
            return error.UpdateAttributeFailed;
        }

        const app_w = try std.unicode.utf8ToUtf16LeAllocZ(allocator, launch.exe_path);
        defer allocator.free(app_w);
        const cmd_w = try std.unicode.utf8ToUtf16LeAllocZ(allocator, launch.cmdline_utf8);
        defer allocator.free(cmd_w);

        var cwd_w: ?[:0]u16 = null;
        defer if (cwd_w) |w| allocator.free(w);
        if (launch.cwd_utf8) |cwd_slice| {
            cwd_w = try std.unicode.utf8ToUtf16LeAllocZ(allocator, cwd_slice);
        }

        const env_block = try buildChildEnvironment(allocator, launch);
        defer if (env_block) |b| allocator.free(b);

        // Per-session Job Object guarantees descendants are terminated when the
        // terminal closes. Fail closed if containment cannot be established;
        // the suspended child must never run outside its cleanup job.
        var job_handle: win32.HANDLE = null;
        errdefer if (job_handle != null) {
            _ = win32.CloseHandle(job_handle);
        };
        if (injectFailure(.job_create)) return error.CreateJobFailed;
        if (win32.CreateJobObjectW(null, null)) |job| {
            var job_info: win32.JOBOBJECT_EXTENDED_LIMIT_INFORMATION = .{};
            job_info.BasicLimitInformation.LimitFlags = win32.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            if (!injectFailure(.job_configure) and win32.SetInformationJobObject(
                job,
                win32.JobObjectExtendedLimitInformation,
                @ptrCast(&job_info),
                @sizeOf(win32.JOBOBJECT_EXTENDED_LIMIT_INFORMATION),
            ) != 0) {
                job_handle = job;
            } else {
                _ = win32.CloseHandle(job);
            }
        }
        if (job_handle == null) return error.CreateJobFailed;

        var si: win32.STARTUPINFOEXW = .{};
        si.StartupInfo.cb = @sizeOf(win32.STARTUPINFOEXW);
        si.lpAttributeList = attr_buf.ptr;
        var pi: win32.PROCESS_INFORMATION = .{};

        _ = win32.QueryPerformanceCounter(&sess.launch_start_qpc);
        if (injectFailure(.process_create)) return error.CreateProcessFailed;
        if (win32.CreateProcessW(
            app_w.ptr,
            cmd_w.ptr,
            null,
            null,
            0,
            win32.EXTENDED_STARTUPINFO_PRESENT | win32.CREATE_UNICODE_ENVIRONMENT | win32.CREATE_SUSPENDED,
            if (env_block) |b| @ptrCast(b.ptr) else null,
            if (cwd_w) |w| w.ptr else null,
            &si,
            &pi,
        ) == 0) {
            return error.CreateProcessFailed;
        }
        errdefer _ = win32.CloseHandle(pi.hThread);
        errdefer _ = win32.CloseHandle(pi.hProcess);
        errdefer {
            _ = win32.TerminateProcess(pi.hProcess, 1);
            const reaped = win32.WaitForSingleObject(pi.hProcess, 5000) == win32.WAIT_OBJECT_0;
            if (@import("builtin").is_test) test_failed_child_reaped = reaped;
        }

        if (injectFailure(.job_assign) or win32.AssignProcessToJobObject(job_handle, pi.hProcess) == 0) return error.AssignJobFailed;
        if (injectFailure(.process_resume) or win32.ResumeThread(pi.hThread) == 0xFFFFFFFF) {
            if (job_handle != null) {
                _ = win32.TerminateJobObject(job_handle, 1);
            } else {
                _ = win32.TerminateProcess(pi.hProcess, 1);
            }
            return error.ResumeProcessFailed;
        }
        _ = win32.QueryPerformanceCounter(&sess.child_created_qpc);

        _ = win32.CloseHandle(pi.hThread);
        pi.hThread = null;
        sess.child_process = pi.hProcess;
        pi.hProcess = null;
        sess.child_pid = pi.dwProcessId;
        sess.job_handle = job_handle;
        job_handle = null;
        return sess;
    }

    pub fn startWorkers(self: *PtySession, ctx: ?*anyopaque, on_output: *const fn (?*anyopaque) void) !void {
        self.on_output_ctx = ctx;
        self.on_output_fn = on_output;
        if (injectFailure(.reader_worker)) return error.InjectedWorkerFailure;
        self.reader_thread = try WorkerThread.spawn(readerWorker, self);
        if (injectFailure(.writer_worker)) return error.InjectedWorkerFailure;
        self.writer_thread = try WorkerThread.spawn(writerWorker, self);
        if (injectFailure(.waiter_worker)) return error.InjectedWorkerFailure;
        self.waiter_thread = try WorkerThread.spawn(waiterWorker, self);
    }

    pub fn resize(self: *PtySession, cols: u16, rows: u16) void {
        self.ctrl_mutex.lock();
        defer self.ctrl_mutex.unlock();
        if (self.hpc_closed or self.hpc == null) return;
        const size: win32.COORD = .{
            .X = @intCast(@max(2, cols)),
            .Y = @intCast(@max(1, rows)),
        };
        _ = self.api.resize(self.hpc, size);
    }

    pub fn writeInput(self: *PtySession, bytes: []const u8) bool {
        if (bytes.len == 0 or self.stopping.load(.acquire)) return true;
        return self.in_queue.pushBounded(bytes);
    }

    pub fn tryWriteGraphicsReply(self: *PtySession, bytes: []const u8) ByteRingQueue.ReplyAdmission {
        if (self.stopping.load(.acquire)) return .closed;
        return self.in_queue.tryPushReply(bytes);
    }

    pub fn writePaste(self: *PtySession, bytes: []const u8) bool {
        if (bytes.len == 0 or self.stopping.load(.acquire)) return true;
        // Stream large pastes in queue-friendly chunks without silent truncation while still respecting shutdown
        var offset: usize = 0;
        const chunk_max: usize = 32 * 1024;
        while (offset < bytes.len and !self.stopping.load(.acquire)) {
            const end = @min(bytes.len, offset + chunk_max);
            if (!self.in_queue.pushBlocking(bytes[offset..end])) return false;
            offset = end;
        }
        return offset == bytes.len;
    }

    fn closeHpcOnce(self: *PtySession) void {
        self.ctrl_mutex.lock();
        const hpc = self.hpc;
        const already = self.hpc_closed;
        self.hpc_closed = true;
        self.hpc = null;
        self.ctrl_mutex.unlock();
        if (!already and hpc != null) {
            self.api.close(hpc);
        }
    }

    fn cancelSynchronousIoOnThread(thread_id: u32) void {
        if (thread_id == 0) return;
        const ht = win32.OpenThread(win32.THREAD_TERMINATE | win32.THREAD_SYNCHRONIZE, 0, thread_id);
        if (ht != null) {
            _ = win32.CancelSynchronousIo(ht);
            _ = win32.CloseHandle(ht);
        }
    }

    pub fn beginStopAndCancelIo(self: *PtySession) void {
        self.stopping.store(true, .release);
        self.in_queue.close();
        self.out_queue.close();

        // Wake the writer from a blocked WriteFile without closing the pipe
        // handle out from under the worker thread. The handle is closed only
        // after writer_thread has been joined.
        PtySession.cancelSynchronousIoOnThread(self.writer_tid.load(.acquire));

        self.closeHpcOnce();
        // A second cancellation closes the race where the writer entered
        // WriteFile just after the first CancelSynchronousIo call.
        PtySession.cancelSynchronousIoOnThread(self.writer_tid.load(.acquire));

        if (self.child_process != null and !self.child_exited.load(.acquire)) {
            const wait_res = win32.WaitForSingleObject(self.child_process, 1200);
            if (wait_res != win32.WAIT_OBJECT_0 and !self.child_exited.load(.acquire)) {
                self.forced_termination.store(true, .release);
                if (self.job_handle != null) {
                    _ = win32.TerminateJobObject(self.job_handle, 1);
                } else {
                    _ = win32.TerminateProcess(self.child_process, 1);
                }
                _ = win32.WaitForSingleObject(self.child_process, 1000);
            }
        }
        // Even if the root shell exited on its own, terminate any surviving
        // descendants in this session's job before tearing down resources.
        if (self.job_handle != null) {
            _ = win32.TerminateJobObject(self.job_handle, 1);
        }
        // Re-cancel the writer thread after job/process teardown in case it
        // registered its TID or entered WriteFile after the initial cancels.
        PtySession.cancelSynchronousIoOnThread(self.writer_tid.load(.acquire));

        if (!self.eof_reached.load(.acquire)) {
            PtySession.cancelSynchronousIoOnThread(self.reader_tid.load(.acquire));
        }

        if (self.writer_thread) |t| {
            t.join();
            self.writer_thread = null;
        }
        if (self.pty_in_write != null) {
            _ = win32.CloseHandle(self.pty_in_write);
            self.pty_in_write = null;
        }
        if (self.reader_thread) |t| {
            t.join();
            self.reader_thread = null;
        }
        if (self.waiter_thread) |t| {
            t.join();
            self.waiter_thread = null;
        }
    }

    pub fn destroyHandlesAndFree(self: *PtySession) void {
        if (self.pty_in_write != null) {
            _ = win32.CloseHandle(self.pty_in_write);
            self.pty_in_write = null;
        }
        if (self.pty_out_read != null) {
            _ = win32.CloseHandle(self.pty_out_read);
            self.pty_out_read = null;
        }
        if (self.job_handle != null) {
            _ = win32.CloseHandle(self.job_handle);
            self.job_handle = null;
        }
        if (self.child_process != null) {
            _ = win32.CloseHandle(self.child_process);
            self.child_process = null;
        }

        self.in_queue.deinit();
        self.out_queue.deinit();
        self.allocator.free(self.exe_path);
        self.api.deinit();
        self.allocator.destroy(self);
    }

    pub fn shutdownAndDestroy(self: *PtySession) void {
        self.beginStopAndCancelIo();
        self.destroyHandlesAndFree();
    }

    fn readerWorker(self: *PtySession) void {
        self.reader_tid.store(win32.GetCurrentThreadId(), .release);
        var buf: [32 * 1024]u8 = undefined;
        while (!self.stopping.load(.acquire)) {
            var n_read: win32.DWORD = 0;
            const ok = win32.ReadFile(self.pty_out_read, &buf, @intCast(buf.len), &n_read, null);
            if (ok == 0 or n_read == 0) {
                break;
            }
            if (self.first_byte_qpc.load(.acquire) == 0) {
                var t: i64 = 0;
                _ = win32.QueryPerformanceCounter(&t);
                _ = self.first_byte_qpc.cmpxchgStrong(0, t, .acq_rel, .acquire);
            }
            if (!self.out_queue.pushBlocking(buf[0..n_read])) {
                break;
            }
            if (self.on_output_fn) |cb| {
                cb(self.on_output_ctx);
            }
        }
        self.eof_reached.store(true, .release);
        self.out_queue.close();
        if (self.on_output_fn) |cb| {
            cb(self.on_output_ctx);
        }
    }

    fn writerWorker(self: *PtySession) void {
        self.writer_tid.store(win32.GetCurrentThreadId(), .release);
        const graphics = @import("build_options").enable_graphics;
        defer if (graphics) {
            self.in_queue.close();
            self.postInputCapacityWake();
        };
        var buf: [8192]u8 = undefined;
        while (!self.stopping.load(.acquire)) {
            var reply_wake = false;
            const n = self.in_queue.popWaitNotify(&buf, if (graphics) &reply_wake else null);
            if (reply_wake) self.postInputCapacityWake();
            if (n == 0) break;
            var off: usize = 0;
            while (off < n and !self.stopping.load(.acquire)) {
                var written: win32.DWORD = 0;
                const h = self.pty_in_write orelse break;
                const ok = win32.WriteFile(h, buf[off..].ptr, @intCast(n - off), &written, null);
                if (ok == 0 or written == 0) {
                    return;
                }
                off += written;
            }
        }
    }

    fn postInputCapacityWake(self: *PtySession) void {
        if (self.hwnd != null and !self.stopping.load(.acquire)) {
            // A non-session wake leaves the VT worker's coalescing flag alone.
            _ = win32.PostMessageW(self.hwnd, win32.WM_USER_VT_WAKE, 0, 0);
        }
    }

    fn waiterWorker(self: *PtySession) void {
        if (self.child_process == null) return;
        _ = win32.WaitForSingleObject(self.child_process, win32.INFINITE);
        var code: win32.DWORD = 0;
        _ = win32.GetExitCodeProcess(self.child_process, &code);
        self.child_exit_code.store(code, .release);
        self.child_exited.store(true, .release);

        w32SleepDrain();
        self.closeHpcOnce();
        if (self.hwnd != null and !self.stopping.load(.acquire)) {
            _ = win32.PostMessageW(
                self.hwnd,
                win32.WM_USER_CHILD_EXIT,
                code,
                @bitCast(@as(isize, @bitCast(self.session_id))),
            );
        }
    }

    fn w32SleepDrain() void {
        win32.Sleep(25);
    }
};
