//! The subset of the LLVM 22 C API that zpython uses, declared by hand because
//! Zig has no `@cImport`. Check a declaration against the installed `llvm-c`
//! headers when you add it: nothing compares the signatures.
//! Other files use the typed wrapper in `binding.zig` instead.

pub const Bool = c_int;

pub const BasicBlock = opaque {};
pub const Builder = opaque {};
pub const Context = opaque {};
pub const DiagnosticInfo = opaque {};
pub const Error = opaque {};
pub const MemoryBuffer = opaque {};
pub const Module = opaque {};
pub const PassBuilderOptions = opaque {};
pub const Target = opaque {};
pub const TargetData = opaque {};
pub const TargetMachine = opaque {};
pub const Type = opaque {};
pub const Value = opaque {};

pub const ExecutionSession = opaque {};
pub const JitDylib = opaque {};
pub const LlJit = opaque {};
pub const LlJitBuilder = opaque {};
pub const ResourceTracker = opaque {};

pub const CodeGenFileType = enum(c_int) { assembly, object };
pub const CodeGenOptLevel = enum(c_int) { none, less, default, aggressive };
pub const CodeModel = enum(c_int) { default, jit_default, tiny, small, kernel, medium, large };
pub const DiagnosticHandler = fn (*DiagnosticInfo, ?*anyopaque) callconv(.c) void;
pub const DiagnosticSeverity = enum(c_int) { @"error", warning, remark, note, _ };
/// Takes ownership of the error.
pub const ErrorReporter = fn (?*anyopaque, *Error) callconv(.c) void;
pub const RelocMode = enum(c_int) { default, static, pic, dynamic_no_pic, ropi, rwpi, ropi_rwpi };
pub const VerifierFailureAction = enum(c_int) { abort_process, print_message, return_status };

