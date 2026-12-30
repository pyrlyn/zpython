const std = @import("std");
const c = @import("c.zig");
const llvm = @import("binding.zig");
const testing = std.testing;
const Writer = std.Io.Writer;

fn openLibrary() !llvm.Library {
    var reason: []u8 = &.{};
    return llvm.Library.open(testing.allocator, &reason) catch |err| {
        if (err == error.LlvmUnavailable) {
            std.debug.print("{s}\n", .{reason});
            testing.allocator.free(reason);
        }
        return err;
    };
}

/// The module of `answer(x) = x * 7`, a function of `i32`. The result has
/// `result_bits` bits, so a width other than 32 makes the module invalid.
const Answer = struct {
    context: *llvm.Context,
    machine: *llvm.TargetMachine,
    module: llvm.Module,

    const Options = struct {
        result_bits: u16 = 32,
        /// Multiply by calling this function, which nothing defines.
        call: ?[:0]const u8 = null,
    };

    fn init(library: *const llvm.Library, options: Options) !Answer {
        const context: *llvm.Context = try .create(testing.allocator, library);
        errdefer context.destroy();
        const machine = try testing.allocator.create(llvm.TargetMachine);
        errdefer testing.allocator.destroy(machine);
        machine.* = try .init(context, .default);

        const module: llvm.Module = .init(machine, "test");
        const int = context.intType(32);
        const int_function = context.functionType(int, &.{int});
        const function = module.addFunction("answer", int_function);
        var builder: llvm.Builder = .init(context);
        defer builder.deinit();
        _ = builder.startBlock(function, "entry");
        // A variable in memory, so that the passes have something to remove.
        const variable = builder.alloca(int, "x");
        builder.store(builder.param(function, 0), variable);
        const x = builder.load(int, variable, "value");
        const product = if (options.call) |name|
            builder.call(int_function, module.addFunction(name, int_function), &.{x}, "product")
        else
            builder.mul(x, context.constInt(int, 7), "product");
        if (options.result_bits == 32) {
            builder.ret(product);
        } else builder.ret(context.constInt(context.intType(options.result_bits), 42));
        return .{ .context = context, .machine = machine, .module = module };
    }

    fn deinit(answer: *Answer) void {
        answer.module.deinit();
        answer.machine.deinit();
        testing.allocator.destroy(answer.machine);
        answer.context.destroy();
    }

    fn text(answer: Answer) ![]u8 {
        var out: Writer.Allocating = .init(testing.allocator);
        errdefer out.deinit();
        try answer.module.writeText(&out.writer);
        return out.toOwnedSlice();
    }
};

const AnswerFn = *const fn (i32) callconv(.c) i32;

fn createJit(library: *const llvm.Library) !*llvm.Jit {
    var reason: []const u8 = "";
    return llvm.Jit.create(testing.allocator, library, &reason) catch |err| {
        if (err == error.Llvm) {
            std.debug.print("{s}\n", .{reason});
            testing.allocator.free(reason);
        }
        return err;
    };
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, haystack, needle) != null) return;
    std.debug.print("expected to find \"{s}\" in:\n{s}\n", .{ needle, haystack });
    return error.TestExpectedContains;
}

test "a function in an object links with zig cc and runs" {
    const gpa = testing.allocator;
    const io = testing.io;
    const library = try openLibrary();
    var answer: Answer = try .init(&library, .{});
    defer answer.deinit();
    try answer.module.runPasses("default<O2>");
    var object = try answer.module.emitObject();
    defer object.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "answer.o", .data = object.bytes() });
    try tmp.dir.writeFile(io, .{ .sub_path = "main.c", .data = "int answer(int); int main(void) { return answer(6); }\n" });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const exe = try std.fs.path.join(gpa, &.{ dir, "main" });
    defer gpa.free(exe);

    const link = try std.process.run(gpa, io, .{
        .argv = &.{ @import("llvm_options").zig_exe, "cc", "main.c", "answer.o", "-o", "main" },
        .cwd = .{ .path = dir },
    });
    defer gpa.free(link.stdout);
    defer gpa.free(link.stderr);
    errdefer std.debug.print("{s}", .{link.stderr});
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, link.term);

    const result = try std.process.run(gpa, io, .{ .argv = &.{exe} });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 42 }, result.term);
}

test "the same function runs in the JIT and is gone after its removal" {
    const library = try openLibrary();
    const jit = try createJit(&library);
    defer jit.destroy();

    var code = code: {
        // The code needs neither the module nor its context once it is added.
        var answer: Answer = try .init(&library, .{});
        defer answer.deinit();
        try answer.module.runPasses("default<O2>");
        var object = try answer.module.emitObject();
        defer object.deinit();
        break :code try jit.add(object.bytes());
    };
    const function = try jit.lookup(AnswerFn, "answer");
    try testing.expectEqual(42, function(6));
    try testing.expectEqual(-7, function(-1));

    try code.remove();
    try testing.expectError(error.Llvm, jit.lookup(AnswerFn, "answer"));
    try expectContains(jit.message.text, "answer");
}

