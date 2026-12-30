//! Splits Python source into tokens as CPython's tokenizer does, with its
//! limits and its errors.
//!
//! It reads the whole file before the parser starts. CPython reports a
//! mistake in a token before a syntax error in front of it, so nothing is
//! lost by that.

const std = @import("std");
const Failure = @import("ast.zig").Failure;
const unicode = @import("unicode.zig");
const Allocator = std.mem.Allocator;

pub const Kind = enum {
    end,
    newline,
    indent,
    dedent,
    name,
    number,
    string,
    fstring_start,
    fstring_middle,
    fstring_end,
    tstring_start,
    tstring_middle,
    tstring_end,
    /// The place of `Tokens.stop`.
    stop,
    /// A character that no token starts with, such as `$`.
    unknown,

    False,
    None,
    True,
    @"and",
    as,
    assert,
    async,
    await,
    @"break",
    class,
    @"continue",
    def,
    del,
    elif,
    @"else",
    except,
    finally,
    @"for",
    from,
    global,
    @"if",
    import,
    in,
    is,
    lambda,
    nonlocal,
    not,
    @"or",
    pass,
    raise,
    @"return",
    @"try",
    @"while",
    with,
    yield,

    @"(",
    @")",
    @"[",
    @"]",
    @"{",
    @"}",
    @",",
    @":",
    @";",
    @".",
    @"...",
    @"->",
    @"!",
    @":=",
    @"=",
    @"==",
    @"!=",
    /// Python 2's `!=`, which nothing accepts.
    @"<",
    @"<=",
    @">",
    @">=",
    @"+",
    @"-",
    @"*",
    @"**",
    @"/",
    @"//",
    @"%",
    @"@",
    @"|",
    @"&",
    @"^",
    @"~",
    @"<<",
    @">>",
    @"+=",
    @"-=",
    @"*=",
    @"**=",
    @"/=",
    @"//=",
    @"%=",
    @"@=",
    @"|=",
    @"&=",
    @"^=",
    @"<<=",
    @">>=",
};

const keywords = keywords: {
    const first = @backingInt(Kind.False);
    const last = @backingInt(Kind.yield);
    var list: [last - first + 1]struct { []const u8, Kind } = undefined;
    for (&list, first..) |*entry, i| {
        const kind: Kind = @fromBackingInt(i);
        entry.* = .{ @tagName(kind), kind };
    }
    break :keywords std.StaticStringMap(Kind).initComptime(list);
};

pub const Token = struct {
    kind: Kind,
    /// Of the source.
    start: u32,
    end: u32,
    /// From 1, and the columns from 0 in bytes. The end is exclusive.
    line: u32,
    column: u32,
    end_line: u32,
    end_column: u32,
    /// How many brackets are open after it.
    level: u32,
};

pub const Range = struct { start: u32, end: u32 };

/// Where the list of tokens ends before the source does, or inside of brackets.
pub const Stop = struct {
    /// The error if the parser needs one more token.
    failure: Failure,
    /// The error if the parser finds a mistake before that and has seen a
    /// token on a line behind this one. Without it, the parser's error counts.
    early: ?struct { failure: Failure, line: u32 },
};

/// A bracket that is not closed yet.
const Open = struct { character: u8, line: u32, start: u32 };

pub const Tokens = struct {
    list: []const Token,
    /// Text that belongs to no token, for the source of an expression in an f-string.
    comments: []const Range,
    /// Set if the last token is a `stop` and not an `end`.
    stop: ?Stop,
};

const max_brackets = 200;
const max_indents = 100;
const max_strings = 150;
/// Of expressions in the format specifications of others.
const max_specs = 3;

