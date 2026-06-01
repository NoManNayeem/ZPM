//! PEP 508 environment markers.
//!
//! Grammar (simplified to what PyPI metadata uses):
//!   marker     := or_expr
//!   or_expr    := and_expr ('or' and_expr)*
//!   and_expr   := term ('and' term)*
//!   term       := '(' marker ')' | comparison
//!   comparison := operand OP operand
//!   operand    := MARKER_VAR | STRING
//!   OP         := '<' '<=' '!=' '==' '>=' '>' '~=' '===' 'in' 'not in'
//!
//! Evaluation is tri-state (`yes`/`no`/`unknown`). With a fully-populated
//! environment markers reduce to `yes`/`no`. With a PARTIAL environment (some
//! variables left null) any comparison touching an unbound variable yields
//! `unknown`, and `unknown` propagates through and/or with short-circuiting
//! (`no and X = no`, `yes or X = yes`). This is the basis the universal
//! resolver uses to decide where a dependency must FORK on a marker variable.
//!
//! Version-typed variables (python_version, python_full_version,
//! implementation_version) compare via PEP 440 semantics by reusing
//! `version_set`; all other variables compare as case-sensitive strings.
//!
//! ALLOCATION: the parser builds an AST in an arena (the resolution arena).
//! Nodes are never freed individually.

const std = @import("std");
const Allocator = std.mem.Allocator;
const version = @import("version.zig");
const vset = @import("version_set.zig");

pub const Var = enum {
    python_version,
    python_full_version,
    os_name,
    sys_platform,
    platform_machine,
    platform_python_implementation,
    platform_release,
    platform_system,
    platform_version,
    implementation_name,
    implementation_version,
    extra,

    pub fn fromString(s: []const u8) ?Var {
        const map = std.StaticStringMap(Var).initComptime(.{
            .{ "python_version", .python_version },
            .{ "python_full_version", .python_full_version },
            .{ "os_name", .os_name },
            .{ "sys_platform", .sys_platform },
            .{ "platform_machine", .platform_machine },
            .{ "platform_python_implementation", .platform_python_implementation },
            // PEP 508 legacy alias:
            .{ "python_implementation", .platform_python_implementation },
            .{ "platform_release", .platform_release },
            .{ "platform_system", .platform_system },
            .{ "platform_version", .platform_version },
            .{ "implementation_name", .implementation_name },
            .{ "implementation_version", .implementation_version },
            .{ "extra", .extra },
        });
        return map.get(s);
    }

    fn isVersionTyped(self: Var) bool {
        return switch (self) {
            .python_version, .python_full_version, .implementation_version => true,
            else => false,
        };
    }
};

pub const Op = enum {
    lt,
    le,
    ne,
    eq,
    ge,
    gt,
    compatible, // ~=
    arbitrary_eq, // ===
    in,
    not_in,

    fn fromString(s: []const u8) ?Op {
        const map = std.StaticStringMap(Op).initComptime(.{
            .{ "<", .lt },     .{ "<=", .le },          .{ "!=", .ne },
            .{ "==", .eq },    .{ ">=", .ge },          .{ ">", .gt },
            .{ "~=", .compatible }, .{ "===", .arbitrary_eq },
            .{ "in", .in },    .{ "not in", .not_in },
        });
        return map.get(s);
    }

    /// The mirror operator, for normalizing `value OP var` to `var OP' value`.
    fn flip(self: Op) Op {
        return switch (self) {
            .lt => .gt,
            .le => .ge,
            .gt => .lt,
            .ge => .le,
            .eq, .ne, .compatible, .arbitrary_eq, .in, .not_in => self,
        };
    }

    /// As a PEP 440 specifier prefix (for version-typed comparisons).
    fn specPrefix(self: Op) ?[]const u8 {
        return switch (self) {
            .lt => "<",
            .le => "<=",
            .ne => "!=",
            .eq => "==",
            .ge => ">=",
            .gt => ">",
            .compatible => "~=",
            .arbitrary_eq => "===",
            .in, .not_in => null,
        };
    }
};

pub const Operand = union(enum) {
    variable: Var,
    literal: []const u8,
};

