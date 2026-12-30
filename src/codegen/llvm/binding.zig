//! Typed wrapper around the LLVM C API in `c.zig`.
//!
//! This file is not named `llvm.zig`: Zig names a function after its file, and
//! as the root of a module that would give `llvm.verify`, which LLVM takes for
//! one of its intrinsics and refuses.
//!
//! Nothing links libLLVM. `Library.open` loads it, so a process that never
//! calls it runs without LLVM.
//!
//! Every type with a `deinit` or `destroy` owns an LLVM handle. Release them
//! in reverse order: builders and modules, then the target machine, then the
//! context; and the code in a `Jit` before the `Jit`.
//!
//! When LLVM rejects something, the call returns `error.Llvm`, and the
//! `message` of the `Context` or the `Jit` holds LLVM's explanation. That does
//! not cover LLVM's fatal errors, which end the process. Valid IR for the host
//! does not lead to one, so every step here verifies the module first.

const std = @import("std");
const builtin = @import("builtin");
const options = @import("llvm_options");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const c = @import("c.zig");

pub const BasicBlock = c.BasicBlock;
pub const Type = c.Type;
pub const Value = c.Value;

pub const Error = error{Llvm};

/// libLLVM. Once loaded it stays in the process: LLVM keeps state for each
/// thread, which outlives any point where unloading it would be safe.
///
/// Open it once and share it. A `Library` does not change after `open`, so
/// every thread may use it.
pub const Library = struct {
    api: c.Api,

    pub const OpenError = Allocator.Error || error{LlvmUnavailable};

    /// After `error.LlvmUnavailable`, `reason` holds the explanation, which the
    /// caller frees.
    pub fn open(gpa: Allocator, reason: *[]u8) OpenError!Library {
        return openPath(gpa, options.library, reason);
    }

    /// `open` for another file. Only the tests need one.
    pub fn openPath(gpa: Allocator, path: []const u8, reason: *[]u8) OpenError!Library {
        var dynamic = std.DynLib.open(path) catch |err| {
            // The loader's own words name the file that is missing, which may
            // be a library that libLLVM needs.
            const detail = if (std.c.dlerror()) |text| std.mem.span(text) else @errorName(err);
            reason.* = try std.fmt.allocPrint(gpa, "cannot load LLVM from {s}: {s}", .{ path, detail });
            return error.LlvmUnavailable;
        };

        var api: c.Api = undefined;
        const functions = @typeInfo(c.Api).@"struct";
        inline for (functions.field_names, functions.field_types) |name, Function| {
            @field(api, name) = dynamic.lookup(Function, name) orelse return missing(gpa, path, name, reason);
        }

        // The declarations in c.zig are those of one version.
        var major: c_uint = undefined;
        var minor: c_uint = undefined;
        var patch: c_uint = undefined;
        api.LLVMGetVersion(&major, &minor, &patch);
        var buffer: [32]u8 = undefined;
        const found = std.fmt.bufPrint(&buffer, "{d}.{d}.{d}", .{ major, minor, patch }) catch unreachable;
        if (!std.mem.eql(u8, found, options.version)) {
            reason.* = try std.fmt.allocPrint(gpa, "{s} is LLVM {s}, and zpython needs {s}", .{ path, found, options.version });
            return error.LlvmUnavailable;
        }

        // Only the host: `zpython run` has no other target, and `zpython build`
        // has no option for one.
        const arch = switch (builtin.cpu.arch) {
            .aarch64 => "AArch64",
            .x86_64 => "X86",
            else => @compileError("zpython does not support this processor"),
        };
        inline for (.{ "TargetInfo", "Target", "TargetMC", "AsmParser", "AsmPrinter" }) |part| {
            const name = "LLVMInitialize" ++ arch ++ part;
            const initialize = dynamic.lookup(*const fn () callconv(.c) void, name) orelse
                return missing(gpa, path, name, reason);
            initialize();
        }
        return .{ .api = api };
    }

    fn missing(gpa: Allocator, path: []const u8, name: []const u8, reason: *[]u8) OpenError {
        reason.* = try std.fmt.allocPrint(gpa, "{s} is not the LLVM that zpython needs: it has no {s}", .{ path, name });
        return error.LlvmUnavailable;
    }
};

