const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;

const Compilation = @import("Compilation.zig");
const LangOpts = @import("LangOpts.zig");
const Source = @import("Source.zig");

pub const Message = struct {
    kind: Kind,
    text: []const u8,

    opt: ?Option = null,
    extension: bool = false,
    location: ?Source.ExpandedLocation,

    effective_kind: Kind = .off,

    pub const Kind = enum {
        off,
        note,
        warning,
        @"error",
        @"fatal error",
    };

    pub fn write(msg: Message, term: std.Io.Terminal, details: bool) std.Io.Terminal.SetColorError!void {
        const w = term.writer;
        try term.setColor(.bold);
        if (msg.location) |loc| {
            try w.print("{s}:{d}:{d}: ", .{ loc.path, loc.line_no, loc.col });
        }
        switch (msg.effective_kind) {
            .@"fatal error", .@"error" => try term.setColor(.bright_red),
            .note => try term.setColor(.bright_cyan),
            .warning => try term.setColor(.bright_magenta),
            .off => unreachable,
        }
        try w.print("{t}: ", .{msg.effective_kind});

        try term.setColor(.white);
        try w.writeAll(msg.text);
        if (msg.opt) |some| {
            if (msg.effective_kind == .@"error" and msg.kind != .@"error") {
                try w.print(" [-Werror,-W{t}]", .{some});
            } else if (msg.effective_kind != .note) {
                try w.print(" [-W{t}]", .{some});
            }
        } else if (msg.extension) {
            if (msg.effective_kind == .@"error") {
                try w.writeAll(" [-Werror,-Wpedantic]");
            } else if (msg.effective_kind != msg.kind) {
                try w.writeAll(" [-Wpedantic]");
            }
        }

        if (!details or msg.location == null) {
            try w.writeAll("\n");
            try term.setColor(.reset);
        } else {
            const loc = msg.location.?;
            const trailer = if (loc.end_with_splice) "\\ " else "";
            try term.setColor(.reset);
            try w.print("\n{s}{s}\n", .{ loc.line, trailer });
            try w.splatByteAll(' ', loc.width);
            try term.setColor(.bold);
            try term.setColor(.bright_green);
            try w.writeAll("^\n");
            try term.setColor(.reset);
        }
        try w.flush();
    }
};