/// `source` is valid UTF-8 without null bytes, and "\n" ends each line, the
/// last one too. `invalid` is the mistake behind it, if there is one, which
/// counts only if nothing in front of it is wrong.
pub fn tokenize(arena: Allocator, source: []const u8, invalid: ?Failure) Allocator.Error!Tokens {
    std.debug.assert(source.len == 0 or source[source.len - 1] == '\n');
    var tokenizer: Tokenizer = .{ .arena = arena, .source = source };
    tokenizer.modes[0] = .{};
    var stop: ?Stop = null;
    while (tokenizer.next()) |more| {
        if (!more) break;
    } else |failure| switch (failure) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Syntax => stop = .{
            .failure = tokenizer.failure,
            .early = if (tokenizer.yields) try tokenizer.unclosed() else .{ .failure = tokenizer.failure, .line = 0 },
        },
    }
    if (stop == null) {
        if (try tokenizer.unclosed()) |open| stop = .{ .failure = open.failure, .early = open };
    }
    if (invalid) |failure| {
        if (tokenizer.tokens.getLastOrNull()) |last| {
            if (last.kind == .end) _ = tokenizer.tokens.pop();
        }
        if (tokenizer.ended or stop == null) stop = .{ .failure = failure, .early = .{ .failure = failure, .line = 0 } };
    }
    if (stop) |*found| {
        // A mistake inside of the braces of an f-string is more likely than a
        // brace that is missing.
        if (tokenizer.mode > 0) found.early = null;
        try tokenizer.tokens.append(arena, .{
            .kind = .stop,
            .start = tokenizer.start,
            .end = tokenizer.start,
            .line = tokenizer.line,
            .column = tokenizer.start - @min(tokenizer.line_start, tokenizer.start),
            .end_line = tokenizer.line,
            .end_column = 0,
            .level = tokenizer.level,
        });
    }
    return .{ .list = tokenizer.tokens.items, .comments = tokenizer.comments.items, .stop = stop };
}

/// The number of characters in this part of a line.
pub fn countCharacters(text: []const u8) u32 {
    var count: u32 = 0;
    for (text) |byte| count += @intFromBool(byte & 0xc0 != 0x80);
    return count;
}

const Error = Allocator.Error || error{Syntax};

const Indent = struct {
    /// With tabs to every eighth column.
    column: u32 = 0,
    /// With tabs as wide as one space. Both must agree on what is deeper.
    other: u32 = 0,
};

/// An f-string or t-string that is not finished. The first one stands for the
/// code outside of all.
const Mode = struct {
    in_text: bool = false,
    template: bool = false,
    raw: bool = false,
    quote: u8 = 0,
    quotes: u32 = 0,
    start: u32 = 0,
    line: u32 = 0,
    /// Open brackets inside of the string.
    brackets: u32 = 0,
    /// Expressions that contain the current place.
    expressions: u32 = 0,
    in_spec: bool = false,
};

