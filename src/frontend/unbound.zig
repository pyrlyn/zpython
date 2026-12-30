//! Marks the variables that a function can read or delete while they have no
//! value. All other reads need no check.
//!
//! One walk over each function keeps the set of variables that may have no
//! value at that point. A variable only gets into the set by a deletion, so
//! in loops, handlers and `finally`, which have several ways in, the set is
//! the one before plus every variable that the function deletes anywhere.
//! That can be too large, and then costs a check, but never too small.

const std = @import("std");
const ast = @import("ast.zig");
const scopes = @import("scopes.zig");
const Allocator = std.mem.Allocator;
const Error = Allocator.Error;
const Scope = scopes.Scope;
const Symbol = scopes.Symbol;
const Set = std.bit_set.Dynamic;

pub fn mark(arena: Allocator, table: scopes.Table) Error!void {
    try noteDeletions(table.module);
    try markIn(arena, table, table.module);
}

/// `del` in an inner function deletes the variable of the outer one.
fn noteDeletions(scope: *Scope) Error!void {
    for (scope.symbols.keys(), scope.symbols.values()) |name, symbol| {
        if (!symbol.deleted or symbol.access != .free) continue;
        const owner = scopes.owner(scope.parent, name) orelse continue;
        owner.symbols.getPtr(name).?.deleted = true;
    }
    for (scope.children.items) |child| try noteDeletions(child);
}

fn markIn(arena: Allocator, table: scopes.Table, scope: *Scope) Error!void {
    if (scope.kind == .function) {
        // An inner function can run at any time, so the walk says nothing
        // about the variables that it shares.
        for (scope.symbols.values()) |*symbol| {
            if (symbol.access == .cell) symbol.maybe_unbound = symbol.deleted or !symbol.flags.contains(.parameter);
        }
        if (!scope.inlined) {
            var walk: Walk = .{ .arena = arena, .table = table, .scope = scope };
            try walk.function();
        }
    }
    for (scope.children.items) |child| try markIn(arena, table, child);
}

const Loop = struct {
    /// What may have no value where a `break` leaves. Null without one.
    breaks: ?Set = null,
    /// How many `finally` are around the loop.
    finals: u32,
};

