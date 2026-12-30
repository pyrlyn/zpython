//! The syntax tree of Python: one type for each class of CPython's `ast`,
//! with the same names and the fields in the same order. The reader and the
//! dump walk these types by reflection, so names and order matter.
//!
//! Two fields of CPython are left out, because its parser fills them only on
//! request: `type_comment` and `Module.type_ignores`.
//!
//! Strings are UTF-8. Those of `Constant` can hold lone surrogates, as
//! Python's strings can, encoded like any other character.

const std = @import("std");

/// How deep a tree may be, with the module as the first level. Every later
/// pass recurses over it, so this limit keeps them within the stack.
pub const max_depth = 1000;

/// Lines count from 1, columns are byte offsets in the UTF-8 line and count
/// from 0. The end is exclusive.
pub const Position = struct {
    lineno: u32,
    col_offset: u32,
    end_lineno: u32,
    end_col_offset: u32,
};

pub const Module = struct {
    body: []const Stmt,

    pub const class = "Module";
};

pub const Stmt = struct {
    position: Position,
    kind: Kind,

    pub const Kind = union(enum) {
        FunctionDef: FunctionDef,
        AsyncFunctionDef: FunctionDef,
        ClassDef: ClassDef,
        Return: Return,
        Delete: Delete,
        Assign: Assign,
        TypeAlias: TypeAlias,
        AugAssign: AugAssign,
        AnnAssign: AnnAssign,
        For: For,
        AsyncFor: For,
        While: While,
        If: If,
        With: With,
        AsyncWith: With,
        Match: Match,
        Raise: Raise,
        Try: Try,
        TryStar: Try,
        Assert: Assert,
        Import: Import,
        ImportFrom: ImportFrom,
        Global: Names,
        Nonlocal: Names,
        Expr: ExprStmt,
        Pass: struct {},
        Break: struct {},
        Continue: struct {},
    };

    pub const FunctionDef = struct {
        name: []const u8,
        args: *const Arguments,
        body: []const Stmt,
        decorator_list: []const Expr,
        returns: ?*const Expr,
        type_params: []const TypeParam,
    };

    pub const ClassDef = struct {
        name: []const u8,
        bases: []const Expr,
        keywords: []const Keyword,
        body: []const Stmt,
        decorator_list: []const Expr,
        type_params: []const TypeParam,
    };

    pub const Return = struct {
        value: ?*const Expr,
    };

    pub const Delete = struct {
        targets: []const Expr,
    };

    pub const Assign = struct {
        targets: []const Expr,
        value: *const Expr,
    };

    pub const TypeAlias = struct {
        name: *const Expr,
        type_params: []const TypeParam,
        value: *const Expr,
    };

    pub const AugAssign = struct {
        target: *const Expr,
        op: Operator,
        value: *const Expr,
    };

    pub const AnnAssign = struct {
        target: *const Expr,
        annotation: *const Expr,
        value: ?*const Expr,
        /// The target is a name without parentheses around it.
        simple: bool,
    };

    pub const For = struct {
        target: *const Expr,
        iter: *const Expr,
        body: []const Stmt,
        @"orelse": []const Stmt,
    };

    pub const While = struct {
        @"test": *const Expr,
        body: []const Stmt,
        @"orelse": []const Stmt,
    };

    pub const If = struct {
        @"test": *const Expr,
        body: []const Stmt,
        @"orelse": []const Stmt,
    };

    pub const With = struct {
        items: []const WithItem,
        body: []const Stmt,
    };

    pub const Match = struct {
        subject: *const Expr,
        cases: []const MatchCase,
    };

    pub const Raise = struct {
        exc: ?*const Expr,
        cause: ?*const Expr,
    };

    pub const Try = struct {
        body: []const Stmt,
        handlers: []const ExceptHandler,
        @"orelse": []const Stmt,
        finalbody: []const Stmt,
    };

    pub const Assert = struct {
        @"test": *const Expr,
        msg: ?*const Expr,
    };

    pub const Import = struct {
        names: []const Alias,
        is_lazy: bool,
    };

    pub const ImportFrom = struct {
        module: ?[]const u8,
        names: []const Alias,
        /// How many dots stand before the module.
        level: u32,
        is_lazy: bool,

        pub fn isFuture(import: ImportFrom) bool {
            return import.level == 0 and std.mem.eql(u8, import.module orelse "", "__future__");
        }
    };

    pub const Names = struct {
        names: []const []const u8,
    };

    pub const ExprStmt = struct {
        value: *const Expr,
    };
};