const Tokenizer = struct {
    arena: Allocator,
    source: []const u8,
    at: u32 = 0,
    line: u32 = 1,
    line_start: u32 = 0,
    /// The same without a backslash or a string that goes on from the line before.
    first_line_start: u32 = 0,
    at_line_start: bool = true,
    tokens: std.ArrayList(Token) = .empty,
    comments: std.ArrayList(Range) = .empty,
    indents: [max_indents]Indent = @splat(.{}),
    indent: usize = 0,
    brackets: [max_brackets]Open = undefined,
    level: u32 = 0,
    modes: [max_strings]Mode = undefined,
    mode: usize = 0,
    /// The start of the current token.
    start: u32 = 0,
    start_line: u32 = 1,
    start_column: u32 = 0,
    failure: Failure = undefined,
    /// A mistake that the parser found in front of `failure` comes first.
    yields: bool = false,
    /// Something looked for more at the end.
    ended: bool = false,

    /// The byte at this distance, or null at the end.
    fn peek(self: *Tokenizer, distance: u32) ?u8 {
        const index = self.at + distance;
        if (index < self.source.len) return self.source[index];
        self.ended = true;
        return null;
    }

    fn at_(self: *Tokenizer, distance: u32, comptime allowed: fn (u8) bool) bool {
        return allowed(self.peek(distance) orelse return false);
    }

    fn take(self: *Tokenizer) ?u8 {
        const c = self.peek(0) orelse return null;
        self.at += 1;
        if (c == '\n') {
            self.line += 1;
            self.line_start = self.at;
        }
        return c;
    }

    fn begin(self: *Tokenizer) void {
        self.start = self.at;
        self.start_line = self.line;
        self.start_column = self.at - self.line_start;
    }

    fn add(self: *Tokenizer, kind: Kind) Error!void {
        try self.tokens.append(self.arena, .{
            .kind = kind,
            .start = self.start,
            .end = self.at,
            .line = self.start_line,
            .column = self.start_column,
            .end_line = self.line,
            .end_column = self.at - self.line_start,
            .level = self.level,
        });
    }

    /// At the last newline: CPython counts no line behind it.
    fn addEnd(self: *Tokenizer) Error!void {
        if (self.source.len != 0) {
            self.at -= 1;
            self.line -= 1;
            self.line_start = if (std.mem.findScalarLast(u8, self.source[0..self.at], '\n')) |newline| @intCast(newline + 1) else 0;
            self.start = self.at;
            self.start_line = self.line;
            self.start_column = self.at - self.line_start;
        }
        try self.add(.end);
    }

    /// An error at the current place, whose column counts what was read.
    fn fail(self: *Tokenizer, comptime message: []const u8, arguments: anytype) Error {
        return self.failAt("SyntaxError", self.line, countCharacters(self.source[self.line_start..self.at]), message, arguments);
    }

    fn failAt(self: *Tokenizer, class: []const u8, line: u32, column: u32, comptime message: []const u8, arguments: anytype) Error {
        self.failure = .{
            .type = class,
            .message = try std.fmt.allocPrint(self.arena, message, arguments),
            .line = line,
            .column = column,
        };
        return error.Syntax;
    }

    /// The error for the innermost bracket, if one is open.
    fn unclosed(self: *Tokenizer) Allocator.Error!@FieldType(Stop, "early") {
        if (self.level == 0) return null;
        const open = self.brackets[self.level - 1];
        const line_start = if (std.mem.findScalarLast(u8, self.source[0..open.start], '\n')) |newline| newline + 1 else 0;
        return .{ .line = open.line, .failure = .{
            .type = "SyntaxError",
            .message = try std.fmt.allocPrint(self.arena, "'{c}' was never closed", .{open.character}),
            .line = open.line,
            .column = countCharacters(self.source[line_start..open.start]) + 1,
        } };
    }

    /// Adds one token or a few that belong together. False at the end.
    fn next(self: *Tokenizer) Error!bool {
        const mode = &self.modes[self.mode];
        if (mode.in_text) {
            try self.text(mode);
            return true;
        }
        if (self.at_line_start) {
            self.at_line_start = false;
            try self.indentation();
        }
        while (true) {
            while (self.at_(0, isSpace)) self.at += 1;
            // An error at the end of a line points at the comment in front of it.
            if (self.peek(0) != '\n' or self.level > 0 or self.at == 0 or !self.behindComment()) self.begin();
            const c = self.peek(0) orelse {
                if (self.level == 0) try self.addEnd();
                return false;
            };
            switch (c) {
                '#' => {
                    while (self.peek(0) != '\n') self.at += 1;
                    try self.comments.append(self.arena, .{ .start = self.start, .end = self.at });
                },
                '\n' => {
                    const last = if (self.tokens.items.len == 0) .newline else self.tokens.items[self.tokens.items.len - 1].kind;
                    if (self.level > 0) {
                        _ = self.take();
                        self.first_line_start = self.at;
                        continue;
                    }
                    self.at += 1;
                    // An empty line is no statement. A line of only a backslash is, if one follows.
                    if (last != .newline and last != .indent and last != .dedent) try self.add(.newline);
                    self.line += 1;
                    self.line_start = self.at;
                    self.first_line_start = self.at;
                    self.at_line_start = true;
                    return true;
                },
                '\\' => {
                    self.at += 1;
                    try self.continuation();
                },
                else => {
                    try self.token(c, mode);
                    return true;
                },
            }
        }
    }

    fn behindComment(self: *Tokenizer) bool {
        const comment = self.comments.getLastOrNull() orelse return false;
        return comment.end == self.at;
    }

    /// After a backslash.
    fn continuation(self: *Tokenizer) Error!void {
        if (self.peek(0) != '\n') {
            self.at += 1;
            self.yields = true;
            // CPython counts from the first of the lines that belong together,
            // and not further than the end of this one.
            const line = self.source[self.line_start..std.mem.findScalarPos(u8, self.source, self.line_start, '\n').?];
            const count = self.at - self.first_line_start - 1;
            const column = countCharacters(line[0..@min(count, line.len)]) + @intFromBool(count > line.len) + 1;
            return self.failAt("SyntaxError", self.line, column, "unexpected character after line continuation character", .{});
        }
        _ = self.take();
        if (self.peek(0) == null) {
            if (self.level > 0) return;
            self.yields = true;
            const text_ = self.source[0 .. self.at - 1];
            const line_start = if (std.mem.findScalarLast(u8, text_, '\n')) |newline| newline + 1 else 0;
            return self.failAt("SyntaxError", self.line - 1, countCharacters(text_[line_start..]) + 1, "unexpected EOF while parsing", .{});
        }
    }

    fn indentation(self: *Tokenizer) Error!void {
        // A line inside of brackets is no logical line of its own, and `next`
        // does not come here for it.
        var width: Indent = .{};
        var first_line: ?Indent = null;
        while (true) {
            switch (self.peek(0) orelse 0) {
                ' ' => {
                    width.column += 1;
                    width.other += 1;
                },
                '\t' => {
                    width.column = (width.column / 8 + 1) * 8;
                    width.other += 1;
                },
                0x0c => width = .{},
                '\\' => {
                    // The indentation is that of the first line.
                    if (first_line == null and width.column != 0) first_line = width;
                    self.at += 1;
                    try self.continuation();
                    continue;
                },
                else => break,
            }
            self.at += 1;
        }
        if (self.peek(0) == '#' or self.peek(0) == '\n') return;
        if (first_line) |indent| width = indent;
        self.begin();

        const current = self.indents[self.indent];
        if (width.column == current.column) {
            if (width.other != current.other) return self.inconsistent();
        } else if (width.column > current.column) {
            if (self.indent + 1 >= max_indents) {
                self.yields = true;
                return self.failAt("IndentationError", self.line, 1, "too many levels of indentation", .{});
            }
            if (width.other <= current.other) return self.inconsistent();
            self.indent += 1;
            self.indents[self.indent] = width;
            try self.add(.indent);
        } else {
            const deepest = self.indent;
            while (self.indent > 0 and width.column < self.indents[self.indent].column) self.indent -= 1;
            const outer = self.indents[self.indent];
            if (width.column != outer.column) {
                const rest = self.source[self.line_start..];
                const length = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
                self.yields = true;
                return self.failAt("IndentationError", self.line, countCharacters(rest[0..length]) + 1, "unindent does not match any outer indentation level", .{});
            }
            if (width.other != outer.other) return self.inconsistent();
            for (self.indent..deepest) |_| try self.add(.dedent);
        }
    }

    fn inconsistent(self: *Tokenizer) Error {
        self.yields = true;
        return self.failAt("TabError", self.line, 1, "inconsistent use of tabs and spaces in indentation", .{});
    }

    fn token(self: *Tokenizer, c: u8, mode: *Mode) Error!void {
        if (isNameByte(c) and !std.ascii.isDigit(c)) return self.name();
        if (std.ascii.isDigit(c) or c == '.' and self.at_(1, std.ascii.isDigit)) {
            try self.number();
            return self.add(.number);
        }
        if (c == '"' or c == '\'') return self.string();
        return self.operator(c, mode);
    }

    fn name(self: *Tokenizer) Error!void {
        // The letters in front of a string.
        var seen: struct { b: bool = false, u: bool = false, r: bool = false, f: bool = false, t: bool = false } = .{};
        while (true) {
            switch (std.ascii.toLower(self.peek(0) orelse 0)) {
                inline 'b', 'u', 'r', 'f', 't' => |letter| {
                    const field = &@field(seen, &.{letter});
                    if (field.*) break;
                    field.* = true;
                },
                '"', '\'' => {
                    const pairs = .{ .{ "u", "b" }, .{ "u", "r" }, .{ "u", "f" }, .{ "u", "t" }, .{ "b", "f" }, .{ "b", "t" }, .{ "f", "t" } };
                    inline for (pairs) |pair| {
                        if (@field(seen, pair[0]) and @field(seen, pair[1])) {
                            self.at = self.start;
                            return self.failAt("SyntaxError", self.line, countCharacters(self.source[self.line_start..self.start]) + 1, "'{s}' and '{s}' prefixes are incompatible", pair);
                        }
                    }
                    if (!seen.f and !seen.t) return self.string();
                    return self.formatted(seen.t, seen.r);
                },
                else => break,
            }
            self.at += 1;
        }
        while (self.at_(0, isNameByte)) self.at += 1;
        const word = self.source[self.start..self.at];
        if (keywords.get(word)) |kind| return self.add(kind);
        var view = std.unicode.Utf8View.initUnchecked(word).iterator();
        var first = true;
        while (view.nextCodepoint()) |character| : (first = false) {
            if (if (first) unicode.startsName(character) else unicode.continuesName(character)) continue;
            self.at = self.start + @as(u32, @intCast(view.i));
            return self.invalidCharacter(character);
        }
        return self.add(.name);
    }

    fn invalidCharacter(self: *Tokenizer, character: u21) Error {
        if (unicode.isPrintable(character)) {
            return self.fail("invalid character '{u}' (U+{X:0>4})", .{ character, character });
        }
        return self.fail("invalid non-printable character U+{X:0>4}", .{character});
    }

    fn number(self: *Tokenizer) Error!void {
        if (self.peek(0) == '0') {
            switch (std.ascii.toLower(self.peek(1) orelse 0)) {
                'x' => return self.radix("hexadecimal", std.ascii.isHex),
                'o' => return self.radix("octal", isOctal),
                'b' => return self.radix("binary", isBinary),
                else => {},
            }
        }
        const start = self.at;
        if (self.peek(0) != '.') try self.digits();
        const whole = self.source[start..self.at];
        var is_whole = true;
        if (self.peek(0) == '.') {
            is_whole = false;
            self.at += 1;
            if (self.at_(0, std.ascii.isDigit)) try self.digits();
        }
        if (self.peek(0) == 'e' or self.peek(0) == 'E') {
            const sign = self.peek(1) == '+' or self.peek(1) == '-';
            if (self.at_(if (sign) 2 else 1, std.ascii.isDigit)) {
                is_whole = false;
                self.at += if (sign) 2 else 1;
                try self.digits();
            } else if (sign) {
                self.at += 2;
                return self.fail("invalid decimal literal", .{});
            } else {
                // As in `0else`. CPython then does not look for zeros in front.
                return self.endOfNumber("decimal");
            }
        }
        if (self.peek(0) == 'j' or self.peek(0) == 'J') {
            self.at += 1;
            return self.endOfNumber("imaginary");
        }
        if (is_whole and whole[0] == '0') {
            const zeros = std.mem.findNone(u8, whole, "0_") orelse whole.len;
            if (zeros != whole.len) {
                return self.failAt("SyntaxError", self.line, countCharacters(self.source[self.line_start..self.start]) + 1, "leading zeros in decimal integer literals are not permitted; use an 0o prefix for octal integers", .{});
            }
        }
        return self.endOfNumber("decimal");
    }

    /// Digits with single underscores between them.
    fn digits(self: *Tokenizer) Error!void {
        while (true) {
            while (self.at_(0, std.ascii.isDigit)) self.at += 1;
            if (self.peek(0) != '_') return;
            self.at += 1;
            if (!self.at_(0, std.ascii.isDigit)) return self.fail("invalid decimal literal", .{});
        }
    }

    fn radix(self: *Tokenizer, comptime kind: []const u8, comptime isDigit: fn (u8) bool) Error!void {
        self.at += 2;
        while (true) {
            if (self.peek(0) == '_') self.at += 1;
            if (!self.at_(0, isDigit)) {
                if (self.at_(0, std.ascii.isDigit)) return self.wrongDigit(kind);
                return self.fail("invalid " ++ kind ++ " literal", .{});
            }
            while (self.at_(0, isDigit)) self.at += 1;
            if (self.peek(0) != '_') break;
        }
        if (self.at_(0, std.ascii.isDigit)) return self.wrongDigit(kind);
        return self.endOfNumber(kind);
    }

    fn wrongDigit(self: *Tokenizer, comptime kind: []const u8) Error {
        self.at += 1;
        return self.fail("invalid digit '{c}' in " ++ kind ++ " literal", .{self.source[self.at - 1]});
    }

    /// A keyword may follow at once, as in `1if a else b`, but no other name.
    fn endOfNumber(self: *Tokenizer, comptime kind: []const u8) Error!void {
        const c = self.peek(0) orelse return;
        const rest = self.source[self.at..];
        for ([_][]const u8{ "and", "else", "for", "if", "in", "is", "or", "not" }) |keyword| {
            // CPython looks at no more than two letters of the short ones with an i.
            if (std.mem.startsWith(u8, rest, keyword) and (keyword[0] == 'i' or !self.at_(@intCast(keyword.len), isNameByte))) return;
        }
        if (c < 0x80 and isNameByte(c)) return self.fail("invalid " ++ kind ++ " literal", .{});
    }

    /// Reads the quotes that start a string and returns their number.
    fn openingQuotes(self: *Tokenizer, quote: u8) u32 {
        const count: u32 = if (self.peek(1) == quote and self.peek(2) == quote) 3 else 1;
        self.at += count;
        return count;
    }

    fn string(self: *Tokenizer) Error!void {
        const quote = self.peek(0).?;
        const quotes = self.openingQuotes(quote);
        if (quotes == 1 and self.peek(0) == quote) {
            self.at += 1;
            return self.add(.string);
        }
        var closing: u32 = 0;
        var escaped_quote = false;
        while (closing != quotes) {
            const c = self.peek(0);
            if (c == null or quotes == 1 and c == '\n') {
                // A missing `}` of the f-string around it is more likely.
                const outer = self.modes[self.mode];
                const line = self.line;
                self.at = self.start + 1;
                self.line = self.start_line;
                self.line_start = self.start - self.start_column;
                if (self.mode > 0 and outer.quote == quote and outer.quotes == quotes) {
                    const open = self.brackets[self.level - outer.brackets + outer.expressions - 1];
                    if (open.line != self.line) {
                        return self.fail("{c}-string: expecting '}}' to close '{{' on line {d}", .{ prefix(outer), open.line });
                    }
                    return self.fail("{c}-string: expecting '}}'", .{prefix(outer)});
                }
                if (quotes == 3) {
                    return self.fail("unterminated triple-quoted string literal (detected at line {d})", .{lastLine(line, c)});
                }
                return self.fail("unterminated string literal (detected at line {d}){s}", .{
                    lastLine(line, c), if (escaped_quote) "; perhaps you escaped the end quote?" else "",
                });
            }
            _ = self.take();
            if (c == quote) {
                closing += 1;
                continue;
            }
            closing = 0;
            if (c == '\\') {
                if (self.peek(0) == quote) escaped_quote = true;
                _ = self.take();
            }
        }
        return self.add(.string);
    }

    /// The last line with text, for a string that runs to the end.
    fn lastLine(line: u32, c: ?u8) u32 {
        return if (c == null) line - 1 else line;
    }

    fn formatted(self: *Tokenizer, template: bool, raw: bool) Error!void {
        const quote = self.peek(0).?;
        const quotes = self.openingQuotes(quote);
        if (self.mode + 1 >= max_strings) return self.fail("too many nested f-strings or t-strings", .{});
        self.mode += 1;
        self.modes[self.mode] = .{
            .in_text = true,
            .template = template,
            .raw = raw,
            .quote = quote,
            .quotes = quotes,
            .start = self.start,
            .line = self.start_line,
        };
        return self.add(if (template) .tstring_start else .fstring_start);
    }

    fn prefix(mode: Mode) u8 {
        return if (mode.template) 't' else 'f';
    }

    fn openExpression(self: *Tokenizer, mode: *Mode) Error!void {
        if (mode.expressions >= max_specs) {
            return self.fail("{c}-string: expressions nested too deeply", .{prefix(mode.*)});
        }
        mode.expressions += 1;
        mode.in_text = false;
    }

    /// The text of an f-string up to an expression, a doubled brace or the end.
    fn text(self: *Tokenizer, mode: *Mode) Error!void {
        self.begin();
        const middle: Kind = if (mode.template) .tstring_middle else .fstring_middle;
        const in_spec = mode.in_spec and mode.expressions > 0;
        if (self.peek(0) == '{' and (self.peek(1) != '{' or in_spec)) {
            try self.openExpression(mode);
            return;
        }
        if (self.atQuotes(mode.*)) {
            self.at += mode.quotes;
            try self.add(if (mode.template) .tstring_end else .fstring_end);
            self.mode -= 1;
            return;
        }
        var in_name = false;
        while (!self.atQuotes(mode.*)) {
            const c = self.peek(0);
            if (c == null or mode.quotes == 1 and c == '\n') {
                if (in_spec and c != null) {
                    self.at += 1;
                    return self.fail("{c}-string: newlines are not allowed in format specifiers for single quoted {c}-strings", .{ prefix(mode.*), prefix(mode.*) });
                }
                const line = lastLine(self.line, c);
                const line_start = if (std.mem.findScalarLast(u8, self.source[0..mode.start], '\n')) |newline| newline + 1 else 0;
                const column = countCharacters(self.source[line_start..mode.start]) + 1;
                if (mode.quotes == 3) {
                    return self.failAt("SyntaxError", mode.line, column, "unterminated triple-quoted {c}-string literal (detected at line {d})", .{ prefix(mode.*), line });
                }
                return self.failAt("SyntaxError", mode.line, column, "unterminated {c}-string literal (detected at line {d})", .{ prefix(mode.*), line });
            }
            switch (c.?) {
                '{' => {
                    if (self.peek(1) == '{' and !in_spec) {
                        return self.doubledBrace(middle);
                    }
                    try self.add(middle);
                    return self.openExpression(mode);
                },
                '}' => {
                    if (in_name) {
                        in_name = false;
                        self.at += 1;
                        continue;
                    }
                    if (self.peek(1) == '}' and !in_spec and mode.brackets == 0) {
                        return self.doubledBrace(middle);
                    }
                    try self.add(middle);
                    mode.in_text = false;
                    return;
                },
                '\\' => {
                    self.at += 1;
                    const escaped = self.peek(0) orelse continue;
                    if (escaped == '{' or escaped == '}') continue;
                    _ = self.take();
                    if (!mode.raw and escaped == 'N' and self.peek(0) == '{') {
                        in_name = true;
                        self.at += 1;
                    }
                },
                else => _ = self.take(),
            }
        }
        return self.add(middle);
    }

    /// Two braces stand for one. The token has the text of the first one but
    /// covers both.
    fn doubledBrace(self: *Tokenizer, middle: Kind) Error!void {
        self.at += 1;
        try self.add(middle);
        self.at += 1;
        self.tokens.items[self.tokens.items.len - 1].end_column += 1;
    }

    fn atQuotes(self: *Tokenizer, mode: Mode) bool {
        for (0..mode.quotes) |i| {
            if (self.peek(@intCast(i)) != mode.quote) return false;
        }
        return true;
    }

    fn operator(self: *Tokenizer, c: u8, mode: *Mode) Error!void {
        const in_string = self.mode > 0;
        if (c == ':' and in_string and mode.expressions > 0 and mode.brackets == mode.expressions) {
            // The rest up to the brace is the format specification.
            self.at += 1;
            mode.in_text = true;
            mode.in_spec = true;
            return self.add(.@":");
        }
        switch (c) {
            '(', '[', '{' => {
                self.at += 1;
                if (self.level >= max_brackets) return self.fail("too many nested parentheses", .{});
                self.brackets[self.level] = .{ .character = c, .line = self.line, .start = self.start };
                self.level += 1;
                if (in_string) mode.brackets += 1;
            },
            ')', ']', '}' => {
                self.at += 1;
                try self.close(c, mode, in_string);
            },
            else => {
                // The longest operator that is there.
                const rest = self.source[self.at..];
                var length: u32 = 3;
                while (length > 0) : (length -= 1) {
                    if (rest.len < length) continue;
                    const kind = operators.get(rest[0..length]) orelse continue;
                    self.at += length;
                    return self.add(kind);
                }
                self.at += 1;
                if (c < 0x20 or c == 0x7f) return self.invalidCharacter(c);
                return self.add(.unknown);
            },
        }
        return self.add(operators.get(&.{c}).?);
    }

    fn close(self: *Tokenizer, c: u8, mode: *Mode, in_string: bool) Error!void {
        if (in_string and mode.brackets == 0 and c == '}') {
            return self.fail("{c}-string: single '}}' is not allowed", .{prefix(mode.*)});
        }
        if (self.level == 0) return self.fail("unmatched '{c}'", .{c});
        self.level -= 1;
        const open = self.brackets[self.level];
        const expected: u8 = switch (open.character) {
            '(' => ')',
            '[' => ']',
            else => '}',
        };
        if (c != expected) {
            // The brace that starts an expression is not the mistake.
            if (in_string and mode.brackets == mode.expressions) {
                return self.fail("{c}-string: unmatched '{c}'", .{ prefix(mode.*), c });
            }
            if (open.line != self.line) {
                return self.fail("closing parenthesis '{c}' does not match opening parenthesis '{c}' on line {d}", .{ c, open.character, open.line });
            }
            return self.fail("closing parenthesis '{c}' does not match opening parenthesis '{c}'", .{ c, open.character });
        }
        if (in_string) {
            mode.brackets -= 1;
            if (c == '}' and mode.brackets + 1 == mode.expressions) {
                mode.expressions -= 1;
                mode.in_text = true;
                mode.in_spec = false;
            }
        }
    }
};