/// Why the last call that returned `error.Llvm` failed.
const Message = struct {
    gpa: Allocator,
    text: []const u8 = "",

    fn deinit(message: *Message) void {
        message.gpa.free(message.text);
    }

    fn set(message: *Message, text: []const u8) void {
        message.gpa.free(message.text);
        // Losing the text is better than hiding LLVM's error behind another.
        message.text = message.gpa.dupe(u8, std.mem.trimEnd(u8, text, "\n")) catch "";
    }

    /// Records an LLVM error and releases it.
    fn take(message: *Message, api: *const c.Api, err: *c.Error) void {
        const text = api.LLVMGetErrorMessage(err);
        defer api.LLVMDisposeErrorMessage(text);
        message.set(std.mem.span(text));
    }
};

/// One per worker thread: an LLVM context must not be shared between threads.
pub const Context = struct {
    api: *const c.Api,
    handle: *c.Context,
    message: Message,
    /// LLVM reported an error through the diagnostic handler.
    failed: bool = false,

    /// The context lives on the heap because LLVM keeps a pointer to it.
    /// `library` must stay where it is for as long as the context exists.
    pub fn create(gpa: Allocator, library: *const Library) Allocator.Error!*Context {
        const api = &library.api;
        const context = try gpa.create(Context);
        context.* = .{ .api = api, .handle = api.LLVMContextCreate(), .message = .{ .gpa = gpa } };
        // Without a handler, LLVM ends the process on an error diagnostic.
        api.LLVMContextSetDiagnosticHandler(context.handle, onDiagnostic, context);
        return context;
    }

    pub fn destroy(context: *Context) void {
        const gpa = context.message.gpa;
        context.api.LLVMContextDispose(context.handle);
        context.message.deinit();
        gpa.destroy(context);
    }

    pub fn intType(context: *Context, bits: u16) *Type {
        return context.api.LLVMIntTypeInContext(context.handle, bits);
    }

    pub fn functionType(context: *Context, return_type: *Type, params: []const *Type) *Type {
        return context.api.LLVMFunctionType(return_type, params.ptr, @intCast(params.len), 0);
    }

    /// `value` holds the bits of the constant, all of which must fit the type.
    pub fn constInt(context: *Context, int_type: *Type, value: u64) *Value {
        return context.api.LLVMConstInt(int_type, value, 0);
    }

    fn onDiagnostic(info: *c.DiagnosticInfo, userdata: ?*anyopaque) callconv(.c) void {
        const context: *Context = @ptrCast(@alignCast(userdata.?));
        if (context.api.LLVMGetDiagInfoSeverity(info) != .@"error") return;
        // The first error is the cause; later ones tend to follow from it.
        if (context.failed) return;
        context.failed = true;
        const text = context.api.LLVMGetDiagInfoDescription(info);
        defer context.api.LLVMDisposeMessage(text);
        context.message.set(std.mem.span(text));
    }

    /// Records and releases a message that LLVM allocated.
    fn fail(context: *Context, text: ?[*:0]u8) Error {
        context.failed = false;
        if (text) |t| {
            defer context.api.LLVMDisposeMessage(t);
            context.message.set(std.mem.span(t));
        } else context.message.set("LLVM gave no reason");
        return error.Llvm;
    }

    /// Fails if the diagnostic handler saw an error since the last check.
    fn checkDiagnostics(context: *Context) Error!void {
        defer context.failed = false;
        if (context.failed) return error.Llvm;
    }
};

