//! Parses Python 3.15 into the tree of ast.zig: the same nodes with the same
//! positions as CPython's parser.
//!
//! It is a recursive descent over the tokens. A syntax error stops the first
//! run without a message. A second run then looks for likely mistakes on the
//! way, as CPython does, and if it finds none, the error is "invalid syntax"
//! at the last token that the first run looked at. The names of the functions
//! follow the rules of CPython's grammar where they do the same.

const std = @import("std");
const ast = @import("ast.zig");
const ast_dump = @import("ast_dump.zig");
const literals = @import("literals.zig");
const source = @import("source.zig");
const tokenizer = @import("tokenizer.zig");
const unicode = @import("unicode.zig");
const Allocator = std.mem.Allocator;
const Expr = ast.Expr;
const Stmt = ast.Stmt;
const Pattern = ast.Pattern;
const Kind = tokenizer.Kind;
const Token = tokenizer.Token;

const max_depth = ast.max_depth;

/// Parses the bytes of a file. The result refers to memory of `arena`.
pub fn parse(arena: Allocator, file: []const u8) Allocator.Error!ast.Result {
    const decoded = switch (try source.decode(arena, file)) {
        .source => |decoded| decoded,
        .failure => |failure| return .{ .failure = failure },
    };
    const tokens = try tokenizer.tokenize(arena, decoded.text, decoded.invalid);
    var parser: Parser = .{ .arena = arena, .text = decoded.text, .tokens = tokens };
    return parser.run();
}

const Error = Allocator.Error || error{Syntax};