pub const Expr = struct {
    position: Position,
    kind: Kind,

    pub const Kind = union(enum) {
        BoolOp: BoolOp,
        NamedExpr: NamedExpr,
        BinOp: BinOp,
        UnaryOp: UnaryOp,
        Lambda: Lambda,
        IfExp: IfExp,
        Dict: Dict,
        Set: Set,
        ListComp: Comp,
        SetComp: Comp,
        DictComp: DictComp,
        GeneratorExp: Comp,
        Await: Value,
        Yield: Yield,
        YieldFrom: Value,
        Compare: Compare,
        Call: Call,
        FormattedValue: FormattedValue,
        Interpolation: Interpolation,
        JoinedStr: Values,
        TemplateStr: Values,
        Constant: Constant,
        Attribute: Attribute,
        Subscript: Subscript,
        Starred: Starred,
        Name: Name,
        List: Sequence,
        Tuple: Sequence,
        Slice: Slice,
    };

    pub const BoolOp = struct {
        op: BoolOperator,
        values: []const Expr,

        pub fn valid(self: BoolOp) bool {
            return self.values.len >= 2;
        }
    };

    pub const NamedExpr = struct {
        target: *const Expr,
        value: *const Expr,
    };

    pub const BinOp = struct {
        left: *const Expr,
        op: Operator,
        right: *const Expr,
    };

    pub const UnaryOp = struct {
        op: UnaryOperator,
        operand: *const Expr,
    };

    pub const Lambda = struct {
        args: *const Arguments,
        body: *const Expr,
    };

    pub const IfExp = struct {
        @"test": *const Expr,
        body: *const Expr,
        @"orelse": *const Expr,
    };

    pub const Dict = struct {
        /// Null for `**value`.
        keys: []const ?*const Expr,
        values: []const Expr,

        pub fn valid(self: Dict) bool {
            return self.keys.len == self.values.len;
        }
    };

    pub const Set = struct {
        elts: []const Expr,
    };

    pub const Comp = struct {
        elt: *const Expr,
        generators: []const Comprehension,
    };

    pub const DictComp = struct {
        key: *const Expr,
        /// Null in `{**key for ...}`.
        value: ?*const Expr,
        generators: []const Comprehension,
    };

    pub const Value = struct {
        value: *const Expr,
    };

    pub const Yield = struct {
        value: ?*const Expr,
    };

    pub const Compare = struct {
        left: *const Expr,
        ops: []const CompareOperator,
        comparators: []const Expr,

        pub fn valid(self: Compare) bool {
            return self.ops.len >= 1 and self.ops.len == self.comparators.len;
        }
    };

    pub const Call = struct {
        func: *const Expr,
        args: []const Expr,
        keywords: []const Keyword,
    };

    pub const FormattedValue = struct {
        value: *const Expr,
        conversion: Conversion,
        format_spec: ?*const Expr,
    };

    pub const Interpolation = struct {
        value: *const Expr,
        /// The source text of `value`.
        str: []const u8,
        conversion: Conversion,
        format_spec: ?*const Expr,
    };

    pub const Values = struct {
        values: []const Expr,
    };

    pub const Constant = struct {
        value: Literal,
        /// "u" for a string written as `u"..."`.
        kind: ?[]const u8,
    };

    pub const Attribute = struct {
        value: *const Expr,
        attr: []const u8,
        ctx: Context,
    };

    pub const Subscript = struct {
        value: *const Expr,
        slice: *const Expr,
        ctx: Context,
    };

    pub const Starred = struct {
        value: *const Expr,
        ctx: Context,
    };

    pub const Name = struct {
        id: []const u8,
        ctx: Context,
    };

    pub const Sequence = struct {
        elts: []const Expr,
        ctx: Context,
    };

    pub const Slice = struct {
        lower: ?*const Expr,
        upper: ?*const Expr,
        step: ?*const Expr,
    };
};

pub const Literal = union(enum) {
    None,
    True,
    False,
    Ellipsis,
    /// The magnitude, least significant byte first, without zero bytes at the
    /// end. A literal is never negative: the sign is an operator.
    int: []const u8,
    float: f64,
    /// The imaginary part. A literal has no real part.
    complex: f64,
    str: []const u8,
    bytes: []const u8,
};