/// A code generator for the host.
pub const TargetMachine = struct {
    context: *Context,
    handle: *c.TargetMachine,
    /// Allocated by LLVM.
    triple: [*:0]u8,

    pub fn init(context: *Context, level: c.CodeGenOptLevel) Error!TargetMachine {
        const api = context.api;
        const triple = api.LLVMGetDefaultTargetTriple();
        errdefer api.LLVMDisposeMessage(triple);

        var target: ?*c.Target = null;
        var message: ?[*:0]u8 = null;
        if (api.LLVMGetTargetFromTriple(triple, &target, &message) != 0) return context.fail(message);

        // Position-independent code suits both users of an object: executables
        // on macOS and Linux, and LLJIT, which places it anywhere. "generic"
        // keeps a built program running on another machine of the same kind.
        const handle = api.LLVMCreateTargetMachine(target.?, triple, "generic", "", level, .pic, .default) orelse
            return context.fail(null);
        return .{ .context = context, .handle = handle, .triple = triple };
    }

    pub fn deinit(machine: *TargetMachine) void {
        machine.context.api.LLVMDisposeTargetMachine(machine.handle);
        machine.context.api.LLVMDisposeMessage(machine.triple);
        machine.* = undefined;
    }
};

pub const Module = struct {
    context: *Context,
    machine: *const TargetMachine,
    handle: *c.Module,

    /// The target is fixed up front because alignments depend on its layout.
    pub fn init(machine: *const TargetMachine, name: [:0]const u8) Module {
        return .forMachine(machine, machine.context.api.LLVMModuleCreateWithNameInContext(name, machine.context.handle));
    }

    /// A module from textual IR.
    pub fn parse(machine: *const TargetMachine, text: []const u8) Error!Module {
        const context = machine.context;
        const buffer = context.api.LLVMCreateMemoryBufferWithMemoryRangeCopy(text.ptr, text.len, "ir");
        var handle: ?*c.Module = null;
        var message: ?[*:0]u8 = null;
        if (context.api.LLVMParseIRInContext2(context.handle, buffer, &handle, &message) != 0) return context.fail(message);
        return .forMachine(machine, handle.?);
    }

    fn forMachine(machine: *const TargetMachine, handle: *c.Module) Module {
        const api = machine.context.api;
        api.LLVMSetTarget(handle, machine.triple);
        const layout = api.LLVMCreateTargetDataLayout(machine.handle);
        defer api.LLVMDisposeTargetData(layout);
        api.LLVMSetModuleDataLayout(handle, layout);
        return .{ .context = machine.context, .machine = machine, .handle = handle };
    }

    pub fn deinit(module: *Module) void {
        module.context.api.LLVMDisposeModule(module.handle);
        module.* = undefined;
    }

    pub fn addFunction(module: Module, name: [:0]const u8, function_type: *Type) *Value {
        return module.context.api.LLVMAddFunction(module.handle, name, function_type);
    }

    pub fn verify(module: Module) Error!void {
        const api = module.context.api;
        var message: ?[*:0]u8 = null;
        if (api.LLVMVerifyModule(module.handle, .return_status, &message) != 0) return module.context.fail(message);
        // LLVM allocates an empty message even for a valid module.
        if (message) |text| api.LLVMDisposeMessage(text);
    }

    /// Runs a pass pipeline in the syntax of `opt -passes`, such as `default<O2>`.
    pub fn runPasses(module: Module, passes: [:0]const u8) Error!void {
        const context = module.context;
        // Passes and code generation may crash on invalid IR.
        try module.verify();
        const pass_options = context.api.LLVMCreatePassBuilderOptions();
        defer context.api.LLVMDisposePassBuilderOptions(pass_options);
        if (context.api.LLVMRunPasses(module.handle, passes, module.machine.handle, pass_options)) |err| {
            context.failed = false;
            context.message.take(context.api, err);
            return error.Llvm;
        }
        try context.checkDiagnostics();
    }

    /// Generates the machine code, for a file or for `Jit.add`. This changes
    /// the module, so write its text first.
    pub fn emitObject(module: Module) Error!Object {
        const context = module.context;
        try module.verify();
        var message: ?[*:0]u8 = null;
        var buffer: ?*c.MemoryBuffer = null;
        const status = context.api.LLVMTargetMachineEmitToMemoryBuffer(module.machine.handle, module.handle, .object, &message, &buffer);
        errdefer if (buffer) |b| context.api.LLVMDisposeMemoryBuffer(b);
        if (status != 0) return context.fail(message);
        // Errors in inline assembly arrive only as diagnostics.
        try context.checkDiagnostics();
        return .{ .api = context.api, .handle = buffer.? };
    }

    /// Writes textual IR. This also works for an invalid module.
    pub fn writeText(module: Module, writer: *Writer) Writer.Error!void {
        const text = module.context.api.LLVMPrintModuleToString(module.handle);
        defer module.context.api.LLVMDisposeMessage(text);
        try writer.writeAll(std.mem.span(text));
    }
};

