const std = @import("std");
const aro = @import("aro");
const mem = std.mem;
const Allocator = mem.Allocator;
const process = std.process;
const Codegen = aro.Codegen;
const Compilation = aro.Compilation;
const Source = aro.Source;
const Preprocessor = aro.Preprocessor;
const Parser = aro.Parser;

var fixed_buffer_mem: [20 * 1024 * 1024]u8 = undefined;

export fn compile_c_buf(buf: [*]const u8, len: c_int) void {
    compileSlice(buf[0..@intCast(len)]) catch |e| switch (e) {
        error.FatalError,
        error.OutOfMemory,
        => {},
        else => unreachable,
    };
}

fn compileSlice(buf: []const u8) !void {
    var fixed_allocator = std.heap.FixedBufferAllocator.init(&fixed_buffer_mem);
    const allocator = fixed_allocator.allocator();
    const io = std.Io.Threaded.global_single_threaded.io();

    const exe_path = try process.executablePathAlloc(io, allocator);
    defer allocator.free(exe_path);

    var diagnostics: aro.Diagnostics = .{ .output = .ignore };

    // FBA is a valid "arena" because leaks are OK and FBA doesn't tend to reuse memory anyway.
    var comp = try Compilation.init(.{
        .gpa = allocator,
        .arena = allocator,
        .io = io,
        .diagnostics = &diagnostics,
        .environ_map = null,
    });
    defer comp.deinit();

    const toolchain: aro.Toolchain = .{ .opts = &.{ .aro_name = exe_path }, .comp = &comp };
    var includes: std.ArrayList(Compilation.Include) = .empty;
    defer includes.deinit(allocator);
    toolchain.addBuiltinIncludeDir(&includes) catch |err| switch (err) {
        error.FatalError => {}, // no builtin headers but we can still fuzz
        error.OutOfMemory => return err,
    };
    try comp.initSearchPath(includes.items, false);

    const user_source = try comp.addSourceFromBuffer("<STDIN>", buf);
    const builtin = try comp.generateBuiltinMacros(.include_system_defines);

    try processSource(&comp, builtin, user_source);
    _ = comp.sources.swapRemove(user_source.path);
}

fn processSource(comp: *Compilation, builtin: Source, user_source: Source) !void {
    var pp = try Preprocessor.init(comp, .{ .base_file = user_source.id });
    defer pp.deinit();

    _ = try pp.preprocess(builtin);
    const eof = try pp.preprocess(user_source);
    try pp.addToken(eof);

    var tree = try Parser.parse(&pp);
    defer tree.deinit();

    var discard_buf: [256]u8 = undefined;
    var discarding: std.Io.Writer.Discarding = .init(&discard_buf);
    try tree.dump(.{ .writer = &discarding.writer, .mode = .no_color, .style = .{} });
}