test "a name is free again after the removal, and other code stays" {
    const library = try openLibrary();
    const jit = try createJit(&library);
    defer jit.destroy();
    var answer: Answer = try .init(&library, .{});
    defer answer.deinit();
    var object = try answer.module.emitObject();
    defer object.deinit();

    var first = try jit.add(object.bytes());
    try testing.expectError(error.Llvm, jit.add(object.bytes()));
    try expectContains(jit.message.text, "answer");
    // The refused object did not disturb the one that was there.
    try testing.expectEqual(14, (try jit.lookup(AnswerFn, "answer"))(2));

    try first.remove();
    var second = try jit.add(object.bytes());
    second.keep();
    try testing.expectEqual(21, (try jit.lookup(AnswerFn, "answer"))(3));
}

test "a symbol that nothing defines is an error that names it" {
    const library = try openLibrary();
    const jit = try createJit(&library);
    defer jit.destroy();
    var answer: Answer = try .init(&library, .{ .call = "zpython_nowhere" });
    defer answer.deinit();
    var object = try answer.module.emitObject();
    defer object.deinit();
    var code = try jit.add(object.bytes());
    defer code.keep();
    try testing.expectError(error.Llvm, jit.lookup(AnswerFn, "answer"));
    try expectContains(jit.message.text, "zpython_nowhere");
}

test "bytes that are no object are an error" {
    const library = try openLibrary();
    const jit = try createJit(&library);
    defer jit.destroy();
    try testing.expectError(error.Llvm, jit.add("not an object"));
    try testing.expect(jit.message.text.len > 0);
}

test "invalid IR is an error with LLVM's message" {
    const library = try openLibrary();
    var answer: Answer = try .init(&library, .{ .result_bits = 64 });
    defer answer.deinit();

    const expected = "Function return type does not match operand type of return inst!";
    try testing.expectError(error.Llvm, answer.module.verify());
    try expectContains(answer.context.message.text, expected);
    try testing.expectError(error.Llvm, answer.module.runPasses("default<O2>"));
    try testing.expectError(error.Llvm, answer.module.emitObject());
    try expectContains(answer.context.message.text, expected);

    const text = try answer.text();
    defer testing.allocator.free(text);
    try expectContains(text, "ret i64 42");
}

test "a module from textual IR runs, and text that is no IR is an error" {
    const library = try openLibrary();
    const context: *llvm.Context = try .create(testing.allocator, &library);
    defer context.destroy();
    var machine: llvm.TargetMachine = try .init(context, .default);
    defer machine.deinit();

    try testing.expectError(error.Llvm, llvm.Module.parse(&machine, "define i32 @f("));
    try expectContains(context.message.text, "expected type");

    var module: llvm.Module = try .parse(&machine, "define i32 @f(i32 %x) { %y = mul i32 %x, 7 ret i32 %y }");
    defer module.deinit();
    var object = try module.emitObject();
    defer object.deinit();
    const jit = try createJit(&library);
    defer jit.destroy();
    var code = try jit.add(object.bytes());
    code.keep();
    try testing.expectEqual(42, (try jit.lookup(*const fn (i32) callconv(.c) i32, "f"))(6));
}

test "invalid assembly is an error, and the context still works" {
    const library = try openLibrary();
    var answer: Answer = try .init(&library, .{});
    defer answer.deinit();
    const assembly = "not_an_instruction";
    library.api.LLVMSetModuleInlineAsm2(answer.module.handle, assembly, assembly.len);
    try testing.expectError(error.Llvm, answer.module.emitObject());
    try testing.expect(answer.context.message.text.len > 0);

    var module: llvm.Module = .init(answer.machine, "empty");
    defer module.deinit();
    var object = try module.emitObject();
    object.deinit();
}

test "pass pipelines change the module, unknown ones are errors" {
    const library = try openLibrary();
    var answer: Answer = try .init(&library, .{});
    defer answer.deinit();
    const before = try answer.text();
    defer testing.allocator.free(before);
    try expectContains(before, "alloca i32");

    try testing.expectError(error.Llvm, answer.module.runPasses("no-such-pass"));
    try expectContains(answer.context.message.text, "no-such-pass");

    try answer.module.runPasses("default<O2>");
    const after = try answer.text();
    defer testing.allocator.free(after);
    try expectContains(after, "mul i32");
    try testing.expectEqual(null, std.mem.find(u8, after, "alloca"));
}

test "a library that is absent or not LLVM is an error that names it" {
    var reason: []u8 = &.{};
    try testing.expectError(error.LlvmUnavailable, llvm.Library.openPath(testing.allocator, "/nowhere/libLLVM.so", &reason));
    try expectContains(reason, "/nowhere/libLLVM.so");
    testing.allocator.free(reason);

    // The C library loads, but has none of the functions.
    const libc = switch (@import("builtin").os.tag) {
        .macos => "/usr/lib/libSystem.B.dylib",
        else => "libc.so.6",
    };
    try testing.expectError(error.LlvmUnavailable, llvm.Library.openPath(testing.allocator, libc, &reason));
    try expectContains(reason, "LLVMGetVersion");
    testing.allocator.free(reason);
}