/// An object file in memory. It does not depend on the context that made it.
pub const Object = struct {
    api: *const c.Api,
    handle: *c.MemoryBuffer,

    pub fn deinit(object: *Object) void {
        object.api.LLVMDisposeMemoryBuffer(object.handle);
        object.* = undefined;
    }

    pub fn bytes(object: Object) []const u8 {
        return object.api.LLVMGetBufferStart(object.handle)[0..object.api.LLVMGetBufferSize(object.handle)];
    }
};

pub const Builder = struct {
    context: *Context,
    handle: *c.Builder,

    pub fn init(context: *Context) Builder {
        return .{ .context = context, .handle = context.api.LLVMCreateBuilderInContext(context.handle) };
    }

    pub fn deinit(builder: *Builder) void {
        builder.context.api.LLVMDisposeBuilder(builder.handle);
        builder.* = undefined;
    }

    /// Adds a block to `function` and continues building at its end.
    pub fn startBlock(builder: Builder, function: *Value, name: [:0]const u8) *BasicBlock {
        const block = builder.context.api.LLVMAppendBasicBlockInContext(builder.context.handle, function, name);
        builder.context.api.LLVMPositionBuilderAtEnd(builder.handle, block);
        return block;
    }

    pub fn param(builder: Builder, function: *Value, index: u32) *Value {
        return builder.context.api.LLVMGetParam(function, index);
    }

    pub fn ret(builder: Builder, value: *Value) void {
        _ = builder.context.api.LLVMBuildRet(builder.handle, value);
    }

    pub fn alloca(builder: Builder, value_type: *Type, name: [:0]const u8) *Value {
        return builder.context.api.LLVMBuildAlloca(builder.handle, value_type, name);
    }

    pub fn load(builder: Builder, value_type: *Type, pointer: *Value, name: [:0]const u8) *Value {
        return builder.context.api.LLVMBuildLoad2(builder.handle, value_type, pointer, name);
    }

    pub fn store(builder: Builder, value: *Value, pointer: *Value) void {
        _ = builder.context.api.LLVMBuildStore(builder.handle, value, pointer);
    }

    pub fn mul(builder: Builder, left: *Value, right: *Value, name: [:0]const u8) *Value {
        return builder.context.api.LLVMBuildMul(builder.handle, left, right, name);
    }

    pub fn call(builder: Builder, function_type: *Type, function: *Value, args: []const *Value, name: [:0]const u8) *Value {
        return builder.context.api.LLVMBuildCall2(builder.handle, function_type, function, args.ptr, @intCast(args.len), name);
    }
};

