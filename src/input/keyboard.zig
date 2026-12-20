const std = @import("std");
const c = @import("ghostty");
const w32 = @import("../platform/win32.zig");
const Session = @import("../terminal/session.zig").Session;

pub fn isModifierVk(vk: u16) bool {
    return switch (vk) {
        @intCast(w32.VK_SHIFT),
        @intCast(w32.VK_LSHIFT),
        @intCast(w32.VK_RSHIFT),
        @intCast(w32.VK_CONTROL),
        @intCast(w32.VK_LCONTROL),
        @intCast(w32.VK_RCONTROL),
        @intCast(w32.VK_MENU),
        @intCast(w32.VK_LMENU),
        @intCast(w32.VK_RMENU),
        @intCast(w32.VK_LWIN),
        @intCast(w32.VK_RWIN),
        => true,
        else => false,
    };
}

pub fn readWin32Mods() c.GhosttyMods {
    var mods: c.GhosttyMods = 0;
    const down_mask: i16 = @bitCast(@as(u16, 0x8000));
    if ((w32.GetKeyState(w32.VK_SHIFT) & down_mask) != 0) {
        mods |= c.GHOSTTY_MODS_SHIFT;
        if ((w32.GetKeyState(w32.VK_RSHIFT) & down_mask) != 0) {
            mods |= c.GHOSTTY_MODS_SHIFT_SIDE;
        }
    }
    if ((w32.GetKeyState(w32.VK_CONTROL) & down_mask) != 0) {
        mods |= c.GHOSTTY_MODS_CTRL;
        if ((w32.GetKeyState(w32.VK_RCONTROL) & down_mask) != 0) {
            mods |= c.GHOSTTY_MODS_CTRL_SIDE;
        }
    }
    if ((w32.GetKeyState(w32.VK_MENU) & down_mask) != 0) {
        mods |= c.GHOSTTY_MODS_ALT;
        if ((w32.GetKeyState(w32.VK_RMENU) & down_mask) != 0) {
            mods |= c.GHOSTTY_MODS_ALT_SIDE;
        }
    }
    if (((w32.GetKeyState(w32.VK_LWIN) & down_mask) != 0) or ((w32.GetKeyState(w32.VK_RWIN) & down_mask) != 0)) {
        mods |= c.GHOSTTY_MODS_SUPER;
        if ((w32.GetKeyState(w32.VK_RWIN) & down_mask) != 0) {
            mods |= c.GHOSTTY_MODS_SUPER_SIDE;
        }
    }
    if ((w32.GetKeyState(w32.VK_CAPITAL) & 1) != 0) {
        mods |= c.GHOSTTY_MODS_CAPS_LOCK;
    }
    if ((w32.GetKeyState(w32.VK_NUMLOCK) & 1) != 0) {
        mods |= c.GHOSTTY_MODS_NUM_LOCK;
    }
    return mods;
}

pub fn isAltGrModifiers(mods: c.GhosttyMods, units: []const u16) bool {
    const has_printable = units.len > 0 and units[0] >= 0x20 and units[0] != 0x7F;
    if (!has_printable) return false;
    const is_lctrl = (mods & c.GHOSTTY_MODS_CTRL) != 0 and (mods & c.GHOSTTY_MODS_CTRL_SIDE) == 0;
    const is_ralt = (mods & c.GHOSTTY_MODS_ALT) != 0 and (mods & c.GHOSTTY_MODS_ALT_SIDE) != 0;
    return is_lctrl and is_ralt;
}

pub fn resolveAltGrMods(mods: c.GhosttyMods, units: []const u16) c.GhosttyMods {
    if (isAltGrModifiers(mods, units)) {
        return mods & ~@as(c.GhosttyMods, c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_CTRL_SIDE | c.GHOSTTY_MODS_ALT | c.GHOSTTY_MODS_ALT_SIDE);
    }
    return mods;
}

