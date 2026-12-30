//! Reads the syntax tree that ast_export.py writes; docs/ast-format.md
//! describes the format. The input is not trusted: whatever it holds, the
//! result is a tree of valid nodes or an error, the memory is proportional to
//! the length of the input, and the depth is limited.

const std = @import("std");
const ast = @import("ast.zig");
const Allocator = std.mem.Allocator;

pub const magic = "ZPYAST\x01";

/// How deep nodes may nest. Every later pass recurses over the tree, so this
/// limit is what keeps them within the stack.
pub const max_depth = 1000;

pub const Error = error{ InvalidTree, OutOfMemory };
const ReadError = Error || error{TooDeep};

/// The result lives in `arena` and in `input`, which its strings point into.
pub fn read(arena: Allocator, input: []const u8) Error!ast.Result {
    if (!std.mem.startsWith(u8, input, magic)) return error.InvalidTree;
    var reader: Reader = .{
        .arena = arena,
        .input = input[magic.len..],
        .budget = input.len,
        .last = std.mem.zeroes(ast.Position),
    };
    const result: ast.Result = switch (try reader.byte()) {
        1 => .{ .module = reader.value(ast.Module) catch |err| switch (err) {
            error.TooDeep => return .{ .failure = .{
                .type = "zpython",
                .message = std.fmt.comptimePrint("the code nests more than {d} levels deep", .{max_depth}),
                .line = reader.last.lineno,
                .column = reader.last.col_offset +| 1,
            } },
            else => |e| return e,
        } },
        2 => .{ .failure = .{
            .type = try reader.text(try reader.uint()),
            .message = try reader.text(try reader.uint()),
            .line = try reader.uint(),
            .column = try reader.uint(),
        } },
        else => return error.InvalidTree,
    };
    if (reader.input.len != 0) return error.InvalidTree;
    return result;
}

const Reader = struct {
    arena: Allocator,
    /// What is left.
    input: []const u8,
    /// How many list elements the rest may still claim. Each takes at least a
    /// byte, so a tree with more than bytes is a lie, and so is its memory.
    budget: usize,
    depth: u32 = 0,
    /// The position of the node read last.
    last: ast.Position,

    fn take(self: *Reader, len: usize) Error![]const u8 {
        if (len > self.input.len) return error.InvalidTree;
        defer self.input = self.input[len..];
        return self.input[0..len];
    }

    fn byte(self: *Reader) Error!u8 {
        return (try self.take(1))[0];
    }

    fn uint(self: *Reader) Error!u32 {
        var result: u32 = 0;
        var shift: u6 = 0;
        while (true) : (shift += 7) {
            const next = try self.byte();
            const bits = @as(u64, next & 0x7F) << shift;
            result |= std.math.cast(u32, bits) orelse return error.InvalidTree;
            if (next < 0x80) return result;
            if (shift == 28) return error.InvalidTree;
        }
    }

    fn text(self: *Reader, len: usize) Error![]const u8 {
        const bytes = try self.take(len);
        return if (std.unicode.utf8ValidateSlice(bytes)) bytes else error.InvalidTree;
    }

    fn float(self: *Reader) Error!f64 {
        const bits = std.mem.readInt(u64, (try self.take(8))[0..8], .little);
        const result: f64 = @bitCast(bits);
        // No literal is negative or not a number.
        return if (std.math.isNan(result) or std.math.signbit(result)) error.InvalidTree else result;
    }

    fn literal(self: *Reader) Error!ast.Literal {
        switch (try self.byte()) {
            1 => return .None,
            2 => return .True,
            3 => return .False,
            4 => return .Ellipsis,
            5 => {
                const digits = try self.take(try self.uint());
                if (digits.len != 0 and digits[digits.len - 1] == 0) return error.InvalidTree;
                return .{ .int = digits };
            },
            6 => return .{ .float = try self.float() },
            7 => return .{ .complex = try self.float() },
            8 => {
                const bytes = try self.take(try self.uint());
                return if (validString(bytes)) .{ .str = bytes } else error.InvalidTree;
            },
            9 => return .{ .bytes = try self.take(try self.uint()) },
            else => return error.InvalidTree,
        }
    }

    /// Reads a field, or an element of a list, by its type.
    fn value(self: *Reader, comptime T: type) ReadError!T {
        switch (T) {
            bool => return switch (try self.byte()) {
                0 => false,
                1 => true,
                else => error.InvalidTree,
            },
            u32 => return self.uint(),
            []const u8 => return try self.value(?[]const u8) orelse error.InvalidTree,
            ?[]const u8 => {
                const len = try self.uint();
                return if (len == 0) null else try self.text(len - 1);
            },
            ast.Literal => return self.literal(),
            ast.Position => {
                self.last = .{
                    .lineno = try self.uint(),
                    .col_offset = try self.uint(),
                    .end_lineno = try self.uint(),
                    .end_col_offset = try self.uint(),
                };
                return self.last;
            },
            else => {},
        }
        switch (@typeInfo(T)) {
            .@"enum" => return std.enums.fromInt(T, try self.byte()) orelse error.InvalidTree,
            .optional => |optional| {
                if (self.input.len != 0 and self.input[0] == 0) {
                    self.input = self.input[1..];
                    return null;
                }
                return try self.value(optional.child);
            },
            .pointer => |pointer| switch (pointer.size) {
                .one => {
                    const result = try self.arena.create(pointer.child);
                    try self.node(pointer.child, result);
                    return result;
                },
                .slice => {
                    const len = try self.uint();
                    if (len > self.budget) return error.InvalidTree;
                    self.budget -= len;
                    const items = try self.arena.alloc(pointer.child, len);
                    for (items) |*item| {
                        if (@typeInfo(pointer.child) == .@"struct")
                            try self.node(pointer.child, item)
                        else
                            item.* = try self.value(pointer.child);
                    }
                    return items;
                },
                else => comptime unreachable,
            },
            .@"struct" => {
                var result: T = undefined;
                try self.node(T, &result);
                return result;
            },
            else => comptime unreachable,
        }
    }

    /// Reads a node in place: through a result, a level of nesting would need
    /// the size of a node on the stack once more for each function involved.
    fn node(self: *Reader, comptime T: type, result: *T) ReadError!void {
        if (self.depth == max_depth) return error.TooDeep;
        self.depth += 1;
        defer self.depth -= 1;

        const number = try self.byte();
        if (@hasField(T, "position")) result.position = try self.value(ast.Position);
        if (!@hasField(T, "kind")) {
            if (number != 1) return error.InvalidTree;
            return self.fields(T, result);
        }
        const info = @typeInfo(T.Kind).@"union";
        inline for (info.field_names, info.field_types, 1..) |name, Class, expected| {
            if (number == expected) {
                result.kind = @unionInit(T.Kind, name, undefined);
                return self.fields(Class, &@field(result.kind, name));
            }
        }
        return error.InvalidTree;
    }

    fn fields(self: *Reader, comptime T: type, result: *T) ReadError!void {
        const info = @typeInfo(T).@"struct";
        inline for (info.field_names, info.field_types) |name, Field| {
            if (Field != ast.Position) @field(result, name) = try self.value(Field);
        }
        if (@hasDecl(T, "valid") and !result.valid()) return error.InvalidTree;
    }
};