pub const Node = union(enum) {
    comparison: struct { left: Operand, op: Op, right: Operand },
    @"and": []const *Node,
    @"or": []const *Node,
};

pub const Tri = enum {
    yes,
    no,
    unknown,

    fn fromBool(b: bool) Tri {
        return if (b) .yes else .no;
    }
    fn not(self: Tri) Tri {
        return switch (self) {
            .yes => .no,
            .no => .yes,
            .unknown => .unknown,
        };
    }
};

/// Environment values. All optional so the same struct serves full evaluation
/// (every field set) and partial evaluation (unset = unknown). `extra` is the
/// extra currently being considered (null when not in an extra context).
pub const Env = struct {
    python_version: ?[]const u8 = null,
    python_full_version: ?[]const u8 = null,
    os_name: ?[]const u8 = null,
    sys_platform: ?[]const u8 = null,
    platform_machine: ?[]const u8 = null,
    platform_python_implementation: ?[]const u8 = null,
    platform_release: ?[]const u8 = null,
    platform_system: ?[]const u8 = null,
    platform_version: ?[]const u8 = null,
    implementation_name: ?[]const u8 = null,
    implementation_version: ?[]const u8 = null,
    extra: ?[]const u8 = null,

    fn get(self: Env, v: Var) ?[]const u8 {
        return switch (v) {
            .python_version => self.python_version,
            .python_full_version => self.python_full_version,
            .os_name => self.os_name,
            .sys_platform => self.sys_platform,
            .platform_machine => self.platform_machine,
            .platform_python_implementation => self.platform_python_implementation,
            .platform_release => self.platform_release,
            .platform_system => self.platform_system,
            .platform_version => self.platform_version,
            .implementation_name => self.implementation_name,
            .implementation_version => self.implementation_version,
            .extra => self.extra,
        };
    }
};

//============================ evaluation ============================

/// Evaluate a marker tree to a tri-state under `env`. `arena` is used for the
/// transient version-set built during version-typed comparisons.
pub fn eval(arena: Allocator, node: *const Node, env: Env) Tri {
    switch (node.*) {
        .@"and" => |kids| {
            var result: Tri = .yes;
            for (kids) |k| {
                const t = eval(arena, k, env);
                if (t == .no) return .no; // short-circuit
                if (t == .unknown) result = .unknown;
            }
            return result;
        },
        .@"or" => |kids| {
            var result: Tri = .no;
            for (kids) |k| {
                const t = eval(arena, k, env);
                if (t == .yes) return .yes; // short-circuit
                if (t == .unknown) result = .unknown;
            }
            return result;
        },
        .comparison => |c| return evalComparison(arena, c.left, c.op, c.right, env),
    }
}

fn evalComparison(arena: Allocator, left: Operand, op: Op, right: Operand, env: Env) Tri {
    // `in` / `not in` are directional substring tests (`a in b` = a is a
    // substring of b), so operand order is significant — never swap them.
    // Resolve both operands to their string values in place.
    if (op == .in or op == .not_in) {
        const lv = resolveStr(left, env) orelse return .unknown;
        const rv = resolveStr(right, env) orelse return .unknown;
        return stringCompare(lv, op, rv);
    }

    // For ordered/equality operators, normalize so a variable (if any) sits on
    // the left and flip the operator accordingly.
    var l = left;
    var o = op;
    var r = right;
    if (l == .literal and r == .variable) {
        const tmp = l;
        l = r;
        r = tmp;
        o = o.flip();
    }

    if (l == .variable and r == .literal) {
        const var_val = env.get(l.variable) orelse return .unknown;
        return compareStrOrVersion(arena, l.variable, var_val, o, r.literal);
    }
    if (l == .literal and r == .literal) {
        return stringCompare(l.literal, o, r.literal);
    }
    const lv = env.get(l.variable) orelse return .unknown;
    const rv = env.get(r.variable) orelse return .unknown;
    return stringCompare(lv, o, rv);
}

fn resolveStr(operand: Operand, env: Env) ?[]const u8 {
    return switch (operand) {
        .literal => |s| s,
        .variable => |v| env.get(v),
    };
}