pub fn vkToGhosttyKey(vk: u16, extended: bool) c.GhosttyKey {
    return switch (vk) {
        'A'...'Z' => @as(c.GhosttyKey, @intCast(c.GHOSTTY_KEY_A)) + @as(c.GhosttyKey, vk - 'A'),
        '0'...'9' => @as(c.GhosttyKey, @intCast(c.GHOSTTY_KEY_DIGIT_0)) + @as(c.GhosttyKey, vk - '0'),
        w32.VK_RETURN => if (extended) c.GHOSTTY_KEY_NUMPAD_ENTER else c.GHOSTTY_KEY_ENTER,
        w32.VK_BACK => c.GHOSTTY_KEY_BACKSPACE,
        w32.VK_TAB => c.GHOSTTY_KEY_TAB,
        w32.VK_SPACE => c.GHOSTTY_KEY_SPACE,
        w32.VK_ESCAPE => c.GHOSTTY_KEY_ESCAPE,
        w32.VK_DELETE => if (extended) c.GHOSTTY_KEY_DELETE else c.GHOSTTY_KEY_NUMPAD_DELETE,
        w32.VK_INSERT => if (extended) c.GHOSTTY_KEY_INSERT else c.GHOSTTY_KEY_NUMPAD_INSERT,
        w32.VK_HOME => if (extended) c.GHOSTTY_KEY_HOME else c.GHOSTTY_KEY_NUMPAD_HOME,
        w32.VK_END => if (extended) c.GHOSTTY_KEY_END else c.GHOSTTY_KEY_NUMPAD_END,
        w32.VK_PRIOR => if (extended) c.GHOSTTY_KEY_PAGE_UP else c.GHOSTTY_KEY_NUMPAD_PAGE_UP,
        w32.VK_NEXT => if (extended) c.GHOSTTY_KEY_PAGE_DOWN else c.GHOSTTY_KEY_NUMPAD_PAGE_DOWN,
        w32.VK_LEFT => if (extended) c.GHOSTTY_KEY_ARROW_LEFT else c.GHOSTTY_KEY_NUMPAD_LEFT,
        w32.VK_RIGHT => if (extended) c.GHOSTTY_KEY_ARROW_RIGHT else c.GHOSTTY_KEY_NUMPAD_RIGHT,
        w32.VK_UP => if (extended) c.GHOSTTY_KEY_ARROW_UP else c.GHOSTTY_KEY_NUMPAD_UP,
        w32.VK_DOWN => if (extended) c.GHOSTTY_KEY_ARROW_DOWN else c.GHOSTTY_KEY_NUMPAD_DOWN,
        w32.VK_F1...w32.VK_F12 => @as(c.GhosttyKey, @intCast(c.GHOSTTY_KEY_F1)) + @as(c.GhosttyKey, vk - w32.VK_F1),
        w32.VK_F13...w32.VK_F24 => @as(c.GhosttyKey, @intCast(c.GHOSTTY_KEY_F13)) + @as(c.GhosttyKey, vk - w32.VK_F13),
        w32.VK_NUMPAD0...w32.VK_NUMPAD9 => @as(c.GhosttyKey, @intCast(c.GHOSTTY_KEY_NUMPAD_0)) + @as(c.GhosttyKey, vk - w32.VK_NUMPAD0),
        w32.VK_MULTIPLY => c.GHOSTTY_KEY_NUMPAD_MULTIPLY,
        w32.VK_ADD => c.GHOSTTY_KEY_NUMPAD_ADD,
        w32.VK_SEPARATOR => c.GHOSTTY_KEY_NUMPAD_SEPARATOR,
        w32.VK_SUBTRACT => c.GHOSTTY_KEY_NUMPAD_SUBTRACT,
        w32.VK_DECIMAL => c.GHOSTTY_KEY_NUMPAD_DECIMAL,
        w32.VK_DIVIDE => c.GHOSTTY_KEY_NUMPAD_DIVIDE,
        w32.VK_PAUSE, w32.VK_CANCEL => c.GHOSTTY_KEY_PAUSE,
        w32.VK_SNAPSHOT => c.GHOSTTY_KEY_PRINT_SCREEN,
        w32.VK_SCROLL => c.GHOSTTY_KEY_SCROLL_LOCK,
        @intCast(w32.VK_NUMLOCK) => c.GHOSTTY_KEY_NUM_LOCK,
        w32.VK_APPS => c.GHOSTTY_KEY_CONTEXT_MENU,
        w32.VK_OEM_102 => c.GHOSTTY_KEY_INTL_BACKSLASH,
        0xBA => c.GHOSTTY_KEY_SEMICOLON,
        0xBB => c.GHOSTTY_KEY_EQUAL,
        0xBC => c.GHOSTTY_KEY_COMMA,
        0xBD => c.GHOSTTY_KEY_MINUS,
        0xBE => c.GHOSTTY_KEY_PERIOD,
        0xBF => c.GHOSTTY_KEY_SLASH,
        0xC0 => c.GHOSTTY_KEY_BACKQUOTE,
        0xDB => c.GHOSTTY_KEY_BRACKET_LEFT,
        0xDC => c.GHOSTTY_KEY_BACKSLASH,
        0xDD => c.GHOSTTY_KEY_BRACKET_RIGHT,
        0xDE => c.GHOSTTY_KEY_QUOTE,
        0x10, 0xA0 => c.GHOSTTY_KEY_SHIFT_LEFT,
        0xA1 => c.GHOSTTY_KEY_SHIFT_RIGHT,
        0x11, 0xA2 => c.GHOSTTY_KEY_CONTROL_LEFT,
        0xA3 => c.GHOSTTY_KEY_CONTROL_RIGHT,
        0x12, 0xA4 => c.GHOSTTY_KEY_ALT_LEFT,
        0xA5 => c.GHOSTTY_KEY_ALT_RIGHT,
        0x5B => c.GHOSTTY_KEY_META_LEFT,
        0x5C => c.GHOSTTY_KEY_META_RIGHT,
        else => c.GHOSTTY_KEY_UNIDENTIFIED,
    };
}