const operators = operators: {
    const first = @backingInt(Kind.@"(");
    const last = @backingInt(Kind.@">>=");
    var list: [last - first + 1]struct { []const u8, Kind } = undefined;
    for (&list, first..) |*entry, i| {
        const kind: Kind = @fromBackingInt(i);
        entry.* = .{ @tagName(kind), kind };
    }
    break :operators std.StaticStringMap(Kind).initComptime(list);
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == 0x0c;
}

fn isNameByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

fn isOctal(c: u8) bool {
    return c >= '0' and c <= '7';
}

fn isBinary(c: u8) bool {
    return c == '0' or c == '1';
}

fn expectKinds(expected: []const Kind, text: []const u8) !void {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const tokens = try tokenize(memory.allocator(), text, null);
    var kinds: std.ArrayList(Kind) = .empty;
    for (tokens.list) |token| try kinds.append(memory.allocator(), token.kind);
    try std.testing.expectEqualSlices(Kind, expected, kinds.items);
}

test "lines and indentation" {
    try expectKinds(&.{.end}, "");
    try expectKinds(&.{ .name, .newline, .end }, "\n# a comment\na\n\n");
    try expectKinds(&.{ .@"if", .name, .@":", .newline, .indent, .name, .newline, .dedent, .name, .newline, .end }, "if a:\n  b\n\nc\n");
    // Brackets and a backslash join lines.
    try expectKinds(&.{ .name, .@"=", .@"(", .name, .@")", .newline, .end }, "a = (\n  b\n)\n");
    try expectKinds(&.{ .name, .@"+", .name, .newline, .end }, "a + \\\nb\n");
}