/// The functions, by their C names. libLLVM is loaded while the program runs,
/// so they are pointers that `binding.Library.open` looks up, one for each field.
pub const Api = struct {
    // Core.h
    LLVMGetVersion: *const fn (major: *c_uint, minor: *c_uint, patch: *c_uint) callconv(.c) void,
    LLVMDisposeMessage: *const fn (message: [*:0]u8) callconv(.c) void,
    LLVMContextCreate: *const fn () callconv(.c) *Context,
    LLVMContextDispose: *const fn (context: *Context) callconv(.c) void,
    LLVMContextSetDiagnosticHandler: *const fn (context: *Context, handler: ?*const DiagnosticHandler, userdata: ?*anyopaque) callconv(.c) void,
    LLVMGetDiagInfoDescription: *const fn (info: *DiagnosticInfo) callconv(.c) [*:0]u8,
    LLVMGetDiagInfoSeverity: *const fn (info: *DiagnosticInfo) callconv(.c) DiagnosticSeverity,
    LLVMModuleCreateWithNameInContext: *const fn (name: [*:0]const u8, context: *Context) callconv(.c) *Module,
    LLVMDisposeModule: *const fn (module: *Module) callconv(.c) void,
    LLVMSetTarget: *const fn (module: *Module, triple: [*:0]const u8) callconv(.c) void,
    LLVMSetModuleInlineAsm2: *const fn (module: *Module, text: [*]const u8, len: usize) callconv(.c) void,
    LLVMPrintModuleToString: *const fn (module: *Module) callconv(.c) [*:0]u8,
    LLVMAddFunction: *const fn (module: *Module, name: [*:0]const u8, function_type: *Type) callconv(.c) *Value,
    LLVMGetParam: *const fn (function: *Value, index: c_uint) callconv(.c) *Value,
    LLVMIntTypeInContext: *const fn (context: *Context, bits: c_uint) callconv(.c) *Type,
    LLVMFunctionType: *const fn (return_type: *Type, params: [*]const *Type, param_count: c_uint, is_var_arg: Bool) callconv(.c) *Type,
    LLVMConstInt: *const fn (int_type: *Type, value: c_ulonglong, sign_extend: Bool) callconv(.c) *Value,
    LLVMAppendBasicBlockInContext: *const fn (context: *Context, function: *Value, name: [*:0]const u8) callconv(.c) *BasicBlock,
    LLVMCreateBuilderInContext: *const fn (context: *Context) callconv(.c) *Builder,
    LLVMDisposeBuilder: *const fn (builder: *Builder) callconv(.c) void,
    LLVMPositionBuilderAtEnd: *const fn (builder: *Builder, block: *BasicBlock) callconv(.c) void,
    LLVMBuildRet: *const fn (builder: *Builder, value: *Value) callconv(.c) *Value,
    LLVMBuildAlloca: *const fn (builder: *Builder, value_type: *Type, name: [*:0]const u8) callconv(.c) *Value,
    LLVMBuildLoad2: *const fn (builder: *Builder, value_type: *Type, pointer: *Value, name: [*:0]const u8) callconv(.c) *Value,
    LLVMBuildStore: *const fn (builder: *Builder, value: *Value, pointer: *Value) callconv(.c) *Value,
    LLVMBuildMul: *const fn (builder: *Builder, left: *Value, right: *Value, name: [*:0]const u8) callconv(.c) *Value,
    LLVMBuildCall2: *const fn (builder: *Builder, function_type: *Type, function: *Value, args: [*]const *Value, arg_count: c_uint, name: [*:0]const u8) callconv(.c) *Value,
    LLVMCreateMemoryBufferWithMemoryRangeCopy: *const fn (data: [*]const u8, len: usize, name: [*:0]const u8) callconv(.c) *MemoryBuffer,
    LLVMGetBufferStart: *const fn (buffer: *MemoryBuffer) callconv(.c) [*]const u8,
    LLVMGetBufferSize: *const fn (buffer: *MemoryBuffer) callconv(.c) usize,
    LLVMDisposeMemoryBuffer: *const fn (buffer: *MemoryBuffer) callconv(.c) void,

    // Error.h
    /// Consumes the error.
    LLVMGetErrorMessage: *const fn (err: *Error) callconv(.c) [*:0]u8,
    LLVMDisposeErrorMessage: *const fn (message: [*:0]u8) callconv(.c) void,

    // IRReader.h
    /// Consumes the buffer.
    LLVMParseIRInContext2: *const fn (context: *Context, buffer: *MemoryBuffer, module: *?*Module, message: *?[*:0]u8) callconv(.c) Bool,

    // Analysis.h
    LLVMVerifyModule: *const fn (module: *Module, action: VerifierFailureAction, message: *?[*:0]u8) callconv(.c) Bool,

    // Target.h
    LLVMSetModuleDataLayout: *const fn (module: *Module, layout: *TargetData) callconv(.c) void,
    LLVMDisposeTargetData: *const fn (layout: *TargetData) callconv(.c) void,

    // TargetMachine.h
    LLVMGetDefaultTargetTriple: *const fn () callconv(.c) [*:0]u8,
    /// Returns 0 on success.
    LLVMGetTargetFromTriple: *const fn (triple: [*:0]const u8, target: *?*Target, message: *?[*:0]u8) callconv(.c) Bool,
    LLVMCreateTargetMachine: *const fn (target: *Target, triple: [*:0]const u8, cpu: [*:0]const u8, features: [*:0]const u8, level: CodeGenOptLevel, reloc: RelocMode, code_model: CodeModel) callconv(.c) ?*TargetMachine,
    LLVMDisposeTargetMachine: *const fn (machine: *TargetMachine) callconv(.c) void,
    LLVMCreateTargetDataLayout: *const fn (machine: *TargetMachine) callconv(.c) *TargetData,
    /// Returns 0 on success.
    LLVMTargetMachineEmitToMemoryBuffer: *const fn (machine: *TargetMachine, module: *Module, file_type: CodeGenFileType, message: *?[*:0]u8, buffer: *?*MemoryBuffer) callconv(.c) Bool,

    // Transforms/PassBuilder.h
    LLVMCreatePassBuilderOptions: *const fn () callconv(.c) *PassBuilderOptions,
    LLVMDisposePassBuilderOptions: *const fn (options: *PassBuilderOptions) callconv(.c) void,
    /// Returns null on success.
    LLVMRunPasses: *const fn (module: *Module, passes: [*:0]const u8, machine: ?*TargetMachine, options: *PassBuilderOptions) callconv(.c) ?*Error,

    // Orc.h
    LLVMOrcExecutionSessionSetErrorReporter: *const fn (session: *ExecutionSession, reporter: *const ErrorReporter, userdata: ?*anyopaque) callconv(.c) void,
    LLVMOrcJITDylibCreateResourceTracker: *const fn (dylib: *JitDylib) callconv(.c) *ResourceTracker,
    LLVMOrcReleaseResourceTracker: *const fn (tracker: *ResourceTracker) callconv(.c) void,
    /// Returns null on success. The tracker still has to be released.
    LLVMOrcResourceTrackerRemove: *const fn (tracker: *ResourceTracker) callconv(.c) ?*Error,

    // LLJIT.h
    /// Returns null on success. A null builder selects the defaults for the host.
    LLVMOrcCreateLLJIT: *const fn (result: *?*LlJit, builder: ?*LlJitBuilder) callconv(.c) ?*Error,
    /// Returns null on success.
    LLVMOrcDisposeLLJIT: *const fn (jit: *LlJit) callconv(.c) ?*Error,
    LLVMOrcLLJITGetExecutionSession: *const fn (jit: *LlJit) callconv(.c) *ExecutionSession,
    LLVMOrcLLJITGetMainJITDylib: *const fn (jit: *LlJit) callconv(.c) *JitDylib,
    /// Consumes the buffer. Returns null on success.
    LLVMOrcLLJITAddObjectFileWithRT: *const fn (jit: *LlJit, tracker: *ResourceTracker, object: *MemoryBuffer) callconv(.c) ?*Error,
    /// Returns null on success.
    LLVMOrcLLJITLookup: *const fn (jit: *LlJit, address: *u64, name: [*:0]const u8) callconv(.c) ?*Error,
};