fn updateDownModifierMask(down_mods: *c.GhosttyMods, vk: u16, is_down: bool) void {
    const bit: c.GhosttyMods = switch (vk) {
        @intCast(w32.VK_SHIFT), @intCast(w32.VK_LSHIFT) => c.GHOSTTY_MODS_SHIFT,
        @intCast(w32.VK_RSHIFT) => c.GHOSTTY_MODS_SHIFT | c.GHOSTTY_MODS_SHIFT_SIDE,
        @intCast(w32.VK_CONTROL), @intCast(w32.VK_LCONTROL) => c.GHOSTTY_MODS_CTRL,
        @intCast(w32.VK_RCONTROL) => c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_CTRL_SIDE,
        @intCast(w32.VK_MENU), @intCast(w32.VK_LMENU) => c.GHOSTTY_MODS_ALT,
        @intCast(w32.VK_RMENU) => c.GHOSTTY_MODS_ALT | c.GHOSTTY_MODS_ALT_SIDE,
        @intCast(w32.VK_LWIN) => c.GHOSTTY_MODS_SUPER,
        @intCast(w32.VK_RWIN) => c.GHOSTTY_MODS_SUPER | c.GHOSTTY_MODS_SUPER_SIDE,
        else => return,
    };
    if (is_down) {
        down_mods.* |= bit;
    } else {
        down_mods.* &= ~bit;
    }
}

