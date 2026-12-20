const std = @import("std");

pub const MAX_OPS: usize = 512;
pub const MAX_REPEAT: u16 = 64;
pub const MAX_GROUPS: usize = 32;
pub const MAX_WORK: usize = 8_000_000;
pub const WorkBudget = struct {
    remaining: usize = MAX_WORK,
    exhausted: bool = false,

    fn consume(self: *WorkBudget, cost: usize) bool {
        if (cost > self.remaining) {
            self.exhausted = true;
            return false;
        }
        self.remaining -= cost;
        return true;
    }
};

pub const CompileError = error{
    EmptyPattern,
    UnbalancedParen,
    UnterminatedClass,
    DanglingQuantifier,
    InvalidRepeatRange,
    InvalidEscape,
    PatternTooComplex,
    OutOfMemory,
};

pub fn errorDescription(err: CompileError) []const u8 {
    return switch (err) {
        error.EmptyPattern => "empty pattern",
        error.UnbalancedParen => "unbalanced parenthesis",
        error.UnterminatedClass => "unterminated character class",
        error.DanglingQuantifier => "quantifier has nothing to repeat",
        error.InvalidRepeatRange => "invalid {m,n} repetition range",
        error.InvalidEscape => "trailing or invalid escape",
        error.PatternTooComplex => "regex exceeds complexity limit (max 512 NFA ops)",
        error.OutOfMemory => "out of memory",
    };
}

const OpKind = enum {
    match,
    lit_cp,
    any_non_nl,
    class,
    anchor_start,
    anchor_end,
    jmp,
    split,
};

const ClassRange = struct {
    lo: u21,
    hi: u21,
};

const CharClass = struct {
    negated: bool = false,
    ranges: [32]ClassRange = undefined,
    len: usize = 0,

    fn addRange(self: *CharClass, lo: u21, hi: u21) bool {
        if (self.len >= self.ranges.len) return false;
        self.ranges[self.len] = .{ .lo = lo, .hi = hi };
        self.len += 1;
        return true;
    }

    fn matches(self: *const CharClass, cp: u21, case_sensitive: bool) bool {
        const cmp_cp = if (!case_sensitive and cp < 128) asciiLower(cp) else cp;
        var hit = false;
        for (self.ranges[0..self.len]) |r| {
            const lo = if (!case_sensitive and r.lo < 128) asciiLower(r.lo) else r.lo;
            const hi = if (!case_sensitive and r.hi < 128) asciiLower(r.hi) else r.hi;
            if (!case_sensitive and r.lo < 128 and r.hi < 128) {
                if ((cp >= r.lo and cp <= r.hi) or
                    (cp >= 'A' and cp <= 'Z' and (cp + 32) >= r.lo and (cp + 32) <= r.hi) or
                    (cp >= 'a' and cp <= 'z' and (cp - 32) >= r.lo and (cp - 32) <= r.hi))
                {
                    hit = true;
                    break;
                }
            } else if (cmp_cp >= lo and cmp_cp <= hi) {
                hit = true;
                break;
            }
        }
        return if (self.negated) !hit else hit;
    }
};

fn asciiLower(cp: u21) u21 {
    return if (cp >= 'A' and cp <= 'Z') cp + 32 else cp;
}

const Inst = struct {
    kind: OpKind,
    cp: u21 = 0,
    class_idx: u16 = 0,
    out: u16 = 0,
    out1: u16 = 0,
};

pub const MatchSpan = struct {
    start_byte: usize,
    end_byte: usize,
};