const Parser = struct {
    arena: Allocator,
    text: []const u8,
    tokens: tokenizer.Tokens,
    at: u32 = 0,
    /// The last token that anything looked at.
    furthest: u32 = 0,
    second: bool = false,
    /// Whether to look for mistakes. Only the second run does.
    diagnose: bool = false,
    /// Set as soon as the error is known. Nothing may try an alternative then.
    failure: ?ast.Failure = null,
    /// `from __future__ import barry_as_FLUFL`: `<>` instead of `!=`.
    barry: bool = false,
    /// What a run found at a token, so that nothing reads nested brackets twice
    /// at each level. As in CPython, a rule that did not match a token without
    /// a look for mistakes never looks for them there.
    memo: std.AutoHashMapUnmanaged(Memo, struct { result: ?*const Expr, end: u32 }) = .empty,
    /// For `\N{...}`.
    character_names: unicode.Names = .{},
    /// Nested constructs around the current place that the tokenizer does not limit.
    depth: u32 = 0,

    const Memo = struct { rule: enum { strings, primary, factor, inversion, conjunction, disjunction, expression, plain, star_expression, named_mistake }, at: u32 };

    /// `rule`, unless it already ran at this token.
    fn remember(self: *Parser, comptime rule: fn (*Parser) Error!*const Expr, name_: @FieldType(Memo, "rule")) Error!*const Expr {
        const key: Memo = .{ .rule = name_, .at = self.at };
        if (self.memo.get(key)) |known| {
            if (known.result != null) self.at = known.end;
            return known.result orelse error.Syntax;
        }
        const result = rule(self) catch |failure| {
            if (failure == error.Syntax and self.failure == null) try self.memo.put(self.arena, key, .{ .result = null, .end = 0 });
            return failure;
        };
        try self.memo.put(self.arena, key, .{ .result = result, .end = self.at });
        return result;
    }

    fn run(self: *Parser) Allocator.Error!ast.Result {
        if (self.module()) |module_| {
            if (tooDeep(module_)) |position| {
                return .{ .failure = tooDeepFailure(position.lineno, self.characters(position)) };
            }
            try self.checkFeatures(module_.body);
            return if (self.failure) |failure| .{ .failure = failure } else .{ .module = module_ };
        } else |failure| switch (failure) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Syntax => {},
        }
        const last = self.furthest;
        const first_failure = self.failure;
        self.at = 0;
        self.depth = 0;
        self.failure = null;
        self.memo.clearRetainingCapacity();
        self.second = true;
        self.diagnose = true;
        _ = self.module() catch |failure| switch (failure) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Syntax => {},
        };
        return .{ .failure = self.failure orelse first_failure orelse self.generic(last) };
    }

    /// Fails if an import from `__future__` in front of all other code has no
    /// feature of Python.
    fn checkFeatures(self: *Parser, body: []const Stmt) Allocator.Error!void {
        const features = [_][]const u8{
            "nested_scopes",    "generators",     "division",       "absolute_import", "with_statement", "print_function",
            "unicode_literals", "barry_as_FLUFL", "generator_stop", "annotations",
        };
        for (body, 0..) |stmt, i| switch (stmt.kind) {
            .Expr => |docstring| if (i != 0 or docstring.value.kind != .Constant or docstring.value.kind.Constant.value != .str) return,
            .ImportFrom => |import| {
                if (!import.isFuture()) return;
                for (import.names) |alias_| {
                    for (features) |feature| {
                        if (std.mem.eql(u8, alias_.name, feature)) break;
                    } else {
                        const message = if (std.mem.eql(u8, alias_.name, "braces"))
                            "not a chance"
                        else
                            try std.fmt.allocPrint(self.arena, "future feature {s} is not defined", .{alias_.name});
                        const position = alias_.position;
                        self.failure = .{ .type = "SyntaxError", .message = message, .line = position.lineno, .column = self.characters(position) };
                        return;
                    }
                }
            },
            else => return,
        };
    }

    /// The error if no check knows a better one.
    fn generic(self: *Parser, last: u32) ast.Failure {
        const place = self.placeOf(last);
        const message = switch (self.tokens.list[last].kind) {
            .indent => "unexpected indent",
            .dedent => "unexpected unindent",
            else => return self.early() orelse .{ .type = "SyntaxError", .message = "invalid syntax", .line = place.line, .column = place.column },
        };
        const seen = self.placeOf(self.furthest);
        return .{ .type = "IndentationError", .message = message, .line = seen.line, .column = seen.column };
    }

    /// What the tokenizer found behind the parser's error if that comes first.
    fn early(self: *Parser) ?ast.Failure {
        const stop = self.tokens.stop orelse return null;
        const error_ = stop.early orelse return null;
        return if (self.tokens.list[self.furthest].line > error_.line) error_.failure else null;
    }

    // The tokens.

    fn peek(self: *Parser, distance: u32) Kind {
        // Nothing takes an `end` or a `stop`, so only a look ahead goes behind it.
        const index = @min(self.at + distance, self.tokens.list.len - 1);
        self.furthest = @max(self.furthest, index);
        const kind = self.tokens.list[index].kind;
        if (kind == .stop and self.failure == null) self.failure = self.tokens.stop.?.failure;
        return kind;
    }

    fn is(self: *Parser, kind: Kind) bool {
        return self.peek(0) == kind;
    }

    fn token(self: *Parser) Token {
        return self.tokens.list[self.at];
    }

    fn previous(self: *Parser) Token {
        return self.tokens.list[self.at - 1];
    }

    fn textOf(self: *Parser, token_: Token) []const u8 {
        return self.text[token_.start..token_.end];
    }

    /// Whether the token at this distance is this word, which is a keyword
    /// only in some places.
    fn isWord(self: *Parser, distance: u32, word: []const u8) bool {
        return self.peek(distance) == .name and std.mem.eql(u8, self.textOf(self.tokens.list[self.at + distance]), word);
    }

    fn accept(self: *Parser, kind: Kind) bool {
        if (!self.is(kind)) return false;
        self.at += 1;
        return true;
    }

    fn expect(self: *Parser, kind: Kind) Error!void {
        if (!self.accept(kind)) return error.Syntax;
    }

    fn name(self: *Parser) Error![]const u8 {
        try self.expect(.name);
        const word = self.textOf(self.previous());
        for (word) |byte| {
            if (byte >= 0x80) return unicode.normalizeName(self.arena, word);
        }
        return word;
    }

    // Positions.

    fn from(self: *Parser, start: Token) ast.Position {
        const last = self.previous();
        return .{ .lineno = start.line, .col_offset = start.column, .end_lineno = last.end_line, .end_col_offset = last.end_column };
    }

    fn fromPosition(self: *Parser, start: ast.Position) ast.Position {
        const last = self.previous();
        return .{ .lineno = start.lineno, .col_offset = start.col_offset, .end_lineno = last.end_line, .end_col_offset = last.end_column };
    }

    fn between(start: ast.Position, end: ast.Position) ast.Position {
        return .{ .lineno = start.lineno, .col_offset = start.col_offset, .end_lineno = end.end_lineno, .end_col_offset = end.end_col_offset };
    }

    fn columnOf(self: *Parser, token_: Token) u32 {
        return tokenizer.countCharacters(self.text[token_.start - token_.column .. token_.start]) + 1;
    }

    /// The column of a position as an error has it.
    fn characters(self: *Parser, position: ast.Position) u32 {
        for (self.tokens.list) |token_| {
            if (token_.line == position.lineno) {
                const start = token_.start - token_.column;
                return tokenizer.countCharacters(self.text[start..][0..position.col_offset]) + 1;
            }
        }
        return position.col_offset + 1;
    }

    // Errors.

    fn raise(self: *Parser, class: []const u8, line: u32, column: u32, comptime message: []const u8, arguments: anytype) Error {
        if (self.failure == null) {
            self.failure = self.early() orelse .{ .type = class, .message = try std.fmt.allocPrint(self.arena, message, arguments), .line = line, .column = column };
        }
        return error.Syntax;
    }

    fn failAt(self: *Parser, place: Token, comptime message: []const u8, arguments: anytype) Error {
        return self.raise("SyntaxError", place.line, self.columnOf(place), message, arguments);
    }

    fn failOn(self: *Parser, item: Expr, comptime message: []const u8, arguments: anytype) Error {
        return self.raise("SyntaxError", item.position.lineno, self.characters(item.position), message, arguments);
    }

    /// An error whose place is the last token that anything looked at.
    fn failLast(self: *Parser, comptime message: []const u8, arguments: anytype) Error {
        const place = self.lastPlace();
        return self.raise("SyntaxError", place.line, place.column, message, arguments);
    }

    fn lastPlace(self: *Parser) Place {
        const last = self.tokens.list[self.furthest];
        return if (last.kind == .end) .{ .line = last.line, .column = self.columnOf(last) } else self.placeOf(self.furthest);
    }

    const Place = struct { line: u32, column: u32 };

    /// Where CPython sees a token, which is odd for those without text.
    fn placeOf(self: *Parser, index: u32) Place {
        const list = self.tokens.list;
        const token_ = list[index];
        switch (token_.kind) {
            .end => return .{ .line = token_.line, .column = 0 },
            .indent, .dedent => {
                var next = index + 1;
                while (list[next].kind == .dedent) next += 1;
                const column = self.columnOf(list[next]);
                return .{ .line = list[next].line, .column = if (list[next].kind == .end) column else column - 1 };
            },
            else => return .{ .line = token_.line, .column = self.columnOf(token_) },
        }
    }

    /// Runs `rule` in the second run to see whether it matches.
    fn matches(self: *Parser, comptime rule: anytype) Error!?@typeInfo(@TypeOf(rule(self))).error_union.payload {
        const start = self.at;
        const result = rule(self) catch |failure| {
            if (failure != error.Syntax or self.failure != null) return failure;
            self.at = start;
            return null;
        };
        return if (self.failure == null) result else error.Syntax;
    }

    /// The operand that `rule` finds behind an operator. The second run goes on
    /// in front of the operator if there is none, as CPython does.
    fn following(self: *Parser, comptime rule: fn (*Parser) Error!*const Expr) Error!?*const Expr {
        if (!self.second) return try rule(self);
        const start = self.at;
        const result = try self.matches(rule);
        if (result == null) self.at = start - 1;
        return result;
    }

    /// `matches` without a look for mistakes in it.
    fn matchesPlain(self: *Parser, comptime rule: anytype) Error!?@typeInfo(@TypeOf(rule(self))).error_union.payload {
        const diagnose = self.diagnose;
        self.diagnose = false;
        defer self.diagnose = diagnose;
        return self.matches(rule);
    }

    // Nesting.

    fn enter(self: *Parser) Error!void {
        self.depth += 1;
        if (self.depth > max_depth) {
            const place = self.token();
            if (self.failure == null) self.failure = tooDeepFailure(place.line, self.columnOf(place));
            return error.Syntax;
        }
    }

    fn leave(self: *Parser) void {
        self.depth -= 1;
    }

    // Lists and nodes.

    fn create(self: *Parser, item: anytype) Allocator.Error!*const @TypeOf(item) {
        const result = try self.arena.create(@TypeOf(item));
        result.* = item;
        return result;
    }

    fn expr(self: *Parser, position: ast.Position, kind: Expr.Kind) Allocator.Error!*const Expr {
        return self.create(Expr{ .position = position, .kind = kind });
    }

    // Statements.

    fn module(self: *Parser) Error!ast.Module {
        var body: std.ArrayList(Stmt) = .empty;
        while (!self.is(.end)) try self.statement(&body);
        return .{ .body = body.items };
    }

    fn statement(self: *Parser, body: *std.ArrayList(Stmt)) Error!void {
        const start = self.token();
        const kind: Stmt.Kind = switch (self.peek(0)) {
            .@"if" => try self.ifStatement(),
            .def, .class, .@"@" => return body.append(self.arena, try self.definition()),
            .@"for" => .{ .For = try self.forStatement() },
            .@"while" => try self.whileStatement(),
            .with => .{ .With = try self.withStatement() },
            .@"try" => try self.tryStatement(),
            .async => switch (self.peek(1)) {
                .def => return body.append(self.arena, try self.definition()),
                .@"for" => async_: {
                    self.at += 1;
                    break :async_ .{ .AsyncFor = try self.forStatement() };
                },
                .with => async_: {
                    self.at += 1;
                    break :async_ .{ .AsyncWith = try self.withStatement() };
                },
                else => return error.Syntax,
            },
            else => {
                if (self.isWord(0, "match")) {
                    if (try self.matchStatement()) |match| return body.append(self.arena, .{ .position = self.blockPosition(start), .kind = .{ .Match = match } });
                }
                return self.simpleStatements(body);
            },
        };
        try body.append(self.arena, .{ .position = self.blockPosition(start), .kind = kind });
    }

    /// A compound statement ends with the last token that has text, which can
    /// be a semicolon.
    fn blockPosition(self: *Parser, start: Token) ast.Position {
        var last = self.at - 1;
        while (switch (self.tokens.list[last].kind) {
            .newline, .dedent => true,
            else => false,
        }) last -= 1;
        const end = self.tokens.list[last];
        return .{ .lineno = start.line, .col_offset = start.column, .end_lineno = end.end_line, .end_col_offset = end.end_column };
    }

    fn simpleStatements(self: *Parser, body: *std.ArrayList(Stmt)) Error!void {
        while (true) {
            const start = self.token();
            const kind = try self.simpleStatement();
            try body.append(self.arena, .{ .position = self.from(start), .kind = kind });
            if (self.accept(.@";")) {
                if (self.accept(.newline)) return;
                continue;
            }
            return self.expect(.newline);
        }
    }

    fn simpleStatement(self: *Parser) Error!Stmt.Kind {
        switch (self.peek(0)) {
            .pass, .@"break", .@"continue" => if (self.startsExpression()) try self.checkExpression(),
            else => {},
        }
        switch (self.peek(0)) {
            .@"return" => {
                self.at += 1;
                return .{ .Return = .{ .value = if (self.startsExpression()) try self.starExpressions() else null } };
            },
            .import, .from => return self.importStatement(false),
            .raise => {
                const start = self.token();
                self.at += 1;
                if (!self.startsExpression()) {
                    if (self.diagnose and self.is(.from)) return self.failAt(start, "did you forget an expression between 'raise' and 'from'?", .{});
                    return .{ .Raise = .{ .exc = null, .cause = null } };
                }
                const raised = try self.expression();
                if (!self.accept(.from)) return .{ .Raise = .{ .exc = raised, .cause = null } };
                const cause = try self.following(expression) orelse {
                    if (self.diagnose) return self.failAt(self.token(), "did you forget an expression after 'from'?", .{});
                    return error.Syntax;
                };
                return .{ .Raise = .{ .exc = raised, .cause = cause } };
            },
            .pass => {
                self.at += 1;
                return .{ .Pass = .{} };
            },
            .@"break" => {
                self.at += 1;
                return .{ .Break = .{} };
            },
            .@"continue" => {
                self.at += 1;
                return .{ .Continue = .{} };
            },
            .del => return self.deleteStatement(),
            .assert => {
                self.at += 1;
                const condition = try self.assertExpression();
                return .{ .Assert = .{ .@"test" = condition, .msg = if (self.accept(.@",")) try self.assertExpression() else null } };
            },
            .global => return .{ .Global = try self.names() },
            .nonlocal => return .{ .Nonlocal = try self.names() },
            .name => {
                if (self.isWord(0, "type") and self.peek(1) == .name) return self.typeAlias();
                if (self.isWord(0, "lazy") and (self.peek(1) == .import or self.peek(1) == .from)) {
                    self.at += 1;
                    return self.importStatement(true);
                }
            },
            else => {},
        }
        return self.expressionStatement();
    }

    fn assertExpression(self: *Parser) Error!*const Expr {
        const result = try self.expression();
        if (!self.diagnose or !self.is(.@"=") and !self.is(.@":=")) return result;
        const operator = self.token();
        self.at += 1;
        if (try self.matches(expression) == null) return error.Syntax;
        if (operator.kind == .@":=") return self.failOn(result.*, "cannot use named expression without parentheses here", .{});
        return self.failOn(result.*, "cannot assign to {s} here. Maybe you meant '==' instead of '='?", .{describe(result.*)});
    }

    fn names(self: *Parser) Error!Stmt.Names {
        self.at += 1;
        var list: std.ArrayList([]const u8) = .empty;
        try list.append(self.arena, try self.name());
        while (self.accept(.@",")) try list.append(self.arena, try self.name());
        return .{ .names = list.items };
    }

    fn typeAlias(self: *Parser) Error!Stmt.Kind {
        self.at += 1;
        const start = self.token();
        const id = try self.name();
        const target = try self.expr(self.from(start), .{ .Name = .{ .id = id, .ctx = .Store } });
        const parameters = try self.typeParameters();
        try self.expect(.@"=");
        return .{ .TypeAlias = .{ .name = target, .type_params = parameters, .value = try self.expression() } };
    }

    fn deleteStatement(self: *Parser) Error!Stmt.Kind {
        self.at += 1;
        const start = self.at;
        if (self.deleteTargets()) |targets| {
            if (self.is(.@";") or self.is(.newline)) return .{ .Delete = .{ .targets = targets } };
        } else |failure| if (failure != error.Syntax or self.failure != null) return failure;
        self.at = start;
        if (self.diagnose) try self.checkTarget((try self.starExpressions()).*, .delete);
        return error.Syntax;
    }

    fn deleteTargets(self: *Parser) Error![]const Expr {
        var targets: std.ArrayList(Expr) = .empty;
        while (true) {
            try targets.append(self.arena, try self.asTarget((try self.primary()).*, .Del));
            if (!self.accept(.@",") or !self.startsExpression()) return targets.items;
        }
    }

    fn samePlace(a: ast.Position, b: ast.Position) bool {
        return a.lineno == b.lineno and a.col_offset == b.col_offset and a.end_lineno == b.end_lineno and a.end_col_offset == b.end_col_offset;
    }

    fn importStatement(self: *Parser, lazy: bool) Error!Stmt.Kind {
        const first_token = if (lazy) self.previous() else self.token();
        if (self.accept(.import)) {
            if (self.diagnose and !lazy and self.is(.newline)) {
                return self.failAt(self.token(), "Expected one or more names after 'import'", .{});
            }
            var list: std.ArrayList(ast.Alias) = .empty;
            const import = self.previous();
            while (true) {
                const start = self.token();
                const path = try self.dottedName();
                const as = try self.alias(false);
                try list.append(self.arena, .{ .position = self.from(start), .name = path, .asname = as });
                if (!self.accept(.@",")) break;
            }
            if (self.diagnose and self.is(.from) and self.peek(1) == .name) {
                return self.failAt(import, "Did you mean to use 'from ... import ...' instead?", .{});
            }
            return .{ .Import = .{ .names = list.items, .is_lazy = lazy } };
        }
        try self.expect(.from);
        var level: u32 = 0;
        while (true) {
            if (self.accept(.@".")) level += 1 else if (self.accept(.@"...")) level += 3 else break;
        }
        const path = if (level == 0 or !self.is(.import)) try self.dottedName() else null;
        if (self.diagnose and self.isWord(0, "lazy") and self.peek(1) == .import) {
            return self.failAt(self.token(), "use 'lazy from ... ' instead of 'from ... lazy import'", .{});
        }
        const future = level == 0 and std.mem.eql(u8, path.?, "__future__");
        if (lazy and future) return self.raise("SyntaxError", first_token.line, self.columnOf(first_token), "lazy from __future__ import is not allowed", .{});
        try self.expect(.import);
        var list: std.ArrayList(ast.Alias) = .empty;
        const start = self.token();
        if (self.accept(.@"*")) {
            try list.append(self.arena, .{ .position = self.from(start), .name = "*", .asname = null });
        } else {
            if (self.diagnose and self.is(.newline)) {
                return self.failAt(start, "Expected one or more names after 'import'", .{});
            }
            const parenthesized = self.accept(.@"(");
            while (true) {
                const first = self.token();
                const imported = try self.name();
                const as = try self.alias(true);
                if (future and std.mem.eql(u8, imported, "barry_as_FLUFL")) self.barry = true;
                try list.append(self.arena, .{ .position = self.from(first), .name = imported, .asname = as });
                if (!self.accept(.@",")) break;
                if (parenthesized and self.is(.@")")) break;
                if (self.diagnose and !parenthesized and self.is(.newline)) {
                    return self.failLast("trailing comma not allowed without surrounding parentheses", .{});
                }
            }
            if (parenthesized) try self.expect(.@")");
        }
        return .{ .ImportFrom = .{ .module = path, .names = list.items, .level = level, .is_lazy = lazy } };
    }

    fn alias(self: *Parser, parenthesized: bool) Error!?[]const u8 {
        if (!self.accept(.as)) return null;
        if (self.diagnose) {
            const next = self.peek(1);
            const ends = next == .@"," or next == .@";" or next == .newline or parenthesized and next == .@")";
            if (!self.is(.name) or !ends) {
                if (try self.matches(expression)) |wrong| {
                    return self.failOn(wrong.*, "cannot use {s} as import target", .{describe(wrong.*)});
                }
            }
        }
        return try self.name();
    }

    fn dottedName(self: *Parser) Error![]const u8 {
        const first = try self.name();
        if (!self.is(.@".")) return first;
        var path: std.ArrayList(u8) = .empty;
        try path.appendSlice(self.arena, first);
        while (self.accept(.@".")) {
            try path.append(self.arena, '.');
            try path.appendSlice(self.arena, try self.name());
        }
        return path.items;
    }

    /// An assignment of some kind, or an expression.
    fn expressionStatement(self: *Parser) Error!Stmt.Kind {
        if (self.second) return self.checkedExpressionStatement();
        const start = self.token();
        const first = try self.annotatedValue();
        if (self.accept(.@":")) return self.annotatedAssignment(start, first.*);
        if (augmented(self.peek(0))) |operator| {
            self.at += 1;
            if (!isSingle(first.*)) return error.Syntax;
            return .{ .AugAssign = .{ .target = try self.create(try self.asTarget(first.*, .Store)), .op = operator, .value = try self.annotatedValue() } };
        }
        if (!self.is(.@"=")) return .{ .Expr = .{ .value = first } };
        var targets: std.ArrayList(Expr) = .empty;
        var value = first;
        while (self.accept(.@"=")) {
            try targets.append(self.arena, try self.asTarget(value.*, .Store));
            value = try self.annotatedValue();
        }
        return .{ .Assign = .{ .targets = targets.items, .value = value } };
    }

    fn isSingle(item: Expr) bool {
        return item.kind == .Name or item.kind == .Attribute or item.kind == .Subscript;
    }

    /// `(a).b` and `(a)[b]`: CPython takes `(a)` for the whole target of an
    /// annotation and refuses the rest, but not in `(a + b).c`.
    fn isBehindTarget(start: Token, target: Expr) bool {
        var item = target;
        while (item.position.lineno == start.line and item.position.col_offset == start.column) {
            item = switch (item.kind) {
                .Attribute => |value| value.value.*,
                .Subscript => |value| value.value.*,
                .Call => |value| value.func.*,
                else => return false,
            };
            if (item.position.lineno != start.line or item.position.col_offset != start.column) return isSingle(item);
        }
        return false;
    }

    /// `target: annotation`, from behind the colon.
    fn annotatedAssignment(self: *Parser, start: Token, target: Expr) Error!Stmt.Kind {
        if (!isSingle(target) or start.kind == .@"(" and isBehindTarget(start, target)) return error.Syntax;
        const annotation = try self.expression();
        return .{ .AnnAssign = .{
            .target = try self.create(try self.asTarget(target, .Store)),
            .annotation = annotation,
            .value = if (self.accept(.@"=")) try self.following(annotatedValue) else null,
            .simple = target.kind == .Name and start.kind != .@"(",
        } };
    }

    /// `expressionStatement` in the order in which CPython tries the kinds.
    fn checkedExpressionStatement(self: *Parser) Error!Stmt.Kind {
        const start = self.token();
        const first = self.at;
        if (try self.matches(targetList)) |target| {
            if (self.accept(.@":")) {
                if (self.annotatedAssignment(start, target.*)) |statement_| return statement_ else |failure| {
                    if (failure != error.Syntax or self.failure != null) return failure;
                }
            }
        }
        self.at = first;
        const targets = try self.equalTargets();
        if (targets.len != 0) {
            if (try self.matches(annotatedValue)) |value| {
                if (!self.is(.@"=")) return .{ .Assign = .{ .targets = targets, .value = value } };
            }
        }
        self.at = first;
        const target = try self.matches(targetList);
        const operator = if (target != null and isSingle(target.?.*)) augmented(self.peek(0)) else null;
        if (operator) |found| {
            self.at += 1;
            if (try self.matches(annotatedValue)) |value| return .{ .AugAssign = .{ .target = target.?, .op = found, .value = value } };
        } else if (self.diagnose) {
            self.at = first;
            try self.checkAssignment();
        }
        self.at = first;
        return .{ .Expr = .{ .value = try self.annotatedValue() } };
    }

    /// Each `target =` at this place.
    fn equalTargets(self: *Parser) Error![]const Expr {
        var targets: std.ArrayList(Expr) = .empty;
        while (true) {
            const before = self.at;
            if (try self.matches(targetList)) |target| {
                if (self.accept(.@"=")) {
                    try targets.append(self.arena, target.*);
                    continue;
                }
            }
            self.at = before;
            return targets.items;
        }
    }

    /// One target or a few with commas.
    fn targetList(self: *Parser) Error!*const Expr {
        const start = self.token();
        const items = try self.gather(Expr, starTarget);
        if (items.len == 0) return error.Syntax;
        if (!self.accept(.@",") and items.len == 1) return &items[0];
        return self.expr(self.from(start), .{ .Tuple = .{ .elts = items, .ctx = .Store } });
    }

    fn starTarget(self: *Parser) Error!*const Expr {
        const item = if (self.is(.@"*") and self.peek(1) != .@"*") try self.starred(starTarget) orelse unreachable else try self.primary();
        const diagnose = self.diagnose;
        self.diagnose = false;
        defer self.diagnose = diagnose;
        return self.create(try self.asTarget(item.*, .Store));
    }

    /// Mistakes in a statement that is no assignment.
    fn checkAssignment(self: *Parser) Error!void {
        const start = self.at;
        const only_single = "only single target (not {s}) can be annotated";
        if (self.is(.@"(") or self.is(.@"[")) {
            if (try self.matches(atom)) |item| if (item.kind == .List or item.kind == .Tuple) {
                if (self.accept(.@":") and try self.matches(expression) != null) return self.failOn(item.*, only_single, .{describe(item.*)});
            };
        }
        self.at = start;
        if (try self.matches(starNamedExpression)) |item| if (self.accept(.@",")) {
            while ((try self.gather(Expr, starNamedExpression)).len != 0) _ = self.accept(.@",");
            if (self.accept(.@":") and try self.matches(expression) != null) return self.failOn(item.*, only_single, .{"tuple"});
        };
        self.at = start;
        if (try self.matches(expression)) |item| {
            if (self.accept(.@":") and try self.matches(expression) != null) return self.failOn(item.*, "illegal target for annotation", .{});
        }
        self.at = start;
        _ = try self.equalTargets();
        const value_start = self.at;
        if (try self.matches(starExpressions)) |value| if (self.is(.@"=")) try self.checkTarget(value.*, .assign);
        self.at = value_start;
        if (self.is(.yield)) if (try self.matches(yieldExpression)) |value| if (self.is(.@"=")) {
            return self.failOn(value.*, "assignment to yield expression not possible", .{});
        };
        self.at = start;
        if (try self.matches(starExpressions)) |value| if (augmented(self.peek(0)) != null) {
            self.at += 1;
            if (try self.matches(annotatedValue) != null) return self.failOn(value.*, "'{s}' is an illegal expression for augmented assignment", .{describe(value.*)});
        };
    }

    /// Fails if a part of `item` can be no target.
    fn checkTarget(self: *Parser, item: Expr, use: enum { assign, loop, delete }) Error!void {
        switch (item.kind) {
            .Name, .Attribute, .Subscript => return,
            .List, .Tuple => |list| {
                for (list.elts) |part| try self.checkTarget(part, use);
                return;
            },
            .Starred => |starred_| if (use != .delete) return self.checkTarget(starred_.value.*, use),
            // `for a in b` can be read as a comparison.
            .Compare => |compare| if (use == .loop) return if (compare.ops[0] == .In) self.checkTarget(compare.left.*, use),
            else => {},
        }
        return self.failOn(item, "cannot {s} {s}", .{ if (use == .delete) "delete" else "assign to", describe(item) });
    }

    fn annotatedValue(self: *Parser) Error!*const Expr {
        return if (self.is(.yield)) self.yieldExpression() else self.starExpressions();
    }

    fn augmented(kind: Kind) ?ast.Operator {
        return switch (kind) {
            .@"+=" => .Add,
            .@"-=" => .Sub,
            .@"*=" => .Mult,
            .@"@=" => .MatMult,
            .@"/=" => .Div,
            .@"%=" => .Mod,
            .@"**=" => .Pow,
            .@"<<=" => .LShift,
            .@">>=" => .RShift,
            .@"|=" => .BitOr,
            .@"^=" => .BitXor,
            .@"&=" => .BitAnd,
            .@"//=" => .FloorDiv,
            else => null,
        };
    }

    // Targets. The parser reads them as expressions and changes these.

    /// The expression as the target of an assignment or a deletion.
    fn asTarget(self: *Parser, item: Expr, context: ast.Context) Error!Expr {
        var result = item;
        switch (result.kind) {
            .Name => |*node| node.ctx = context,
            .Attribute => |*node| node.ctx = context,
            .Subscript => |*node| node.ctx = context,
            .Starred => |*node| {
                if (context == .Del) return error.Syntax;
                node.ctx = context;
                node.value = try self.create(try self.asTarget(node.value.*, context));
            },
            .List, .Tuple => |*node| {
                node.ctx = context;
                const elements = try self.arena.alloc(Expr, node.elts.len);
                for (elements, node.elts) |*element, old| element.* = try self.asTarget(old, context);
                node.elts = elements;
            },
            else => return error.Syntax,
        }
        return result;
    }

    // Compound statements.

    fn block(self: *Parser, comptime after: []const u8, line: u32) Error![]const Stmt {
        var body: std.ArrayList(Stmt) = .empty;
        if (!self.accept(.newline)) {
            try self.simpleStatements(&body);
            return body.items;
        }
        if (!self.accept(.indent)) {
            if (!self.diagnose) return error.Syntax;
            const place = self.lastPlace();
            return self.raise("IndentationError", place.line, place.column, "expected an indented block after " ++ after ++ " on line {d}", .{line});
        }
        while (!self.is(.dedent)) {
            if (self.is(.end)) return error.Syntax;
            try self.statement(&body);
        }
        self.at += 1;
        return body.items;
    }

    /// The colon in front of a block.
    fn colon(self: *Parser) Error!void {
        if (self.accept(.@":")) return;
        if (self.diagnose and self.is(.newline)) return self.failLast("expected ':'", .{});
        return error.Syntax;
    }

    /// The colon where CPython asks for it whatever comes instead.
    fn forcedColon(self: *Parser) Error!void {
        if (self.accept(.@":")) return;
        return self.failAt(self.token(), "expected ':'", .{});
    }

    fn elseBlock(self: *Parser) Error![]const Stmt {
        if (!self.is(.@"else")) return &.{};
        const line = self.token().line;
        self.at += 1;
        try self.forcedColon();
        return self.block("'else' statement", line);
    }

    fn ifStatement(self: *Parser) Error!Stmt.Kind {
        // Each `elif` is an `if` in the `else` of the one before.
        const Part = struct { start: Token, condition: *const Expr, body: []const Stmt };
        var parts: std.ArrayList(Part) = .empty;
        while (true) {
            const start = self.token();
            const first = parts.items.len == 0;
            self.at += 1;
            const condition = try self.namedExpression();
            try self.colon();
            try parts.append(self.arena, .{
                .start = start,
                .condition = condition,
                .body = if (first) try self.block("'if' statement", start.line) else try self.block("'elif' statement", start.line),
            });
            if (!self.is(.elif)) break;
        }
        var rest = try self.elseBlock();
        if (self.diagnose and self.is(.elif)) return self.failLast("'elif' block follows an 'else' block", .{});
        var index = parts.items.len;
        while (true) {
            index -= 1;
            const part = parts.items[index];
            const kind: Stmt.Kind = .{ .If = .{ .@"test" = part.condition, .body = part.body, .@"orelse" = rest } };
            if (index == 0) return kind;
            rest = try self.arena.dupe(Stmt, &.{.{ .position = self.blockPosition(part.start), .kind = kind }});
        }
    }

    fn whileStatement(self: *Parser) Error!Stmt.Kind {
        const line = self.token().line;
        self.at += 1;
        const condition = try self.namedExpression();
        try self.colon();
        const body = try self.block("'while' statement", line);
        return .{ .While = .{ .@"test" = condition, .body = body, .@"orelse" = try self.elseBlock() } };
    }

    fn forStatement(self: *Parser) Error!Stmt.For {
        const line = self.token().line;
        self.at += 1;
        const variables = try self.loopTarget(false);
        try self.expect(.in);
        const iter = try self.starExpressions();
        try self.colon();
        const body = try self.block("'for' statement", line);
        return .{ .target = variables, .iter = iter, .body = body, .@"orelse" = try self.elseBlock() };
    }

    /// The variables of a loop or a comprehension, in front of `in`.
    fn loopTarget(self: *Parser, in_comprehension: bool) Error!*const Expr {
        const start = self.at;
        if (try self.matches(targetList)) |target| if (self.is(.in)) return target;
        if (self.diagnose) {
            self.at = start;
            if (in_comprehension and (try self.gather(Expr, bitwiseOr)).len != 0) {
                _ = self.accept(.@",");
                if (!self.is(.in)) return self.failLast("'in' expected after for-loop variables", .{});
            }
            self.at = start;
            if (try self.matches(starExpressions)) |found| try self.checkTarget(found.*, .loop);
        }
        return error.Syntax;
    }

    fn withStatement(self: *Parser) Error!Stmt.With {
        const line = self.token().line;
        self.at += 1;
        const start = self.at;
        if (self.is(.@"(")) {
            if (self.parenthesizedItems()) |items| {
                try self.colon();
                return .{ .items = items, .body = try self.block("'with' statement", line) };
            } else |failure| {
                if (failure != error.Syntax or self.failure != null) return failure;
                self.at = start;
            }
        }
        const items = try self.withItems(false);
        try self.colon();
        return .{ .items = items, .body = try self.block("'with' statement", line) };
    }

    fn parenthesizedItems(self: *Parser) Error![]const ast.WithItem {
        try self.expect(.@"(");
        const items = try self.withItems(true);
        try self.expect(.@")");
        if (!self.is(.@":") and !(self.diagnose and self.is(.newline))) return error.Syntax;
        return items;
    }

    fn withItems(self: *Parser, parenthesized: bool) Error![]const ast.WithItem {
        var list: std.ArrayList(ast.WithItem) = .empty;
        while (true) {
            const context = try self.expression();
            var variables: ?*const Expr = null;
            if (self.accept(.as)) {
                const start = self.at;
                const target = if (self.second) try self.matches(starTarget) else try self.starTarget();
                if (target != null and (self.is(.@",") or self.is(.@")") or self.is(.@":") or self.diagnose and self.is(.newline))) {
                    variables = target;
                } else {
                    self.at = start;
                    if (!self.diagnose) return error.Syntax;
                    const bound = try self.expression();
                    if (self.is(.@",") or self.is(.@")") or self.is(.@":")) try self.checkTarget(bound.*, .assign);
                    return error.Syntax;
                }
            }
            try list.append(self.arena, .{ .context_expr = context, .optional_vars = variables });
            if (!self.accept(.@",")) break;
            if (parenthesized and self.is(.@")")) break;
            if (self.diagnose and !parenthesized and self.is(.@":")) {
                return self.failAt(self.previous(), "the last 'with' item has a trailing comma", .{});
            }
        }
        return list.items;
    }

    fn tryStatement(self: *Parser) Error!Stmt.Kind {
        const line = self.token().line;
        self.at += 1;
        try self.forcedColon();
        const body = try self.block("'try' statement", line);
        var handlers: std.ArrayList(ast.ExceptHandler) = .empty;
        var star = false;
        while (self.is(.except)) {
            const start = self.token();
            self.at += 1;
            const has_star = self.is(.@"*");
            if (handlers.items.len != 0 and has_star != star) {
                if (!self.diagnose) return error.Syntax;
                return self.failAt(start, "cannot have both 'except' and 'except*' on the same 'try'", .{});
            }
            star = has_star;
            if (star) self.at += 1;
            try handlers.append(self.arena, try self.exceptHandler(start, star));
        }
        const otherwise = if (handlers.items.len != 0) try self.elseBlock() else &.{};
        var final: []const Stmt = &.{};
        if (self.is(.finally)) {
            const finally_line = self.token().line;
            self.at += 1;
            try self.forcedColon();
            final = try self.block("'finally' statement", finally_line);
        } else if (handlers.items.len == 0) {
            if (!self.diagnose) return error.Syntax;
            return self.failLast("expected 'except' or 'finally' block", .{});
        }
        const node: Stmt.Try = .{ .body = body, .handlers = handlers.items, .@"orelse" = otherwise, .finalbody = final };
        return if (star) .{ .TryStar = node } else .{ .Try = node };
    }

    fn exceptHandler(self: *Parser, start: Token, star: bool) Error!ast.ExceptHandler {
        var class: ?*const Expr = null;
        var bound: ?[]const u8 = null;
        if (star and self.diagnose and (self.is(.newline) or self.is(.@":"))) {
            return self.failLast("expected one or more exception types", .{});
        }
        if (star or !self.is(.@":") and !self.is(.newline)) {
            const first = self.token();
            class = try self.expression();
            if (self.accept(.@",")) {
                var list: std.ArrayList(Expr) = .empty;
                try list.append(self.arena, class.?.*);
                while (self.startsExpression()) {
                    try list.append(self.arena, (try self.expression()).*);
                    if (!self.accept(.@",")) break;
                }
                class = try self.expr(self.from(first), .{ .Tuple = .{ .elts = list.items, .ctx = .Load } });
                if (self.is(.as)) {
                    if (!self.diagnose) return error.Syntax;
                    return self.failAt(first, "multiple exception types must be parenthesized when using 'as'", .{});
                }
            } else if (self.accept(.as)) {
                if (self.diagnose and self.peek(1) != .@":" and self.peek(1) != .newline) {
                    if (try self.matches(expression)) |wrong| if (self.is(.@":")) {
                        return self.failOn(wrong.*, "cannot use except{s} statement with {s}", .{ if (star) "*" else "", describe(wrong.*) });
                    };
                }
                bound = try self.name();
            }
        }
        try self.colon();
        const body = if (star) try self.block("'except*' statement", start.line) else try self.block("'except' statement", start.line);
        return .{ .position = self.blockPosition(start), .type = class, .name = bound, .body = body };
    }

    fn definition(self: *Parser) Error!Stmt {
        var decorators: std.ArrayList(Expr) = .empty;
        while (self.accept(.@"@")) {
            try decorators.append(self.arena, (try self.namedExpression()).*);
            try self.expect(.newline);
        }
        const start = self.token();
        if (self.accept(.class)) return self.classDefinition(start, decorators.items);
        const is_async = self.accept(.async);
        try self.expect(.def);
        const function = try self.name();
        const type_params = if (self.second) try self.matches(typeParameters) orelse &.{} else try self.typeParameters();
        if (!self.accept(.@"(")) {
            if (!self.diagnose) return error.Syntax;
            return self.failAt(self.token(), "expected '('", .{});
        }
        const parameters_ = try self.functionParameters(.@")");
        try self.expect(.@")");
        const returns = if (self.accept(.@"->")) try self.following(expression) else null;
        if (self.diagnose) try self.forcedColon() else try self.expect(.@":");
        const body = try self.block("function definition", start.line);
        const node: Stmt.FunctionDef = .{
            .name = function,
            .args = parameters_,
            .body = body,
            .decorator_list = decorators.items,
            .returns = returns,
            .type_params = type_params,
        };
        return .{
            .position = self.blockPosition(start),
            .kind = if (is_async) .{ .AsyncFunctionDef = node } else .{ .FunctionDef = node },
        };
    }

    fn classDefinition(self: *Parser, start: Token, decorators: []const Expr) Error!Stmt {
        const class = try self.name();
        const type_params = try self.typeParameters();
        var arguments_: Arguments = .{};
        if (self.is(.@"(")) arguments_ = if (self.second) try self.checkedArguments() else try self.callArguments(false);
        try self.colon();
        const body = try self.block("class definition", start.line);
        return .{ .position = self.blockPosition(start), .kind = .{ .ClassDef = .{
            .name = class,
            .bases = arguments_.positional,
            .keywords = arguments_.keywords,
            .body = body,
            .decorator_list = decorators,
            .type_params = type_params,
        } } };
    }

    fn typeParameters(self: *Parser) Error![]const ast.TypeParam {
        if (!self.is(.@"[")) return &.{};
        self.at += 1;
        if (self.is(.@"]") and self.diagnose) return self.failAt(self.token(), "Type parameter list cannot be empty", .{});
        var list: std.ArrayList(ast.TypeParam) = .empty;
        while (true) {
            const start = self.token();
            const star = self.accept(.@"*");
            const stars = !star and self.accept(.@"**");
            const parameter = try self.name();
            if (star or stars) {
                if (self.diagnose and self.is(.@":")) {
                    self.at += 1;
                    if (try self.matches(expression)) |bound| {
                        return self.failAt(self.tokens.list[self.indexOf(start) + 2], "cannot use {s} with {s}", .{
                            if (bound.kind == .Tuple) "constraints" else "bound",
                            if (star) "TypeVarTuple" else "ParamSpec",
                        });
                    }
                    return error.Syntax;
                }
                const default = if (!self.accept(.@"=")) null else if (star) try self.starExpression() else try self.expression();
                const node: ast.TypeParam.Other = .{ .name = parameter, .default_value = default };
                try list.append(self.arena, .{ .position = self.from(start), .kind = if (star) .{ .TypeVarTuple = node } else .{ .ParamSpec = node } });
            } else {
                const bound = if (self.accept(.@":")) try self.expression() else null;
                const default = if (self.accept(.@"=")) try self.expression() else null;
                try list.append(self.arena, .{ .position = self.from(start), .kind = .{ .TypeVar = .{ .name = parameter, .bound = bound, .default_value = default } } });
            }
            if (!self.accept(.@",") or self.is(.@"]")) break;
        }
        try self.expect(.@"]");
        return list.items;
    }

    fn indexOf(self: *Parser, wanted: Token) u32 {
        var index = self.at;
        while (self.tokens.list[index].start != wanted.start or self.tokens.list[index].kind != wanted.kind) index -= 1;
        return index;
    }

    /// The parameters of a function up to `end`, which is `)`, or of a lambda up to `:`.
    fn functionParameters(self: *Parser, comptime end: Kind) Error!*const ast.Arguments {
        const lambda = end == .@":";
        const what = if (lambda) "Lambda expression" else "Function";
        var positional: std.ArrayList(ast.Arg) = .empty;
        var only_positional: []const ast.Arg = &.{};
        var defaults: std.ArrayList(Expr) = .empty;
        var only_keyword: std.ArrayList(ast.Arg) = .empty;
        var keyword_defaults: std.ArrayList(?*const Expr) = .empty;
        var vararg: ?*const ast.Arg = null;
        var kwarg: ?*const ast.Arg = null;
        var slash = false;
        var star = false;
        while (!self.is(end)) {
            const start = self.token();
            switch (self.peek(0)) {
                .@"/" => {
                    if (slash or star or positional.items.len == 0) {
                        if (!self.diagnose) return error.Syntax;
                        if (slash) return self.failAt(start, "/ may appear only once", .{});
                        if (star) return self.failAt(start, "/ must be ahead of *", .{});
                        if (self.peek(1) != .@",") return error.Syntax;
                        return self.failAt(start, "at least one parameter must precede /", .{});
                    }
                    self.at += 1;
                    slash = true;
                    only_positional = positional.items;
                    positional = .empty;
                    if (self.diagnose and self.is(.@"*")) return self.failAt(self.token(), "expected comma between / and *", .{});
                },
                .@"*" => {
                    self.at += 1;
                    if (star) {
                        if (!self.diagnose or !self.is(.name) and !self.is(.@",")) return error.Syntax;
                        return self.failAt(start, "* may appear only once", .{});
                    }
                    star = true;
                    if (self.is(.@",")) {
                        if (self.peek(1) == end or self.peek(1) == .@"**") {
                            if (!self.diagnose) return error.Syntax;
                            if (lambda) return self.failLast("named parameters must follow bare *", .{});
                            return self.failAt(start, "named parameters must follow bare *", .{});
                        }
                    } else if (self.is(end)) {
                        if (!self.diagnose) return error.Syntax;
                        if (lambda) return self.failLast("named parameters must follow bare *", .{});
                        return self.failAt(start, "named parameters must follow bare *", .{});
                    } else {
                        vararg = try self.create(try self.functionParameter(lambda, true));
                        if (self.diagnose and self.is(.@"=")) return self.failAt(self.token(), "var-positional parameter cannot have default value", .{});
                    }
                },
                .@"**" => {
                    self.at += 1;
                    kwarg = try self.create(try self.functionParameter(lambda, false));
                    if (self.diagnose) {
                        if (self.is(.@"=")) return self.failAt(self.token(), "var-keyword parameter cannot have default value", .{});
                        if (self.is(.@",")) switch (self.peek(1)) {
                            .name, .@"*", .@"**", .@"/" => {
                                self.at += 1;
                                return self.failAt(self.token(), "parameters cannot follow var-keyword parameter", .{});
                            },
                            else => {},
                        };
                    }
                    _ = self.accept(.@",");
                    if (!self.is(end)) return error.Syntax;
                    break;
                },
                else => {
                    if (self.diagnose and self.is(.@"(")) try self.parenthesizedParameters(lambda, what);
                    const node = try self.functionParameter(lambda, false);
                    var default: ?*const Expr = null;
                    if (self.accept(.@"=")) {
                        if (self.diagnose and (self.is(end) or self.is(.@","))) {
                            return self.failAt(self.previous(), "expected default value expression", .{});
                        }
                        default = try self.expression();
                    }
                    if (star) {
                        try only_keyword.append(self.arena, node);
                        try keyword_defaults.append(self.arena, default);
                    } else {
                        try positional.append(self.arena, node);
                        if (default) |value| {
                            try defaults.append(self.arena, value.*);
                        } else if (defaults.items.len != 0) {
                            if (!self.diagnose or !self.is(.@",") and !self.is(end)) return error.Syntax;
                            return self.failAt(start, "parameter without a default follows parameter with a default", .{});
                        }
                    }
                },
            }
            if (!self.accept(.@",")) break;
        }
        if (!self.is(end)) return error.Syntax;
        return self.create(ast.Arguments{
            .posonlyargs = only_positional,
            .args = positional.items,
            .vararg = vararg,
            .kwonlyargs = only_keyword.items,
            .kw_defaults = keyword_defaults.items,
            .kwarg = kwarg,
            .defaults = defaults.items,
        });
    }

    fn functionParameter(self: *Parser, lambda: bool, star: bool) Error!ast.Arg {
        const start = self.token();
        const id = try self.name();
        var annotation: ?*const Expr = null;
        if (!lambda and self.accept(.@":")) annotation = if (star) try self.starExpression() else try self.expression();
        return .{ .position = self.from(start), .arg = id, .annotation = annotation };
    }

    /// Python 2 could unpack a parameter.
    fn parenthesizedParameters(self: *Parser, comptime lambda: bool, comptime what: []const u8) Error!void {
        const plainParameter = struct {
            fn read(parser: *Parser) Error!ast.Arg {
                return parser.functionParameter(lambda, false);
            }
        }.read;
        const start = self.at;
        const open = self.token();
        self.at += 1;
        while (try self.matches(plainParameter) != null) {
            if (!self.accept(.@",")) break;
        }
        if (self.at > start + 1 and self.is(.@")")) return self.failAt(open, what ++ " parameters cannot be parenthesized", .{});
        self.at = start;
    }

    // Match statements.

    /// Null if this is no match statement but an expression with a name `match`.
    fn matchStatement(self: *Parser) Error!?Stmt.Match {
        const start = self.at;
        const line = self.token().line;
        self.at += 1;
        const subject = self.matchSubject() catch |failure| {
            if (failure != error.Syntax or self.failure != null) return failure;
            self.at = start;
            return null;
        };
        if (!self.is(.@":") or self.peek(1) != .newline) {
            if (self.diagnose and self.is(.newline)) {
                // `match (a)` is a call.
                self.at = start;
                if (try self.matches(starExpressions) != null and self.is(.newline)) {
                    self.at = start;
                    return null;
                }
                return self.failLast("expected ':'", .{});
            }
            self.at = start;
            return null;
        }
        self.at += 2;
        if (!self.accept(.indent)) {
            if (!self.diagnose) return error.Syntax;
            const place = self.lastPlace();
            return self.raise("IndentationError", place.line, place.column, "expected an indented block after 'match' statement on line {d}", .{line});
        }
        var cases: std.ArrayList(ast.MatchCase) = .empty;
        while (self.isWord(0, "case")) {
            const case_line = self.token().line;
            self.at += 1;
            const pattern_ = try self.patterns();
            const guard = if (self.accept(.@"if")) try self.namedExpression() else null;
            try self.colon();
            const body = try self.block("'case' statement", case_line);
            try cases.append(self.arena, .{ .pattern = pattern_, .guard = guard, .body = body });
        }
        if (cases.items.len == 0) return error.Syntax;
        try self.expect(.dedent);
        return .{ .subject = subject, .cases = cases.items };
    }

    fn matchSubject(self: *Parser) Error!*const Expr {
        const start = self.token();
        const first = try self.starNamedExpression();
        if (!self.is(.@",")) return if (first.kind == .Starred) error.Syntax else first;
        var list: std.ArrayList(Expr) = .empty;
        try list.append(self.arena, first.*);
        while (self.accept(.@",")) {
            if (!self.startsExpression()) break;
            try list.append(self.arena, (try self.starNamedExpression()).*);
        }
        return self.expr(self.from(start), .{ .Tuple = .{ .elts = list.items, .ctx = .Load } });
    }

    fn newPattern(self: *Parser, start: Token, kind: Pattern.Kind) Allocator.Error!*const Pattern {
        return self.create(Pattern{ .position = self.from(start), .kind = kind });
    }

    /// The pattern of a case, where a sequence needs no brackets.
    fn patterns(self: *Parser) Error!*const Pattern {
        const start = self.token();
        const first = try self.maybeStarPattern();
        if (!self.is(.@",")) return if (first.kind == .MatchStar) error.Syntax else first;
        return self.newPattern(start, .{ .MatchSequence = .{ .patterns = try self.morePatterns(first.*, .@":") } });
    }

    fn morePatterns(self: *Parser, first: Pattern, end: Kind) Error![]const Pattern {
        var list: std.ArrayList(Pattern) = .empty;
        try list.append(self.arena, first);
        while (self.accept(.@",")) {
            if (self.is(end) or end == .@":" and self.is(.@"if")) break;
            try list.append(self.arena, (try self.maybeStarPattern()).*);
        }
        return list.items;
    }

    fn maybeStarPattern(self: *Parser) Error!*const Pattern {
        const start = self.token();
        if (!self.accept(.@"*")) return self.asPattern();
        const id = try self.name();
        return self.newPattern(start, .{ .MatchStar = .{ .name = if (std.mem.eql(u8, id, "_")) null else id } });
    }

    fn asPattern(self: *Parser) Error!*const Pattern {
        try self.enter();
        defer self.leave();
        const start = self.token();
        const pattern_ = try self.orPattern();
        if (!self.accept(.as)) return pattern_;
        if (self.diagnose) {
            if (self.isWord(0, "_")) return self.failAt(self.token(), "cannot use '_' as a target", .{});
            const next = self.peek(1);
            if (!self.is(.name) or next == .@"." or next == .@"(" or next == .@"=") {
                if (try self.matches(expression)) |wrong| {
                    return self.failOn(wrong.*, "cannot use {s} as pattern target", .{describe(wrong.*)});
                }
            }
        }
        if (self.isWord(0, "_")) return error.Syntax;
        const id = try self.name();
        switch (self.peek(0)) {
            .@".", .@"(", .@"=" => return error.Syntax,
            else => {},
        }
        return self.newPattern(start, .{ .MatchAs = .{ .pattern = pattern_, .name = id } });
    }

    fn orPattern(self: *Parser) Error!*const Pattern {
        const start = self.token();
        const first = try self.closedPattern();
        if (!self.is(.@"|")) return first;
        var list: std.ArrayList(Pattern) = .empty;
        try list.append(self.arena, first.*);
        while (self.accept(.@"|")) try list.append(self.arena, (try self.closedPattern()).*);
        return self.newPattern(start, .{ .MatchOr = .{ .patterns = list.items } });
    }

    fn closedPattern(self: *Parser) Error!*const Pattern {
        const start = self.token();
        switch (self.peek(0)) {
            .None, .True, .False => {
                self.at += 1;
                return self.newPattern(start, .{ .MatchSingleton = .{ .value = switch (start.kind) {
                    .None => .None,
                    .True => .True,
                    else => .False,
                } } });
            },
            .number, .@"+", .@"-", .string, .fstring_start, .tstring_start => {
                const value = try self.literalPattern();
                return self.newPattern(start, .{ .MatchValue = .{ .value = value } });
            },
            .name => {
                if (self.peek(1) != .@"." and self.peek(1) != .@"(") {
                    if (self.peek(1) == .@"=") return error.Syntax;
                    const id = try self.name();
                    return self.newPattern(start, .{ .MatchAs = .{ .pattern = null, .name = if (std.mem.eql(u8, id, "_")) null else id } });
                }
                const value = try self.dottedValue();
                if (self.is(.@"(")) return self.classPattern(start, value);
                if (self.is(.@"=")) return error.Syntax;
                return self.newPattern(start, .{ .MatchValue = .{ .value = value } });
            },
            .@"[" => {
                self.at += 1;
                var list: []const Pattern = &.{};
                if (!self.is(.@"]")) list = try self.morePatterns((try self.maybeStarPattern()).*, .@"]");
                try self.expect(.@"]");
                return self.newPattern(start, .{ .MatchSequence = .{ .patterns = list } });
            },
            .@"(" => {
                self.at += 1;
                if (self.accept(.@")")) return self.newPattern(start, .{ .MatchSequence = .{ .patterns = &.{} } });
                const first = try self.maybeStarPattern();
                if (!self.is(.@",")) {
                    if (first.kind == .MatchStar) return error.Syntax;
                    try self.expect(.@")");
                    return first;
                }
                const list = try self.morePatterns(first.*, .@")");
                try self.expect(.@")");
                return self.newPattern(start, .{ .MatchSequence = .{ .patterns = list } });
            },
            .@"{" => return self.mappingPattern(start),
            else => return error.Syntax,
        }
    }

    /// A number, which can have a sign and an imaginary part, or a string.
    fn literalPattern(self: *Parser) Error!*const Expr {
        const start = self.token();
        if (!self.is(.number) and !self.is(.@"+") and !self.is(.@"-")) return self.strings();
        const real = try self.signedNumber();
        const operator: ast.Operator = switch (self.peek(0)) {
            .@"+" => .Add,
            .@"-" => .Sub,
            else => return real,
        };
        self.at += 1;
        const imaginary_token = self.token();
        try self.expect(.number);
        self.at -= 1;
        const imaginary = try self.atom();
        const number = if (real.kind == .UnaryOp) real.kind.UnaryOp.operand else real;
        if (number.kind.Constant.value == .complex) return self.failAt(start, "real number required in complex literal", .{});
        if (imaginary.kind.Constant.value != .complex) return self.failAt(imaginary_token, "imaginary number required in complex literal", .{});
        return self.expr(self.from(start), .{ .BinOp = .{ .left = real, .op = operator, .right = imaginary } });
    }

    fn signedNumber(self: *Parser) Error!*const Expr {
        const start = self.token();
        const sign: ?ast.UnaryOperator = if (self.accept(.@"-")) .USub else if (self.accept(.@"+")) .UAdd else null;
        if (!self.is(.number)) return error.Syntax;
        const number = try self.atom();
        return self.expr(self.from(start), .{ .UnaryOp = .{ .op = sign orelse return number, .operand = number } });
    }

    fn dottedValue(self: *Parser) Error!*const Expr {
        const start = self.token();
        const id = try self.name();
        var value = try self.expr(self.from(start), .{ .Name = .{ .id = id, .ctx = .Load } });
        while (self.accept(.@".")) {
            const attribute = try self.name();
            value = try self.expr(self.from(start), .{ .Attribute = .{ .value = value, .attr = attribute, .ctx = .Load } });
        }
        return value;
    }

    fn classPattern(self: *Parser, start: Token, class: *const Expr) Error!*const Pattern {
        self.at += 1;
        var positional: std.ArrayList(Pattern) = .empty;
        var keywords: std.ArrayList([]const u8) = .empty;
        var values: std.ArrayList(Pattern) = .empty;
        while (!self.is(.@")")) {
            const first = self.token();
            if (self.is(.name) and self.peek(1) == .@"=") {
                try keywords.append(self.arena, try self.name());
                self.at += 1;
                try values.append(self.arena, (try self.asPattern()).*);
            } else {
                const pattern_ = try self.asPattern();
                if (keywords.items.len != 0) {
                    if (!self.diagnose) return error.Syntax;
                    return self.failAt(first, "positional patterns follow keyword patterns", .{});
                }
                try positional.append(self.arena, pattern_.*);
            }
            if (!self.accept(.@",")) break;
        }
        try self.expect(.@")");
        return self.newPattern(start, .{ .MatchClass = .{
            .cls = class,
            .patterns = positional.items,
            .kwd_attrs = keywords.items,
            .kwd_patterns = values.items,
        } });
    }

    fn mappingPattern(self: *Parser, start: Token) Error!*const Pattern {
        self.at += 1;
        var keys: std.ArrayList(Expr) = .empty;
        var values: std.ArrayList(Pattern) = .empty;
        var rest: ?[]const u8 = null;
        while (!self.is(.@"}")) {
            if (self.accept(.@"**")) {
                if (self.isWord(0, "_")) return error.Syntax;
                rest = try self.name();
                _ = self.accept(.@",");
                break;
            }
            const first = self.token();
            const key = switch (self.peek(0)) {
                .None, .True, .False => key: {
                    self.at += 1;
                    break :key try self.expr(self.from(first), .{ .Constant = .{ .value = switch (first.kind) {
                        .None => .None,
                        .True => .True,
                        else => .False,
                    }, .kind = null } });
                },
                .name => key: {
                    if (self.peek(1) != .@".") return error.Syntax;
                    break :key try self.dottedValue();
                },
                .number, .@"+", .@"-", .string, .fstring_start, .tstring_start => try self.literalPattern(),
                else => return error.Syntax,
            };
            try self.expect(.@":");
            try keys.append(self.arena, key.*);
            try values.append(self.arena, (try self.asPattern()).*);
            if (!self.accept(.@",")) break;
        }
        try self.expect(.@"}");
        return self.newPattern(start, .{ .MatchMapping = .{ .keys = keys.items, .patterns = values.items, .rest = rest } });
    }

    // Expressions.

    /// Whether the next token can be the first one of `star_expressions`.
    fn startsExpression(self: *Parser) bool {
        return switch (self.peek(0)) {
            .name, .number, .string, .fstring_start, .tstring_start, .False, .None, .True, .await, .lambda, .not, .yield => true,
            .@"(", .@"[", .@"{", .@"...", .@"+", .@"-", .@"~", .@"*" => true,
            // For `checkExpression`, which knows this mistake.
            .pass, .@"break", .@"continue" => self.diagnose and self.peek(1) == .@"if",
            else => false,
        };
    }

    /// Expressions with commas make a tuple.
    fn starExpressions(self: *Parser) Error!*const Expr {
        const start = self.token();
        const first = try self.starExpression();
        if (!self.is(.@",")) return first;
        var list: std.ArrayList(Expr) = .empty;
        try list.append(self.arena, first.*);
        while (self.accept(.@",")) {
            if (!self.startsExpression() or self.is(.yield)) break;
            const next = if (self.second) try self.matches(starExpression) orelse break else try self.starExpression();
            try list.append(self.arena, next.*);
        }
        return self.expr(self.from(start), .{ .Tuple = .{ .elts = list.items, .ctx = .Load } });
    }

    fn starExpression(self: *Parser) Error!*const Expr {
        return if (self.second) self.remember(starExpressionRule, .star_expression) else self.starExpressionRule();
    }

    fn starExpressionRule(self: *Parser) Error!*const Expr {
        return try self.starred(bitwiseOr) orelse self.expression();
    }

    fn starNamedExpression(self: *Parser) Error!*const Expr {
        return try self.starred(bitwiseOr) orelse self.namedExpression();
    }

    fn starred(self: *Parser, comptime operand: fn (*Parser) Error!*const Expr) Error!?*const Expr {
        const start = self.token();
        if (!self.accept(.@"*")) return null;
        const value = try operand(self);
        return try self.expr(self.from(start), .{ .Starred = .{ .value = value, .ctx = .Load } });
    }

    fn yieldExpression(self: *Parser) Error!*const Expr {
        const start = self.token();
        try self.expect(.yield);
        if (self.accept(.from)) {
            const value = try self.expression();
            return self.expr(self.from(start), .{ .YieldFrom = .{ .value = value } });
        }
        const value = if (self.startsExpression() and !self.is(.yield)) try self.starExpressions() else null;
        return self.expr(self.from(start), .{ .Yield = .{ .value = value } });
    }

    /// `a := b`, or an expression.
    fn namedExpression(self: *Parser) Error!*const Expr {
        if (self.is(.name) and self.peek(1) == .@":=") return self.assignmentExpression();
        // The rule is only for its mistakes and never matches.
        if (self.diagnose) _ = self.remember(checkNamed, .named_mistake) catch |failure| {
            if (failure != error.Syntax or self.failure != null) return failure;
        };
        const result = try self.expression();
        return if (self.is(.@":=")) error.Syntax else result;
    }

    fn checkNamed(self: *Parser) Error!*const Expr {
        const start = self.at;
        const first = self.token();
        defer self.at = start;
        if (try self.matches(expression)) |target| {
            if (self.accept(.@":=") and try self.matches(expression) != null) {
                return self.failOn(target.*, "cannot use assignment expressions with {s}", .{describe(target.*)});
            }
        }
        self.at = start + 1;
        if (first.kind == .name and self.accept(.@"=")) {
            if (try self.matches(bitwiseOr) != null and !self.is(.@"=") and !self.is(.@":=")) {
                return self.failAt(first, "invalid syntax. Maybe you meant '==' or ':=' instead of '='?", .{});
            }
        }
        self.at = start;
        switch (first.kind) {
            .True, .False, .None => return error.Syntax,
            .@"(", .@"[" => if (try self.matches(atom)) |item| {
                const whole = item.position.lineno == first.line and item.position.col_offset == first.column;
                if (whole and (item.kind == .List or item.kind == .Tuple or item.kind == .GeneratorExp)) return error.Syntax;
            },
            else => {},
        }
        self.at = start;
        const value = try self.matches(bitwiseOr) orelse return error.Syntax;
        if (self.accept(.@"=") and try self.matches(bitwiseOr) != null and !self.is(.@"=") and !self.is(.@":=")) {
            return self.failOn(value.*, "cannot assign to {s} here. Maybe you meant '==' instead of '='?", .{describe(value.*)});
        }
        return error.Syntax;
    }

    fn assignmentExpression(self: *Parser) Error!*const Expr {
        const start = self.token();
        const id = try self.name();
        const bound = try self.expr(self.from(start), .{ .Name = .{ .id = id, .ctx = .Store } });
        try self.expect(.@":=");
        const value = try self.expression();
        return self.expr(self.from(start), .{ .NamedExpr = .{ .target = bound, .value = value } });
    }

    fn expression(self: *Parser) Error!*const Expr {
        return if (self.second) self.remember(expressionRule, .expression) else self.expressionRule();
    }

    fn expressionRule(self: *Parser) Error!*const Expr {
        try self.enter();
        defer self.leave();
        const start = self.token();
        if (self.is(.lambda)) return self.lambda_();
        if (self.diagnose) try self.checkExpression();
        return self.conditional(start);
    }

    /// `expression` for a look ahead: what it finds counts only there.
    fn plainExpression(self: *Parser) Error!*const Expr {
        try self.enter();
        defer self.leave();
        const start = self.at;
        const found = if (self.is(.lambda)) try self.lambda_() else try self.conditional(self.token());
        try self.memo.put(self.arena, .{ .rule = .plain, .at = start }, .{ .result = found, .end = self.at });
        return found;
    }

    /// CPython looks for mistakes in braces behind an expression, but not in
    /// the values of a dictionary, and not if it looked ahead at the expression.
    fn checkBracesBehind(self: *Parser, start: u32) Error!void {
        // It remembers elements in which nothing looked for mistakes.
        const known = self.memo;
        self.memo = .empty;
        self.diagnose = true;
        defer {
            self.memo = known;
            self.diagnose = false;
            self.at = start;
        }
        try self.checkComprehension();
        self.at = start + 1;
        _ = try self.gather(Expr, starNamedExpression);
        self.at = start + 1;
        self.diagnose = false;
        try self.checkItem(false);
        try self.checkMissingValue();
    }

    fn conditional(self: *Parser, start: Token) Error!*const Expr {
        const body = try self.disjunction();
        const before = self.at;
        if (!self.accept(.@"if")) return body;
        const condition = try self.following(disjunction) orelse return body;
        if (self.second and !self.is(.@"else")) {
            self.at = before;
            return body;
        }
        try self.expect(.@"else");
        const otherwise = if (self.second) try self.matches(expression) orelse {
            self.at = before;
            return body;
        } else try self.expression();
        return self.expr(self.from(start), .{ .IfExp = .{ .@"test" = condition, .body = body, .@"orelse" = otherwise } });
    }

    /// Mistakes that only show in what follows an expression.
    fn checkExpression(self: *Parser) Error!void {
        const start = self.at;
        const first = self.token();
        defer self.at = start;
        const soft = self.is(.name) and (self.peek(1) == .string or self.isSoftKeyword());
        const body = try self.matches(disjunction);
        const after_body = self.at;
        const has_else = body != null and self.accept(.@"if") and try self.matches(disjunction) != null and self.accept(.@"else");
        if (has_else and (self.is(.@"*") or self.is(.@"**"))) {
            return self.failAt(self.token(), "cannot {s} only part of a conditional expression", .{if (self.is(.@"*")) "unpack" else "use dict unpacking on"});
        }
        self.at = start;
        if (self.accept(.string)) {
            var between_: ?*const Expr = null;
            while (!self.is(.string)) {
                const item = try self.matchesPlain(plainExpression) orelse break;
                if (between_ == null) between_ = item;
            }
            if (between_) |item| if (self.is(.string)) return self.failOn(item.*, "invalid syntax. Is this intended to be part of the string?", .{});
        }
        if (body) |value| {
            self.at = after_body;
            const next = if (soft) null else try self.matchesPlain(plainExpression);
            if (next == null and !soft and self.is(.@"{") and !self.memo.contains(.{ .rule = .plain, .at = start })) try self.checkBracesBehind(after_body);
            if (next != null and !isLegacy(value.*) and self.previous().level != 0) {
                return self.raise("SyntaxError", value.position.end_lineno, self.characters(value.position), "invalid syntax. Perhaps you forgot a comma?", .{});
            }
            self.at = after_body;
            if (self.accept(.@"if") and try self.matches(disjunction) != null) {
                if (!self.is(.@"else") and !self.is(.@":")) return self.failOn(value.*, "expected 'else' after 'if' expression", .{});
                if (self.accept(.@"else") and try self.matches(expression) == null) {
                    return self.failAt(self.token(), "expected expression after 'else', but statement is given", .{});
                }
            }
        }
        self.at = start;
        switch (first.kind) {
            .pass, .@"break", .@"continue" => {
                self.at += 1;
                if (!self.accept(.@"if") or try self.matches(disjunction) == null or !self.accept(.@"else")) return;
                if (try self.matches(simpleStatement) == null) return;
                return self.failAt(first, "expected expression before 'if', but statement is given", .{});
            },
            .name => {
                self.at += 1;
                if (self.is(.@"(") or try self.matches(starExpressions) == null) return;
                const word = self.textOf(first);
                if (std.mem.eql(u8, word, "print") or std.mem.eql(u8, word, "exec")) {
                    return self.failAt(first, "Missing parentheses in call to '{s}'. Did you mean {s}(...)?", .{ word, word });
                }
            },
            else => {},
        }
    }

    fn isSoftKeyword(self: *Parser) bool {
        for ([_][]const u8{ "_", "case", "lazy", "match", "type" }) |word| {
            if (self.isWord(0, word)) return true;
        }
        return false;
    }

    /// The statements of Python 2 that are functions now.
    fn isLegacy(item: Expr) bool {
        return item.kind == .Name and (std.mem.eql(u8, item.kind.Name.id, "print") or std.mem.eql(u8, item.kind.Name.id, "exec"));
    }

    fn lambda_(self: *Parser) Error!*const Expr {
        const start = self.token();
        self.at += 1;
        const parameters_ = try self.functionParameters(.@":");
        try self.expect(.@":");
        switch (self.peek(0)) {
            .fstring_middle, .tstring_middle, .fstring_end, .tstring_end => |kind| if (self.diagnose) {
                const prefix: u8 = if (kind == .fstring_middle or kind == .fstring_end) 'f' else 't';
                return self.failAt(start, "{c}-string: lambda expressions are not allowed without parentheses", .{prefix});
            },
            else => {},
        }
        const body = try self.expression();
        return self.expr(self.from(start), .{ .Lambda = .{ .args = parameters_, .body = body } });
    }

    fn disjunction(self: *Parser) Error!*const Expr {
        return if (self.second) self.remember(disjunctionRule, .disjunction) else self.disjunctionRule();
    }

    fn disjunctionRule(self: *Parser) Error!*const Expr {
        return self.booleans(.@"or", .Or, conjunction);
    }

    fn conjunction(self: *Parser) Error!*const Expr {
        return if (self.second) self.remember(conjunctionRule, .conjunction) else self.conjunctionRule();
    }

    fn conjunctionRule(self: *Parser) Error!*const Expr {
        return self.booleans(.@"and", .And, inversion);
    }

    fn booleans(self: *Parser, keyword: Kind, operator: ast.BoolOperator, comptime operand: fn (*Parser) Error!*const Expr) Error!*const Expr {
        const start = self.token();
        const first = try operand(self);
        if (!self.is(keyword)) return first;
        var list: std.ArrayList(Expr) = .empty;
        try list.append(self.arena, first.*);
        while (self.accept(keyword)) try list.append(self.arena, (try self.following(operand) orelse break).*);
        if (list.items.len == 1) return first;
        return self.expr(self.from(start), .{ .BoolOp = .{ .op = operator, .values = list.items } });
    }

    fn inversion(self: *Parser) Error!*const Expr {
        return if (self.second) self.remember(inversionRule, .inversion) else self.inversionRule();
    }

    fn inversionRule(self: *Parser) Error!*const Expr {
        const start = self.token();
        if (!self.accept(.not)) return self.comparison();
        try self.enter();
        defer self.leave();
        const operand = try self.inversion();
        return self.expr(self.from(start), .{ .UnaryOp = .{ .op = .Not, .operand = operand } });
    }

    fn comparison(self: *Parser) Error!*const Expr {
        const start = self.token();
        const left = try self.bitwiseOr();
        var operators: std.ArrayList(ast.CompareOperator) = .empty;
        var comparators: std.ArrayList(Expr) = .empty;
        while (true) {
            const operator: ast.CompareOperator = switch (self.peek(0)) {
                .@"==" => .Eq,
                .@"!=" => .NotEq,
                .@"<" => .Lt,
                .@"<=" => .LtE,
                .@">" => .Gt,
                .@">=" => .GtE,
                .in => .In,
                .is => if (self.peek(1) == .not) .IsNot else .Is,
                .not => if (self.peek(1) == .in) .NotIn else break,
                else => break,
            };
            const place = self.token();
            var operator_ = operator;
            var length: u32 = if (operator == .IsNot or operator == .NotIn) 2 else 1;
            // `<>`
            if (operator == .Lt and self.peek(1) == .@">" and self.tokens.list[self.at + 1].start == place.end) {
                if (self.barry) {
                    operator_ = .NotEq;
                    length = 2;
                } else if (self.diagnose) return self.failAt(place, "invalid syntax.  Maybe you meant '!=' instead of '<>'?", .{});
            } else if (operator == .NotEq and self.barry) {
                return self.failAt(place, "with Barry as BDFL, use '<>' instead of '!='", .{});
            }
            self.at += length;
            const right = if (self.second) try self.matches(bitwiseOr) orelse {
                self.at -= length;
                break;
            } else try self.bitwiseOr();
            try operators.append(self.arena, operator_);
            try comparators.append(self.arena, right.*);
        }
        if (operators.items.len == 0) return left;
        return self.expr(self.from(start), .{ .Compare = .{ .left = left, .ops = operators.items, .comparators = comparators.items } });
    }

    fn bitwiseOr(self: *Parser) Error!*const Expr {
        return self.binary(0);
    }

    const Binary = struct { precedence: u3, operator: ast.Operator };

    fn binaryOperator(kind: Kind) ?Binary {
        return switch (kind) {
            .@"|" => .{ .precedence = 1, .operator = .BitOr },
            .@"^" => .{ .precedence = 2, .operator = .BitXor },
            .@"&" => .{ .precedence = 3, .operator = .BitAnd },
            .@"<<" => .{ .precedence = 4, .operator = .LShift },
            .@">>" => .{ .precedence = 4, .operator = .RShift },
            .@"+" => .{ .precedence = 5, .operator = .Add },
            .@"-" => .{ .precedence = 5, .operator = .Sub },
            .@"*" => .{ .precedence = 6, .operator = .Mult },
            .@"/" => .{ .precedence = 6, .operator = .Div },
            .@"//" => .{ .precedence = 6, .operator = .FloorDiv },
            .@"%" => .{ .precedence = 6, .operator = .Mod },
            .@"@" => .{ .precedence = 6, .operator = .MatMult },
            else => null,
        };
    }

    /// Operators that bind tighter than `above`. All go from left to right.
    fn binary(self: *Parser, above: u3) Error!*const Expr {
        const start = self.token();
        var left = try self.factor();
        while (binaryOperator(self.peek(0))) |found| {
            if (found.precedence <= above) break;
            self.at += 1;
            if (self.diagnose and found.precedence >= 5 and self.is(.not)) {
                const place = self.token();
                if (try self.matches(inversion) != null) {
                    return self.failAt(place, "'not' after an operator must be parenthesized", .{});
                }
            }
            const right_start = self.at;
            const right = self.binary(found.precedence) catch |failure| {
                if (!self.second or failure != error.Syntax or self.failure != null) return failure;
                self.at = right_start - 1;
                break;
            };
            left = try self.expr(self.from(start), .{ .BinOp = .{ .left = left, .op = found.operator, .right = right } });
        }
        return left;
    }

    fn factor(self: *Parser) Error!*const Expr {
        return if (self.second) self.remember(factorRule, .factor) else self.factorRule();
    }

    fn factorRule(self: *Parser) Error!*const Expr {
        const start = self.token();
        const operator: ast.UnaryOperator = switch (self.peek(0)) {
            .@"+" => .UAdd,
            .@"-" => .USub,
            .@"~" => .Invert,
            else => return self.power(),
        };
        self.at += 1;
        try self.enter();
        defer self.leave();
        if (self.diagnose and self.is(.not)) {
            const place = self.token();
            self.at += 1;
            if (try self.matches(factor) != null) {
                return self.failAt(place, "'not' after an operator must be parenthesized", .{});
            }
            return error.Syntax;
        }
        const operand = try self.factor();
        return self.expr(self.from(start), .{ .UnaryOp = .{ .op = operator, .operand = operand } });
    }

    fn power(self: *Parser) Error!*const Expr {
        const start = self.token();
        const base = try self.awaited();
        if (!self.accept(.@"**")) return base;
        try self.enter();
        defer self.leave();
        const exponent = try self.following(factor) orelse return base;
        return self.expr(self.from(start), .{ .BinOp = .{ .left = base, .op = .Pow, .right = exponent } });
    }

    /// A `primary` with or without `await`.
    fn awaited(self: *Parser) Error!*const Expr {
        // The first run reads only brackets again.
        const brackets = self.is(.@"(") or self.is(.@"[") or self.is(.@"{");
        return if (self.second or brackets) self.remember(awaitedRule, .primary) else self.awaitedRule();
    }

    fn awaitedRule(self: *Parser) Error!*const Expr {
        const start = self.token();
        if (!self.accept(.await)) return self.primary();
        const value = try self.primary();
        return self.expr(self.from(start), .{ .Await = .{ .value = value } });
    }

    fn primary(self: *Parser) Error!*const Expr {
        const start = self.token();
        var value = try self.atom();
        while (true) {
            const before = self.at;
            value = self.trailer(start, value) catch |failure| {
                if (!self.second or failure != error.Syntax or self.failure != null) return failure;
                self.at = before;
                return value;
            } orelse return value;
        }
    }

    fn trailer(self: *Parser, start: Token, value: *const Expr) Error!?*const Expr {
        switch (self.peek(0)) {
            .@"." => {
                self.at += 1;
                const attribute = try self.name();
                return try self.expr(self.from(start), .{ .Attribute = .{ .value = value, .attr = attribute, .ctx = .Load } });
            },
            .@"(" => {
                const found: Arguments = if (!self.second)
                    try self.callArguments(true)
                else if (try self.matches(generatorExpression)) |generator|
                    .{ .positional = generator[0..1] }
                else
                    try self.checkedArguments();
                return try self.expr(self.from(start), .{ .Call = .{ .func = value, .args = found.positional, .keywords = found.keywords } });
            },
            .@"[" => {
                self.at += 1;
                const index = try self.slices();
                try self.expect(.@"]");
                return try self.expr(self.from(start), .{ .Subscript = .{ .value = value, .slice = index, .ctx = .Load } });
            },
            else => return null,
        }
    }

    fn slices(self: *Parser) Error!*const Expr {
        const start = self.token();
        const first = try self.slice();
        if (!self.is(.@",") and !(first.kind == .Starred and start.kind == .@"*")) return first;
        var list: std.ArrayList(Expr) = .empty;
        try list.append(self.arena, first.*);
        while (self.accept(.@",")) {
            if (self.is(.@"]")) break;
            const next = if (self.second) try self.matches(slice) orelse break else try self.slice();
            try list.append(self.arena, next.*);
        }
        return self.expr(self.from(start), .{ .Tuple = .{ .elts = list.items, .ctx = .Load } });
    }

    fn slice(self: *Parser) Error!*const Expr {
        if (self.is(.@"*")) return self.starredArgument();
        const start = self.token();
        var bounds: [3]?*const Expr = @splat(null);
        if (!self.is(.@":")) {
            const first = try self.namedExpression();
            if (!self.is(.@":") or first.kind == .NamedExpr and start.kind != .@"(") return first;
            bounds[0] = first;
        }
        for (bounds[1..]) |*bound| {
            if (!self.accept(.@":")) break;
            switch (self.peek(0)) {
                .@":", .@"]", .@"," => {},
                else => bound.* = try self.expression(),
            }
        }
        return self.expr(self.from(start), .{ .Slice = .{ .lower = bounds[0], .upper = bounds[1], .step = bounds[2] } });
    }

    const Arguments = struct {
        positional: []const Expr = &.{},
        keywords: []const ast.Keyword = &.{},
    };

    /// The arguments of a call or a class with their parentheses. Only a call
    /// can have a generator expression without parentheses of its own.
    fn callArguments(self: *Parser, generator: bool) Error!Arguments {
        const open = self.token();
        self.at += 1;
        var positional: std.ArrayList(Expr) = .empty;
        var keywords: std.ArrayList(ast.Keyword) = .empty;
        var unpacked = false;
        while (!self.is(.@")")) {
            const start = self.token();
            if (self.accept(.@"**")) {
                const value = try self.expression();
                unpacked = true;
                try keywords.append(self.arena, .{ .position = self.from(start), .arg = null, .value = value });
            } else if (self.is(.name) and self.peek(1) == .@"=") {
                const id = try self.name();
                self.at += 1;
                const value = try self.expression();
                try keywords.append(self.arena, .{ .position = self.from(start), .arg = id, .value = value });
            } else {
                // Not even a look at what follows, which is behind the mistake.
                if (keywords.items.len != 0 and start.kind != .@"*") return error.Syntax;
                const item = try self.positionalArgument();
                if (item.kind == .Starred and start.kind == .@"*") {
                    if (unpacked) return error.Syntax;
                }
                if (generator and self.startsComprehension()) {
                    if (positional.items.len != 0 or keywords.items.len != 0) return error.Syntax;
                    const generators = try self.comprehensions();
                    try self.expect(.@")");
                    // The parentheses belong to the generator expression.
                    const value = try self.expr(self.from(open), .{ .GeneratorExp = .{ .elt = item, .generators = generators } });
                    return .{ .positional = value[0..1] };
                }
                try positional.append(self.arena, item.*);
            }
            if (!self.accept(.@",")) break;
        }
        try self.expect(.@")");
        return .{ .positional = positional.items, .keywords = keywords.items };
    }

    fn positionalArgument(self: *Parser) Error!*const Expr {
        if (self.is(.@"*")) return self.starredArgument();
        const value = if (self.is(.name) and self.peek(1) == .@":=") try self.assignmentExpression() else try self.expression();
        return if (self.is(.@":=") or self.is(.@"=")) error.Syntax else value;
    }

    /// `*a`, where `a` can be any expression.
    fn starredArgument(self: *Parser) Error!*const Expr {
        if (self.diagnose) {
            try self.checkUnpacking();
            const start = self.at;
            if (self.accept(.@"*") and try self.matches(expression) == null) return self.failLast("Invalid star expression", .{});
            self.at = start;
        }
        return try self.starred(expression) orelse error.Syntax;
    }

    /// Mistakes in `*a` in a list of elements or arguments.
    fn checkUnpacking(self: *Parser) Error!void {
        const start = self.at;
        const star = self.token();
        defer self.at = start;
        if (!self.accept(.@"*")) return;
        const first = self.token();
        const value = try self.matches(expression) orelse return;
        if (value.kind == .IfExp and value.position.lineno == first.line and value.position.col_offset == first.column) {
            return self.failAt(star, "invalid starred expression. Did you forget to wrap the conditional expression in parentheses?", .{});
        }
        if (self.accept(.@"=") and try self.matches(expression) != null) {
            return self.failAt(star, "cannot assign to iterable argument unpacking", .{});
        }
    }

    /// `callArguments` without a generator expression, for the second run.
    fn checkedArguments(self: *Parser) Error!Arguments {
        self.at += 1;
        const start = self.at;
        if (try self.matches(argumentList)) |found| {
            _ = self.accept(.@",");
            if (self.accept(.@")")) return found;
        }
        self.at = start;
        if (self.diagnose) try self.checkArguments();
        self.at = start;
        try self.expect(.@")");
        return .{};
    }

    /// As many arguments as there are.
    fn argumentList(self: *Parser) Error!Arguments {
        const first = try self.gather(Expr, positionalArgument);
        if (first.len == 0) return self.keywordArguments();
        const comma = self.at;
        if (self.accept(.@",")) {
            if (try self.matches(keywordArguments)) |rest| {
                return .{ .positional = try std.mem.concat(self.arena, Expr, &.{ first, rest.positional }), .keywords = rest.keywords };
            }
            self.at = comma;
        }
        return .{ .positional = first };
    }

    const KeywordOrStarred = union(enum) { keyword: ast.Keyword, starred: Expr };

    /// The arguments from the first one with a keyword on. The starred ones
    /// count as positional.
    fn keywordArguments(self: *Parser) Error!Arguments {
        var positional: std.ArrayList(Expr) = .empty;
        var keywords: std.ArrayList(ast.Keyword) = .empty;
        const first = try self.gather(KeywordOrStarred, keywordOrStarred);
        const comma = self.at;
        const rest = if (first.len == 0 or self.accept(.@",")) try self.gather(KeywordOrStarred, keywordOrDoubleStarred) else &.{};
        if (first.len != 0 and rest.len == 0) self.at = comma;
        if (first.len + rest.len == 0) return error.Syntax;
        for ([_][]const KeywordOrStarred{ first, rest }) |list| for (list) |item| switch (item) {
            .keyword => |keyword| try keywords.append(self.arena, keyword),
            .starred => |value| try positional.append(self.arena, value),
        };
        return .{ .positional = positional.items, .keywords = keywords.items };
    }

    fn keywordOrStarred(self: *Parser) Error!*const KeywordOrStarred {
        if (self.diagnose) try self.checkKeyword();
        if (self.is(.@"*")) return self.create(KeywordOrStarred{ .starred = (try self.starredArgument()).* });
        return self.keywordArgument();
    }

    fn keywordOrDoubleStarred(self: *Parser) Error!*const KeywordOrStarred {
        if (self.diagnose) try self.checkKeyword();
        const start = self.token();
        if (!self.accept(.@"**")) return self.keywordArgument();
        const value = try self.expression();
        return self.create(KeywordOrStarred{ .keyword = .{ .position = self.from(start), .arg = null, .value = value } });
    }

    fn keywordArgument(self: *Parser) Error!*const KeywordOrStarred {
        const start = self.token();
        const id = try self.name();
        try self.expect(.@"=");
        const value = try self.expression();
        return self.create(KeywordOrStarred{ .keyword = .{ .position = self.from(start), .arg = id, .value = value } });
    }

    /// Mistakes in one argument with a keyword.
    fn checkKeyword(self: *Parser) Error!void {
        const start = self.at;
        const first = self.token();
        defer self.at = start;
        switch (self.peek(0)) {
            .True, .False, .None => if (self.peek(1) == .@"=") return self.failAt(first, "cannot assign to {s}", .{self.textOf(first)}),
            .@"**" => {
                self.at += 1;
                if (try self.matches(expression) == null or !self.accept(.@"=")) return;
                if (try self.matches(expression) != null) return self.failAt(first, "cannot assign to keyword argument unpacking", .{});
                return;
            },
            else => {},
        }
        if (self.is(.name) and self.peek(1) == .@"=") return self.checkGenerator();
        const value = try self.matches(expression) orelse return;
        if (self.is(.@"=")) {
            return self.failOn(value.*, "expression cannot contain assignment, perhaps you meant \"==\"?", .{});
        }
    }

    /// `f(a=b for ...)`.
    fn checkGenerator(self: *Parser) Error!void {
        const start = self.at;
        const first = self.token();
        defer self.at = start;
        if (!self.accept(.name) or !self.accept(.@"=")) return;
        if (try self.matches(expression) != null and try self.matches(comprehensions) != null) {
            return self.failAt(first, "invalid syntax. Maybe you meant '==' or ':=' instead of '='?", .{});
        }
    }

    /// Mistakes in the arguments as a whole.
    fn checkArguments(self: *Parser) Error!void {
        const start = self.at;
        // f(**a, *b)
        const positional = try self.gather(Expr, positionalArgument);
        if ((positional.len == 0 or self.accept(.@",")) and try self.matches(keywordArguments) != null and self.is(.@",")) {
            const comma = self.token();
            self.at += 1;
            if (self.is(.@"*") and try self.matches(starredArgument) != null and !self.is(.@"=")) {
                return self.failAt(comma, "iterable argument unpacking follows keyword argument unpacking", .{});
            }
        }
        // f(a for ..., b)
        self.at = start;
        const unparenthesized = "Generator expression must be parenthesized";
        if (try self.matches(expression)) |element| {
            if (try self.matches(comprehensions) != null and self.accept(.@",")) {
                if (self.is(.@")") or try self.matches(argumentList) != null) return self.failOn(element.*, unparenthesized, .{});
            }
        }
        self.at = start;
        try self.checkGenerator();
        // f(a, b=)
        if (try self.matches(argumentList) == null or !self.accept(.@",")) self.at = start;
        const last = self.token();
        if (self.is(.name) and self.peek(1) == .@"=" and (self.peek(2) == .@"," or self.peek(2) == .@")")) {
            return self.failAt(last, "expected argument value expression", .{});
        }
        // f(a, b for ...)
        self.at = start;
        const found = try self.matches(argumentList) orelse return;
        const end = self.at;
        if (try self.matches(comprehensions) != null and found.positional.len > 1) {
            return self.failOn(found.positional[found.positional.len - 1], unparenthesized, .{});
        }
        self.at = end;
        if (!self.accept(.@",")) return;
        const behind = self.at;
        if (try self.matches(expression)) |element| {
            if (try self.matches(comprehensions) != null) return self.failOn(element.*, unparenthesized, .{});
        }
        // f(a=b, c)
        self.at = behind;
        if (try self.matches(argumentList) == null) return;
        for (found.keywords) |keyword| {
            if (keyword.arg == null) return self.failLast("positional argument follows keyword argument unpacking", .{});
        }
        return self.failLast("positional argument follows keyword argument", .{});
    }

    /// Items with commas in between, as many as there are, for the second run.
    fn gather(self: *Parser, comptime T: type, comptime rule: fn (*Parser) Error!*const T) Error![]const T {
        var list: std.ArrayList(T) = .empty;
        while (try self.matches(rule)) |item| {
            try list.append(self.arena, item.*);
            if (!self.accept(.@",")) return list.items;
        }
        // The last comma is not one between two items.
        if (list.items.len != 0) self.at -= 1;
        return list.items;
    }

    fn startsComprehension(self: *Parser) bool {
        return self.is(.@"for") or self.is(.async);
    }

    fn comprehensions(self: *Parser) Error![]const ast.Comprehension {
        var list: std.ArrayList(ast.Comprehension) = .empty;
        while (self.startsComprehension()) {
            const next = if (self.second) try self.matches(comprehension) orelse break else try self.comprehension();
            try list.append(self.arena, next);
        }
        return if (list.items.len == 0) error.Syntax else list.items;
    }

    fn comprehension(self: *Parser) Error!ast.Comprehension {
        const is_async = self.accept(.async);
        try self.expect(.@"for");
        const variables = try self.loopTarget(true);
        try self.expect(.in);
        const iter = try self.disjunction();
        var conditions: std.ArrayList(Expr) = .empty;
        while (self.accept(.@"if")) try conditions.append(self.arena, (try self.following(disjunction) orelse break).*);
        return .{ .target = variables, .iter = iter, .ifs = conditions.items, .is_async = is_async };
    }

    fn atom(self: *Parser) Error!*const Expr {
        const start = self.token();
        const literal: ast.Literal = switch (self.peek(0)) {
            .name => {
                const id = try self.name();
                return self.expr(self.from(start), .{ .Name = .{ .id = id, .ctx = .Load } });
            },
            .True => .True,
            .False => .False,
            .None => .None,
            .@"..." => .Ellipsis,
            .number => number: {
                var message: []const u8 = undefined;
                break :number literals.number(self.arena, self.textOf(start), &message) catch |failure| switch (failure) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Invalid => return self.raise("SyntaxError", start.line, 0, "{s}", .{message}),
                };
            },
            .string, .fstring_start, .tstring_start => return if (self.second) self.remember(strings, .strings) else self.strings(),
            .@"(" => return self.parentheses(),
            .@"[" => return self.listDisplay(),
            .@"{" => return self.braces(),
            else => return error.Syntax,
        };
        self.at += 1;
        return self.expr(self.from(start), .{ .Constant = .{ .value = literal, .kind = null } });
    }

    /// A tuple, an expression in parentheses or a generator expression.
    fn parentheses(self: *Parser) Error!*const Expr {
        if (self.second) return self.checkedParentheses();
        const start = self.token();
        const first_index = self.at + 1;
        self.at = first_index;
        if (self.accept(.@")")) return self.expr(self.from(start), .{ .Tuple = .{ .elts = &.{}, .ctx = .Load } });
        if (self.is(.yield)) {
            const value = try self.yieldExpression();
            try self.expect(.@")");
            return value;
        }
        const star = self.is(.@"*");
        const first = try self.starNamedExpression();
        if (!self.is(.@",") and !(self.is(.@")") and !star)) {
            // Only in front of `for`, more than a `bitwise_or` can be starred.
            if (star and !self.startsComprehension()) self.at = first_index;
            const element = if (self.at == first_index) try self.starredArgument() else first;
            const generators = try self.comprehensions();
            try self.expect(.@")");
            return self.expr(self.from(start), .{ .GeneratorExp = .{ .elt = element, .generators = generators } });
        }
        if (self.accept(.@")")) return first;
        const elements = try self.moreElements(first, .@")");
        try self.expect(.@")");
        return self.expr(self.from(start), .{ .Tuple = .{ .elts = elements, .ctx = .Load } });
    }

    fn checkedParentheses(self: *Parser) Error!*const Expr {
        const first = self.at;
        if (try self.matches(generatorExpression)) |generator| return generator;
        if (try self.matches(tuple)) |found| return found;
        self.at += 1;
        const inner = if (self.is(.yield)) try self.matches(yieldExpression) else try self.matches(namedExpression);
        if (inner) |value| {
            if (self.accept(.@")")) return value;
        }
        if (self.diagnose) {
            self.at = first + 1;
            const place = self.token();
            if (self.is(.@"*") and try self.matches(starredArgument) != null and self.is(.@")")) {
                return self.failAt(place, "cannot use starred expression here", .{});
            }
            self.at = first + 1;
            if (self.accept(.@"**") and try self.matches(expression) != null and self.is(.@")")) {
                return self.failAt(place, "cannot use double starred expression here", .{});
            }
        }
        return error.Syntax;
    }

    fn tuple(self: *Parser) Error!*const Expr {
        const start = self.token();
        self.at += 1;
        const elements = try self.gather(Expr, listElement);
        const comma = elements.len != 0 and self.accept(.@",");
        try self.expect(.@")");
        if (elements.len == 1 and !comma) return error.Syntax;
        return self.expr(self.from(start), .{ .Tuple = .{ .elts = elements, .ctx = .Load } });
    }

    fn generatorExpression(self: *Parser) Error!*const Expr {
        const start = self.token();
        const first = self.at;
        self.at += 1;
        if (try self.matches(generatorElement)) |found| {
            if (try self.matches(comprehensions)) |generators| {
                if (self.accept(.@")")) return self.expr(self.from(start), .{ .GeneratorExp = .{ .elt = found, .generators = generators } });
            }
        }
        self.at = first;
        if (self.diagnose) try self.checkComprehension();
        return error.Syntax;
    }

    fn generatorElement(self: *Parser) Error!*const Expr {
        if (self.is(.@"*")) return self.starredArgument();
        if (self.is(.name) and self.peek(1) == .@":=") return self.assignmentExpression();
        const value = try self.expression();
        return if (self.is(.@":=")) error.Syntax else value;
    }

    /// An element of a tuple, a list or a set in the second run.
    fn listElement(self: *Parser) Error!*const Expr {
        if (self.diagnose) {
            const start = self.at;
            const stars = self.token();
            if (self.accept(.@"**") and try self.matches(bitwiseOr) != null) return self.failAt(stars, "cannot use dict unpacking here", .{});
            self.at = start;
            try self.checkUnpacking();
        }
        return self.starNamedExpression();
    }

    /// Mistakes in a comprehension, from its bracket on.
    fn checkComprehension(self: *Parser) Error!void {
        const start = self.at;
        const open = self.peek(0);
        defer self.at = start;
        self.at += 1;
        const stars = self.token();
        if (open != .@"{" and self.accept(.@"**")) {
            if (try self.matches(expression) == null or try self.matches(comprehensions) == null) return;
            return self.failAt(stars, "cannot use dict unpacking in {s}", .{if (open == .@"[") "list comprehension" else "generator expression"});
        }
        if (open == .@"(") return;
        const first = try self.matches(starNamedExpression) orelse return;
        if (!self.accept(.@",")) return;
        const rest = self.at;
        if ((try self.gather(Expr, starNamedExpression)).len != 0) {
            _ = self.accept(.@",");
            if (try self.matches(comprehensions) == null) self.at = rest;
        }
        if (self.at != rest or try self.matches(comprehensions) != null) {
            return self.failOn(first.*, "did you forget parentheses around the comprehension target?", .{});
        }
    }

    /// The rest of the elements in brackets, from the comma after the first one.
    fn moreElements(self: *Parser, first: *const Expr, end: Kind) Error![]const Expr {
        var list: std.ArrayList(Expr) = .empty;
        try list.append(self.arena, first.*);
        while (self.accept(.@",")) {
            if (self.is(end)) break;
            try list.append(self.arena, (try self.starNamedExpression()).*);
        }
        return list.items;
    }

    fn listDisplay(self: *Parser) Error!*const Expr {
        if (self.second) return self.checkedList();
        const start = self.token();
        self.at += 1;
        if (self.accept(.@"]")) return self.expr(self.from(start), .{ .List = .{ .elts = &.{}, .ctx = .Load } });
        const first = try self.starNamedExpression();
        if (self.startsComprehension()) {
            const generators = try self.comprehensions();
            try self.expect(.@"]");
            return self.expr(self.from(start), .{ .ListComp = .{ .elt = first, .generators = generators } });
        }
        const list = try self.moreElements(first, .@"]");
        try self.expect(.@"]");
        return self.expr(self.from(start), .{ .List = .{ .elts = list, .ctx = .Load } });
    }

    fn checkedList(self: *Parser) Error!*const Expr {
        const start = self.token();
        const first = self.at;
        self.at += 1;
        if (try self.matches(starNamedExpression)) |found| {
            if (try self.matches(comprehensions)) |generators| {
                if (self.accept(.@"]")) return self.expr(self.from(start), .{ .ListComp = .{ .elt = found, .generators = generators } });
            }
        }
        self.at = first;
        if (self.diagnose) try self.checkComprehension();
        self.at += 1;
        const list = try self.gather(Expr, listElement);
        if (list.len != 0) _ = self.accept(.@",");
        try self.expect(.@"]");
        return self.expr(self.from(start), .{ .List = .{ .elts = list, .ctx = .Load } });
    }

    /// A dictionary or a set, or a comprehension of one.
    fn braces(self: *Parser) Error!*const Expr {
        if (self.second) return self.checkedBraces();
        const start = self.token();
        self.at += 1;
        if (self.accept(.@"}")) return self.expr(self.from(start), .{ .Dict = .{ .keys = &.{}, .values = &.{} } });
        var keys: std.ArrayList(?*const Expr) = .empty;
        var values: std.ArrayList(Expr) = .empty;
        if (!self.is(.@"**")) {
            const named = self.is(.name) and self.peek(1) == .@":=";
            const first = try self.starNamedExpression();
            if (first.kind == .Starred or named or !self.is(.@":")) {
                if (self.startsComprehension()) {
                    const generators = try self.comprehensions();
                    try self.expect(.@"}");
                    return self.expr(self.from(start), .{ .SetComp = .{ .elt = first, .generators = generators } });
                }
                const list = try self.moreElements(first, .@"}");
                try self.expect(.@"}");
                return self.expr(self.from(start), .{ .Set = .{ .elts = list } });
            }
            self.at += 1;
            const value = try self.expression();
            if (self.startsComprehension()) {
                const generators = try self.comprehensions();
                try self.expect(.@"}");
                return self.expr(self.from(start), .{ .DictComp = .{ .key = first, .value = value, .generators = generators } });
            }
            try keys.append(self.arena, first);
            try values.append(self.arena, value.*);
            if (!self.accept(.@",") and !self.is(.@"}")) return error.Syntax;
        }
        while (!self.is(.@"}")) {
            const before = self.at;
            const pair = try self.dictionaryItem();
            if (!self.is(.@",") and !self.is(.@"}") and pair.key == null and keys.items.len == 0) {
                // Only in front of `for`, more than a `bitwise_or` can be unpacked.
                self.at = before + 1;
                const value = try self.expression();
                const generators = try self.comprehensions();
                try self.expect(.@"}");
                return self.expr(self.from(start), .{ .DictComp = .{ .key = value, .value = null, .generators = generators } });
            }
            try keys.append(self.arena, pair.key);
            try values.append(self.arena, pair.value.*);
            if (!self.accept(.@",")) break;
        }
        try self.expect(.@"}");
        return self.expr(self.from(start), .{ .Dict = .{ .keys = keys.items, .values = values.items } });
    }

    const Item = struct { key: ?*const Expr, value: *const Expr };

    /// `key: value` or `**value`.
    fn dictionaryItem(self: *Parser) Error!*const Item {
        if (self.accept(.@"**")) return self.create(Item{ .key = null, .value = try self.bitwiseOr() });
        const key = try self.expression();
        try self.expect(.@":");
        return self.create(Item{ .key = key, .value = try self.expression() });
    }

    fn checkedBraces(self: *Parser) Error!*const Expr {
        const start = self.token();
        const first = self.at;
        self.at += 1;
        const unpacked = self.accept(.@"**");
        const item: ?Item = if (unpacked)
            if (try self.matches(expression)) |value| .{ .key = value, .value = undefined } else null
        else if (try self.matches(dictionaryItem)) |item| item.* else null;
        if (item) |found| {
            if (try self.matches(comprehensions)) |generators| {
                if (self.accept(.@"}")) return self.expr(self.from(start), .{ .DictComp = .{
                    .key = found.key.?,
                    .value = if (unpacked) null else found.value,
                    .generators = generators,
                } });
            }
        }
        self.at = first + 1;
        if (try self.matches(starNamedExpression)) |found| {
            if (try self.matches(comprehensions)) |generators| {
                if (self.accept(.@"}")) return self.expr(self.from(start), .{ .SetComp = .{ .elt = found, .generators = generators } });
            }
        }
        self.at = first;
        if (self.diagnose) try self.checkComprehension();
        self.at += 1;
        const items = try self.gather(Item, dictionaryItem);
        const end = self.at;
        if (items.len != 0) _ = self.accept(.@",");
        if (self.accept(.@"}")) {
            const keys = try self.arena.alloc(?*const Expr, items.len);
            const values = try self.arena.alloc(Expr, items.len);
            for (keys, values, items) |*key, *value, pair| {
                key.* = pair.key;
                value.* = pair.value.*;
            }
            return self.expr(self.from(start), .{ .Dict = .{ .keys = keys, .values = values } });
        }
        if (self.diagnose) {
            self.at = first + 1;
            try self.checkItem(false);
            self.at = end;
            if (items.len != 0 and self.accept(.@",")) try self.checkItem(true);
            self.at = first + 1;
            try self.checkMissingValue();
        }
        self.at = first + 1;
        const list = try self.gather(Expr, listElement);
        if (list.len == 0) return error.Syntax;
        _ = self.accept(.@",");
        try self.expect(.@"}");
        return self.expr(self.from(start), .{ .Set = .{ .elts = list } });
    }

    /// Mistakes in an item of a dictionary. Only behind the first item it is
    /// clear that this is no set.
    fn checkItem(self: *Parser, dictionary: bool) Error!void {
        const start = self.at;
        const first = self.token();
        defer self.at = start;
        if (dictionary) {
            if (try self.matches(expression)) |key| {
                if (!self.is(.@":")) {
                    const end: ast.Position = .{ .lineno = key.position.end_lineno, .col_offset = key.position.end_col_offset, .end_lineno = 0, .end_col_offset = 0 };
                    return self.raise("SyntaxError", key.position.lineno, self.characters(end) -| 1, "':' expected after dictionary key", .{});
                }
                try self.checkValue();
                if (self.peek(1) == .@"}" or self.peek(1) == .@",") return self.failAt(self.token(), "expression expected after dictionary key and ':'", .{});
            }
            self.at = start;
        }
        if (self.is(.@"*") or self.is(.@"**")) {
            const double = self.accept(.@"**");
            if (double) {
                const inner = self.token();
                if (try self.matches(expression)) |value| {
                    if (value.kind == .IfExp and value.position.lineno == inner.line and value.position.col_offset == inner.column) {
                        return self.failAt(first, "invalid double starred expression. Did you forget to wrap the conditional expression in parentheses?", .{});
                    }
                }
                self.at = start;
            }
            self.at = start + 1;
            if (try self.matches(bitwiseOr) != null and self.accept(.@":") and try self.matches(expression) != null) {
                return self.failAt(first, "cannot use {s} in a dictionary key", .{if (double) "dict unpacking" else "a starred expression"});
            }
            return;
        }
        if (try self.matches(expression) != null and self.is(.@":")) try self.checkValue();
    }

    /// The first key of a dictionary with no value.
    fn checkMissingValue(self: *Parser) Error!void {
        if (try self.matches(expression) != null and self.is(.@":") and (self.peek(1) == .@"}" or self.peek(1) == .@",")) {
            return self.failAt(self.token(), "expression expected after dictionary key and ':'", .{});
        }
    }

    /// `:` and a value with stars.
    fn checkValue(self: *Parser) Error!void {
        const start = self.at;
        defer self.at = start;
        self.at += 1;
        const stars = self.token();
        if (!self.accept(.@"*") and !self.accept(.@"**")) return;
        if (try self.matches(bitwiseOr) == null) return;
        return self.failAt(stars, "cannot use {s} in a dictionary value", .{if (stars.kind == .@"*") "a starred expression" else "dict unpacking"});
    }

    // Strings.

    /// Text of a string, whose neighbours can be joined to it.
    const Text = struct { value: std.ArrayList(u8) = .empty, position: ast.Position = undefined, used: bool = false, kind: ?[]const u8 = null };

    /// Strings that follow each other are one.
    fn strings(self: *Parser) Error!*const Expr {
        const start = self.token();
        var formatted = false;
        var has_bytes = false;
        var has_text = false;
        var values: std.ArrayList(Expr) = .empty;
        var text: Text = .{};
        const template = self.is(.tstring_start);
        var last = start;
        while (true) {
            const token_ = self.token();
            const kind = self.peek(0);
            switch (kind) {
                .string, .fstring_start, .tstring_start => {},
                else => break,
            }
            if ((kind == .tstring_start) != template) {
                if (!self.diagnose) break;
                // The string has to be complete.
                if (kind != .string) {
                    var ignored: Text = .{};
                    try self.formattedString(&values, &ignored);
                }
                return self.failAt(last, "cannot mix t-string literals with string or bytes literals", .{});
            }
            last = token_;
            if (kind != .string) {
                formatted = true;
                has_text = true;
                try self.formattedString(&values, &text);
                continue;
            }
            const content = self.textOf(token_);
            const quote = std.mem.findAny(u8, content, "'\"").?;
            const is_bytes = std.mem.findAny(u8, content[0..quote], "bB") != null;
            if (is_bytes) has_bytes = true else has_text = true;
            const value = try self.stringValue(token_, content, quote, is_bytes);
            self.at += 1;
            if (!text.used and content[0] == 'u') text.kind = "u";
            try self.join(&text, value, self.from(token_));
        }
        if (has_bytes and has_text) return self.failLast("cannot mix bytes and nonbytes literals", .{});
        if (has_bytes) return self.expr(self.from(start), .{ .Constant = .{ .value = .{ .bytes = text.value.items }, .kind = null } });
        if (!formatted) return self.expr(self.from(start), .{ .Constant = .{ .value = .{ .str = text.value.items }, .kind = text.kind } });
        try self.flush(&values, &text);
        const position = self.from(start);
        return self.expr(position, if (template) .{ .TemplateStr = .{ .values = values.items } } else .{ .JoinedStr = .{ .values = values.items } });
    }

    fn join(self: *Parser, text: *Text, value: []const u8, position: ast.Position) Allocator.Error!void {
        text.position = if (text.used) between(text.position, position) else position;
        text.used = true;
        try text.value.appendSlice(self.arena, value);
    }

    /// Adds the text up to here as a constant, unless there is none.
    fn flush(self: *Parser, values: *std.ArrayList(Expr), text: *Text) Allocator.Error!void {
        if (text.value.items.len != 0) {
            try values.append(self.arena, .{ .position = text.position, .kind = .{ .Constant = .{ .value = .{ .str = text.value.items }, .kind = text.kind } } });
        }
        text.* = .{};
    }

    fn stringValue(self: *Parser, token_: Token, content: []const u8, quote: usize, is_bytes: bool) Error![]const u8 {
        const quotes: usize = if (content.len >= quote + 6 and content[quote + 1] == content[quote] and content[quote + 2] == content[quote]) 3 else 1;
        const inner = content[quote + quotes .. content.len - quotes];
        const raw = std.mem.findAny(u8, content[0..quote], "rR") != null;
        if (is_bytes) for (inner) |byte| {
            if (byte >= 0x80) return self.failAt(token_, "bytes can only contain ASCII literal characters", .{});
        };
        if (raw) return inner;
        var message: []const u8 = undefined;
        return (if (is_bytes) literals.bytes(self.arena, inner, &message) else literals.string(self.arena, &self.character_names, inner, &message)) catch |failure| switch (failure) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => return self.failAt(token_, "{s}", .{message}),
        };
    }

    /// One f-string or t-string.
    fn formattedString(self: *Parser, values: *std.ArrayList(Expr), text: *Text) Error!void {
        const start = self.token();
        const template = start.kind == .tstring_start;
        const raw = std.mem.findAny(u8, self.textOf(start), "rR") != null;
        self.at += 1;
        while (true) switch (self.peek(0)) {
            .fstring_middle, .tstring_middle => try self.middle(text, raw),
            .@"{" => try self.replacementField(values, text, template, false, raw),
            .fstring_end, .tstring_end => {
                self.at += 1;
                return;
            },
            else => return error.Syntax,
        };
    }

    fn middle(self: *Parser, text: *Text, raw: bool) Error!void {
        const token_ = self.token();
        self.at += 1;
        if (token_.start == token_.end) return;
        const content = self.textOf(token_);
        var message: []const u8 = undefined;
        const value = if (raw) content else literals.string(self.arena, &self.character_names, content, &message) catch |failure| switch (failure) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => return self.failAt(token_, "{s}", .{message}),
        };
        try self.join(text, value, self.from(token_));
    }

    fn replacementField(self: *Parser, values: *std.ArrayList(Expr), text: *Text, template: bool, in_spec: bool, raw: bool) Error!void {
        const prefix: u8 = if (template) 't' else 'f';
        const open = self.token();
        self.at += 1;
        if (self.diagnose) switch (self.peek(0)) {
            .@"=", .@"!", .@":", .@"}" => return self.failAt(self.token(), "{c}-string: valid expression required before '{s}'", .{ prefix, self.textOf(self.token()) }),
            else => {},
        };
        const value = if (self.second) try self.matches(annotatedValue) orelse {
            if (!self.diagnose) return error.Syntax;
            return self.failAt(self.token(), "{c}-string: expecting a valid expression after '{{'", .{prefix});
        } else try self.annotatedValue();
        const after = self.token();
        const debug = self.accept(.@"=");
        const debug_end = self.token();
        if (self.diagnose) switch (self.peek(0)) {
            .@"!", .@":", .@"}" => {},
            else => return self.failAt(self.token(), "{c}-string: expecting {s}'!', or ':', or '}}'", .{ prefix, if (debug) "" else "'=', or " }),
        };
        var conversion: ast.Conversion = .none;
        if (self.accept(.@"!")) {
            const letter = self.token();
            const mark = self.previous();
            if (!self.is(.name)) {
                if (!self.diagnose) return error.Syntax;
                return self.failAt(letter, "{c}-string: {s}", .{ prefix, if (self.is(.@":") or self.is(.@"}")) "missing conversion character" else "invalid conversion character" });
            }
            if (mark.end != letter.start) {
                return self.failAt(mark, "{c}-string: conversion type must come right after the exclamation mark", .{prefix});
            }
            const word = self.textOf(letter);
            conversion = if (std.mem.eql(u8, word, "s")) .str else if (std.mem.eql(u8, word, "r")) .repr else if (std.mem.eql(u8, word, "a")) .ascii else {
                return self.failAt(letter, "{c}-string: invalid conversion character '{s}': expected 's', 'r', or 'a'", .{ prefix, word });
            };
            self.at += 1;
            if (self.diagnose and !self.is(.@":") and !self.is(.@"}")) {
                return self.failAt(self.token(), "{c}-string: expecting ':' or '}}'", .{prefix});
            }
        }
        var specification: ?*const Expr = null;
        if (self.is(.@":")) {
            const colon_ = self.token();
            self.at += 1;
            var parts: std.ArrayList(Expr) = .empty;
            var part: Text = .{};
            while (true) switch (self.peek(0)) {
                .fstring_middle, .tstring_middle => try self.middle(&part, raw),
                .@"{" => try self.replacementField(&parts, &part, template, true, raw),
                else => break,
            };
            try self.flush(&parts, &part);
            specification = try self.expr(self.from(colon_), .{ .JoinedStr = .{ .values = parts.items } });
            if (self.diagnose and !self.is(.@"}")) {
                return self.failAt(self.token(), "{c}-string: expecting '}}', or format specs", .{prefix});
            }
        }
        const last = self.token();
        try self.expect(.@"}");
        if (debug) {
            // The source of the expression with the `=` is text in front of it.
            try self.join(text, try self.withoutComments(open.end, debug_end.start), .{
                .lineno = open.line,
                .col_offset = open.column + 1,
                .end_lineno = debug_end.line,
                .end_col_offset = debug_end.column,
            });
            if (conversion == .none and specification == null) conversion = .repr;
        }
        const position: ast.Position = .{ .lineno = open.line, .col_offset = open.column, .end_lineno = last.end_line, .end_col_offset = last.end_column };
        try self.flush(values, text);
        try values.append(self.arena, .{ .position = position, .kind = if (template and !in_spec) .{ .Interpolation = .{
            .value = value,
            .str = try self.withoutComments(open.end, after.start),
            .conversion = conversion,
            .format_spec = specification,
        } } else .{ .FormattedValue = .{ .value = value, .conversion = conversion, .format_spec = specification } } });
    }

    fn withoutComments(self: *Parser, start: u32, end: u32) Allocator.Error![]const u8 {
        var result: std.ArrayList(u8) = .empty;
        var at = start;
        for (self.tokens.comments) |comment| {
            if (comment.start < at or comment.start >= end) continue;
            try result.appendSlice(self.arena, self.text[at..comment.start]);
            at = comment.end;
        }
        try result.appendSlice(self.arena, self.text[at..end]);
        return result.items;
    }
};