pub const Option = enum {
    @"unsupported-pragma",
    @"implicit-int",
    @"duplicate-decl-specifier",
    @"missing-declaration",
    @"extern-initializer",
    @"implicit-function-declaration",
    @"unused-value",
    @"unreachable-code",
    @"unknown-warning-option",
    @"gnu-empty-struct",
    @"gnu-alignof-expression",
    @"macro-redefined",
    @"generic-qual-type",
    multichar,
    @"pointer-integer-compare",
    @"compare-distinct-pointer-types",
    @"literal-conversion",
    @"cast-qualifiers",
    @"array-bounds",
    @"int-conversion",
    @"pointer-type-mismatch",
    @"incompatible-pointer-types",
    @"excess-initializers",
    @"division-by-zero",
    @"initializer-overrides",
    @"incompatible-pointer-types-discards-qualifiers",
    @"unknown-attributes",
    @"ignored-attributes",
    @"builtin-macro-redefined",
    @"gnu-label-as-value",
    @"malformed-warning-check",
    @"#pragma-messages",
    @"newline-eof",
    @"empty-translation-unit",
    @"implicitly-unsigned-literal",
    @"unicode-zero-width",
    @"unicode-homoglyph",
    unicode,
    @"return-type",
    @"dollar-in-identifier-extension",
    @"unknown-pragmas",
    @"predefined-identifier-outside-function",
    @"many-braces-around-scalar-init",
    uninitialized,
    @"gnu-statement-expression",
    @"gnu-imaginary-constant",
    @"gnu-complex-integer",
    @"ignored-qualifiers",
    @"integer-overflow",
    @"extra-semi",
    @"gnu-binary-literal",
    @"variadic-macros",
    varargs,
    @"#warnings",
    @"deprecated-declarations",
    @"backslash-newline-escape",
    @"pointer-to-int-cast",
    @"gnu-case-range",
    @"switch",
    @"c++-compat",
    vla,
    @"float-overflow-conversion",
    @"float-zero-conversion",
    @"float-conversion",
    @"gnu-folding-constant",
    undef,
    @"ignored-pragmas",
    @"gnu-include-next",
    @"include-next-outside-header",
    @"include-next-absolute-path",
    @"enum-too-large",
    @"fixed-enum-extension",
    @"designated-init",
    @"attribute-warning",
    @"invalid-noreturn",
    @"zero-length-array",
    @"old-style-flexible-struct",
    @"gnu-zero-variadic-macro-arguments",
    @"main-return-type",
    @"expansion-to-defined",
    @"bit-int-extension",
    @"keyword-macro",
    @"pointer-arith",
    @"sizeof-array-argument",
    @"pointer-bool-conversion",
    @"string-conversion",
    @"gnu-auto-type",
    @"gnu-pointer-arith",
    @"gnu-union-cast",
    @"pointer-sign",
    @"fuse-ld-path",
    @"language-extension-token",
    @"complex-component-init",
    @"microsoft-include",
    @"microsoft-end-of-file",
    @"invalid-source-encoding",
    @"four-char-constants",
    @"unknown-escape-sequence",
    @"invalid-pp-token",
    @"deprecated-non-prototype",
    @"duplicate-embed-param",
    @"unused-result",
    normalized,
    @"shift-count-negative",
    @"shift-count-overflow",
    @"constant-conversion",
    @"sign-conversion",
    @"address-of-packed-member",
    nonnull,
    @"atomic-access",
    @"gnu-designator",
    @"empty-body",
    @"nullability-extension",
    nullability,
    @"microsoft-flexible-array",
    @"microsoft-anon-tag",
    @"out-of-scope-function",
    @"date-time",
    @"variadic-macro-arguments-omitted",
    @"pragma-once-outside-header",
    @"underlying-atomic-qualifier-ignored",
    @"underlying-cv-qualifier-ignored",
    @"bounds-attributes-redundant",
    @"file-name-extension",
    @"base-file-extension",
    @"include-level-extension",
    @"blocks-extension",
    @"extra-tokens",
    @"unsupported-visibility",
    @"deprecated-attributes",
    section,
    @"label-attribute",
    @"unused-variable",
    @"unused-parameter",
    @"unused-local-typedef",
    @"unused-label",
    @"unused-comparison",
    @"deprecated-octal-literals",

    @"c99-extensions",
    @"c99-compat",
    @"c11-extensions",
    @"pre-c11-compat",
    @"c23-extensions",
    @"pre-c23-compat",
    @"c2y-extensions",
    @"pre-c2y-compat",

    /// GNU extensions
    pub const gnu = [_]Option{
        .@"gnu-empty-struct",
        .@"gnu-alignof-expression",
        .@"gnu-label-as-value",
        .@"gnu-statement-expression",
        .@"gnu-imaginary-constant",
        .@"gnu-complex-integer",
        .@"gnu-binary-literal",
        .@"gnu-case-range",
        .@"gnu-folding-constant",
        .@"gnu-include-next",
        .@"gnu-zero-variadic-macro-arguments",
        .@"gnu-auto-type",
        .@"gnu-pointer-arith",
        .@"gnu-union-cast",
        .@"gnu-designator",
        .@"zero-length-array",
    };

    /// Clang extensions
    pub const clang = [_]Option{
        .@"fixed-enum-extension",
        .@"bit-int-extension",
        .@"nullability-extension",
        .@"blocks-extension",
    };

    /// Microsoft extensions
    pub const microsoft = [_]Option{
        .@"microsoft-end-of-file",
        .@"microsoft-include",
        .@"microsoft-flexible-array",
        .@"microsoft-anon-tag",
    };

    pub const extra = [_]Option{
        .@"initializer-overrides",
        .@"ignored-qualifiers",
        .@"initializer-overrides",
        .@"expansion-to-defined",
        .@"fuse-ld-path",
        .@"blocks-extension",
    };

    pub const implicit = [_]Option{
        .@"implicit-int",
        .@"implicit-function-declaration",
    };

    pub const unused = [_]Option{
        .@"unused-value",
        .@"unused-result",
        .@"unused-variable",
        // .@"unused-parameter", // Matches gcc and clang
        .@"unused-local-typedef",
        .@"unused-label",
        .@"unused-comparison",
    };

    pub const deprecated = [_]Option{
        .@"deprecated-declarations",
        .@"deprecated-non-prototype",
        .@"deprecated-attributes",
        .@"deprecated-octal-literals",
    };

    pub const most = implicit ++ unused ++ [_]Option{
        .@"initializer-overrides",
        .@"ignored-qualifiers",
        .@"initializer-overrides",
        .multichar,
        .@"return-type",
        .@"sizeof-array-argument",
        .uninitialized,
        .@"unknown-pragmas",
        .@"switch",
    };

    pub const all = most ++ [_]Option{
        .nonnull,
        .@"unreachable-code",
        .@"malformed-warning-check",
    };
};