pub fn encodeWin32KeyToBuf(
    term: c.GhosttyTerminal,
    key_enc: c.GhosttyKeyEncoder,
    key_ev: c.GhosttyKeyEvent,
    is_down: bool,
    vk: u16,
    scan: u16,
    extended: bool,
    repeat: bool,
    mods: c.GhosttyMods,
    units: []const u16,
    unshifted_cp: u32,
    out_buf: []u8,
) usize {
    var utf8_buf: [32]u8 = undefined;
    var utf8_len: usize = 0;
    if (units.len > 0 and units[0] >= 0x20 and units[0] != 0x7F) {
        // The converter assumes sufficient capacity, even in ReleaseFast.
        // Physical ToUnicodeEx packets are <=8 units; test/API callers can be
        // larger. Reject the entire invalid/oversized packet before encoding.
        if (units.len > utf8_buf.len) return 0;
        var it = std.unicode.Utf16LeIterator.init(units);
        var needed: usize = 0;
        while (it.nextCodepoint() catch return 0) |cp| {
            const n = std.unicode.utf8CodepointSequenceLength(cp) catch return 0;
            if (n > utf8_buf.len - needed) return 0;
            needed += n;
        }
        utf8_len = std.unicode.utf16LeToUtf8(&utf8_buf, units) catch return 0;
    }
    const effective_mods = resolveAltGrMods(mods, units);

    _ = c.ghostty_key_encoder_set_from_terminal(key_enc, term);
    var mc: c.GhosttyTerminalModeConfig = .{ .mode = c.GHOSTTY_MODE_WIN32_INPUT, .value = false };
    var win32_mode: bool = false;
    if (c.ghostty_terminal_get(term, c.GHOSTTY_TERMINAL_DATA_MODE, &mc) == c.GHOSTTY_SUCCESS) {
        win32_mode = mc.value;
    }
    _ = c.ghostty_key_encoder_set(key_enc, c.GHOSTTY_KEY_ENCODER_OPT_WIN32_INPUT, &win32_mode);

    const action: c.GhosttyKeyAction = if (!is_down)
        c.GHOSTTY_KEY_ACTION_RELEASE
    else if (repeat)
        c.GHOSTTY_KEY_ACTION_REPEAT
    else
        c.GHOSTTY_KEY_ACTION_PRESS;
    _ = c.ghostty_key_event_set_action(key_ev, action);
    _ = c.ghostty_key_event_set_key(key_ev, vkToGhosttyKey(vk, extended));
    _ = c.ghostty_key_event_set_mods(key_ev, effective_mods);
    _ = c.ghostty_key_event_set_consumed_mods(key_ev, 0);
    _ = c.ghostty_key_event_set_composing(key_ev, false);
    _ = c.ghostty_key_event_set_unshifted_codepoint(key_ev, unshifted_cp);

    const w32_info: c.GhosttyKeyEventWin32 = .{
        .virtual_key = vk,
        .scan_code = scan,
        .extended = extended,
        .has_unicode_char = units.len > 0,
        .unicode_char = if (units.len > 0) units[0] else 0,
    };
    _ = c.ghostty_key_event_set_win32(key_ev, w32_info);
    _ = c.ghostty_key_event_set_utf8(key_ev, .{
        .ptr = if (utf8_len > 0) &utf8_buf else null,
        .len = utf8_len,
    });
    var out_written: usize = 0;
    _ = c.ghostty_key_encoder_encode(key_enc, key_ev, out_buf.ptr, out_buf.len, &out_written);
    _ = c.ghostty_key_event_set_utf8(key_ev, .{ .ptr = null, .len = 0 });
    return out_written;
}