/// UTF-8 that may hold surrogates. std.unicode.wtf8ValidateSlice of Zig 0.17.1
/// also lets the overlong sequences from E0 80 80 to E0 9F BF pass.
fn validString(bytes: []const u8) bool {
    var rest = bytes;
    while (rest.len != 0) {
        const len = std.unicode.utf8ByteSequenceLength(rest[0]) catch return false;
        if (len > rest.len) return false;
        _ = std.unicode.wtf8Decode(rest[0..len]) catch return false;
        rest = rest[len..];
    }
    return true;
}

const testing = std.testing;

/// Reads `body` as what follows the magic.
fn expectInvalid(body: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const input = try std.mem.concat(arena.allocator(), u8, &.{ magic, body });
    try testing.expectError(error.InvalidTree, read(arena.allocator(), input));
}

fn readModule(arena: Allocator, body: []const u8) !ast.Module {
    const input = try std.mem.concat(arena, u8, &.{ magic, "\x01\x01", body });
    return (try read(arena, input)).module;
}

const position = "\x01\x00\x01\x05";
const pass = "\x1a" ++ position;
const expr_stmt = "\x19" ++ position;
const name_a = "\x1a" ++ position ++ "\x02a\x01";
const one = "\x16" ++ position ++ "\x05\x01\x01\x00";

test "a statement keeps its position" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const module = try readModule(arena.allocator(), "\x01\x1a\x07\x80\x01\x08\xff\xff\xff\xff\x0f");
    try testing.expectEqual(1, module.body.len);
    try testing.expectEqual(.Pass, std.meta.activeTag(module.body[0].kind));
    try testing.expectEqual(ast.Position{
        .lineno = 7,
        .col_offset = 128,
        .end_lineno = 8,
        .end_col_offset = std.math.maxInt(u32),
    }, module.body[0].position);
}