pub const State = struct {
    // Treat all errors as fatal, set by -Wfatal-errors
    fatal_errors: bool = false,
    // Treat all warnings as errors, set by -Werror
    error_warnings: bool = false,
    /// Enable all warnings, set by -Weverything
    enable_all_warnings: bool = false,
    /// Ignore all warnings, set by -w
    ignore_warnings: bool = false,
    /// How to treat extension diagnostics, set by -Wpedantic
    extensions: Message.Kind = .off,
    /// How to treat individual options, set by -W<name>
    options: std.EnumMap(Option, Message.Kind) = .{},
    /// Should warnings be suppressed in system headers, set by -Wsystem-headers
    suppress_system_headers: bool = true,
};

const Diagnostics = @This();

output: union(enum) {
    to_writer: struct {
        writer: *std.Io.Writer,
        mode: std.Io.Terminal.Mode,
        prev_location: ?Source.ExpandedLocation = null,
    },
    to_list: struct {
        messages: std.ArrayList(Message) = .empty,
        arena: std.heap.ArenaAllocator,
    },
    ignore,
},
/// Force usage of color in output.
color: ?bool = null,
/// Include line of code in output.
details: bool = true,

state: State = .{},
/// Amount of error or fatal error messages that have been sent to `output`.
errors: u32 = 0,
/// Amount of warnings that have been sent to `output`.
warnings: u32 = 0,
// Total amount of diagnostics messages sent to `output`.
total: u32 = 0,
macro_backtrace_limit: u32 = 6,
/// If `effectiveKind` causes us to skip a diagnostic, this is temporarily set to
/// `true` to signal that associated notes should also be skipped.
hide_notes: bool = false,

pub fn deinit(d: *Diagnostics) void {
    switch (d.output) {
        .ignore => {},
        .to_writer => {},
        .to_list => |*list| {
            list.messages.deinit(list.arena.child_allocator);
            list.arena.deinit();
        },
    }
}

pub fn outputToFile(io: std.Io, writer: *std.Io.File.Writer) Diagnostics {
    return .{ .output = .{ .to_writer = .{
        .mode = std.Io.Terminal.Mode.detect(io, writer.file, false, false) catch .no_color,
        .writer = &writer.interface,
    } } };
}

pub fn outputToList(arena: std.heap.ArenaAllocator) Diagnostics {
    return .{ .output = .{ .to_list = .{ .arena = arena } } };
}

pub const ignore: Diagnostics = .{ .output = .ignore };

/// Used by the __has_warning builtin macro.
pub fn warningExists(name: []const u8) bool {
    if (mem.eql(u8, name, "pedantic")) return true;
    inline for (@typeInfo(Option).@"enum".decl_names) |group_name| {
        if (mem.eql(u8, name, group_name)) return true;
    }
    return std.meta.stringToEnum(Option, name) != null;
}