/// What CPython's errors call an expression.
fn describe(item: Expr) []const u8 {
    return switch (item.kind) {
        .Attribute => "attribute",
        .Subscript => "subscript",
        .Starred => "starred",
        .Name => "name",
        .List => "list",
        .Tuple => "tuple",
        .Lambda => "lambda",
        .Call => "function call",
        .BoolOp, .BinOp, .UnaryOp => "expression",
        .GeneratorExp => "generator expression",
        .Yield, .YieldFrom => "yield expression",
        .Await => "await expression",
        .ListComp => "list comprehension",
        .SetComp => "set comprehension",
        .DictComp => "dict comprehension",
        .Dict => "dict literal",
        .Set => "set display",
        .JoinedStr, .FormattedValue => "f-string expression",
        .TemplateStr, .Interpolation => "t-string expression",
        .Constant => |constant| switch (constant.value) {
            .None => "None",
            .True => "True",
            .False => "False",
            .Ellipsis => "ellipsis",
            else => "literal",
        },
        .Compare => "comparison",
        .IfExp => "conditional expression",
        .NamedExpr => "named expression",
        .Slice => unreachable,
    };
}

fn tooDeepFailure(line: u32, column: u32) ast.Failure {
    return .{ .type = "zpython", .message = std.fmt.comptimePrint("the code nests more than {d} levels deep", .{max_depth}), .line = line, .column = column };
}