const Walk = struct {
    arena: Allocator,
    table: scopes.Table,
    /// The function, or an inlined comprehension in it.
    scope: *Scope,
    index_of: std.AutoHashMapUnmanaged(*const Symbol, usize) = .empty,
    deletable: Set = .{},
    /// What may have no value here. Null where no execution gets to.
    state: ?Set = null,
    loop: ?*Loop = null,
    finals: u32 = 0,

    fn function(self: *Walk) Error!void {
        try self.number(self.scope);
        const count = self.index_of.count();
        if (count == 0) return;
        self.deletable = try .initEmpty(self.arena, count);
        self.state = try .initFull(self.arena, count);
        var indices = self.index_of.iterator();
        while (indices.next()) |entry| {
            const symbol = entry.key_ptr.*;
            if (symbol.deleted) self.deletable.set(entry.value_ptr.*);
            if (symbol.flags.contains(.parameter)) self.state.?.unset(entry.value_ptr.*);
        }
        switch (self.scope.node) {
            .none => unreachable,
            .stmt => |stmt| switch (stmt.kind) {
                .FunctionDef, .AsyncFunctionDef => |definition| try self.visit(definition.body),
                else => unreachable,
            },
            .expr => |expr| switch (expr.kind) {
                .Lambda => |lambda| try self.visit(lambda.body),
                .GeneratorExp, .ListComp, .SetComp => |comp| try self.generate(comp.generators, comp.elt, null),
                .DictComp => |comp| try self.generate(comp.generators, comp.key, comp.value),
                else => unreachable,
            },
        }
    }

    fn number(self: *Walk, scope: *Scope) Error!void {
        for (scope.symbols.values()) |*symbol| {
            if (symbol.access == .local) try self.index_of.put(self.arena, symbol, self.index_of.count());
        }
        for (scope.children.items) |child| if (child.inlined) try self.number(child);
    }

    // Variables.

    const Variable = struct { symbol: *Symbol, index: usize };

    /// Null for a name that is not a variable of this function alone.
    fn find(self: *Walk, written: []const u8) Error!?Variable {
        const name = try scopes.mangle(self.arena, self.scope, written);
        var scope = self.scope;
        while (true) {
            const symbol = scope.symbols.getPtr(name) orelse return null;
            if (self.index_of.get(symbol)) |index| return .{ .symbol = symbol, .index = index };
            if (!scope.inlined or symbol.access != .free) return null;
            scope = scope.parent.?;
        }
    }

    fn load(self: *Walk, name: []const u8) Error!void {
        const variable = try self.find(name) orelse return;
        const state = if (self.state) |*state| state else return;
        if (!state.isSet(variable.index)) return;
        variable.symbol.maybe_unbound = true;
        // After a check that did not raise it has a value.
        state.unset(variable.index);
    }

    fn store(self: *Walk, name: []const u8) Error!void {
        const variable = try self.find(name) orelse return;
        if (self.state) |*state| state.unset(variable.index);
    }

    fn delete(self: *Walk, name: []const u8) Error!void {
        const variable = try self.find(name) orelse return;
        if (self.state) |*state| state.set(variable.index);
    }

    fn copy(self: *Walk, state: ?Set) Error!?Set {
        return if (state) |set| try set.clone(self.arena) else null;
    }

    fn withDeletable(self: *Walk, state: ?Set) Error!?Set {
        var result = try self.copy(state);
        if (result) |*set| set.setUnion(self.deletable);
        return result;
    }

    /// The state where two ways meet. Changes one of the two.
    fn join(a: ?Set, b: ?Set) ?Set {
        var result = a orelse return b;
        if (b) |set| result.setUnion(set);
        return result;
    }

    // The tree, in the order of execution.

    fn visit(self: *Walk, node: anytype) Error!void {
        const T = @TypeOf(node);
        switch (T) {
            []const u8, bool, u32, ast.Position, ast.Literal, *const ast.Pattern => return,
            *const ast.Stmt => return self.statement(node),
            *const ast.Expr => return self.expression(node),
            else => {},
        }
        switch (@typeInfo(T)) {
            .@"enum" => {},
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

    fn statement(self: *Walk, stmt: *const ast.Stmt) Error!void {
        switch (stmt.kind) {
            .FunctionDef, .AsyncFunctionDef => |definition| {
                try self.visit(definition.decorator_list);
                try self.visit(definition.args.defaults);
                try self.visit(definition.args.kw_defaults);
                try self.store(definition.name);
            },
            .ClassDef => |class| {
                try self.visit(class.decorator_list);
                // With type parameters they belong to the scope of those.
                if (class.type_params.len == 0) {
                    try self.visit(class.bases);
                    try self.visit(class.keywords);
                }
                try self.store(class.name);
            },
            .TypeAlias => |alias| try self.visit(alias.name),
            .Return => |node| {
                try self.visit(node.value);
                self.state = null;
            },
            .Raise => |node| {
                try self.visit(node);
                self.state = null;
            },
            .Assign => |assign| {
                try self.visit(assign.value);
                try self.visit(assign.targets);
            },
            .AugAssign => |assign| {
                if (assign.target.kind == .Name) try self.load(assign.target.kind.Name.id);
                try self.visit(assign.value);
                try self.visit(assign.target);
            },
            .AnnAssign => |assign| {
                // Functions do not evaluate the annotation.
                try self.visit(assign.value);
                if (assign.value != null or assign.target.kind != .Name) try self.visit(assign.target);
            },
            .Assert => |assert| {
                try self.visit(assert.@"test");
                const passed = try self.copy(self.state);
                try self.visit(assert.msg);
                self.state = passed;
            },
            .Import => |import| for (import.names) |alias| {
                const name = alias.asname orelse alias.name;
                const end = std.mem.findScalar(u8, name, '.') orelse name.len;
                try self.store(name[0..end]);
            },
            .ImportFrom => |import| for (import.names) |alias| try self.store(alias.asname orelse alias.name),
            .If => |branch| {
                try self.visit(branch.@"test");
                const failed = try self.copy(self.state);
                try self.visit(branch.body);
                const taken = self.state;
                self.state = failed;
                try self.visit(branch.@"orelse");
                self.state = join(self.state, taken);
            },
            .For, .AsyncFor => |loop| {
                try self.visit(loop.iter);
                self.state = try self.withDeletable(self.state);
                try self.repeat(loop.target, loop.body, loop.@"orelse", try self.copy(self.state));
            },
            .While => |loop| {
                self.state = try self.withDeletable(self.state);
                try self.visit(loop.@"test");
                const ends = if (isTrue(loop.@"test")) null else try self.copy(self.state);
                try self.repeat(null, loop.body, loop.@"orelse", ends);
            },
            .Break => {
                // None outside of a loop, which is an error for later.
                if (self.loop) |loop| {
                    const leaves = if (self.finals == loop.finals) self.state else try self.withDeletable(self.state);
                    loop.breaks = join(loop.breaks, leaves);
                }
                self.state = null;
            },
            .Continue => self.state = null,
            .With, .AsyncWith => |with| {
                var before: ?Set = null;
                for (with.items, 0..) |item, i| {
                    try self.visit(item.context_expr);
                    if (i == 0) before = try self.withDeletable(self.state);
                    try self.visit(item.optional_vars);
                }
                try self.visit(with.body);
                // The manager can end an exception from anywhere in the body.
                self.state = join(before, self.state);
            },
            .Try, .TryStar => |node| try self.tryStatement(node),
            .Match => |match| {
                try self.visit(match.subject);
                var after: ?Set = null;
                for (match.cases) |case| {
                    const irrefutable = case.guard == null and case.pattern.kind == .MatchAs and case.pattern.kind.MatchAs.pattern == null;
                    const others = if (irrefutable) null else try self.copy(self.state);
                    try self.pattern(case.pattern);
                    try self.visit(case.guard);
                    try self.visit(case.body);
                    after = join(after, self.state);
                    self.state = others;
                }
                self.state = join(after, self.state);
            },
            .Global, .Nonlocal => {},
            inline else => |node| try self.visit(node),
        }
    }

    /// The body of a loop and what follows. `ends` is the state in which the
    /// loop ends by itself.
    fn repeat(self: *Walk, target: ?*const ast.Expr, body: []const ast.Stmt, otherwise: []const ast.Stmt, ends: ?Set) Error!void {
        var loop: Loop = .{ .finals = self.finals };
        const outer = self.loop;
        self.loop = &loop;
        try self.visit(target);
        try self.visit(body);
        self.loop = outer;
        self.state = ends;
        try self.visit(otherwise);
        self.state = join(self.state, loop.breaks);
    }

    fn isTrue(expr: *const ast.Expr) bool {
        return switch (expr.kind) {
            .Constant => |constant| switch (constant.value) {
                .True => true,
                .int => |digits| digits.len != 0,
                else => false,
            },
            else => false,
        };
    }

    fn tryStatement(self: *Walk, node: ast.Stmt.Try) Error!void {
        const raised = try self.withDeletable(self.state);
        const has_final = node.finalbody.len != 0;
        self.finals += @intFromBool(has_final);
        try self.visit(node.body);
        try self.visit(node.@"orelse");
        var after = self.state;
        for (node.handlers) |handler| {
            self.state = try self.copy(raised);
            try self.visit(handler.type);
            if (handler.name) |name| try self.store(name);
            try self.visit(handler.body);
            if (handler.name) |name| try self.delete(name);
            after = join(after, self.state);
        }
        self.finals -= @intFromBool(has_final);
        self.state = after;
        if (!has_final) return;

        self.state = raised;
        try self.visit(node.finalbody);
        if (self.state) |*state| {
            // It ran for every way out. After it only the normal one goes on.
            var normal = after orelse {
                self.state = null;
                return;
            };
            normal.setUnion(self.deletable);
            state.setIntersection(normal);
        }
    }

    fn pattern(self: *Walk, node: *const ast.Pattern) Error!void {
        switch (node.kind) {
            .MatchSingleton => {},
            .MatchValue => |match| try self.visit(match.value),
            .MatchStar => |star| if (star.name) |name| try self.store(name),
            .MatchSequence, .MatchOr => |list| for (list.patterns) |*item| try self.pattern(item),
            .MatchAs => |as| {
                if (as.pattern) |inner| try self.pattern(inner);
                if (as.name) |name| try self.store(name);
            },
            .MatchMapping => |mapping| {
                try self.visit(mapping.keys);
                for (mapping.patterns) |*item| try self.pattern(item);
                if (mapping.rest) |name| try self.store(name);
            },
            .MatchClass => |class| {
                try self.visit(class.cls);
                for (class.patterns) |*item| try self.pattern(item);
                for (class.kwd_patterns) |*item| try self.pattern(item);
            },
        }
    }

    fn expression(self: *Walk, expr: *const ast.Expr) Error!void {
        switch (expr.kind) {
            .Name => |name| switch (name.ctx) {
                .Load => try self.load(name.id),
                .Store => try self.store(name.id),
                .Del => {
                    try self.load(name.id);
                    try self.delete(name.id);
                },
            },
            .NamedExpr => |named| {
                try self.visit(named.value);
                try self.visit(named.target);
            },
            .Lambda => |lambda| {
                try self.visit(lambda.args.defaults);
                try self.visit(lambda.args.kw_defaults);
            },
            .IfExp => |choice| {
                try self.visit(choice.@"test");
                const failed = try self.copy(self.state);
                try self.visit(choice.body);
                const taken = self.state;
                self.state = failed;
                try self.visit(choice.@"orelse");
                self.state = join(self.state, taken);
            },
            // Only the first operand is always evaluated, and in a chain of
            // comparisons the first two.
            .BoolOp => |operation| {
                try self.visit(&operation.values[0]);
                const always = try self.copy(self.state);
                try self.visit(operation.values[1..]);
                self.state = always;
            },
            .Compare => |compare| {
                try self.visit(compare.left);
                try self.visit(&compare.comparators[0]);
                const always = try self.copy(self.state);
                try self.visit(compare.comparators[1..]);
                self.state = always;
            },
            .ListComp, .SetComp => |comp| try self.comprehension(expr, comp.generators, comp.elt, null),
            .DictComp => |comp| try self.comprehension(expr, comp.generators, comp.key, comp.value),
            .GeneratorExp => |comp| try self.visit(comp.generators[0].iter),
            inline else => |node| try self.visit(node),
        }
    }

    fn comprehension(
        self: *Walk,
        expr: *const ast.Expr,
        generators: []const ast.Comprehension,
        element: *const ast.Expr,
        value: ?*const ast.Expr,
    ) Error!void {
        try self.visit(generators[0].iter);
        const scope = self.table.of_node.get(expr).?;
        // Otherwise it is a function in an annotation.
        if (!scope.inlined) return;
        const before = try self.copy(self.state);
        const outer = self.scope;
        self.scope = scope;
        if (self.state) |*state| for (scope.symbols.values()) |*symbol| {
            if (self.index_of.get(symbol)) |index| state.set(index);
        };
        try self.generate(generators, element, value);
        self.scope = outer;
        self.state = before;
    }

    fn generate(self: *Walk, generators: []const ast.Comprehension, element: *const ast.Expr, value: ?*const ast.Expr) Error!void {
        for (generators, 0..) |generator, i| {
            if (i != 0) try self.visit(generator.iter);
            try self.visit(generator.target);
            try self.visit(generator.ifs);
        }
        try self.visit(element);
        try self.visit(value);
    }
};