fn compareStrOrVersion(arena: Allocator, v: Var, var_val: []const u8, op: Op, literal: []const u8) Tri {
    // `in` / `not in` are always string membership, even for version vars.
    if (op == .in or op == .not_in) return stringCompare(var_val, op, literal);

    if (v.isVersionTyped()) {
        if (op.specPrefix()) |prefix| {
            // Build a specifier "<prefix><literal>" and test containment of the
            // environment's version. This reuses the audited PEP 440 set logic.
            var buf: [256]u8 = undefined;
            const spec = std.fmt.bufPrint(&buf, "{s}{s}", .{ prefix, literal }) catch
                return stringCompare(var_val, op, literal);
            var arb: ?vset.Arbitrary = null;
            const set = vset.parse(arena, spec, &arb) catch
                return stringCompare(var_val, op, literal);
            const env_ver = version.parse(arena, var_val) catch
                return stringCompare(var_val, op, literal);
            if (op == .arbitrary_eq) {
                return Tri.fromBool(std.mem.eql(u8, var_val, literal));
            }
            return Tri.fromBool(set.contains(env_ver));
        }
    }
    return stringCompare(var_val, op, literal);
}

fn stringCompare(a: []const u8, op: Op, b: []const u8) Tri {
    return switch (op) {
        .eq, .arbitrary_eq => Tri.fromBool(std.mem.eql(u8, a, b)),
        .ne => Tri.fromBool(!std.mem.eql(u8, a, b)),
        .lt => Tri.fromBool(std.mem.order(u8, a, b) == .lt),
        .le => Tri.fromBool(std.mem.order(u8, a, b) != .gt),
        .gt => Tri.fromBool(std.mem.order(u8, a, b) == .gt),
        .ge => Tri.fromBool(std.mem.order(u8, a, b) != .lt),
        .compatible => Tri.fromBool(std.mem.eql(u8, a, b)), // ~= on strings ~ eq
        .in => Tri.fromBool(std.mem.indexOf(u8, b, a) != null),
        .not_in => Tri.fromBool(std.mem.indexOf(u8, b, a) == null),
    };
}

//============================ parsing ============================

pub const ParseError = error{
    UnexpectedEnd,
    UnexpectedToken,
    UnterminatedString,
    ExpectedOperator,
    UnknownVariable,
    OutOfMemory,
};

const Tokenizer = struct {
    s: []const u8,
    i: usize = 0,

    const Token = union(enum) {
        lparen,
        rparen,
        kw_and,
        kw_or,
        op: Op,
        string: []const u8,
        ident: []const u8,
        end,
    };

    fn skipWs(t: *Tokenizer) void {
        while (t.i < t.s.len and (t.s[t.i] == ' ' or t.s[t.i] == '\t')) t.i += 1;
    }

    fn next(t: *Tokenizer) ParseError!Token {
        t.skipWs();
        if (t.i >= t.s.len) return .end;
        const c = t.s[t.i];
        switch (c) {
            '(' => {
                t.i += 1;
                return .lparen;
            },
            ')' => {
                t.i += 1;
                return .rparen;
            },
            '\'', '"' => return t.string(c),
            '<', '>', '=', '!', '~' => return t.operator(),
            else => {
                if (std.ascii.isAlphabetic(c) or c == '_') return t.identOrKeyword();
                return error.UnexpectedToken;
            },
        }
    }

    fn string(t: *Tokenizer, quote: u8) ParseError!Token {
        t.i += 1; // opening quote
        const start = t.i;
        while (t.i < t.s.len and t.s[t.i] != quote) t.i += 1;
        if (t.i >= t.s.len) return error.UnterminatedString;
        const out = t.s[start..t.i];
        t.i += 1; // closing quote
        return .{ .string = out };
    }

    fn operator(t: *Tokenizer) ParseError!Token {
        // Greedily match the longest operator.
        const three = if (t.i + 3 <= t.s.len) t.s[t.i .. t.i + 3] else "";
        const two = if (t.i + 2 <= t.s.len) t.s[t.i .. t.i + 2] else "";
        const one = t.s[t.i .. t.i + 1];
        if (three.len == 3 and Op.fromString(three) != null) {
            t.i += 3;
            return .{ .op = Op.fromString(three).? };
        }
        if (two.len == 2 and Op.fromString(two) != null) {
            t.i += 2;
            return .{ .op = Op.fromString(two).? };
        }
        if (Op.fromString(one)) |op| {
            t.i += 1;
            return .{ .op = op };
        }
        return error.ExpectedOperator;
    }

    fn identOrKeyword(t: *Tokenizer) ParseError!Token {
        const start = t.i;
        while (t.i < t.s.len and (std.ascii.isAlphanumeric(t.s[t.i]) or t.s[t.i] == '_')) t.i += 1;
        const word = t.s[start..t.i];
        if (std.mem.eql(u8, word, "and")) return .kw_and;
        if (std.mem.eql(u8, word, "or")) return .kw_or;
        if (std.mem.eql(u8, word, "in")) return .{ .op = .in };
        if (std.mem.eql(u8, word, "not")) {
            // "not in"
            t.skipWs();
            const s2 = t.i;
            while (t.i < t.s.len and std.ascii.isAlphabetic(t.s[t.i])) t.i += 1;
            if (std.mem.eql(u8, t.s[s2..t.i], "in")) return .{ .op = .not_in };
            return error.ExpectedOperator;
        }
        return .{ .ident = word };
    }
};

