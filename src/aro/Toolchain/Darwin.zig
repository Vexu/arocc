const Target = @import("../Target.zig");
const Toolchain = @import("../Toolchain.zig");
const Compilation = @import("../Compilation.zig");

const std = @import("std");
const builtin = @import("builtin");

const Darwin = @This();

sdk: Sdk,
sdk_path: ?[]const u8 = null,

pub fn defineSystemIncludes(self: *Darwin, tc: *Toolchain, includes: *std.ArrayList(Compilation.Include)) Compilation.Error!void {
    if (tc.opts.nostdinc) return;

    if (!tc.opts.nostdlibinc) {
        if (tc.opts.sysroot) |sysroot| {
            self.sdk_path = sysroot;
        } else if (builtin.target.os.tag.isDarwin()) {
            self.sdk_path = try self.sdk.xcrun(tc, "--show-sdk-path");
        } else {
            std.debug.assert(tc.getTarget().os.tag.isDarwin());
            try tc.comp.diagnostics.add(.{ .kind = .note, .text = "--sysroot may be required when cross-compiling to Darwin targets", .location = null });
        }

        try tc.addSystemIncludeDirJoined(&.{ "usr", "local", "include" }, includes);
    }

    if (self.sdk_path) |sdk| try tc.addSystemIncludeDirJoined(&.{ sdk, "usr", "local", "include" }, includes);
    if (!tc.opts.nobuiltininc) try tc.addBuiltinIncludeDir(includes);

    if (self.sdk_path) |sdk| try tc.addSystemIncludeDirJoined(&.{ sdk, "usr", "include" }, includes);
}

const Sdk = union(enum) {
    driverkit,
    iphoneos,
    iphonesimulator,
    macosx: bitpack struct { catalyst: bool },
    appletvos,
    appletvsimulator,
    xros,
    xrsimulator,
    watchos,
    watchsimulator,

    pub fn fromTarget(target: Target) Sdk {
        return switch (target.os.tag) {
            .driverkit => .driverkit,
            .ios => if (target.abi == .simulator) .iphonesimulator else .iphoneos,
            .maccatalyst => .{ .macosx = .{ .catalyst = true } },
            .macos => .{ .macosx = .{ .catalyst = false } },
            .tvos => if (target.abi == .simulator) .appletvsimulator else .appletvos,
            .visionos => if (target.abi == .simulator) .xrsimulator else .xros,
            .watchos => if (target.abi == .simulator) .watchsimulator else .watchos,
            else => {
                std.debug.assert(!target.os.tag.isDarwin());
                unreachable;
            },
        };
    }

    fn xcrun(sdk: Sdk, tc: *const Toolchain, arg: []const u8) !?[]const u8 {
        const arena = tc.comp.arena;
        const gpa = tc.comp.gpa;

        var pretty_cmd_buf: [128]u8 = undefined;
        var pretty_cmd_writer = std.Io.Writer.fixed(&pretty_cmd_buf);
        pretty_cmd_writer.print("`xcrun --sdk {t} {s}`", .{ sdk, arg }) catch unreachable;
        const pretty_cmd = pretty_cmd_writer.buffered();

        const result = std.process.run(gpa, tc.comp.io, .{
            .argv = &.{ "xcrun", "--sdk", @tagName(sdk), arg },
        }) catch |err| {
            try tc.err("{s} failed to run: {s}", .{ pretty_cmd, @errorName(err) });
            return null;
        };
        defer gpa.free(result.stderr);
        defer gpa.free(result.stdout);

        if (result.term != .exited) {
            var aw = std.Io.Writer.Allocating.init(gpa);
            defer aw.deinit();
            aw.writer.print("{any}", .{result.term}) catch return error.OutOfMemory;
            try tc.err("{s} stopped unexpectedly: {s}\n{s}", .{ pretty_cmd, aw.writer.buffered(), result.stderr });
            return null;
        } else if (result.term.exited != 0) {
            var aw = std.Io.Writer.Allocating.init(gpa);
            defer aw.deinit();
            aw.writer.print("{any}", .{result.term.exited}) catch return error.OutOfMemory;
            try tc.err("{s} exited with exit code {s}\n{s}", .{ pretty_cmd, aw.writer.buffered(), result.stderr });
            return null;
        } else if (result.stderr.len > 0) {
            try tc.err("{s} stderr:\n{s}", .{ pretty_cmd, result.stderr });
        }

        const nl = std.mem.findScalar(u8, result.stdout, '\n');
        if (nl == null or nl.? == 0) {
            try tc.err("{s} had no output", .{pretty_cmd});
            return null;
        }

        if (result.stdout[nl.? + 1 ..].len > 0) {
            try tc.err("{s} had unexpected output:\n{s}", .{ pretty_cmd, result.stdout });
            return null;
        }

        const path = result.stdout[0..nl.?];

        if (!tc.exists(path)) {
            try tc.err("{s} returned non-existent path '{s}'", .{ pretty_cmd, path });
        }

        return try arena.dupe(u8, path);
    }
};