pub fn set(d: *Diagnostics, name: []const u8, to: Message.Kind) Compilation.Error!void {
    if (mem.eql(u8, name, "pedantic")) {
        d.state.extensions = to;
        return;
    }
    if (std.meta.stringToEnum(Option, name)) |option| {
        d.state.options.put(option, to);
        return;
    }

    inline for (@typeInfo(Option).@"enum".decl_names) |group_name| {
        if (mem.eql(u8, name, group_name)) {
            for (@field(Option, group_name)) |option| {
                d.state.options.put(option, to);
            }
            return;
        }
    }

    var buf: [256]u8 = undefined;
    const slice = mem.print(&buf, "unknown warning '{s}'", .{name}) catch &buf;

    try d.add(.{
        .text = slice,
        .kind = .warning,
        .opt = .@"unknown-warning-option",
        .location = null,
    });
}

pub fn severity(d: *Diagnostics, option: Option) Message.Kind {
    return d.state.options.get(option) orelse .off;
}

/// This mutates the `Diagnostics`, so may only be called when `message` is being added.
/// If `.off` is returned, `message` will not be included, so the caller should give up.
pub fn effectiveKind(d: *Diagnostics, message: anytype) Message.Kind {
    if (d.hide_notes and message.kind == .note) {
        return .off;
    }

    // -w disregards explicit kind set with -W<name>
    if (d.state.ignore_warnings and message.kind == .warning) {
        d.hide_notes = true;
        return .off;
    }

    if (@hasField(@TypeOf(message), "location")) {
        if (message.location) |location| {
            if (location.kind != .user and d.state.suppress_system_headers and
                (message.kind == .warning or message.kind == .off))
            {
                return .off;
            }
        }
    }

    var kind = message.kind;

    // Get explicit kind set by -W<name>=
    var set_explicit = false;
    if (message.opt) |option| {
        if (d.state.options.get(option)) |explicit| {
            kind = explicit;
            set_explicit = true;
        }
    }

    // Use extension diagnostic behavior if not set explicitly.
    if (message.extension and !set_explicit) {
        kind = @fromBackingInt(@max(@backingInt(kind), @backingInt(d.state.extensions)));
    }

    // Make diagnostic a warning if -Weverything is set.
    if (kind == .off and d.state.enable_all_warnings) kind = .warning;

    // Upgrade warnigns to errors if -Werror is set
    if (kind == .warning and d.state.error_warnings) kind = .@"error";

    // Upgrade errors to fatal errors if -Wfatal-errors is set
    if (kind == .@"error" and d.state.fatal_errors) kind = .@"fatal error";

    if (kind == .off) d.hide_notes = true;
    return kind;
}

pub fn add(d: *Diagnostics, msg: Message) Compilation.Error!void {
    var copy = msg;
    copy.effective_kind = d.effectiveKind(msg);
    if (copy.effective_kind == .off) return;
    try d.addMessage(copy);
    if (copy.effective_kind == .@"fatal error") return error.FatalError;
}

pub fn addWithLocation(
    d: *Diagnostics,
    comp: *const Compilation,
    msg: Message,
    expansion_locs: []const Source.Location,
    note_msg_loc: bool,
) Compilation.Error!void {
    var copy = msg;
    if (expansion_locs.len != 0) copy.location = expansion_locs[expansion_locs.len - 1].expand(comp);
    copy.effective_kind = d.effectiveKind(copy);
    if (copy.effective_kind == .off) return;
    try d.addMessage(copy);

    if (expansion_locs.len != 0) {
        // Add macro backtrace notes in reverse order omitting from the middle if needed.
        var i = expansion_locs.len - 1;
        const half = d.macro_backtrace_limit / 2;
        const limit = if (i < d.macro_backtrace_limit) 0 else i - half;
        while (i > limit) {
            i -= 1;
            try d.addMessage(.{
                .kind = .note,
                .effective_kind = .note,
                .text = "expanded from here",
                .location = expansion_locs[i].expand(comp),
            });
        }
        if (limit != 0) {
            var buf: [256]u8 = undefined;
            try d.addMessage(.{
                .kind = .note,
                .effective_kind = .note,
                .text = mem.print(
                    &buf,
                    "(skipping {d} expansions in backtrace; use -fmacro-backtrace-limit=0 to see all)",
                    .{expansion_locs.len - d.macro_backtrace_limit},
                ) catch unreachable,
                .location = null,
            });
            i = half -| 1;
            while (i > 0) {
                i -= 1;
                try d.addMessage(.{
                    .kind = .note,
                    .effective_kind = .note,
                    .text = "expanded from here",
                    .location = expansion_locs[i].expand(comp),
                });
            }
        }

        if (note_msg_loc) {
            try d.addMessage(.{
                .kind = .note,
                .effective_kind = .note,
                .text = "expanded from here",
                .location = msg.location.?,
            });
        }
    }
    if (copy.kind == .@"fatal error") return error.FatalError;
}