pub fn encodeAndSendWin32Key(
    sess: *Session,
    is_down: bool,
    vk: u16,
    scan: u16,
    extended: bool,
    repeat: bool,
    mods: c.GhosttyMods,
    units: []const u16,
) void {
    if (sess.pty == null) return;
    const mapped = w32.MapVirtualKeyW(vk, 2); // MAPVK_VK_TO_CHAR
    const unshifted_cp: u32 = if ((mapped & 0x80000000) == 0) (mapped & 0xFFFF) else 0;

    var out_buf: [256]u8 = undefined;
    var out_written: usize = 0;
    {
        sess.mutex.lock();
        defer sess.mutex.unlock();
        if (sess.term == null or sess.key_enc == null or sess.key_ev == null) return;
        updateDownModifierMask(&sess.active_down_mods, vk, is_down);
        out_written = encodeWin32KeyToBuf(
            sess.term,
            sess.key_enc,
            sess.key_ev,
            is_down,
            vk,
            scan,
            extended,
            repeat,
            mods,
            units,
            unshifted_cp,
            &out_buf,
        );
    }

    if (out_written > 0) {
        if (is_down and !isModifierVk(vk)) {
            sess.scrollViewportBottom();
        }
        if (sess.pty) |p| _ = p.writeInput(out_buf[0..out_written]);
    }
}

pub fn releaseHeldModifiers(sess: *Session) void {
    const held_pairs = [_]struct {
        bit: c.GhosttyMods,
        vk: u16,
        extended: bool,
    }{
        .{ .bit = c.GHOSTTY_MODS_SHIFT, .vk = @intCast(w32.VK_SHIFT), .extended = false },
        .{ .bit = c.GHOSTTY_MODS_CTRL, .vk = @intCast(w32.VK_CONTROL), .extended = false },
        .{ .bit = c.GHOSTTY_MODS_ALT, .vk = @intCast(w32.VK_MENU), .extended = false },
        .{ .bit = c.GHOSTTY_MODS_SUPER, .vk = @intCast(w32.VK_LWIN), .extended = true },
    };

    var total_buf: [512]u8 = undefined;
    var total_len: usize = 0;
    {
        sess.mutex.lock();
        defer sess.mutex.unlock();
        if (sess.term == null or sess.key_enc == null or sess.key_ev == null) return;
        if (sess.active_down_mods == 0) return;

        for (held_pairs) |entry| {
            if ((sess.active_down_mods & entry.bit) != 0) {
                var side_vk = entry.vk;
                var ext = entry.extended;
                if (entry.bit == c.GHOSTTY_MODS_SHIFT and (sess.active_down_mods & c.GHOSTTY_MODS_SHIFT_SIDE) != 0) {
                    side_vk = @intCast(w32.VK_RSHIFT);
                } else if (entry.bit == c.GHOSTTY_MODS_CTRL and (sess.active_down_mods & c.GHOSTTY_MODS_CTRL_SIDE) != 0) {
                    side_vk = @intCast(w32.VK_RCONTROL);
                    ext = true;
                } else if (entry.bit == c.GHOSTTY_MODS_ALT and (sess.active_down_mods & c.GHOSTTY_MODS_ALT_SIDE) != 0) {
                    side_vk = @intCast(w32.VK_RMENU);
                    ext = true;
                } else if (entry.bit == c.GHOSTTY_MODS_SUPER and (sess.active_down_mods & c.GHOSTTY_MODS_SUPER_SIDE) != 0) {
                    side_vk = @intCast(w32.VK_RWIN);
                }
                sess.active_down_mods &= ~(entry.bit | (entry.bit << 6));
                if (total_len < total_buf.len) {
                    total_len += encodeWin32KeyToBuf(
                        sess.term,
                        sess.key_enc,
                        sess.key_ev,
                        false,
                        side_vk,
                        @intCast(w32.MapVirtualKeyW(side_vk, 0) & 0xFF),
                        ext,
                        false,
                        sess.active_down_mods,
                        &.{},
                        0,
                        total_buf[total_len..],
                    );
                }
            }
        }
        sess.active_down_mods = 0;
    }
    if (total_len > 0) {
        if (sess.pty) |p| _ = p.writeInput(total_buf[0..total_len]);
    }
}