/// The place of the last node with a position in front of the first one that is
/// too deep. Calls and operators in a row make a tree deep without nesting in
/// the source, so only the tree shows it.
fn tooDeep(module: ast.Module) ?ast.Position {
    var walk: DepthWalk = .{};
    walk.node(ast.Module, &module) catch return walk.last;
    return null;
}

const DepthWalk = struct {
    depth: u32 = 0,
    last: ast.Position = std.mem.zeroes(ast.Position),

    fn node(self: *DepthWalk, comptime T: type, item: *const T) error{TooDeep}!void {
        if (self.depth == max_depth) return error.TooDeep;
        self.depth += 1;
        defer self.depth -= 1;
        if (@hasField(T, "position")) self.last = item.position;
        if (!@hasField(T, "kind")) return self.fields(T, item);
        switch (item.kind) {
            inline else => |*class| try self.fields(@TypeOf(class.*), class),
        }
    }

    fn fields(self: *DepthWalk, comptime T: type, item: *const T) error{TooDeep}!void {
        const info = @typeInfo(T).@"struct";
        inline for (info.field_names, info.field_types) |name, Field| {
            const field = @field(item, name);
            switch (@typeInfo(Field)) {
                .pointer => |pointer| if (pointer.size == .one) {
                    try self.node(pointer.child, field);
                } else if (@typeInfo(pointer.child) == .@"struct") {
                    for (field) |*element| try self.node(pointer.child, element);
                } else if (pointer.child == ?*const Expr) {
                    for (field) |element| try self.node(Expr, element orelse continue);
                },
                .optional => |optional| if (optional.child == *const Expr or optional.child == *const ast.Arg or optional.child == *const Pattern) {
                    if (field) |present| try self.node(@typeInfo(optional.child).pointer.child, present);
                },
                else => {},
            }
        }
    }
};