pub fn addWithByteLocation(d: *Diagnostics, comp: *const Compilation, msg: Message, locs: []const Source.Location) Compilation.Error!void {
    var copy = msg;
    copy.effective_kind = d.effectiveKind(copy);
    if (copy.effective_kind == .off) return;

    const first_arg = for (locs, 0..) |frame, i| {
        if (frame.id.macro_parameter) break i;
    } else locs.len;
    const spelling = msg.location.?;
    if (first_arg != 0) copy.location = locs[first_arg - 1].expandByteColumn(comp);
    try d.addMessage(copy);
    if (locs.len != 0) try d.addByteExpansionNotes(comp, spelling, locs, first_arg);
    if (copy.kind == .@"fatal error") return error.FatalError;
}

fn addByteExpansionNotes(
    d: *Diagnostics,
    comp: *const Compilation,
    original: Source.ExpandedLocation,
    locs: []const Source.Location,
    first_arg: usize,
) Compilation.Error!void {
    const Note = struct {
        loc: u8,
        invocation: u8,

        fn hasInvocation(notes: []const @This(), locations: []const Source.Location, invocation: Source.Location, compilation: *const Compilation) bool {
            for (notes) |note| if (locations[note.invocation].eql(invocation, compilation)) return true;
            return false;
        }
    };
    const max_locs = @import("Tree.zig").TokenWithExpansionLocs.max_expansion_locs;
    var note_storage: [max_locs]Note = undefined;
    var notes: std.ArrayList(Note) = .initBuffer(&note_storage);
    const spelling: u8 = @intCast(locs.len);

    var i = first_arg;
    while (i > 0) {
        i -= 1;
        notes.appendAssumeCapacity(.{ .loc = if (i == 0) spelling else @intCast(i - 1), .invocation = @intCast(i) });
    }

    // A parameter frame is a note in its owning macro's definition. If the
    // invocation itself was expanded, show that expansion first, unless its
    // invocation has already been reported while tracing the argument.
    var param = first_arg;
    while (param + 1 < locs.len) {
        var next = param + 1;
        while (next < locs.len and !locs[next].id.macro_parameter) : (next += 1) {}
        if (next != param + 1) {
            var j = next - 1;
            while (j > param + 1) : (j -= 1) {
                if (!Note.hasInvocation(notes.items, locs, locs[j], comp)) {
                    notes.appendAssumeCapacity(.{ .loc = @intCast(j - 1), .invocation = @intCast(j) });
                }
            }
            if (!Note.hasInvocation(notes.items, locs, locs[param + 1], comp)) {
                notes.appendAssumeCapacity(.{ .loc = @intCast(param), .invocation = @intCast(param + 1) });
            }
        }
        param = next;
    }

    const limit = d.macro_backtrace_limit;
    const skip = if (limit == 0) 0 else notes.items.len -| limit;
    for (notes.items, 0..) |note, n| {
        if (skip != 0 and n == limit / 2) {
            var buf: [128]u8 = undefined;
            try d.addMessage(.{
                .kind = .note,
                .effective_kind = .note,
                .text = mem.print(&buf, "(skipping {d} expansions in backtrace; use -fmacro-backtrace-limit=0 to see all)", .{skip}) catch unreachable,
                .location = null,
            });
        }
        if (skip != 0 and n >= limit / 2 and n < limit / 2 + skip) continue;
        const location = if (note.loc == spelling) original else locs[note.loc].expandByteColumn(comp);
        try d.addExpansionNote(comp, location, locs[note.invocation]);
    }
}

