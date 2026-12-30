//! Decides what each name of a module means: a local variable, a variable
//! shared with inner functions, one of an outer function, or a global. The
//! rules, the scopes and the errors are those of CPython 3.15, whose module
//! `symtable` shows the same.
//!
//! The first pass walks the tree and notes for each scope how it uses its
//! names. The second goes from the outermost scope inwards and decides.

const std = @import("std");
const ast = @import("ast.zig");
const unbound = @import("unbound.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// What a scope does with a name.
pub const Flag = enum {
    referenced,
    assigned,
    parameter,
    type_parameter,
    imported,
    annotated,
    declared_global,
    declared_nonlocal,
    /// A class uses the name, and so does a function in it, which means a
    /// variable outside of the class.
    free_in_class,
    /// The target of a comprehension.
    iteration_variable,
    /// A variable of an inlined comprehension that inner functions share.
    comprehension_cell,
};

pub const Flags = std.enums.EnumSet(Flag);

const bound: Flags = .initMany(&.{ .assigned, .parameter, .type_parameter, .imported });

pub const Access = enum {
    /// A variable of this scope. In a class and at module level it is looked
    /// up by name.
    local,
    /// A variable of this scope that inner scopes use too.
    cell,
    /// A variable of an outer scope.
    free,
    /// Declared with `global`.
    explicit_global,
    /// Not found in any scope, so a global or a builtin.
    global,
};

pub const Symbol = struct {
    flags: Flags = .empty,
    /// Set by the second pass.
    access: Access = undefined,
    /// It is only here because of an inlined comprehension. Functions in this
    /// scope do not see it.
    of_comprehension: bool = false,
    /// A function can read or delete the variable while it has no value, so
    /// that needs a check. Only for `local` and `cell` in functions.
    maybe_unbound: bool = false,
    /// Here, or in an inner function that declares it as `nonlocal`.
    deleted: bool = false,

    fn isBound(self: Symbol) bool {
        return self.flags.intersectWith(bound).count() != 0;
    }
};

pub const Scope = struct {
    kind: Kind,
    name: []const u8,
    line: u32,
    /// Of a class, a function, a lambda or a comprehension.
    node: Node = .none,
    parent: ?*Scope,
    /// There is a function around it.
    nested: bool,
    symbols: std.array_hash_map.String(Symbol) = .empty,
    /// In the order of the source.
    children: std.ArrayList(*Scope) = .empty,
    comprehension: Comprehension = .none,
    /// The comprehension runs in the frame of the scope around it, and its
    /// names are among that scope's symbols too.
    inlined: bool = false,
    is_async: bool = false,
    /// The class around, for `mangle`.
    private: ?[]const u8 = null,
    /// In the type parameters of a class only these private names are mangled.
    mangled: ?*std.array_hash_map.String(void) = null,

    // What only the passes need.

    /// Names are looked up in the class around it first.
    sees_class: bool = false,
    in_unevaluated_annotation: bool = false,
    in_condition: bool = false,
    in_try: bool = false,
    has_conditional_annotations: bool = false,
    is_iteration_target: bool = false,
    /// How many iterables of comprehensions are around the current node.
    iterables: u32 = 0,
    annotations: ?*Scope = null,
    /// The scope is about types, and this says how in errors.
    description: []const u8 = "",
    /// Where `global` and `nonlocal` first name something.
    declarations: std.array_hash_map.String(ast.Position) = .empty,

    pub const Kind = enum {
        module,
        class,
        function,
        annotation,
        type_alias,
        type_parameters,
        type_variable,

        /// The variables of such a scope are visible in the scopes in it.
        pub fn isFunction(self: Kind) bool {
            return self != .module and self != .class;
        }
    };

    pub const Node = union(enum) { none, stmt: *const ast.Stmt, expr: *const ast.Expr };

    pub const Comprehension = enum { none, list, set, dict, generator };

    fn flagsOf(self: *const Scope, name: []const u8) Flags {
        return if (self.symbols.get(name)) |symbol| symbol.flags else .empty;
    }
};

pub const Table = struct {
    module: *Scope,
    /// The scopes of comprehensions and lambdas.
    of_node: std.AutoHashMapUnmanaged(*const ast.Expr, *Scope),
};

pub const Result = union(enum) {
    table: Table,
    failure: ast.Failure,
};

/// The name that `__name` stands for in `scope`, which depends on the class
/// around it.
pub fn mangle(arena: Allocator, scope: *const Scope, name: []const u8) Allocator.Error![]const u8 {
    const class = std.mem.trimStart(u8, scope.private orelse return name, "_");
    if (class.len == 0 or !std.mem.startsWith(u8, name, "__") or std.mem.endsWith(u8, name, "__")) return name;
    // An imported module.
    if (std.mem.findScalar(u8, name, '.') != null) return name;
    if (scope.mangled) |names| if (!names.contains(name)) return name;
    return std.mem.concat(arena, u8, &.{ "_", class, name });
}

/// The function whose variable `name` means in `start` or in a scope in it.
pub fn owner(start: ?*Scope, name: []const u8) ?*Scope {
    var next = start;
    while (next) |scope| : (next = scope.parent) switch (scope.kind) {
        .module => return null,
        .class => if (class_cells.has(name)) return scope,
        else => {
            const symbol = scope.symbols.get(name) orelse continue;
            if (symbol.of_comprehension) continue;
            if (symbol.flags.contains(.declared_global)) return null;
            if (symbol.flags.contains(.declared_nonlocal)) continue;
            if (symbol.isBound()) return scope;
        },
    };
    return null;
}

/// The result lives in `arena`, and its strings are those of the tree.
pub fn analyze(arena: Allocator, module: ast.Module) Allocator.Error!Result {
    var builder: Builder = .{ .arena = arena };
    const table = builder.build(module) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Invalid => return .{ .failure = builder.failure },
    };
    try unbound.mark(arena, table);
    return .{ .table = table };
}