fn expectTree(expected: []const u8, text: []const u8) !void {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    var out: std.Io.Writer.Allocating = .init(memory.allocator());
    try ast_dump.dump(memory.allocator(), (try parse(memory.allocator(), text)).module, &out.writer);
    try std.testing.expectEqualStrings(expected, out.written());
}

fn expectMistake(line: u32, column: u32, message: []const u8, text: []const u8) !void {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const failure = (try parse(memory.allocator(), text)).failure;
    try std.testing.expectEqualStrings(message, failure.message);
    try std.testing.expectEqual([2]u32{ line, column }, .{ failure.line, failure.column });
}

// test/parser.py compares with CPython. These are for a quick look without it.
test "a tree has the positions of the source" {
    try expectTree("Module()", "");
    try expectTree(
        "Module(body=[Assign(targets=[Name(id='a', ctx=Store(), lineno=1, col_offset=0, end_lineno=1, end_col_offset=1)], " ++
            "value=BinOp(left=Name(id='b', lineno=1, col_offset=4, end_lineno=1, end_col_offset=5), op=Add(), " ++
            "right=Constant(value=1, lineno=2, col_offset=2, end_lineno=2, end_col_offset=3), " ++
            "lineno=1, col_offset=4, end_lineno=2, end_col_offset=3), lineno=1, col_offset=0, end_lineno=2, end_col_offset=3)])",
        "a = b + \\\n  1",
    );
}

test "mistakes" {
    try expectMistake(1, 5, "invalid syntax", "a = ;");
    try expectMistake(2, 6, "invalid syntax. Perhaps you forgot a comma?", "a\nb = [c d]");
    try expectMistake(1, 5, "'(' was never closed", "a = (b\nc = 1");
    try expectMistake(2, 1, "expected an indented block after 'if' statement on line 1", "if a:\nb");
    try expectMistake(1, 1, "illegal target for annotation", "(a).b: c");
}

test "nesting that is too deep is a mistake" {
    try expectMistake(1, 1001, "the code nests more than 1000 levels deep", &@as([5000]u8, @splat('-')));
}