/// Links objects into this process with ORC's LLJIT.
///
/// It takes objects and not modules, so both modes generate code in the same
/// place, and an error in the code belongs to the call that compiled it, not
/// to a later lookup. It also leaves each context with the thread that owns it.
///
/// One thread at a time may use a `Jit`. The code it returns is under no such
/// limit.
pub const Jit = struct {
    api: *const c.Api,
    handle: *c.LlJit,
    message: Message,
    /// ORC reported an error since the last call began.
    reported: bool = false,

    /// After `error.Llvm`, `reason` holds the explanation, which the caller
    /// frees. The JIT lives on the heap because ORC keeps a pointer to it, and
    /// `library` must stay where it is for as long as the JIT exists.
    pub fn create(gpa: Allocator, library: *const Library, reason: *[]const u8) (Allocator.Error || Error)!*Jit {
        const api = &library.api;
        const jit = try gpa.create(Jit);
        errdefer gpa.destroy(jit);
        var message: Message = .{ .gpa = gpa };
        var handle: ?*c.LlJit = null;
        if (api.LLVMOrcCreateLLJIT(&handle, null)) |err| {
            message.take(api, err);
            reason.* = message.text;
            return error.Llvm;
        }
        jit.* = .{ .api = api, .handle = handle.?, .message = message };
        // ORC prints the cause of a failed link to stderr and returns only
        // that the link failed.
        api.LLVMOrcExecutionSessionSetErrorReporter(api.LLVMOrcLLJITGetExecutionSession(jit.handle), onError, jit);
        return jit;
    }

    /// Frees all code that is still in the JIT.
    pub fn destroy(jit: *Jit) void {
        const gpa = jit.message.gpa;
        // There is nobody left to tell, but the error has to be released.
        if (jit.api.LLVMOrcDisposeLLJIT(jit.handle)) |err| jit.message.take(jit.api, err);
        jit.message.deinit();
        gpa.destroy(jit);
    }

    /// Adds an object. ORC links it at the first `lookup` that needs it.
    pub fn add(jit: *Jit, object: []const u8) Error!Code {
        const api = jit.api;
        jit.reported = false;
        const tracker = api.LLVMOrcJITDylibCreateResourceTracker(api.LLVMOrcLLJITGetMainJITDylib(jit.handle));
        const buffer = api.LLVMCreateMemoryBufferWithMemoryRangeCopy(object.ptr, object.len, "zpython");
        const code: Code = .{ .jit = jit, .tracker = tracker };
        if (api.LLVMOrcLLJITAddObjectFileWithRT(jit.handle, tracker, buffer)) |err| {
            api.LLVMOrcReleaseResourceTracker(tracker);
            return jit.fail(err);
        }
        return code;
    }

    /// The address of a function, by its name in the IR. `Function` is a
    /// pointer to a function with the C calling convention.
    pub fn lookup(jit: *Jit, comptime Function: type, name: [:0]const u8) Error!Function {
        jit.reported = false;
        var address: u64 = 0;
        if (jit.api.LLVMOrcLLJITLookup(jit.handle, &address, name)) |err| return jit.fail(err);
        return @ptrFromInt(address);
    }

    fn onError(userdata: ?*anyopaque, err: *c.Error) callconv(.c) void {
        const jit: *Jit = @ptrCast(@alignCast(userdata.?));
        if (jit.reported) {
            // The first error is the cause, but each one has to be released.
            jit.api.LLVMDisposeErrorMessage(jit.api.LLVMGetErrorMessage(err));
            return;
        }
        jit.reported = true;
        jit.message.take(jit.api, err);
    }

    fn fail(jit: *Jit, err: *c.Error) Error {
        // What ORC reported on the way is more exact than what it returns.
        if (jit.reported) {
            jit.api.LLVMDisposeErrorMessage(jit.api.LLVMGetErrorMessage(err));
        } else jit.message.take(jit.api, err);
        return error.Llvm;
    }
};

/// One object in a `Jit`, which can be removed without the others.
pub const Code = struct {
    jit: *Jit,
    tracker: *c.ResourceTracker,

    /// Frees the code and its names. No thread may be running it, and every
    /// address that `lookup` gave for it is invalid afterwards.
    pub fn remove(code: *Code) Error!void {
        defer code.keep();
        code.jit.reported = false;
        if (code.jit.api.LLVMOrcResourceTrackerRemove(code.tracker)) |err| return code.jit.fail(err);
    }

    /// Leaves the code in the JIT until `Jit.destroy`.
    pub fn keep(code: *Code) void {
        code.jit.api.LLVMOrcReleaseResourceTracker(code.tracker);
        code.* = undefined;
    }
};

test {
    _ = @import("test.zig");
}
