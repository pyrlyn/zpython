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

/// How deep a tree may be, with the module as the first level. Every later
/// pass can recurse over it.
pub const max_depth = 1000;

/// Parses the bytes of a file. The result refers to memory of `arena`.
pub fn parse(arena: Allocator, file: []const u8) Allocator.Error!ast.Result {
    const decoded = switch (try source.decode(arena, file)) {
        .source => |decoded| decoded,
        .failure => |failure| return .{ .failure = failure },
    };
    const tokens = switch (try tokenizer.tokenize(arena, decoded.text, decoded.invalid)) {
        .tokens => |tokens| tokens,
        .failure => |failure| return .{ .failure = failure },
    };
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
    /// Set in the second run.
    diagnose: bool = false,
    /// Set as soon as the error is known. Nothing may try an alternative then.
    failure: ?ast.Failure = null,
    /// Nested constructs around the current place that the tokenizer does not limit.
    depth: u32 = 0,

    fn run(self: *Parser) Allocator.Error!ast.Result {
        if (self.module()) |module_| {
            if (tooDeep(module_)) |position| {
                return .{ .failure = tooDeepFailure(position.lineno, self.characters(position)) };
            }
            return .{ .module = module_ };
        } else |failure| switch (failure) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Syntax => {},
        }
        const last = self.furthest;
        if (self.failure == null) {
            self.at = 0;
            self.depth = 0;
            self.diagnose = true;
            _ = self.module() catch |failure| switch (failure) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Syntax => {},
            };
        }
        return .{ .failure = self.failure orelse self.generic(last) };
    }

    /// The error if no check knows a better one.
    fn generic(self: *Parser, last: u32) ast.Failure {
        const list = self.tokens.list;
        if (self.tokens.unclosed) |open| {
            // The rest of the file is inside of the bracket, so it is the
            // mistake unless the parser failed in front of it.
            if (last >= list.len or list[last].line > open.line) return self.unclosed(open);
        }
        const token_ = list[last];
        return switch (token_.kind) {
            .indent => .{ .type = "IndentationError", .message = "unexpected indent", .line = token_.line, .column = 1 },
            .dedent => .{ .type = "IndentationError", .message = "unexpected unindent", .line = token_.line, .column = 1 },
            else => .{ .type = "SyntaxError", .message = "invalid syntax", .line = token_.line, .column = self.columnOf(token_) },
        };
    }

    fn unclosed(self: *Parser, open: tokenizer.Open) ast.Failure {
        const start = if (std.mem.findScalarLast(u8, self.text[0..open.start], '\n')) |newline| newline + 1 else 0;
        return .{
            .type = "SyntaxError",
            .message = switch (open.character) {
                '(' => "'(' was never closed",
                '[' => "'[' was never closed",
                else => "'{' was never closed",
            },
            .line = open.line,
            .column = tokenizer.countCharacters(self.text[start..open.start]) + 1,
        };
    }

    // The tokens.

    fn peek(self: *Parser, distance: u32) Kind {
        const index = self.at + distance;
        self.furthest = @max(self.furthest, index);
        // Without an `end` the source ends inside of brackets.
        return if (index < self.tokens.list.len) self.tokens.list[index].kind else .end;
    }

    fn is(self: *Parser, kind: Kind) bool {
        return self.peek(0) == kind;
    }

    fn token(self: *Parser) Token {
        return self.tokens.list[@min(self.at, self.tokens.list.len - 1)];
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
        self.failure = .{ .type = class, .message = try std.fmt.allocPrint(self.arena, message, arguments), .line = line, .column = column };
        // A bracket that nothing closes comes first if the parser is behind it.
        if (self.tokens.unclosed) |open| {
            const seen = self.tokens.list[@min(self.furthest, self.tokens.list.len - 1)];
            if (seen.line > open.line) self.failure = self.unclosed(open);
        }
        return error.Syntax;
    }

    fn failAt(self: *Parser, place: Token, comptime message: []const u8, arguments: anytype) Error {
        return self.raise("SyntaxError", place.line, self.columnOf(place), message, arguments);
    }

    fn failOn(self: *Parser, item: Expr, comptime message: []const u8, arguments: anytype) Error {
        return self.raise("SyntaxError", item.position.lineno, self.characters(item.position), message, arguments);
    }

    /// Runs `rule` in the second run to see whether it matches. Its own
    /// mistakes do not count.
    fn matches(self: *Parser, comptime rule: anytype) Error!?@typeInfo(@TypeOf(rule(self))).error_union.payload {
        const start = self.at;
        const diagnose = self.diagnose;
        self.diagnose = false;
        defer self.diagnose = diagnose;
        return rule(self) catch |failure| switch (failure) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Syntax => {
                if (self.failure != null) return failure;
                self.at = start;
                return null;
            },
        };
    }

    // Nesting.

    fn enter(self: *Parser) Error!void {
        self.depth += 1;
        if (self.depth > max_depth) {
            const place = self.token();
            self.failure = tooDeepFailure(place.line, self.columnOf(place));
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
        // The end inside of brackets is none.
        if (self.tokens.unclosed != null) return error.Syntax;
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
                    if (try self.matchStatement()) |match| return body.append(self.arena, .{ .position = self.blockPosition(start, match.cases[match.cases.len - 1].body), .kind = .{ .Match = match } });
                }
                return self.simpleStatements(body);
            },
        };
        try body.append(self.arena, .{ .position = self.compoundPosition(start, kind), .kind = kind });
    }

    /// A compound statement ends with its last block and not with the
    /// dedent behind it.
    fn blockPosition(_: *Parser, start: Token, body: []const Stmt) ast.Position {
        const end = body[body.len - 1].position;
        return .{ .lineno = start.line, .col_offset = start.column, .end_lineno = end.end_lineno, .end_col_offset = end.end_col_offset };
    }

    fn compoundPosition(self: *Parser, start: Token, kind: Stmt.Kind) ast.Position {
        return self.blockPosition(start, switch (kind) {
            .If => |s| if (s.@"orelse".len != 0) s.@"orelse" else s.body,
            .While => |s| if (s.@"orelse".len != 0) s.@"orelse" else s.body,
            .For, .AsyncFor => |s| if (s.@"orelse".len != 0) s.@"orelse" else s.body,
            .With, .AsyncWith => |s| s.body,
            .Try, .TryStar => |s| if (s.finalbody.len != 0)
                s.finalbody
            else if (s.@"orelse".len != 0)
                s.@"orelse"
            else if (s.handlers.len != 0) s.handlers[s.handlers.len - 1].body else s.body,
            else => unreachable,
        });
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
            .@"return" => {
                self.at += 1;
                return .{ .Return = .{ .value = if (self.startsExpression()) try self.starExpressions() else null } };
            },
            .import, .from => return self.importStatement(false),
            .raise => {
                self.at += 1;
                if (!self.startsExpression()) return .{ .Raise = .{ .exc = null, .cause = null } };
                const raised = try self.expression();
                return .{ .Raise = .{ .exc = raised, .cause = if (self.accept(.from)) try self.expression() else null } };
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
        const start = self.at;
        const result = try self.expression();
        if (self.diagnose) try self.checkAssignment(start, result.*);
        return result;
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
        const start = self.token();
        const all = try self.starExpressions();
        if (!self.is(.@";") and !self.is(.newline)) return error.Syntax;
        // Parentheses make it one target.
        if (all.kind == .Tuple and !(start.kind == .@"(" and samePlace(all.position, self.from(start)) and self.closes(start))) {
            const targets = try self.arena.alloc(Expr, all.kind.Tuple.elts.len);
            for (targets, all.kind.Tuple.elts) |*target, item| target.* = try self.asTarget(item, .Del);
            return .{ .Delete = .{ .targets = targets } };
        }
        return .{ .Delete = .{ .targets = try self.arena.dupe(Expr, &.{try self.asTarget(all.*, .Del)}) } };
    }

    /// Whether the bracket at `open` closes with the previous token.
    fn closes(self: *Parser, open: Token) bool {
        var index = self.at - 1;
        if (self.tokens.list[index].kind != .@")") return false;
        while (self.tokens.list[index].start > open.start) {
            index -= 1;
            // Something in between is outside of it.
            if (self.tokens.list[index].level < open.level) return false;
        }
        return true;
    }

    fn samePlace(a: ast.Position, b: ast.Position) bool {
        return a.lineno == b.lineno and a.col_offset == b.col_offset and a.end_lineno == b.end_lineno and a.end_col_offset == b.end_col_offset;
    }

    fn importStatement(self: *Parser, lazy: bool) Error!Stmt.Kind {
        if (self.accept(.import)) {
            if (self.diagnose and self.is(.newline)) {
                return self.failAt(self.token(), "Expected one or more names after 'import'", .{});
            }
            var list: std.ArrayList(ast.Alias) = .empty;
            while (true) {
                const start = self.token();
                const path = try self.dottedName();
                const as = try self.alias(false);
                try list.append(self.arena, .{ .position = self.from(start), .name = path, .asname = as });
                if (!self.accept(.@",")) break;
            }
            if (self.diagnose and self.is(.from) and self.peek(1) == .name) {
                return self.failAt(self.token(), "Did you mean to use 'from ... import ...' instead?", .{});
            }
            return .{ .Import = .{ .names = list.items, .is_lazy = lazy } };
        }
        try self.expect(.from);
        var level: u32 = 0;
        while (true) {
            if (self.accept(.@".")) level += 1 else if (self.accept(.@"...")) level += 3 else break;
        }
        const path = if (level == 0 or !self.is(.import)) try self.dottedName() else null;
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
                try list.append(self.arena, .{ .position = self.from(first), .name = imported, .asname = as });
                if (!self.accept(.@",")) break;
                if (parenthesized and self.is(.@")")) break;
                if (self.diagnose and !parenthesized and self.is(.newline)) {
                    return self.failAt(self.token(), "trailing comma not allowed without surrounding parentheses", .{});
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
        const start = self.token();
        const start_index = self.at;
        const first = if (self.is(.yield)) try self.yieldExpression() else try self.starExpressions();
        switch (self.peek(0)) {
            .@":" => {
                const parenthesized = start.kind == .@"(" and first.position.col_offset != start.column or first.position.lineno != start.line;
                const simple = first.kind == .Name and !parenthesized;
                switch (first.kind) {
                    .Name, .Attribute, .Subscript => {},
                    else => {
                        if (!self.diagnose) return error.Syntax;
                        self.at += 1;
                        if (try self.matches(expression) == null) return error.Syntax;
                        return switch (first.kind) {
                            .List, .Tuple => self.failOn(first.*, "only single target (not {s}) can be annotated", .{describe(first.*)}),
                            else => self.failOn(first.*, "illegal target for annotation", .{}),
                        };
                    },
                }
                self.at += 1;
                const annotation = try self.expression();
                return .{ .AnnAssign = .{
                    .target = try self.create(try self.asTarget(first.*, .Store)),
                    .annotation = annotation,
                    .value = if (self.accept(.@"=")) try self.annotatedValue() else null,
                    .simple = simple,
                } };
            },
            .@"=" => {
                var targets: std.ArrayList(Expr) = .empty;
                var value = first;
                while (self.is(.@"=")) {
                    if (self.diagnose) try self.checkAssignment(start_index, value.*);
                    if (value.kind == .Yield or value.kind == .YieldFrom) {
                        if (!self.diagnose) return error.Syntax;
                        return self.failOn(value.*, "assignment to yield expression not possible", .{});
                    }
                    try targets.append(self.arena, try self.asTarget(value.*, .Store));
                    self.at += 1;
                    value = try self.annotatedValue();
                }
                return .{ .Assign = .{ .targets = targets.items, .value = value } };
            },
            else => |kind| if (augmented(kind)) |operator| {
                switch (first.kind) {
                    .Name, .Attribute, .Subscript => {},
                    else => {
                        if (!self.diagnose) return error.Syntax;
                        self.at += 1;
                        if (try self.matches(annotatedValue) == null) return error.Syntax;
                        return self.failOn(first.*, "'{s}' is an illegal expression for augmented assignment", .{describe(first.*)});
                    },
                }
                self.at += 1;
                return .{ .AugAssign = .{ .target = try self.create(try self.asTarget(first.*, .Store)), .op = operator, .value = try self.annotatedValue() } };
            },
        }
        return .{ .Expr = .{ .value = first } };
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

    /// A single `=` where `==` was meant, after `value`, which starts at `start`.
    fn checkAssignment(self: *Parser, start: u32, value: Expr) Error!void {
        if (!self.is(.@"=")) return;
        const before = self.at;
        defer self.at = before;
        self.at += 1;
        if (try self.matches(bitwiseOr) == null) return;
        if (self.is(.@"=") or self.is(.@":=")) return;
        _ = start;
        switch (value.kind) {
            .Name, .List, .Tuple, .GeneratorExp, .Attribute, .Subscript, .Starred, .Yield, .YieldFrom => return,
            .Constant => |constant| switch (constant.value) {
                .None, .True, .False => return,
                else => {},
            },
            // Only what `bitwise_or` covers.
            .Compare, .BoolOp, .Lambda, .IfExp, .NamedExpr => return,
            .UnaryOp => |unary| if (unary.op == .Not) return,
            else => {},
        }
        return self.failOn(value, "cannot assign to {s} here. Maybe you meant '==' instead of '='?", .{describe(value)});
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
                if (context == .Del) return self.invalidTarget(item, context);
                node.ctx = context;
                node.value = try self.create(try self.asTarget(node.value.*, context));
            },
            .List, .Tuple => |*node| {
                node.ctx = context;
                const elements = try self.arena.alloc(Expr, node.elts.len);
                for (elements, node.elts) |*element, old| element.* = try self.asTarget(old, context);
                node.elts = elements;
            },
            else => return self.invalidTarget(item, context),
        }
        return result;
    }

    fn invalidTarget(self: *Parser, item: Expr, context: ast.Context) Error {
        if (!self.diagnose) return error.Syntax;
        return self.failOn(item, "cannot {s} {s}", .{ if (context == .Del) "delete" else "assign to", describe(item) });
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
            const place = self.token();
            return self.raise("IndentationError", place.line, self.columnOf(place), "expected an indented block after " ++ after ++ " on line {d}", .{line});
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
        if (self.diagnose and self.is(.newline)) return self.failAt(self.token(), "expected ':'", .{});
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
        var index = parts.items.len;
        while (true) {
            index -= 1;
            const part = parts.items[index];
            const kind: Stmt.Kind = .{ .If = .{ .@"test" = part.condition, .body = part.body, .@"orelse" = rest } };
            if (index == 0) return kind;
            rest = try self.arena.dupe(Stmt, &.{.{ .position = self.compoundPosition(part.start, kind), .kind = kind }});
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
        const variables = try self.loopTarget();
        try self.expect(.in);
        const iter = try self.starExpressions();
        try self.forcedColon();
        const body = try self.block("'for' statement", line);
        return .{ .target = variables, .iter = iter, .body = body, .@"orelse" = try self.elseBlock() };
    }

    /// The variables of a loop or a comprehension, in front of `in`.
    fn loopTarget(self: *Parser) Error!*const Expr {
        const start = self.token();
        var list: std.ArrayList(Expr) = .empty;
        var comma = false;
        while (true) {
            const first = self.token();
            if (self.accept(.@"*")) {
                const value = try self.bitwiseOr();
                try list.append(self.arena, .{ .position = self.from(first), .kind = .{ .Starred = .{ .value = value, .ctx = .Load } } });
            } else try list.append(self.arena, (try self.bitwiseOr()).*);
            comma = self.accept(.@",");
            if (!comma or !self.startsExpression()) break;
        }
        const all: Expr = if (comma or list.items.len > 1)
            .{ .position = self.from(start), .kind = .{ .Tuple = .{ .elts = list.items, .ctx = .Load } } }
        else
            list.items[0];
        if (!self.is(.in)) {
            if (!self.diagnose) return error.Syntax;
            for (list.items) |item| {
                if (item.kind == .Starred) return error.Syntax;
            }
            return self.failAt(self.token(), "'in' expected after for-loop variables", .{});
        }
        return self.create(try self.asTarget(all, .Store));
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
                const start = self.token();
                const bound = if (self.is(.@"*")) try self.starExpression() else try self.expression();
                _ = start;
                if (!self.is(.@",") and !self.is(.@")") and !self.is(.@":")) return error.Syntax;
                variables = try self.create(try self.asTarget(bound.*, .Store));
            }
            try list.append(self.arena, .{ .context_expr = context, .optional_vars = variables });
            if (!self.accept(.@",")) break;
            if (parenthesized and self.is(.@")")) break;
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
            return self.failAt(self.token(), "expected 'except' or 'finally' block", .{});
        }
        const node: Stmt.Try = .{ .body = body, .handlers = handlers.items, .@"orelse" = otherwise, .finalbody = final };
        return if (star) .{ .TryStar = node } else .{ .Try = node };
    }

    fn exceptHandler(self: *Parser, start: Token, star: bool) Error!ast.ExceptHandler {
        var class: ?*const Expr = null;
        var bound: ?[]const u8 = null;
        if (star and self.diagnose and (self.is(.newline) or self.is(.@":"))) {
            return self.failAt(self.token(), "expected one or more exception types", .{});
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
        return .{ .position = self.blockPosition(start, body), .type = class, .name = bound, .body = body };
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
        const type_params = try self.typeParameters();
        if (!self.accept(.@"(")) return self.failAt(self.token(), "expected '('", .{});
        const parameters_ = try self.functionParameters(.@")");
        try self.expect(.@")");
        const returns = if (self.accept(.@"->")) try self.expression() else null;
        try self.forcedColon();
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
            .position = self.blockPosition(start, body),
            .kind = if (is_async) .{ .AsyncFunctionDef = node } else .{ .FunctionDef = node },
        };
    }

    fn classDefinition(self: *Parser, start: Token, decorators: []const Expr) Error!Stmt {
        const class = try self.name();
        const type_params = try self.typeParameters();
        var arguments_: Arguments = .{};
        if (self.accept(.@"(")) {
            arguments_ = try self.callArguments();
            try self.expect(.@")");
        }
        try self.colon();
        const body = try self.block("class definition", start.line);
        return .{ .position = self.blockPosition(start, body), .kind = .{ .ClassDef = .{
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
                        return self.failAt(start, "at least one argument must precede /", .{});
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
                        return self.failAt(start, "* argument may appear only once", .{});
                    }
                    star = true;
                    if (self.is(.@",")) {
                        if (self.peek(1) == end or self.peek(1) == .@"**") {
                            if (!self.diagnose) return error.Syntax;
                            return self.failAt(start, "named arguments must follow bare *", .{});
                        }
                    } else if (self.is(end)) {
                        if (!self.diagnose) return error.Syntax;
                        return self.failAt(start, "named arguments must follow bare *", .{});
                    } else {
                        vararg = try self.create(try self.functionParameter(lambda, true));
                        if (self.diagnose and self.is(.@"=")) return self.failAt(self.token(), "var-positional argument cannot have default value", .{});
                    }
                },
                .@"**" => {
                    self.at += 1;
                    kwarg = try self.create(try self.functionParameter(lambda, false));
                    if (self.diagnose) {
                        if (self.is(.@"=")) return self.failAt(self.token(), "var-keyword argument cannot have default value", .{});
                        if (self.is(.@",")) switch (self.peek(1)) {
                            .name, .@"*", .@"**", .@"/" => {
                                self.at += 1;
                                return self.failAt(self.token(), "arguments cannot follow var-keyword argument", .{});
                            },
                            else => {},
                        };
                    }
                    _ = self.accept(.@",");
                    if (!self.is(end)) return error.Syntax;
                    break;
                },
                else => {
                    if (self.diagnose and self.is(.@"(")) try self.parenthesizedParameters(what);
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
                            if (!self.diagnose) return error.Syntax;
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
    fn parenthesizedParameters(self: *Parser, comptime what: []const u8) Error!void {
        const start = self.at;
        const open = self.token();
        self.at += 1;
        while (self.accept(.name)) {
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
                return self.failAt(self.token(), "expected ':'", .{});
            }
            self.at = start;
            return null;
        }
        self.at += 2;
        if (!self.accept(.indent)) {
            if (!self.diagnose) return error.Syntax;
            const place = self.token();
            return self.raise("IndentationError", place.line, self.columnOf(place), "expected an indented block after 'match' statement on line {d}", .{line});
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
            .number, .@"-", .string, .fstring_start, .tstring_start => {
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
        if (!self.is(.number) and !self.is(.@"-")) return self.strings();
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
        const negative = self.accept(.@"-");
        if (!self.is(.number)) return error.Syntax;
        const number = try self.atom();
        return if (negative) self.expr(self.from(start), .{ .UnaryOp = .{ .op = .USub, .operand = number } }) else number;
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
                .number, .@"-", .string, .fstring_start, .tstring_start => try self.literalPattern(),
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
            else => false,
        };
    }

    /// Expressions with commas make a tuple.
    fn starExpressions(self: *Parser) Error!*const Expr {
        return self.sequence(starExpression);
    }

    fn sequence(self: *Parser, comptime element: fn (*Parser) Error!*const Expr) Error!*const Expr {
        const start = self.token();
        const first = try element(self);
        if (!self.is(.@",")) return first;
        var list: std.ArrayList(Expr) = .empty;
        try list.append(self.arena, first.*);
        while (self.accept(.@",")) {
            if (!self.startsExpression() or self.is(.yield)) break;
            try list.append(self.arena, (try element(self)).*);
        }
        return self.expr(self.from(start), .{ .Tuple = .{ .elts = list.items, .ctx = .Load } });
    }

    fn starExpression(self: *Parser) Error!*const Expr {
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
        const start = self.token();
        if (self.is(.name) and self.peek(1) == .@":=") return self.assignmentExpression();
        const first = self.at;
        const result = try self.expression();
        if (self.is(.@":=")) {
            if (!self.diagnose) return error.Syntax;
            self.at += 1;
            if (try self.matches(expression) == null) return error.Syntax;
            return self.failAt(start, "cannot use assignment expressions with {s}", .{describe(result.*)});
        }
        if (self.diagnose and self.is(.@"=")) {
            if (result.kind == .Name and self.at == first + 1) {
                const before = self.at;
                self.at += 1;
                if (try self.matches(bitwiseOr) != null and !self.is(.@"=") and !self.is(.@":=")) {
                    return self.failAt(start, "invalid syntax. Maybe you meant '==' or ':=' instead of '='?", .{});
                }
                self.at = before;
            } else try self.checkAssignment(first, result.*);
        }
        return result;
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
        try self.enter();
        defer self.leave();
        const start = self.token();
        if (self.is(.lambda)) return self.lambda_();
        if (self.diagnose) try self.checkExpression();
        const body = try self.disjunction();
        if (!self.accept(.@"if")) return body;
        const condition = try self.disjunction();
        try self.expect(.@"else");
        const otherwise = try self.expression();
        return self.expr(self.from(start), .{ .IfExp = .{ .@"test" = condition, .body = body, .@"orelse" = otherwise } });
    }

    /// Mistakes that only show in what follows an expression.
    fn checkExpression(self: *Parser) Error!void {
        const start = self.at;
        const first = self.token();
        defer if (self.failure == null) {
            self.at = start;
        };
        const soft = self.is(.name) and (self.peek(1) == .string or self.isSoftKeyword());
        switch (self.peek(0)) {
            .pass, .@"break", .@"continue" => {
                self.at += 1;
                if (!self.accept(.@"if")) return;
                if (try self.matches(disjunction) == null or !self.accept(.@"else")) return;
                if (try self.matches(simpleStatement) == null) return;
                return self.failAt(first, "expected expression before 'if', but statement is given", .{});
            },
            else => {},
        }
        const body = self.disjunction() catch |failure| {
            if (failure != error.Syntax or self.failure != null) return failure;
            return;
        };
        const after = self.at;
        if (!soft and self.startsExpression()) {
            if (try self.matches(expression) != null) {
                if (isLegacy(body.*)) {
                    // Handled below.
                } else if (self.previous().level != 0) {
                    return self.failOn(body.*, "invalid syntax. Perhaps you forgot a comma?", .{});
                }
            }
            self.at = after;
        }
        if (first.kind == .name and self.tokens.list[start + 1].kind != .@"(") {
            const word = self.textOf(first);
            if (std.mem.eql(u8, word, "print") or std.mem.eql(u8, word, "exec")) {
                self.at = start + 1;
                if (self.startsExpression() and try self.matches(starExpressions) != null) {
                    return self.failAt(first, "Missing parentheses in call to '{s}'. Did you mean {s}(...)?", .{ word, word });
                }
                self.at = after;
            }
        }
        if (!self.accept(.@"if")) return;
        if (try self.matches(disjunction) == null) return;
        if (!self.is(.@"else")) {
            if (self.is(.@":")) return;
            return self.failOn(body.*, "expected 'else' after 'if' expression", .{});
        }
        self.at += 1;
        if (try self.matches(expression) == null) {
            return self.failOn(body.*, "expected expression after 'else', but statement is given", .{});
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
        return self.booleans(.@"or", .Or, conjunction);
    }

    fn conjunction(self: *Parser) Error!*const Expr {
        return self.booleans(.@"and", .And, inversion);
    }

    fn booleans(self: *Parser, keyword: Kind, operator: ast.BoolOperator, comptime operand: fn (*Parser) Error!*const Expr) Error!*const Expr {
        const start = self.token();
        const first = try operand(self);
        if (!self.is(keyword)) return first;
        var list: std.ArrayList(Expr) = .empty;
        try list.append(self.arena, first.*);
        while (self.accept(keyword)) try list.append(self.arena, (try operand(self)).*);
        return self.expr(self.from(start), .{ .BoolOp = .{ .op = operator, .values = list.items } });
    }

    fn inversion(self: *Parser) Error!*const Expr {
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
            self.at += if (operator == .IsNot or operator == .NotIn) 2 else 1;
            try operators.append(self.arena, operator);
            try comparators.append(self.arena, (try self.bitwiseOr()).*);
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
            const right = try self.binary(found.precedence);
            left = try self.expr(self.from(start), .{ .BinOp = .{ .left = left, .op = found.operator, .right = right } });
        }
        return left;
    }

    fn factor(self: *Parser) Error!*const Expr {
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
        const base = if (self.accept(.await)) base: {
            const value = try self.primary();
            break :base try self.expr(self.from(start), .{ .Await = .{ .value = value } });
        } else try self.primary();
        if (!self.accept(.@"**")) return base;
        try self.enter();
        defer self.leave();
        const exponent = try self.factor();
        return self.expr(self.from(start), .{ .BinOp = .{ .left = base, .op = .Pow, .right = exponent } });
    }

    fn primary(self: *Parser) Error!*const Expr {
        const start = self.token();
        var value = try self.atom();
        while (true) switch (self.peek(0)) {
            .@"." => {
                self.at += 1;
                const attribute = try self.name();
                value = try self.expr(self.from(start), .{ .Attribute = .{ .value = value, .attr = attribute, .ctx = .Load } });
            },
            .@"(" => {
                self.at += 1;
                const arguments_ = try self.callArguments();
                try self.expect(.@")");
                value = try self.expr(self.from(start), .{ .Call = .{ .func = value, .args = arguments_.positional, .keywords = arguments_.keywords } });
            },
            .@"[" => {
                self.at += 1;
                const index = try self.slices();
                try self.expect(.@"]");
                value = try self.expr(self.from(start), .{ .Subscript = .{ .value = value, .slice = index, .ctx = .Load } });
            },
            else => return value,
        };
    }

    fn slices(self: *Parser) Error!*const Expr {
        const start = self.token();
        const first = try self.slice();
        if (!self.is(.@",") and first.kind != .Starred) return first;
        var list: std.ArrayList(Expr) = .empty;
        try list.append(self.arena, first.*);
        while (self.accept(.@",")) {
            if (self.is(.@"]")) break;
            try list.append(self.arena, (try self.slice()).*);
        }
        return self.expr(self.from(start), .{ .Tuple = .{ .elts = list.items, .ctx = .Load } });
    }

    fn slice(self: *Parser) Error!*const Expr {
        if (try self.starred(expression)) |item| return item;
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

    /// The arguments of a call or a class, up to the parenthesis.
    fn callArguments(self: *Parser) Error!Arguments {
        const open = self.previous();
        var positional: std.ArrayList(Expr) = .empty;
        var keywords: std.ArrayList(ast.Keyword) = .empty;
        var unpacked = false;
        while (!self.is(.@")")) {
            const start = self.token();
            if (self.accept(.@"**")) {
                const value = try self.expression();
                if (self.diagnose and self.is(.@"=")) {
                    self.at += 1;
                    if (try self.matches(expression) != null) {
                        return self.failAt(start, "cannot assign to keyword argument unpacking", .{});
                    }
                    return error.Syntax;
                }
                unpacked = true;
                try keywords.append(self.arena, .{ .position = self.from(start), .arg = null, .value = value });
            } else if (self.is(.name) and self.peek(1) == .@"=") {
                const id = try self.name();
                self.at += 1;
                if (self.diagnose and (self.is(.@",") or self.is(.@")"))) {
                    return self.failAt(start, "expected argument value expression", .{});
                }
                const value = try self.expression();
                if (self.diagnose and self.startsComprehension() and try self.matches(comprehensions) != null) {
                    return self.failAt(start, "invalid syntax. Maybe you meant '==' or ':=' instead of '='?", .{});
                }
                try keywords.append(self.arena, .{ .position = self.from(start), .arg = id, .value = value });
            } else if (try self.starred(expression)) |item| {
                if (self.diagnose and self.is(.@"=")) {
                    self.at += 1;
                    if (try self.matches(expression) != null) {
                        return self.failAt(start, "cannot assign to iterable argument unpacking", .{});
                    }
                    return error.Syntax;
                }
                if (self.startsComprehension()) {
                    const generator = try self.generatorArgument(open, item, positional.items.len == 0 and keywords.items.len == 0);
                    try positional.append(self.arena, generator.*);
                    break;
                }
                if (unpacked) {
                    if (!self.diagnose) return error.Syntax;
                    return self.failAt(start, "iterable argument unpacking follows keyword argument unpacking", .{});
                }
                try positional.append(self.arena, item.*);
            } else {
                const value = if (self.is(.name) and self.peek(1) == .@":=") try self.assignmentExpression() else try self.expression();
                if (self.is(.@":=")) return error.Syntax;
                if (self.is(.@"=")) {
                    if (!self.diagnose) return error.Syntax;
                    if (start.kind == .True or start.kind == .False or start.kind == .None) {
                        if (self.at == self.indexOf(start) + 1) return self.failAt(start, "cannot assign to {s}", .{self.textOf(start)});
                    }
                    return self.failAt(start, "expression cannot contain assignment, perhaps you meant \"==\"?", .{});
                }
                if (self.startsComprehension()) {
                    const generator = try self.generatorArgument(open, value, positional.items.len == 0 and keywords.items.len == 0);
                    try positional.append(self.arena, generator.*);
                    break;
                }
                if (keywords.items.len != 0) {
                    if (!self.diagnose) return error.Syntax;
                    if (!self.is(.@",") and !self.is(.@")")) return error.Syntax;
                    return self.failAt(self.previous(), "positional argument follows keyword argument{s}", .{if (unpacked) " unpacking" else ""});
                }
                try positional.append(self.arena, value.*);
            }
            if (!self.accept(.@",")) break;
        }
        return .{ .positional = positional.items, .keywords = keywords.items };
    }

    /// `f(a for a in b)`. The parentheses belong to the generator expression.
    fn generatorArgument(self: *Parser, open: Token, element: *const Expr, first: bool) Error!*const Expr {
        const generators = try self.comprehensions();
        if (!first or !self.is(.@")")) {
            if (!self.diagnose) return error.Syntax;
            return self.failOn(element.*, "Generator expression must be parenthesized", .{});
        }
        var position = self.from(open);
        const close = self.token();
        position.end_lineno = close.end_line;
        position.end_col_offset = close.end_column;
        return self.expr(position, .{ .GeneratorExp = .{ .elt = element, .generators = generators } });
    }

    fn startsComprehension(self: *Parser) bool {
        return self.is(.@"for") or self.is(.async);
    }

    fn comprehensions(self: *Parser) Error![]const ast.Comprehension {
        var list: std.ArrayList(ast.Comprehension) = .empty;
        while (self.startsComprehension()) {
            const is_async = self.accept(.async);
            try self.expect(.@"for");
            const variables = try self.loopTarget();
            try self.expect(.in);
            const iter = try self.disjunction();
            var conditions: std.ArrayList(Expr) = .empty;
            while (self.accept(.@"if")) try conditions.append(self.arena, (try self.disjunction()).*);
            try list.append(self.arena, .{ .target = variables, .iter = iter, .ifs = conditions.items, .is_async = is_async });
        }
        return list.items;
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
            .string, .fstring_start, .tstring_start => return self.strings(),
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
        const start = self.token();
        self.at += 1;
        if (self.accept(.@")")) return self.expr(self.from(start), .{ .Tuple = .{ .elts = &.{}, .ctx = .Load } });
        if (self.is(.yield)) {
            const value = try self.yieldExpression();
            try self.expect(.@")");
            return value;
        }
        if (self.diagnose and self.is(.@"**")) {
            const stars = self.token();
            self.at += 1;
            if (try self.matches(expression) != null and self.is(.@")")) {
                return self.failAt(stars, "cannot use double starred expression here", .{});
            }
            return error.Syntax;
        }
        const first = try self.starNamedExpression();
        if (self.startsComprehension()) {
            const generators = try self.comprehensions();
            try self.expect(.@")");
            return self.expr(self.from(start), .{ .GeneratorExp = .{ .elt = first, .generators = generators } });
        }
        if (!self.is(.@",")) {
            if (first.kind == .Starred and self.tokens.list[self.indexOf(start) + 1].kind == .@"*") {
                if (!self.diagnose or !self.is(.@")")) return error.Syntax;
                return self.failOn(first.*, "cannot use starred expression here", .{});
            }
            try self.expect(.@")");
            return first;
        }
        const elements = try self.moreElements(first, .@")");
        try self.expect(.@")");
        return self.expr(self.from(start), .{ .Tuple = .{ .elts = elements, .ctx = .Load } });
    }

    /// The rest of the elements in brackets, from the comma after the first one.
    fn moreElements(self: *Parser, first: *const Expr, end: Kind) Error![]const Expr {
        var list: std.ArrayList(Expr) = .empty;
        try list.append(self.arena, first.*);
        while (self.accept(.@",")) {
            if (self.is(end)) break;
            if (self.diagnose and list.items.len == 1 and end != .@")" and self.startsComprehension()) try self.checkTarget(first.*);
            try list.append(self.arena, (try self.starNamedExpression()).*);
        }
        if (self.diagnose and end != .@")" and self.startsComprehension()) try self.checkTarget(first.*);
        return list.items;
    }

    /// `[a, b for ...]`.
    fn checkTarget(self: *Parser, first: Expr) Error!void {
        const start = self.at;
        if (try self.matches(comprehensions) != null) {
            return self.failOn(first, "did you forget parentheses around the comprehension target?", .{});
        }
        self.at = start;
    }

    fn listDisplay(self: *Parser) Error!*const Expr {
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

    /// A dictionary or a set, or a comprehension of one.
    fn braces(self: *Parser) Error!*const Expr {
        const start = self.token();
        self.at += 1;
        if (self.accept(.@"}")) return self.expr(self.from(start), .{ .Dict = .{ .keys = &.{}, .values = &.{} } });
        if (!self.is(.@"**")) {
            const first = try self.starNamedExpression();
            if (first.kind == .Starred or !self.is(.@":")) {
                if (self.startsComprehension()) {
                    const generators = try self.comprehensions();
                    try self.expect(.@"}");
                    return self.expr(self.from(start), .{ .SetComp = .{ .elt = first, .generators = generators } });
                }
                const list = try self.moreElements(first, .@"}");
                try self.expect(.@"}");
                return self.expr(self.from(start), .{ .Set = .{ .elts = list } });
            }
            self.at = self.indexOf(start) + 1;
        }
        var keys: std.ArrayList(?*const Expr) = .empty;
        var values: std.ArrayList(Expr) = .empty;
        while (!self.is(.@"}")) {
            var key: ?*const Expr = null;
            var value: *const Expr = undefined;
            if (self.accept(.@"**")) {
                value = try self.bitwiseOr();
            } else {
                key = try self.expression();
                if (!self.accept(.@":")) {
                    if (!self.diagnose or keys.items.len == 0) return error.Syntax;
                    return self.failAt(self.previous(), "':' expected after dictionary key", .{});
                }
                if (self.diagnose) {
                    if (self.is(.@"}") or self.is(.@",")) return self.failAt(self.previous(), "expression expected after dictionary key and ':'", .{});
                    if (self.is(.@"*")) {
                        const star = self.token();
                        self.at += 1;
                        if (try self.matches(bitwiseOr) != null) return self.failAt(star, "cannot use a starred expression in a dictionary value", .{});
                        return error.Syntax;
                    }
                }
                value = try self.expression();
            }
            if (keys.items.len == 0 and self.startsComprehension()) {
                const generators = try self.comprehensions();
                try self.expect(.@"}");
                return self.expr(self.from(start), .{ .DictComp = .{ .key = key orelse value, .value = if (key == null) null else value, .generators = generators } });
            }
            try keys.append(self.arena, key);
            try values.append(self.arena, value.*);
            if (!self.accept(.@",")) break;
        }
        try self.expect(.@"}");
        return self.expr(self.from(start), .{ .Dict = .{ .keys = keys.items, .values = values.items } });
    }

    // Strings.

    /// Text of a string, whose neighbours can be joined to it.
    const Text = struct { value: std.ArrayList(u8) = .empty, position: ast.Position = undefined, used: bool = false, kind: ?[]const u8 = null };

    /// Strings that follow each other are one.
    fn strings(self: *Parser) Error!*const Expr {
        const start = self.token();
        const first = self.at;
        var formatted = false;
        var template = false;
        var plain = false;
        var is_bytes = false;
        var values: std.ArrayList(Expr) = .empty;
        var text: Text = .{};
        while (true) {
            const token_ = self.token();
            switch (self.peek(0)) {
                .string => {
                    const content = self.textOf(token_);
                    const quote = std.mem.findAny(u8, content, "'\"").?;
                    const has_bytes = std.mem.findAny(u8, content[0..quote], "bB") != null;
                    if (self.at != first and (has_bytes != is_bytes)) {
                        return self.failAt(start, "cannot mix bytes and nonbytes literals", .{});
                    }
                    is_bytes = has_bytes;
                    plain = true;
                    const value = try self.stringValue(token_, content, quote, is_bytes);
                    self.at += 1;
                    if (!text.used and content[0] == 'u') text.kind = "u";
                    try self.join(&text, value, self.from(token_));
                },
                .fstring_start, .tstring_start => |kind| {
                    if (is_bytes) return self.failAt(start, "cannot mix bytes and nonbytes literals", .{});
                    if (kind == .tstring_start) template = true else formatted = true;
                    try self.formattedString(&values, &text);
                },
                else => break,
            }
        }
        if (template and (plain or formatted)) {
            return self.failAt(start, "cannot mix t-string literals with string or bytes literals", .{});
        }
        if (is_bytes) return self.expr(self.from(start), .{ .Constant = .{ .value = .{ .bytes = text.value.items }, .kind = null } });
        if (!formatted and !template) {
            return self.expr(self.from(start), .{ .Constant = .{ .value = .{ .str = text.value.items }, .kind = text.kind } });
        }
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
        return (if (is_bytes) literals.bytes(self.arena, inner, &message) else literals.string(self.arena, inner, &message)) catch |failure| switch (failure) {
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
        const value = if (raw) content else literals.string(self.arena, content, &message) catch |failure| switch (failure) {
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
            else => if (!self.startsExpression()) {
                return self.failAt(self.token(), "{c}-string: expecting a valid expression after '{{'", .{prefix});
            },
        };
        const value = try self.annotatedValue();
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