pub const Pattern = struct {
    position: Position,
    kind: Kind,

    pub const Kind = union(enum) {
        MatchValue: MatchValue,
        MatchSingleton: MatchSingleton,
        MatchSequence: Patterns,
        MatchMapping: MatchMapping,
        MatchClass: MatchClass,
        MatchStar: MatchStar,
        MatchAs: MatchAs,
        MatchOr: Patterns,
    };

    pub const MatchValue = struct {
        value: *const Expr,
    };

    pub const MatchSingleton = struct {
        value: Literal,

        pub fn valid(self: MatchSingleton) bool {
            return switch (self.value) {
                .None, .True, .False => true,
                else => false,
            };
        }
    };

    pub const Patterns = struct {
        patterns: []const Pattern,
    };

    pub const MatchMapping = struct {
        keys: []const Expr,
        patterns: []const Pattern,
        rest: ?[]const u8,

        pub fn valid(self: MatchMapping) bool {
            return self.keys.len == self.patterns.len;
        }
    };

    pub const MatchClass = struct {
        cls: *const Expr,
        patterns: []const Pattern,
        kwd_attrs: []const []const u8,
        kwd_patterns: []const Pattern,

        pub fn valid(self: MatchClass) bool {
            return self.kwd_attrs.len == self.kwd_patterns.len;
        }
    };

    pub const MatchStar = struct {
        /// Null for `*_`.
        name: ?[]const u8,
    };

    pub const MatchAs = struct {
        pattern: ?*const Pattern,
        /// Null for `_`, which then has no pattern either.
        name: ?[]const u8,

        pub fn valid(self: MatchAs) bool {
            return self.name != null or self.pattern == null;
        }
    };
};

pub const TypeParam = struct {
    position: Position,
    kind: Kind,

    pub const Kind = union(enum) {
        TypeVar: TypeVar,
        ParamSpec: Other,
        TypeVarTuple: Other,
    };

    pub const TypeVar = struct {
        name: []const u8,
        bound: ?*const Expr,
        default_value: ?*const Expr,
    };

    pub const Other = struct {
        name: []const u8,
        default_value: ?*const Expr,
    };
};

pub const Comprehension = struct {
    target: *const Expr,
    iter: *const Expr,
    ifs: []const Expr,
    is_async: bool,

    pub const class = "comprehension";
};

pub const ExceptHandler = struct {
    position: Position,
    type: ?*const Expr,
    name: ?[]const u8,
    body: []const Stmt,

    pub const class = "ExceptHandler";
};

pub const Arguments = struct {
    posonlyargs: []const Arg,
    args: []const Arg,
    vararg: ?*const Arg,
    kwonlyargs: []const Arg,
    /// One for each of `kwonlyargs`, null for an argument without a default.
    kw_defaults: []const ?*const Expr,
    kwarg: ?*const Arg,
    /// Of the last positional arguments.
    defaults: []const Expr,

    pub const class = "arguments";

    pub fn valid(self: Arguments) bool {
        return self.kw_defaults.len == self.kwonlyargs.len and
            self.defaults.len <= self.posonlyargs.len + self.args.len;
    }
};

pub const Arg = struct {
    position: Position,
    arg: []const u8,
    annotation: ?*const Expr,

    pub const class = "arg";
};

pub const Keyword = struct {
    position: Position,
    /// Null for `**value`.
    arg: ?[]const u8,
    value: *const Expr,

    pub const class = "keyword";
};

pub const Alias = struct {
    position: Position,
    name: []const u8,
    asname: ?[]const u8,

    pub const class = "alias";
};

pub const WithItem = struct {
    context_expr: *const Expr,
    optional_vars: ?*const Expr,

    pub const class = "withitem";
};

pub const MatchCase = struct {
    pattern: *const Pattern,
    guard: ?*const Expr,
    body: []const Stmt,

    pub const class = "match_case";
};

pub const Context = enum(u8) { Load = 1, Store, Del };

pub const BoolOperator = enum(u8) { And = 1, Or };

pub const Operator = enum(u8) {
    Add = 1,
    Sub,
    Mult,
    MatMult,
    Div,
    Mod,
    Pow,
    LShift,
    RShift,
    BitOr,
    BitXor,
    BitAnd,
    FloorDiv,
};

pub const UnaryOperator = enum(u8) { Invert = 1, Not, UAdd, USub };

pub const CompareOperator = enum(u8) { Eq = 1, NotEq, Lt, LtE, Gt, GtE, Is, IsNot, In, NotIn };

/// What `!r` and its like ask for. CPython has the character here, or -1.
pub const Conversion = enum(u8) { none = 0, ascii = 'a', repr = 'r', str = 's' };

/// Why there is no tree. The names are CPython's: `type` is the exception's.
pub const Failure = struct {
    type: []const u8,
    message: []const u8,
    /// From 1, or 0 when CPython names none.
    line: u32,
    /// In characters, from 1, or 0 when CPython names none.
    column: u32,
};

pub const Result = union(enum) {
    module: Module,
    failure: Failure,
};
