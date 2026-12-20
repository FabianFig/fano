const std = @import("std");

const HANDLE = ?*anyopaque;
const DWORD = u32;
const WORD = u16;
const BOOL = i32;
const WCHAR = u16;

const STD_INPUT_HANDLE: DWORD = 0xFFFFFFF6;
const STD_OUTPUT_HANDLE: DWORD = 0xFFFFFFF5;

const ENABLE_PROCESSED_INPUT: DWORD = 0x0001;
const ENABLE_LINE_INPUT: DWORD = 0x0002;
const ENABLE_ECHO_INPUT: DWORD = 0x0004;
const ENABLE_WINDOW_INPUT: DWORD = 0x0008;
const ENABLE_MOUSE_INPUT: DWORD = 0x0010;
const ENABLE_EXTENDED_FLAGS: DWORD = 0x0080;
const ENABLE_VIRTUAL_TERMINAL_INPUT: DWORD = 0x0200;

const ENABLE_PROCESSED_OUTPUT: DWORD = 0x0001;
const ENABLE_VIRTUAL_TERMINAL_PROCESSING: DWORD = 0x0004;

const KEY_EVENT: WORD = 0x0001;
const FOCUS_EVENT: WORD = 0x0010;

const KEY_EVENT_RECORD = extern struct {
    bKeyDown: BOOL,
    wRepeatCount: WORD,
    wVirtualKeyCode: WORD,
    wVirtualScanCode: WORD,
    UnicodeChar: WCHAR,
    dwControlKeyState: DWORD,
};

const FOCUS_EVENT_RECORD = extern struct {
    bSetFocus: BOOL,
};

const INPUT_RECORD = extern struct {
    EventType: WORD,
    _pad: WORD = 0,
    Event: extern union {
        KeyEvent: KEY_EVENT_RECORD,
        FocusEvent: FOCUS_EVENT_RECORD,
        Raw: [16]u8,
    },
};

