//! Minimal TOML parser + writer covering the subset ZPM needs for
//! pyproject.toml ([project] tables, string/array values) and zpm.lock
//! ([[package]] arrays-of-tables, inline tables, integers, strings, arrays).
//!
//! This is the plan's hand-written fallback for the absence of a 0.16-ready
//! TOML library. It is NOT a complete TOML 1.0 implementation — no dotted keys
//! beyond table headers, no multiline strings, no datetimes, no nested inline
//! arrays of tables. It deliberately covers what our two file formats use and
//! errors clearly on the rest.
//!
//! Values parse into a dynamic `Value` tree allocated in an arena.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Value = union(enum) {
    string: []const u8,
    integer: i64,
    boolean: bool,
    array: []const Value,
    table: *Table,
};

/// An ordered string->Value map (insertion order preserved for stable output).
pub const Table = struct {
    keys: std.ArrayList([]const u8) = .empty,
    values: std.ArrayList(Value) = .empty,

    pub fn get(self: *const Table, key: []const u8) ?Value {
        for (self.keys.items, self.values.items) |k, v| {
            if (std.mem.eql(u8, k, key)) return v;
        }
        return null;
    }

    pub fn getString(self: *const Table, key: []const u8) ?[]const u8 {
        const v = self.get(key) orelse return null;
        return if (v == .string) v.string else null;
    }

    pub fn put(self: *Table, arena: Allocator, key: []const u8, value: Value) !void {
        // Overwrite if present.
        for (self.keys.items, 0..) |k, i| {
            if (std.mem.eql(u8, k, key)) {
                self.values.items[i] = value;
                return;
            }
        }
        try self.keys.append(arena, key);
        try self.values.append(arena, value);
    }
};

pub const ParseError = error{
    UnexpectedChar,
    UnterminatedString,
    InvalidValue,
    InvalidTableHeader,
    InvalidKey,
    OutOfMemory,
};

//============================ parser ============================