pub fn encodeAndSendFocusEvent(sess: *Session, gained: bool) void {
    if (sess.pty == null) return;
    var buf: [16]u8 = undefined;
    var written: usize = 0;
    {
        sess.mutex.lock();
        defer sess.mutex.unlock();
        if (sess.term == null) return;
        var mc: c.GhosttyTerminalModeConfig = .{ .mode = c.GHOSTTY_MODE_FOCUS_EVENT, .value = false };
        if (c.ghostty_terminal_get(sess.term, c.GHOSTTY_TERMINAL_DATA_MODE, &mc) != c.GHOSTTY_SUCCESS or !mc.value) {
            return;
        }
        const ev: c.GhosttyFocusEvent = if (gained) c.GHOSTTY_FOCUS_GAINED else c.GHOSTTY_FOCUS_LOST;
        _ = c.ghostty_focus_encode(ev, &buf, buf.len, &written);
    }
    if (written > 0) {
        if (sess.pty) |p| _ = p.writeInput(buf[0..written]);
    }
}

pub const MouseSizeContext = struct {
    client_w: u32,
    client_h: u32,
    cell_w: u32,
    cell_h: u32,
    pad_top: u32,
    pad_bottom: u32,
    pad_left: u32,
    pad_right: u32,
};

pub fn tryForwardMouse(
    sess: *Session,
    size_ctx: MouseSizeContext,
    action: c.GhosttyMouseAction,
    button: ?c.GhosttyMouseButton,
    sx: i32,
    sy: i32,
    mods: c.GhosttyMods,
    any_pressed: bool,
) bool {
    if (sess.pty == null) return false;
    if ((mods & c.GHOSTTY_MODS_SHIFT) != 0) return false;

    var out_buf: [128]u8 = undefined;
    var out_written: usize = 0;
    {
        sess.mutex.lock();
        defer sess.mutex.unlock();
        if (sess.term == null or sess.mouse_enc == null or sess.mouse_ev == null) return false;

        var tracking: bool = false;
        if (c.ghostty_terminal_get(sess.term, c.GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, &tracking) != c.GHOSTTY_SUCCESS or !tracking) {
            return false;
        }

        _ = c.ghostty_mouse_encoder_set_from_terminal(sess.mouse_enc, sess.term);
        const sz: c.GhosttyMouseEncoderSize = .{
            .size = @sizeOf(c.GhosttyMouseEncoderSize),
            .screen_width = @max(1, size_ctx.client_w),
            .screen_height = @max(1, size_ctx.client_h),
            .cell_width = @max(1, size_ctx.cell_w),
            .cell_height = @max(1, size_ctx.cell_h),
            .padding_top = size_ctx.pad_top,
            .padding_bottom = size_ctx.pad_bottom,
            .padding_right = size_ctx.pad_right,
            .padding_left = size_ctx.pad_left,
        };
        _ = c.ghostty_mouse_encoder_set(sess.mouse_enc, c.GHOSTTY_MOUSE_ENCODER_OPT_SIZE, &sz);
        var pressed = any_pressed;
        _ = c.ghostty_mouse_encoder_set(sess.mouse_enc, c.GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED, &pressed);

        _ = c.ghostty_mouse_event_set_action(sess.mouse_ev, action);
        if (button) |btn| {
            _ = c.ghostty_mouse_event_set_button(sess.mouse_ev, btn);
        } else {
            _ = c.ghostty_mouse_event_clear_button(sess.mouse_ev);
        }
        _ = c.ghostty_mouse_event_set_mods(sess.mouse_ev, mods);
        _ = c.ghostty_mouse_event_set_position(sess.mouse_ev, .{
            .x = @floatFromInt(sx),
            .y = @floatFromInt(sy),
        });

        _ = c.ghostty_mouse_encoder_encode(sess.mouse_enc, sess.mouse_ev, &out_buf, out_buf.len, &out_written);
    }

    if (out_written > 0) {
        if (sess.pty) |p| _ = p.writeInput(out_buf[0..out_written]);
    }
    return true;
}