const Error = error{ Invalid, OutOfMemory };

/// The names that the compiler itself puts into scopes start with a dot.
const annotation_format = ".format";
const iterable = ".0";
const class_dictionary = "__classdict__";
const conditional_annotations = "__conditional_annotations__";
/// Variables that every class offers to the functions in it.
const class_cells: std.StaticStringMap(void) = .initComptime(.{ .{"__class__"}, .{class_dictionary}, .{conditional_annotations} });

const Builder = struct {
    arena: Allocator,
    current: *Scope = undefined,
    module: *Scope = undefined,
    of_node: std.AutoHashMapUnmanaged(*const ast.Expr, *Scope) = .empty,
    /// `from __future__ import annotations`: they are never evaluated.
    postponed_annotations: bool = false,
    future_imports_allowed: bool = true,
    failure: ast.Failure = undefined,

    fn fail(self: *Builder, at: ast.Position, comptime format: []const u8, args: anytype) Error {
        self.failure = .{
            .type = "SyntaxError",
            .message = try std.fmt.allocPrint(self.arena, format, args),
            .line = at.lineno,
            // CPython counts bytes here, although it calls them characters.
            .column = at.col_offset +| 1,
        };
        return error.Invalid;
    }

    fn build(self: *Builder, tree: ast.Module) Error!Table {
        self.module = try self.newScope(.module, "top", 0);
        self.current = self.module;
        const imports = try self.futureImports(tree.body);
        try self.visit(tree.body[0..imports]);
        self.future_imports_allowed = false;
        try self.visit(tree.body[imports..]);
        _ = try self.decide(self.module, null);
        return .{ .module = self.module, .of_node = self.of_node };
    }

    /// Reads the features at the start of the file and returns the number of
    /// statements up to there.
    fn futureImports(self: *Builder, body: []const ast.Stmt) Error!usize {
        const Feature = enum {
            nested_scopes,
            generators,
            division,
            absolute_import,
            with_statement,
            print_function,
            unicode_literals,
            barry_as_FLUFL,
            generator_stop,
            annotations,
        };
        for (body, 0..) |stmt, i| switch (stmt.kind) {
            .Expr => |docstring| if (i != 0 or docstring.value.kind != .Constant or docstring.value.kind.Constant.value != .str) return i,
            .ImportFrom => |import| {
                if (!isFuture(import)) return i;
                if (import.is_lazy) return self.fail(stmt.position, "lazy from __future__ import is not allowed", .{});
                for (import.names) |alias| {
                    if (std.mem.eql(u8, alias.name, "braces")) return self.fail(alias.position, "not a chance", .{});
                    const feature = std.meta.stringToEnum(Feature, alias.name) orelse
                        return self.fail(alias.position, "future feature {s} is not defined", .{alias.name});
                    if (feature == .annotations) self.postponed_annotations = true;
                }
            },
            else => return i,
        };
        return body.len;
    }

    fn isFuture(import: ast.Stmt.ImportFrom) bool {
        return import.level == 0 and std.mem.eql(u8, import.module orelse "", "__future__");
    }

    // Scopes.

    fn newScope(self: *Builder, kind: Scope.Kind, name: []const u8, line: u32) Error!*Scope {
        const scope = try self.arena.create(Scope);
        scope.* = .{ .kind = kind, .name = name, .line = line, .parent = null, .nested = false };
        return scope;
    }

    /// `leave` has to follow.
    fn enter(self: *Builder, kind: Scope.Kind, name: []const u8, line: u32) Error!*Scope {
        const scope = try self.newScope(kind, name, line);
        const parent = self.current;
        scope.parent = parent;
        scope.nested = parent.nested or parent.kind.isFunction();
        scope.iterables = parent.iterables;
        scope.mangled = parent.mangled;
        scope.private = parent.private;
        if (!(kind == .annotation and self.postponed_annotations)) try parent.children.append(self.arena, scope);
        self.current = scope;
        return scope;
    }

    fn leave(self: *Builder) void {
        self.current = self.current.parent.?;
    }

    /// For a scope whose names can be those of the class around it.
    fn enterInClass(self: *Builder, kind: Scope.Kind, name: []const u8, line: u32) Error!*Scope {
        const in_class = self.current.kind == .class or self.current.sees_class;
        const scope = try self.enter(kind, name, line);
        if (in_class) try self.seeClass();
        return scope;
    }

    fn seeClass(self: *Builder) Error!void {
        self.current.sees_class = true;
        try self.add(class_dictionary, .referenced, undefined);
    }

    /// For a scope that is a function with the parameter `format`.
    fn enterLazy(self: *Builder, kind: Scope.Kind, name: []const u8, line: u32, description: []const u8) Error!*Scope {
        const scope = try self.enterInClass(kind, name, line);
        scope.description = description;
        try self.add(annotation_format, .parameter, undefined);
        try self.add(annotation_format, .referenced, undefined);
        return scope;
    }

    // Names.

    /// Adds `flag` to a name of the current scope.
    fn add(self: *Builder, name: []const u8, flag: Flag, at: ast.Position) Error!void {
        if (bound.contains(flag)) try self.checkAssignable(name, at);
        try self.addTo(self.current, name, flag, at);
    }

    fn checkAssignable(self: *Builder, name: []const u8, at: ast.Position) Error!void {
        if (std.mem.eql(u8, name, "__debug__")) return self.fail(at, "cannot assign to __debug__", .{});
    }

    fn addTo(self: *Builder, scope: *Scope, written: []const u8, flag: Flag, at: ast.Position) Error!void {
        const name = try self.mangled(written);
        const entry = try scope.symbols.getOrPutValue(self.arena, name, .{});
        const flags = &entry.value_ptr.flags;
        if (flags.contains(flag)) switch (flag) {
            .parameter => return self.fail(at, "duplicate parameter '{s}' in function definition", .{written}),
            .type_parameter => return self.fail(at, "duplicate type parameter '{s}'", .{written}),
            else => {},
        };
        flags.insert(flag);
        if (scope.is_iteration_target) {
            if (flags.contains(.declared_global) or flags.contains(.declared_nonlocal))
                return self.fail(at, "comprehension inner loop cannot rebind assignment expression target '{s}'", .{written});
            flags.insert(.iteration_variable);
        }
        if (flag == .declared_global) {
            const global = try self.module.symbols.getOrPutValue(self.arena, name, .{});
            global.value_ptr.flags.insert(.declared_global);
        }
    }

    fn mangled(self: *Builder, name: []const u8) Error![]const u8 {
        return mangle(self.arena, self.current, name);
    }

    fn declare(self: *Builder, names: []const []const u8, flag: Flag, at: ast.Position) Error!void {
        const keyword: []const u8 = if (flag == .declared_global) "global" else "nonlocal";
        for (names) |written| {
            const name = try self.mangled(written);
            const flags = self.current.flagsOf(name);
            if (flags.contains(.parameter)) return self.fail(at, "name '{s}' is parameter and {s}", .{ written, keyword });
            if (flags.contains(.referenced)) return self.fail(at, "name '{s}' is used prior to {s} declaration", .{ written, keyword });
            if (flags.contains(.annotated)) return self.fail(at, "annotated name '{s}' can't be {s}", .{ written, keyword });
            if (flags.contains(.assigned)) return self.fail(at, "name '{s}' is assigned to before {s} declaration", .{ written, keyword });
            try self.add(written, flag, at);
            _ = try self.current.declarations.getOrPutValue(self.arena, name, at);
        }
    }

    // The tree.

    /// Visits a node, a list or an optional one. The parts of a node without
    /// a function of its own are visited in the order of its fields.
    fn visit(self: *Builder, node: anytype) Error!void {
        const T = @TypeOf(node);
        switch (T) {
            []const u8, bool, u32, ast.Position, ast.Literal => return,
            *const ast.Stmt => return self.statement(node),
            *const ast.Expr => return self.expression(node),
            *const ast.Pattern => return self.pattern(node),
            *const ast.TypeParam => return self.typeParameter(node),
            *const ast.ExceptHandler => {
                try self.visit(node.type);
                if (node.name) |name| {
                    try self.add(name, .assigned, node.position);
                    // At the end of the handler.
                    try self.noteDeletion(name);
                }
                return self.visit(node.body);
            },
            *const ast.Keyword => {
                if (node.arg) |name| try self.checkAssignable(name, node.position);
                return self.visit(node.value);
            },
            else => {},
        }
        switch (@typeInfo(T)) {
            .@"enum", .void => {},
            .optional => if (node) |some| try self.visit(some),
            .pointer => |pointer| switch (pointer.size) {
                .one => try self.visit(node.*),
                else => for (node) |*item| {
                    if (@typeInfo(pointer.child) == .optional) try self.visit(item.*) else try self.visit(item);
                },
            },
            .@"struct" => |info| inline for (info.field_names) |name| try self.visit(@field(node, name)),
            else => comptime unreachable,
        }
    }

    fn statement(self: *Builder, stmt: *const ast.Stmt) Error!void {
        const at = stmt.position;
        const scope = self.current;
        const condition = scope.in_condition;
        defer scope.in_condition = condition;
        switch (stmt.kind) {
            .FunctionDef, .AsyncFunctionDef => |function| {
                try self.add(function.name, .assigned, at);
                try self.visit(function.args.defaults);
                try self.visit(function.args.kw_defaults);
                try self.visit(function.decorator_list);
                if (function.type_params.len != 0) {
                    _ = try self.enterTypeParameters(function.name, at.lineno);
                    try self.add(".defaults", .parameter, at);
                    for (function.args.kw_defaults) |default| if (default != null) {
                        try self.add(".kwdefaults", .parameter, at);
                        break;
                    };
                    try self.visit(function.type_params);
                }
                try self.signature(function, at.lineno);
                const inner = try self.enter(.function, function.name, at.lineno);
                inner.is_async = stmt.kind == .AsyncFunctionDef;
                inner.mangled = null;
                inner.node = .{ .stmt = stmt };
                try self.parameters(function.args);
                try self.visit(function.body);
                self.leave();
                if (function.type_params.len != 0) self.leave();
            },
            .ClassDef => |class| {
                try self.add(class.name, .assigned, at);
                try self.visit(class.decorator_list);
                if (class.type_params.len != 0) {
                    const parameter_scope = try self.enterTypeParameters(class.name, at.lineno);
                    for ([_][]const u8{ ".type_params", ".generic_base" }) |name| {
                        try self.add(name, .assigned, at);
                        try self.add(name, .referenced, at);
                    }
                    parameter_scope.private = class.name;
                    parameter_scope.mangled = try self.arena.create(std.array_hash_map.String(void));
                    parameter_scope.mangled.?.* = .empty;
                    try self.visit(class.type_params);
                }
                try self.visit(class.bases);
                try self.visit(class.keywords);
                const inner = try self.enter(.class, class.name, at.lineno);
                inner.private = class.name;
                inner.mangled = null;
                inner.node = .{ .stmt = stmt };
                if (class.type_params.len != 0) {
                    try self.add("__type_params__", .assigned, at);
                    try self.add(".type_params", .referenced, at);
                }
                try self.visit(class.body);
                self.leave();
                if (class.type_params.len != 0) self.leave();
            },
            .TypeAlias => |alias| {
                try self.visit(alias.name);
                const name = alias.name.kind.Name.id;
                if (alias.type_params.len != 0) {
                    _ = try self.enterTypeParameters(name, at.lineno);
                    try self.visit(alias.type_params);
                }
                _ = try self.enterLazy(.type_alias, name, at.lineno, "a type alias");
                try self.visit(alias.value);
                self.leave();
                if (alias.type_params.len != 0) self.leave();
            },
            .AnnAssign => |assign| {
                if (assign.target.kind == .Name) {
                    const name = assign.target.kind.Name.id;
                    const flags = scope.flagsOf(try self.mangled(name));
                    if (assign.simple and scope.kind != .module) {
                        if (flags.contains(.declared_global)) return self.fail(at, "annotated name '{s}' can't be global", .{name});
                        if (flags.contains(.declared_nonlocal)) return self.fail(at, "annotated name '{s}' can't be nonlocal", .{name});
                    }
                    if (assign.simple) try self.add(name, .annotated, assign.target.position);
                    if (assign.simple or assign.value != null) try self.add(name, .assigned, assign.target.position);
                } else try self.visit(assign.target);
                try self.annotation(assign.annotation);
                try self.visit(assign.value);
            },
            .Global => |names| try self.declare(names.names, .declared_global, at),
            .Nonlocal => |names| try self.declare(names.names, .declared_nonlocal, at),
            .Import => |import| {
                if (import.is_lazy) try self.checkLazy("import", at);
                for (import.names) |alias| {
                    const whole = alias.asname orelse alias.name;
                    const end = if (alias.asname == null) std.mem.findScalar(u8, whole, '.') else null;
                    try self.add(whole[0 .. end orelse whole.len], .imported, alias.position);
                }
            },
            .ImportFrom => |import| {
                if (import.is_lazy) try self.checkLazy("from ... import", at);
                if (isFuture(import) and !self.future_imports_allowed)
                    return self.fail(at, "from __future__ imports must occur at the beginning of the file", .{});
                for (import.names) |alias| {
                    if (!std.mem.eql(u8, alias.name, "*")) {
                        try self.add(alias.asname orelse alias.name, .imported, alias.position);
                        continue;
                    }
                    if (import.is_lazy) return self.fail(at, "lazy from ... import * is not allowed", .{});
                    if (scope.kind != .module) return self.fail(alias.position, "import * only allowed at module level", .{});
                }
            },
            .Try, .TryStar => |node| {
                scope.in_condition = true;
                const in_try = scope.in_try;
                defer scope.in_try = in_try;
                scope.in_try = true;
                try self.visit(node.body);
                try self.visit(node.handlers);
                try self.visit(node.@"orelse");
                try self.visit(node.finalbody);
            },
            .AsyncFor => |loop| {
                if (!self.inAsync()) return self.fail(at, "'async for' outside async function", .{});
                scope.in_condition = true;
                try self.visit(loop);
            },
            .AsyncWith => |with| {
                if (!self.inAsync()) return self.fail(at, "'async with' outside async function", .{});
                scope.in_condition = true;
                try self.visit(with);
            },
            inline .For, .While, .If, .With, .Match => |node| {
                scope.in_condition = true;
                try self.visit(node);
            },
            inline else => |node| try self.visit(node),
        }
    }

    fn inAsync(self: *Builder) bool {
        return self.current.kind.isFunction() and self.current.is_async;
    }

    fn checkLazy(self: *Builder, what: []const u8, at: ast.Position) Error!void {
        const where = if (self.current.in_try)
            "try/except blocks"
        else if (self.current.kind == .class)
            "classes"
        else if (self.current.kind != .module)
            "functions"
        else
            return;
        return self.fail(at, "lazy {s} not allowed inside {s}", .{ what, where });
    }

    fn enterTypeParameters(self: *Builder, name: []const u8, line: u32) Error!*Scope {
        const in_class = self.current.kind == .class;
        const scope = try self.enter(.type_parameters, name, line);
        scope.description = "the definition of a generic";
        if (in_class) try self.seeClass();
        return scope;
    }

    fn typeParameter(self: *Builder, parameter: *const ast.TypeParam) Error!void {
        const at = parameter.position;
        const name = switch (parameter.kind) {
            inline else => |kind| kind.name,
        };
        if (std.mem.eql(u8, name, class_dictionary))
            return self.fail(at, "reserved name '{s}' cannot be used for type parameter", .{name});
        if (self.current.mangled) |names| try names.put(self.arena, name, {});
        try self.add(name, .type_parameter, at);
        try self.add(name, .assigned, at);
        switch (parameter.kind) {
            .TypeVar => |variable| {
                if (variable.bound) |limit| {
                    const is_tuple = limit.kind == .Tuple;
                    try self.typeVariable(name, limit, if (is_tuple) "a TypeVar constraint" else "a TypeVar bound");
                }
                if (variable.default_value) |default| try self.typeVariable(name, default, "a TypeVar default");
            },
            .ParamSpec => |other| if (other.default_value) |default| try self.typeVariable(name, default, "a ParamSpec default"),
            .TypeVarTuple => |other| if (other.default_value) |default| try self.typeVariable(name, default, "a TypeVarTuple default"),
        }
    }

    fn typeVariable(self: *Builder, name: []const u8, value: *const ast.Expr, description: []const u8) Error!void {
        _ = try self.enterLazy(.type_variable, name, value.position.lineno, description);
        try self.visit(value);
        self.leave();
    }

    /// The scope of the annotations of a function, which exists without any too.
    fn signature(self: *Builder, function: ast.Stmt.FunctionDef, line: u32) Error!void {
        _ = try self.enterLazy(.annotation, "__annotate__", line, "an annotation");
        const args = function.args;
        for ([_][]const ast.Arg{ args.posonlyargs, args.args }) |list| for (list) |arg| try self.visit(arg.annotation);
        for ([_]?*const ast.Arg{ args.vararg, args.kwarg }) |arg| if (arg) |some| try self.visit(some.annotation);
        for (args.kwonlyargs) |arg| try self.visit(arg.annotation);
        try self.visit(function.returns);
        self.leave();
    }

    /// The annotation of a variable. All those of a scope share one.
    fn annotation(self: *Builder, value: *const ast.Expr) Error!void {
        const scope = self.current;
        // A module can fail halfway, so what is annotated depends on that.
        if ((scope.kind == .module or (scope.kind == .class and scope.in_condition)) and !scope.has_conditional_annotations) {
            scope.has_conditional_annotations = true;
            try self.add(conditional_annotations, .referenced, value.position);
        }
        if (scope.annotations) |existing| {
            self.current = existing;
        } else {
            scope.annotations = try self.enterLazy(.annotation, "__annotate__", value.position.lineno, "an annotation");
        }
        self.current.in_unevaluated_annotation = scope.kind == .function;
        try self.visit(value);
        self.leave();
    }

    fn parameters(self: *Builder, args: *const ast.Arguments) Error!void {
        for ([_][]const ast.Arg{ args.posonlyargs, args.args, args.kwonlyargs }) |list| {
            for (list) |arg| try self.add(arg.arg, .parameter, arg.position);
        }
        for ([_]?*const ast.Arg{ args.vararg, args.kwarg }) |arg| {
            if (arg) |some| try self.add(some.arg, .parameter, some.position);
        }
    }

    fn expression(self: *Builder, expr: *const ast.Expr) Error!void {
        const at = expr.position;
        const scope = self.current;
        switch (expr.kind) {
            .Name => |name| switch (name.ctx) {
                .Load => {
                    if (scope.in_unevaluated_annotation) return;
                    try self.add(name.id, .referenced, at);
                    // super() without arguments finds the class in this cell.
                    if (scope.kind.isFunction() and std.mem.eql(u8, name.id, "super")) try self.add("__class__", .referenced, at);
                },
                .Store => try self.add(name.id, .assigned, at),
                .Del => {
                    try self.checkDeletable(name.id, at);
                    try self.add(name.id, .assigned, at);
                    try self.noteDeletion(name.id);
                },
            },
            .Attribute => |attribute| {
                switch (attribute.ctx) {
                    .Load => {},
                    .Store => try self.checkAssignable(attribute.attr, at),
                    .Del => try self.checkDeletable(attribute.attr, at),
                }
                try self.visit(attribute.value);
            },
            .NamedExpr => |named| {
                try self.checkOutsideTypes("named expression", at);
                if (scope.iterables != 0)
                    return self.fail(at, "assignment expression cannot be used in a comprehension iterable expression", .{});
                if (scope.comprehension != .none) try self.assignOutside(named.target);
                try self.visit(named.value);
                try self.visit(named.target);
            },
            .Lambda => |lambda| {
                try self.visit(lambda.args.defaults);
                try self.visit(lambda.args.kw_defaults);
                const inner = try self.enter(.function, "<lambda>", at.lineno);
                inner.node = .{ .expr = expr };
                try self.of_node.put(self.arena, expr, inner);
                try self.parameters(lambda.args);
                try self.visit(lambda.body);
                self.leave();
            },
            .ListComp => |comp| try self.comprehension(expr, .list, comp.generators, comp.elt, null),
            .SetComp => |comp| try self.comprehension(expr, .set, comp.generators, comp.elt, null),
            .GeneratorExp => |comp| try self.comprehension(expr, .generator, comp.generators, comp.elt, null),
            .DictComp => |comp| try self.comprehension(expr, .dict, comp.generators, comp.key, comp.value),
            .Yield => |yield| {
                try self.checkOutsideTypes("yield expression", at);
                try self.visit(yield.value);
                try self.checkYield(at);
            },
            .YieldFrom => |yield| {
                try self.checkOutsideTypes("yield expression", at);
                try self.visit(yield.value);
                try self.checkYield(at);
            },
            .Await => |wait| {
                try self.checkOutsideTypes("await expression", at);
                if (!scope.kind.isFunction()) return self.fail(at, "'await' outside function", .{});
                if (!scope.is_async and scope.comprehension == .none) return self.fail(at, "'await' outside async function", .{});
                try self.visit(wait.value);
                scope.is_async = true;
            },
            inline else => |node| try self.visit(node),
        }
    }

    fn noteDeletion(self: *Builder, name: []const u8) Error!void {
        self.current.symbols.getPtr(try self.mangled(name)).?.deleted = true;
    }

    fn checkDeletable(self: *Builder, name: []const u8, at: ast.Position) Error!void {
        if (std.mem.eql(u8, name, "__debug__")) return self.fail(at, "cannot delete __debug__", .{});
    }

    fn checkOutsideTypes(self: *Builder, what: []const u8, at: ast.Position) Error!void {
        const where = self.current.description;
        if (where.len != 0) return self.fail(at, "{s} cannot be used within {s}", .{ what, where });
    }

    fn checkYield(self: *Builder, at: ast.Position) Error!void {
        const where = switch (self.current.comprehension) {
            .none => return,
            .generator => "generator expression",
            inline else => |kind| @tagName(kind) ++ " comprehension",
        };
        return self.fail(at, "'yield' inside {s}", .{where});
    }

    /// `:=` in a comprehension assigns to a variable of the scope around it.
    fn assignOutside(self: *Builder, target: *const ast.Expr) Error!void {
        const written = target.kind.Name.id;
        const at = target.position;
        const name = try self.mangled(written);
        var scope = self.current;
        while (scope.comprehension != .none or scope.kind == .annotation) : (scope = scope.parent.?) {
            const flags = scope.flagsOf(name);
            if (flags.contains(.iteration_variable) and flags.contains(.assigned))
                return self.fail(at, "assignment expression cannot rebind comprehension iteration variable '{s}'", .{written});
        }
        const place = switch (scope.kind) {
            .module, .function => {
                const is_global = scope.kind == .module or scope.flagsOf(name).contains(.declared_global);
                try self.add(written, if (is_global) .declared_global else .declared_nonlocal, at);
                _ = try self.current.declarations.getOrPutValue(self.arena, name, at);
                if (scope.kind == .function) try self.addTo(scope, written, .assigned, at);
                return;
            },
            .class => "in a class body",
            .type_parameters => "within the definition of a generic",
            .type_alias => "in a type alias",
            .type_variable => "in a TypeVar bound",
            .annotation => unreachable,
        };
        return self.fail(at, "assignment expression within a comprehension cannot be used {s}", .{place});
    }

    fn comprehension(
        self: *Builder,
        expr: *const ast.Expr,
        kind: Scope.Comprehension,
        generators: []const ast.Comprehension,
        element: *const ast.Expr,
        value: ?*const ast.Expr,
    ) Error!void {
        const outer = self.current;
        // The first iterable is evaluated outside.
        outer.iterables += 1;
        try self.visit(generators[0].iter);
        outer.iterables -= 1;

        const name = switch (kind) {
            .none => unreachable,
            .list => "<listcomp>",
            .set => "<setcomp>",
            .dict => "<dictcomp>",
            .generator => "<genexpr>",
        };
        const inner = try self.enter(.function, name, expr.position.lineno);
        inner.node = .{ .expr = expr };
        try self.of_node.put(self.arena, expr, inner);
        inner.comprehension = kind;
        try self.add(iterable, .parameter, expr.position);
        for (generators, 0..) |generator, i| {
            inner.is_iteration_target = true;
            try self.visit(generator.target);
            inner.is_iteration_target = false;
            if (i != 0) {
                inner.iterables += 1;
                try self.visit(generator.iter);
                inner.iterables -= 1;
            }
            try self.visit(generator.ifs);
            if (generator.is_async) inner.is_async = true;
        }
        try self.visit(value);
        try self.visit(element);
        self.leave();
        if (inner.is_async and kind != .generator) {
            if (!self.inAsync() and outer.comprehension == .none)
                return self.fail(expr.position, "asynchronous comprehension outside of an asynchronous function", .{});
            outer.is_async = true;
        }
    }

    fn pattern(self: *Builder, node: *const ast.Pattern) Error!void {
        switch (node.kind) {
            .MatchStar => |star| if (star.name) |name| try self.add(name, .assigned, node.position),
            .MatchAs => |as| {
                try self.visit(as.pattern);
                if (as.name) |name| try self.add(name, .assigned, node.position);
            },
            .MatchMapping => |mapping| {
                try self.visit(mapping.keys);
                try self.visit(mapping.patterns);
                if (mapping.rest) |name| try self.add(name, .assigned, node.position);
            },
            .MatchClass => |class| {
                try self.visit(class.cls);
                try self.visit(class.patterns);
                for (class.kwd_attrs, class.kwd_patterns) |name, value| try self.checkAssignable(name, value.position);
                try self.visit(class.kwd_patterns);
            },
            inline else => |kind| try self.visit(kind),
        }
    }

    // The second pass.

    const Names = std.array_hash_map.String(void);

    /// Decides for `scope` and what is in it, and returns which variables of
    /// outer scopes they need. `class` is the class whose names `scope` sees.
    fn decide(self: *Builder, scope: *Scope, class: ?*Scope) Error!Names {
        for (scope.symbols.keys(), scope.symbols.values()) |name, *symbol| {
            symbol.access = try self.access(scope, class, name, symbol.*);
        }

        var free: Names = .empty;
        var cells: Names = .empty;
        for (scope.children.items) |child| {
            var needed = try self.decide(child, if (!child.sees_class) null else if (scope.kind == .class) scope else class);
            if (child.comprehension != .none and child.comprehension != .generator and !scope.sees_class) {
                child.inlined = true;
                try self.inlineNames(scope, child, &needed, &cells);
            }
            for (needed.keys()) |name| try free.put(self.arena, name, {});
        }

        if (scope.kind == .class) {
            for (class_cells.keys()) |name| _ = free.swapRemove(name);
        } else if (scope.kind != .module) {
            for (scope.symbols.keys(), scope.symbols.values()) |name, *symbol| {
                if (symbol.access != .local or !(free.contains(name) or cells.contains(name))) continue;
                symbol.access = .cell;
                _ = free.swapRemove(name);
            }
        }
        for (cells.keys()) |name| scope.symbols.getPtr(name).?.flags.insert(.comprehension_cell);
        for (free.keys()) |name| {
            if (scope.symbols.getPtr(name)) |symbol| {
                if (scope.kind == .class or scope.sees_class) symbol.flags.insert(.free_in_class);
            } else if (owner(scope.parent, name) != null) {
                try scope.symbols.put(self.arena, name, .{ .access = .free });
            }
        }
        for (scope.symbols.keys(), scope.symbols.values()) |name, symbol| {
            if (symbol.access == .free) try free.put(self.arena, name, {});
        }
        return free;
    }

    fn access(self: *Builder, scope: *Scope, class: ?*Scope, name: []const u8, symbol: Symbol) Error!Access {
        const flags = symbol.flags;
        if (flags.contains(.declared_global)) {
            if (flags.contains(.declared_nonlocal)) return self.failAt(scope, name, "name '{s}' is nonlocal and global");
            return .explicit_global;
        }
        if (flags.contains(.declared_nonlocal)) {
            if (scope.kind == .module) return self.failAt(scope, name, "nonlocal declaration not allowed at module level");
            const outer = owner(scope.parent, name) orelse return self.failAt(scope, name, "no binding for nonlocal '{s}' found");
            if (outer.flagsOf(name).contains(.type_parameter) and !isHiddenByClass(scope, outer, name))
                return self.failAt(scope, name, "nonlocal binding not allowed for type parameter '{s}'");
            return .free;
        }
        if (symbol.isBound()) return .local;
        if (class) |around| if (around.symbols.get(name)) |seen| {
            if (seen.flags.contains(.declared_global)) return .explicit_global;
            // The class has it, or else only a global can be meant.
            if (seen.isBound() and !seen.flags.contains(.declared_nonlocal)) return .global;
        };
        return if (owner(scope.parent, name) != null) .free else .global;
    }

    /// CPython forgets that the variable of `outer` is a type parameter when a
    /// class in between has the name too, and so allows `nonlocal` for it.
    fn isHiddenByClass(scope: *const Scope, outer: *const Scope, name: []const u8) bool {
        var next = scope.parent.?;
        while (next != outer) : (next = next.parent.?) {
            const symbol = next.symbols.get(name) orelse continue;
            if (symbol.of_comprehension) continue;
            const flags = symbol.flags;
            if (flags.intersectWith(bound).count() != 0 and !flags.contains(.declared_global) and !flags.contains(.declared_nonlocal)) return true;
        }
        return false;
    }

    fn failAt(self: *Builder, scope: *Scope, name: []const u8, comptime format: []const u8) Error {
        const at = scope.declarations.get(name).?;
        if (comptime std.mem.find(u8, format, "{s}") == null) return self.fail(at, format, .{});
        return self.fail(at, format, .{name});
    }

    /// Makes the names of an inlined comprehension names of `scope`. `needed`
    /// are the variables that the comprehension takes from outside.
    fn inlineNames(self: *Builder, scope: *Scope, inner: *Scope, needed: *Names, cells: *Names) Error!void {
        for (inner.symbols.keys(), inner.symbols.values()) |name, symbol| {
            if (std.mem.eql(u8, name, iterable)) continue;
            if (symbol.access == .cell or symbol.flags.contains(.comprehension_cell)) try cells.put(self.arena, name, {});
            if (scope.symbols.getPtr(name)) |existing| {
                // What was outside of the comprehension is now inside, unless
                // a function in it needs it.
                if (scope.kind == .class) continue;
                if (symbol.access == .free and symbol.flags.contains(.referenced)) existing.flags.insert(.referenced);
                if (!existing.isBound()) continue;
                if (!isFreeInChild(inner, name)) _ = needed.swapRemove(name);
                continue;
            }
            var merged = symbol;
            merged.of_comprehension = true;
            if (symbol.access == .free and scope.kind == .class and class_cells.has(name)) {
                merged.access = .global;
                _ = needed.swapRemove(name);
            }
            try scope.symbols.put(self.arena, name, merged);
        }
    }

    fn isFreeInChild(scope: *const Scope, name: []const u8) bool {
        for (scope.children.items) |child| {
            if (child.inlined) {
                if (isFreeInChild(child, name)) return true;
            } else if (child.symbols.get(name)) |symbol| {
                if (symbol.access == .free) return true;
            }
        }
        return false;
    }
};