const Parser = struct {
    arena: Allocator,
    s: []const u8,
    i: usize = 0,
    root: *Table,
    /// The table that bare key=value pairs currently target.
    current: *Table,

    fn newTable(arena: Allocator) !*Table {
        const t = try arena.create(Table);
        t.* = .{};
        return t;
    }

    fn peek(p: *Parser) ?u8 {
        return if (p.i < p.s.len) p.s[p.i] else null;
    }

    fn skipWsInline(p: *Parser) void {
        while (p.peek()) |c| {
            if (c == ' ' or c == '\t') p.i += 1 else break;
        }
    }

    /// Skip whitespace, newlines, and full-line comments between statements.
    fn skipBlank(p: *Parser) void {
        while (p.peek()) |c| {
            switch (c) {
                ' ', '\t', '\r', '\n' => p.i += 1,
                '#' => {
                    while (p.peek()) |cc| {
                        if (cc == '\n') break;
                        p.i += 1;
                    }
                },
                else => break,
            }
        }
    }

    fn restOfLineComment(p: *Parser) void {
        p.skipWsInline();
        if (p.peek() == '#') {
            while (p.peek()) |cc| {
                if (cc == '\n') break;
                p.i += 1;
            }
        }
    }

    fn parse(p: *Parser) ParseError!void {
        while (true) {
            p.skipBlank();
            const c = p.peek() orelse break;
            if (c == '[') {
                try p.parseTableHeader();
            } else {
                try p.parseKeyValue();
            }
        }
    }

    fn parseTableHeader(p: *Parser) ParseError!void {
        p.i += 1; // '['
        const is_array = p.peek() == '[';
        if (is_array) p.i += 1;

        const start = p.i;
        while (p.peek()) |c| {
            if (c == ']') break;
            p.i += 1;
        }
        if (p.peek() != ']') return error.InvalidTableHeader;
        const header = std.mem.trim(u8, p.s[start..p.i], " \t");
        p.i += 1; // ']'
        if (is_array) {
            if (p.peek() != ']') return error.InvalidTableHeader;
            p.i += 1;
        }
        p.restOfLineComment();

        if (is_array) {
            try p.enterArrayTable(header);
        } else {
            try p.enterTable(header);
        }
    }

    /// Navigate/create a dotted table path (e.g. "project.scripts"), set current.
    fn enterTable(p: *Parser, header: []const u8) ParseError!void {
        var tbl = p.root;
        var it = std.mem.splitScalar(u8, header, '.');
        while (it.next()) |raw| {
            const key = std.mem.trim(u8, raw, " \t\"");
            if (key.len == 0) return error.InvalidTableHeader;
            tbl = try p.childTable(tbl, key);
        }
        p.current = tbl;
    }

    /// Append a new table to the array-of-tables at `header`, set current to it.
    fn enterArrayTable(p: *Parser, header: []const u8) ParseError!void {
        // Resolve all but the last segment as nested tables.
        var tbl = p.root;
        var segs: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, header, '.');
        while (it.next()) |raw| {
            const key = std.mem.trim(u8, raw, " \t\"");
            if (key.len == 0) return error.InvalidTableHeader;
            try segs.append(p.arena, key);
        }
        for (segs.items[0 .. segs.items.len - 1]) |seg| {
            tbl = try p.childTable(tbl, seg);
        }
        const last = segs.items[segs.items.len - 1];

        const new_tbl = try newTable(p.arena);
        // Append to existing array, or create a new one-element array.
        if (tbl.get(last)) |existing| {
            if (existing != .array) return error.InvalidTableHeader;
            var arr: std.ArrayList(Value) = .empty;
            try arr.appendSlice(p.arena, existing.array);
            try arr.append(p.arena, .{ .table = new_tbl });
            try tbl.put(p.arena, last, .{ .array = try arr.toOwnedSlice(p.arena) });
        } else {
            const arr = try p.arena.alloc(Value, 1);
            arr[0] = .{ .table = new_tbl };
            try tbl.put(p.arena, last, .{ .array = arr });
        }
        p.current = new_tbl;
    }

    fn childTable(p: *Parser, parent: *Table, key: []const u8) ParseError!*Table {
        if (parent.get(key)) |v| {
            switch (v) {
                .table => |t| return t,
                // Descending a dotted header through an array-of-tables targets
                // that array's LAST element (TOML semantics).
                .array => |arr| {
                    if (arr.len == 0 or arr[arr.len - 1] != .table) return error.InvalidTableHeader;
                    return arr[arr.len - 1].table;
                },
                else => return error.InvalidTableHeader,
            }
        }
        const t = try newTable(p.arena);
        try parent.put(p.arena, key, .{ .table = t });
        return t;
    }

    fn parseKeyValue(p: *Parser) ParseError!void {
        const key = try p.parseKey();
        p.skipWsInline();
        if (p.peek() != '=') return error.InvalidKey;
        p.i += 1;
        p.skipWsInline();
        const value = try p.parseValue();
        try p.current.put(p.arena, key, value);
        p.restOfLineComment();
    }

    fn parseKey(p: *Parser) ParseError![]const u8 {
        p.skipWsInline();
        if (p.peek() == '"') return p.parseString();
        const start = p.i;
        while (p.peek()) |c| {
            if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.') p.i += 1 else break;
        }
        if (p.i == start) return error.InvalidKey;
        return p.s[start..p.i];
    }

    fn parseValue(p: *Parser) ParseError!Value {
        const c = p.peek() orelse return error.InvalidValue;
        switch (c) {
            '"' => return .{ .string = try p.parseString() },
            '[' => return p.parseArray(),
            '{' => return p.parseInlineTable(),
            't', 'f' => return p.parseBool(),
            else => {
                if (c == '-' or (c >= '0' and c <= '9')) return p.parseInteger();
                return error.InvalidValue;
            },
        }
    }

    fn parseString(p: *Parser) ParseError![]const u8 {
        p.i += 1; // opening quote
        var out: std.ArrayList(u8) = .empty;
        while (p.peek()) |c| {
            if (c == '"') {
                p.i += 1;
                return out.toOwnedSlice(p.arena);
            }
            if (c == '\\') {
                p.i += 1;
                const e = p.peek() orelse return error.UnterminatedString;
                const decoded: u8 = switch (e) {
                    'n' => '\n',
                    't' => '\t',
                    'r' => '\r',
                    '\\' => '\\',
                    '"' => '"',
                    else => e,
                };
                try out.append(p.arena, decoded);
                p.i += 1;
            } else {
                try out.append(p.arena, c);
                p.i += 1;
            }
        }
        return error.UnterminatedString;
    }

    fn parseArray(p: *Parser) ParseError!Value {
        p.i += 1; // '['
        var items: std.ArrayList(Value) = .empty;
        while (true) {
            p.skipBlank();
            if (p.peek() == ']') {
                p.i += 1;
                break;
            }
            const v = try p.parseValue();
            try items.append(p.arena, v);
            p.skipBlank();
            if (p.peek() == ',') {
                p.i += 1;
                continue;
            }
            if (p.peek() == ']') {
                p.i += 1;
                break;
            }
            return error.InvalidValue;
        }
        return .{ .array = try items.toOwnedSlice(p.arena) };
    }

    fn parseInlineTable(p: *Parser) ParseError!Value {
        p.i += 1; // '{'
        const tbl = try newTable(p.arena);
        while (true) {
            p.skipWsInline();
            if (p.peek() == '}') {
                p.i += 1;
                break;
            }
            const key = try p.parseKey();
            p.skipWsInline();
            if (p.peek() != '=') return error.InvalidKey;
            p.i += 1;
            p.skipWsInline();
            const v = try p.parseValue();
            try tbl.put(p.arena, key, v);
            p.skipWsInline();
            if (p.peek() == ',') {
                p.i += 1;
                continue;
            }
            if (p.peek() == '}') {
                p.i += 1;
                break;
            }
            return error.InvalidValue;
        }
        return .{ .table = tbl };
    }

    fn parseBool(p: *Parser) ParseError!Value {
        if (std.mem.startsWith(u8, p.s[p.i..], "true")) {
            p.i += 4;
            return .{ .boolean = true };
        }
        if (std.mem.startsWith(u8, p.s[p.i..], "false")) {
            p.i += 5;
            return .{ .boolean = false };
        }
        return error.InvalidValue;
    }

    fn parseInteger(p: *Parser) ParseError!Value {
        const start = p.i;
        if (p.peek() == '-') p.i += 1;
        while (p.peek()) |c| {
            if (c >= '0' and c <= '9') p.i += 1 else break;
        }
        const n = std.fmt.parseInt(i64, p.s[start..p.i], 10) catch return error.InvalidValue;
        return .{ .integer = n };
    }
};