extern "kernel32" fn GetStdHandle(nStdHandle: DWORD) callconv(.winapi) HANDLE;
extern "kernel32" fn GetConsoleMode(hConsoleHandle: HANDLE, lpMode: *DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn SetConsoleMode(hConsoleHandle: HANDLE, dwMode: DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn SetConsoleCP(wCodePageID: u32) callconv(.winapi) BOOL;
extern "kernel32" fn SetConsoleOutputCP(wCodePageID: u32) callconv(.winapi) BOOL;
extern "kernel32" fn ReadFile(hFile: HANDLE, lpBuffer: [*]u8, nNumberOfBytesToRead: DWORD, lpNumberOfBytesRead: *DWORD, lpOverlapped: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn WriteFile(hFile: HANDLE, lpBuffer: [*]const u8, nNumberOfBytesToWrite: DWORD, lpNumberOfBytesWritten: *DWORD, lpOverlapped: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn ReadConsoleInputW(hConsoleInput: HANDLE, lpBuffer: [*]INPUT_RECORD, nLength: DWORD, lpNumberOfEventsRead: *DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn SetConsoleCtrlHandler(HandlerRoutine: ?*const fn (DWORD) callconv(.winapi) BOOL, Add: BOOL) callconv(.winapi) BOOL;

var g_out: HANDLE = null;

fn writeOut(s: []const u8) void {
    if (g_out == null) return;
    var w: DWORD = 0;
    _ = WriteFile(g_out, s.ptr, @intCast(s.len), &w, null);
}

fn onCtrl(ctrl_type: DWORD) callconv(.winapi) BOOL {
    var buf: [64]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "CTRL_SIG:{d}\r\n", .{ctrl_type}) catch return 1;
    writeOut(msg);
    if (ctrl_type == 1) { // CTRL_BREAK_EVENT
        return 1;
    }
    return 1;
}

pub fn main(init_info: std.process.Init.Minimal) !void {
    _ = SetConsoleCP(65001);
    _ = SetConsoleOutputCP(65001);

    const h_in = GetStdHandle(STD_INPUT_HANDLE);
    g_out = GetStdHandle(STD_OUTPUT_HANDLE);

    var use_records = false;
    var use_vt = false;
    var use_focus = false;
    var use_count = false;
    var arg_it = try init_info.args.iterateAllocator(std.heap.page_allocator);
    defer arg_it.deinit();
    while (arg_it.next()) |a| {
        if (std.mem.eql(u8, a, "--records")) use_records = true;
        if (std.mem.eql(u8, a, "--vt")) use_vt = true;
        if (std.mem.eql(u8, a, "--focus")) use_focus = true;
        if (std.mem.eql(u8, a, "--count")) use_count = true;
    }

    var orig_in_mode: DWORD = 0;
    _ = GetConsoleMode(h_in, &orig_in_mode);
    defer _ = SetConsoleMode(h_in, orig_in_mode);

    var orig_out_mode: DWORD = 0;
    _ = GetConsoleMode(g_out, &orig_out_mode);
    _ = SetConsoleMode(g_out, orig_out_mode | ENABLE_PROCESSED_OUTPUT | ENABLE_VIRTUAL_TERMINAL_PROCESSING);
    defer _ = SetConsoleMode(g_out, orig_out_mode);

    _ = SetConsoleCtrlHandler(&onCtrl, 1);

    if (use_focus) {
        writeOut("\x1b[?1004h");
    }

    if (use_records) {
        // Native console input record mode (closest to PSReadLine ReadConsoleInputW!)
        var mode: DWORD = ENABLE_EXTENDED_FLAGS | ENABLE_WINDOW_INPUT | ENABLE_MOUSE_INPUT;
        if (use_vt) mode |= ENABLE_VIRTUAL_TERMINAL_INPUT;
        _ = SetConsoleMode(h_in, mode);
        writeOut("PROBE_READY_RECORDS\r\n");

        var recs: [32]INPUT_RECORD = undefined;
        var recent: [16]u8 = @splat(0);
        var recent_len: usize = 0;
        while (true) {
            var n_ev: DWORD = 0;
            if (ReadConsoleInputW(h_in, &recs, @intCast(recs.len), &n_ev) == 0 or n_ev == 0) break;
            for (recs[0..n_ev]) |r| {
                var line_buf: [160]u8 = undefined;
                if (r.EventType == KEY_EVENT) {
                    const k = r.Event.KeyEvent;
                    const line = std.fmt.bufPrint(&line_buf, "K:{d}:{x}:{x}:{x}:{x}:{d}\r\n", .{
                        k.bKeyDown,
                        k.wVirtualKeyCode,
                        k.wVirtualScanCode,
                        k.UnicodeChar,
                        k.dwControlKeyState,
                        k.wRepeatCount,
                    }) catch continue;
                    writeOut(line);
                    if (k.bKeyDown != 0 and k.UnicodeChar >= 0x20 and k.UnicodeChar <= 0x7E) {
                        const ch: u8 = @intCast(k.UnicodeChar);
                        if (recent_len < recent.len) {
                            recent[recent_len] = ch;
                            recent_len += 1;
                        } else {
                            @memmove(recent[0 .. recent.len - 1], recent[1..]);
                            recent[recent.len - 1] = ch;
                        }
                        if (std.mem.endsWith(u8, recent[0..recent_len], "EXIT_PROBE")) {
                            writeOut("PROBE_DONE\r\n");
                            return;
                        }
                    }
                } else if (r.EventType == FOCUS_EVENT) {
                    const line = std.fmt.bufPrint(&line_buf, "F:{d}\r\n", .{r.Event.FocusEvent.bSetFocus}) catch continue;
                    writeOut(line);
                }
            }
        }
    } else {
        // Raw VT stdin stream mode (reads exact bytes delivered by ConPTY)
        var mode: DWORD = ENABLE_EXTENDED_FLAGS | ENABLE_VIRTUAL_TERMINAL_INPUT;
        mode &= ~(ENABLE_LINE_INPUT | ENABLE_ECHO_INPUT | ENABLE_PROCESSED_INPUT);
        if (!use_vt) mode &= ~ENABLE_VIRTUAL_TERMINAL_INPUT;
        _ = SetConsoleMode(h_in, mode);
        writeOut(if (use_count) "PROBE_READY_COUNT\r\n" else "PROBE_READY_RAW\r\n");

        var buf: [4096]u8 = undefined;
        var recent: [64]u8 = @splat(0);
        var recent_len: usize = 0;
        var total_bytes: usize = 0;
        while (true) {
            var n_read: DWORD = 0;
            if (ReadFile(h_in, &buf, @intCast(buf.len), &n_read, null) == 0 or n_read == 0) break;
            total_bytes += n_read;

            if (use_count) {
                for (buf[0..n_read]) |b| {
                    if (recent_len < recent.len) {
                        recent[recent_len] = b;
                        recent_len += 1;
                    } else {
                        @memmove(recent[0 .. recent.len - 1], recent[1..]);
                        recent[recent.len - 1] = b;
                    }
                }
                if (std.mem.indexOf(u8, recent[0..recent_len], "EXIT_PROBE") != null) {
                    var msg_buf: [96]u8 = undefined;
                    const msg = std.fmt.bufPrint(&msg_buf, "CNT_BYTES={d}\r\nPROBE_DONE\r\n", .{total_bytes}) catch "CNT_BYTES=0\r\n";
                    writeOut(msg);
                    return;
                }
                continue;
            }

            var hex_buf: [1536]u8 = undefined;
            var pos: usize = 0;
            const hdr = "RX:";
            @memcpy(hex_buf[pos..][0..hdr.len], hdr);
            pos += hdr.len;
            for (buf[0..n_read]) |b| {
                const digits = "0123456789abcdef";
                if (pos + 2 >= hex_buf.len - 4) break;
                hex_buf[pos] = digits[b >> 4];
                hex_buf[pos + 1] = digits[b & 0xF];
                pos += 2;
                if (recent_len < recent.len) {
                    recent[recent_len] = b;
                    recent_len += 1;
                } else {
                    @memmove(recent[0 .. recent.len - 1], recent[1..]);
                    recent[recent.len - 1] = b;
                }
            }
            hex_buf[pos] = '\r';
            hex_buf[pos + 1] = '\n';
            writeOut(hex_buf[0 .. pos + 2]);

            if (std.mem.indexOf(u8, recent[0..recent_len], "EXIT_PROBE") != null) {
                writeOut("PROBE_DONE\r\n");
                return;
            }
        }
    }
}