const Parser = struct {
    arena: Allocator,
    tz: Tokenizer,
    lookahead: Tokenizer.Token,

    fn init(arena: Allocator, s: []const u8) ParseError!Parser {
        var tz: Tokenizer = .{ .s = s };
        const first = try tz.next();
        return .{ .arena = arena, .tz = tz, .lookahead = first };
    }

    fn advance(p: *Parser) ParseError!Tokenizer.Token {
        const cur = p.lookahead;
        p.lookahead = try p.tz.next();
        return cur;
    }

    fn parseMarker(p: *Parser) ParseError!*Node {
        return p.parseOr();
    }

    fn parseOr(p: *Parser) ParseError!*Node {
        var kids: std.ArrayList(*Node) = .empty;
        try kids.append(p.arena, try p.parseAnd());
        while (p.lookahead == .kw_or) {
            _ = try p.advance();
            try kids.append(p.arena, try p.parseAnd());
        }
        if (kids.items.len == 1) return kids.items[0];
        const node = try p.arena.create(Node);
        node.* = .{ .@"or" = try kids.toOwnedSlice(p.arena) };
        return node;
    }

    fn parseAnd(p: *Parser) ParseError!*Node {
        var kids: std.ArrayList(*Node) = .empty;
        try kids.append(p.arena, try p.parseTerm());
        while (p.lookahead == .kw_and) {
            _ = try p.advance();
            try kids.append(p.arena, try p.parseTerm());
        }
        if (kids.items.len == 1) return kids.items[0];
        const node = try p.arena.create(Node);
        node.* = .{ .@"and" = try kids.toOwnedSlice(p.arena) };
        return node;
    }

    fn parseTerm(p: *Parser) ParseError!*Node {
        if (p.lookahead == .lparen) {
            _ = try p.advance();
            const inner = try p.parseMarker();
            if (p.lookahead != .rparen) return error.UnexpectedToken;
            _ = try p.advance();
            return inner;
        }
        return p.parseComparison();
    }

    fn parseOperand(p: *Parser) ParseError!Operand {
        const tok = try p.advance();
        switch (tok) {
            .string => |s| return .{ .literal = s },
            .ident => |id| {
                const v = Var.fromString(id) orelse return error.UnknownVariable;
                return .{ .variable = v };
            },
            else => return error.UnexpectedToken,
        }
    }

    fn parseComparison(p: *Parser) ParseError!*Node {
        const left = try p.parseOperand();
        const op_tok = try p.advance();
        if (op_tok != .op) return error.ExpectedOperator;
        const right = try p.parseOperand();
        const node = try p.arena.create(Node);
        node.* = .{ .comparison = .{ .left = left, .op = op_tok.op, .right = right } };
        return node;
    }
};