/// Parse a TOML document into a root `Table` allocated in `arena`.
pub fn parse(arena: Allocator, source: []const u8) ParseError!*Table {
    const root = try Parser.newTable(arena);
    var p: Parser = .{ .arena = arena, .s = source, .root = root, .current = root };
    try p.parse();
    return root;
}

//============================ writer ============================

/// Escape a string for TOML basic-string output.
pub fn writeString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\t' => try w.writeAll("\\t"),
            '\r' => try w.writeAll("\\r"),
            else => try w.writeByte(c),
        }
    }
    try w.writeByte('"');
}

/// Write a Value inline (used for arrays, inline tables, scalars).
pub fn writeValue(w: *std.Io.Writer, v: Value) !void {
    switch (v) {
        .string => |s| try writeString(w, s),
        .integer => |n| try w.print("{d}", .{n}),
        .boolean => |b| try w.writeAll(if (b) "true" else "false"),
        .array => |arr| {
            try w.writeByte('[');
            for (arr, 0..) |item, i| {
                if (i != 0) try w.writeAll(", ");
                try writeValue(w, item);
            }
            try w.writeByte(']');
        },
        .table => |t| {
            // Inline table form.
            try w.writeAll("{ ");
            for (t.keys.items, t.values.items, 0..) |k, val, i| {
                if (i != 0) try w.writeAll(", ");
                try w.writeAll(k);
                try w.writeAll(" = ");
                try writeValue(w, val);
            }
            try w.writeAll(" }");
        },
    }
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

test "parse simple key-values and a table" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const src =
        \\name = "zpm"
        \\version = "0.1.0"
        \\
        \\[project]
        \\requires-python = ">=3.9"
        \\dependencies = ["requests", "flask >= 2.0"]
    ;
    const root = try parse(arena, src);
    try testing.expectEqualStrings("zpm", root.getString("name").?);
    const project = root.get("project").?.table;
    try testing.expectEqualStrings(">=3.9", project.getString("requires-python").?);
    const deps = project.get("dependencies").?.array;
    try testing.expectEqual(@as(usize, 2), deps.len);
    try testing.expectEqualStrings("requests", deps[0].string);
}

test "parse array of tables (packages)" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const src =
        \\version = 1
        \\
        \\[[package]]
        \\name = "requests"
        \\version = "2.32.3"
        \\
        \\[[package]]
        \\name = "urllib3"
        \\version = "2.2.0"
    ;
    const root = try parse(arena, src);
    try testing.expectEqual(@as(i64, 1), root.get("version").?.integer);
    const packages = root.get("package").?.array;
    try testing.expectEqual(@as(usize, 2), packages.len);
    try testing.expectEqualStrings("requests", packages[0].table.getString("name").?);
    try testing.expectEqualStrings("urllib3", packages[1].table.getString("name").?);
}

test "parse inline table and bool" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const src =
        \\enabled = true
        \\source = { registry = "https://pypi.org/simple", verified = false }
    ;
    const root = try parse(arena, src);
    try testing.expect(root.get("enabled").?.boolean);
    const source = root.get("source").?.table;
    try testing.expectEqualStrings("https://pypi.org/simple", source.getString("registry").?);
    try testing.expect(!source.get("verified").?.boolean);
}

test "round-trip value writing" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();

    var buf: std.ArrayList(u8) = .empty;
    var aw = std.Io.Writer.Allocating.fromArrayList(arena, &buf);
    const arr = try arena.alloc(Value, 2);
    arr[0] = .{ .string = "a\"b" };
    arr[1] = .{ .integer = 42 };
    try writeValue(&aw.writer, .{ .array = arr });
    try testing.expectEqualStrings("[\"a\\\"b\", 42]", aw.written());
}

test "comments are ignored" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const src =
        \\# a comment
        \\name = "x"  # trailing comment
        \\# another
        \\value = 7
    ;
    const root = try parse(arena, src);
    try testing.expectEqualStrings("x", root.getString("name").?);
    try testing.expectEqual(@as(i64, 7), root.get("value").?.integer);
}