/// Writes the scopes, one line for each and one for each of its names. An
/// inlined comprehension has none, as in CPython's `symtable`.
pub fn dump(arena: Allocator, scope: *const Scope, out: *Writer) (Writer.Error || Allocator.Error)!void {
    try write(arena, scope, 0, out);
}

fn write(arena: Allocator, scope: *const Scope, depth: usize, out: *Writer) (Writer.Error || Allocator.Error)!void {
    if (!scope.inlined) {
        try out.splatByteAll(' ', 2 * depth);
        try words(out, scope.kind);
        try out.print(" {s} line {d}{s}\n", .{ scope.name, scope.line, if (scope.nested) " nested" else "" });
        const names = try arena.dupe([]const u8, scope.symbols.keys());
        std.mem.sort([]const u8, names, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
        for (names) |name| {
            const symbol = scope.symbols.get(name).?;
            try out.splatByteAll(' ', 2 * depth);
            try out.print("  .{s}: ", .{name});
            try words(out, symbol.access);
            var flags = symbol.flags.iterator();
            while (flags.next()) |flag| {
                try out.writeAll(", ");
                try words(out, flag);
            }
            if (isMaybeUnbound(scope, name)) try out.writeAll(", maybe unbound");
            try out.writeByte('\n');
        }
    }
    for (scope.children.items) |child| try write(arena, child, if (scope.inlined) depth else depth + 1, out);
}

fn words(out: *Writer, tag: anytype) Writer.Error!void {
    for (@tagName(tag)) |c| try out.writeByte(if (c == '_') ' ' else c);
}

fn isMaybeUnbound(scope: *const Scope, name: []const u8) bool {
    if (scope.symbols.get(name)) |symbol| if (symbol.maybe_unbound) return true;
    for (scope.children.items) |child| {
        if (child.inlined and isMaybeUnbound(child, name)) return true;
    }
    return false;
}