/// Parse a marker string into an AST allocated in `arena`.
pub fn parse(arena: Allocator, s: []const u8) ParseError!*Node {
    var p = try Parser.init(arena, s);
    const node = try p.parseMarker();
    if (p.lookahead != .end) return error.UnexpectedToken;
    return node;
}

//============================ tests ============================

const testing = std.testing;

const TArena = struct {
    a: std.heap.ArenaAllocator,
    fn init() TArena {
        return .{ .a = std.heap.ArenaAllocator.init(testing.allocator) };
    }
    fn deinit(self: *TArena) void {
        self.a.deinit();
    }
    fn alloc(self: *TArena) Allocator {
        return self.a.allocator();
    }
};

test "parse and eval simple version marker" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const m = try parse(arena, "python_version >= \"3.7\"");
    try testing.expectEqual(Tri.yes, eval(arena, m, .{ .python_version = "3.12" }));
    try testing.expectEqual(Tri.no, eval(arena, m, .{ .python_version = "3.6" }));
}

test "and / or precedence" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const m = try parse(arena, "sys_platform == \"linux\" and python_version < \"3.9\" or os_name == \"nt\"");
    // (linux and <3.9) or nt
    try testing.expectEqual(Tri.yes, eval(arena, m, .{ .sys_platform = "linux", .python_version = "3.8", .os_name = "posix" }));
    try testing.expectEqual(Tri.no, eval(arena, m, .{ .sys_platform = "linux", .python_version = "3.10", .os_name = "posix" }));
    try testing.expectEqual(Tri.yes, eval(arena, m, .{ .sys_platform = "darwin", .python_version = "3.10", .os_name = "nt" }));
}

test "parentheses override precedence" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const m = try parse(arena, "sys_platform == \"linux\" and (python_version < \"3.9\" or os_name == \"nt\")");
    try testing.expectEqual(Tri.no, eval(arena, m, .{ .sys_platform = "darwin", .python_version = "3.8", .os_name = "nt" }));
    try testing.expectEqual(Tri.yes, eval(arena, m, .{ .sys_platform = "linux", .python_version = "3.8", .os_name = "posix" }));
}

test "in / not in string membership" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const m = try parse(arena, "\"arm\" in platform_machine");
    try testing.expectEqual(Tri.yes, eval(arena, m, .{ .platform_machine = "armv7l" }));
    try testing.expectEqual(Tri.no, eval(arena, m, .{ .platform_machine = "x86_64" }));
}

test "extra marker" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const m = try parse(arena, "extra == \"test\"");
    try testing.expectEqual(Tri.yes, eval(arena, m, .{ .extra = "test" }));
    try testing.expectEqual(Tri.no, eval(arena, m, .{ .extra = "docs" }));
    // No extra in context => the variable is unbound => unknown.
    try testing.expectEqual(Tri.unknown, eval(arena, m, .{}));
}

test "partial eval yields unknown, with short-circuit" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    // python_version known false => whole 'and' is no, even though sys_platform unknown.
    const m = try parse(arena, "python_version < \"3.0\" and sys_platform == \"linux\"");
    try testing.expectEqual(Tri.no, eval(arena, m, .{ .python_version = "3.12" }));
    // python_version true, sys_platform unknown => unknown (must fork).
    const m2 = try parse(arena, "python_version >= \"3.0\" and sys_platform == \"linux\"");
    try testing.expectEqual(Tri.unknown, eval(arena, m2, .{ .python_version = "3.12" }));
}

test "flipped operand order" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const m = try parse(arena, "\"3.7\" <= python_version");
    try testing.expectEqual(Tri.yes, eval(arena, m, .{ .python_version = "3.12" }));
    try testing.expectEqual(Tri.no, eval(arena, m, .{ .python_version = "3.6" }));
}

test "unknown variable is a parse error" {
    var ta = TArena.init();
    defer ta.deinit();
    try testing.expectError(error.UnknownVariable, parse(ta.alloc(), "bogus_var == \"x\""));
}