fn addExpansionNote(d: *Diagnostics, comp: *const Compilation, location: Source.ExpandedLocation, macro_use: Source.Location) Compilation.Error!void {
    var msg: Message = .{ .kind = .note, .effective_kind = .note, .location = location, .text = "expanded from here" };
    if (comp.expansionMacroName(macro_use)) |name| {
        var buf: [128]u8 = undefined;
        var bfa: std.heap.BufferFirstAllocator = .init(&buf, comp.gpa);
        const allocator = bfa.allocator();
        msg.text = try std.fmt.allocPrint(allocator, "expanded from macro '{s}'", .{name});
        defer allocator.free(msg.text);
        return d.addMessage(msg);
    }
    try d.addMessage(msg);
}

pub fn formatArgs(w: *std.Io.Writer, fmt: []const u8, args: anytype) std.Io.Writer.Error!void {
    var i: usize = 0;
    inline for (comptime std.meta.fieldNames(@TypeOf(args))) |arg_name| {
        const arg = @field(args, arg_name);
        i += switch (@TypeOf(arg)) {
            []const u8 => try formatString(w, fmt[i..], arg),
            else => switch (@typeInfo(@TypeOf(arg))) {
                .int, .comptime_int => try formatInt(w, fmt[i..], arg),
                .pointer => try formatString(w, fmt[i..], arg),
                .@"struct" => try arg.format(w, fmt[i..]),
                else => comptime unreachable,
            },
        };
    }
    try w.writeAll(fmt[i..]);
}

pub fn templateIndex(w: *std.Io.Writer, fmt: []const u8, template: []const u8) std.Io.Writer.Error!usize {
    const i = mem.find(u8, fmt, template) orelse {
        if (@import("builtin").mode == .debug) {
            std.debug.panic("template `{s}` not found in format string `{s}`", .{ template, fmt });
        }
        try w.print("template `{s}` not found in format string `{s}` (this is a bug in arocc)", .{ template, fmt });
        return 0;
    };
    try w.writeAll(fmt[0..i]);
    return i + template.len;
}

pub fn formatString(w: *std.Io.Writer, fmt: []const u8, str: []const u8) std.Io.Writer.Error!usize {
    const i = templateIndex(w, fmt, "{s}");
    try w.writeAll(str);
    return i;
}

pub fn formatInt(w: *std.Io.Writer, fmt: []const u8, int: anytype) std.Io.Writer.Error!usize {
    const i = templateIndex(w, fmt, "{d}");
    try w.printInt(int, 10, .lower, .{});
    return i;
}

fn addMessage(d: *Diagnostics, msg: Message) Compilation.Error!void {
    std.debug.assert(msg.effective_kind != .off);
    switch (msg.effective_kind) {
        .off => unreachable,
        .@"error", .@"fatal error" => d.errors += 1,
        .warning => d.warnings += 1,
        .note => {},
    }
    d.total += 1;
    d.hide_notes = false;

    switch (d.output) {
        .ignore => {},
        .to_writer => |*ctx| {
            const mode = mode: {
                if (d.color == false) break :mode .no_color;
                if (d.color == true and ctx.mode == .no_color) break :mode .escape_codes;
                break :mode ctx.mode;
            };
            const details = details: {
                if (!d.details) break :details false;
                const prev_location = ctx.prev_location orelse break :details true;
                const location = msg.location orelse break :details true;
                if (prev_location.line_no != location.line_no) break :details true;
                if (prev_location.col != location.col) break :details true;
                if (!mem.eql(u8, prev_location.path, location.path)) break :details true;
                break :details false;
            };
            msg.write(.{ .mode = mode, .writer = ctx.writer, .style = .{} }, details) catch {
                return error.FatalError;
            };
            ctx.prev_location = msg.location;
        },
        .to_list => |*list| {
            const arena = list.arena.allocator();
            try list.messages.append(list.arena.child_allocator, .{
                .kind = msg.kind,
                .effective_kind = msg.effective_kind,
                .text = try arena.dupe(u8, msg.text),
                .opt = msg.opt,
                .extension = msg.extension,
                .location = msg.location,
            });
        },
    }
}