pub const CompiledRegex = struct {
    insts: [MAX_OPS]Inst = undefined,
    inst_len: usize = 0,
    root_start: u16 = 0,
    classes: [64]CharClass = undefined,
    class_len: usize = 0,
    case_sensitive: bool = true,
    anchored_start: bool = false,

    pub fn compile(pattern: []const u8, case_sensitive: bool) CompileError!CompiledRegex {
        if (pattern.len == 0) return error.EmptyPattern;
        var self: CompiledRegex = .{ .case_sensitive = case_sensitive };
        var parser: Parser = .{
            .src = pattern,
            .re = &self,
        };
        const root = try parser.parseAlternation();
        if (parser.pos != pattern.len) return error.UnbalancedParen;
        const match_pc = try self.emit(.{ .kind = .match });
        self.patchList(root.outs[0..root.out_len], match_pc);
        self.root_start = root.start;
        self.anchored_start = (self.root_start < self.inst_len and self.insts[self.root_start].kind == .anchor_start);
        return self;
    }

    fn emit(self: *CompiledRegex, inst: Inst) CompileError!u16 {
        if (self.inst_len >= MAX_OPS) return error.PatternTooComplex;
        const idx: u16 = @intCast(self.inst_len);
        self.insts[self.inst_len] = inst;
        self.inst_len += 1;
        return idx;
    }

    fn addClass(self: *CompiledRegex, cls: CharClass) CompileError!u16 {
        if (self.class_len >= self.classes.len) return error.PatternTooComplex;
        const idx: u16 = @intCast(self.class_len);
        self.classes[self.class_len] = cls;
        self.class_len += 1;
        return idx;
    }

    const PatchSlot = struct {
        pc: u16,
        second: bool,
    };

    const Frag = struct {
        start: u16,
        outs: [64]PatchSlot = undefined,
        out_len: usize = 0,

        fn addOut(self: *Frag, slot: PatchSlot) CompileError!void {
            if (self.out_len >= self.outs.len) return error.PatternTooComplex;
            self.outs[self.out_len] = slot;
            self.out_len += 1;
        }

        fn appendOuts(self: *Frag, other: []const PatchSlot) CompileError!void {
            for (other) |s| try self.addOut(s);
        }
    };

    fn patchList(self: *CompiledRegex, slots: []const PatchSlot, target: u16) void {
        for (slots) |s| {
            if (s.second) {
                self.insts[s.pc].out1 = target;
            } else {
                self.insts[s.pc].out = target;
            }
        }
    }

    fn patchFrag(self: *CompiledRegex, frag: *const Frag, target: u16) void {
        self.patchList(frag.outs[0..frag.out_len], target);
    }

    const Parser = struct {
        src: []const u8,
        pos: usize = 0,
        re: *CompiledRegex,
        depth: usize = 0,

        fn peek(self: *const Parser) ?u8 {
            return if (self.pos < self.src.len) self.src[self.pos] else null;
        }

        fn nextCp(self: *Parser) CompileError!?u21 {
            if (self.pos >= self.src.len) return null;
            const n = std.unicode.utf8ByteSequenceLength(self.src[self.pos]) catch 1;
            if (self.pos + n > self.src.len) {
                const b = self.src[self.pos];
                self.pos += 1;
                return b;
            }
            const cp = std.unicode.utf8Decode(self.src[self.pos .. self.pos + n]) catch blk: {
                self.pos += 1;
                break :blk @as(u21, self.src[self.pos - 1]);
            };
            self.pos += n;
            return cp;
        }

        fn parseAlternation(self: *Parser) CompileError!Frag {
            var acc = try self.parseConcat();
            while (self.peek() == '|') {
                self.pos += 1;
                const right = try self.parseConcat();
                const sp = try self.re.emit(.{ .kind = .split, .out = acc.start, .out1 = right.start });
                var combined: Frag = .{ .start = sp };
                try combined.appendOuts(acc.outs[0..acc.out_len]);
                try combined.appendOuts(right.outs[0..right.out_len]);
                acc = combined;
            }
            return acc;
        }

        fn cloneAtomSlice(self: *Parser, start_pos: usize, end_pos: usize) CompileError!Frag {
            var sub: Parser = .{
                .src = self.src[start_pos..end_pos],
                .pos = 0,
                .re = self.re,
                .depth = self.depth,
            };
            return try sub.parseSingleAtom();
        }

        fn parseConcat(self: *Parser) CompileError!Frag {
            var head: ?Frag = null;
            while (self.peek()) |ch| {
                if (ch == '|' or ch == ')') break;
                const atom_start = self.pos;
                var atom = try self.parseSingleAtom();
                const atom_end = self.pos;

                while (self.peek()) |q| {
                    if (q == '*') {
                        self.pos += 1;
                        const sp = try self.re.emit(.{ .kind = .split, .out = atom.start, .out1 = 0 });
                        self.re.patchFrag(&atom, sp);
                        var loop_f: Frag = .{ .start = sp };
                        try loop_f.addOut(.{ .pc = sp, .second = true });
                        atom = loop_f;
                    } else if (q == '+') {
                        self.pos += 1;
                        const sp = try self.re.emit(.{ .kind = .split, .out = atom.start, .out1 = 0 });
                        self.re.patchFrag(&atom, sp);
                        var plus_f: Frag = .{ .start = atom.start };
                        try plus_f.addOut(.{ .pc = sp, .second = true });
                        atom = plus_f;
                    } else if (q == '?') {
                        self.pos += 1;
                        const sp = try self.re.emit(.{ .kind = .split, .out = atom.start, .out1 = 0 });
                        var opt_f: Frag = .{ .start = sp };
                        try opt_f.appendOuts(atom.outs[0..atom.out_len]);
                        try opt_f.addOut(.{ .pc = sp, .second = true });
                        atom = opt_f;
                    } else if (q == '{') {
                        const bounds = try self.parseRepeatBounds();
                        if (bounds.min == 0 and bounds.max == 0) {
                            // Zero-length match epsilon via dummy split not needed; skip atom via noop split
                            const jmp_pc = try self.re.emit(.{ .kind = .jmp, .out = 0 });
                            var zf: Frag = .{ .start = jmp_pc };
                            try zf.addOut(.{ .pc = jmp_pc, .second = false });
                            atom = zf;
                        } else {
                            // Expand {min, max} deterministically within MAX_REPEAT
                            var rep_frag: ?Frag = null;
                            var k: u16 = 0;
                            while (k < bounds.min) : (k += 1) {
                                const inst_f = if (k == 0) atom else try self.cloneAtomSlice(atom_start, atom_end);
                                if (rep_frag) |*rf| {
                                    self.re.patchFrag(rf, inst_f.start);
                                    rf.out_len = 0;
                                    try rf.appendOuts(inst_f.outs[0..inst_f.out_len]);
                                } else {
                                    rep_frag = inst_f;
                                }
                            }
                            if (bounds.unbounded) {
                                const tail = if (bounds.min == 0) atom else try self.cloneAtomSlice(atom_start, atom_end);
                                const sp = try self.re.emit(.{ .kind = .split, .out = tail.start, .out1 = 0 });
                                self.re.patchFrag(&tail, sp);
                                var star_f: Frag = .{ .start = sp };
                                try star_f.addOut(.{ .pc = sp, .second = true });
                                if (rep_frag) |*rf| {
                                    self.re.patchFrag(rf, star_f.start);
                                    rf.out_len = 0;
                                    try rf.appendOuts(star_f.outs[0..star_f.out_len]);
                                } else {
                                    rep_frag = star_f;
                                }
                            } else {
                                const extra = bounds.max - bounds.min;
                                var j: u16 = 0;
                                while (j < extra) : (j += 1) {
                                    const opt_atom = if (bounds.min == 0 and j == 0) atom else try self.cloneAtomSlice(atom_start, atom_end);
                                    const sp = try self.re.emit(.{ .kind = .split, .out = opt_atom.start, .out1 = 0 });
                                    var opt_f: Frag = .{ .start = sp };
                                    try opt_f.appendOuts(opt_atom.outs[0..opt_atom.out_len]);
                                    try opt_f.addOut(.{ .pc = sp, .second = true });
                                    if (rep_frag) |*rf| {
                                        self.re.patchFrag(rf, opt_f.start);
                                        rf.out_len = 0;
                                        try rf.appendOuts(opt_f.outs[0..opt_f.out_len]);
                                    } else {
                                        rep_frag = opt_f;
                                    }
                                }
                            }
                            atom = rep_frag.?;
                        }
                    } else break;

                    // Reject chained postfix quantifiers like a** without explicit group
                    if (self.peek()) |nxt| {
                        if (nxt == '*' or nxt == '+' or nxt == '?' or nxt == '{') {
                            return error.DanglingQuantifier;
                        }
                    }
                    break;
                }

                if (head) |*hf| {
                    self.re.patchFrag(hf, atom.start);
                    hf.out_len = 0;
                    try hf.appendOuts(atom.outs[0..atom.out_len]);
                } else {
                    head = atom;
                }
            }
            if (head) |hf| return hf;
            const eps = try self.re.emit(.{ .kind = .jmp, .out = 0 });
            var empty_f: Frag = .{ .start = eps };
            try empty_f.addOut(.{ .pc = eps, .second = false });
            return empty_f;
        }

        fn parseRepeatBounds(self: *Parser) CompileError!struct { min: u16, max: u16, unbounded: bool } {
            self.pos += 1; // skip '{'
            const start1 = self.pos;
            while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) : (self.pos += 1) {}
            if (self.pos == start1) return error.InvalidRepeatRange;
            const min_v = std.fmt.parseInt(u16, self.src[start1..self.pos], 10) catch return error.InvalidRepeatRange;
            if (min_v > MAX_REPEAT) return error.PatternTooComplex;
            const ch = self.peek() orelse return error.InvalidRepeatRange;
            if (ch == '}') {
                self.pos += 1;
                return .{ .min = min_v, .max = min_v, .unbounded = false };
            }
            if (ch != ',') return error.InvalidRepeatRange;
            self.pos += 1;
            if (self.peek() == '}') {
                self.pos += 1;
                return .{ .min = min_v, .max = min_v, .unbounded = true };
            }
            const start2 = self.pos;
            while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) : (self.pos += 1) {}
            if (self.pos == start2 or self.peek() != '}') return error.InvalidRepeatRange;
            const max_v = std.fmt.parseInt(u16, self.src[start2..self.pos], 10) catch return error.InvalidRepeatRange;
            self.pos += 1;
            if (max_v < min_v) return error.InvalidRepeatRange;
            if (max_v > MAX_REPEAT) return error.PatternTooComplex;
            return .{ .min = min_v, .max = max_v, .unbounded = false };
        }

        fn parseSingleAtom(self: *Parser) CompileError!Frag {
            const ch = self.peek() orelse return error.DanglingQuantifier;
            if (ch == '*' or ch == '+' or ch == '?' or ch == '{') return error.DanglingQuantifier;
            if (ch == '(') {
                self.pos += 1;
                self.depth += 1;
                if (self.depth > MAX_GROUPS) return error.PatternTooComplex;
                if (self.pos + 1 < self.src.len and self.src[self.pos] == '?' and self.src[self.pos + 1] == ':') {
                    self.pos += 2;
                }
                const inner = try self.parseAlternation();
                if (self.peek() != ')') return error.UnbalancedParen;
                self.pos += 1;
                self.depth -= 1;
                return inner;
            }
            if (ch == '.') {
                self.pos += 1;
                const pc = try self.re.emit(.{ .kind = .any_non_nl });
                var f: Frag = .{ .start = pc };
                try f.addOut(.{ .pc = pc, .second = false });
                return f;
            }
            if (ch == '^') {
                self.pos += 1;
                const pc = try self.re.emit(.{ .kind = .anchor_start });
                var f: Frag = .{ .start = pc };
                try f.addOut(.{ .pc = pc, .second = false });
                return f;
            }
            if (ch == '$') {
                self.pos += 1;
                const pc = try self.re.emit(.{ .kind = .anchor_end });
                var f: Frag = .{ .start = pc };
                try f.addOut(.{ .pc = pc, .second = false });
                return f;
            }
            if (ch == '[') {
                return try self.parseCharClass();
            }
            if (ch == '\\') {
                return try self.parseEscape();
            }
            const cp = (try self.nextCp()) orelse return error.DanglingQuantifier;
            const pc = try self.re.emit(.{ .kind = .lit_cp, .cp = cp });
            var f: Frag = .{ .start = pc };
            try f.addOut(.{ .pc = pc, .second = false });
            return f;
        }

        fn addShorthandClass(cls: *CharClass, esc: u8) bool {
            return switch (esc) {
                'd' => cls.addRange('0', '9'),
                'w' => cls.addRange('0', '9') and cls.addRange('A', 'Z') and cls.addRange('_', '_') and cls.addRange('a', 'z'),
                's' => cls.addRange(' ', ' ') and cls.addRange('\t', '\r'),
                else => false,
            };
        }

        fn parseEscape(self: *Parser) CompileError!Frag {
            self.pos += 1; // skip '\'
            const ch = self.peek() orelse return error.InvalidEscape;
            if (ch == 'd' or ch == 'w' or ch == 's' or ch == 'D' or ch == 'W' or ch == 'S') {
                self.pos += 1;
                var cls: CharClass = .{ .negated = (ch == 'D' or ch == 'W' or ch == 'S') };
                if (!addShorthandClass(&cls, std.ascii.toLower(ch))) return error.PatternTooComplex;
                const ci = try self.re.addClass(cls);
                const pc = try self.re.emit(.{ .kind = .class, .class_idx = ci });
                var f: Frag = .{ .start = pc };
                try f.addOut(.{ .pc = pc, .second = false });
                return f;
            }
            const cp: u21 = switch (ch) {
                'n' => blk: {
                    self.pos += 1;
                    break :blk '\n';
                },
                'r' => blk: {
                    self.pos += 1;
                    break :blk '\r';
                },
                't' => blk: {
                    self.pos += 1;
                    break :blk '\t';
                },
                else => (try self.nextCp()) orelse return error.InvalidEscape,
            };
            const pc = try self.re.emit(.{ .kind = .lit_cp, .cp = cp });
            var f: Frag = .{ .start = pc };
            try f.addOut(.{ .pc = pc, .second = false });
            return f;
        }

        fn parseCharClass(self: *Parser) CompileError!Frag {
            self.pos += 1; // skip '['
            var cls: CharClass = .{};
            if (self.peek() == '^') {
                cls.negated = true;
                self.pos += 1;
            }
            var first = true;
            while (self.pos < self.src.len) {
                if (!first and self.src[self.pos] == ']') {
                    self.pos += 1;
                    const ci = try self.re.addClass(cls);
                    const pc = try self.re.emit(.{ .kind = .class, .class_idx = ci });
                    var f: Frag = .{ .start = pc };
                    try f.addOut(.{ .pc = pc, .second = false });
                    return f;
                }
                first = false;
                var cp_start: u21 = 0;
                if (self.src[self.pos] == '\\') {
                    self.pos += 1;
                    const esc = self.peek() orelse return error.UnterminatedClass;
                    if (esc == 'd' or esc == 'w' or esc == 's') {
                        self.pos += 1;
                        if (!addShorthandClass(&cls, esc)) return error.PatternTooComplex;
                        continue;
                    }
                    cp_start = (try self.nextCp()) orelse return error.UnterminatedClass;
                } else {
                    cp_start = (try self.nextCp()) orelse return error.UnterminatedClass;
                }
                if (self.pos + 1 < self.src.len and self.src[self.pos] == '-' and self.src[self.pos + 1] != ']') {
                    self.pos += 1;
                    const cp_end = (try self.nextCp()) orelse return error.UnterminatedClass;
                    if (cp_end < cp_start) return error.InvalidRepeatRange;
                    if (!cls.addRange(cp_start, cp_end)) return error.PatternTooComplex;
                } else {
                    if (!cls.addRange(cp_start, cp_start)) return error.PatternTooComplex;
                }
            }
            return error.UnterminatedClass;
        }
    };

    /// Thompson NFA left-most longest match from byte offset `start_byte` within single line `line`.
    fn matchAt(self: *const CompiledRegex, line: []const u8, start_byte: usize, budget: *WorkBudget) ?usize {
        if (!budget.consume(MAX_OPS + self.inst_len)) return null;
        var cur_states: [MAX_OPS]u16 = undefined;
        var next_states: [MAX_OPS]u16 = undefined;
        var cur_gen: [MAX_OPS]u32 = @splat(0);
        var next_gen: [MAX_OPS]u32 = @splat(0);
        var gen_id: u32 = 1;

        var cur_len: usize = 0;
        var stack_buf: [MAX_OPS]u16 = undefined;
        addEpsilon(self, self.root_start, start_byte == 0, start_byte == line.len, &cur_states, &cur_len, &cur_gen, gen_id, &stack_buf);

        var last_accept: ?usize = null;
        for (cur_states[0..cur_len]) |pc| {
            if (self.insts[pc].kind == .match) {
                last_accept = start_byte;
                break;
            }
        }

        var pos = start_byte;
        while (pos < line.len and cur_len > 0) {
            if (!budget.consume(self.inst_len)) return null;
            const seq_n = std.unicode.utf8ByteSequenceLength(line[pos]) catch 1;
            const step_n = @min(seq_n, line.len - pos);
            const cp: u21 = std.unicode.utf8Decode(line[pos .. pos + step_n]) catch @as(u21, line[pos]);
            const next_pos = pos + step_n;
            gen_id +%= 1;
            if (gen_id == 0) {
                @memset(&cur_gen, 0);
                @memset(&next_gen, 0);
                gen_id = 1;
            }
            var next_len: usize = 0;
            for (cur_states[0..cur_len]) |pc| {
                const inst = self.insts[pc];
                const ok = switch (inst.kind) {
                    .lit_cp => blk: {
                        if (self.case_sensitive) break :blk (cp == inst.cp);
                        if (cp < 128 and inst.cp < 128) break :blk (asciiLower(cp) == asciiLower(inst.cp));
                        break :blk (cp == inst.cp);
                    },
                    .any_non_nl => (cp != '\n' and cp != '\r'),
                    .class => self.classes[inst.class_idx].matches(cp, self.case_sensitive),
                    else => false,
                };
                if (ok) {
                    addEpsilon(self, inst.out, next_pos == 0, next_pos == line.len, &next_states, &next_len, &next_gen, gen_id, &stack_buf);
                }
            }

            if (next_len == 0) break;
            @memcpy(cur_states[0..next_len], next_states[0..next_len]);
            cur_len = next_len;
            pos = next_pos;

            for (cur_states[0..cur_len]) |pc| {
                if (self.insts[pc].kind == .match) {
                    last_accept = pos;
                    break;
                }
            }
        }
        return last_accept;
    }

    fn addEpsilon(
        self: *const CompiledRegex,
        start_pc: u16,
        at_start: bool,
        at_end: bool,
        out_list: *[MAX_OPS]u16,
        out_len: *usize,
        seen_gen: *[MAX_OPS]u32,
        gen_id: u32,
        stack: *[MAX_OPS]u16,
    ) void {
        var sp: usize = 1;
        stack[0] = start_pc;
        while (sp > 0) {
            sp -= 1;
            const pc = stack[sp];
            if (pc >= self.inst_len) continue;
            if (seen_gen[pc] == gen_id) continue;
            seen_gen[pc] = gen_id;
            const inst = self.insts[pc];
            switch (inst.kind) {
                .jmp => {
                    if (sp < stack.len) {
                        stack[sp] = inst.out;
                        sp += 1;
                    }
                },
                .split => {
                    if (sp + 1 < stack.len) {
                        stack[sp] = inst.out1;
                        stack[sp + 1] = inst.out;
                        sp += 2;
                    }
                },
                .anchor_start => {
                    if (at_start and sp < stack.len) {
                        stack[sp] = inst.out;
                        sp += 1;
                    }
                },
                .anchor_end => {
                    if (at_end and sp < stack.len) {
                        stack[sp] = inst.out;
                        sp += 1;
                    }
                },
                else => {
                    if (out_len.* < MAX_OPS) {
                        out_list[out_len.*] = pc;
                        out_len.* += 1;
                    }
                },
            }
        }
    }

    /// Find non-overlapping matches (advances by at least 1 codepoint on zero-width match) up to `out.len`.
    pub fn findAllLineMatches(self: *const CompiledRegex, line: []const u8, out: []MatchSpan) usize {
        var budget: WorkBudget = .{};
        return self.findAllLineMatchesBounded(line, out, &budget);
    }

    pub fn findAllLineMatchesBounded(self: *const CompiledRegex, line: []const u8, out: []MatchSpan, budget: *WorkBudget) usize {
        var count: usize = 0;
        var pos: usize = 0;
        const limit = if (self.anchored_start) 1 else line.len + 1;
        while (pos < limit and count < out.len) {
            const matched = self.matchAt(line, pos, budget);
            if (budget.exhausted) break;
            if (matched) |end_pos| {
                if (end_pos > pos) {
                    out[count] = .{ .start_byte = pos, .end_byte = end_pos };
                    count += 1;
                    pos = end_pos;
                    continue;
                }
                // Zero-width match (e.g. ^ or a*)
                out[count] = .{ .start_byte = pos, .end_byte = pos };
                count += 1;
            }
            if (pos >= line.len or self.anchored_start) break;
            const seq_n = std.unicode.utf8ByteSequenceLength(line[pos]) catch 1;
            pos += @min(seq_n, line.len - pos);
        }
        return count;
    }
};