test "a syntax error keeps CPython's words" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const result = try read(arena.allocator(), magic ++ "\x02\x0bSyntaxError\x03bad\x02\x05");
    try testing.expectEqualStrings("SyntaxError", result.failure.type);
    try testing.expectEqualStrings("bad", result.failure.message);
    try testing.expectEqual(2, result.failure.line);
    try testing.expectEqual(5, result.failure.column);
}

test "a string holds characters and surrogates, nothing else" {
    try testing.expect(validString("a\u{e9}\u{800}\u{10ffff}\xed\xa0\x80\xed\xb0\x80"));
    for ([_][]const u8{ "\x80", "\xc3", "\xc1\x81", "\xe0\x80\x80", "\xe0\x9f\xbf", "\xe2\x82", "\xf4\x90\x80\x80", "\xff" }) |bytes| {
        try testing.expect(!validString(bytes));
    }
}

test "damaged input is an error" {
    try testing.expectError(error.InvalidTree, read(testing.failing_allocator, ""));
    try testing.expectError(error.InvalidTree, read(testing.failing_allocator, "ZPYAST\x02\x01\x01\x00"));
    try expectInvalid("");
    try expectInvalid("\x03"); // no such result
    try expectInvalid("\x01\x02\x00"); // no such module
    try expectInvalid("\x01\x01\x00\x00"); // more after the tree
    try expectInvalid("\x01\x01\x01\x1d" ++ position); // no such statement
    try expectInvalid("\x01\x01\x01" ++ expr_stmt ++ "\x00"); // None where a node must be
    try expectInvalid("\x01\x01\x01\x1a\x80\x80\x80\x80\x10\x00\x01\x05"); // a line over 32 bits
    try expectInvalid("\x01\x01\x01\x1a\x80\x80\x80\x80\x80\x00\x00\x01\x05"); // a number without an end
    try expectInvalid("\x01\x01\x01" ++ expr_stmt ++ "\x1a" ++ position ++ "\x02\xff\x01"); // a name that is not UTF-8
    try expectInvalid("\x01\x01\x01" ++ expr_stmt ++ "\x1a" ++ position ++ "\x02a\x04"); // no such context
    try expectInvalid("\x01\x01\x01" ++ expr_stmt ++ "\x16" ++ position ++ "\x05\x02\x01\x00\x00"); // a zero at the top
    try expectInvalid("\x01\x01\x01" ++ expr_stmt ++ "\x16" ++ position ++ "\x06\x00\x00\x00\x00\x00\x00\xf0\xbf\x00"); // -1.0
}

test "lists that belong together have the same length" {
    // a == a, without an operator, without an operand, and with neither.
    try expectInvalid("\x01\x01\x01" ++ expr_stmt ++ "\x10" ++ position ++ name_a ++ "\x00\x01" ++ name_a);
    try expectInvalid("\x01\x01\x01" ++ expr_stmt ++ "\x10" ++ position ++ name_a ++ "\x01\x01\x00");
    try expectInvalid("\x01\x01\x01" ++ expr_stmt ++ "\x10" ++ position ++ name_a ++ "\x00\x00");
    // {a: }
    try expectInvalid("\x01\x01\x01" ++ expr_stmt ++ "\x07" ++ position ++ "\x01" ++ name_a ++ "\x00");
}

test "every truncation of a tree is an error" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const tree = magic ++ "\x01\x01\x02" ++ pass ++ expr_stmt ++ one;
    _ = try read(arena.allocator(), tree);
    for (0..tree.len) |len| {
        try testing.expectError(error.InvalidTree, read(arena.allocator(), tree[0..len]));
    }
}

test "a list cannot claim more elements than there are bytes" {
    // Without the check this would ask for gigabytes.
    try testing.expectError(error.InvalidTree, read(testing.failing_allocator, magic ++ "\x01\x01\xff\xff\xff\xff\x0f"));
}

/// The module, a statement, and then `not not not ... a`.
fn nested(arena: Allocator, depth: usize) !ast.Result {
    var tree: std.ArrayList(u8) = .empty;
    try tree.appendSlice(arena, magic ++ "\x01\x01\x01" ++ expr_stmt);
    for (0..depth - 3) |_| try tree.appendSlice(arena, "\x04\x03\x04\x03\x06\x02");
    try tree.appendSlice(arena, name_a);
    return read(arena, tree.items);
}

test "a tree that is too deep names the place" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(1, (try nested(arena.allocator(), max_depth)).module.body.len);
    const failure = (try nested(arena.allocator(), max_depth + 1)).failure;
    try testing.expectEqualStrings("the code nests more than 1000 levels deep", failure.message);
    try testing.expectEqual(3, failure.line);
    try testing.expectEqual(5, failure.column);
}
