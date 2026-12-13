const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const assert = std.debug.assert;
const big = std.math.big;
const Io = std.Io;

const Attribute = @import("Attribute.zig");
const Builtins = @import("Builtins.zig");
const evalBuiltin = @import("Builtins/eval.zig").eval;
const char_info = @import("char_info.zig");
const Compilation = @import("Compilation.zig");
const Diagnostics = @import("Diagnostics.zig");
const InitList = @import("InitList.zig");
const Preprocessor = @import("Preprocessor.zig");
const record_layout = @import("record_layout.zig");
const Source = @import("Source.zig");
const StringId = @import("StringInterner.zig").StringId;
const SymbolStack = @import("SymbolStack.zig");
const Symbol = SymbolStack.Symbol;
const Tokenizer = @import("Tokenizer.zig");
const number_literal = Tokenizer.number_literal;
const text_literal = Tokenizer.text_literal;
const Tree = @import("Tree.zig");
const Token = Tree.Token;
const TokenIndex = Tree.TokenIndex;
const Node = Tree.Node;
const TypeStore = @import("TypeStore.zig");
const Type = TypeStore.Type;
const QualType = TypeStore.QualType;
const Value = @import("Value.zig");
const ArmLdrex = @import("LangOpts.zig").ArmLdrex;

pub const Diagnostic = @import("Parser/Diagnostic.zig");

const NodeList = std.ArrayList(Node.Index);
const TentativeDefinitionKey = struct {
    name: StringId,
    kind: Kind,

    const Kind = enum {
        incomplete_type,
        tentative_array,
    };

    fn incompleteType(name: StringId) TentativeDefinitionKey {
        return .{ .name = name, .kind = .incomplete_type };
    }

    fn tentativeArray(name: StringId) TentativeDefinitionKey {
        return .{ .name = name, .kind = .tentative_array };
    }
};

const Switch = struct {
    default: ?TokenIndex = null,
    ranges: std.ArrayList(Range) = .empty,
    qt: QualType,
    unpromoted_qt: QualType,
    comp: *const Compilation,

    const Range = struct {
        first: Value,
        last: Value,
        tok: TokenIndex,
    };

    fn coerceCase(s: *const Switch, p: *Parser, item: *Result, tok: TokenIndex) Error!void {
        if (s.qt.isInvalid() or s.unpromoted_qt.isInvalid() or item.qt.isInvalid() or
            !s.qt.isRealInt(p.comp) or !item.qt.isRealInt(p.comp) or
            s.unpromoted_qt.hasIncompleteSize(p.comp))
        {
            return item.coerce(p, s.qt, tok, .assign);
        }

        try item.valueConversion(p);
        const unpromoted_qt = if (s.unpromoted_qt.get(p.comp, .@"enum")) |enum_ty| enum_ty.tag.? else s.unpromoted_qt;
        if (item.val.opt_ref != .none and unpromoted_qt.bitSizeof(p.comp) < item.qt.bitSizeof(p.comp)) {
            var converted = item.*;
            if (try converted.val.roundTrip(item.qt, unpromoted_qt, p.comp) == .changed) {
                try p.err(tok, .case_value_overflow, .{ item.*, converted });
            }
        }

        // Truncation is diagnosed against the unpromoted type above.
        try item.castToIntExtra(p, s.qt, tok, null);
    }

    fn add(s: *Switch, first: Value, last: Value, tok: TokenIndex) !?Range {
        for (s.ranges.items) |range| {
            if (last.compare(.gte, range.first, s.comp) and first.compare(.lte, range.last, s.comp)) {
                return range; // They overlap.
            }
        }
        try s.ranges.append(s.comp.gpa, .{
            .first = first,
            .last = last,
            .tok = tok,
        });
        return null;
    }
};

const Label = union(enum) {
    unresolved_goto: TokenIndex,
    label: Node.Index,
    named_break: TokenIndex,
};

const InitContext = enum {
    /// inits do not need to be compile-time constants
    runtime,
    /// constexpr variable, could be any scope but inits must be compile-time constants
    constexpr,
    /// static and global variables, inits must be compile-time constants
    static,
};

/// How the parser handles const int decl references when it is expecting an integer
/// constant expression.
const ConstDeclFoldingMode = enum {
    /// fold const decls as if they were literals
    fold_const_decls,
    /// fold const decls as if they were literals and issue GNU extension diagnostic
    gnu_folding_extension,
    /// fold const decls as if they were literals and issue VLA diagnostic
    gnu_vla_folding_extension,
    /// folding const decls is prohibited; return an unavailable value
    no_const_decl_folding,
};

pub const Error = Compilation.Error || error{ParsingFailed};

const Parser = @This();

// values from preprocessor
pp: *Preprocessor,
comp: *Compilation,
diagnostics: *Diagnostics,
tok_ids: []const Token.Id,
tok_i: TokenIndex = 0,

/// The AST being constructed.
tree: Tree,

// buffers used during compilation
syms: SymbolStack = .{},
strings: std.array_list.Aligned(u8, .@"4") = .empty,
labels: std.ArrayList(Label) = .empty,
list_buf: NodeList = .empty,
decl_buf: NodeList = .empty,
/// Function type parameters, also used for generic selection association
/// duplicate checking.
param_buf: std.ArrayList(Type.Func.Param) = .empty,
/// Enum type fields.
enum_buf: std.ArrayList(Type.Enum.Field) = .empty,
/// Record type fields.
record_buf: std.ArrayList(Type.Record.Field) = .empty,

wip_attrs: Attribute.Wip = .{},

/// Tentative definitions that require a delayed diagnostic unless completed later.
/// For incomplete records/enums, the key stores the type name and the value is a variable name token.
/// For incomplete arrays, the key stores the variable name and the value is the name token.
tentative_defs: std.AutoArrayHashMapUnmanaged(TentativeDefinitionKey, TokenIndex) = .empty,

maybe_unused_decl: std.AutoArrayHashMapUnmanaged(Node.Index, bool) = .empty,
/// Error count before the function body was parsed. No unused warnings are
/// issued if there were errors in the body.
local_unused_err_count: u32 = 0,

// configuration and miscellaneous info
extension_suppressed: bool = false,
contains_address_of_label: bool = false,
label_count: u32 = 0,
const_decl_folding: ConstDeclFoldingMode = .fold_const_decls,
record_static_assert_eval_note: bool = false,
/// location of first computed goto in function currently being parsed
/// if a computed goto is used, the function must contain an
/// address-of-label expression (tracked with contains_address_of_label)
computed_goto_tok: ?TokenIndex = null,

/// __auto_type may only be used with a single declarator. Keep track of the name
/// so that it is not used in its own initializer.
auto_type_decl_name: StringId = .empty,

init_context: InitContext = .runtime,

/// Various variables that are different for each function.
func: struct {
    /// null if not in function, will always be plain func
    qt: ?QualType = null,
    name: TokenIndex = 0,
    ident: ?Result = null,
    pretty_ident: ?Result = null,
    decl: Node.OptIndex = .null,
} = .{},

/// Various variables that are different for each record.
record: struct {
    // invalid means we're not parsing a record
    kind: Token.Id = .invalid,
    flexible_field: ?TokenIndex = null,
    start: usize = 0,

    fn addField(r: @This(), p: *Parser, name: StringId, tok: TokenIndex) Error!void {
        var i = p.record_members.items.len;
        while (i > r.start) {
            i -= 1;
            if (p.record_members.items[i].name == name) {
                try p.err(tok, .duplicate_member, .{p.tokSlice(tok)});
                try p.err(p.record_members.items[i].tok, .previous_definition, .{});
                break;
            }
        }
        try p.record_members.append(p.comp.gpa, .{ .name = name, .tok = tok });
    }

    fn addFieldsFromAnonymous(r: @This(), p: *Parser, record_ty: Type.Record) Error!void {
        for (record_ty.fields) |f| {
            if (f.name_tok == 0) {
                if (f.qt.getRecord(p.comp)) |field_record_ty| {
                    try r.addFieldsFromAnonymous(p, field_record_ty);
                }
            } else {
                try r.addField(p, f.name, f.name_tok);
            }
        }
    }
} = .{},
record_members: std.ArrayList(struct { tok: TokenIndex, name: StringId }) = .empty,

@"switch": ?*Switch = null,
in_loop: bool = false,
/// First token of the `_Generic` association expression being parsed.
generic_assoc_start: ?TokenIndex = null,
pragma_pack: ?u8 = null,
string_ids: struct {
    declspec_id: StringId,
    main_id: StringId,
    file: StringId,
    jmp_buf: StringId,
    sigjmp_buf: StringId,
    ucontext_t: StringId,
},
va_arg_pack_ctx: bitpack struct {
    valid: bool = false,
    variadic: bool = false,
    typed: bool = false,
} = .{},

/// Checks codepoint for various pedantic warnings
/// Returns true if diagnostic issued
fn checkIdentifierCodepointWarnings(p: *Parser, codepoint: u21, loc: Source.Location) Compilation.Error!bool {
    assert(codepoint >= 0x80);

    const prev_total = p.diagnostics.total;
    var bfa_buf: [1024]u8 = undefined;
    var bfa: std.heap.BufferFirstAllocator = .init(&bfa_buf, p.comp.gpa);
    var allocating: Io.Writer.Allocating = .init(bfa.allocator());
    defer allocating.deinit();

    if (!char_info.isC99IdChar(codepoint)) {
        const diagnostic: Diagnostic = .c99_compat;
        try p.diagnostics.add(.{
            .kind = diagnostic.kind,
            .text = diagnostic.fmt,
            .extension = diagnostic.extension,
            .opt = diagnostic.opt,
            .location = loc.expand(p.comp),
        });
    }
    if (char_info.isInvisible(codepoint)) {
        const diagnostic: Diagnostic = .unicode_zero_width;
        p.formatArgs(&allocating.writer, diagnostic.fmt, .{Codepoint.init(codepoint)}) catch return error.OutOfMemory;

        try p.diagnostics.add(.{
            .kind = diagnostic.kind,
            .text = allocating.written(),
            .extension = diagnostic.extension,
            .opt = diagnostic.opt,
            .location = loc.expand(p.comp),
        });
    }
    if (char_info.homoglyph(codepoint)) |resembles| {
        const diagnostic: Diagnostic = .unicode_homoglyph;
        p.formatArgs(&allocating.writer, diagnostic.fmt, .{ Codepoint.init(codepoint), resembles }) catch return error.OutOfMemory;

        try p.diagnostics.add(.{
            .kind = diagnostic.kind,
            .text = allocating.written(),
            .extension = diagnostic.extension,
            .opt = diagnostic.opt,
            .location = loc.expand(p.comp),
        });
    }
    return p.diagnostics.total != prev_total;
}

/// Issues diagnostics for the current extended identifier token
/// Return value indicates whether the token should be considered an identifier
/// true means consider the token to actually be an identifier
/// false means it is not
fn validateExtendedIdentifier(p: *Parser) !bool {
    assert(p.tok_ids[p.tok_i] == .extended_identifier);

    const slice = p.tokSlice(p.tok_i);
    const view = std.unicode.Utf8View.init(slice) catch {
        try p.err(p.tok_i, .invalid_utf8, .{});
        return error.FatalError;
    };
    var it = view.iterator();

    var valid_identifier = true;
    var warned = false;
    var len: usize = 0;
    var invalid_char: u21 = undefined;
    var loc = p.pp.tokens.items(.loc)[p.tok_i];

    var normalized = true;
    var last_canonical_class: char_info.CanonicalCombiningClass = .not_reordered;
    const standard = p.comp.langopts.standard;
    while (it.nextCodepoint()) |codepoint| {
        defer {
            len += 1;
            loc.byte_offset += std.unicode.utf8CodepointSequenceLength(codepoint) catch unreachable;
        }
        if (codepoint == '$') {
            warned = true;
            if (p.comp.langopts.dollars_in_identifiers) {
                const diagnostic: Diagnostic = .dollar_in_identifier_extension;
                try p.diagnostics.add(.{
                    .kind = diagnostic.kind,
                    .text = diagnostic.fmt,
                    .extension = diagnostic.extension,
                    .opt = diagnostic.opt,
                    .location = loc.expand(p.comp),
                });
            }
        }

        if (codepoint <= 0x7F) continue;
        if (!valid_identifier) continue;

        const allowed = standard.codepointAllowedInIdentifier(codepoint, len == 0);
        if (!allowed) {
            invalid_char = codepoint;
            valid_identifier = false;
            continue;
        }

        if (!warned) {
            warned = try p.checkIdentifierCodepointWarnings(codepoint, loc);
        }

        // Check NFC normalization.
        if (!normalized) continue;
        const canonical_class = char_info.getCanonicalClass(codepoint);
        if (@backingInt(last_canonical_class) > @backingInt(canonical_class) and
            canonical_class != .not_reordered)
        {
            normalized = false;
            try p.err(p.tok_i, .identifier_not_normalized, .{slice});
            continue;
        }
        if (char_info.isNormalized(codepoint) != .yes) {
            normalized = false;
            try p.err(p.tok_i, .identifier_not_normalized, .{Normalized.init(slice)});
        }
        last_canonical_class = canonical_class;
    }

    if (!valid_identifier) {
        if (len == 1) {
            try p.err(p.tok_i, .unexpected_character, .{Codepoint.init(invalid_char)});
            return false;
        } else {
            try p.err(p.tok_i, .invalid_identifier_start_char, .{Codepoint.init(invalid_char)});
        }
    }

    return true;
}

fn eatIdentifier(p: *Parser) !?TokenIndex {
    switch (p.tok_ids[p.tok_i]) {
        .identifier => {},
        .extended_identifier => {
            if (!try p.validateExtendedIdentifier()) {
                p.tok_i += 1;
                return null;
            }
        },
        else => return null,
    }
    p.tok_i += 1;

    // Handle illegal '$' characters in identifiers
    if (!p.comp.langopts.dollars_in_identifiers) {
        if (p.tok_ids[p.tok_i] == .invalid and p.tokSlice(p.tok_i)[0] == '$') {
            try p.err(p.tok_i, .dollars_in_identifiers, .{});
            p.tok_i += 1;
            return error.ParsingFailed;
        }
    }

    return p.tok_i - 1;
}

fn expectIdentifier(p: *Parser) Error!TokenIndex {
    const actual = p.tok_ids[p.tok_i];
    if (actual != .identifier and actual != .extended_identifier) {
        try p.errExpectedToken(.identifier);
        return error.ParsingFailed;
    }

    return (try p.eatIdentifier()) orelse error.ParsingFailed;
}

fn eatToken(p: *Parser, id: Token.Id) ?TokenIndex {
    assert(id != .identifier and id != .extended_identifier); // use eatIdentifier
    if (p.tok_ids[p.tok_i] == id) {
        defer p.tok_i += 1;
        return p.tok_i;
    } else return null;
}

fn expectToken(p: *Parser, expected: Token.Id) Error!TokenIndex {
    assert(expected != .identifier and expected != .extended_identifier); // use expectIdentifier
    const actual = p.tok_ids[p.tok_i];
    if (actual != expected) {
        try p.errExpectedToken(expected);
        return error.ParsingFailed;
    }
    defer p.tok_i += 1;
    return p.tok_i;
}

pub fn tokSlice(p: *Parser, tok: TokenIndex) []const u8 {
    if (p.tok_ids[tok].lexeme()) |some| return some;
    const loc = p.pp.tokens.items(.loc)[tok];
    var tmp_tokenizer: Tokenizer = .{
        .buf = p.comp.getSource(loc.id).buf,
        .langopts = p.comp.langopts,
        .index = loc.byte_offset,
        .source = .generated,
        .splice_locs = &.{},
    };
    const res = tmp_tokenizer.next();
    return tmp_tokenizer.buf[res.start..res.end];
}

fn expectClosing(p: *Parser, opening: TokenIndex, id: Token.Id) Error!void {
    _ = p.expectToken(id) catch |e| {
        if (e == error.ParsingFailed) {
            try p.err(opening, switch (id) {
                .r_paren => .to_match_paren,
                .r_brace => .to_match_brace,
                .r_bracket => .to_match_brace,
                else => unreachable,
            }, .{});
        }
        return e;
    };
}

pub fn err(p: *Parser, tok_i: TokenIndex, diagnostic: Diagnostic, args: anytype) Compilation.Error!void {
    if (p.extension_suppressed) {
        if (diagnostic.extension and diagnostic.kind == .off) return;
    }
    if (diagnostic.suppress_version) |some| if (p.comp.langopts.standard.atLeast(some)) return;
    if (diagnostic.suppress_unless_version) |some| if (!p.comp.langopts.standard.atLeast(some)) return;
    if (p.diagnostics.effectiveKind(diagnostic) == .off) return;

    var bfa_buf: [1024]u8 = undefined;
    var bfa: std.heap.BufferFirstAllocator = .init(&bfa_buf, p.comp.gpa);
    var allocating: Io.Writer.Allocating = .init(bfa.allocator());
    defer allocating.deinit();

    p.formatArgs(&allocating.writer, diagnostic.fmt, args) catch return error.OutOfMemory;

    const tok = p.pp.tokens.get(tok_i);
    var loc = tok.loc;
    if (tok_i != 0 and tok.id == .eof) {
        // if the token is EOF, point at the end of the previous token instead
        const prev = p.pp.tokens.get(tok_i - 1);
        loc = prev.loc;
        loc.byte_offset += @intCast(p.tokSlice(tok_i - 1).len);
    }
    try p.diagnostics.addWithLocation(p.comp, .{
        .kind = diagnostic.kind,
        .text = allocating.written(),
        .opt = diagnostic.opt,
        .extension = diagnostic.extension,
        .location = loc.expand(p.comp),
    }, p.pp.expansionSlice(tok_i), true);
}

fn formatArgs(p: *Parser, w: *Io.Writer, fmt: []const u8, args: anytype) !void {
    var i: usize = 0;
    inline for (comptime std.meta.fieldNames(@TypeOf(args))) |arg_name| {
        const arg = @field(args, arg_name);
        i += switch (@TypeOf(arg)) {
            []const u8 => try Diagnostics.formatString(w, fmt[i..], arg),
            Tree.Token.Id => try formatTokenId(w, fmt[i..], arg),
            QualType => try p.formatQualType(w, fmt[i..], arg),
            Result => try p.formatResult(w, fmt[i..], arg),
            *Result => try p.formatResult(w, fmt[i..], arg.*),
            Enumerator, *Enumerator => try p.formatResult(w, fmt[i..], .{
                .node = undefined,
                .val = arg.val,
                .qt = arg.qt,
            }),
            *const Attribute.Wip.Parsed, *Attribute.Wip.Parsed => try formatAttributeName(w, fmt[i..], arg),
            Attribute => try formatAttributeName(w, fmt[i..], arg),
            else => switch (@typeInfo(@TypeOf(arg))) {
                .int, .comptime_int => try Diagnostics.formatInt(w, fmt[i..], arg),
                .pointer => try Diagnostics.formatString(w, fmt[i..], arg),
                .@"struct" => try arg.format(w, fmt[i..]),
                else => comptime unreachable,
            },
        };
    }
    try w.writeAll(fmt[i..]);
}

fn formatTokenId(w: *Io.Writer, fmt: []const u8, tok_id: Tree.Token.Id) !usize {
    const i = Diagnostics.templateIndex(w, fmt, "{tok_id}");
    try w.writeAll(tok_id.symbol());
    return i;
}

fn formatQualType(p: *Parser, w: *Io.Writer, fmt: []const u8, qt: QualType) !usize {
    const i = Diagnostics.templateIndex(w, fmt, "{qt}");
    try w.writeByte('\'');
    try qt.print(p.comp, w);
    try w.writeByte('\'');

    if (qt.isAuto()) return i;
    if (qt.get(p.comp, .vector)) |vector_ty| {
        try w.print(" (vector of {d} '", .{vector_ty.len});
        try vector_ty.elem.printDesugared(p.comp, w);
        try w.writeAll("' values)");
    } else if (qt.shouldDesugar(p.comp)) {
        try w.writeAll(" (aka '");
        try qt.printDesugared(p.comp, w);
        try w.writeAll("')");
    }
    return i;
}

fn formatResult(p: *Parser, w: *Io.Writer, fmt: []const u8, res: Result) !usize {
    const i = Diagnostics.templateIndex(w, fmt, "{value}");
    switch (res.val.opt_ref) {
        .none => try w.writeAll("(none)"),
        .null => try w.writeAll("nullptr_t"),
        else => if (try res.val.print(res.qt, p.comp, w)) |nested| switch (nested) {
            .pointer => |ptr| {
                const ptr_node: Node.Index = @fromBackingInt(ptr.node);
                const decl_name = p.tree.tokSlice(ptr_node.tok(&p.tree));
                try ptr.offset.printPointer(decl_name, p.comp, w);
            },
        },
    }
    return i;
}

fn formatAttributeName(w: *Io.Writer, fmt: []const u8, attr: anytype) !usize {
    const i = Diagnostics.templateIndex(w, fmt, "{at}");

    try w.writeByte('\'');
    if (attr.syntax == .standard and attr.name != .standard) {
        try w.writeAll(@tagName(attr.name));
        try w.writeAll("::");
    }
    switch (attr.name) {
        .aro => {},
        inline else => |tag| try w.writeAll(@tagName(tag)),
    }
    try w.writeByte('\'');
    return i;
}

const Normalized = struct {
    str: []const u8,

    fn init(str: []const u8) Normalized {
        return .{ .str = str };
    }

    pub fn format(ctx: Normalized, w: *Io.Writer, fmt: []const u8) Io.Writer.Error!usize {
        const i = Diagnostics.templateIndex(w, fmt, "{normalized}");
        var it: std.unicode.Utf8Iterator = .{
            .bytes = ctx.str,
            .i = 0,
        };
        while (it.nextCodepoint()) |codepoint| {
            if (codepoint < 0x7F) {
                try w.writeByte(@intCast(codepoint));
            } else if (codepoint < 0xFFFF) {
                try w.writeAll("\\u");
                try w.printInt(codepoint, 16, .upper, .{
                    .fill = '0',
                    .width = 4,
                });
            } else {
                try w.writeAll("\\U");
                try w.printInt(codepoint, 16, .upper, .{
                    .fill = '0',
                    .width = 8,
                });
            }
        }
        return i;
    }
};

const Codepoint = struct {
    codepoint: u21,

    fn init(codepoint: u21) Codepoint {
        return .{ .codepoint = codepoint };
    }

    pub fn format(ctx: Codepoint, w: *Io.Writer, fmt: []const u8) Io.Writer.Error!usize {
        const i = Diagnostics.templateIndex(w, fmt, "{codepoint}");
        try w.print("{X:0>4}", .{ctx.codepoint});
        return i;
    }
};

const Escaped = struct {
    str: []const u8,

    fn init(str: []const u8) Escaped {
        return .{ .str = str };
    }

    pub fn format(ctx: Escaped, w: *Io.Writer, fmt: []const u8) Io.Writer.Error!usize {
        const i = Diagnostics.templateIndex(w, fmt, "{s}");
        try std.zig.stringEscape(ctx.str, w);
        return i;
    }
};

pub fn Choices(comptime E: type) type {
    return struct {
        choices: []const E,
        quote: ?u8,

        pub fn init(choices: []const E, quote: ?u8) @This() {
            return .{ .choices = choices, .quote = quote };
        }

        pub fn format(ctx: @This(), w: *Io.Writer, fmt: []const u8) Io.Writer.Error!usize {
            const i = Diagnostics.templateIndex(w, fmt, "{choices}");

            for (ctx.choices, 0..) |choice, choice_i| {
                if (choice_i != 0) {
                    if (ctx.choices.len > 2) try w.writeByte(',');
                    try w.writeByte(' ');
                    if (choice_i == ctx.choices.len - 1) try w.writeAll("and ");
                }

                if (ctx.quote) |q| try w.writeByte(q);
                if (@hasDecl(E, "str")) {
                    try w.writeAll(choice.str());
                } else {
                    try w.writeAll(@tagName(choice));
                }
                if (ctx.quote) |q| try w.writeByte(q);
            }

            return i;
        }
    };
}

pub const ChoicesStr = struct {
    choices: []const []const u8,
    quote: ?u8,

    pub fn init(choices: []const []const u8, quote: ?u8) @This() {
        return .{ .choices = choices, .quote = quote };
    }

    pub fn format(ctx: @This(), w: *Io.Writer, fmt: []const u8) Io.Writer.Error!usize {
        const i = Diagnostics.templateIndex(w, fmt, "{choices}");

        for (ctx.choices, 0..) |choice, choice_i| {
            if (choice_i != 0) {
                if (ctx.choices.len > 2) try w.writeByte(',');
                try w.writeByte(' ');
                if (choice_i == ctx.choices.len - 1) try w.writeAll("and ");
            }

            if (ctx.quote) |q| try w.writeByte(q);
            try w.writeAll(choice);
            if (ctx.quote) |q| try w.writeByte(q);
        }

        return i;
    }
};

pub fn todo(p: *Parser, msg: []const u8) Error {
    try p.err(p.tok_i, .todo, .{msg});
    return error.ParsingFailed;
}

pub fn errValueChanged(p: *Parser, tok_i: TokenIndex, diagnostic: Diagnostic, res: Result, old_val: Value, int_qt: QualType) Compilation.Error!void {
    const zero_str = if (res.val.isZero(p.comp)) "non-zero " else "";
    const old_res: Result = .{
        .node = undefined,
        .val = old_val,
        .qt = res.qt,
    };
    const new_res: Result = .{
        .node = undefined,
        .val = res.val,
        .qt = int_qt,
    };
    try p.err(tok_i, diagnostic, .{ res.qt, int_qt, zero_str, old_res, new_res });
}

fn checkDeprecatedUnavailable(p: *Parser, opt_node: anytype, usage_tok: TokenIndex) !void {
    const node: Node.Index = opt_node.unpack() orelse return;
    const am = &p.tree.attr_map;
    if (am.getAttribute(node, .@"error")) |attr| {
        try p.codegenDiagnostic(usage_tok, .error_attribute, .{ p.tokSlice(node.tok(&p.tree)), Escaped.init(attr.args.@"error") });
    }
    if (am.getAttribute(node, .warning)) |attr| {
        try p.codegenDiagnostic(usage_tok, .warning_attribute, .{ p.tokSlice(node.tok(&p.tree)), Escaped.init(attr.args.warning) });
    }
    if (am.getAttribute(node, .unavailable)) |attr| {
        try p.errDeprecated(usage_tok, .unavailable, attr.args.unavailable);

        const decl_name_tok = node.tok(&p.tree);
        try p.err(attr.tok, .unavailable_note, .{p.tokSlice(decl_name_tok)});
        return error.ParsingFailed;
    }
    if (am.getAttribute(node, .deprecated)) |attr| {
        const deprecated = attr.args.deprecated;
        try p.errDeprecated(usage_tok, .deprecated_declarations, deprecated.msg);
        if (deprecated.replacement) |replacement| {
            try p.err(usage_tok, .deprecated_alternative, .{replacement});
        }
        const decl_name_tok = node.tok(&p.tree);
        try p.err(attr.tok, .deprecated_note, .{p.tokSlice(decl_name_tok)});
    }
}

fn codegenDiagnostic(p: *Parser, usage_tok: TokenIndex, diagnostic: Diagnostic, args: anytype) !void {
    assert(!diagnostic.extension);
    assert(diagnostic.suppress_unless_version == null);
    assert(diagnostic.suppress_version == null);
    if (p.diagnostics.effectiveKind(diagnostic) == .off) return;

    var bfa_buf: [1024]u8 align(4) = undefined;
    var bfa: std.heap.BufferFirstAllocator = .init(&bfa_buf, p.comp.gpa);
    var allocating: Io.Writer.Allocating = .initAligned(bfa.allocator(), .of(u32));
    defer allocating.deinit();

    p.formatArgs(&allocating.writer, diagnostic.fmt, args) catch return error.OutOfMemory;

    const remainder = 4 - allocating.written().len % 4;
    allocating.writer.splatByteAll(0, remainder) catch return error.OutOfMemory;

    const node = try p.tree.addNode(.{
        .codegen_diagnostic = .{
            .tok = usage_tok,
            .kind = diagnostic.kind,
            .opt = diagnostic.opt,
            .text = @ptrCast(@alignCast(allocating.written())),
        },
    });
    try p.decl_buf.append(p.comp.gpa, node);
}

fn errDeprecated(p: *Parser, tok_i: TokenIndex, diagnostic: Diagnostic, msg: ?[]const u8) Compilation.Error!void {
    const colon_str: []const u8 = if (msg != null) ": " else "";
    return p.err(tok_i, diagnostic, .{ p.tokSlice(tok_i), colon_str, Escaped.init(msg orelse "") });
}

fn addNode(p: *Parser, node: Tree.Node) Allocator.Error!Node.Index {
    return p.tree.addNode(node);
}

fn errExpectedToken(p: *Parser, expected: Token.Id) Compilation.Error!void {
    const actual = p.tok_ids[p.tok_i];
    switch (actual) {
        .invalid => try p.err(p.tok_i, .expected_invalid, .{expected}),
        .eof => try p.err(p.tok_i, .expected_eof, .{expected}),
        else => try p.err(p.tok_i, .expected_token, .{ expected, actual }),
    }
}

/// Recursively sets the defintion field of `tentative_decl` to `definition`.
pub fn setTentativeDeclDefinition(p: *Parser, tentative_decl: Node.Index, definition: Node.Index) void {
    const node_data = &p.tree.nodes.items(.data)[@backingInt(tentative_decl)];
    switch (p.tree.nodes.items(.tag)[@backingInt(tentative_decl)]) {
        .fn_proto => {},
        .variable => {},
        else => return,
    }

    const prev: Node.OptIndex = @fromBackingInt(node_data[2]);

    node_data[2] = @backingInt(definition);
    if (prev.unpack()) |some| {
        p.setTentativeDeclDefinition(some, definition);
    }
}

/// Resolves file-scope tentative definitions, then clears definition fields of
/// declarations that were not defined.
fn finalizeTentativeDefinitions(p: *Parser) Allocator.Error!void {
    var finalized: std.AutoHashMapUnmanaged(StringId, void) = .empty;
    defer finalized.deinit(p.comp.gpa);

    const tags = p.tree.nodes.items(.tag);
    const data = p.tree.nodes.items(.data);

    var i = p.tree.root_decls.items.len;
    while (i > 0) {
        i -= 1;
        const root_decl = p.tree.root_decls.items[i];
        switch (tags[@backingInt(root_decl)]) {
            .fn_proto => {
                const node_data = &data[@backingInt(root_decl)];
                if (node_data[2] != @backingInt(Node.OptIndex.null)) {
                    if (tags[node_data[2]] != .fn_def) {
                        node_data[2] = @backingInt(Node.OptIndex.null);
                    }
                }
            },
            .variable => {
                const variable = root_decl.get(&p.tree).variable;
                const node_data = &data[@backingInt(root_decl)];
                if (variable.storage_class != .@"extern") {
                    const name = try p.comp.internString(p.tree.tokSlice(variable.name_tok));
                    const gop = try finalized.getOrPut(p.comp.gpa, name);
                    if (!gop.found_existing and (node_data[2] == @backingInt(Node.OptIndex.null) or tags[node_data[2]] != .variable_def)) {
                        p.setTentativeDeclDefinition(root_decl, root_decl);
                    }
                }
                if (node_data[2] != @backingInt(Node.OptIndex.null)) {
                    if (node_data[2] == @backingInt(root_decl) or
                        (tags[node_data[2]] != .variable_def and !p.isTentativeDefinitionNode(@fromBackingInt(node_data[2]))))
                    {
                        node_data[2] = @backingInt(Node.OptIndex.null);
                    }
                }
            },
            else => {},
        }
    }
}

fn isTentativeDefinitionNode(p: *Parser, node: Node.Index) bool {
    const var_node = p.getNode(node, .variable) orelse return false;
    return var_node.storage_class != .@"extern";
}

fn completesTentativeArray(p: *Parser, name: StringId, qt: QualType) bool {
    if (!p.tentative_defs.contains(.tentativeArray(name))) return false;
    const array_ty = qt.get(p.comp, .array) orelse return false;
    if (array_ty.len != .fixed) return false;

    const prev = p.syms.findSymbol(name) orelse return false;
    if (prev.kind != .decl) return false;
    const prev_array_ty = prev.qt.get(p.comp, .array) orelse return false;
    if (prev_array_ty.len != .incomplete) return false;

    return qt.eqlQualified(prev.qt, p.comp);
}

fn findLabel(p: *Parser, name: []const u8) ?TokenIndex {
    for (p.labels.items) |item| {
        switch (item) {
            .label => |l| {
                const prev_label = l.tok(&p.tree);
                if (mem.eql(u8, p.tokSlice(prev_label), name)) {
                    p.markUsed(l);
                    return prev_label;
                }
            },
            .unresolved_goto => {},
            .named_break => {},
        }
    }
    return null;
}

fn nodeIs(p: *Parser, node: Node.Index, comptime tag: std.meta.Tag(Tree.Node)) bool {
    return p.getNode(node, tag) != null;
}

pub fn getDecayedStringLiteral(p: *Parser, node: Node.Index) ?Value {
    var cur = node;
    while (true) {
        switch (cur.get(&p.tree)) {
            .paren_expr => |un| cur = un.operand,
            .string_literal_expr => return p.tree.value_map.get(cur),
            .cast => |cast| switch (cast.kind) {
                .no_op, .bitcast, .array_to_pointer => cur = cast.operand,
                else => return null,
            },
            else => return null,
        }
    }
}

fn getNode(p: *Parser, node: Node.Index, comptime tag: std.meta.Tag(Tree.Node)) ?@FieldType(Node, @tagName(tag)) {
    loop: switch (node.get(&p.tree)) {
        .paren_expr => |un| continue :loop un.operand.get(&p.tree),
        tag => |data| return data,
        else => return null,
    }
}

/// Like `getNode(node, .builtin_ref)` but also looks through generic selections.
fn getBuiltinRef(p: *Parser, node: Node.Index) ?Node.BuiltinRef {
    loop: switch (node.get(&p.tree)) {
        .paren_expr => |un| continue :loop un.operand.get(&p.tree),
        .generic_expr => |generic| continue :loop generic.chosen.get(&p.tree),
        .generic_association_expr => |assoc| continue :loop assoc.expr.get(&p.tree),
        .generic_default_expr => |default| continue :loop default.expr.get(&p.tree),
        .builtin_ref => |builtin_ref| return builtin_ref,
        else => return null,
    }
}

/// Builtin functions must be directly called. `expr_start` is the first token
/// of the expression that refers to the builtin.
fn checkBuiltinCalled(p: *Parser, name_tok: TokenIndex, expr_start: TokenIndex) Error!void {
    for (p.tok_ids[p.tok_i..]) |id| switch (id) {
        .r_paren => {}, // closing grouped expr
        .l_paren => return, // beginning of a call
        else => break,
    };
    if (p.generic_assoc_start) |assoc_start| whole: {
        // A builtin that is the whole expression of a `_Generic` association
        // is checked by `genericSelection` if that association is chosen.
        for (p.tok_ids[assoc_start..expr_start]) |id| {
            if (id != .l_paren) break :whole;
        }
        const end = p.tok_i + (expr_start - assoc_start);
        if (end >= p.tok_ids.len) break :whole;
        for (p.tok_ids[p.tok_i..end]) |id| {
            if (id != .r_paren) break :whole;
        }
        switch (p.tok_ids[end]) {
            .comma, .r_paren => return,
            else => {},
        }
    }
    try p.err(name_tok, .builtin_must_be_called, .{});
    return error.ParsingFailed;
}

pub fn isAddressOfStringLiteral(p: *Parser, node: Node.Index) bool {
    const addr_of = p.getNode(node, .addr_of_expr) orelse return false;
    return p.nodeIs(addr_of.operand, .string_literal_expr);
}

// TODO pragma in any position and shoud be checked in eatToken
fn pragma(p: *Parser) Compilation.Error!bool {
    var found_pragma = false;
    while (p.eatToken(.keyword_pragma)) |_| {
        found_pragma = true;

        const name_tok = p.tok_i;
        const name = p.tokSlice(name_tok);

        const end_idx = mem.findScalarPos(Token.Id, p.tok_ids, p.tok_i, .nl).?;
        const pragma_len = @as(TokenIndex, @intCast(end_idx)) - p.tok_i;
        defer p.tok_i += pragma_len + 1; // skip past .nl as well
        if (p.comp.getPragma(name)) |prag| {
            try prag.parserCB(p, p.tok_i);
        }
    }
    return found_pragma;
}

/// Issue errors for top-level definitions whose type was never completed.
fn diagnoseIncompleteDefinitions(p: *Parser) !void {
    @branchHint(.cold);

    for (p.decl_buf.items) |decl_index| {
        const node = decl_index.get(&p.tree);
        const forward = switch (node) {
            .struct_forward_decl, .union_forward_decl, .enum_forward_decl => |forward| forward,
            else => continue,
        };

        const decl_type_name = switch (forward.container_qt.base(p.comp).type) {
            .@"struct", .@"union" => |record_ty| record_ty.name,
            .@"enum" => |enum_ty| enum_ty.name,
            else => unreachable,
        };

        const tentative_def_tok = p.tentative_defs.get(.incompleteType(decl_type_name)) orelse continue;
        try p.err(tentative_def_tok, .tentative_definition_incomplete, .{forward.container_qt});
        try p.err(forward.name_or_kind_tok, .forward_declaration_here, .{forward.container_qt});
    }
}

fn diagnoseTentativeArrays(p: *Parser) !void {
    for (p.tentative_defs.keys(), p.tentative_defs.values()) |key, tok| {
        if (key.kind != .tentative_array) continue;
        try p.err(tok, .tentative_array, .{});
    }
}

fn diagnoseUnusedLocals(p: *Parser) !void {
    defer p.maybe_unused_decl.clearRetainingCapacity();
    // Don't warn about unused locals if there were error in the function body.
    if (p.diagnostics.errors != p.local_unused_err_count) return;

    for (p.maybe_unused_decl.keys(), p.maybe_unused_decl.values()) |unused_decl, used| {
        if (used) continue;
        const name_tok = unused_decl.tok(&p.tree);
        try p.err(name_tok, switch (unused_decl.get(&p.tree)) {
            .variable => .unused_variable,
            .param => .unused_param,
            .typedef => .unused_typedef,
            .labeled_stmt => .unused_label,
            .empty_decl => continue,
            else => unreachable,
        }, .{p.tokSlice(name_tok)});
    }
}

fn addMaybeUnusued(p: *Parser, decl_node: Node.Index) !void {
    if (p.tree.attr_map.hasAttribute(decl_node, .unused)) {
        p.markUsed(decl_node); // Might have added an empty_decl.
        return;
    }

    switch (decl_node.get(&p.tree)) {
        .variable => |variable| {
            if (variable.storage_class == .@"extern") return;
            if (p.func.qt == null) return;
            if (p.diagnostics.severity(.@"unused-variable") == .off) return;
        },
        .param => {
            if (p.diagnostics.severity(.@"unused-parameter") == .off) return;
        },
        .typedef => {
            if (p.func.qt == null) return;
            if (p.diagnostics.severity(.@"unused-local-typedef") == .off) return;
        },
        .labeled_stmt => {
            if (p.diagnostics.severity(.@"unused-label") == .off) return;
        },
        .empty_decl => {
            if (p.diagnostics.severity(.@"unused-variable") == .off) return;
        },
        else => return,
    }

    const got = try p.maybe_unused_decl.getOrPut(p.comp.gpa, decl_node);
    if (!got.found_existing) got.value_ptr.* = false;
}

fn markUsed(p: *Parser, decl_node: Node.Index) void {
    if (p.maybe_unused_decl.getPtr(decl_node)) |val| {
        val.* = true;
    }
}

fn diagnoseIgnoredAttrs(p: *Parser) !void {
    for (p.wip_attrs.attrs.items[p.wip_attrs.top..]) |*attr| {
        if (attr.used_as_type_attr) continue;
        if (attr.syntax == .standard) {
            try p.err(attr.tok, .invalid_on_types, .{attr});
            continue;
        }
        try p.err(attr.tok, .ignored_on_types, .{attr});
    }
}

fn diagnoseUnusedValue(p: *Parser, node: Node.Index, prev_total: usize) Error!void {
    const qt = node.qt(&p.tree);
    if (qt.is(p.comp, .void)) return;
    if (qt.isInvalid()) return;
    // Don't warn about unused result if the expression contained errors.
    if (p.diagnostics.errors != prev_total) return;

    var cur = node;
    loop: switch (cur.get(&p.tree)) {
        .assign_expr,
        .mul_assign_expr,
        .div_assign_expr,
        .mod_assign_expr,
        .add_assign_expr,
        .sub_assign_expr,
        .shl_assign_expr,
        .shr_assign_expr,
        .bit_and_assign_expr,
        .bit_xor_assign_expr,
        .bit_or_assign_expr,
        .pre_inc_expr,
        .pre_dec_expr,
        .post_inc_expr,
        .post_dec_expr,
        => {},
        .equal_expr => try p.err(cur.tok(&p.tree), .unused_comparison, .{"equality"}),
        .not_equal_expr => try p.err(cur.tok(&p.tree), .unused_comparison, .{"inequality"}),
        .less_than_expr,
        .less_than_equal_expr,
        .greater_than_expr,
        .greater_than_equal_expr,
        => try p.err(cur.tok(&p.tree), .unused_comparison, .{"relational"}),
        .call_expr => |call| {
            const call_info = p.tree.calledFunctionAttr(call.callee, .warn_unused_result) orelse return;
            if (call_info.attr) |attr| {
                const msg = attr.args.warn_unused_result;
                const colon_str: []const u8 = if (msg != null) ": " else "";
                try p.err(call.callee.tok(&p.tree), .warn_unused_result, .{ p.tokSlice(call_info.tok), attr, colon_str, Escaped.init(msg orelse "") });
            }
        },
        .builtin_call_expr => |call| {
            const expanded = p.comp.builtins.lookup(p.tokSlice(call.builtin_tok));
            if (expanded.attributes.pure) try p.err(call.builtin_tok, .builtin_unused, .{"pure"});
            if (expanded.attributes.@"const") try p.err(call.builtin_tok, .builtin_unused, .{"const"});
        },
        .stmt_expr => |stmt_expr| {
            const compound = stmt_expr.operand.get(&p.tree).compound_stmt;
            cur = compound.body[compound.body.len - 1];
            continue :loop cur.get(&p.tree);
        },
        .comma_expr => |comma| {
            cur = comma.rhs;
            continue :loop cur.get(&p.tree);
        },
        .paren_expr => |grouped| {
            cur = grouped.operand;
            continue :loop cur.get(&p.tree);
        },
        else => try p.err(cur.tok(&p.tree), .unused_value, .{}),
    }
}

fn diagnoseC99Keyword(p: *Parser) !void {
    if (p.comp.langopts.standard.atLeast(.c99)) return;
    try p.err(p.tok_i, .c99_extension, .{p.tokSlice(p.tok_i)});
}

fn diagnoseC11Keyword(p: *Parser) !void {
    const c11 = p.comp.langopts.standard.atLeast(.c11);
    try p.err(p.tok_i, if (c11) .pre_c11_compat else .c11_extension, .{p.tokSlice(p.tok_i)});
}

fn diagnoseC23Keyword(p: *Parser) !void {
    // Not an assert because typeof is also a GNU keyword.
    if (!p.comp.langopts.standard.atLeast(.c23)) return;
    try p.err(p.tok_i, .pre_c23_compat, .{p.tokSlice(p.tok_i)});
}

/// root : (decl | assembly ';' | staticAssert)*
pub fn parse(pp: *Preprocessor) Compilation.Error!Tree {
    const gpa = pp.comp.gpa;
    assert(pp.linemarkers == .none);
    pp.comp.pragmaEvent(.before_parse);

    const expected_implicit_typedef_max = 7;
    try pp.tokens.ensureUnusedCapacity(gpa, expected_implicit_typedef_max);

    var p: Parser = .{
        .pp = pp,
        .comp = pp.comp,
        .diagnostics = pp.diagnostics,
        .tree = .{
            .comp = pp.comp,
            .tokens = undefined, // Set after implicit typedefs
        },
        .tok_ids = pp.tokens.items(.id),
        .string_ids = .{
            .declspec_id = try pp.comp.internString("__declspec"),
            .main_id = try pp.comp.internString("main"),
            .file = try pp.comp.internString("FILE"),
            .jmp_buf = try pp.comp.internString("jmp_buf"),
            .sigjmp_buf = try pp.comp.internString("sigjmp_buf"),
            .ucontext_t = try pp.comp.internString("ucontext_t"),
        },
    };
    errdefer p.tree.deinit();
    defer {
        p.labels.deinit(gpa);
        p.strings.deinit(gpa);
        p.syms.deinit(gpa);
        p.list_buf.deinit(gpa);
        p.decl_buf.deinit(gpa);
        p.param_buf.deinit(gpa);
        p.enum_buf.deinit(gpa);
        p.record_buf.deinit(gpa);
        p.record_members.deinit(gpa);
        p.wip_attrs.deinit(gpa);
        p.tentative_defs.deinit(gpa);
        p.maybe_unused_decl.deinit(gpa);
    }

    try p.syms.pushScope(&p);
    defer p.syms.popScope();

    {
        if (p.comp.langopts.hasChar8_T()) {
            try p.addImplicitTypedef("char8_t", .uchar);
        }
        try p.addImplicitTypedef("__int128_t", .int128);
        try p.addImplicitTypedef("__uint128_t", .uint128);
        if (p.comp.langopts.has_int24) {
            try p.addImplicitTypedef("__int24__", .int24);
            try p.addImplicitTypedef("__uint24", .uint24);
        }

        try p.addImplicitTypedef("__builtin_ms_va_list", .char_pointer);

        const va_list_qt = pp.comp.type_store.va_list;
        try p.addImplicitTypedef("__builtin_va_list", va_list_qt);
        pp.comp.type_store.va_list = try va_list_qt.decay(pp.comp);

        try p.addImplicitTypedef("__NSConstantString", pp.comp.type_store.ns_constant_string);

        if (p.comp.float80Type()) |float80_ty| {
            try p.addImplicitTypedef("__float80", float80_ty);
        }
        if (p.comp.target.hasAArch64ACLETypes()) {
            try p.addImplicitTypedef("__mfp8", .mfp8);
        }

        // Set here so that the newly generated tokens are included.
        p.tree.tokens = p.pp.tokens.slice();
    }
    const implicit_typedef_count = p.decl_buf.items.len;
    assert(implicit_typedef_count <= expected_implicit_typedef_max);

    outer: while (p.eatToken(.eof) == null) {
        p.rootItem() catch |er| switch (er) {
            error.ParsingFailed => {
                var parens: u32 = 0;
                while (true) : (p.tok_i += 1) switch (p.tok_ids[p.tok_i]) {
                    .l_paren, .l_brace => parens += 1,
                    .l_bracket => {
                        if (parens == 0 and p.tok_ids[p.tok_i + 1] == .l_bracket) continue :outer;
                        parens += 1;
                    },
                    .r_paren, .r_brace, .r_bracket => parens -|= 1,
                    // TODO https://github.com/ziglang/zig/issues/21507
                    .keyword_attribute1,
                    .keyword_attribute2,
                    .keyword_declspec,
                    .keyword_typedef,
                    .keyword_extern,
                    .keyword_static,
                    .keyword_auto,
                    .keyword_register,
                    .keyword_thread_local,
                    .keyword_c23_thread_local,
                    .keyword_thread,
                    .keyword_inline,
                    .keyword_inline1,
                    .keyword_inline2,
                    .keyword_noreturn,
                    .keyword_void,
                    .keyword_bool,
                    .keyword_c23_bool,
                    .keyword_char,
                    .keyword_short,
                    .keyword_int,
                    .keyword_long,
                    .keyword_signed,
                    .keyword_signed1,
                    .keyword_signed2,
                    .keyword_unsigned,
                    .keyword_float,
                    .keyword_double,
                    .keyword_complex,
                    .keyword_atomic,
                    .keyword_enum,
                    .keyword_struct,
                    .keyword_union,
                    .keyword_alignas,
                    .keyword_c23_alignas,
                    .identifier,
                    .extended_identifier,
                    .keyword_typeof,
                    .keyword_typeof1,
                    .keyword_typeof2,
                    .keyword_typeof_unqual,
                    .keyword_extension,
                    .keyword_bit_int,
                    => if (parens == 0) continue :outer,
                    .keyword_pragma => p.skipToPragmaSentinel(),
                    .eof => break :outer,
                    .semicolon => if (parens == 0) {
                        p.tok_i += 1;
                        continue :outer;
                    },
                    else => {},
                };
                comptime unreachable;
            },
            else => |e| return e,
        };
    }

    if (p.tentative_defs.count() > 0) {
        try p.diagnoseIncompleteDefinitions();
        try p.diagnoseTentativeArrays();
    }

    p.tree.root_decls = p.decl_buf;
    p.decl_buf = .empty;

    if (p.tree.root_decls.items.len == implicit_typedef_count) {
        try p.err(p.tok_i - 1, .empty_translation_unit, .{});
    }
    pp.comp.pragmaEvent(.after_parse);

    try p.finalizeTentativeDefinitions();

    return p.tree;
}

fn rootItem(p: *Parser) !void {
    if (try p.pragma()) return;

    const attr_state = p.wip_attrs.state(true);
    defer p.wip_attrs.restore(attr_state);
    try p.attributeSpecifier();

    if (try p.staticAssert()) return;
    if (try p.decl(.full)) return;
    if (p.eatToken(.keyword_extension)) |_| {
        const saved_extension = p.extension_suppressed;
        defer p.extension_suppressed = saved_extension;
        p.extension_suppressed = true;

        if (try p.decl(.full)) return;
        switch (p.tok_ids[p.tok_i]) {
            .semicolon => p.tok_i += 1,
            .keyword_static_assert,
            .keyword_c23_static_assert,
            .keyword_pragma,
            .keyword_extension,
            .keyword_asm,
            .keyword_asm1,
            .keyword_asm2,
            => {},
            else => try p.err(p.tok_i, .expected_external_decl, .{}),
        }
        return;
    }
    if (try p.assembly(.global)) |node| {
        try p.decl_buf.append(p.comp.gpa, node);
        return;
    }
    if (p.eatToken(.semicolon)) |tok| {
        try p.err(tok, .extra_semi, .{});
        const empty = try p.tree.addNode(.{ .empty_decl = .{
            .semicolon = tok,
        } });
        try p.decl_buf.append(p.comp.gpa, empty);
        return;
    }
    try p.err(p.tok_i, .expected_external_decl, .{});
    return error.ParsingFailed;
}

fn addImplicitTypedef(p: *Parser, name: []const u8, qt: QualType) !void {
    const gpa = p.comp.gpa;
    const start = p.comp.generated_buf.items.len;
    try p.comp.generated_buf.ensureUnusedCapacity(gpa, name.len + 1);
    p.comp.generated_buf.appendSliceAssumeCapacity(name);
    p.comp.generated_buf.appendAssumeCapacity('\n');

    const name_tok: u32 = @intCast(p.pp.tokens.len);
    p.pp.tokens.appendAssumeCapacity(.{ .id = .identifier, .loc = .{
        .id = .generated,
        .byte_offset = @intCast(start),
        .line = p.pp.generated_line,
    } });
    p.pp.generated_line += 1;

    const node = try p.addNode(.{
        .typedef = .{
            .name_tok = name_tok,
            .qt = qt,
            .implicit = true,
        },
    });

    const interned_name = try p.comp.internString(name);
    const typedef_qt = (try p.comp.type_store.put(gpa, .{ .typedef = .{
        .base = qt,
        .name = interned_name,
        .decl_node = node,
    } })).withQualifiers(qt);
    assert(try p.syms.defineTypedef(p, interned_name, typedef_qt, name_tok, node) == null);
    try p.decl_buf.append(gpa, node);
}

fn skipToPragmaSentinel(p: *Parser) void {
    while (true) : (p.tok_i += 1) {
        if (p.tok_ids[p.tok_i] == .nl) return;
        if (p.tok_ids[p.tok_i] == .eof) {
            p.tok_i -= 1;
            return;
        }
    }
}

fn skipTo(p: *Parser, id: Token.Id) void {
    var parens: u32 = 0;
    while (true) : (p.tok_i += 1) {
        if (p.tok_ids[p.tok_i] == id and parens == 0) {
            p.tok_i += 1;
            return;
        }
        switch (p.tok_ids[p.tok_i]) {
            .l_paren, .l_brace, .l_bracket => parens += 1,
            .r_paren, .r_brace, .r_bracket => if (parens != 0) {
                parens -= 1;
            },
            .keyword_pragma => p.skipToPragmaSentinel(),
            .eof => return,
            else => {},
        }
    }
}

/// Called after a typedef is defined
fn typedefDefined(p: *Parser, name: StringId, ty: QualType) void {
    if (name == p.string_ids.file) {
        p.comp.type_store.file = ty;
    } else if (name == p.string_ids.jmp_buf) {
        p.comp.type_store.jmp_buf = ty;
    } else if (name == p.string_ids.sigjmp_buf) {
        p.comp.type_store.sigjmp_buf = ty;
    } else if (name == p.string_ids.ucontext_t) {
        p.comp.type_store.ucontext_t = ty;
    }
}

// ====== declarations ======

/// decl
///  : declSpec (initDeclarator ( ',' initDeclarator)*)? ';'
///  | declSpec declarator decl* compoundStmt
fn decl(p: *Parser, kind: enum { simple, full }) Error!bool {
    const gpa = p.comp.gpa;
    _ = try p.pragma();
    const first_tok = p.tok_i;

    try p.attributeSpecifier();

    const decl_spec_start = p.tok_i;
    var decl_spec = (try p.declSpec()) orelse blk: {
        if (p.func.qt != null) {
            p.tok_i = first_tok;
            return false;
        }
        switch (p.tok_ids[decl_spec_start]) {
            .asterisk, .l_paren => {},
            .identifier, .extended_identifier => switch (p.tok_ids[decl_spec_start + 1]) {
                .identifier, .extended_identifier => {
                    // The most likely reason for `identifier identifier` is
                    // an unknown type name.
                    try p.err(p.tok_i, .unknown_type_name, .{p.tokSlice(p.tok_i)});
                    p.tok_i += 1;
                    break :blk DeclSpec{ .qt = .invalid };
                },
                else => {},
            },
            else => if (p.tok_i != decl_spec_start) {
                try p.err(p.tok_i, .expected_ident_or_l_paren, .{});
                return error.ParsingFailed;
            } else return false,
        }
        var builder: TypeStore.Builder = .{ .parser = p };
        break :blk DeclSpec{ .qt = try builder.finish() };
    };
    if (decl_spec.noreturn) |tok| {
        try p.wip_attrs.addKeyword(p, tok, &.{});
    }

    const declarator_attr_state = p.wip_attrs.state(false);

    var decl_node = try p.tree.addNode(.{ .empty_decl = .{
        .semicolon = first_tok,
    } });
    var init_d = (try p.initDeclarator(&decl_spec, decl_node)) orelse {
        _ = try p.expectToken(.semicolon);

        missing_decl: {
            if (decl_spec.qt.isInvalid() or decl_spec.qt.isAuto()) {
                try p.err(first_tok, .missing_declaration, .{});
                return true;
            }
            if (decl_spec.qt.type(p.comp) == .typeof) {
                // we follow GCC and clang's behavior here
                try p.err(first_tok, .missing_declaration, .{});
                return true;
            }
            switch (decl_spec.qt.base(p.comp).type) {
                .@"enum" => break :missing_decl,
                .@"struct", .@"union" => |record_ty| if (!record_ty.isAnonymous(p.comp)) break :missing_decl,
                else => {},
            }

            try p.err(first_tok, .missing_declaration, .{});
            return true;
        }

        const base_tag_name = @tagName(decl_spec.qt.base(p.comp).type);
        for (p.wip_attrs.attrs.items[p.wip_attrs.top..]) |wip_attr| {
            try p.err(wip_attr.tok, .ignored_record_attr, .{ &wip_attr, base_tag_name });
        }

        return true;
    };

    // Check for function definition.
    if (init_d.d.declarator_type == .func and init_d.initializer == null) fn_def: {
        switch (p.tok_ids[p.tok_i]) {
            .comma, .semicolon => break :fn_def,
            .l_brace => {},
            else => if (init_d.d.old_style_func == null) {
                try p.err(p.tok_i - 1, .expected_fn_body, .{});
                return true;
            },
        }
        if (p.func.qt != null) try p.err(p.tok_i, .func_not_in_root, .{});

        const interned_declarator_name = try p.comp.internString(p.tokSlice(init_d.d.name));
        const previous_decl = try p.syms.defineSymbol(p, interned_declarator_name, init_d.d.qt, init_d.d.name, decl_node, .{}, false);
        const func = p.func;
        p.func = .{
            .qt = init_d.d.qt,
            .name = init_d.d.name,
            .decl = .pack(decl_node),
        };
        defer p.func = func;

        // Check return type of 'main' function.
        if (interned_declarator_name == p.string_ids.main_id) {
            const func_ty = init_d.d.qt.get(p.comp, .func).?;
            const int_ty = func_ty.return_type.get(p.comp, .int);
            if (int_ty == null or int_ty.? != .int) {
                try p.err(init_d.d.name, .main_return_type, .{});
            }
        }

        try p.syms.pushScope(p);
        defer p.syms.popScope();

        // Collect old style parameter declarations.
        if (init_d.d.old_style_func != null) {
            try p.err(init_d.d.name, .def_no_proto_deprecated, .{});
            const param_buf_top = p.param_buf.items.len;
            defer p.param_buf.items.len = param_buf_top;

            // We cannot refer to the function type here because the pointer to
            // type_store.extra might get invalidated while parsing the param decls.
            const func_qt = init_d.d.qt.base(p.comp).qt;
            const params_len = func_qt.get(p.comp, .func).?.params.len;

            const new_params = try p.param_buf.addManyAsSlice(gpa, params_len);
            for (new_params) |*new_param| {
                new_param.name = .empty;
            }

            param_loop: while (true) {
                const param_decl_spec = (try p.declSpec()) orelse break;
                if (p.eatToken(.semicolon)) |semi| {
                    try p.err(semi, .missing_declaration, .{});
                    continue :param_loop;
                }

                while (true) {
                    const param_attr_state = p.wip_attrs.state(true);
                    defer p.wip_attrs.restore(param_attr_state);

                    var param_d = (try p.declarator(param_decl_spec.qt, .param)) orelse {
                        try p.err(first_tok, .missing_declaration, .{});
                        _ = try p.expectToken(.semicolon);
                        continue :param_loop;
                    };
                    try p.attributeSpecifier();

                    if (param_d.qt.hasIncompleteSize(p.comp)) {
                        if (param_d.qt.is(p.comp, .void)) {
                            try p.err(param_d.name, .invalid_void_param, .{});
                        } else {
                            try p.err(param_d.name, .parameter_incomplete_ty, .{param_d.qt});
                        }
                    } else {
                        // Decay params declared as functions or arrays to pointer.
                        param_d.qt = try param_d.qt.decay(p.comp);
                        // Apply potential nullability attributes.
                        param_d.qt = try p.wip_attrs.applyTypeAttrs(p, param_d.qt);
                    }

                    try param_decl_spec.validateParam(p);
                    const param_node = try p.addNode(.{
                        .param = .{
                            .name_tok = param_d.name,
                            .qt = param_d.qt,
                            .storage_class = switch (param_decl_spec.storage_class) {
                                .none => .auto,
                                .register => .register,
                                else => .auto, // Error reported in `validateParam`
                            },
                        },
                    });
                    try p.wip_attrs.applyDeclAttrs(p, param_node, null);

                    const name_str = p.tokSlice(param_d.name);
                    const interned_name = try p.comp.internString(name_str);
                    try p.syms.defineParam(p, interned_name, param_d.qt, param_d.name, param_node);

                    // find and correct parameter types
                    for (func_qt.get(p.comp, .func).?.params, new_params) |param, *new_param| {
                        if (param.name == interned_name) {
                            if (new_param.name == .empty) try p.addMaybeUnusued(param_node);
                            new_param.* = .{
                                .qt = param_d.qt,
                                .name = param.name,
                                .node = .pack(param_node),
                                .name_tok = param.name_tok,
                            };
                            p.markUsed(param.node.unpack().?);
                            break;
                        }
                    } else {
                        try p.err(param_d.name, .parameter_missing, .{name_str});
                    }

                    if (p.eatToken(.comma) == null) break;
                }
                _ = try p.expectToken(.semicolon);
            }

            const func_ty = func_qt.get(p.comp, .func).?;
            for (func_ty.params, new_params) |param, *new_param| {
                if (new_param.name == .empty) {
                    try p.err(param.name_tok, .param_not_declared, .{param.name.lookup(p.comp)});
                    new_param.* = param;
                    try p.syms.defineParam(p, param.name, .int, param.name_tok, param.node.unpack().?);
                }
            }
            // Update the functio type to contain the declared parameters.
            p.func.qt = try p.comp.type_store.put(gpa, .{ .func = .{
                .kind = .normal,
                .params = new_params,
                .return_type = func_ty.return_type,
            } });
        } else if (init_d.d.qt.get(p.comp, .func)) |func_ty| {
            for (func_ty.params) |param| {
                if (param.name == .empty) {
                    try p.err(param.name_tok, .omitting_parameter_name, .{});
                    continue;
                }

                // bypass redefinition check to avoid duplicate errors
                try p.syms.define(gpa, .{
                    .kind = .def,
                    .name = param.name,
                    .tok = param.name_tok,
                    .qt = param.qt,
                    .val = .{},
                    .node = param.node.unpack().?,
                });
                if (param.qt.isInvalid()) continue;

                if (param.qt.get(p.comp, .pointer)) |pointer_ty| {
                    if (pointer_ty.decayed) |decayed_qt| {
                        if (decayed_qt.get(p.comp, .array)) |array_ty| {
                            if (array_ty.len == .unspecified_variable) {
                                try p.err(param.name_tok, .unbound_vla, .{});
                            }
                        }
                    }
                }
                if (param.qt.hasIncompleteSize(p.comp) and !param.qt.is(p.comp, .void)) {
                    try p.err(param.name_tok, .parameter_incomplete_ty, .{param.qt});
                }
            }
        }

        var function: Tree.Node.Function = .{
            .name_tok = init_d.d.name,
            .@"inline" = decl_spec.@"inline" != null,
            .static = decl_spec.storage_class == .static,
            .qt = p.func.qt.?,
            .body = null,
            .definition = null,
        };

        try decl_spec.validateFnDef(p);
        try p.tree.setNode(.{ .function = function }, @backingInt(decl_node));
        try p.wip_attrs.applyDeclAttrs(p, decl_node, previous_decl);

        p.local_unused_err_count = p.diagnostics.errors;
        function.body = (try p.compoundStmt(true, null)) orelse {
            assert(init_d.d.old_style_func != null);
            try p.err(p.tok_i, .expected_fn_body, .{});
            return true;
        };
        try p.tree.setNode(.{ .function = function }, @backingInt(decl_node));

        try p.decl_buf.append(gpa, decl_node);

        // check gotos
        if (func.qt == null) {
            for (p.labels.items) |item| switch (item) {
                .label => {},
                .unresolved_goto => |tok| try p.err(tok, .undeclared_label, .{p.tokSlice(tok)}),
                .named_break => |tok| try p.err(tok, .named_break_not_enclosing, .{p.tokSlice(tok - 1)}),
            };
            if (p.computed_goto_tok) |goto_tok| {
                if (!p.contains_address_of_label) try p.err(goto_tok, .invalid_computed_goto, .{});
            }
            p.labels.items.len = 0;
            p.label_count = 0;
            p.contains_address_of_label = false;
            p.computed_goto_tok = null;
        }
        try p.diagnoseUnusedLocals();
        return true;
    }

    // Declare all variable/typedef declarators.
    var warned_auto = false;
    while (true) {
        if (init_d.d.old_style_func) |tok_i| try p.err(tok_i, .invalid_old_style_params, .{});

        if (decl_spec.storage_class == .typedef) {
            try decl_spec.validateDecl(p, init_d.asm_label);
            try p.tree.setNode(.{ .typedef = .{
                .name_tok = init_d.d.name,
                .qt = init_d.d.qt,
                .implicit = false,
            } }, @backingInt(decl_node));
        } else if (init_d.d.declarator_type == .func or init_d.d.qt.is(p.comp, .func)) {
            try decl_spec.validateFnDecl(p);
            try p.tree.setNode(.{ .function = .{
                .name_tok = init_d.d.name,
                .qt = init_d.d.qt,
                .static = decl_spec.storage_class == .static,
                .@"inline" = decl_spec.@"inline" != null,
                .body = null,
                .definition = null,
            } }, @backingInt(decl_node));
        } else {
            try decl_spec.validateDecl(p, init_d.asm_label);
            var node_qt = init_d.d.qt;
            if (p.func.qt == null and decl_spec.storage_class != .@"extern") {
                if (node_qt.get(p.comp, .array)) |array_ty| {
                    if (array_ty.len == .incomplete) {
                        // Create tentative array node with fixed type.
                        node_qt = try p.comp.type_store.put(gpa, .{ .array = .{
                            .elem = array_ty.elem,
                            .len = .{ .fixed = 1 },
                        } });
                    }
                }
            }

            try p.tree.setNode(.{
                .variable = .{
                    .name_tok = init_d.d.name,
                    .qt = node_qt,
                    .thread_local = decl_spec.thread_local != null,
                    .implicit = false,
                    .storage_class = switch (decl_spec.storage_class) {
                        .auto => .auto,
                        .register => .register,
                        .static => .static,
                        .@"extern" => if (init_d.initializer == null) .@"extern" else .auto,
                        else => .auto, // Error reported in `validate`
                    },
                    .initializer = if (init_d.initializer) |some| some.node else null,
                    .definition = null,
                },
            }, @backingInt(decl_node));
        }
        try p.decl_buf.append(gpa, decl_node);

        const interned_name = try p.comp.internString(p.tokSlice(init_d.d.name));
        const completes_tentative_array = p.completesTentativeArray(interned_name, init_d.d.qt);
        if (decl_spec.storage_class == .typedef) {
            const typedef_qt = if (init_d.d.qt.isInvalid())
                init_d.d.qt
            else
                (try p.comp.type_store.put(gpa, .{ .typedef = .{
                    .base = init_d.d.qt,
                    .name = interned_name,
                    .decl_node = decl_node,
                } })).withQualifiers(init_d.d.qt);
            const previous_decl = try p.syms.defineTypedef(p, interned_name, typedef_qt, init_d.d.name, decl_node);
            p.typedefDefined(interned_name, typedef_qt);
            try p.wip_attrs.applyDeclAttrsExtra(p, decl_node, typedef_qt, previous_decl);
        } else if (init_d.initializer) |init| {
            // TODO validate global variable/constexpr initializer comptime known
            const previous_decl = try p.syms.defineSymbol(
                p,
                interned_name,
                init_d.d.qt,
                init_d.d.name,
                decl_node,
                if (init_d.d.qt.@"const" or decl_spec.constexpr != null) init.val else .{},
                decl_spec.constexpr != null,
            );
            try p.wip_attrs.applyDeclAttrs(p, decl_node, previous_decl);
        } else if (init_d.d.qt.is(p.comp, .func)) {
            const previous_decl = try p.syms.declareSymbol(p, interned_name, init_d.d.qt, init_d.d.name, decl_node);
            try p.wip_attrs.applyDeclAttrs(p, decl_node, previous_decl);
        } else if (p.func.qt != null and decl_spec.storage_class != .@"extern") {
            const previous_decl = try p.syms.defineSymbol(p, interned_name, init_d.d.qt, init_d.d.name, decl_node, .{}, false);
            try p.wip_attrs.applyDeclAttrs(p, decl_node, previous_decl);
        } else {
            const previous_decl = try p.syms.declareSymbol(p, interned_name, init_d.d.qt, init_d.d.name, decl_node);
            try p.wip_attrs.applyDeclAttrs(p, decl_node, previous_decl);
        }
        if (completes_tentative_array) _ = p.tentative_defs.orderedRemove(.tentativeArray(interned_name));
        try p.addMaybeUnusued(decl_node);

        if (p.eatToken(.comma) == null) break;

        p.wip_attrs.restore(declarator_attr_state);
        try p.attributeSpecifierGnu();

        if (!warned_auto) {
            // TODO these are warnings in clang
            if (decl_spec.auto_type) |tok_i| {
                try p.err(tok_i, .auto_type_requires_single_declarator, .{});
                warned_auto = true;
            }
            if (decl_spec.c23_auto) |tok_i| {
                try p.err(tok_i, .c23_auto_single_declarator, .{});
                warned_auto = true;
            }
        }

        decl_node = try p.tree.addNode(.{ .empty_decl = .{
            .semicolon = p.tok_i - 1,
        } });
        init_d = (try p.initDeclarator(&decl_spec, decl_node)) orelse {
            try p.err(p.tok_i, .expected_ident_or_l_paren, .{});
            continue;
        };
    }

    if (kind == .full) _ = try p.expectToken(.semicolon);
    return true;
}

const StaticAsssertMessage = struct {
    full: []const u8,
    req_start: u32,
    req_end: u32,
};

fn staticAssertMessage(p: *Parser, cond: Node.Index, maybe_message: ?Result, allocating: *Io.Writer.Allocating) !StaticAsssertMessage {
    const w = &allocating.writer;

    try w.writeAll(" due to requirement '");
    const start = allocating.written().len;
    try p.tree.write(cond, w);
    const end = allocating.written().len;
    try w.writeByte('\'');

    if (maybe_message) |message| {
        const bytes = p.comp.interner.get(message.val.ref()).bytes;
        const size: Compilation.CharUnitSize = @fromBackingInt(@intCast(message.qt.childType(p.comp).sizeof(p.comp)));
        if (bytes.len > @backingInt(size)) {
            try w.writeAll(": ");
            try Value.printString(bytes, message.qt, p.comp, w, .bare);
        }
    }
    const written = allocating.written();
    return .{
        .full = written,
        .req_start = @intCast(start),
        .req_end = @intCast(end),
    };
}

fn staticAssertEvaluationNote(p: *Parser, node: Node.Index, requirement: []const u8) Error!void {
    const bin = loop: switch (node.get(&p.tree)) {
        .cast => |cast_expr| continue :loop cast_expr.operand.get(&p.tree),
        .paren_expr => |paren_expr| continue :loop paren_expr.operand.get(&p.tree),
        .equal_expr,
        .not_equal_expr,
        .less_than_expr,
        .less_than_equal_expr,
        .greater_than_expr,
        .greater_than_equal_expr,
        => |bin| bin,
        else => return,
    };
    var note_bfa_buf: [1024]u8 = undefined;
    var note_bfa: std.heap.BufferFirstAllocator = .init(&note_bfa_buf, p.comp.gpa);
    var note_allocating: Io.Writer.Allocating = .init(note_bfa.allocator());
    defer note_allocating.deinit();

    const lhs_val = p.tree.value_map.get(bin.lhs) orelse return;
    const rhs_val = p.tree.value_map.get(bin.rhs) orelse return;

    const w = &note_allocating.writer;
    if (lhs_val.print(bin.lhs.qt(&p.tree), p.comp, w) catch return) |_| return;
    w.print(" {s} ", .{p.tokSlice(bin.op_tok)}) catch return;
    if (rhs_val.print(bin.rhs.qt(&p.tree), p.comp, w) catch return) |_| return;

    const eval_text = note_allocating.written();

    if (std.mem.eql(u8, eval_text, requirement)) return;

    try p.err(bin.op_tok, .static_assert_expression_evaluates_to, .{eval_text});
}

/// staticAssert
///    : keyword_static_assert '(' integerConstExpr (',' STRING_LITERAL)? ')' ';'
///    | keyword_c23_static_assert '(' integerConstExpr (',' STRING_LITERAL)? ')' ';'
fn staticAssert(p: *Parser) Error!bool {
    const gpa = p.comp.gpa;
    switch (p.tok_ids[p.tok_i]) {
        .keyword_static_assert => try p.diagnoseC11Keyword(),
        .keyword_c23_static_assert => try p.diagnoseC23Keyword(),
        else => return false,
    }
    const static_assert = p.tok_i;
    p.tok_i += 1;
    const l_paren = try p.expectToken(.l_paren);
    const res_token = p.tok_i;
    const old_record_static_assert_eval_note = p.record_static_assert_eval_note;
    p.record_static_assert_eval_note = true;
    defer p.record_static_assert_eval_note = old_record_static_assert_eval_note;

    var res = try p.constExpr(.gnu_folding_extension);
    const str = if (p.eatToken(.comma) != null)
        switch (p.tok_ids[p.tok_i]) {
            .string_literal,
            .string_literal_utf_16,
            .string_literal_utf_8,
            .string_literal_utf_32,
            .string_literal_wide,
            .unterminated_string_literal,
            => try p.stringLiteral(),
            else => {
                try p.err(p.tok_i, .expected_str_literal, .{});
                return error.ParsingFailed;
            },
        }
    else
        null;
    try p.expectClosing(l_paren, .r_paren);
    _ = try p.expectToken(.semicolon);
    if (str == null) {
        const c23 = p.comp.langopts.standard.atLeast(.c23);
        try p.err(static_assert, if (c23) .static_assert_missing_message_compat else .static_assert_missing_message, .{});
    }

    const is_int_expr = res.qt.isInvalid() or res.qt.isInt(p.comp);
    try res.castToBool(p, .bool, res_token);
    if (!is_int_expr) {
        res.val = .{};
    }
    if (res.val.opt_ref == .none) {
        if (!res.qt.isInvalid()) {
            try p.err(res_token, .static_assert_not_constant, .{});
        }
    } else {
        if (!res.val.toBool(p.comp)) {
            var bfa_buf: [1024]u8 = undefined;
            var bfa: std.heap.BufferFirstAllocator = .init(&bfa_buf, gpa);
            var allocating: Io.Writer.Allocating = .init(bfa.allocator());
            defer allocating.deinit();

            const message = p.staticAssertMessage(res.node, str, &allocating) catch return error.OutOfMemory;
            try p.err(res_token, .static_assert_failure_message, .{message.full});
            try p.staticAssertEvaluationNote(res.node, message.full[message.req_start..message.req_end]);
        }
    }

    const node = try p.addNode(.{
        .static_assert = .{
            .assert_tok = static_assert,
            .cond = res.node,
            .message = if (str) |some| some.node else null,
        },
    });
    try p.decl_buf.append(gpa, node);
    return true;
}

pub const DeclSpec = struct {
    storage_class: union(enum) {
        auto: TokenIndex,
        @"extern": TokenIndex,
        register: TokenIndex,
        static: TokenIndex,
        typedef: TokenIndex,
        none,
    } = .none,
    thread_local: ?TokenIndex = null,
    constexpr: ?TokenIndex = null,
    @"inline": ?TokenIndex = null,
    noreturn: ?TokenIndex = null,
    auto_type: ?TokenIndex = null,
    c23_auto: ?TokenIndex = null,
    qt: QualType,

    fn validateParam(d: DeclSpec, p: *Parser) Error!void {
        switch (d.storage_class) {
            .none, .register => {},
            .auto, .@"extern", .static, .typedef => |tok_i| try p.err(tok_i, .invalid_storage_on_param, .{}),
        }
        if (d.thread_local) |tok_i| try p.err(tok_i, .threadlocal_non_var, .{});
        if (d.@"inline") |tok_i| try p.err(tok_i, .func_spec_non_func, .{"inline"});
        if (d.noreturn) |tok_i| try p.err(tok_i, .func_spec_non_func, .{"_Noreturn"});
        if (d.constexpr) |tok_i| try p.err(tok_i, .invalid_storage_on_param, .{});
    }

    fn validateFnDef(d: DeclSpec, p: *Parser) Error!void {
        switch (d.storage_class) {
            .none, .@"extern", .static => {},
            .auto, .register, .typedef => |tok_i| try p.err(tok_i, .illegal_storage_on_func, .{}),
        }
        if (d.thread_local) |tok_i| try p.err(tok_i, .threadlocal_non_var, .{});
        if (d.constexpr) |tok_i| try p.err(tok_i, .illegal_storage_on_func, .{});
    }

    fn validateFnDecl(d: DeclSpec, p: *Parser) Error!void {
        switch (d.storage_class) {
            .none, .@"extern" => {},
            .static => |tok_i| if (p.func.qt != null) try p.err(tok_i, .static_func_not_global, .{}),
            .typedef => unreachable,
            .auto, .register => |tok_i| try p.err(tok_i, .illegal_storage_on_func, .{}),
        }
        if (d.thread_local) |tok_i| try p.err(tok_i, .threadlocal_non_var, .{});
        if (d.constexpr) |tok_i| try p.err(tok_i, .illegal_storage_on_func, .{});
    }

    fn validateDecl(d: DeclSpec, p: *Parser, asm_label: ?Node.Index) Error!void {
        if (d.@"inline") |tok_i| try p.err(tok_i, .func_spec_non_func, .{"inline"});
        if (d.noreturn) |tok_i| try p.err(tok_i, .func_spec_non_func, .{"_Noreturn"});
        switch (d.storage_class) {
            .auto => {
                std.debug.assert(!p.comp.langopts.standard.atLeast(.c23));
                try p.err(p.tok_i, .auto_on_global, .{});
            },
            .register => if (p.func.qt == null and asm_label == null) try p.err(p.tok_i, .register_on_global, .{}),
            else => {},
        }
    }

    fn initContext(d: DeclSpec, p: *Parser) InitContext {
        if (d.constexpr != null) return .constexpr;
        if (p.func.qt == null or d.storage_class == .static) return .static;
        return .runtime;
    }
};

/// typeof
///   : keyword_typeof '(' typeName ')'
///   | keyword_typeof '(' expr ')'
fn typeof(p: *Parser) Error!?QualType {
    const gpa = p.comp.gpa;
    const unqual = switch (p.tok_ids[p.tok_i]) {
        .keyword_typeof1, .keyword_typeof2 => false,
        .keyword_typeof => unqual: {
            try p.diagnoseC23Keyword();
            break :unqual false;
        },
        .keyword_typeof_unqual => unqual: {
            try p.diagnoseC23Keyword();
            break :unqual true;
        },
        else => return null,
    };
    p.tok_i += 1;
    const l_paren = try p.expectToken(.l_paren);
    if (try p.typeName()) |qt| {
        try p.expectClosing(l_paren, .r_paren);
        if (qt.isInvalid()) return null;

        return (try p.comp.type_store.put(gpa, .{ .typeof = .{
            .base = qt,
            .expr = null,
        } })).withQualifiers(qt);
    }
    const typeof_expr = try p.expectResult(try p.binaryExpr(.any, false));
    try p.expectClosing(l_paren, .r_paren);
    if (typeof_expr.qt.isInvalid()) return null;

    const typeof_qt = try p.comp.type_store.put(gpa, .{ .typeof = .{
        .base = typeof_expr.qt,
        .expr = typeof_expr.node,
    } });
    if (unqual) return typeof_qt;
    return typeof_qt.withQualifiers(typeof_expr.qt);
}

/// declSpec: (storageClassSpec | typeSpec | funcSpec | autoTypeSpec)+
/// funcSpec : keyword_inline | keyword_noreturn
/// autoTypeSpec : keyword_auto_type
fn declSpec(p: *Parser) Error!?DeclSpec {
    var d: DeclSpec = .{ .qt = .invalid };
    var builder: TypeStore.Builder = .{ .parser = p };

    const start = p.tok_i;
    while (true) {
        const id = p.tok_ids[p.tok_i];
        switch (id) {
            .keyword_inline, .keyword_inline1, .keyword_inline2 => {
                if (id == .keyword_inline) try p.diagnoseC99Keyword();
                if (d.@"inline" != null) {
                    try p.err(p.tok_i, .duplicate_decl_spec, .{"inline"});
                }
                d.@"inline" = p.tok_i;
                p.tok_i += 1;
                continue;
            },
            .keyword_noreturn => {
                try p.diagnoseC11Keyword();
                if (d.noreturn != null) {
                    try p.err(p.tok_i, .duplicate_decl_spec, .{"_Noreturn"});
                }
                d.noreturn = p.tok_i;
                p.tok_i += 1;
                continue;
            },
            .keyword_auto_type => {
                try p.err(p.tok_i, .auto_type_extension, .{});
                try builder.combine(.auto_type, p.tok_i);
                if (builder.type == .auto_type) d.auto_type = p.tok_i;
                p.tok_i += 1;
                continue;
            },
            .keyword_auto => if (p.comp.langopts.standard.atLeast(.c23)) {
                try builder.combine(.c23_auto, p.tok_i);
                if (builder.type == .c23_auto) d.c23_auto = p.tok_i;
                p.tok_i += 1;
                continue;
            },
            .keyword_forceinline, .keyword_forceinline2 => {
                try p.wip_attrs.addKeyword(p, p.tok_i, &.{});
                p.tok_i += 1;
                continue;
            },
            else => {},
        }

        if (try p.storageClassSpec(&d)) continue;
        if (try p.typeSpec(&builder)) continue;
        if (p.tok_i == start) return null;

        d.qt = try builder.finish();
        return d;
    }
}

/// storageClassSpec:
///  : keyword_typedef
///  | keyword_extern
///  | keyword_static
///  | keyword_threadlocal
///  | keyword_auto
///  | keyword_register
fn storageClassSpec(p: *Parser, d: *DeclSpec) Error!bool {
    const start = p.tok_i;
    while (true) {
        const id = p.tok_ids[p.tok_i];
        switch (id) {
            .keyword_typedef,
            .keyword_extern,
            .keyword_static,
            .keyword_auto,
            .keyword_register,
            => {
                if (d.storage_class != .none) {
                    try p.err(p.tok_i, .multiple_storage_class, .{@tagName(d.storage_class)});
                    return error.ParsingFailed;
                }
                if (d.thread_local) |thread_tok| {
                    switch (id) {
                        .keyword_extern, .keyword_static => {
                            if (p.tok_ids[thread_tok] == .keyword_thread) {
                                try p.err(thread_tok, .thread_before_storage, .{id.lexeme().?});
                            }
                        },
                        else => try p.err(p.tok_i, .cannot_combine_spec, .{id.lexeme().?}),
                    }
                    if (d.constexpr) |tok| try p.err(p.tok_i, .cannot_combine_spec, .{p.tok_ids[tok].lexeme().?});
                }
                if (d.constexpr != null) {
                    switch (id) {
                        .keyword_auto, .keyword_register, .keyword_static => {},
                        else => try p.err(p.tok_i, .cannot_combine_spec, .{id.lexeme().?}),
                    }
                    if (d.thread_local) |tok| try p.err(p.tok_i, .cannot_combine_spec, .{p.tok_ids[tok].lexeme().?});
                }
                switch (id) {
                    .keyword_typedef => d.storage_class = .{ .typedef = p.tok_i },
                    .keyword_extern => d.storage_class = .{ .@"extern" = p.tok_i },
                    .keyword_static => d.storage_class = .{ .static = p.tok_i },
                    .keyword_auto => d.storage_class = .{ .auto = p.tok_i },
                    .keyword_register => d.storage_class = .{ .register = p.tok_i },
                    else => unreachable,
                }
            },
            .keyword_thread_local,
            .keyword_c23_thread_local,
            .keyword_thread,
            => {
                switch (id) {
                    .keyword_thread_local => try p.diagnoseC11Keyword(),
                    .keyword_c23_thread_local => try p.diagnoseC23Keyword(),
                    else => {},
                }
                if (d.thread_local != null) {
                    try p.err(p.tok_i, .duplicate_decl_spec, .{id.lexeme().?});
                }
                if (d.constexpr) |tok| try p.err(p.tok_i, .cannot_combine_spec, .{p.tok_ids[tok].lexeme().?});
                switch (d.storage_class) {
                    .@"extern", .none, .static => {},
                    else => try p.err(p.tok_i, .cannot_combine_spec, .{@tagName(d.storage_class)}),
                }
                d.thread_local = p.tok_i;
            },
            .keyword_constexpr => {
                try p.diagnoseC23Keyword();
                if (d.constexpr != null) {
                    try p.err(p.tok_i, .duplicate_decl_spec, .{id.lexeme().?});
                }
                if (d.thread_local) |tok| try p.err(p.tok_i, .cannot_combine_spec, .{p.tok_ids[tok].lexeme().?});
                switch (d.storage_class) {
                    .auto, .register, .none, .static => {},
                    else => try p.err(p.tok_i, .cannot_combine_spec, .{@tagName(d.storage_class)}),
                }
                d.constexpr = p.tok_i;
            },
            else => break,
        }
        p.tok_i += 1;
    }
    return p.tok_i != start;
}

const InitDeclarator = struct {
    d: Declarator,
    initializer: ?Result = null,
    asm_label: ?Node.Index = null,
};

/// attribute
///  : attrIdentifier
///  | attrIdentifier '(' (expr (',' expr)*)? ')'
/// c23Attribute : (attrIdentifier '::')? attribute
fn attribute(p: *Parser, syntax: Attribute.Syntax) Error!void {
    const first_tok = p.tok_i;
    const namespaced = blk: {
        var opt_namespace: ?[]const u8 = null;
        var name: []const u8 = undefined;

        const namespace_or_name = try p.attrIdentifier();
        if (syntax == .standard and p.eatToken(.colon_colon) != null) {
            opt_namespace = p.tokSlice(namespace_or_name);
            name = p.tokSlice(try p.attrIdentifier());
        } else {
            name = p.tokSlice(namespace_or_name);
        }

        if (Attribute.Namespaced.fromString(syntax, opt_namespace, name)) |some| break :blk some;
        if (syntax == .declspec) {
            try p.err(first_tok, .declspec_attr_not_supported, .{name});
        } else if (opt_namespace) |namespace| {
            try p.err(first_tok, .unknown_namespaced_attribute, .{ namespace, name });
        } else {
            try p.err(first_tok, .unknown_attribute, .{name});
        }
        if (p.eatToken(.l_paren)) |_| p.skipTo(.r_paren);
        return;
    };
    if (namespaced == .clang and namespaced.clang == .availability) {
        return p.parseAvailabilityArgs();
    }

    const list_buf_top = p.list_buf.items.len;
    defer p.list_buf.items.len = list_buf_top;
    const gpa = p.comp.gpa;
    const arg_top = p.wip_attrs.args.items.len;

    if (p.eatToken(.l_paren)) |l_paren| args: {
        if (p.eatToken(.r_paren)) |_| {
            if (syntax == .declspec) try p.err(l_paren, .declspec_empty_args, .{@tagName(namespaced.declspec)});
            break :args;
        }

        while (true) {
            switch (p.tok_ids[p.tok_i]) {
                .identifier, .extended_identifier => {
                    if (p.list_buf.items.len == list_buf_top and namespaced.hasIdentifierArg()) {
                        try p.wip_attrs.args.append(gpa, .{
                            .node = try p.addNode(.{
                                .identifier_arg = .{ .identifier_tok = p.tok_i },
                            }),
                        });
                        p.tok_i += 1;

                        if (p.eatToken(.r_paren)) |_| break;
                        _ = try p.expectToken(.comma);
                    }
                },
                else => {},
            }

            const arg = try p.expectWithClosing(assignExpr, .r_paren);
            try p.wip_attrs.args.append(gpa, arg);

            if (p.eatToken(.r_paren)) |_| break;
            _ = try p.expectToken(.comma);
        }
    }

    try p.wip_attrs.attrs.append(gpa, .{
        .name = namespaced,
        .syntax = syntax,
        .args_len = @intCast(p.wip_attrs.args.items.len - arg_top),
        .args_index = @intCast(arg_top),
        .tok = first_tok,
    });
}

/// attrIdentifier : identifier | keyword
fn attrIdentifier(p: *Parser) !TokenIndex {
    const res = p.tok_i;
    if (!p.tok_ids[p.tok_i].isMacroIdentifier()) {
        try p.errExpectedToken(.identifier);
        return error.ParsingFailed;
    }
    _ = (try p.eatIdentifier()) orelse {
        p.tok_i += 1;
    };
    return res;
}

fn parseAvailabilityArgs(p: *Parser) Error!void {
    // TODO
    if (p.eatToken(.l_paren)) |_| p.skipTo(.r_paren);
}

/// c23Attribute : '[' '[' c23AttributeList ']' ']'
/// c23AttributeList : ','* (c23Attribute ','+)*
fn c23Attribute(p: *Parser) !bool {
    const bracket1 = p.eatToken(.l_bracket) orelse return false;
    const bracket2 = p.eatToken(.l_bracket) orelse {
        p.tok_i -= 1;
        return false;
    };
    try p.err(bracket1, .c23_attribute, .{});

    while (p.tok_ids[p.tok_i] != .r_bracket) {
        if (p.eatToken(.comma)) |_| continue;
        try p.attribute(.standard);
    }

    _ = try p.expectClosing(bracket2, .r_bracket);
    _ = try p.expectClosing(bracket1, .r_bracket);

    return true;
}

fn declspecAttribute(p: *Parser) !bool {
    _ = p.eatToken(.keyword_declspec) orelse return false;
    const l_paren = try p.expectToken(.l_paren);

    while (p.tok_ids[p.tok_i] != .r_paren) {
        if (p.eatToken(.comma)) |_| continue;
        try p.attribute(.declspec);
    }

    _ = try p.expectClosing(l_paren, .r_paren);

    return true;
}

fn gnuAttribute(p: *Parser) !bool {
    switch (p.tok_ids[p.tok_i]) {
        .keyword_attribute1, .keyword_attribute2 => p.tok_i += 1,
        else => return false,
    }
    const paren1 = try p.expectToken(.l_paren);
    const paren2 = try p.expectToken(.l_paren);

    while (p.tok_ids[p.tok_i] != .r_paren) {
        if (p.eatToken(.comma)) |_| continue;
        try p.attribute(.gnu);
    }

    _ = try p.expectClosing(paren2, .r_paren);
    _ = try p.expectClosing(paren1, .r_paren);
    return true;
}

fn attributeSpecifierGnu(p: *Parser) Error!void {
    while (true) {
        if (try p.gnuAttribute()) continue;

        const tok = p.tok_i;
        const discarded_attr_state = p.wip_attrs.state(true);
        defer p.wip_attrs.restore(discarded_attr_state);

        if (try p.c23Attribute()) {
            try p.err(tok, .invalid_attribute_location, .{"an attribute list"});
            continue;
        }
        if (try p.declspecAttribute()) {
            try p.err(tok, .invalid_attribute_location, .{"a declspec attribute"});
            continue;
        }
        break;
    }
}

/// attributeSpecifier
///  : gnuAttribute
///  | c23Attribute
///  | declspecAttribute
/// gnuAttribute : keyword_attribute '( '(' attributeList ')' ')'
/// declspecAttribute : keyword_declspec '( attributeList ')'
/// attributeList : ','* (attribute ','+)*
fn attributeSpecifier(p: *Parser) Error!void {
    return attributeSpecifierExtra(p, null);
}

fn attributeSpecifierExtra(p: *Parser, declarator_name: ?TokenIndex) Error!void {
    while (true) {
        if (try p.gnuAttribute()) continue;
        if (try p.c23Attribute()) continue;

        const discarded_attr_state = p.wip_attrs.state(false);

        const maybe_declspec_tok = p.tok_i;
        if (try p.declspecAttribute()) {
            if (declarator_name) |name_tok| {
                defer p.wip_attrs.restore(discarded_attr_state);
                try p.err(maybe_declspec_tok, .declspec_not_allowed_after_declarator, .{});
                try p.err(name_tok, .declarator_name_tok, .{});
            }
            continue;
        }
        break;
    }
}

/// initDeclarator : declarator assembly? attributeSpecifier? ('=' initializer)?
fn initDeclarator(p: *Parser, decl_spec: *DeclSpec, decl_node: Node.Index) Error!?InitDeclarator {
    const gpa = p.comp.gpa;

    var init_d: InitDeclarator = .{
        .d = (try p.declarator(decl_spec.qt, .normal)) orelse return null,
    };

    try p.attributeSpecifierExtra(init_d.d.name);
    init_d.asm_label = try p.assembly(.decl_label);
    try p.attributeSpecifierExtra(init_d.d.name);

    init_d.d.qt = try p.wip_attrs.applyTypeAttrs(p, init_d.d.qt);

    switch (init_d.d.declarator_type) {
        inline .func, .block => |tag| {
            const kind = switch (tag) {
                .func => "function",
                .block => "block",
                else => comptime unreachable,
            };
            if (decl_spec.auto_type) |tok_i| {
                try p.err(tok_i, .auto_type_not_allowed, .{kind ++ " return type"});
                init_d.d.qt = .invalid;
            } else if (decl_spec.c23_auto) |tok_i| {
                try p.err(tok_i, .c23_auto_not_allowed, .{kind ++ " return type"});
                init_d.d.qt = .invalid;
            }
        },
        .array => {
            if (decl_spec.auto_type) |tok_i| {
                try p.err(tok_i, .auto_type_array, .{p.tokSlice(init_d.d.name)});
                init_d.d.qt = .invalid;
            } else if (decl_spec.c23_auto) |tok_i| {
                try p.err(tok_i, .c23_auto_array, .{p.tokSlice(init_d.d.name)});
                init_d.d.qt = .invalid;
            }
        },
        .pointer => {
            if (decl_spec.auto_type != null or decl_spec.c23_auto != null) {
                // TODO this is not a hard error in clang
                try p.err(p.tok_i, .auto_type_requires_plain_declarator, .{});
                init_d.d.qt = .invalid;
            }
        },
        .other => if (decl_spec.storage_class == .typedef) {
            if (decl_spec.auto_type) |tok_i| {
                try p.err(tok_i, .auto_type_not_allowed, .{"typedef"});
                init_d.d.qt = .invalid;
            } else if (decl_spec.c23_auto) |tok_i| {
                try p.err(tok_i, .c23_auto_not_allowed, .{"typedef"});
                init_d.d.qt = .invalid;
            }
        },
    }

    if (p.eatToken(.equal)) |eq| {
        if (decl_spec.storage_class == .typedef or
            (init_d.d.declarator_type == .func and init_d.d.qt.is(p.comp, .func)))
        {
            try p.err(eq, .illegal_initializer, .{});
        } else if (init_d.d.qt.get(p.comp, .array)) |array_ty| {
            if (array_ty.len == .variable) try p.err(eq, .vla_init, .{});
        } else if (decl_spec.storage_class == .@"extern") {
            try p.err(p.tok_i, .extern_initializer, .{});
            decl_spec.storage_class = .none;
        }

        incomplete: {
            if (init_d.d.qt.isInvalid()) break :incomplete;
            if (init_d.d.qt.isAuto()) break :incomplete;
            if (!init_d.d.qt.hasIncompleteSize(p.comp)) break :incomplete;
            if (init_d.d.qt.get(p.comp, .array)) |array_ty| {
                if (array_ty.len == .incomplete) break :incomplete;
            }
            try p.err(init_d.d.name, .variable_incomplete_ty, .{init_d.d.qt});
            init_d.d.qt = .invalid;
        }

        try p.syms.pushScope(p);
        defer p.syms.popScope();

        const interned_name = try p.comp.internString(p.tokSlice(init_d.d.name));
        _ = try p.syms.declareSymbol(p, interned_name, init_d.d.qt, init_d.d.name, decl_node);
        try p.addMaybeUnusued(decl_node);

        // TODO this should be a stack of auto type names because of statement expressions.
        if (init_d.d.qt.isAuto()) {
            p.auto_type_decl_name = interned_name;
        }
        defer p.auto_type_decl_name = .empty;

        const init_context = p.init_context;
        defer p.init_context = init_context;
        p.init_context = decl_spec.initContext(p);
        var init_list_expr = try p.initializer(init_d.d.qt);
        init_d.initializer = init_list_expr;

        // Set incomplete array length if possible.
        if (init_d.d.qt.get(p.comp, .array)) |base_array_ty| {
            if (base_array_ty.len == .incomplete) if (init_list_expr.qt.get(p.comp, .array)) |init_array_ty| {
                switch (init_array_ty.len) {
                    .fixed, .static => |len| {
                        init_d.d.qt = (try p.comp.type_store.put(gpa, .{ .array = .{
                            .elem = base_array_ty.elem,
                            .len = .{ .fixed = len },
                        } })).withQualifiers(init_d.d.qt);
                    },
                    else => {},
                }
            };
        }
    }

    const name = init_d.d.name;
    if (init_d.d.qt.isAuto()) {
        if (init_d.initializer) |some| {
            init_d.d.qt = some.qt.withQualifiers(init_d.d.qt);
        } else {
            if (init_d.d.qt.isC23Auto()) {
                try p.err(name, .c23_auto_requires_initializer, .{});
            } else {
                try p.err(name, .auto_type_requires_initializer, .{p.tokSlice(name)});
            }
            init_d.d.qt = .invalid;
            return init_d;
        }
    }

    incomplete: {
        if (decl_spec.storage_class == .typedef) break :incomplete;
        if (init_d.d.qt.isInvalid()) break :incomplete;
        if (!init_d.d.qt.hasIncompleteSize(p.comp)) break :incomplete;

        const init_type = init_d.d.qt.base(p.comp).type;
        if (decl_spec.storage_class == .@"extern") switch (init_type) {
            .@"struct", .@"union", .@"enum" => break :incomplete,
            .array => |array_ty| if (array_ty.len == .incomplete) break :incomplete,
            else => {},
        };
        // if there was an initializer expression it must have contained an error
        if (init_d.initializer != null) break :incomplete;

        if (p.func.qt == null) {
            switch (init_type) {
                .array => |array_ty| if (array_ty.len == .incomplete) {
                    const interned_name = try p.comp.internString(p.tokSlice(name));
                    _ = try p.tentative_defs.getOrPutValue(gpa, .tentativeArray(interned_name), name);
                    break :incomplete;
                },
                .@"struct", .@"union" => |record_ty| {
                    _ = try p.tentative_defs.getOrPutValue(gpa, .incompleteType(record_ty.name), init_d.d.name);
                    break :incomplete;
                },
                .@"enum" => |enum_ty| {
                    _ = try p.tentative_defs.getOrPutValue(gpa, .incompleteType(enum_ty.name), init_d.d.name);
                    break :incomplete;
                },
                else => {},
            }
        }
        try p.err(name, .variable_incomplete_ty, .{init_d.d.qt});
        init_d.d.qt = .invalid;
    }
    return init_d;
}

fn exactTypeKeywordToSpecMSVC(id: Tokenizer.Token.Id) TypeStore.Builder.Specifier {
    return switch (id) {
        .keyword_int8, .keyword_int8_2 => .char,
        .keyword_int16, .keyword_int16_2 => .short,
        .keyword_int32, .keyword_int32_2 => .int,
        .keyword_int64, .keyword_int64_2 => .long_long,
        else => unreachable,
    };
}

fn getMSVCIntSuffixType(p: *Parser, bits: enum { @"8", @"16", @"32", @"64" }, signedness: std.builtin.Signedness) QualType {
    return switch (bits) {
        .@"8" => if (signedness == .signed) .char else .uchar,
        .@"16" => p.comp.intLeastN(16, signedness),
        .@"32" => p.comp.intLeastN(32, signedness),
        .@"64" => if (p.comp.langopts.emulate != .msvc) p.comp.smallestNBitIntTargetIndependent(64, signedness) else if (signedness == .signed) .long_long else .ulong_long,
    };
}

/// typeSpec
///  : keyword_void
///  | keyword_char
///  | keyword_short
///  | keyword_int
///  | keyword_long
///  | keyword_float
///  | keyword_double
///  | keyword_signed
///  | keyword_signed1
///  | keyword_signed2
///  | keyword_unsigned
///  | keyword_bool
///  | keyword_c23_bool
///  | keyword_complex
///  | keyword_atomic '(' typeName ')'
///  | recordSpec
///  | enumSpec
///  | typedef  // IDENTIFIER
///  | typeof
///  | keyword_bit_int '(' integerConstExpr ')'
///  | typeQual
///  | keyword_alignas '(' typeName ')'
///  | keyword_alignas '(' integerConstExpr ')'
///  | keyword_c23_alignas '(' typeName ')'
///  | keyword_c23_alignas '(' integerConstExpr ')'
fn typeSpec(p: *Parser, builder: *TypeStore.Builder) Error!bool {
    const start = p.tok_i;
    while (true) {
        try p.attributeSpecifier();

        if (try p.typeof()) |typeof_qt| {
            try builder.combineFromTypeof(typeof_qt, start);
            continue;
        }
        if (try p.typeQual(builder, true)) continue;
        switch (p.tok_ids[p.tok_i]) {
            .keyword_void => try builder.combine(.void, p.tok_i),
            .keyword_bool => {
                try p.diagnoseC99Keyword();
                try builder.combine(.bool, p.tok_i);
            },
            .keyword_c23_bool => {
                try p.diagnoseC23Keyword();
                try builder.combine(.bool, p.tok_i);
            },
            .keyword_char => try builder.combine(.char, p.tok_i),
            .keyword_short => try builder.combine(.short, p.tok_i),
            .keyword_int => try builder.combine(.int, p.tok_i),
            .keyword_long => try builder.combine(.long, p.tok_i),

            .keyword_int8,
            .keyword_int8_2,
            .keyword_int16,
            .keyword_int16_2,
            .keyword_int32,
            .keyword_int32_2,
            .keyword_int64,
            .keyword_int64_2,
            => |tok_id| try builder.combine(exactTypeKeywordToSpecMSVC(tok_id), p.tok_i),

            .keyword_int128 => try builder.combine(.int128, p.tok_i),
            .keyword_int24 => try builder.combine(.int24, p.tok_i),
            .keyword_signed, .keyword_signed1, .keyword_signed2 => try builder.combine(.signed, p.tok_i),
            .keyword_unsigned => try builder.combine(.unsigned, p.tok_i),
            .keyword_fp16 => try builder.combine(.fp16, p.tok_i),
            .keyword_bf16 => try builder.combine(.bf16, p.tok_i),
            .keyword_float16 => try builder.combine(.float16, p.tok_i),
            .keyword_float32 => try builder.combine(.float32, p.tok_i),
            .keyword_float64 => try builder.combine(.float64, p.tok_i),
            .keyword_float32x => try builder.combine(.float32x, p.tok_i),
            .keyword_float64x => try builder.combine(.float64x, p.tok_i),
            .keyword_float128x => {
                try p.err(p.tok_i, .type_not_supported_on_target, .{p.tok_ids[p.tok_i].lexeme().?});
                return error.ParsingFailed;
            },
            .keyword_dfloat32 => try builder.combine(.dfloat32, p.tok_i),
            .keyword_dfloat64 => try builder.combine(.dfloat64, p.tok_i),
            .keyword_dfloat128 => try builder.combine(.dfloat128, p.tok_i),
            .keyword_dfloat64x => try builder.combine(.dfloat64x, p.tok_i),
            .keyword_float => try builder.combine(.float, p.tok_i),
            .keyword_double => try builder.combine(.double, p.tok_i),
            .keyword_complex => {
                try p.diagnoseC99Keyword();
                try builder.combine(.complex, p.tok_i);
            },
            .keyword_imaginary => {
                try p.diagnoseC99Keyword();
                try p.err(p.tok_i, .imaginary_unsupported, .{});
            },
            .keyword_float128, .keyword_float128_1 => {
                if (!p.comp.hasFloat128()) {
                    try p.err(p.tok_i, .type_not_supported_on_target, .{p.tok_ids[p.tok_i].lexeme().?});
                }
                try builder.combine(.float128, p.tok_i);
            },
            .keyword_atomic => {
                const atomic_tok = p.tok_i;
                p.tok_i += 1;
                const l_paren = p.eatToken(.l_paren) orelse {
                    // _Atomic qualifier not _Atomic(typeName)
                    p.tok_i = atomic_tok;
                    break;
                };
                try p.diagnoseC11Keyword();
                const base_qt = try p.expectTypeName(.r_paren);
                try p.expectClosing(l_paren, .r_paren);

                if (base_qt.isQualified() and !base_qt.isInvalid()) {
                    try p.err(atomic_tok, .atomic_qualified, .{base_qt});
                    builder.type = .{ .other = .invalid };
                    continue;
                }

                try builder.combineAtomic(base_qt, atomic_tok);
                continue;
            },
            .keyword_alignas,
            .keyword_c23_alignas,
            => |id| {
                switch (id) {
                    .keyword_alignas => try p.diagnoseC11Keyword(),
                    .keyword_c23_alignas => try p.diagnoseC23Keyword(),
                    else => unreachable,
                }
                const align_tok = p.tok_i;
                p.tok_i += 1;
                const l_paren = try p.expectToken(.l_paren);
                const typename_start = p.tok_i;
                if (try p.typeName()) |inner_qt| {
                    if (!inner_qt.alignable(p.comp)) {
                        try p.err(typename_start, .invalid_alignof, .{inner_qt});
                    }
                    try p.wip_attrs.addKeyword(p, align_tok, &.{.{
                        .node = try p.addNode(.{ .alignas_type = .{
                            .alignas_tok = align_tok,
                            .qt = inner_qt,
                        } }),
                        .qt = inner_qt,
                    }});
                } else {
                    const res = try p.integerConstExpr(.no_const_decl_folding);
                    try p.wip_attrs.addKeyword(p, align_tok, &.{res});
                }
                try p.expectClosing(l_paren, .r_paren);
                continue;
            },
            .keyword_struct, .keyword_union => {
                const tag_tok = p.tok_i;
                const record_ty = try p.recordSpec();
                try builder.combine(.{ .other = record_ty }, tag_tok);
                continue;
            },
            .keyword_enum => {
                const tag_tok = p.tok_i;
                const enum_ty = try p.enumSpec();
                try builder.combine(.{ .other = enum_ty }, tag_tok);
                continue;
            },
            .identifier, .extended_identifier => {
                var interned_name = try p.comp.internString(p.tokSlice(p.tok_i));
                var declspec_found = false;

                if (interned_name == p.string_ids.declspec_id) {
                    try p.err(p.tok_i, .declspec_not_enabled, .{});
                    p.tok_i += 1;
                    if (p.eatToken(.l_paren)) |_| {
                        p.skipTo(.r_paren);
                        continue;
                    }
                    declspec_found = true;
                }
                if (declspec_found) {
                    interned_name = try p.comp.internString(p.tokSlice(p.tok_i));
                }
                const typedef = (try p.syms.findTypedef(interned_name, builder.type != .none)) orelse break;
                p.markUsed(typedef.node);
                switch (typedef.kind) {
                    .@"struct" => try p.err(p.tok_i, .must_use_struct, .{p.tokSlice(p.tok_i)}),
                    .@"union" => try p.err(p.tok_i, .must_use_union, .{p.tokSlice(p.tok_i)}),
                    .@"enum" => try p.err(p.tok_i, .must_use_enum, .{p.tokSlice(p.tok_i)}),
                    else => {},
                }
                if (!builder.combineTypedef(typedef.qt)) break;
            },
            .keyword_bit_int => {
                try p.err(p.tok_i, .bit_int, .{});
                const bit_int_tok = p.tok_i;
                p.tok_i += 1;
                const l_paren = try p.expectToken(.l_paren);
                const res = try p.integerConstExpr(.gnu_folding_extension);
                try p.expectClosing(l_paren, .r_paren);

                var bits: u64 = undefined;
                if (res.val.opt_ref == .none) {
                    if (builder.type == .none) try p.err(res.node.tok(&p.tree), .expected_integer_constant_expr, .{});
                    try builder.combine(.{ .other = .invalid }, bit_int_tok);
                    continue;
                } else if (res.val.compare(.lte, .zero, p.comp)) {
                    bits = 0;
                } else {
                    bits = res.val.toInt(u64, p.comp) orelse std.math.maxInt(u64);
                }

                try builder.combine(.{ .bit_int = bits }, bit_int_tok);
                continue;
            },
            else => break,
        }
        // consume single token specifiers here
        p.tok_i += 1;
    }
    return p.tok_i != start;
}

fn getAnonymousName(p: *Parser, kind_tok: TokenIndex) !StringId {
    const loc = p.pp.tokens.items(.loc)[kind_tok];
    const source = p.comp.getSource(loc.id);
    const line_col = source.lineCol(loc);

    const kind_str = switch (p.tok_ids[kind_tok]) {
        .keyword_struct, .keyword_union, .keyword_enum => p.tokSlice(kind_tok),
        else => "record field",
    };

    var arena = p.comp.type_store.anon_name_arena.promote(p.comp.gpa);
    defer p.comp.type_store.anon_name_arena = arena.state;
    const str = try arena.allocator().print(
        "(anonymous {s} at {s}:{d}:{d})",
        .{ kind_str, source.path, line_col.line_no, line_col.col },
    );
    return p.comp.internString(str);
}

/// recordSpec
///  : (keyword_struct | keyword_union) IDENTIFIER? { recordDeclItem* }
///  | (keyword_struct | keyword_union) IDENTIFIER
fn recordSpec(p: *Parser) Error!QualType {
    const gpa = p.comp.gpa;
    const starting_pragma_pack = p.pragma_pack;
    const kind_tok = p.tok_i;
    const is_struct = p.tok_ids[kind_tok] == .keyword_struct;
    p.tok_i += 1;

    const attr_state = p.wip_attrs.state(true);
    defer p.wip_attrs.restore(attr_state);
    try p.attributeSpecifier();

    const reserved_index = try p.tree.nodes.addOne(gpa);
    const record_decl: Tree.Node.Index = @fromBackingInt(@intCast(reserved_index));

    const maybe_ident = try p.eatIdentifier();
    try p.attributeSpecifier();

    const l_brace = p.eatToken(.l_brace) orelse {
        const ident = maybe_ident orelse {
            try p.err(p.tok_i, .ident_or_l_brace, .{});
            return error.ParsingFailed;
        };
        // check if this is a reference to a previous type
        const interned_name = try p.comp.internString(p.tokSlice(ident));
        if (try p.syms.findTag(p, interned_name, p.tok_ids[kind_tok], ident, p.tok_ids[p.tok_i])) |prev| {
            return prev.qt;
        } else {
            // this is a forward declaration, create a new record type.
            const record_ty: Type.Record = .{
                .name = interned_name,
                .layout = null,
                .decl_node = .pack(record_decl),
                .fields = &.{},
            };
            const record_qt = try p.comp.type_store.put(gpa, if (is_struct)
                .{ .@"struct" = record_ty }
            else
                .{ .@"union" = record_ty });

            try p.syms.define(gpa, .{
                .kind = if (is_struct) .@"struct" else .@"union",
                .name = interned_name,
                .tok = ident,
                .qt = record_qt,
                .val = .{},
                .node = record_decl,
            });

            const fw: Node.ContainerForwardDecl = .{
                .name_or_kind_tok = ident,
                .container_qt = record_qt,
                .definition = null,
            };
            try p.tree.setNode(if (is_struct)
                .{ .struct_forward_decl = fw }
            else
                .{ .union_forward_decl = fw }, reserved_index);
            try p.decl_buf.append(gpa, record_decl);
            assert(try p.wip_attrs.applyTypeAttrs(p, record_qt) == record_qt);
            try p.wip_attrs.applyDeclAttrs(p, record_decl, null);
            return record_qt;
        }
    };

    var done = false;
    errdefer if (!done) p.skipTo(.r_brace);

    // Get forward declared type or create a new one
    var record_ty: Type.Record, const qt: QualType, const prev_decl: ?Node.Index = blk: {
        const interned_name = if (maybe_ident) |ident| interned: {
            const ident_str = p.tokSlice(ident);
            const interned_name = try p.comp.internString(ident_str);
            if (try p.syms.defineTag(p, interned_name, p.tok_ids[kind_tok], ident)) |prev| {
                const record_ty = prev.qt.getRecord(p.comp).?;
                if (record_ty.layout != null) {
                    // if the record isn't incomplete, this is a redefinition
                    try p.err(ident, .redefinition, .{ident_str});
                    try p.err(prev.tok, .previous_definition, .{});
                } else {
                    break :blk .{ record_ty, prev.qt, record_ty.decl_node.unpack() orelse null };
                }
            }
            break :interned interned_name;
        } else try p.getAnonymousName(kind_tok);

        // Initially create ty as a regular non-attributed type, since attributes for a record
        // can be specified after the closing rbrace, which we haven't encountered yet.
        const record_ty: Type.Record = .{
            .name = interned_name,
            .decl_node = .pack(record_decl),
            .layout = null,
            .fields = &.{},
        };
        const record_qt = try p.comp.type_store.put(gpa, if (is_struct)
            .{ .@"struct" = record_ty }
        else
            .{ .@"union" = record_ty });

        // declare a symbol for the type
        // We need to replace the symbol's type if it has attributes
        if (maybe_ident != null) {
            try p.syms.define(gpa, .{
                .kind = if (is_struct) .@"struct" else .@"union",
                .name = record_ty.name,
                .tok = maybe_ident.?,
                .qt = record_qt,
                .val = .{},
                .node = record_decl,
            });
        }

        break :blk .{ record_ty, record_qt, null };
    };

    try p.decl_buf.append(gpa, record_decl);
    const decl_buf_top = p.decl_buf.items.len;
    const record_buf_top = p.record_buf.items.len;
    errdefer p.decl_buf.items.len = decl_buf_top - 1;
    defer {
        p.decl_buf.items.len = decl_buf_top;
        p.record_buf.items.len = record_buf_top;
    }

    const old_record = p.record;
    const old_members = p.record_members.items.len;
    p.record = .{
        .kind = p.tok_ids[kind_tok],
        .start = p.record_members.items.len,
    };
    defer p.record = old_record;
    defer p.record_members.items.len = old_members;

    outer: while (p.eatToken(.r_brace) == null) {
        p.recordDeclItem() catch |er| switch (er) {
            error.ParsingFailed => {
                var parens: u32 = 0;
                while (true) : (p.tok_i += 1) switch (p.tok_ids[p.tok_i]) {
                    .l_paren, .l_brace => parens += 1,
                    .l_bracket => {
                        if (parens == 0 and p.tok_ids[p.tok_i + 1] == .l_bracket) continue :outer;
                        parens += 1;
                    },
                    .r_paren, .r_bracket => {
                        parens -|= 1;
                    },
                    .r_brace => if (parens == 0) {
                        p.tok_i += 1;
                        break :outer;
                    } else {
                        parens -= 1;
                    },
                    .semicolon => if (parens == 0) {
                        p.tok_i += 1;
                        continue :outer;
                    },
                    // TODO https://github.com/ziglang/zig/issues/21507
                    .keyword_attribute1,
                    .keyword_attribute2,
                    .keyword_declspec,
                    .keyword_typedef,
                    .keyword_extern,
                    .keyword_static,
                    .keyword_auto,
                    .keyword_register,
                    .keyword_thread_local,
                    .keyword_c23_thread_local,
                    .keyword_thread,
                    .keyword_inline,
                    .keyword_inline1,
                    .keyword_inline2,
                    .keyword_noreturn,
                    .keyword_void,
                    .keyword_bool,
                    .keyword_c23_bool,
                    .keyword_char,
                    .keyword_short,
                    .keyword_int,
                    .keyword_long,
                    .keyword_signed,
                    .keyword_signed1,
                    .keyword_signed2,
                    .keyword_unsigned,
                    .keyword_float,
                    .keyword_double,
                    .keyword_complex,
                    .keyword_atomic,
                    .keyword_enum,
                    .keyword_struct,
                    .keyword_union,
                    .keyword_alignas,
                    .keyword_c23_alignas,
                    .keyword_typeof,
                    .keyword_typeof1,
                    .keyword_typeof2,
                    .keyword_typeof_unqual,
                    .keyword_extension,
                    => if (parens == 0) continue :outer,
                    .keyword_pragma => p.skipToPragmaSentinel(),
                    .eof => {
                        try p.expectClosing(l_brace, .r_brace);
                        return error.ParsingFailed;
                    },
                    else => {},
                };
                comptime unreachable;
            },
            else => |e| return e,
        };
    }

    const fields = p.record_buf.items[record_buf_top..];

    if (p.record.flexible_field) |some| {
        if (fields.len == 1 and is_struct) {
            if (p.comp.langopts.emulate == .msvc) {
                try p.err(some, .flexible_in_empty_msvc, .{});
            } else {
                try p.err(some, .flexible_in_empty, .{});
            }
        }
    }

    if (p.record_buf.items.len == record_buf_top) {
        try p.err(kind_tok, .empty_record, .{p.tokSlice(kind_tok)});
        try p.err(kind_tok, .empty_record_size, .{p.tokSlice(kind_tok)});
    }
    done = true;
    try p.attributeSpecifier();

    // Set the node and apply attributes to it.
    const cd: Node.ContainerDecl = .{
        .name_or_kind_tok = maybe_ident orelse kind_tok,
        .container_qt = qt,
        .fields = p.decl_buf.items[decl_buf_top..],
    };
    try p.tree.setNode(if (is_struct) .{ .struct_decl = cd } else .{ .union_decl = cd }, reserved_index);
    if (p.func.qt == null) {
        _ = p.tentative_defs.orderedRemove(.incompleteType(record_ty.name));
    }
    assert(try p.wip_attrs.applyTypeAttrs(p, qt) == qt);
    try p.wip_attrs.applyDeclAttrs(p, record_decl, prev_decl);

    for (fields) |field| {
        if (field.qt.hasIncompleteSize(p.comp) and !field.qt.is(p.comp, .array)) return qt;
    }

    // Calculate record layout.
    const pragma_pack_value = switch (p.comp.langopts.emulate) {
        .clang, .no => starting_pragma_pack,
        .gcc => p.pragma_pack,
        // TODO: msvc considers `#pragma pack` on a per-field basis
        .msvc => p.pragma_pack,
    };
    if (record_layout.compute(fields, .pack(record_decl), !is_struct, p.comp, &p.tree.attr_map, pragma_pack_value)) |layout| {
        record_ty.fields = fields;
        record_ty.layout = layout;
    } else |er| switch (er) {
        error.Overflow => try p.err(maybe_ident orelse kind_tok, .record_too_large, .{qt}),
    }

    if (is_struct) {
        try p.comp.type_store.set(gpa, .{ .@"struct" = record_ty }, @backingInt(qt._index));
    } else {
        try p.comp.type_store.set(gpa, .{ .@"union" = record_ty }, @backingInt(qt._index));
    }
    return qt;
}

/// recordDeclItem : keyword_extension? recordDecl | staticAssert
fn recordDeclItem(p: *Parser) Error!void {
    if (try p.pragma()) return;

    const attr_state = p.wip_attrs.state(true);
    defer p.wip_attrs.restore(attr_state);
    try p.attributeSpecifier();

    if (try p.staticAssert()) return;
    if (p.eatToken(.keyword_extension)) |_| {
        const saved_extension = p.extension_suppressed;
        defer p.extension_suppressed = saved_extension;
        p.extension_suppressed = true;

        if (try p.recordDecl()) return;
        try p.err(p.tok_i, .expected_record_decl, .{});
        return error.ParsingFailed;
    }
    if (try p.recordDecl()) return;
    try p.err(p.tok_i, .expected_record_decl, .{});
    return error.ParsingFailed;
}

/// recordDecl : typeSpec+ (recordDeclarator (',' recordDeclarator)*)?
/// recordDeclarator : declarator (':' integerConstExpr)?
fn recordDecl(p: *Parser) Error!bool {
    const gpa = p.comp.gpa;

    const base_qt: QualType, const warn_missing_declaration = blk: {
        const err_start = p.diagnostics.errors;
        const qt = (try p.specQual(.record_field)) orelse return false;
        break :blk .{ if (qt.isAuto()) .invalid else qt, p.diagnostics.errors == err_start };
    };

    try p.attributeSpecifier();

    var error_on_unnamed = false;
    while (true) {
        const declarator_attr_state = p.wip_attrs.state(false);
        defer p.wip_attrs.restore(declarator_attr_state);

        try p.attributeSpecifier();

        // 0 means unnamed
        var name_tok: TokenIndex = 0;
        var qt = base_qt;
        var bits_node: ?Node.Index = null;
        var bits: ?u32 = null;
        const first_tok = p.tok_i;
        if (try p.declarator(qt, .record)) |d| {
            name_tok = d.name;
            qt = d.qt;
            error_on_unnamed = true;
        }

        if (p.eatToken(.colon)) |_| bits: {
            const bits_tok = p.tok_i;
            const res = try p.integerConstExpr(.gnu_folding_extension);
            if (!qt.isInvalid() and !qt.isRealInt(p.comp)) {
                try p.err(first_tok, .non_int_bitfield, .{qt});
                break :bits;
            }

            if (res.val.opt_ref == .none) {
                try p.err(bits_tok, .expected_integer_constant_expr, .{});
                break :bits;
            } else if (res.val.compare(.lt, .zero, p.comp)) {
                try p.err(first_tok, .negative_bitwidth, .{res});
                break :bits;
            }

            // Enums are allowed as bitfield types but may have incomplete size.
            const bit_size = qt.bitSizeofOrNull(p.comp) orelse break :bits;
            const bits_unchecked = res.val.toInt(u32, p.comp) orelse std.math.maxInt(u32);
            if (bits_unchecked > bit_size) {
                try p.err(name_tok, .bitfield_too_big, .{});
                break :bits;
            } else if (bits_unchecked == 0 and name_tok != 0) {
                try p.err(name_tok, .zero_width_named_field, .{});
                break :bits;
            }

            bits = bits_unchecked;
            bits_node = res.node;
        }

        try p.attributeSpecifier();

        if (name_tok == 0 and bits == null) unnamed: {
            var is_typedef = false;
            if (!qt.isInvalid()) loop: switch (qt.type(p.comp)) {
                .typedef => |typedef_ty| {
                    is_typedef = true;
                    continue :loop typedef_ty.base.type(p.comp);
                },
                // typeof intentionally ignored here
                .@"enum" => break :unnamed,
                .@"struct", .@"union" => |record_ty| if ((record_ty.isAnonymous(p.comp) and !is_typedef) or
                    (p.comp.langopts.ms_extensions and is_typedef))
                {
                    if (!(record_ty.isAnonymous(p.comp) and !is_typedef)) {
                        try p.err(first_tok, .anonymous_struct, .{});
                    }

                    const node = try p.addNode(.{
                        .record_field = .{
                            .name_or_first_tok = name_tok,
                            .qt = qt,
                            .bit_width = null,
                        },
                    });

                    // An anonymous record appears as indirect fields on the parent
                    try p.record_buf.append(gpa, .{
                        .name = try p.getAnonymousName(first_tok),
                        .qt = qt,
                        .field_decl = .pack(node),
                    });

                    try p.decl_buf.append(gpa, node);
                    try p.record.addFieldsFromAnonymous(p, record_ty);
                    try p.wip_attrs.applyDeclAttrs(p, node, null);
                    break; // must be followed by a semicolon
                },
                else => {},
            };
            if (error_on_unnamed) {
                try p.err(first_tok, .expected_member_name, .{});
            } else if (warn_missing_declaration) {
                try p.err(p.tok_i, .missing_declaration, .{});
            }
            if (p.eatToken(.comma) == null) break;
            continue;
        } else {
            const node = try p.addNode(.{
                .record_field = .{
                    .name_or_first_tok = name_tok,
                    .qt = qt,
                    .bit_width = bits_node,
                },
            });

            const interned_name = if (name_tok != 0) try p.comp.internString(p.tokSlice(name_tok)) else try p.getAnonymousName(first_tok);
            try p.record_buf.append(gpa, .{
                .name = interned_name,
                .qt = qt,
                .name_tok = name_tok,
                .bit_width = if (bits) |some| @fromBackingInt(some) else .null,
                .field_decl = .pack(node),
            });
            if (name_tok != 0) try p.record.addField(p, interned_name, name_tok);
            try p.decl_buf.append(gpa, node);
            try p.wip_attrs.applyDeclAttrs(p, node, null);
        }

        if (!qt.isInvalid()) {
            const field_type = qt.base(p.comp);
            switch (field_type.type) {
                .func => {
                    try p.err(first_tok, .func_field, .{});
                    qt = .invalid;
                },
                .array => |array_ty| switch (array_ty.len) {
                    .static, .unspecified_variable => unreachable,
                    .variable => {
                        try p.err(first_tok, .vla_field, .{});
                        qt = .invalid;
                    },
                    .fixed => {},
                    .incomplete => {
                        if (p.record.kind == .keyword_union) {
                            if (p.comp.langopts.emulate == .msvc) {
                                try p.err(first_tok, .flexible_in_union_msvc, .{});
                            } else {
                                try p.err(first_tok, .flexible_in_union, .{});
                                qt = .invalid;
                            }
                        }
                        if (p.record.flexible_field) |some| {
                            if (p.record.kind == .keyword_struct) {
                                try p.err(some, .flexible_non_final, .{});
                            }
                        }
                        p.record.flexible_field = first_tok;
                    },
                },
                else => if (field_type.qt.hasIncompleteSize(p.comp)) {
                    try p.err(first_tok, .field_incomplete_ty, .{qt});
                } else if (p.record.flexible_field) |some| {
                    std.debug.assert(some != first_tok);
                    if (p.record.kind == .keyword_struct) try p.err(some, .flexible_non_final, .{});
                },
            }
        }

        if (p.eatToken(.comma) == null) break;
        error_on_unnamed = true;
    }

    if (p.eatToken(.semicolon) == null) {
        if (p.tok_ids[p.tok_i] == .r_brace) {
            try p.err(p.tok_i, .missing_semicolon, .{});
        } else {
            try p.errExpectedToken(.semicolon);
        }
    }

    return true;
}

const SpecQualKind = enum {
    /// If a typename can appear in the same place as an expression
    /// invalid specifiers cannot be handled until a type specifier has been parsed.
    start_with_type_spec,
    /// If a type name is expected invalid qualifiers can be handled immediately.
    typename_expected,
    /// Same as `typename_expected` but adds an extra warning about auto types.
    record_field,
};

/// specQual : typeSpec+
fn specQual(p: *Parser, kind: SpecQualKind) Error!?QualType {
    var builder: TypeStore.Builder = .{ .parser = p };
    var any = false;

    // If a typename can appear in the same place as an expression
    // a non-type specifier should cause an expected expression error.
    if (kind == .start_with_type_spec) {
        if (!try p.typeSpec(&builder)) return null;
        any = true;
    }

    var warned_auto = false;
    while (true) {
        switch (p.tok_ids[p.tok_i]) {
            .keyword_auto_type => {
                if (kind == .record_field and !warned_auto) {
                    try p.err(p.tok_i, .auto_type_not_allowed, .{if (p.record.kind == .keyword_struct) "struct member" else "union member"});
                    warned_auto = true;
                }
                try p.err(p.tok_i, .auto_type_extension, .{});
                try builder.combine(.auto_type, p.tok_i); // always invalid
                p.tok_i += 1;
                any = true;
                continue;
            },
            .keyword_auto => if (p.comp.langopts.standard.atLeast(.c23)) {
                if (kind == .record_field and !warned_auto) {
                    try p.err(p.tok_i, .c23_auto_not_allowed, .{if (p.record.kind == .keyword_struct) "struct member" else "union member"});
                    warned_auto = true;
                }
                try builder.combine(.c23_auto, p.tok_i); // always invalid
                p.tok_i += 1;
                any = true;
                continue;
            },
            .identifier, .extended_identifier => if (!any) {
                const interned_name = try p.comp.internString(p.tokSlice(p.tok_i));

                if (interned_name != p.string_ids.declspec_id and
                    (try p.syms.findTypedef(interned_name, false)) == null)
                {
                    try p.err(p.tok_i, .unknown_type_name, .{p.tokSlice(p.tok_i)});
                    builder.type = .{ .other = .invalid };
                    p.tok_i += 1;
                    any = true;
                    continue;
                }
            },
            else => {},
        }
        switch (p.tok_ids[p.tok_i]) {
            .keyword_inline,
            .keyword_inline1,
            .keyword_inline2,
            .keyword_noreturn,
            .keyword_forceinline,
            .keyword_forceinline2,
            => {
                try p.err(p.tok_i, .typename_invalid_specifier, .{"function"});
                p.tok_i += 1;
                continue;
            },
            .keyword_typedef,
            .keyword_extern,
            .keyword_static,
            .keyword_auto,
            .keyword_register,
            .keyword_thread_local,
            .keyword_c23_thread_local,
            .keyword_thread,
            => {
                try p.err(p.tok_i, .typename_invalid_specifier, .{"storage class"});
                p.tok_i += 1;
                continue;
            },
            .keyword_constexpr => {
                try p.err(p.tok_i, .typename_invalid_specifier, .{"constexpr"});
                p.tok_i += 1;
                continue;
            },
            else => {},
        }
        if (try p.typeSpec(&builder)) {
            any = true;
            continue;
        }
        break;
    }

    if (!any) return null;
    return try builder.finish();
}

/// enumSpec
///  : keyword_enum IDENTIFIER? (: typeName)? { enumerator (',' enumerator)? ',') }
///  | keyword_enum IDENTIFIER (: typeName)?
fn enumSpec(p: *Parser) Error!QualType {
    const gpa = p.comp.gpa;
    const enum_tok = p.tok_i;
    p.tok_i += 1;
    const attr_state = p.wip_attrs.state(true);
    defer p.wip_attrs.restore(attr_state);
    try p.attributeSpecifier();

    const maybe_ident = try p.eatIdentifier();
    try p.attributeSpecifier();

    const fixed_qt: ?QualType = if (p.eatToken(.colon)) |colon| fixed: {
        const ty_start = p.tok_i;

        const fixed_attr_state = p.wip_attrs.state(true);
        defer p.wip_attrs.restore(fixed_attr_state);
        const fixed = (try p.specQual(.typename_expected)) orelse {
            if (p.record.kind != .invalid) {
                // This is a bit field.
                p.tok_i -= 1;
                break :fixed null;
            }
            try p.err(p.tok_i, .expected_type, .{});
            try p.err(colon, .enum_fixed, .{});
            break :fixed .int;
        };
        if (fixed.isInvalid()) break :fixed .int;
        if (fixed.isAutoType()) {
            try p.err(ty_start, .auto_type_not_allowed, .{"enum's underlying type"});
            break :fixed .int;
        }
        if (fixed.isC23Auto()) {
            try p.err(ty_start, .c23_auto_not_allowed, .{"enum's underlying type"});
            break :fixed .int;
        }

        var final = try p.wip_attrs.applyTypeAttrs(p, fixed);
        try p.diagnoseIgnoredAttrs();
        while (true) {
            switch (final.base(p.comp).type) {
                .int => {
                    try p.err(colon, .enum_fixed, .{});
                    if (final.isQualified()) try p.err(ty_start, .enum_qualifiers_ignored, .{});
                    break :fixed final.unqualified();
                },
                .atomic => |atomic| {
                    try p.err(ty_start, .enum_atomic_ignored, .{});
                    final = atomic.withQualifiers(final);
                },
                else => {
                    try p.err(ty_start, .enum_invalid_underlying_type, .{fixed});
                    break :fixed .int;
                },
            }
        }
    } else null;

    const reserved_index = try p.tree.nodes.addOne(gpa);
    const enum_decl: Tree.Node.Index = @fromBackingInt(@intCast(reserved_index));

    const l_brace = p.eatToken(.l_brace) orelse {
        const ident = maybe_ident orelse {
            try p.err(p.tok_i, .ident_or_l_brace, .{});
            return error.ParsingFailed;
        };
        // check if this is a reference to a previous type
        const interned_name = try p.comp.internString(p.tokSlice(ident));
        if (try p.syms.findTag(p, interned_name, p.tok_ids[enum_tok], ident, p.tok_ids[p.tok_i])) |prev| {
            // only check fixed underlying type in forward declarations and not in references.
            if (p.tok_ids[p.tok_i] == .semicolon)
                try p.checkEnumFixedTy(fixed_qt, ident, prev);
            return prev.qt;
        } else {
            if (fixed_qt == null) try p.err(ident, .enum_forward_declaration, .{});

            const enum_qt = try p.comp.type_store.put(gpa, .{ .@"enum" = .{
                .name = interned_name,
                .tag = fixed_qt,
                .fixed = fixed_qt != null,
                .incomplete = true,
                .decl_node = enum_decl,
                .fields = &.{},
            } });

            try p.syms.define(gpa, .{
                .kind = .@"enum",
                .name = interned_name,
                .tok = ident,
                .qt = enum_qt,
                .val = .{},
                .node = enum_decl,
            });

            const decl_node = try p.addNode(.{ .enum_forward_decl = .{
                .name_or_kind_tok = ident,
                .container_qt = enum_qt,
                .definition = null,
            } });
            try p.decl_buf.append(gpa, decl_node);
            assert(try p.wip_attrs.applyTypeAttrs(p, enum_qt) == enum_qt);
            try p.wip_attrs.applyDeclAttrs(p, decl_node, null);

            return enum_qt;
        }
    };

    var done = false;
    errdefer if (!done) p.skipTo(.r_brace);

    // Get forward declared type or create a new one
    var defined = false;
    var enum_ty: Type.Enum, const qt: QualType, const prev_decl: ?Node.Index = blk: {
        const interned_name = if (maybe_ident) |ident| interned: {
            const ident_str = p.tokSlice(ident);
            const interned_name = try p.comp.internString(ident_str);
            if (try p.syms.defineTag(p, interned_name, p.tok_ids[enum_tok], ident)) |prev| {
                const enum_ty = prev.qt.get(p.comp, .@"enum").?;
                if (!enum_ty.incomplete) {
                    // if the record isn't incomplete, this is a redefinition
                    try p.err(ident, .redefinition, .{ident_str});
                    try p.err(prev.tok, .previous_definition, .{});
                } else {
                    try p.checkEnumFixedTy(fixed_qt, ident, prev);
                    defined = true;
                    break :blk .{ enum_ty, prev.qt, enum_ty.decl_node };
                }
            }
            break :interned interned_name;
        } else try p.getAnonymousName(enum_tok);

        // Initially create ty as a regular non-attributed type, since attributes for a record
        // can be specified after the closing rbrace, which we haven't encountered yet.
        const enum_ty: Type.Enum = .{
            .name = interned_name,
            .decl_node = enum_decl,
            .tag = fixed_qt,
            .incomplete = true,
            .fixed = fixed_qt != null,
            .fields = &.{},
        };
        const enum_qt = try p.comp.type_store.put(gpa, .{ .@"enum" = enum_ty });
        break :blk .{ enum_ty, enum_qt, null };
    };

    // reserve space for this enum
    try p.decl_buf.append(gpa, enum_decl);
    const decl_buf_top = p.decl_buf.items.len;
    const list_buf_top = p.list_buf.items.len;
    const enum_buf_top = p.enum_buf.items.len;
    errdefer p.decl_buf.items.len = decl_buf_top - 1;
    defer {
        p.decl_buf.items.len = decl_buf_top;
        p.list_buf.items.len = list_buf_top;
        p.enum_buf.items.len = enum_buf_top;
    }

    var e = Enumerator.init(fixed_qt);
    while (try p.enumerator(&e)) |field_and_node| {
        try p.enum_buf.append(gpa, field_and_node.field);
        try p.list_buf.append(gpa, field_and_node.node);
        if (p.eatToken(.comma) == null) break;
    }

    if (p.enum_buf.items.len == enum_buf_top) try p.err(p.tok_i, .empty_enum, .{});
    try p.expectClosing(l_brace, .r_brace);
    done = true;

    try p.attributeSpecifier();

    // Set temporary node to apply attributes to.
    try p.tree.setNode(.{ .enum_decl = .{
        .name_or_kind_tok = maybe_ident orelse enum_tok,
        .container_qt = qt,
        .fields = &.{},
    } }, reserved_index);
    assert(try p.wip_attrs.applyTypeAttrs(p, qt) == qt);
    try p.wip_attrs.applyDeclAttrs(p, enum_decl, prev_decl);

    const enum_fields = p.enum_buf.items[enum_buf_top..];
    const field_nodes = p.list_buf.items[list_buf_top..];

    if (fixed_qt == null) {
        // Set tag type.
        const enum_is_packed = p.comp.langopts.short_enums or p.comp.target.packAllEnums() or qt.hasAttribute(&p.tree, .@"packed");
        const tag_qt = try e.getTypeSpecifier(p, enum_is_packed, maybe_ident orelse enum_tok);
        enum_ty.tag = tag_qt;

        // Coerce all fields to final type.
        const keep_int = e.num_positive_bits < Type.Int.int.bits(p.comp);
        for (enum_fields, field_nodes) |*field, field_node| {
            const sym = p.syms.get(field.name, .vars) orelse continue;
            if (sym.kind != .enumeration) continue; // already an error

            var res: Result = .{ .node = undefined, .qt = field.qt, .val = sym.val };
            const dest_qt: QualType = if (keep_int and try res.intFitsInType(p, .int))
                .int
            else
                tag_qt;
            if (field.qt.eql(dest_qt, p.comp)) continue;

            const symbol = p.syms.getPtr(field.name, .vars);
            _ = try symbol.val.intCast(dest_qt, p.comp);
            try p.tree.value_map.put(gpa, field_node, symbol.val);

            symbol.qt = dest_qt;
            field.qt = dest_qt;
            res.qt = dest_qt;

            // Create a new enum_field node with the correct type.
            var new_field_node = field_node.get(&p.tree);
            new_field_node.enum_field.qt = dest_qt;

            if (new_field_node.enum_field.init) |some| {
                res.node = some;
                try res.implicitCast(p, .int_cast);
                new_field_node.enum_field.init = res.node;
            }

            try p.tree.setNode(new_field_node, @backingInt(field_node));
        }
    }

    { // Override previous incomplete type
        enum_ty.fields = enum_fields;
        enum_ty.incomplete = false;
        enum_ty.decl_node = enum_decl;
        const base_type = qt.base(p.comp);
        std.debug.assert(base_type.type.@"enum".name == enum_ty.name);
        try p.comp.type_store.set(gpa, .{ .@"enum" = enum_ty }, @backingInt(base_type.qt._index));
    }

    // declare a symbol for the type
    if (maybe_ident != null and !defined) {
        try p.syms.define(gpa, .{
            .kind = .@"enum",
            .name = enum_ty.name,
            .qt = qt,
            .tok = maybe_ident.?,
            .val = .{},
            .node = enum_decl,
        });
    }

    // finish by creating a node
    try p.tree.setNode(.{ .enum_decl = .{
        .name_or_kind_tok = maybe_ident orelse enum_tok,
        .container_qt = qt,
        .fields = field_nodes,
    } }, reserved_index);

    if (p.func.qt == null) {
        _ = p.tentative_defs.orderedRemove(.incompleteType(enum_ty.name));
    }
    return qt;
}

fn checkEnumFixedTy(p: *Parser, fixed_qt: ?QualType, ident_tok: TokenIndex, prev: Symbol) !void {
    const enum_ty = prev.qt.get(p.comp, .@"enum").?;
    if (fixed_qt) |some| {
        if (!enum_ty.fixed) {
            try p.err(ident_tok, .enum_prev_nonfixed, .{});
            try p.err(prev.tok, .previous_definition, .{});
            return error.ParsingFailed;
        }

        if (!enum_ty.tag.?.eql(some, p.comp)) {
            try p.err(ident_tok, .enum_different_explicit_ty, .{ some, enum_ty.tag.? });
            try p.err(prev.tok, .previous_definition, .{});
            return error.ParsingFailed;
        }
    } else if (enum_ty.fixed) {
        try p.err(ident_tok, .enum_prev_fixed, .{});
        try p.err(prev.tok, .previous_definition, .{});
        return error.ParsingFailed;
    }
}

const Enumerator = struct {
    val: Value = .{},
    qt: QualType,
    num_positive_bits: usize = 0,
    num_negative_bits: usize = 0,
    fixed: bool,

    fn init(fixed_ty: ?QualType) Enumerator {
        return .{
            .qt = fixed_ty orelse .int,
            .fixed = fixed_ty != null,
        };
    }

    /// Increment enumerator value adjusting type if needed.
    fn incr(e: *Enumerator, p: *Parser, tok: TokenIndex) !void {
        const old_val = e.val;
        if (old_val.opt_ref == .none) {
            // First enumerator, set to 0 fits in all types.
            e.val = .zero;
            return;
        }
        if (try e.val.add(e.val, .one, e.qt, p.comp)) {
            if (e.fixed) {
                try p.err(tok, .enum_not_representable_fixed, .{e.qt});
                return;
            }
            if (p.comp.nextLargestIntSameSign(e.qt)) |larger| {
                try p.err(tok, .enumerator_overflow, .{});
                e.qt = larger;
            } else {
                const signed = e.qt.signedness(p.comp) == .signed;
                const bit_size = e.qt.bitSizeof(p.comp) - @intFromBool(signed);
                try p.err(tok, .enum_not_representable, .{switch (bit_size) {
                    63 => "9223372036854775808",
                    64 => "18446744073709551616",
                    127 => "170141183460469231731687303715884105728",
                    128 => "340282366920938463463374607431768211456",
                    else => unreachable,
                }});
                e.qt = .ulong_long;
            }
            _ = try e.val.add(old_val, .one, e.qt, p.comp);
        }
    }

    /// Set enumerator value to specified value.
    fn set(e: *Enumerator, p: *Parser, res: *Result, tok: TokenIndex) !void {
        if (res.qt.isInvalid()) return;
        if (e.fixed and !res.qt.eql(e.qt, p.comp)) {
            if (!try res.intFitsInType(p, e.qt)) {
                try p.err(tok, .enum_not_representable_fixed, .{e.qt});
                return error.ParsingFailed;
            }
            res.qt = e.qt;
            try res.implicitCast(p, .int_cast);
            e.val = res.val;
        } else {
            try res.castToInt(p, res.qt.promoteInt(p.comp), tok);
            e.qt = res.qt;
            e.val = res.val;
        }
    }

    fn getTypeSpecifier(e: *const Enumerator, p: *Parser, is_packed: bool, tok: TokenIndex) !QualType {
        if (p.comp.fixedEnumTagType()) |tag_specifier| return tag_specifier;

        const char_width = Type.Int.schar.bits(p.comp);
        const short_width = Type.Int.short.bits(p.comp);
        const int_width = Type.Int.int.bits(p.comp);
        if (e.num_negative_bits > 0) {
            if (is_packed and e.num_negative_bits <= char_width and e.num_positive_bits < char_width) {
                return .schar;
            } else if (is_packed and e.num_negative_bits <= short_width and e.num_positive_bits < short_width) {
                return .short;
            } else if (e.num_negative_bits <= int_width and e.num_positive_bits < int_width) {
                return .int;
            }
            const long_width = Type.Int.long.bits(p.comp);
            if (e.num_negative_bits == 24 and e.num_positive_bits < 24 and p.comp.langopts.has_int24) {
                return .int24;
            }
            if (e.num_negative_bits <= long_width and e.num_positive_bits < long_width) {
                return .long;
            }
            const long_long_width = Type.Int.long_long.bits(p.comp);
            if (e.num_negative_bits > long_long_width or e.num_positive_bits >= long_long_width) {
                try p.err(tok, .enum_too_large, .{});
            }
            return .long_long;
        }
        if (is_packed and e.num_positive_bits <= char_width) {
            return .uchar;
        } else if (is_packed and e.num_positive_bits <= short_width) {
            return .ushort;
        } else if (e.num_positive_bits <= int_width) {
            return .uint;
        } else if (e.num_positive_bits == 24 and p.comp.langopts.has_int24) {
            return .uint24;
        } else if (e.num_positive_bits <= Type.Int.long.bits(p.comp)) {
            return .ulong;
        }
        return .ulong_long;
    }
};

const EnumFieldAndNode = struct { field: Type.Enum.Field, node: Node.Index };

/// enumerator : IDENTIFIER ('=' integerConstExpr)
fn enumerator(p: *Parser, e: *Enumerator) Error!?EnumFieldAndNode {
    _ = try p.pragma();
    const name_tok = (try p.eatIdentifier()) orelse {
        if (p.tok_ids[p.tok_i] == .r_brace) return null;
        try p.err(p.tok_i, .expected_identifier, .{});
        p.skipTo(.r_brace);
        return error.ParsingFailed;
    };

    const attr_state = p.wip_attrs.state(true);
    defer p.wip_attrs.restore(attr_state);
    // TODO __declspec not allowed here
    try p.attributeSpecifier();

    const prev_total = p.diagnostics.total;
    const field_init = if (p.eatToken(.equal)) |_| blk: {
        var specified = try p.integerConstExpr(.gnu_folding_extension);
        if (specified.val.opt_ref == .none) {
            try p.err(name_tok + 2, .enum_val_unavailable, .{});
            try e.incr(p, name_tok);
            break :blk null;
        } else {
            try e.set(p, &specified, name_tok);
            break :blk specified.node;
        }
    } else blk: {
        try e.incr(p, name_tok);
        break :blk null;
    };

    if (e.qt.signedness(p.comp) == .unsigned or e.val.compare(.gte, .zero, p.comp)) {
        e.num_positive_bits = @max(e.num_positive_bits, e.val.minUnsignedBits(p.comp));
    } else {
        e.num_negative_bits = @max(e.num_negative_bits, e.val.minSignedBits(p.comp));
    }

    if (prev_total == p.diagnostics.total) {
        // only do these warnings if we didn't already warn about overflow or non-representable values
        if (e.val.compare(.lt, .zero, p.comp)) {
            const min_val = try Value.minInt(.int, p.comp);
            if (e.val.compare(.lt, min_val, p.comp)) {
                try p.err(name_tok, .enumerator_too_small, .{e});
            }
        } else {
            const max_val = try Value.maxInt(.int, p.comp);
            if (e.val.compare(.gt, max_val, p.comp)) {
                try p.err(name_tok, .enumerator_too_large, .{e});
            }
        }
    }

    const node = try p.addNode(.{
        .enum_field = .{
            .name_tok = name_tok,
            .qt = e.qt,
            .init = field_init,
        },
    });
    try p.wip_attrs.applyDeclAttrs(p, node, null);
    try p.tree.value_map.put(p.comp.gpa, node, e.val);

    const interned_name = try p.comp.internString(p.tokSlice(name_tok));
    try p.syms.defineEnumeration(p, interned_name, e.qt, name_tok, e.val, node);

    return .{ .field = .{
        .name = interned_name,
        .qt = e.qt,
        .name_tok = name_tok,
    }, .node = node };
}

/// typeQual : keyword_const | keyword_restrict | keyword_volatile | keyword_atomic
fn typeQual(p: *Parser, b: *TypeStore.Builder, allow_attr: bool) Error!bool {
    var any = false;
    while (true) {
        if (allow_attr and try p.msTypeAttribute()) continue;
        if (allow_attr) try p.attributeSpecifier();
        switch (p.tok_ids[p.tok_i]) {
            .keyword_restrict, .keyword_restrict1, .keyword_restrict2 => |id| {
                if (id == .keyword_restrict) try p.diagnoseC99Keyword();
                if (b.restrict != null)
                    try p.err(p.tok_i, .duplicate_decl_spec, .{"restrict"})
                else
                    b.restrict = p.tok_i;
            },
            .keyword_const, .keyword_const1, .keyword_const2 => {
                if (b.@"const" != null)
                    try p.err(p.tok_i, .duplicate_decl_spec, .{"const"})
                else
                    b.@"const" = p.tok_i;
            },
            .keyword_volatile, .keyword_volatile1, .keyword_volatile2 => {
                if (b.@"volatile" != null)
                    try p.err(p.tok_i, .duplicate_decl_spec, .{"volatile"})
                else
                    b.@"volatile" = p.tok_i;
            },
            .keyword_atomic => {
                // _Atomic(typeName) instead of just _Atomic
                if (p.tok_ids[p.tok_i + 1] == .l_paren) break;
                try p.diagnoseC11Keyword();
                if (b.atomic != null)
                    try p.err(p.tok_i, .duplicate_decl_spec, .{"atomic"})
                else
                    b.atomic = p.tok_i;
            },
            .keyword_unaligned, .keyword_unaligned2 => {
                if (b.unaligned != null)
                    try p.err(p.tok_i, .duplicate_decl_spec, .{"__unaligned"})
                else
                    b.unaligned = p.tok_i;
            },
            .keyword_nonnull, .keyword_nullable, .keyword_nullable_result, .keyword_null_unspecified => |tok_id| {
                const sym_str = p.tok_ids[p.tok_i].symbol();
                try p.err(p.tok_i, .nullability_extension, .{sym_str});
                const new: @FieldType(TypeStore.Builder, "nullability") = switch (tok_id) {
                    .keyword_nonnull => .{ .nonnull = p.tok_i },
                    .keyword_nullable => .{ .nullable = p.tok_i },
                    .keyword_nullable_result => .{ .nullable_result = p.tok_i },
                    .keyword_null_unspecified => .{ .null_unspecified = p.tok_i },
                    else => unreachable,
                };
                if (std.meta.activeTag(b.nullability) == new) {
                    try p.err(p.tok_i, .duplicate_nullability, .{sym_str});
                } else switch (b.nullability) {
                    .none => {
                        b.nullability = new;
                        try p.wip_attrs.addKeyword(p, p.tok_i, &.{});
                    },
                    .nonnull,
                    .nullable,
                    .nullable_result,
                    .null_unspecified,
                    => |prev| try p.err(p.tok_i, .conflicting_nullability, .{ p.tok_ids[p.tok_i], p.tok_ids[prev] }),
                }
            },
            else => break,
        }
        p.tok_i += 1;
        any = true;
    }
    return any;
}

fn msTypeAttribute(p: *Parser) !bool {
    var any = false;
    while (true) {
        switch (p.tok_ids[p.tok_i]) {
            .keyword_stdcall,
            .keyword_stdcall2,
            .keyword_thiscall,
            .keyword_thiscall2,
            .keyword_vectorcall,
            .keyword_vectorcall2,
            .keyword_fastcall,
            .keyword_fastcall2,
            .keyword_regcall,
            .keyword_cdecl,
            .keyword_cdecl2,
            => {
                try p.wip_attrs.addKeyword(p, p.tok_i, &.{});
                any = true;
                p.tok_i += 1;
            },
            .keyword_ptr64,
            .keyword_ptr32,
            .keyword_sptr,
            .keyword_uptr,
            => {
                try p.err(p.tok_i, .extension_token_used, .{});
                try p.wip_attrs.addKeyword(p, p.tok_i, &.{});
                any = true;
                p.tok_i += 1;
            },
            else => break,
        }
    }
    return any;
}

const Declarator = struct {
    name: TokenIndex,
    qt: QualType,
    old_style_func: ?TokenIndex = null,

    /// What kind of a type did this declarator declare?
    /// Used redundantly with `qt` in case it was set to `.invalid` by `validate`.
    declarator_type: enum { other, func, array, pointer, block } = .other,

    const Kind = enum { normal, abstract, param, record };

    fn validate(d: *Declarator, p: *Parser, source_tok: TokenIndex) Parser.Error!void {
        switch (try validateExtra(p, d.qt, source_tok)) {
            .normal => return,
            .nested_invalid => if (d.declarator_type == .func) return,
            .nested_auto => {
                if (d.declarator_type == .func) return;
                if (d.qt.isAuto()) return;
            },
            .declarator_combine => return,
        }
        d.qt = .invalid;
    }

    const ValidationResult = enum {
        nested_invalid,
        nested_auto,
        declarator_combine,
        normal,
    };

    fn validateExtra(p: *Parser, cur: QualType, source_tok: TokenIndex) Parser.Error!ValidationResult {
        if (cur.isInvalid()) return .nested_invalid;
        if (cur.isAuto()) return .nested_auto;
        if (cur._index == .declarator_combine) return .declarator_combine;

        switch (cur.type(p.comp)) {
            .pointer => |pointer_ty| {
                return validateExtra(p, pointer_ty.child, source_tok);
            },
            .atomic => |atomic_ty| {
                return validateExtra(p, atomic_ty, source_tok);
            },
            .array => |array_ty| {
                const elem_qt = array_ty.elem;
                const child_res = try validateExtra(p, elem_qt, source_tok);
                if (child_res != .normal) return child_res;

                if (elem_qt.hasIncompleteSize(p.comp)) {
                    try p.err(source_tok, .array_incomplete_elem, .{elem_qt});
                    return .nested_invalid;
                }
                switch (array_ty.len) {
                    .fixed, .static => |len| {
                        const elem_size = elem_qt.sizeofOrNull(p.comp) orelse 1;
                        const max_elems = p.comp.maxArrayBytes() / @max(1, elem_size);
                        if (len > max_elems) {
                            try p.err(source_tok, .array_too_large, .{});
                            return .nested_invalid;
                        }
                    },
                    else => {},
                }

                if (elem_qt.is(p.comp, .func)) {
                    try p.err(source_tok, .array_func_elem, .{});
                    return .nested_invalid;
                }
                if (elem_qt.get(p.comp, .array)) |elem_array_ty| {
                    if (elem_array_ty.len == .static) {
                        try p.err(source_tok, .static_non_outermost_array, .{});
                    }
                    if (elem_qt.isQualified() and elem_qt.type(p.comp) != .typedef) {
                        try p.err(source_tok, .qualifier_non_outermost_array, .{});
                    }
                } else if (p.comp.langopts.emulate != .msvc) {
                    if (elem_qt.sizeofOrNull(p.comp)) |elem_size| {
                        const elem_align = elem_qt.alignof(p.comp);
                        if (elem_size % elem_align != 0) {
                            try p.err(source_tok, .array_elem_size_not_multiple, .{ elem_qt, elem_size, elem_align });
                            return .nested_invalid;
                        }
                    }
                }
                return .normal;
            },
            .func => |func_ty| {
                const ret_qt = func_ty.return_type;
                const child_res = try validateExtra(p, ret_qt, source_tok);
                if (child_res != .normal) return child_res;

                if (ret_qt.is(p.comp, .array)) try p.err(source_tok, .func_cannot_return_array, .{});
                if (ret_qt.is(p.comp, .func)) try p.err(source_tok, .func_cannot_return_func, .{});
                if (ret_qt.@"const") {
                    try p.err(source_tok, .qual_on_ret_type, .{"const"});
                }
                if (ret_qt.@"volatile") {
                    try p.err(source_tok, .qual_on_ret_type, .{"volatile"});
                }
                const return_qt = if (p.comp.langopts.standard.atLeast(.c23))
                    ret_qt.nonAtomic(p.comp).unqualified()
                else
                    ret_qt;
                if (return_qt.get(p.comp, .float)) |float| {
                    if (float == .fp16 and !p.comp.hasHalfPrecisionFloatABI()) {
                        try p.err(source_tok, .suggest_pointer_for_invalid_fp16, .{"function return value"});
                    }
                }
                if (p.comp.langopts.standard.atLeast(.c23)) {
                    // C23 function types return the unqualified, non-atomic type.
                    // 6.7.7.4 paragraph 4
                    p.comp.type_store.setFuncReturnType(cur, return_qt);
                }
                return .normal;
            },
            .block => |block_ty| {
                const func_qt = block_ty.func;
                const child_res = try validateExtra(p, func_qt, source_tok);
                if (child_res != .normal) return child_res;
                if (!func_qt.is(p.comp, .func)) {
                    try p.err(source_tok, .block_to_non_function, .{});
                    return .nested_invalid;
                }
                return .normal;
            },
            else => return .normal,
        }
    }
};

/// declarator : '^'? pointer? (IDENTIFIER | '(' declarator ')') directDeclarator*
/// abstractDeclarator : '^'? pointer? ('(' abstractDeclarator ')')? directAbstractDeclarator*
/// pointer : '*' typeQual* pointer?
fn declarator(
    p: *Parser,
    base_qt: QualType,
    kind: Declarator.Kind,
) Error!?Declarator {
    var d = Declarator{ .name = 0, .qt = base_qt };

    // Parse potential pointer declarators first.
    while (true) switch (p.tok_ids[p.tok_i]) {
        .caret => {
            const caret = p.tok_i;
            p.tok_i += 1;
            d.qt = try p.wip_attrs.applyTypeAttrs(p, d.qt);
            if (!p.comp.langopts.blocks) try p.err(caret, .blocks_not_enabled, .{});
            try p.err(caret, .blocks_are_clang_extension, .{});

            d.declarator_type = .block;
            var builder: TypeStore.Builder = .{ .parser = p };
            _ = try p.typeQual(&builder, true);

            const block_qt = try p.comp.type_store.put(p.comp.gpa, .{ .block = .{
                .func = d.qt,
            } });
            d.qt = try builder.finishQuals(block_qt);
        },
        .asterisk => {
            p.tok_i += 1;
            d.qt = try p.wip_attrs.applyTypeAttrs(p, d.qt);
            d.declarator_type = .pointer;
            var builder: TypeStore.Builder = .{ .parser = p };
            _ = try p.typeQual(&builder, true);

            const pointer_qt = try p.comp.type_store.put(p.comp.gpa, .{ .pointer = .{
                .child = d.qt,
            } });
            d.qt = try builder.finishQuals(pointer_qt);
        },
        else => break,
    };

    const maybe_ident = p.tok_i;
    if (kind != .abstract and (try p.eatIdentifier()) != null) {
        d.name = maybe_ident;
        const combine_tok = p.tok_i;
        d.qt = try p.wip_attrs.applyTypeAttrs(p, d.qt);
        d.qt = try p.directDeclarator(&d, kind);
        try d.validate(p, combine_tok);
        return d;
    } else if (p.eatToken(.l_paren)) |l_paren| blk: {
        // C23 and declspec attributes are not allowed here
        try p.attributeSpecifierGnu();

        // Parse Microsoft keyword type attributes.
        _ = try p.msTypeAttribute();

        d.qt = try p.wip_attrs.applyTypeAttrs(p, d.qt);
        const special_marker: QualType = .{ ._index = .declarator_combine };
        var res = (try p.declarator(special_marker, kind)) orelse {
            p.tok_i = l_paren;
            break :blk;
        };
        try p.expectClosing(l_paren, .r_paren);
        const suffix_start = p.tok_i;
        const outer = try p.directDeclarator(&d, kind);

        // Correct the base type now that it is known.
        // If res.qt is the special marker there was no inner type.
        if (res.qt._index == .declarator_combine) {
            res.qt = outer;
            res.declarator_type = d.declarator_type;
        } else if (outer.isInvalid() or res.qt.isInvalid()) {
            res.qt = outer;
        } else {
            var cur = res.qt;
            while (true) {
                switch (cur.type(p.comp)) {
                    .pointer => |pointer_ty| if (pointer_ty.child._index != .declarator_combine) {
                        cur = pointer_ty.child;
                        continue;
                    },
                    .atomic => |atomic_ty| if (atomic_ty._index != .declarator_combine) {
                        cur = atomic_ty;
                        continue;
                    },
                    .array => |array_ty| if (array_ty.elem._index != .declarator_combine) {
                        cur = array_ty.elem;
                        continue;
                    },
                    .func => |func_ty| if (func_ty.return_type._index != .declarator_combine) {
                        cur = func_ty.return_type;
                        continue;
                    },
                    .block => |block_ty| if (block_ty.func._index != .declarator_combine) {
                        cur = block_ty.func;
                        continue;
                    },
                    else => unreachable,
                }
                // Child type is always stored in repr.data[0]
                p.comp.type_store.types.items(.data)[@backingInt(cur._index)][0] = @bitCast(outer);
                break;
            }
        }

        try res.validate(p, suffix_start);
        return res;
    }

    const expected_ident = p.tok_i;

    d.qt = try p.directDeclarator(&d, kind);
    if (kind == .normal) {
        var cur = d.qt;
        while (true) {
            // QualType.base inlined here because of potential
            // .declarator_combine.
            if (cur._index == .declarator_combine) break;
            if (cur.isInvalid()) break;
            if (cur.isAuto()) break;
            switch (cur.type(p.comp)) {
                .typeof => |typeof_ty| cur = typeof_ty.base,
                .typedef => |typedef_ty| cur = typedef_ty.base,
                else => |ty| switch (ty) {
                    .@"enum", .@"struct", .@"union" => break,
                    else => {
                        try p.err(expected_ident, .expected_ident_or_l_paren, .{});
                        return error.ParsingFailed;
                    },
                },
            }
        }
    }
    try d.validate(p, expected_ident);
    if (d.qt == base_qt) return null;
    return d;
}

/// directDeclarator
///  : '[' typeQual* assignExpr? ']' directDeclarator?
///  | '[' keyword_static typeQual* assignExpr ']' directDeclarator?
///  | '[' typeQual+ keyword_static assignExpr ']' directDeclarator?
///  | '[' typeQual* '*' ']' directDeclarator?
///  | '(' paramDecls ')' directDeclarator?
///  | '(' (IDENTIFIER (',' IDENTIFIER))? ')' directDeclarator?
/// directAbstractDeclarator
///  : '[' typeQual* assignExpr? ']'
///  | '[' keyword_static typeQual* assignExpr ']'
///  | '[' typeQual+ keyword_static assignExpr ']'
///  | '[' '*' ']'
///  | '(' paramDecls? ')'
fn directDeclarator(
    p: *Parser,
    base_declarator: *Declarator,
    kind: Declarator.Kind,
) Error!QualType {
    const gpa = p.comp.gpa;
    if (p.eatToken(.l_bracket)) |l_bracket| {
        // Check for C23 attribute
        if (p.tok_ids[p.tok_i] == .l_bracket) {
            p.tok_i -= 1;
            return base_declarator.qt;
        }

        var builder: TypeStore.Builder = .{ .parser = p };

        var got_quals = try p.typeQual(&builder, false);
        var static = p.eatToken(.keyword_static);
        if (static != null and !got_quals) got_quals = try p.typeQual(&builder, false);
        var star = p.eatToken(.asterisk);
        const size_tok = p.tok_i;

        const const_decl_folding = p.const_decl_folding;
        p.const_decl_folding = .gnu_vla_folding_extension;
        const opt_size = if (star) |_| null else try p.assignExpr();
        p.const_decl_folding = const_decl_folding;

        try p.expectClosing(l_bracket, .r_bracket);

        if (star != null and static != null) {
            try p.err(static.?, .invalid_static_star, .{});
            static = null;
        }
        if (kind != .param) {
            if (static != null)
                try p.err(l_bracket, .static_non_param, .{})
            else if (got_quals)
                try p.err(l_bracket, .array_qualifiers, .{});
            if (star) |some| try p.err(some, .star_non_param, .{});
            static = null;
            builder = .{ .parser = p };
            star = null;
        }
        if (static) |_| _ = try p.expectResult(opt_size);

        const outer = try p.directDeclarator(base_declarator, kind);

        // Set after call to `directDeclarator` since we will return an
        // array type from here.
        base_declarator.declarator_type = .array;

        if (opt_size != null and !opt_size.?.qt.isInvalid() and !opt_size.?.qt.isRealInt(p.comp)) {
            try p.err(size_tok, .array_size_non_int, .{opt_size.?.qt});
            return error.ParsingFailed;
        }

        if (opt_size) |size| {
            if (size.val.opt_ref == .none) {
                try p.err(size_tok, .vla, .{});
                if (p.func.qt == null and kind != .param and p.record.kind == .invalid) {
                    try p.err(base_declarator.name, .variable_len_array_file_scope, .{});
                }

                const array_qt = try p.comp.type_store.put(gpa, .{ .array = .{
                    .elem = outer,
                    .len = .{ .variable = size.node },
                } });

                if (static) |some| try p.err(some, .useless_static, .{});
                return builder.finishQuals(array_qt);
            } else {
                if (size.val.isZero(p.comp)) {
                    try p.err(l_bracket, .zero_length_array, .{});
                } else if (size.val.compare(.lt, .zero, p.comp)) {
                    try p.err(l_bracket, .negative_array_size, .{});
                    return error.ParsingFailed;
                }

                const len = size.val.toInt(u64, p.comp) orelse std.math.maxInt(u64);
                const array_qt = try p.comp.type_store.put(gpa, .{ .array = .{
                    .elem = outer,
                    .len = if (static != null)
                        .{ .static = len }
                    else
                        .{ .fixed = len },
                } });
                return builder.finishQuals(array_qt);
            }
        } else if (star) |_| {
            const array_qt = try p.comp.type_store.put(gpa, .{ .array = .{
                .elem = outer,
                .len = .unspecified_variable,
            } });
            return builder.finishQuals(array_qt);
        } else {
            const array_qt = try p.comp.type_store.put(gpa, .{ .array = .{
                .elem = outer,
                .len = .incomplete,
            } });
            return builder.finishQuals(array_qt);
        }
    } else if (p.eatToken(.l_paren)) |l_paren| {
        var func_ty: Type.Func = .{
            .kind = undefined,
            .return_type = undefined,
            .params = &.{},
        };

        if (p.eatToken(.ellipsis)) |_| {
            try p.err(p.tok_i, .param_before_var_args, .{});
            try p.expectClosing(l_paren, .r_paren);
            func_ty.kind = .variadic;

            func_ty.return_type = try p.directDeclarator(base_declarator, kind);

            // Set after call to `directDeclarator` since we will return
            // a function type from here.
            base_declarator.declarator_type = .func;
            return p.comp.type_store.put(gpa, .{ .func = func_ty });
        }

        // Set here so the call to directDeclarator for the return type
        // doesn't clobber this function type's parameters.
        const param_buf_top = p.param_buf.items.len;
        defer p.param_buf.items.len = param_buf_top;

        if (try p.paramDecls()) |params| {
            func_ty.kind = .normal;
            func_ty.params = params;
            if (p.eatToken(.ellipsis)) |_| func_ty.kind = .variadic;
        } else if (p.tok_ids[p.tok_i] == .r_paren) {
            func_ty.kind = if (p.comp.langopts.standard.atLeast(.c23))
                .normal
            else
                .old_style;
        } else if (p.tok_ids[p.tok_i] == .identifier or p.tok_ids[p.tok_i] == .extended_identifier) {
            base_declarator.old_style_func = p.tok_i;
            try p.syms.pushScope(p);
            defer p.syms.popScope();

            func_ty.kind = .old_style;
            while (true) {
                const name_tok = try p.expectIdentifier();
                const interned_name = try p.comp.internString(p.tokSlice(name_tok));
                const param_node = try p.addNode(.{ .param = .{
                    .name_tok = name_tok,
                    .qt = .int,
                    .storage_class = .auto,
                } });
                try p.syms.defineParam(p, interned_name, undefined, name_tok, param_node);
                try p.addMaybeUnusued(param_node);
                try p.param_buf.append(gpa, .{
                    .name = interned_name,
                    .name_tok = name_tok,
                    .qt = .int,
                    .node = .pack(param_node),
                });
                if (p.eatToken(.comma) == null) break;
            }
            func_ty.params = p.param_buf.items[param_buf_top..];
        } else {
            try p.err(p.tok_i, .expected_param_decl, .{});
        }

        try p.expectClosing(l_paren, .r_paren);
        func_ty.return_type = try p.directDeclarator(base_declarator, kind);

        // Set after call to `directDeclarator` since we will return
        // a function type from here.
        base_declarator.declarator_type = .func;

        return p.comp.type_store.put(gpa, .{ .func = func_ty });
    } else return base_declarator.qt;
}

/// paramDecls : paramDecl (',' paramDecl)* (',' '...')
/// paramDecl : declSpec (declarator | abstractDeclarator)
fn paramDecls(p: *Parser) Error!?[]Type.Func.Param {
    // TODO warn about visibility of types declared here
    try p.syms.pushScope(p);
    defer p.syms.popScope();

    // Clearing the param buf is handled in directDeclarator.
    const param_buf_top = p.param_buf.items.len;
    const gpa = p.comp.gpa;

    while (true) {
        const first_tok = p.tok_i;
        const param_attr_state = p.wip_attrs.state(true);
        defer p.wip_attrs.restore(param_attr_state);

        const param_decl_spec = if (try p.declSpec()) |some|
            some
        else if (p.comp.langopts.standard.atLeast(.c23) and
            (p.tok_ids[p.tok_i] == .identifier or p.tok_ids[p.tok_i] == .extended_identifier))
        {
            // handle deprecated K&R style parameters
            const identifier = try p.expectIdentifier();
            try p.err(identifier, .unknown_type_name, .{p.tokSlice(identifier)});

            try p.param_buf.append(gpa, .{
                .name = try p.comp.internString(p.tokSlice(identifier)),
                .name_tok = identifier,
                .qt = .int,
                .node = .null,
            });

            if (p.eatToken(.comma) == null) break;
            if (p.tok_ids[p.tok_i] == .ellipsis) break;
            continue;
        } else if (p.param_buf.items.len == param_buf_top) {
            return null;
        } else blk: {
            try p.err(p.tok_i, .missing_type_specifier, .{});
            break :blk DeclSpec{ .qt = .int };
        };

        var name_tok: TokenIndex = 0;
        var interned_name: StringId = .empty;
        var param_qt = param_decl_spec.qt;
        if (param_decl_spec.auto_type) |tok_i| {
            try p.err(tok_i, .auto_type_not_allowed, .{"function prototype"});
            param_qt = .invalid;
        }
        if (param_decl_spec.c23_auto) |tok_i| {
            try p.err(tok_i, .c23_auto_not_allowed, .{"function prototype"});
            param_qt = .invalid;
        }

        if (try p.declarator(param_qt, .param)) |some| {
            if (some.old_style_func) |tok_i| try p.err(tok_i, .invalid_old_style_params, .{});
            try p.attributeSpecifier();
            name_tok = some.name;
            param_qt = try p.wip_attrs.applyTypeAttrs(p, some.qt);
        }
        const param_tok = if (name_tok != 0) name_tok else first_tok;

        if (param_qt.is(p.comp, .void)) {
            // validate void parameters
            if (p.param_buf.items.len == param_buf_top) {
                if (p.tok_ids[p.tok_i] != .r_paren) {
                    try p.err(p.tok_i, .void_only_param, .{});
                    if (param_qt.isQualified()) try p.err(p.tok_i, .void_param_qualified, .{});
                    return error.ParsingFailed;
                }
                return &.{};
            }
            try p.err(p.tok_i, .void_must_be_first_param, .{});
            return error.ParsingFailed;
        } else {
            // Decay params declared as functions or arrays to pointer.
            param_qt = try param_qt.decay(p.comp);
            // Apply potential nullability attributes.
            param_qt = try p.wip_attrs.applyTypeAttrs(p, param_qt);
        }
        try param_decl_spec.validateParam(p);

        if (param_qt.get(p.comp, .float)) |float| {
            if (float == .fp16 and !p.comp.hasHalfPrecisionFloatABI()) {
                try p.err(param_tok, .suggest_pointer_for_invalid_fp16, .{"parameters"});
            }
        }

        const param_node = try p.addNode(.{
            .param = .{
                .name_tok = param_tok,
                .qt = param_qt,
                .storage_class = switch (param_decl_spec.storage_class) {
                    .none => .auto,
                    .register => .register,
                    else => .auto, // Error reported in `validateParam`
                },
            },
        });
        try p.wip_attrs.applyDeclAttrs(p, param_node, null);
        try p.addMaybeUnusued(param_node);

        if (name_tok != 0) {
            interned_name = try p.comp.internString(p.tokSlice(name_tok));
            try p.syms.defineParam(p, interned_name, param_qt, name_tok, param_node);
        }

        try p.param_buf.append(gpa, .{
            .name = interned_name,
            .name_tok = param_tok,
            .qt = param_qt,
            .node = .pack(param_node),
        });

        if (p.eatToken(.comma) == null) break;
        if (p.tok_ids[p.tok_i] == .ellipsis) break;
    }
    return p.param_buf.items[param_buf_top..];
}

/// typeName : specQual abstractDeclarator
fn typeName(p: *Parser) Error!?QualType {
    return p.typeNameExtra(.start_with_type_spec);
}

fn expectTypeName(p: *Parser, closing: Token.Id) Error!QualType {
    return (try p.typeNameExtra(.typename_expected)) orelse {
        try p.err(p.tok_i, .expected_type, .{});
        p.skipTo(closing);
        p.tok_i -= 1;
        return .invalid;
    };
}

fn typeNameExtra(p: *Parser, kind: SpecQualKind) Error!?QualType {
    const attr_state = p.wip_attrs.state(true);
    defer p.wip_attrs.restore(attr_state);

    const start = p.tok_i;
    var qt = (try p.specQual(kind)) orelse return null;
    if (qt.isAutoType()) {
        try p.err(start, .auto_type_not_allowed, .{"type name"});
        qt = .invalid;
    } else if (qt.isC23Auto()) {
        try p.err(start, .c23_auto_not_allowed, .{"type name"});
        qt = .invalid;
    }
    qt = try p.wip_attrs.applyTypeAttrs(p, qt);
    if (try p.declarator(qt, .abstract)) |abstract_d| {
        if (abstract_d.old_style_func) |tok_i| try p.err(tok_i, .invalid_old_style_params, .{});
        qt = try p.wip_attrs.applyTypeAttrs(p, abstract_d.qt);
    }
    try p.diagnoseIgnoredAttrs();
    return qt;
}

/// initializer
///  : assignExpr
///  | '{' initializerItems '}'
fn initializer(p: *Parser, init_qt: QualType) Error!Result {
    const l_brace = p.eatToken(.l_brace) orelse {
        // fast path for non-braced initializers
        const tok = p.tok_i;
        var res = try p.expect(assignExpr);
        if (try p.coerceArrayInit(res, tok, init_qt)) return res;
        try p.coerceInit(&res, tok, init_qt);
        return res;
    };

    // We want to parse the initializer even if the target is
    // invalidly inferred.
    var final_init_qt = init_qt;
    if (init_qt.isAutoType()) {
        try p.err(l_brace, .auto_type_with_init_list, .{});
        final_init_qt = .invalid;
    } else if (init_qt.isC23Auto()) {
        try p.err(l_brace, .c23_auto_with_init_list, .{});
        final_init_qt = .invalid;
    }

    var il: InitList = .empty;
    defer il.deinit(p.comp.gpa);

    try p.initializerItem(&il, final_init_qt, l_brace);

    const list_node = try p.convertInitList(il, final_init_qt);
    return .{
        .qt = list_node.qt(&p.tree).withQualifiers(final_init_qt),
        .node = list_node,
        .val = p.tree.value_map.get(list_node) orelse .{},
    };
}

const IndexList = std.ArrayList(u64);

/// initializerItems : designation? initializer (',' designation? initializer)* ','?
fn initializerItem(p: *Parser, il: *InitList, init_qt: QualType, l_brace: TokenIndex) Error!void {
    const gpa = p.comp.gpa;
    const is_scalar = !init_qt.isInvalid() and init_qt.scalarKind(p.comp) != .none;

    if (p.eatToken(.r_brace)) |_| {
        try p.err(l_brace, .empty_initializer, .{});
        if (il.tok != 0 and !init_qt.isInvalid()) {
            try p.err(l_brace, .initializer_overrides, .{});
            try p.err(il.tok, .previous_initializer, .{});
        }
        il.node = .null;
        il.tok = l_brace;
        return;
    }

    var index_list: IndexList = .empty;
    defer index_list.deinit(gpa);

    var seen_any = false;
    var warned_excess = init_qt.isInvalid();
    while (true) : (seen_any = true) {
        errdefer p.skipTo(.r_brace);

        const designated = try p.designation(il, init_qt, &index_list);
        if (!designated and init_qt.hasAttribute(&p.tree, .designated_init)) {
            try p.err(p.tok_i, .designated_init_needed, .{});
        }

        const first_tok = p.tok_i;
        if (p.eatToken(.l_brace)) |inner_l_brace| {
            if (try p.findBracedInitializer(il, init_qt, first_tok, &index_list)) |item| {
                if (item.il.tok != 0 and !init_qt.isInvalid()) {
                    try p.err(first_tok, .initializer_overrides, .{});
                    try p.err(item.il.tok, .previous_initializer, .{});
                    item.il.deinit(gpa);
                    item.il.* = .empty;
                }
                try p.initializerItem(item.il, item.qt, inner_l_brace);
            } else {
                // discard further values
                var tmp_il: InitList = .empty;
                defer tmp_il.deinit(gpa);
                try p.initializerItem(&tmp_il, .invalid, inner_l_brace);
                if (!warned_excess) try p.err(first_tok, switch (init_qt.base(p.comp).type) {
                    .array => if (il.node != .null and p.isStringInit(init_qt, il.node.unpack().?))
                        .excess_str_init
                    else
                        .excess_array_init,
                    .@"struct" => .excess_struct_init,
                    .@"union" => .excess_union_init,
                    .vector => .excess_vector_init,
                    else => .excess_scalar_init,
                }, .{});

                warned_excess = true;
            }
        } else if (try p.assignExpr()) |res| {
            if (is_scalar and il.node != .null) {
                if (!warned_excess) try p.err(first_tok, .excess_scalar_init, .{});
                warned_excess = true;
            } else {
                _ = try p.findScalarInitializer(il, init_qt, res, first_tok, &warned_excess, &index_list, 0);
            }
        } else if (designated or (seen_any and p.tok_ids[p.tok_i] != .r_brace)) {
            try p.err(p.tok_i, .expected_expr, .{});
        } else break;

        if (p.eatToken(.comma) == null) break;
    }
    try p.expectClosing(l_brace, .r_brace);

    if (il.tok == 0) il.tok = l_brace;
}

fn setInitializer(p: *Parser, il: *InitList, init_qt: QualType, tok: TokenIndex, res: Result) !void {
    var copy = res;

    const arr = try p.coerceArrayInit(copy, tok, init_qt);
    if (!arr) try p.coerceInit(&copy, tok, init_qt);
    if (il.tok != 0 and !init_qt.isInvalid()) {
        try p.err(tok, .initializer_overrides, .{});
        try p.err(il.tok, .previous_initializer, .{});
    }
    il.node = .pack(copy.node);
    il.tok = tok;
}

/// designation : designator+ '='?
/// designator
///  : '[' integerConstExpr ']'
///  | '.' identifier
fn designation(p: *Parser, il: *InitList, init_qt: QualType, index_list: *IndexList) !bool {
    switch (p.tok_ids[p.tok_i]) {
        .l_bracket, .period => index_list.items.len = 0,
        else => return false,
    }
    const gpa = p.comp.gpa;

    var cur_qt = init_qt;
    var cur_il = il;
    while (true) {
        if (p.eatToken(.l_bracket)) |l_bracket| {
            const expr_tok = p.tok_i;
            const index_res = try p.integerConstExpr(.gnu_folding_extension);
            try p.expectClosing(l_bracket, .r_bracket);
            if (cur_qt.isInvalid()) continue;
            const array_ty = cur_qt.get(p.comp, .array) orelse {
                try p.err(l_bracket, .invalid_array_designator, .{cur_qt});
                return error.ParsingFailed;
            };

            if (index_res.val.opt_ref == .none) {
                try p.err(expr_tok, .expected_integer_constant_expr, .{});
                return error.ParsingFailed;
            } else if (index_res.val.compare(.lt, .zero, p.comp)) {
                try p.err(l_bracket + 1, .negative_array_designator, .{index_res});
                return error.ParsingFailed;
            }

            const max_len = switch (array_ty.len) {
                .fixed, .static => |len| len,
                else => std.math.maxInt(u64),
            };
            const index_int = index_res.val.toInt(u64, p.comp) orelse std.math.maxInt(u64);
            if (index_int >= max_len) {
                try p.err(l_bracket + 1, .oob_array_designator, .{index_res});
                return error.ParsingFailed;
            }

            try index_list.append(gpa, index_int);
            cur_il = try cur_il.find(gpa, index_int);
            cur_qt = array_ty.elem;
        } else if (p.eatToken(.period)) |period| {
            const field_tok = try p.expectIdentifier();
            if (cur_qt.isInvalid()) continue;

            const field_str = p.tokSlice(field_tok);
            const target_name = try p.comp.internString(field_str);
            var record_ty = cur_qt.getRecord(p.comp) orelse {
                try p.err(period, .invalid_field_designator, .{cur_qt});
                return error.ParsingFailed;
            };

            var field_index: u32 = 0;
            while (field_index < record_ty.fields.len) {
                const field = record_ty.fields[field_index];
                if (field.name_tok == 0) if (field.qt.getRecord(p.comp)) |field_record_ty| {
                    // Recurse into anonymous field if it has a field by the name.
                    if (!field_record_ty.hasField(p.comp, target_name)) {
                        field_index += 1;
                        continue;
                    }
                    try index_list.append(gpa, field_index);
                    cur_il = try il.find(gpa, field_index);
                    record_ty = field_record_ty;
                    field_index = 0;
                    continue;
                };
                if (field.name == target_name) {
                    cur_qt = field.qt;
                    try index_list.append(gpa, field_index);
                    cur_il = try cur_il.find(gpa, field_index);
                    break;
                }
                field_index += 1;
            } else {
                try p.err(period, .no_such_field_designator, .{field_str});
                return error.ParsingFailed;
            }
        } else break;
    }

    if (p.eatToken(.equal) == null) {
        try p.err(p.tok_i, .gnu_missing_eq_designator, .{});
    }
    return true;
}

/// Returns true if the item was filled.
fn findScalarInitializer(
    p: *Parser,
    il: *InitList,
    qt: QualType,
    res: Result,
    first_tok: TokenIndex,
    warned_excess: *bool,
    index_list: *IndexList,
    index_list_top: u32,
) Error!bool {
    if (qt.isInvalid()) return false;
    const gpa = p.comp.gpa;
    if (index_list.items.len <= index_list_top) try index_list.append(gpa, 0);
    const index = index_list.items[index_list_top];

    switch (qt.base(p.comp).type) {
        .complex => |complex_ty| {
            if (il.node != .null or index >= 2) {
                if (!warned_excess.*) try p.err(first_tok, .excess_scalar_init, .{});
                warned_excess.* = true;
                return true;
            }
            const is_direct_complex_init = index_list_top == 0;
            const is_last_init_item = p.tok_ids[p.tok_i] == .r_brace or
                (p.tok_ids[p.tok_i] == .comma and p.tok_ids[p.tok_i + 1] == .r_brace);
            const last_is_complex = is_last_init_item and res.qt.is(p.comp, .complex);
            const can_init_whole_complex = il.list.items.len == 0 and (!is_direct_complex_init or last_is_complex);
            if (can_init_whole_complex) {
                try p.setInitializer(il, qt, first_tok, res);
                return true;
            }

            const elem_il = try il.find(gpa, index);
            if (try p.setInitializerIfEqual(elem_il, complex_ty, first_tok, res) or
                try p.findScalarInitializer(
                    elem_il,
                    complex_ty,
                    res,
                    first_tok,
                    warned_excess,
                    index_list,
                    index_list_top + 1,
                ))
            {
                const new_index = index + 1;
                index_list.items[index_list_top] = new_index;
                index_list.items.len = index_list_top + 1;
                return new_index >= 2;
            }

            return false;
        },
        .vector => |vector_ty| {
            if (il.node != .null or index >= vector_ty.len) {
                if (!warned_excess.*) try p.err(first_tok, .excess_vector_init, .{});
                warned_excess.* = true;
                return true;
            }
            if (il.list.items.len == 0 and (res.qt.eql(qt, p.comp) or
                (res.qt.is(p.comp, .vector) and res.qt.sizeCompare(qt, p.comp) == .eq)))
            {
                try p.setInitializer(il, qt, first_tok, res);
                return true;
            }

            const elem_il = try il.find(gpa, index);
            if (try p.setInitializerIfEqual(elem_il, vector_ty.elem, first_tok, res) or
                try p.findScalarInitializer(
                    elem_il,
                    vector_ty.elem,
                    res,
                    first_tok,
                    warned_excess,
                    index_list,
                    index_list_top + 1,
                ))
            {
                const new_index = index + 1;
                index_list.items[index_list_top] = new_index;
                index_list.items.len = index_list_top + 1;
                return new_index >= vector_ty.len;
            }

            return false;
        },
        .array => |array_ty| {
            const max_len = switch (array_ty.len) {
                .fixed, .static => |len| len,
                else => std.math.maxInt(u64),
            };
            if (max_len == 0) {
                try p.err(first_tok, .empty_aggregate_init_braces, .{});
                return true;
            }

            if (il.node != .null or index >= max_len) {
                if (!warned_excess.*) {
                    if (il.node.unpack()) |some| if (p.isStringInit(qt, some)) {
                        try p.err(first_tok, .excess_str_init, .{});
                        warned_excess.* = true;
                        return true;
                    };
                    try p.err(first_tok, .excess_array_init, .{});
                }
                warned_excess.* = true;
                return true;
            }
            if (il.list.items.len == 0 and p.isStringInit(qt, res.node) and
                try p.coerceArrayInit(res, first_tok, qt))
            {
                try p.setInitializer(il, qt, first_tok, res);
                return true;
            }

            const elem_il = try il.find(gpa, index);
            if (try p.setInitializerIfEqual(elem_il, array_ty.elem, first_tok, res) or
                try p.findScalarInitializer(
                    elem_il,
                    array_ty.elem,
                    res,
                    first_tok,
                    warned_excess,
                    index_list,
                    index_list_top + 1,
                ))
            {
                const new_index = index + 1;
                index_list.items[index_list_top] = new_index;
                index_list.items.len = index_list_top + 1;
                return new_index >= max_len;
            }

            return false;
        },
        .@"struct" => |struct_ty| {
            if (struct_ty.fields.len == 0) {
                try p.err(first_tok, .empty_aggregate_init_braces, .{});
                return true;
            }

            if (il.node != .null or index >= struct_ty.fields.len) {
                if (!warned_excess.*) try p.err(first_tok, .excess_struct_init, .{});
                warned_excess.* = true;
                return true;
            }

            const field = struct_ty.fields[@intCast(index)];
            const field_il = try il.find(gpa, index);
            if (try p.setInitializerIfEqual(field_il, field.qt, first_tok, res) or
                try p.findScalarInitializer(
                    field_il,
                    field.qt,
                    res,
                    first_tok,
                    warned_excess,
                    index_list,
                    index_list_top + 1,
                ))
            {
                const new_index = index + 1;
                index_list.items[index_list_top] = new_index;
                index_list.items.len = index_list_top + 1;
                return new_index >= struct_ty.fields.len;
            }

            return false;
        },
        .@"union" => |union_ty| {
            if (union_ty.fields.len == 0) {
                try p.err(first_tok, .empty_aggregate_init_braces, .{});
                return true;
            }

            if (il.node != .null or il.list.items.len > 1 or
                (il.list.items.len == 1 and il.list.items[0].index != index))
            {
                if (!warned_excess.*) try p.err(first_tok, .excess_union_init, .{});
                warned_excess.* = true;
                return true;
            }

            const field = union_ty.fields[@intCast(index)];
            const field_il = try il.find(gpa, index);
            if (try p.setInitializerIfEqual(field_il, field.qt, first_tok, res) or
                try p.findScalarInitializer(
                    field_il,
                    field.qt,
                    res,
                    first_tok,
                    warned_excess,
                    index_list,
                    index_list_top + 1,
                ))
            {
                const new_index = index + 1;
                index_list.items[index_list_top] = new_index;
                index_list.items.len = index_list_top + 1;
            }

            return true;
        },
        else => {
            try p.setInitializer(il, qt, first_tok, res);
            return true;
        },
    }
}

fn setInitializerIfEqual(p: *Parser, il: *InitList, init_qt: QualType, tok: TokenIndex, res: Result) !bool {
    if (!res.qt.eql(init_qt, p.comp)) return false;
    try p.setInitializer(il, init_qt, tok, res);
    return true;
}

const InitItem = struct { il: *InitList, qt: QualType };

fn findBracedInitializer(
    p: *Parser,
    il: *InitList,
    qt: QualType,
    first_tok: TokenIndex,
    index_list: *IndexList,
) Error!?InitItem {
    if (qt.isInvalid()) {
        if (il.node != .null) return .{ .il = il, .qt = qt };
        return null;
    }
    const gpa = p.comp.gpa;
    if (index_list.items.len == 0) try index_list.append(gpa, 0);
    const index = index_list.items[0];

    switch (qt.base(p.comp).type) {
        .complex => |complex_ty| {
            if (il.node != .null) return null;

            if (index < 2) {
                index_list.items[0] = index + 1;
                index_list.items.len = 1;
                return .{ .il = try il.find(gpa, index), .qt = complex_ty };
            }
        },
        .vector => |vector_ty| {
            if (il.node != .null) return null;

            if (index < vector_ty.len) {
                index_list.items[0] = index + 1;
                index_list.items.len = 1;
                return .{ .il = try il.find(gpa, index), .qt = vector_ty.elem };
            }
        },
        .array => |array_ty| {
            if (il.node != .null) return null;

            const max_len = switch (array_ty.len) {
                .fixed, .static => |len| len,
                else => std.math.maxInt(u64),
            };
            if (index < max_len) {
                index_list.items[0] = index + 1;
                index_list.items.len = 1;
                return .{ .il = try il.find(gpa, index), .qt = array_ty.elem };
            }
        },
        .@"struct" => |struct_ty| {
            if (il.node != .null) return null;

            if (index < struct_ty.fields.len) {
                index_list.items[0] = index + 1;
                index_list.items.len = 1;
                const field_qt = struct_ty.fields[@intCast(index)].qt;
                return .{ .il = try il.find(gpa, index), .qt = field_qt };
            }
        },
        .@"union" => |union_ty| {
            if (il.node != .null) return null;
            if (union_ty.fields.len == 0) return null;

            if (index < union_ty.fields.len) {
                index_list.items[0] = index + 1;
                index_list.items.len = 1;
                const field_qt = union_ty.fields[@intCast(index)].qt;
                return .{ .il = try il.find(gpa, index), .qt = field_qt };
            }
        },
        else => {
            try p.err(first_tok, .too_many_scalar_init_braces, .{});
            if (il.node == .null) return .{ .il = il, .qt = qt };
        },
    }
    return null;
}

fn coerceArrayInit(p: *Parser, item: Result, tok: TokenIndex, target: QualType) !bool {
    if (target.isInvalid()) return false;
    const target_array_ty = target.get(p.comp, .array) orelse return false;

    const is_str_lit = p.nodeIs(item.node, .string_literal_expr);
    const maybe_item_array_ty = item.qt.get(p.comp, .array);
    if (!is_str_lit and (!p.nodeIs(item.node, .compound_literal_expr) or maybe_item_array_ty == null)) {
        try p.err(tok, .array_init_str, .{});
        return true; // do not do further coercion
    }

    const target_elem = target_array_ty.elem;
    const item_elem = maybe_item_array_ty.?.elem;

    const target_int = target_elem.get(p.comp, .int) orelse .int; // not int; string compat checks below will fail by design
    const item_int = item_elem.get(p.comp, .int) orelse .int; // not int; string compat checks below will fail by design

    const compatible = target_elem.eql(item_elem, p.comp) or
        (is_str_lit and item_int == .char and (target_int == .uchar or target_int == .schar)) or
        (is_str_lit and item_int == .uchar and (target_int == .uchar or target_int == .schar or target_int == .char));
    if (!compatible) {
        try p.err(tok, .incompatible_array_init, .{ target, item.qt });
        return true; // do not do further coercion
    }

    if (target_array_ty.len == .fixed) {
        const target_len = target_array_ty.len.fixed;
        const item_len = switch (maybe_item_array_ty.?.len) {
            .fixed, .static => |len| len,
            else => unreachable,
        };

        if (is_str_lit) {
            // the null byte of a string can be dropped
            if (item_len - 1 > target_len) {
                try p.err(tok, .str_init_too_long, .{});
            }
        } else if (item_len > target_len) {
            try p.err(tok, .arr_init_too_long, .{ target, item.qt });
        }
    }
    return true;
}

fn coerceInit(p: *Parser, item: *Result, tok: TokenIndex, target: QualType) !void {
    if (target.isInvalid()) return;

    const node = item.node;
    if (target.isAuto()) {
        if (p.getNode(node, .member_access_expr) orelse p.getNode(node, .member_access_ptr_expr)) |access| {
            if (access.isBitFieldWidth(&p.tree) != null) try p.err(tok, .auto_type_from_bitfield, .{});
        }
        try item.lvalConversion(p);
        return;
    }

    try item.coerce(p, target, tok, .init);
    if (item.val.opt_ref == .none) runtime: {
        const diagnostic: Diagnostic = switch (p.init_context) {
            .runtime => break :runtime,
            .constexpr => .constexpr_requires_const,
            .static => break :runtime, // TODO: set this to .non_constant_initializer once we are capable of saving all valid values
        };
        p.init_context = .runtime; // Suppress further "non-constant initializer" errors
        try p.err(tok, diagnostic, .{});
    }
    if (target.@"const" or p.init_context == .constexpr) {
        return item.putValue(p);
    }
    return item.saveValue(p);
}

fn isStringInit(p: *Parser, init_qt: QualType, node: Node.Index) bool {
    const init_array_ty = init_qt.get(p.comp, .array) orelse return false;
    if (!init_array_ty.elem.is(p.comp, .int)) return false;
    return p.nodeIs(node, .string_literal_expr);
}

/// Convert InitList into an AST
fn convertInitList(p: *Parser, il: InitList, init_qt: QualType) Error!Node.Index {
    if (init_qt.isInvalid()) {
        return try p.addNode(.{ .default_init_expr = .{
            .last_tok = p.tok_i,
            .qt = init_qt,
        } });
    }

    if (il.node.unpack()) |some| return some;

    const gpa = p.comp.gpa;
    switch (init_qt.base(p.comp).type) {
        .complex => |complex_ty| {
            if (il.list.items.len == 0) {
                return p.addNode(.{ .default_init_expr = .{
                    .last_tok = p.tok_i - 1,
                    .qt = init_qt,
                } });
            }
            const first = try p.convertInitList(il.list.items[0].list, complex_ty);
            const second = if (il.list.items.len > 1)
                try p.convertInitList(il.list.items[1].list, complex_ty)
            else
                null;

            if (il.list.items.len == 2) {
                try p.err(il.tok, .complex_component_init, .{});
            }

            const node = try p.addNode(.{ .array_init_expr = .{
                .container_qt = init_qt,
                .items = if (second) |some|
                    &.{ first, some }
                else
                    &.{first},
                .l_brace_tok = il.tok,
            } });
            if (!complex_ty.isFloat(p.comp)) return node;

            const first_node = il.list.items[0].list.node.unpack() orelse return node;
            const second_node = if (il.list.items.len > 1) il.list.items[1].list.node else .null;

            const first_val = p.tree.value_map.get(first_node) orelse return node;
            const second_val = if (second_node.unpack()) |some| p.tree.value_map.get(some) orelse return node else Value.zero;
            const complex_val = try Value.intern(p.comp, switch (complex_ty.bitSizeof(p.comp)) {
                32 => .{ .complex = .{ .cf32 = .{ first_val.toFloat(f32, p.comp), second_val.toFloat(f32, p.comp) } } },
                64 => .{ .complex = .{ .cf64 = .{ first_val.toFloat(f64, p.comp), second_val.toFloat(f64, p.comp) } } },
                80 => .{ .complex = .{ .cf80 = .{ first_val.toFloat(f80, p.comp), second_val.toFloat(f80, p.comp) } } },
                128 => .{ .complex = .{ .cf128 = .{ first_val.toFloat(f128, p.comp), second_val.toFloat(f128, p.comp) } } },
                else => unreachable,
            });
            try p.tree.value_map.put(gpa, node, complex_val);
            return node;
        },
        .vector => |vector_ty| {
            const list_buf_top = p.list_buf.items.len;
            defer p.list_buf.items.len = list_buf_top;

            const elem_ty = init_qt.childType(p.comp);

            const max_len = vector_ty.len;
            var start: u64 = 0;
            for (il.list.items) |*init| {
                if (init.index > start) {
                    const elem = try p.addNode(.{
                        .array_filler_expr = .{
                            .last_tok = p.tok_i - 1,
                            .count = init.index - start,
                            .qt = elem_ty,
                        },
                    });
                    try p.list_buf.append(gpa, elem);
                }
                start = init.index + 1;

                const elem = try p.convertInitList(init.list, elem_ty);
                try p.list_buf.append(gpa, elem);
            }

            if (start < max_len) {
                const elem = try p.addNode(.{
                    .array_filler_expr = .{
                        .last_tok = p.tok_i - 1,
                        .count = max_len - start,
                        .qt = elem_ty,
                    },
                });
                try p.list_buf.append(gpa, elem);
            }

            return p.addNode(.{ .array_init_expr = .{
                .l_brace_tok = il.tok,
                .container_qt = init_qt,
                .items = p.list_buf.items[list_buf_top..],
            } });
        },
        .array => |array_ty| {
            const list_buf_top = p.list_buf.items.len;
            defer p.list_buf.items.len = list_buf_top;

            const elem_ty = init_qt.childType(p.comp);

            const max_len = switch (array_ty.len) {
                .fixed, .static => |len| len,
                // vla invalid, reported earlier
                .variable => return try p.addNode(.{ .default_init_expr = .{
                    .last_tok = p.tok_i,
                    .qt = init_qt,
                } }),
                else => std.math.maxInt(u64),
            };
            var start: u64 = 0;
            for (il.list.items) |*init| {
                if (init.index > start) {
                    const elem = try p.addNode(.{
                        .array_filler_expr = .{
                            .last_tok = p.tok_i - 1,
                            .count = init.index - start,
                            .qt = elem_ty,
                        },
                    });
                    try p.list_buf.append(gpa, elem);
                }
                start = init.index + 1;

                const elem = try p.convertInitList(init.list, elem_ty);
                try p.list_buf.append(gpa, elem);
            }

            const max_elems = p.comp.maxArrayBytes() / (@max(1, elem_ty.sizeofOrNull(p.comp) orelse 1));
            if (start > max_elems) {
                try p.err(il.tok, .array_too_large, .{});
                start = max_elems;
            }

            var arr_init_qt = init_qt;
            if (array_ty.len == .incomplete) {
                arr_init_qt = try p.comp.type_store.put(gpa, .{ .array = .{
                    .elem = array_ty.elem,
                    .len = .{ .fixed = start },
                } });
            } else if (start < max_len) {
                const elem = try p.addNode(.{
                    .array_filler_expr = .{
                        .last_tok = p.tok_i - 1,
                        .count = max_len - start,
                        .qt = elem_ty,
                    },
                });
                try p.list_buf.append(gpa, elem);
            }

            return p.addNode(.{ .array_init_expr = .{
                .l_brace_tok = il.tok,
                .container_qt = arr_init_qt,
                .items = p.list_buf.items[list_buf_top..],
            } });
        },
        .@"struct" => |struct_ty| {
            assert(struct_ty.layout != null);
            const list_buf_top = p.list_buf.items.len;
            defer p.list_buf.items.len = list_buf_top;

            var init_index: usize = 0;
            for (struct_ty.fields, 0..) |field, i| {
                if (init_index < il.list.items.len and il.list.items[init_index].index == i) {
                    const item = try p.convertInitList(il.list.items[init_index].list, field.qt);
                    try p.list_buf.append(gpa, item);
                    init_index += 1;
                } else {
                    const item = try p.addNode(.{
                        .default_init_expr = .{
                            .last_tok = il.tok,
                            .qt = field.qt,
                        },
                    });
                    try p.list_buf.append(gpa, item);
                }
            }

            return p.addNode(.{ .struct_init_expr = .{
                .l_brace_tok = il.tok,
                .container_qt = init_qt,
                .items = p.list_buf.items[list_buf_top..],
            } });
        },
        .@"union" => |union_ty| {
            const init_node, const index = if (union_ty.fields.len == 0)
                // do nothing for empty unions
                .{ null, 0 }
            else if (il.list.items.len == 0)
                .{ try p.addNode(.{ .default_init_expr = .{
                    .last_tok = p.tok_i - 1,
                    .qt = init_qt,
                } }), 0 }
            else blk: {
                const init = il.list.items[0];
                const index: u32 = @truncate(init.index);
                const field_qt = union_ty.fields[index].qt;

                break :blk .{ try p.convertInitList(init.list, field_qt), index };
            };
            return p.addNode(.{ .union_init_expr = .{
                .field_index = index,
                .initializer = init_node,
                .l_brace_tok = il.tok,
                .union_qt = init_qt,
            } });
        },
        // initializer target is invalid, reported earlier
        else => return try p.addNode(.{ .default_init_expr = .{
            .last_tok = p.tok_i,
            .qt = init_qt,
        } }),
    }
}

fn msvcAsmStmt(p: *Parser) Error!?Node.Index {
    return p.todo("MSVC assembly statements");
}

/// asmOperand : ('[' IDENTIFIER ']')? asmStr '(' expr ')'
fn asmOperand(p: *Parser, kind: enum { output, input }) Error!Tree.Node.AsmStmt.Operand {
    const name = if (p.eatToken(.l_bracket)) |l_bracket| name: {
        const ident = (try p.eatIdentifier()) orelse {
            try p.err(p.tok_i, .expected_identifier, .{});
            return error.ParsingFailed;
        };
        try p.expectClosing(l_bracket, .r_bracket);
        break :name ident;
    } else 0;

    const constraint = try p.asmStr();

    const l_paren = try p.expectToken(.l_paren);
    var res = try p.expectWithClosing(expr, .r_paren);
    try p.expectClosing(l_paren, .r_paren);
    if (kind == .output and !p.tree.isLval(res.node)) {
        try p.err(l_paren + 1, .invalid_asm_output, .{});
    } else if (kind == .input) {
        try res.lvalConversion(p);
    }
    return .{
        .name = name,
        .constraint = constraint.node,
        .expr = res.node,
    };
}

/// gnuAsmStmt
///  : asmStr
///  | asmStr ':' asmOperand*
///  | asmStr ':' asmOperand* ':' asmOperand*
///  | asmStr ':' asmOperand* ':' asmOperand* : asmStr? (',' asmStr)*
///  | asmStr ':' asmOperand* ':' asmOperand* : asmStr? (',' asmStr)* : IDENTIFIER (',' IDENTIFIER)*
fn gnuAsmStmt(p: *Parser, quals: Tree.GNUAssemblyQualifiers, asm_tok: TokenIndex, l_paren: TokenIndex) Error!Node.Index {
    const gpa = p.comp.gpa;
    const asm_str = try p.asmStr();
    try p.checkAsmStr(asm_str.val, l_paren);

    if (p.tok_ids[p.tok_i] == .r_paren) {
        if (quals.goto) try p.errExpectedToken(.r_paren);

        return try p.addNode(.{
            .asm_stmt = .{
                .asm_tok = asm_tok,
                .asm_str = asm_str.node,
                .outputs = &.{},
                .inputs = &.{},
                .clobbers = &.{},
                .labels = &.{},
                .quals = quals,
            },
        });
    }

    const expected_items = 8; // arbitrarily chosen, most assembly will have fewer than 8 inputs/outputs/constraints/names
    const bytes_needed = expected_items * @sizeOf(Tree.Node.AsmStmt.Operand) + expected_items * 2 * @sizeOf(Node.Index);

    var bfa_buf: [bytes_needed]u8 = undefined;
    var bfa: std.heap.BufferFirstAllocator = .init(&bfa_buf, gpa);
    const allocator = bfa.allocator();

    var operands: std.ArrayList(Tree.Node.AsmStmt.Operand) = .empty;
    defer operands.deinit(allocator);
    operands.ensureUnusedCapacity(allocator, expected_items) catch unreachable; //stack allocation already succeeded
    var clobbers: NodeList = .empty;
    defer clobbers.deinit(allocator);
    clobbers.ensureUnusedCapacity(allocator, expected_items) catch unreachable; //stack allocation already succeeded
    var labels: NodeList = .empty;
    defer labels.deinit(allocator);
    labels.ensureUnusedCapacity(allocator, expected_items) catch unreachable; //stack allocation already succeeded

    // Outputs
    var ate_extra_colon = false;
    if (p.eatToken(.colon) orelse p.eatToken(.colon_colon)) |tok_i| {
        ate_extra_colon = p.tok_ids[tok_i] == .colon_colon;
        if (!ate_extra_colon) {
            if (p.tok_ids[p.tok_i].isStringLiteral() or p.tok_ids[p.tok_i] == .l_bracket) {
                while (true) {
                    const operand = try p.asmOperand(.output);
                    try operands.append(allocator, operand);
                    if (p.eatToken(.comma) == null) break;
                }
            }
        }
    }
    const num_outputs = operands.items.len;

    // Inputs
    if (ate_extra_colon or p.tok_ids[p.tok_i] == .colon or p.tok_ids[p.tok_i] == .colon_colon) {
        if (ate_extra_colon) {
            ate_extra_colon = false;
        } else {
            ate_extra_colon = p.tok_ids[p.tok_i] == .colon_colon;
            p.tok_i += 1;
        }
        if (!ate_extra_colon) {
            if (p.tok_ids[p.tok_i].isStringLiteral() or p.tok_ids[p.tok_i] == .l_bracket) {
                while (true) {
                    const operand = try p.asmOperand(.input);
                    try operands.append(allocator, operand);
                    if (p.eatToken(.comma) == null) break;
                }
            }
        }
    }

    // Clobbers
    if (ate_extra_colon or p.tok_ids[p.tok_i] == .colon or p.tok_ids[p.tok_i] == .colon_colon) {
        if (ate_extra_colon) {
            ate_extra_colon = false;
        } else {
            ate_extra_colon = p.tok_ids[p.tok_i] == .colon_colon;
            p.tok_i += 1;
        }
        if (!ate_extra_colon and p.tok_ids[p.tok_i].isStringLiteral()) {
            while (true) {
                const clobber = try p.asmStr();
                try clobbers.append(allocator, clobber.node);
                if (p.eatToken(.comma) == null) break;
            }
        }
    }

    if (!quals.goto and (p.tok_ids[p.tok_i] != .r_paren or ate_extra_colon)) {
        try p.errExpectedToken(.r_paren);
        return error.ParsingFailed;
    }

    // Goto labels
    if (ate_extra_colon or p.tok_ids[p.tok_i] == .colon) {
        if (!ate_extra_colon) {
            p.tok_i += 1;
        }
        while (true) {
            const ident = (try p.eatIdentifier()) orelse {
                try p.err(p.tok_i, .expected_identifier, .{});
                return error.ParsingFailed;
            };
            const ident_str = p.tokSlice(ident);
            _ = p.findLabel(ident_str) orelse
                try p.labels.append(gpa, .{ .unresolved_goto = ident });

            const label_addr_node = try p.addNode(.{
                .addr_of_label = .{
                    .label_tok = ident,
                    .qt = .void_pointer,
                },
            });
            try labels.append(allocator, label_addr_node);

            if (p.eatToken(.comma) == null) break;
        }
    } else if (quals.goto) {
        try p.errExpectedToken(.colon);
    }

    // TODO: validate
    return p.addNode(.{
        .asm_stmt = .{
            .asm_tok = asm_tok,
            .asm_str = asm_str.node,
            .outputs = operands.items[0..num_outputs],
            .inputs = operands.items[num_outputs..],
            .clobbers = clobbers.items,
            .labels = labels.items,
            .quals = quals,
        },
    });
}

fn checkAsmStr(p: *Parser, asm_str: Value, tok: TokenIndex) !void {
    if (!p.comp.langopts.gnu_asm) {
        const str = p.comp.interner.get(asm_str.ref()).bytes;
        if (str.len > 1) {
            // Empty string (just a NUL byte) is ok because it does not emit any assembly
            try p.err(tok, .gnu_asm_disabled, .{});
        }
    }
}

/// assembly
///  : keyword_asm asmQual* '(' asmStr ')'
///  | keyword_asm asmQual* '(' gnuAsmStmt ')'
///  | keyword_asm msvcAsmStmt
fn assembly(p: *Parser, kind: enum { global, decl_label, stmt }) Error!?Node.Index {
    const asm_tok = p.tok_i;
    switch (p.tok_ids[p.tok_i]) {
        .keyword_asm => {
            try p.err(p.tok_i, .extension_token_used, .{});
            p.tok_i += 1;
        },
        .keyword_asm1, .keyword_asm2 => p.tok_i += 1,
        else => return null,
    }

    if (!p.tok_ids[p.tok_i].canOpenGCCAsmStmt()) {
        return p.msvcAsmStmt();
    }

    var quals: Tree.GNUAssemblyQualifiers = .{};
    while (true) : (p.tok_i += 1) switch (p.tok_ids[p.tok_i]) {
        .keyword_volatile, .keyword_volatile1, .keyword_volatile2 => {
            if (kind != .stmt) try p.err(p.tok_i, .meaningless_asm_qual, .{"volatile"});
            if (quals.@"volatile") try p.err(p.tok_i, .duplicate_asm_qual, .{"volatile"});
            quals.@"volatile" = true;
        },
        .keyword_inline, .keyword_inline1, .keyword_inline2 => {
            if (kind != .stmt) try p.err(p.tok_i, .meaningless_asm_qual, .{"inline"});
            if (quals.@"inline") try p.err(p.tok_i, .duplicate_asm_qual, .{"inline"});
            quals.@"inline" = true;
        },
        .keyword_goto => {
            if (kind != .stmt) try p.err(p.tok_i, .meaningless_asm_qual, .{"goto"});
            if (quals.goto) try p.err(p.tok_i, .duplicate_asm_qual, .{"goto"});
            quals.goto = true;
        },
        else => break,
    };

    const l_paren = try p.expectToken(.l_paren);
    const res = switch (kind) {
        .decl_label => blk: {
            const asm_str = try p.asmStr();

            try p.wip_attrs.addKeyword(p, asm_tok, &.{asm_str});
            break :blk asm_str.node;
        },
        .global => blk: {
            const asm_str = try p.asmStr();
            try p.checkAsmStr(asm_str.val, l_paren);
            break :blk try p.addNode(.{
                .global_asm = .{
                    .asm_tok = asm_tok,
                    .asm_str = asm_str.node,
                },
            });
        },
        .stmt => try p.gnuAsmStmt(quals, asm_tok, l_paren),
    };
    try p.expectClosing(l_paren, .r_paren);

    if (kind != .decl_label) _ = try p.expectToken(.semicolon);
    return res;
}

/// Same as stringLiteral but errors on unicode and wide string literals
fn asmStr(p: *Parser) Error!Result {
    var i = p.tok_i;
    while (true) : (i += 1) switch (p.tok_ids[i]) {
        .string_literal, .unterminated_string_literal => {},
        .string_literal_utf_16, .string_literal_utf_8, .string_literal_utf_32 => {
            try p.err(p.tok_i, .invalid_asm_str, .{"unicode"});
            return error.ParsingFailed;
        },
        .string_literal_wide => {
            try p.err(p.tok_i, .invalid_asm_str, .{"wide"});
            return error.ParsingFailed;
        },
        else => {
            if (i == p.tok_i) {
                try p.err(p.tok_i, .expected_str_literal_in, .{"asm"});
                return error.ParsingFailed;
            }
            break;
        },
    };
    return p.stringLiteral();
}

// ====== statements ======

/// stmt
///  : labeledStmt
///  | compoundStmt
///  | keyword_if '(' selectionHeader ')' stmt (keyword_else stmt)?
///  | keyword_switch '(' selectionHeader ')' stmt
///  | keyword_while '(' expr ')' stmt
///  | keyword_do stmt while '(' expr ')' ';'
///  | keyword_for '(' (decl | expr? ';') expr? ';' expr? ')' stmt
///  | keyword_goto (IDENTIFIER | ('*' expr)) ';'
///  | keyword_continue ';'
///  | keyword_break ';'
///  | keyword_return expr? ';'
///  | assembly ';'
///  | expr? ';'
fn stmt(p: *Parser, check_unused: bool) Error!Node.Index {
    const bare_stmt = blk: {
        const attr_state = p.wip_attrs.state(true);
        defer p.wip_attrs.restore(attr_state);

        try p.attributeSpecifier();

        break :blk try p.attributedStmt(check_unused);
    };
    try p.wip_attrs.applyStmtAttrs(p, bare_stmt);
    return bare_stmt;
}

fn attributedStmt(p: *Parser, check_unused: bool) Error!Node.Index {
    if (try p.labeledStmt()) |some| return some;
    if (try p.compoundStmt(false, null)) |some| return some;
    const gpa = p.comp.gpa;
    if (p.eatToken(.keyword_if)) |kw_if| {
        const l_paren = try p.expectToken(.l_paren);
        try p.syms.pushScope(p);
        defer p.syms.popScope();
        const opt_init, const cond, _ = try p.selectionHeader(.scalar);
        try p.expectClosing(l_paren, .r_paren);

        const then_body = try p.stmt(true);
        const else_body = if (p.eatToken(.keyword_else)) |_| try p.stmt(true) else null;

        if (p.nodeIs(then_body, .null_stmt) and else_body == null) {
            const semicolon_tok = then_body.get(&p.tree).null_stmt.semicolon_or_r_brace_tok;
            const locs = p.pp.tokens.items(.loc);
            const if_loc = locs[kw_if];
            const semicolon_loc = locs[semicolon_tok];
            if (if_loc.line == semicolon_loc.line) {
                try p.err(semicolon_tok, .empty_if_body, .{});
                try p.err(semicolon_tok, .empty_if_body_note, .{});
            }
        }

        return p.addNode(.{
            .if_stmt = .{
                .if_tok = kw_if,
                .init = opt_init,
                .cond = cond,
                .then_body = then_body,
                .else_body = else_body,
            },
        });
    }
    if (p.eatToken(.keyword_switch)) |kw_switch| {
        const l_paren = try p.expectToken(.l_paren);
        try p.syms.pushScope(p);
        defer p.syms.popScope();
        const opt_init, const cond, const unpromoted_qt = try p.selectionHeader(.int);
        try p.expectClosing(l_paren, .r_paren);

        const old_switch = p.@"switch";
        var @"switch": Switch = .{
            .qt = cond.qt(&p.tree),
            .unpromoted_qt = unpromoted_qt,
            .comp = p.comp,
        };
        p.@"switch" = &@"switch";
        defer {
            @"switch".ranges.deinit(gpa);
            p.@"switch" = old_switch;
        }

        const body = try p.stmt(true);

        return p.addNode(.{ .switch_stmt = .{
            .switch_tok = kw_switch,
            .init = opt_init,
            .cond = cond,
            .body = body,
        } });
    }
    if (p.eatToken(.keyword_while)) |kw_while| {
        const l_paren = try p.expectToken(.l_paren);

        const cond_tok = p.tok_i;
        var cond = try p.expect(expr);
        try cond.lvalConversion(p);
        try cond.usualUnaryConversion(p, cond_tok);
        if (!cond.qt.isInvalid() and cond.qt.scalarKind(p.comp) == .none)
            try p.err(l_paren + 1, .non_scalar_cond, .{cond.qt});
        try cond.saveValue(p);

        try p.expectClosing(l_paren, .r_paren);

        const body = body: {
            const old_loop = p.in_loop;
            p.in_loop = true;
            defer p.in_loop = old_loop;
            break :body try p.stmt(true);
        };

        return p.addNode(.{ .while_stmt = .{
            .while_tok = kw_while,
            .cond = cond.node,
            .body = body,
        } });
    }
    if (p.eatToken(.keyword_do)) |kw_do| {
        const body = body: {
            const old_loop = p.in_loop;
            p.in_loop = true;
            defer p.in_loop = old_loop;
            break :body try p.stmt(true);
        };

        _ = try p.expectToken(.keyword_while);
        const l_paren = try p.expectToken(.l_paren);

        const cond_tok = p.tok_i;
        var cond = try p.expect(expr);
        try cond.lvalConversion(p);
        try cond.usualUnaryConversion(p, cond_tok);

        if (!cond.qt.isInvalid() and cond.qt.scalarKind(p.comp) == .none)
            try p.err(l_paren + 1, .non_scalar_cond, .{cond.qt});
        try cond.saveValue(p);
        try p.expectClosing(l_paren, .r_paren);

        _ = try p.expectToken(.semicolon);

        return p.addNode(.{ .do_while_stmt = .{
            .do_tok = kw_do,
            .cond = cond.node,
            .body = body,
        } });
    }
    if (p.eatToken(.keyword_for)) |kw_for| {
        try p.syms.pushScope(p);
        defer p.syms.popScope();
        const decl_buf_top = p.decl_buf.items.len;
        defer p.decl_buf.items.len = decl_buf_top;

        const l_paren = try p.expectToken(.l_paren);

        // for (init
        var prev_errors = p.diagnostics.errors;
        const init = init: {
            if (try p.declStmt()) |decl_stmt| break :init decl_stmt;
            const opt_init = try p.expr();
            _ = try p.expectToken(.semicolon);
            var init = opt_init orelse break :init null;

            try init.saveValue(p);
            try p.diagnoseUnusedValue(init.node, prev_errors);
            break :init init.node;
        };

        // for (init; cond
        const cond = cond: {
            const cond_tok = p.tok_i;
            var cond = (try p.expr()) orelse break :cond null;

            try cond.lvalConversion(p);
            try cond.usualUnaryConversion(p, cond_tok);
            if (!cond.qt.isInvalid() and cond.qt.scalarKind(p.comp) == .none)
                try p.err(l_paren + 1, .non_scalar_cond, .{cond.qt});
            try cond.saveValue(p);
            break :cond cond.node;
        };
        _ = try p.expectToken(.semicolon);

        // for (init; cond; incr
        prev_errors = p.diagnostics.errors;
        const incr = incr: {
            var incr = (try p.expr()) orelse break :incr null;

            try p.diagnoseUnusedValue(incr.node, prev_errors);
            try incr.saveValue(p);
            break :incr incr.node;
        };
        try p.expectClosing(l_paren, .r_paren);

        const body = body: {
            const old_loop = p.in_loop;
            p.in_loop = true;
            defer p.in_loop = old_loop;
            break :body try p.stmt(true);
        };

        return p.addNode(.{ .for_stmt = .{
            .for_tok = kw_for,
            .init = init,
            .cond = cond,
            .incr = incr,
            .body = body,
        } });
    }
    if (p.eatToken(.keyword_goto)) |goto_tok| {
        if (p.eatToken(.asterisk)) |_| {
            const expr_tok = p.tok_i;
            var goto_expr = try p.expect(expr);
            try goto_expr.lvalConversion(p);
            p.computed_goto_tok = p.computed_goto_tok orelse goto_tok;

            if (!goto_expr.qt.isInvalid() and !goto_expr.qt.isPointer(p.comp)) {
                const result_qt = try p.comp.type_store.put(gpa, .{ .pointer = .{
                    .child = .{ .@"const" = true, ._index = .void },
                } });
                if (!goto_expr.qt.isRealInt(p.comp)) {
                    try p.err(expr_tok, .incompatible_arg, .{ goto_expr.qt, result_qt });
                    return error.ParsingFailed;
                }
                if (goto_expr.val.isZero(p.comp)) {
                    try goto_expr.nullToPointer(p, result_qt);
                } else {
                    try p.err(expr_tok, .implicit_int_to_ptr, .{ goto_expr.qt, result_qt });
                    try goto_expr.castToPointer(p, result_qt);
                }
            }

            return p.addNode(.{ .computed_goto_stmt = .{ .goto_tok = goto_tok, .expr = goto_expr.node } });
        }
        const name_tok = try p.expectIdentifier();
        const str = p.tokSlice(name_tok);
        if (p.findLabel(str) == null) {
            try p.labels.append(gpa, .{ .unresolved_goto = name_tok });
        }
        _ = try p.expectToken(.semicolon);
        return p.addNode(.{ .goto_stmt = .{ .label_tok = name_tok } });
    }
    if (p.eatToken(.keyword_continue)) |cont| {
        const opt_label = try p.eatIdentifier();
        if (opt_label) |label| {
            const c2y = p.comp.langopts.standard.atLeast(.c2y);
            try p.err(label, if (c2y) .c2y_named_break else .pre_c2y_named_break, .{"continue"});
            try p.labels.append(gpa, .{ .named_break = label });
        } else if (!p.in_loop) try p.err(cont, .continue_not_in_loop, .{});
        _ = try p.expectToken(.semicolon);
        return p.addNode(.{ .continue_stmt = .{ .continue_tok = cont, .label = opt_label } });
    }
    if (p.eatToken(.keyword_break)) |br| {
        const opt_label = try p.eatIdentifier();
        if (opt_label) |label| {
            const c2y = p.comp.langopts.standard.atLeast(.c2y);
            try p.err(label, if (c2y) .c2y_named_break else .pre_c2y_named_break, .{"break"});
            try p.labels.append(gpa, .{ .named_break = label });
        } else if (!p.in_loop and p.@"switch" == null) try p.err(br, .break_not_in_loop_or_switch, .{});
        _ = try p.expectToken(.semicolon);
        return p.addNode(.{ .break_stmt = .{ .break_tok = br, .label = opt_label } });
    }
    if (try p.returnStmt()) |some| return some;
    if (try p.assembly(.stmt)) |some| return some;

    const prev_errors = p.diagnostics.errors;
    if (try p.expr()) |res| {
        var some = res;
        _ = try p.expectToken(.semicolon);
        if (check_unused) try p.diagnoseUnusedValue(some.node, prev_errors);
        try some.lvalConversion(p);
        try some.putValue(p);
        return some.node;
    }

    if (p.eatToken(.semicolon)) |semicolon| {
        return p.addNode(.{ .null_stmt = .{
            .semicolon_or_r_brace_tok = semicolon,
        } });
    }

    try p.err(p.tok_i, .expected_stmt, .{});
    return error.ParsingFailed;
}

fn declStmt(p: *Parser) Error!?Node.Index {
    const decl_buf_top = p.decl_buf.items.len;
    defer p.decl_buf.items.len = decl_buf_top;
    const first = p.tok_i;
    if (try p.decl(.full)) {
        return try p.addNode(.{ .decl_stmt = .{
            .decls = p.decl_buf.items[decl_buf_top..],
            .first_tok = first,
        } });
    }
    return null;
}

/// selectionHeader:
/// : expr
/// | decl expr
/// | decl = initializer
fn selectionHeader(p: *Parser, kind: enum { scalar, int }) Error!struct { ?Node.Index, Node.Index, QualType } {
    const decl_buf_top = p.decl_buf.items.len;
    defer p.decl_buf.items.len = decl_buf_top;
    const first = p.tok_i;

    const opt_init = if (try p.decl(.simple))
        try p.addNode(.{ .decl_stmt = .{
            .decls = p.decl_buf.items[decl_buf_top..],
            .first_tok = first,
        } })
    else
        null;

    const expect_expr = if (opt_init) |init| blk: {
        const c2y = p.comp.langopts.standard.atLeast(.c2y);
        try p.err(init.tok(&p.tree), if (c2y) .pre_c2y_selection_header else .c2y_selection_header, .{
            switch (kind) {
                .scalar => "if",
                .int => "switch",
            },
        });
        const semicolon = p.eatToken(.semicolon) != null;
        if (!semicolon and p.tok_ids[p.tok_i] != .r_paren)
            try p.errExpectedToken(.semicolon);
        break :blk semicolon;
    } else true;
    var opt_cond = try p.expr();
    if (expect_expr) _ = try p.expectResult(opt_cond);

    const cond, const unpromoted_qt = if (opt_cond) |*cond| cond: {
        const cond_tok = cond.node.tok(&p.tree);
        try cond.lvalConversion(p);
        const unpromoted_qt = cond.qt;
        try cond.usualUnaryConversion(p, cond_tok);
        if (!cond.qt.isInvalid()) switch (kind) {
            .scalar => if (cond.qt.scalarKind(p.comp) == .none) try p.err(cond_tok, .non_scalar_cond, .{cond.qt}),
            .int => if (!cond.qt.isRealInt(p.comp)) try p.err(cond_tok, .non_int_cond, .{cond.qt}),
        };

        try cond.saveValue(p);
        break :cond .{ cond.node, unpromoted_qt };
    } else cond: {
        const init = opt_init.?;
        const decl_stmt = init.get(&p.tree).decl_stmt;
        const qt = decl_stmt.decls[0].qt(&p.tree);
        const decl_tok = decl_stmt.decls[0].tok(&p.tree);
        const decl_node = decl_stmt.decls[0].get(&p.tree);
        if (decl_stmt.decls.len > 1) {
            try p.err(init.tok(&p.tree), .multiple_cond_decl, .{});
        } else if (decl_node != .variable) {
            try p.err(decl_tok, .cond_decl_variable, .{});
        } else if (decl_node.variable.initializer == null) {
            try p.err(decl_tok, .cond_decl_initializer, .{});
        } else if (!qt.isInvalid()) switch (kind) {
            .scalar => if (qt.scalarKind(p.comp) == .none) try p.err(decl_tok, .non_scalar_cond_decl, .{qt}),
            .int => if (!qt.isRealInt(p.comp)) try p.err(decl_tok, .non_int_cond_decl, .{qt}),
        };

        var res: Result = .{
            .qt = qt,
            .node = try p.addNode(.{ .decl_ref_expr = .{
                .decl = decl_stmt.decls[0],
                .name_tok = decl_tok,
                .qt = qt,
            } }),
        };
        try res.valueConversion(p);
        const unpromoted_qt = res.qt;
        if (kind == .int) try res.usualUnaryConversion(p, decl_tok);
        break :cond .{ res.node, unpromoted_qt };
    };

    return .{ opt_init, cond, unpromoted_qt };
}

/// labeledStmt
/// : IDENTIFIER ':' stmt
/// | keyword_case integerConstExpr ':' stmt
/// | keyword_default ':' stmt
fn labeledStmt(p: *Parser) Error!?Node.Index {
    if ((p.tok_ids[p.tok_i] == .identifier or p.tok_ids[p.tok_i] == .extended_identifier) and p.tok_ids[p.tok_i + 1] == .colon) {
        const name_tok = try p.expectIdentifier();
        const str = p.tokSlice(name_tok);
        p.tok_i += 1; // colon

        var node: Tree.Node = .{ .labeled_stmt = .{
            .body = undefined,
            .label_tok = name_tok,
        } };
        const labeled_stmt = try p.addNode(node);

        // Any gnu attributes between the label and the body statement apply to
        // this labeled statement rather than that body statement.
        const attr_tok = p.tok_i;
        {
            const attr_state = p.wip_attrs.state(true);
            defer p.wip_attrs.restore(attr_state);

            while (try p.gnuAttribute()) {}
            try p.wip_attrs.applyStmtAttrs(p, labeled_stmt);
        }
        const applied_any = p.wip_attrs.applied.items.len != 0;

        if (p.findLabel(str)) |some| {
            try p.err(name_tok, .duplicate_label, .{str});
            try p.err(some, .previous_label, .{str});
        } else {
            p.label_count += 1;
            try p.labels.append(p.comp.gpa, .{ .label = labeled_stmt });
            var i: usize = 0;
            var any_unresolved = false;
            while (i < p.labels.items.len) {
                if (p.labels.items[i] == .unresolved_goto and
                    mem.eql(u8, p.tokSlice(p.labels.items[i].unresolved_goto), str))
                {
                    any_unresolved = true;
                    _ = p.labels.swapRemove(i);
                } else i += 1;
            }
            if (!any_unresolved) try p.addMaybeUnusued(labeled_stmt);
        }

        node.labeled_stmt.body = try p.labelableStmt();
        try p.tree.setNode(node, @backingInt(labeled_stmt));

        {
            const body_node = node.labeled_stmt.body.get(&p.tree);
            const enclosing = switch (body_node) {
                .switch_stmt, .for_stmt, .while_stmt, .do_while_stmt => true,
                else => false,
            };
            var i: u32 = 0;
            for (p.labels.items) |label| switch (label) {
                .label, .unresolved_goto => {
                    p.labels.items[i] = label;
                    i += 1;
                },
                .named_break => |tok| {
                    if (!mem.eql(u8, p.tokSlice(tok), str) or !enclosing) {
                        try p.err(tok, .named_break_not_enclosing, .{p.tokSlice(tok - 1)});
                    } else if (p.tok_ids[tok - 1] == .keyword_continue and body_node == .switch_stmt) {
                        try p.err(tok, .named_continue_switch, .{});
                    }
                },
            };
            p.labels.items.len = i;
        }

        if (applied_any and node.labeled_stmt.body.get(&p.tree) == .decl_stmt) {
            try p.err(attr_tok, .gnu_label_attr, .{});
        }

        return labeled_stmt;
    } else if (p.eatToken(.keyword_case)) |case| {
        var first_item = try p.integerConstExpr(.gnu_folding_extension);
        const ellipsis = p.tok_i;
        var second_item = if (p.eatToken(.ellipsis) != null) blk: {
            const c2y = p.comp.langopts.standard.atLeast(.c2y);
            try p.err(ellipsis, if (c2y) .pre_c2y_switch_range else .c2y_switch_range, .{});
            break :blk try p.integerConstExpr(.gnu_folding_extension);
        } else null;
        _ = try p.expectToken(.colon);

        if (p.@"switch") |@"switch"| check: {
            if (@"switch".qt.hasIncompleteSize(p.comp)) break :check; // error already reported for incomplete size

            // Coerce to switch condition type
            try @"switch".coerceCase(p, &first_item, case + 1);
            try first_item.putValue(p);
            if (second_item) |*item| {
                try @"switch".coerceCase(p, item, ellipsis + 1);
                try item.putValue(p);
            }

            const first = first_item.val;
            const last = if (second_item) |second| second.val else first;
            if (first.opt_ref == .none) {
                try p.err(case + 1, .case_val_unavailable, .{});
                break :check;
            } else if (last.opt_ref == .none) {
                try p.err(ellipsis + 1, .case_val_unavailable, .{});
                break :check;
            } else if (last.compare(.lt, first, p.comp)) {
                try p.err(case + 1, .empty_case_range, .{});
                break :check;
            }

            // TODO cast to target type
            const prev = (try @"switch".add(first, last, case + 1)) orelse break :check;

            // TODO check which value was already handled
            try p.err(case + 1, .duplicate_switch_case, .{first_item});
            try p.err(prev.tok, .previous_case, .{});
        } else {
            try p.err(case, .case_not_in_switch, .{"case"});
        }

        return try p.addNode(.{ .case_stmt = .{
            .case_tok = case,
            .start = first_item.node,
            .end = if (second_item) |some| some.node else null,
            .body = try p.labelableStmt(),
        } });
    } else if (p.eatToken(.keyword_default)) |default| {
        _ = try p.expectToken(.colon);
        const node = try p.addNode(.{ .default_stmt = .{
            .default_tok = default,
            .body = try p.labelableStmt(),
        } });

        const @"switch" = p.@"switch" orelse {
            try p.err(default, .case_not_in_switch, .{"default"});
            return node;
        };
        if (@"switch".default) |previous| {
            try p.err(default, .multiple_default, .{});
            try p.err(previous, .previous_case, .{});
        } else {
            @"switch".default = default;
        }
        return node;
    } else return null;
}

fn labelableStmt(p: *Parser) Error!Node.Index {
    if (p.tok_ids[p.tok_i] == .r_brace) {
        try p.err(p.tok_i, .label_compound_end, .{});
        return p.addNode(.{ .null_stmt = .{
            .semicolon_or_r_brace_tok = p.tok_i,
        } });
    }
    const start = p.tok_i;
    if (try p.declStmt()) |decl_stmt| {
        try p.err(start, .label_decl, .{});
        return decl_stmt;
    }
    return p.stmt(true);
}

/// compoundStmt : '{' compoundStmtItem* '}'
fn compoundStmt(p: *Parser, is_fn_body: bool, stmt_expr_state: ?*?Node.Index) Error!?Node.Index {
    const l_brace = p.eatToken(.l_brace) orelse return null;

    const gpa = p.comp.gpa;
    const decl_buf_top = p.decl_buf.items.len;
    defer p.decl_buf.items.len = decl_buf_top;

    // the parameters of a function are in the same scope as the body
    if (!is_fn_body) try p.syms.pushScope(p);
    defer if (!is_fn_body) p.syms.popScope();

    var ctx: CompoundStmtContext = .{
        .stmt_expr_state = stmt_expr_state,
        .prev_errors = p.diagnostics.errors,
    };

    outer: while (p.eatToken(.r_brace) == null) : (_ = try p.pragma()) {
        p.compoundStmtItem(&ctx) catch |er| switch (er) {
            error.ParsingFailed => {
                var parens: u32 = 0;
                while (true) : (p.tok_i += 1) switch (p.tok_ids[p.tok_i]) {
                    .l_paren, .l_brace => parens += 1,
                    .l_bracket => {
                        if (parens == 0 and p.tok_ids[p.tok_i + 1] == .l_bracket) continue :outer;
                        parens += 1;
                    },
                    .r_paren, .r_bracket => {
                        parens -|= 1;
                    },
                    .r_brace => if (parens == 0) {
                        p.tok_i += 1;
                        break :outer;
                    } else {
                        parens -= 1;
                    },
                    .semicolon => if (parens == 0) {
                        p.tok_i += 1;
                        continue :outer;
                    },
                    // TODO https://github.com/ziglang/zig/issues/21507
                    .keyword_attribute1,
                    .keyword_attribute2,
                    .keyword_declspec,
                    .keyword_for,
                    .keyword_while,
                    .keyword_do,
                    .keyword_if,
                    .keyword_goto,
                    .keyword_switch,
                    .keyword_case,
                    .keyword_default,
                    .keyword_continue,
                    .keyword_break,
                    .keyword_return,
                    .keyword_typedef,
                    .keyword_extern,
                    .keyword_static,
                    .keyword_auto,
                    .keyword_register,
                    .keyword_thread_local,
                    .keyword_c23_thread_local,
                    .keyword_thread,
                    .keyword_inline,
                    .keyword_inline1,
                    .keyword_inline2,
                    .keyword_noreturn,
                    .keyword_void,
                    .keyword_bool,
                    .keyword_c23_bool,
                    .keyword_char,
                    .keyword_short,
                    .keyword_int,
                    .keyword_long,
                    .keyword_signed,
                    .keyword_signed1,
                    .keyword_signed2,
                    .keyword_unsigned,
                    .keyword_float,
                    .keyword_double,
                    .keyword_complex,
                    .keyword_atomic,
                    .keyword_enum,
                    .keyword_struct,
                    .keyword_union,
                    .keyword_alignas,
                    .keyword_c23_alignas,
                    .keyword_typeof,
                    .keyword_typeof1,
                    .keyword_typeof2,
                    .keyword_typeof_unqual,
                    .keyword_extension,
                    => if (parens == 0) continue :outer,
                    .keyword_pragma => p.skipToPragmaSentinel(),
                    .eof => {
                        try p.expectClosing(l_brace, .r_brace);
                        return error.ParsingFailed;
                    },
                    else => {},
                };
                comptime unreachable;
            },
            else => |e| return e,
        };
    }
    const r_brace = p.tok_i - 1;

    if (ctx.noreturn_index) |some| {
        // if new labels were defined we cannot be certain that the code is unreachable
        if (some != p.tok_i - 1 and ctx.noreturn_label_count == p.label_count) try p.err(some, .unreachable_code, .{});
    }
    if (is_fn_body) {
        const last_noreturn = if (p.decl_buf.items.len == decl_buf_top)
            .no
        else
            p.nodeIsNoreturn(p.decl_buf.items[p.decl_buf.items.len - 1]);

        const ret_qt: QualType = if (p.func.qt.?.get(p.comp, .func)) |func_ty| func_ty.return_type else .invalid;
        if (last_noreturn != .yes and !ret_qt.isInvalid()) {
            var return_zero = false;
            if (last_noreturn == .no) switch (ret_qt.base(p.comp).type) {
                .void => {},
                .func, .array => {}, // Invalid, error reported elsewhere
                else => {
                    const func_name = p.tokSlice(p.func.name);
                    const interned_name = try p.comp.internString(func_name);

                    if (interned_name == p.string_ids.main_id) {
                        if (ret_qt.get(p.comp, .int)) |int_ty| {
                            if (int_ty == .int) return_zero = true;
                        }
                    }

                    if (!return_zero) {
                        try p.err(p.tok_i - 1, .func_does_not_return, .{func_name});
                    }
                },
            };

            const implicit_ret = try p.addNode(.{ .return_stmt = .{
                .return_tok = r_brace,
                .return_qt = ret_qt,
                .operand = .{ .implicit = return_zero },
            } });
            try p.decl_buf.append(gpa, implicit_ret);
        }
        if (p.func.ident) |some| try p.decl_buf.insert(gpa, decl_buf_top, some.node);
        if (p.func.pretty_ident) |some| try p.decl_buf.insert(gpa, decl_buf_top, some.node);
    }

    return try p.addNode(.{ .compound_stmt = .{
        .body = p.decl_buf.items[decl_buf_top..],
        .l_brace_tok = l_brace,
    } });
}

const CompoundStmtContext = struct {
    stmt_expr_state: ?*?Node.Index,
    noreturn_index: ?TokenIndex = null,
    noreturn_label_count: u32 = 0,
    prev_errors: u32,
};

/// compoundStmtItem : decl | keyword_extension decl | staticAssert | stmt
fn compoundStmtItem(p: *Parser, ctx: *CompoundStmtContext) !void {
    const attr_state = p.wip_attrs.state(true);
    defer p.wip_attrs.restore(attr_state);
    try p.attributeSpecifier();

    if (ctx.stmt_expr_state) |opt_node| {
        if (opt_node.*) |node| try p.diagnoseUnusedValue(node, ctx.prev_errors);
        opt_node.* = null;
    }
    ctx.prev_errors = p.diagnostics.errors;
    if (try p.staticAssert()) return;
    if (try p.declStmt()) |decl_stmt| {
        try p.decl_buf.append(p.comp.gpa, decl_stmt);
        return;
    }
    if (p.eatToken(.keyword_extension)) |ext| {
        const saved_extension = p.extension_suppressed;
        defer p.extension_suppressed = saved_extension;
        p.extension_suppressed = true;

        if (try p.declStmt()) |decl_stmt| {
            try p.decl_buf.append(p.comp.gpa, decl_stmt);
            return;
        }
        p.tok_i = ext;
    }
    const s = try p.stmt(ctx.stmt_expr_state == null);
    if (ctx.stmt_expr_state) |opt_node| {
        opt_node.* = s;
    }
    try p.decl_buf.append(p.comp.gpa, s);

    if (ctx.noreturn_index == null and p.nodeIsNoreturn(s) == .yes) {
        ctx.noreturn_index = p.tok_i;
        ctx.noreturn_label_count = p.label_count;
    }
    switch (s.get(&p.tree)) {
        .case_stmt, .default_stmt, .labeled_stmt => ctx.noreturn_index = null,
        else => {},
    }
}

fn pointerValue(p: *Parser, node: Node.Index, offset: Value) !Value {
    switch (node.get(&p.tree)) {
        .decl_ref_expr => |decl_ref| {
            const var_name = try p.comp.internString(p.tokSlice(decl_ref.name_tok));
            const sym = p.syms.findSymbol(var_name) orelse return .{};
            return Value.pointer(.{ .node = @backingInt(sym.node), .offset = offset.ref() }, p.comp);
        },
        .string_literal_expr => return p.tree.value_map.get(node).?,
        else => return .{},
    }
}

const NoreturnKind = enum { no, yes, complex };

fn nodeIsNoreturn(p: *Parser, node: Node.Index) NoreturnKind {
    switch (node.get(&p.tree)) {
        .break_stmt, .continue_stmt, .return_stmt => return .yes,
        .if_stmt => |@"if"| {
            const else_type = p.nodeIsNoreturn(@"if".else_body orelse return .no);
            const then_type = p.nodeIsNoreturn(@"if".then_body);
            if (then_type == .complex or else_type == .complex) return .complex;
            if (then_type == .yes and else_type == .yes) return .yes;
            return .no;
        },
        .compound_stmt => |compound| {
            for (compound.body) |body_stmt| {
                const kind = p.nodeIsNoreturn(body_stmt);
                if (kind != .no) return kind;
            }
            return .no;
        },
        .labeled_stmt => |labeled| {
            return p.nodeIsNoreturn(labeled.body);
        },
        .default_stmt => |default| {
            return p.nodeIsNoreturn(default.body);
        },
        .while_stmt, .do_while_stmt, .for_stmt, .switch_stmt => return .complex,
        .goto_stmt, .computed_goto_stmt => return .complex,
        else => return .no,
    }
}

fn returnStmt(p: *Parser) Error!?Node.Index {
    const ret_tok = p.eatToken(.keyword_return) orelse return null;

    const e_tok = p.tok_i;
    var ret_expr = try p.expr();
    _ = try p.expectToken(.semicolon);

    const func_qt = p.func.qt.?; // `return` cannot be parsed outside of a function.
    const ret_qt: QualType = if (func_qt.get(p.comp, .func)) |func_ty| func_ty.return_type else .invalid;
    const ret_void = !ret_qt.isInvalid() and ret_qt.is(p.comp, .void);

    if (p.tree.attr_map.hasAttribute(p.func.decl, .noreturn)) {
        try p.err(e_tok, .invalid_noreturn, .{p.tokSlice(p.func.name)});
    }

    if (ret_expr) |*some| {
        if (ret_void) {
            if (!some.qt.is(p.comp, .void)) {
                try p.err(e_tok, .void_func_returns_value, .{p.tokSlice(p.func.name)});
            }
        } else {
            try some.coerce(p, ret_qt, e_tok, .ret);

            try some.saveValue(p);
        }
    } else if (!ret_void) {
        try p.err(ret_tok, .func_should_return, .{p.tokSlice(p.func.name)});
    }

    return try p.addNode(.{ .return_stmt = .{
        .return_tok = ret_tok,
        .operand = if (ret_expr) |some| .{ .expr = some.node } else .none,
        .return_qt = ret_qt,
    } });
}

// ====== expressions ======

const CallExpr = union(enum) {
    standard: Node.Index,
    builtin: struct {
        builtin_tok: TokenIndex,
        expanded: Builtins.Expanded,
    },

    fn init(p: *Parser, call_node: Node.Index, func_node: Node.Index) CallExpr {
        if (p.getBuiltinRef(call_node)) |builtin_ref| {
            const name = p.tokSlice(builtin_ref.name_tok);
            const expanded = p.comp.builtins.lookup(name);
            return .{ .builtin = .{ .builtin_tok = builtin_ref.name_tok, .expanded = expanded } };
        }
        return .{ .standard = func_node };
    }

    fn shouldPerformLvalConversion(self: CallExpr, arg_idx: u32) bool {
        return switch (self) {
            .standard => true,
            .builtin => |builtin| switch (builtin.expanded.tag) {
                .common => |tag| switch (tag) {
                    .__builtin_va_start,
                    .__va_start,
                    .va_start,
                    => arg_idx != 1,
                    else => true,
                },
                else => true,
            },
        };
    }

    fn shouldPromoteVarArg(self: CallExpr, arg_idx: u32) bool {
        return switch (self) {
            .standard => true,
            .builtin => |builtin| switch (builtin.expanded.tag) {
                .common => |tag| switch (tag) {
                    .__builtin_va_start,
                    .__va_start,
                    .va_start,
                    => arg_idx != 1,
                    .__builtin_add_overflow,
                    .__builtin_complex,
                    .__builtin_isinf,
                    .__builtin_isinf_sign,
                    .__builtin_mul_overflow,
                    .__builtin_isnan,
                    .__builtin_sub_overflow,
                    => false,
                    else => true,
                },
                else => false,
            },
        };
    }

    fn shouldCoerceArg(self: CallExpr, arg_idx: u32) bool {
        _ = self;
        _ = arg_idx;
        return true;
    }

    fn checkVarArg(self: CallExpr, p: *Parser, first_after: TokenIndex, param_tok: TokenIndex, arg: *Result, arg_idx: u32) !void {
        if (self == .standard) return;

        const builtin_tok = self.builtin.builtin_tok;
        switch (self.builtin.expanded.tag) {
            .common => |tag| switch (tag) {
                .__builtin_va_start,
                .__va_start,
                .va_start,
                => return p.checkVaStartArg(builtin_tok, first_after, param_tok, arg, arg_idx),
                .__builtin_complex => return p.checkComplexArg(builtin_tok, first_after, param_tok, arg, arg_idx),
                .__c11_atomic_load => if (arg_idx == 0) {
                    const pointer = arg.qt.get(p.comp, .pointer) orelse
                        return p.err(param_tok, .atomic_address_pointer, .{arg.qt});
                    if (!pointer.child.is(p.comp, .atomic)) {
                        return p.err(param_tok, .c11_atomic_address_type, .{arg.qt});
                    }
                },
                .__builtin_add_overflow,
                .__builtin_sub_overflow,
                .__builtin_mul_overflow,
                => return p.checkArithOverflowArg(builtin_tok, first_after, param_tok, arg, arg_idx),

                .__builtin_elementwise_abs,
                => return p.checkElementwiseArg(param_tok, arg, arg_idx, .sint_float),
                .__builtin_elementwise_bitreverse,
                .__builtin_elementwise_add_sat,
                .__builtin_elementwise_sub_sat,
                .__builtin_elementwise_popcount,
                .__builtin_elementwise_fshl,
                .__builtin_elementwise_fshr,
                .__builtin_elementwise_clzg,
                .__builtin_elementwise_ctzg,
                => return p.checkElementwiseArg(param_tok, arg, arg_idx, .int),
                .__builtin_elementwise_canonicalize,
                .__builtin_elementwise_ceil,
                .__builtin_elementwise_cos,
                .__builtin_elementwise_exp,
                .__builtin_elementwise_exp2,
                .__builtin_elementwise_floor,
                .__builtin_elementwise_log,
                .__builtin_elementwise_log10,
                .__builtin_elementwise_log2,
                .__builtin_elementwise_nearbyint,
                .__builtin_elementwise_rint,
                .__builtin_elementwise_round,
                .__builtin_elementwise_roundeven,
                .__builtin_elementwise_sin,
                .__builtin_elementwise_sqrt,
                .__builtin_elementwise_trunc,
                .__builtin_elementwise_copysign,
                .__builtin_elementwise_pow,
                .__builtin_elementwise_fma,
                .__builtin_elementwise_maximumnum,
                .__builtin_elementwise_minimumnum,
                => return p.checkElementwiseArg(param_tok, arg, arg_idx, .float),
                .__builtin_elementwise_max,
                .__builtin_elementwise_min,
                => return p.checkElementwiseArg(param_tok, arg, arg_idx, .both),
                .__builtin_elementwise_ldexp,
                => if (arg_idx == 0) {
                    return p.checkElementwiseArg(param_tok, arg, 0, .float);
                } else {
                    return p.checkElementwiseArg(param_tok, arg, 0, .int);
                },

                .__builtin_reduce_add,
                .__builtin_reduce_mul,
                .__builtin_reduce_and,
                .__builtin_reduce_or,
                .__builtin_reduce_xor,
                => return p.checkElementwiseArg(param_tok, arg, arg_idx, .int),
                .__builtin_reduce_max,
                .__builtin_reduce_min,
                => return p.checkElementwiseArg(param_tok, arg, arg_idx, .both),

                .__builtin_nondeterministic_value => return p.checkElementwiseArg(param_tok, arg, arg_idx, .both),
                .__builtin_nontemporal_load => return p.checkNonTemporalArg(param_tok, arg, arg_idx, .load),
                .__builtin_nontemporal_store => return p.checkNonTemporalArg(param_tok, arg, arg_idx, .store),

                .__sync_lock_release => return p.checkSyncArg(param_tok, arg, arg_idx, 1),
                .__sync_fetch_and_add,
                .__sync_fetch_and_and,
                .__sync_fetch_and_nand,
                .__sync_fetch_and_or,
                .__sync_fetch_and_sub,
                .__sync_fetch_and_xor,
                .__sync_add_and_fetch,
                .__sync_and_and_fetch,
                .__sync_nand_and_fetch,
                .__sync_or_and_fetch,
                .__sync_sub_and_fetch,
                .__sync_xor_and_fetch,
                .__sync_swap,
                .__sync_lock_test_and_set,
                => return p.checkSyncArg(param_tok, arg, arg_idx, 2),
                .__sync_bool_compare_and_swap,
                .__sync_val_compare_and_swap,
                => return p.checkSyncArg(param_tok, arg, arg_idx, 3),
                else => {},
            },
            .aarch64 => |tag| switch (tag) {
                .__builtin_arm_ldrex,
                .__builtin_arm_ldaex,
                .__builtin_arm_strex,
                .__builtin_arm_stlex,
                => return p.checkARMExclusive(self.builtin.expanded.tag, builtin_tok, param_tok, arg, arg_idx),
                else => {},
            },
            .arm => |tag| switch (tag) {
                .__builtin_arm_ldrex,
                .__builtin_arm_ldrexd,
                .__builtin_arm_ldaex,
                .__builtin_arm_strex,
                .__builtin_arm_strexd,
                .__builtin_arm_stlex,
                => return p.checkARMExclusive(self.builtin.expanded.tag, builtin_tok, param_tok, arg, arg_idx),
                else => {},
            },
            else => {},
        }
    }

    /// Some functions cannot be expressed as standard C prototypes. For example `__builtin_complex` requires
    /// two arguments of the same real floating point type (e.g. two doubles or two floats). These functions are
    /// encoded as varargs functions with custom typechecking. Since varargs functions do not have a fixed number
    /// of arguments, `paramCountOverride` is used to tell us how many arguments we should actually expect to see for
    /// these custom-typechecked functions.
    fn paramCountOverride(self: CallExpr) ?u32 {
        return switch (self) {
            .standard => null,
            .builtin => |builtin| switch (builtin.expanded.tag) {
                .common => |tag| switch (tag) {
                    .__c11_atomic_thread_fence,
                    .__atomic_thread_fence,
                    .__c11_atomic_signal_fence,
                    .__atomic_signal_fence,
                    .__c11_atomic_is_lock_free,
                    .__builtin_isinf,
                    .__builtin_isinf_sign,
                    .__builtin_isnan,
                    .__builtin_elementwise_abs,
                    .__builtin_elementwise_bitreverse,
                    .__builtin_elementwise_canonicalize,
                    .__builtin_elementwise_ceil,
                    .__builtin_elementwise_cos,
                    .__builtin_elementwise_exp,
                    .__builtin_elementwise_exp2,
                    .__builtin_elementwise_floor,
                    .__builtin_elementwise_log,
                    .__builtin_elementwise_log10,
                    .__builtin_elementwise_log2,
                    .__builtin_elementwise_nearbyint,
                    .__builtin_elementwise_rint,
                    .__builtin_elementwise_round,
                    .__builtin_elementwise_roundeven,
                    .__builtin_elementwise_sin,
                    .__builtin_elementwise_sqrt,
                    .__builtin_elementwise_trunc,
                    .__builtin_elementwise_popcount,
                    .__builtin_nontemporal_load,
                    .__builtin_nondeterministic_value,
                    .__builtin_reduce_add,
                    .__builtin_reduce_mul,
                    .__builtin_reduce_and,
                    .__builtin_reduce_or,
                    .__builtin_reduce_xor,
                    .__builtin_reduce_max,
                    .__builtin_reduce_min,
                    .__builtin_constant_p,
                    => 1,

                    .__builtin_complex,
                    .__c11_atomic_load,
                    .__atomic_load_n,
                    .__c11_atomic_init,
                    .__builtin_elementwise_add_sat,
                    .__builtin_elementwise_copysign,
                    .__builtin_elementwise_max,
                    .__builtin_elementwise_min,
                    .__builtin_elementwise_pow,
                    .__builtin_elementwise_sub_sat,
                    .__builtin_nontemporal_store,
                    .__builtin_elementwise_ldexp,
                    .__builtin_elementwise_maximumnum,
                    .__builtin_elementwise_minimumnum,
                    => 2,

                    .__c11_atomic_store,
                    .__atomic_store,
                    .__atomic_store_n,
                    .__atomic_load,
                    .__c11_atomic_exchange,
                    .__c11_atomic_fetch_add,
                    .__c11_atomic_fetch_sub,
                    .__c11_atomic_fetch_or,
                    .__c11_atomic_fetch_xor,
                    .__c11_atomic_fetch_and,
                    .__c11_atomic_fetch_nand,
                    .__atomic_fetch_add,
                    .__atomic_fetch_sub,
                    .__atomic_fetch_and,
                    .__atomic_fetch_xor,
                    .__atomic_fetch_or,
                    .__atomic_fetch_nand,
                    .__atomic_add_fetch,
                    .__atomic_sub_fetch,
                    .__atomic_and_fetch,
                    .__atomic_xor_fetch,
                    .__atomic_or_fetch,
                    .__atomic_nand_fetch,
                    .__builtin_add_overflow,
                    .__builtin_sub_overflow,
                    .__builtin_mul_overflow,
                    .__builtin_elementwise_fma,
                    .__atomic_exchange_n,
                    .__builtin_elementwise_fshl,
                    .__builtin_elementwise_fshr,
                    => 3,

                    .__atomic_exchange,
                    => 4,

                    .__c11_atomic_compare_exchange_strong,
                    .__c11_atomic_compare_exchange_weak,
                    => 5,

                    .__atomic_compare_exchange,
                    .__atomic_compare_exchange_n,
                    => 6,

                    // TODO handle optional second argument
                    .__builtin_elementwise_clzg,
                    .__builtin_elementwise_ctzg,
                    => null,
                    else => null,
                },
                .aarch64 => |tag| switch (tag) {
                    .__builtin_arm_ldrex,
                    .__builtin_arm_ldaex,
                    => 1,

                    .__builtin_arm_strex,
                    .__builtin_arm_stlex,
                    => 2,
                    else => null,
                },
                .arm => |tag| switch (tag) {
                    .__builtin_arm_ldrex,
                    .__builtin_arm_ldrexd,
                    .__builtin_arm_ldaex,
                    => 1,

                    .__builtin_arm_strex,
                    .__builtin_arm_strexd,
                    .__builtin_arm_stlex,
                    => 2,
                    else => null,
                },
                else => null,
            },
        };
    }

    fn returnType(self: CallExpr, p: *Parser, args: []const Node.Index, func_qt: QualType) !QualType {
        if (self == .standard) {
            if (func_qt.isInvalid()) return .invalid;
            return if (func_qt.get(p.comp, .func)) |func_ty| func_ty.return_type else .invalid;
        }
        const builtin = self.builtin;
        const func_ty = func_qt.get(p.comp, .func).?;
        return switch (builtin.expanded.tag) {
            .common => |tag| switch (tag) {
                .__atomic_fetch_add,
                .__atomic_add_fetch,
                .__c11_atomic_fetch_add,

                .__atomic_fetch_sub,
                .__atomic_sub_fetch,
                .__c11_atomic_fetch_sub,

                .__atomic_fetch_and,
                .__atomic_and_fetch,
                .__c11_atomic_fetch_and,

                .__atomic_fetch_xor,
                .__atomic_xor_fetch,
                .__c11_atomic_fetch_xor,

                .__atomic_fetch_or,
                .__atomic_or_fetch,
                .__c11_atomic_fetch_or,

                .__atomic_fetch_nand,
                .__atomic_nand_fetch,
                .__c11_atomic_fetch_nand,

                .__atomic_exchange_n,
                .__c11_atomic_exchange,
                .__atomic_load_n,
                => {
                    const first_param = args[0].qt(&p.tree);
                    const pointer = first_param.get(p.comp, .pointer) orelse return .invalid;
                    const value_qt = pointer.child.nonAtomic(p.comp);
                    return value_qt.unqualified();
                },

                .__c11_atomic_load => {
                    const pointer = args[0].qt(&p.tree).get(p.comp, .pointer) orelse return .invalid;
                    const value_qt = pointer.child.get(p.comp, .atomic) orelse return .invalid;
                    return value_qt.unqualified();
                },

                .__sync_fetch_and_add,
                .__sync_fetch_and_and,
                .__sync_fetch_and_nand,
                .__sync_fetch_and_or,
                .__sync_fetch_and_sub,
                .__sync_fetch_and_xor,

                .__sync_add_and_fetch,
                .__sync_and_and_fetch,
                .__sync_nand_and_fetch,
                .__sync_or_and_fetch,
                .__sync_sub_and_fetch,
                .__sync_xor_and_fetch,

                .__sync_swap,
                .__sync_lock_test_and_set,
                .__sync_val_compare_and_swap,
                => {
                    if (args.len < 2) return .invalid;
                    const second_param = args[1].qt(&p.tree);
                    return second_param;
                },
                .__builtin_complex => {
                    const last_param = args[args.len - 1].qt(&p.tree);
                    if (!last_param.is(p.comp, .float)) return .invalid;
                    return try last_param.toComplex(p.comp);
                },
                .__atomic_compare_exchange,
                .__atomic_compare_exchange_n,
                .__c11_atomic_compare_exchange_strong,
                .__c11_atomic_compare_exchange_weak,
                .__c11_atomic_is_lock_free,
                .__sync_bool_compare_and_swap,
                => .bool,

                .__builtin_elementwise_abs,
                .__builtin_elementwise_bitreverse,
                .__builtin_elementwise_canonicalize,
                .__builtin_elementwise_ceil,
                .__builtin_elementwise_cos,
                .__builtin_elementwise_exp,
                .__builtin_elementwise_exp2,
                .__builtin_elementwise_floor,
                .__builtin_elementwise_log,
                .__builtin_elementwise_log10,
                .__builtin_elementwise_log2,
                .__builtin_elementwise_nearbyint,
                .__builtin_elementwise_rint,
                .__builtin_elementwise_round,
                .__builtin_elementwise_roundeven,
                .__builtin_elementwise_sin,
                .__builtin_elementwise_sqrt,
                .__builtin_elementwise_trunc,
                .__builtin_elementwise_add_sat,
                .__builtin_elementwise_copysign,
                .__builtin_elementwise_max,
                .__builtin_elementwise_min,
                .__builtin_elementwise_pow,
                .__builtin_elementwise_sub_sat,
                .__builtin_elementwise_fma,
                .__builtin_elementwise_popcount,
                .__builtin_elementwise_fshl,
                .__builtin_elementwise_fshr,
                .__builtin_elementwise_ldexp,
                .__builtin_elementwise_maximumnum,
                .__builtin_elementwise_minimumnum,

                .__builtin_nondeterministic_value,
                => {
                    const first_param = args[0].qt(&p.tree);
                    return first_param;
                },

                // TODO handle optional second argument
                .__builtin_elementwise_clzg,
                .__builtin_elementwise_ctzg,
                => {
                    if (args.len < 1) return .invalid;
                    const first_param = args[0].qt(&p.tree);
                    return first_param;
                },

                .__builtin_reduce_add,
                .__builtin_reduce_mul,
                .__builtin_reduce_and,
                .__builtin_reduce_or,
                .__builtin_reduce_xor,
                .__builtin_reduce_max,
                .__builtin_reduce_min,
                => {
                    const first_param = args[0].qt(&p.tree);
                    if (first_param.isInvalid()) return .invalid;
                    const vector_ty = first_param.get(p.comp, .vector) orelse return .invalid;
                    return vector_ty.elem;
                },
                .__builtin_nontemporal_load,
                => {
                    const first_param = args[0].qt(&p.tree);
                    if (first_param.isInvalid()) return .invalid;
                    if (!first_param.isPointer(p.comp)) return .invalid;
                    return first_param.childType(p.comp);
                },
                else => func_ty.return_type,
            },
            .aarch64 => |tag| switch (tag) {
                .__builtin_arm_ldrex,
                .__builtin_arm_ldaex,
                => {
                    const first_param = args[0].qt(&p.tree);
                    if (!first_param.isPointer(p.comp)) return .invalid;
                    return first_param.childType(p.comp);
                },
                .__builtin_arm_strex,
                .__builtin_arm_stlex,
                => .int, // STREX/STREXD returns int
                else => func_ty.return_type,
            },
            .arm => |tag| switch (tag) {
                .__builtin_arm_ldrex,
                .__builtin_arm_ldrexd,
                .__builtin_arm_ldaex,
                => {
                    const first_param = args[0].qt(&p.tree);
                    if (!first_param.isPointer(p.comp)) return .invalid;
                    return first_param.childType(p.comp);
                },
                .__builtin_arm_strex,
                .__builtin_arm_strexd,
                .__builtin_arm_stlex,
                => .int, // STREX/STREXD returns int
                else => func_ty.return_type,
            },
            else => func_ty.return_type,
        };
    }

    fn finish(
        self: CallExpr,
        p: *Parser,
        func_qt: QualType,
        list_buf_top: usize,
        l_paren: TokenIndex,
        args_ok: bool,
    ) Error!Result {
        const args = p.list_buf.items[list_buf_top..];
        const return_qt: QualType = if (args_ok) try self.returnType(p, args, func_qt) else .invalid;
        switch (self) {
            .standard => |func_node| return .{
                .qt = return_qt,
                .node = try p.addNode(.{ .call_expr = .{
                    .l_paren_tok = l_paren,
                    .qt = return_qt.unqualified(),
                    .callee = func_node,
                    .args = args,
                } }),
            },
            .builtin => |builtin| return .{
                .val = if (args_ok) try evalBuiltin(builtin.expanded, p, args) else .{},
                .qt = return_qt,
                .node = try p.addNode(.{ .builtin_call_expr = .{
                    .builtin_tok = builtin.builtin_tok,
                    .qt = return_qt,
                    .args = args,
                } }),
            },
        }
    }
};

pub const Result = struct {
    node: Node.Index,
    qt: QualType = .int,
    val: Value = .{},

    fn boolRes(lhs: *Result, p: *Parser, tag: std.meta.Tag(Node), rhs: Result, tok_i: TokenIndex) !void {
        if (lhs.val.opt_ref == .null) {
            lhs.val = .zero;
        }
        if (!lhs.qt.isInvalid()) {
            if (lhs.qt.get(p.comp, .vector)) |vec| {
                if (!vec.elem.isInt(p.comp) or vec.kind != .generic) {
                    lhs.qt = try p.comp.type_store.put(p.comp.gpa, .{
                        .vector = .{
                            .elem = p.comp.smallestNBitIntTargetIndependent(@intCast(vec.elem.bitSizeof(p.comp)), .signed),
                            .len = vec.len,
                            .kind = .generic,
                        },
                    });
                }
            } else {
                lhs.qt = .int;
            }
        }
        return lhs.bin(p, tag, rhs, tok_i);
    }

    fn bin(lhs: *Result, p: *Parser, rt_tag: std.meta.Tag(Node), rhs: Result, tok_i: TokenIndex) !void {
        switch (rt_tag) {
            .assign_expr,
            .mul_assign_expr,
            .div_assign_expr,
            .mod_assign_expr,
            .add_assign_expr,
            .sub_assign_expr,
            .shl_assign_expr,
            .shr_assign_expr,
            .bit_and_assign_expr,
            .bit_xor_assign_expr,
            .bit_or_assign_expr,
            => lhs.qt = lhs.qt.nonAtomic(p.comp).unqualified(),
            else => {},
        }
        const bin_data: Node.Binary = .{
            .op_tok = tok_i,
            .lhs = lhs.node,
            .rhs = rhs.node,
            .qt = lhs.qt,
        };
        switch (rt_tag) {
            // zig fmt: off
            inline .comma_expr, .assign_expr, .mul_assign_expr, .div_assign_expr,
            .mod_assign_expr, .add_assign_expr, .sub_assign_expr, .shl_assign_expr,
            .shr_assign_expr, .bit_and_assign_expr, .bit_xor_assign_expr,
            .bit_or_assign_expr, .bool_or_expr, .bool_and_expr, .bit_or_expr,
            .bit_xor_expr, .bit_and_expr, .equal_expr, .not_equal_expr,
            .less_than_expr, .less_than_equal_expr, .greater_than_expr,
            .greater_than_equal_expr, .shl_expr, .shr_expr, .add_expr,
            .sub_expr, .mul_expr, .div_expr, .mod_expr,
            // zig fmt: on
            => |tag| lhs.node = try p.addNode(@unionInit(Node, @tagName(tag), bin_data)),
            else => unreachable,
        }
    }

    fn un(operand: *Result, p: *Parser, rt_tag: std.meta.Tag(Node), tok_i: TokenIndex) Error!void {
        switch (rt_tag) {
            .pre_inc_expr, .pre_dec_expr, .post_inc_expr, .post_dec_expr => operand.qt = operand.qt.nonAtomic(p.comp).unqualified(),
            else => {},
        }
        const un_data: Node.Unary = .{
            .op_tok = tok_i,
            .operand = operand.node,
            .qt = operand.qt,
        };
        switch (rt_tag) {
            // zig fmt: off
            inline .addr_of_expr, .deref_expr, .plus_expr, .negate_expr,
            .bit_not_expr, .bool_not_expr, .pre_inc_expr, .pre_dec_expr,
            .imag_expr, .real_expr, .post_inc_expr,.post_dec_expr,
            .paren_expr, .stmt_expr, .imaginary_literal, .compound_assign_dummy_expr,
            // zig fmt: on
            => |tag| operand.node = try p.addNode(@unionInit(Node, @tagName(tag), un_data)),
            else => unreachable,
        }
    }

    fn checkInvalidUn(
        operand: *Result,
        p: *Parser,
        rt_tag: std.meta.Tag(Node),
        tok: TokenIndex,
    ) !bool {
        if (!operand.qt.isInvalid()) return false;

        operand.val = .{};
        try operand.un(p, rt_tag, tok);
        return true;
    }

    fn implicitCast(operand: *Result, p: *Parser, kind: Node.Cast.Kind) Error!void {
        operand.node = try p.addNode(.{
            .cast = .{
                .l_paren = operand.node.tok(&p.tree),
                .kind = kind,
                .operand = operand.node,
                .qt = operand.qt,
                .implicit = true,
            },
        });
    }

    fn adjustCondExprPtrs(a: *Result, tok: TokenIndex, b: *Result, p: *Parser) !void {
        assert(a.qt.isPointer(p.comp) and b.qt.isPointer(p.comp));
        const gpa = p.comp.gpa;

        const a_elem = a.qt.childType(p.comp);
        const b_elem = b.qt.childType(p.comp);
        if (a_elem.eqlQualified(b_elem, p.comp)) return;

        const has_void_pointer_branch = a.qt.scalarKind(p.comp) == .void_pointer or
            b.qt.scalarKind(p.comp) == .void_pointer;

        const only_quals_differ = a_elem.eql(b_elem, p.comp);
        const pointers_compatible = only_quals_differ or has_void_pointer_branch;

        var adjusted_elem_qt = a_elem;
        if (!pointers_compatible or has_void_pointer_branch) {
            if (!pointers_compatible) {
                try p.err(tok, .pointer_mismatch, .{ a.qt, b.qt });
            }
            adjusted_elem_qt = .void;
        }

        if (pointers_compatible) {
            adjusted_elem_qt.@"const" = a_elem.@"const" or b_elem.@"const";
            adjusted_elem_qt.@"volatile" = a_elem.@"volatile" or b_elem.@"volatile";
            // TODO restrict?
        }

        if (!adjusted_elem_qt.eqlQualified(a_elem, p.comp)) {
            a.qt = try p.comp.type_store.put(gpa, .{ .pointer = .{
                .child = adjusted_elem_qt,
            } });
            try a.implicitCast(p, .bitcast);
        }
        if (!adjusted_elem_qt.eqlQualified(b_elem, p.comp)) {
            b.qt = try p.comp.type_store.put(gpa, .{ .pointer = .{
                .child = adjusted_elem_qt,
            } });
            try b.implicitCast(p, .bitcast);
        }
    }

    /// Adjust types for binary operation, returns true if the result can and should be evaluated.
    fn adjustTypes(a: *Result, tok: TokenIndex, b: *Result, p: *Parser, kind: enum {
        integer,
        arithmetic,
        boolean_logic,
        relational,
        equality,
        conditional,
        add,
        sub,
    }) !void {
        if (b.qt.isInvalid()) {
            try a.saveValue(p);
            a.qt = .invalid;
        }
        if (a.qt.isInvalid()) {
            return;
        }
        const original_qts: [2]QualType = .{ a.qt, b.qt };
        try a.valueConversion(p);
        try b.valueConversion(p);

        const opt_a_vec = a.qt.get(p.comp, .vector);
        const opt_b_vec = b.qt.get(p.comp, .vector);
        if (opt_a_vec != null and opt_b_vec != null) {
            const a_vec = opt_a_vec.?;
            const b_vec = opt_b_vec.?;
            if (kind == .boolean_logic) {
                return a.invalidBinTy(tok, b, p, original_qts);
            }
            if (a_vec.eql(b_vec, p.comp, true) and a_vec.kind == .generic) {
                return;
            }
            if (a.qt.sizeCompare(b.qt, p.comp) == .eq) {
                b.qt = a.qt;
                try b.implicitCast(p, .bitcast);
                return;
            }
            try p.err(tok, .incompatible_vec_types, .{ a.qt, b.qt });
            a.val = .{};
            b.val = .{};
            a.qt = .invalid;
            return;
        } else if (opt_a_vec) |a_vec| {
            if (b.coerceExtra(p, a_vec.elem, tok, .test_coerce)) {
                try b.saveValue(p);
                b.qt = a.qt;
                try b.implicitCast(p, .vector_splat);
                return;
            } else |er| switch (er) {
                error.CoercionFailed => return a.invalidBinTy(tok, b, p, original_qts),
                else => |e| return e,
            }
        } else if (opt_b_vec) |b_vec| {
            if (a.coerceExtra(p, b_vec.elem, tok, .test_coerce)) {
                try a.saveValue(p);
                a.qt = b.qt;
                try a.implicitCast(p, .vector_splat);
                return;
            } else |er| switch (er) {
                error.CoercionFailed => return a.invalidBinTy(tok, b, p, original_qts),
                else => |e| return e,
            }
        }

        const a_sk = a.qt.scalarKind(p.comp);
        const b_sk = b.qt.scalarKind(p.comp);

        if (a_sk.isInt() and b_sk.isInt()) {
            try a.usualArithmeticConversion(b, p, tok);
            return;
        }
        if (kind == .integer) return a.invalidBinTy(tok, b, p, original_qts);

        if (a_sk.isArithmetic() and b_sk.isArithmetic()) {
            // <, <=, >, >= only work on real types
            if (kind == .relational and (!a_sk.isReal() or !b_sk.isReal()))
                return a.invalidBinTy(tok, b, p, original_qts);

            try a.usualArithmeticConversion(b, p, tok);
            return;
        }
        if (kind == .arithmetic) return a.invalidBinTy(tok, b, p, original_qts);

        switch (kind) {
            .boolean_logic => {
                if (!(a_sk != .none or a_sk == .nullptr_t) or
                    !(b_sk != .none or b_sk == .nullptr_t))
                {
                    return a.invalidBinTy(tok, b, p, original_qts);
                }

                // Do integer promotions but nothing else
                if (a_sk.isInt()) try a.castToInt(p, a.qt.promoteInt(p.comp), tok);
                if (b_sk.isInt()) try b.castToInt(p, b.qt.promoteInt(p.comp), tok);
            },
            .relational, .equality => {
                if (kind == .equality and (a_sk == .nullptr_t or b_sk == .nullptr_t)) {
                    if (a_sk == .nullptr_t and b_sk == .nullptr_t) return;

                    const nullptr_res = if (a_sk == .nullptr_t) a else b;
                    const other_res = if (a_sk == .nullptr_t) b else a;

                    if (other_res.qt.isPointer(p.comp)) {
                        try nullptr_res.nullToPointer(p, other_res.qt);
                        return;
                    } else if (other_res.val.isZero(p.comp)) {
                        other_res.val = .null;
                        try other_res.nullToPointer(p, nullptr_res.qt);
                        return;
                    }
                    return a.invalidBinTy(tok, b, p, original_qts);
                }

                // comparisons between floats and pointes not allowed
                if (a_sk == .none or b_sk == .none or (a_sk.isFloat() and b_sk.isPointer()) or (b_sk.isFloat() and a_sk.isPointer()))
                    return a.invalidBinTy(tok, b, p, original_qts);
                if (a_sk == .nullptr_t or b_sk == .nullptr_t) return a.invalidBinTy(tok, b, p, original_qts);

                if ((a_sk.isInt() or b_sk.isInt()) and !(a.val.isZero(p.comp) or b.val.isZero(p.comp))) {
                    try p.err(tok, .comparison_ptr_int, .{ a.qt, b.qt });
                } else if (a_sk.isPointer() and b_sk.isPointer()) {
                    if (a_sk != .void_pointer and b_sk != .void_pointer) {
                        const a_elem = a.qt.childType(p.comp);
                        const b_elem = b.qt.childType(p.comp);
                        if (!a_elem.eql(b_elem, p.comp)) {
                            try p.err(tok, .comparison_distinct_ptr, .{ a.qt, b.qt });
                            try b.castToPointer(p, a.qt);
                        }
                    } else if (a_sk == .void_pointer) {
                        try b.castToPointer(p, a.qt);
                    } else if (b_sk == .void_pointer) {
                        try a.castToPointer(p, b.qt);
                    }
                } else if (a_sk.isPointer()) {
                    try b.castToPointer(p, a.qt);
                } else {
                    assert(b_sk.isPointer());
                    try a.castToPointer(p, b.qt);
                }
            },
            .conditional => {
                // doesn't matter what we return here, as the result is ignored
                if (a.qt.is(p.comp, .void) or b.qt.is(p.comp, .void)) {
                    try a.castToVoid(p);
                    try b.castToVoid(p);
                    return;
                }

                if (a_sk == .nullptr_t and b_sk == .nullptr_t) return;

                if ((a_sk.isPointer() and b_sk.isInt()) or (a_sk.isInt() and b_sk.isPointer())) {
                    if (a.val.isZero(p.comp) or b.val.isZero(p.comp)) {
                        try a.nullToPointer(p, b.qt);
                        try b.nullToPointer(p, a.qt);
                        return;
                    }
                    const int_ty = if (a_sk.isInt()) a else b;
                    const ptr_ty = if (a_sk.isPointer()) a else b;
                    try p.err(tok, .implicit_int_to_ptr, .{ int_ty.qt, ptr_ty.qt });
                    try int_ty.castToPointer(p, ptr_ty.qt);

                    return;
                }
                if ((a_sk.isPointer() and b_sk == .nullptr_t) or (a_sk == .nullptr_t and b_sk.isPointer())) {
                    const nullptr_res = if (a_sk == .nullptr_t) a else b;
                    const ptr_res = if (a_sk == .nullptr_t) b else a;
                    try nullptr_res.nullToPointer(p, ptr_res.qt);
                    return;
                }
                if (a_sk.isPointer() and b_sk.isPointer()) return a.adjustCondExprPtrs(tok, b, p);

                if (a.qt.is(p.comp, .storage_float) and a.qt.eql(b.qt, p.comp)) return;

                if (a.qt.getRecord(p.comp) != null and b.qt.getRecord(p.comp) != null and a.qt.eql(b.qt, p.comp)) {
                    return;
                }
                return a.invalidBinTy(tok, b, p, original_qts);
            },
            .add => {
                // if both aren't arithmetic one should be pointer and the other an integer
                if (a_sk.isPointer() == b_sk.isPointer() or a_sk.isInt() == b_sk.isInt()) return a.invalidBinTy(tok, b, p, original_qts);
                try p.boundsSafetyCheckPointerArithmetic(a.qt, b.qt, tok, a.node);

                if (a_sk == .void_pointer or b_sk == .void_pointer)
                    try p.err(tok, .gnu_pointer_arith, .{});

                if (a_sk == .nullptr_t) try a.nullToPointer(p, .void_pointer);
                if (b_sk == .nullptr_t) try b.nullToPointer(p, .void_pointer);

                // Do integer promotions but nothing else
                if (a_sk.isInt()) try a.castToInt(p, a.qt.promoteInt(p.comp), tok);
                if (b_sk.isInt()) try b.castToInt(p, b.qt.promoteInt(p.comp), tok);

                // The result type is the type of the pointer operand
                if (a_sk.isInt()) a.qt = b.qt else b.qt = a.qt;
            },
            .sub => {
                // if both aren't arithmetic then either both should be pointers or just the left one.
                if (!a_sk.isPointer() or !(b_sk.isPointer() or b_sk.isInt())) return a.invalidBinTy(tok, b, p, original_qts);
                try p.boundsSafetyCheckPointerArithmetic(a.qt, b.qt, tok, a.node);

                if (a_sk == .void_pointer)
                    try p.err(tok, .gnu_pointer_arith, .{});

                if (a_sk == .nullptr_t) try a.nullToPointer(p, .void_pointer);
                if (b_sk == .nullptr_t) try b.nullToPointer(p, .void_pointer);

                if (a_sk.isPointer() and b_sk.isPointer()) {
                    const a_child_qt = a.qt.get(p.comp, .pointer).?.child;
                    const b_child_qt = b.qt.get(p.comp, .pointer).?.child;

                    if (!a_child_qt.eql(b_child_qt, p.comp)) try p.err(tok, .incompatible_pointers, .{ a.qt, b.qt });
                    if (a.qt.childType(p.comp).sizeofOrNull(p.comp) == 0) try p.err(tok, .subtract_pointers_zero_elem_size, .{a.qt.childType(p.comp)});
                    a.qt = p.comp.type_store.ptrdiff;
                }

                // Do integer promotion on b if needed
                if (b_sk.isInt()) try b.castToInt(p, b.qt.promoteInt(p.comp), tok);
            },
            else => return a.invalidBinTy(tok, b, p, original_qts),
        }
    }

    /// Decay arrays and functions and read lvalues, removing atomic types only from lvalues.
    fn lvalConversion(res: *Result, p: *Parser) Error!void {
        if (res.qt.isInvalid()) return;
        if (res.qt.is(p.comp, .func)) {
            res.val = try p.pointerValue(res.node, .zero);

            res.qt = try res.qt.decay(p.comp);
            try res.implicitCast(p, .function_to_pointer);
        } else if (res.qt.is(p.comp, .array)) {
            res.val = try p.pointerValue(res.node, .zero);

            res.qt = try res.qt.decay(p.comp);
            try res.implicitCast(p, .array_to_pointer);
        } else if (p.tree.isLval(res.node)) {
            res.qt = res.qt.unqualified();
            try res.implicitCast(p, .lval_to_rval);
            try res.atomicToNonAtomic(p);
        }
    }

    /// Perform lvalue conversion and also convert atomic rvalues to their underlying value type.
    fn valueConversion(res: *Result, p: *Parser) Error!void {
        try res.lvalConversion(p);
        try res.atomicToNonAtomic(p);
    }

    fn atomicToNonAtomic(res: *Result, p: *Parser) Error!void {
        const value_qt = res.qt.get(p.comp, .atomic) orelse return;
        res.qt = value_qt.unqualified();
        try res.implicitCast(p, .atomic_to_non_atomic);
    }

    fn castToBool(res: *Result, p: *Parser, bool_qt: QualType, tok: TokenIndex) Error!void {
        if (res.qt.isInvalid()) return;
        std.debug.assert(!bool_qt.isInvalid());

        const src_sk = res.qt.scalarKind(p.comp);
        if (res.qt.is(p.comp, .array)) {
            if (res.val.is(.bytes, p.comp)) {
                try p.err(tok, .string_literal_to_bool, .{ res.qt, bool_qt });
            } else {
                try p.err(tok, .array_address_to_bool, .{p.tokSlice(tok)});
            }
            try res.lvalConversion(p);
            res.val = .one;
            res.qt = bool_qt;
            try res.implicitCast(p, .pointer_to_bool);
        } else if (src_sk.isPointer()) {
            res.val.boolCast(p.comp);
            res.qt = bool_qt;
            try res.implicitCast(p, .pointer_to_bool);
        } else if (src_sk.isInt() and src_sk != .bool) {
            res.val.boolCast(p.comp);
            if (!src_sk.isReal()) {
                res.qt = res.qt.toReal(p.comp);
                try res.implicitCast(p, .complex_int_to_real);
            }
            res.qt = bool_qt;
            try res.implicitCast(p, .int_to_bool);
        } else if (src_sk.isFloat()) {
            const old_val = res.val;
            const value_change_kind = try res.val.floatToInt(bool_qt, p.comp);
            try res.floatToIntWarning(p, bool_qt, old_val, value_change_kind, tok);
            if (!src_sk.isReal()) {
                res.qt = res.qt.toReal(p.comp);
                try res.implicitCast(p, .complex_float_to_real);
            }
            res.qt = bool_qt;
            try res.implicitCast(p, .float_to_bool);
        }
    }

    fn castToInt(res: *Result, p: *Parser, int_qt: QualType, tok: TokenIndex) Error!void {
        return res.castToIntExtra(p, int_qt, tok, .int_value_changed);
    }

    fn castToIntExtra(res: *Result, p: *Parser, int_qt: QualType, tok: TokenIndex, overflow_diag: ?Diagnostic) Error!void {
        if (res.qt.isInvalid()) return;
        std.debug.assert(!int_qt.isInvalid());
        if (int_qt.hasIncompleteSize(p.comp)) {
            return error.ParsingFailed; // Cast to incomplete enum, diagnostic already issued
        }

        const src_sk = res.qt.scalarKind(p.comp);
        const dest_sk = int_qt.scalarKind(p.comp);

        if (src_sk == .bool) {
            res.qt = int_qt.toReal(p.comp);
            try res.implicitCast(p, .bool_to_int);
            if (!dest_sk.isReal()) {
                res.qt = int_qt;
                try res.implicitCast(p, .real_to_complex_int);
            }
        } else if (src_sk.isPointer()) {
            res.val = .{};
            res.qt = int_qt.toReal(p.comp);
            try res.implicitCast(p, .pointer_to_int);
            if (!dest_sk.isReal()) {
                res.qt = int_qt;
                try res.implicitCast(p, .real_to_complex_int);
            }
        } else if (res.qt.isFloat(p.comp)) {
            const old_val = res.val;
            const value_change_kind = try res.val.floatToInt(int_qt, p.comp);
            try res.floatToIntWarning(p, int_qt, old_val, value_change_kind, tok);
            if (src_sk.isReal() and dest_sk.isReal()) {
                res.qt = int_qt;
                try res.implicitCast(p, .float_to_int);
            } else if (src_sk.isReal()) {
                res.qt = int_qt.toReal(p.comp);
                try res.implicitCast(p, .float_to_int);
                res.qt = int_qt;
                try res.implicitCast(p, .real_to_complex_int);
            } else if (dest_sk.isReal()) {
                res.qt = res.qt.toReal(p.comp);
                try res.implicitCast(p, .complex_float_to_real);
                res.qt = int_qt;
                try res.implicitCast(p, .float_to_int);
            } else {
                res.qt = int_qt;
                try res.implicitCast(p, .complex_float_to_complex_int);
            }
        } else if (!res.qt.eql(int_qt, p.comp)) {
            const old_val = res.val;
            const value_change_kind = try res.val.intCast(int_qt, p.comp);
            switch (value_change_kind) {
                .none => {},
                .truncated => if (overflow_diag) |diag| try p.errValueChanged(tok, diag, res.*, old_val, int_qt),
                .sign_changed => try p.err(tok, .sign_conversion, .{ res.qt, int_qt }),
            }

            if (src_sk.isReal() and dest_sk.isReal()) {
                res.qt = int_qt;
                try res.implicitCast(p, .int_cast);
            } else if (src_sk.isReal()) {
                const real_int_qt = int_qt.toReal(p.comp);
                if (!res.qt.eql(real_int_qt, p.comp)) {
                    res.qt = real_int_qt;
                    try res.implicitCast(p, .int_cast);
                }
                res.qt = int_qt;
                try res.implicitCast(p, .real_to_complex_int);
            } else if (dest_sk.isReal()) {
                res.qt = res.qt.toReal(p.comp);
                try res.implicitCast(p, .complex_int_to_real);
                res.qt = int_qt;
                try res.implicitCast(p, .int_cast);
            } else {
                res.qt = int_qt;
                try res.implicitCast(p, .complex_int_cast);
            }
        }
    }

    fn floatToIntWarning(
        res: Result,
        p: *Parser,
        int_qt: QualType,
        old_val: Value,
        change_kind: Value.FloatToIntChangeKind,
        tok: TokenIndex,
    ) !void {
        switch (change_kind) {
            .none => return p.err(tok, .float_to_int, .{ res.qt, int_qt }),
            .out_of_range => return p.err(tok, .float_out_of_range, .{ res.qt, int_qt }),
            .overflow => return p.err(tok, .float_overflow_conversion, .{ res.qt, int_qt }),
            .nonzero_to_zero => return p.errValueChanged(tok, .float_zero_conversion, res, old_val, int_qt),
            .value_changed => return p.errValueChanged(tok, .float_value_changed, res, old_val, int_qt),
        }
    }

    fn castToFloat(res: *Result, p: *Parser, float_qt: QualType) Error!void {
        const src_sk = res.qt.scalarKind(p.comp);
        const dest_sk = float_qt.scalarKind(p.comp);

        if (src_sk == .bool) {
            try res.val.intToFloat(float_qt, p.comp);
            res.qt = float_qt.toReal(p.comp);
            try res.implicitCast(p, .bool_to_float);
            if (!dest_sk.isReal()) {
                res.qt = float_qt;
                try res.implicitCast(p, .real_to_complex_float);
            }
        } else if (src_sk.isInt()) {
            try res.val.intToFloat(float_qt, p.comp);
            if (src_sk.isReal() and dest_sk.isReal()) {
                res.qt = float_qt;
                try res.implicitCast(p, .int_to_float);
            } else if (src_sk.isReal()) {
                res.qt = float_qt.toReal(p.comp);
                try res.implicitCast(p, .int_to_float);
                res.qt = float_qt;
                try res.implicitCast(p, .real_to_complex_float);
            } else if (dest_sk.isReal()) {
                res.qt = res.qt.toReal(p.comp);
                try res.implicitCast(p, .complex_int_to_real);
                res.qt = float_qt;
                try res.implicitCast(p, .int_to_float);
            } else {
                res.qt = float_qt;
                try res.implicitCast(p, .complex_int_to_complex_float);
            }
        } else if (!res.qt.eql(float_qt, p.comp)) {
            try res.val.floatCast(float_qt, p.comp);
            if (src_sk.isReal() and dest_sk.isReal()) {
                res.qt = float_qt;
                try res.implicitCast(p, .float_cast);
            } else if (src_sk.isReal()) {
                if (res.qt.floatRank(p.comp) != float_qt.floatRank(p.comp)) {
                    res.qt = float_qt.toReal(p.comp);
                    try res.implicitCast(p, .float_cast);
                }
                res.qt = float_qt;
                try res.implicitCast(p, .real_to_complex_float);
            } else if (dest_sk.isReal()) {
                res.qt = res.qt.toReal(p.comp);
                try res.implicitCast(p, .complex_float_to_real);
                if (res.qt.floatRank(p.comp) != float_qt.floatRank(p.comp)) {
                    res.qt = float_qt;
                    try res.implicitCast(p, .float_cast);
                }
            } else {
                res.qt = float_qt;
                try res.implicitCast(p, .complex_float_cast);
            }
        }
    }

    /// Converts a bool or integer to a pointer
    fn castToPointer(res: *Result, p: *Parser, ptr_qt: QualType) Error!void {
        const src_sk = res.qt.scalarKind(p.comp);
        if (src_sk == .bool) {
            res.qt = ptr_qt;
            try res.implicitCast(p, .bool_to_pointer);
        } else if (src_sk.isInt()) {
            _ = try res.val.intCast(ptr_qt, p.comp);
            res.qt = ptr_qt;
            try res.implicitCast(p, .int_to_pointer);
        } else if (src_sk == .nullptr_t) {
            try res.nullToPointer(p, ptr_qt);
        } else if (src_sk.isPointer() and !res.qt.eql(ptr_qt, p.comp)) {
            if (ptr_qt.is(p.comp, .nullptr_t)) {
                res.qt = .invalid;
                return;
            }

            const src_elem = res.qt.childType(p.comp);
            const dest_elem = ptr_qt.childType(p.comp);
            res.qt = ptr_qt;

            if (dest_elem.eql(src_elem, p.comp) and
                (dest_elem.@"const" == src_elem.@"const" or dest_elem.@"const") and
                (dest_elem.@"volatile" == src_elem.@"volatile" or dest_elem.@"volatile"))
            {
                // Gaining qualifiers is a no-op.
                try res.implicitCast(p, .no_op);
            } else {
                try res.implicitCast(p, .bitcast);
            }
        }
    }

    fn castToVoid(res: *Result, p: *Parser) Error!void {
        if (!res.qt.is(p.comp, .void)) {
            res.qt = .void;
            try res.implicitCast(p, .to_void);
        }
    }

    fn nullToPointer(res: *Result, p: *Parser, ptr_ty: QualType) Error!void {
        if (!res.qt.is(p.comp, .nullptr_t) and !res.val.isZero(p.comp)) return;
        res.val = .null;
        res.qt = ptr_ty;
        try res.implicitCast(p, .null_to_pointer);
    }

    fn usualUnaryConversion(res: *Result, p: *Parser, tok: TokenIndex) Error!void {
        if (res.qt.isInvalid()) return;
        try res.atomicToNonAtomic(p);
        if (res.qt.isFloat(p.comp)) fp_eval: {
            const eval_method = p.comp.langopts.fp_eval_method orelse break :fp_eval;
            switch (eval_method) {
                .source => {},
                .indeterminate => unreachable,
                .double => {
                    if (res.qt.floatRank(p.comp) < QualType.double.floatRank(p.comp)) {
                        var res_qt: QualType = .double;
                        if (res.qt.is(p.comp, .complex)) res_qt = try res_qt.toComplex(p.comp);
                        return res.castToFloat(p, res_qt);
                    }
                },
                .extended => {
                    if (res.qt.floatRank(p.comp) < QualType.long_double.floatRank(p.comp)) {
                        var res_qt: QualType = .long_double;
                        if (res.qt.is(p.comp, .complex)) res_qt = try res_qt.toComplex(p.comp);
                        return res.castToFloat(p, res_qt);
                    }
                },
            }
        }

        if (!p.comp.langopts.use_native_half_type) {
            if (res.qt.get(p.comp, .float)) |float_ty| {
                if (float_ty == .fp16) {
                    return res.castToFloat(p, .float);
                }
            }
        }

        if (res.qt.isInt(p.comp)) {
            if (p.tree.bitfieldWidth(res.node, true)) |width| {
                if (res.qt.promoteBitfield(p.comp, width)) |promotion_ty| {
                    return res.castToInt(p, promotion_ty, tok);
                }
            }
            return res.castToInt(p, res.qt.promoteInt(p.comp), tok);
        }
    }

    fn usualArithmeticConversion(a: *Result, b: *Result, p: *Parser, tok: TokenIndex) Error!void {
        try a.usualUnaryConversion(p, tok);
        try b.usualUnaryConversion(p, tok);

        // if either is a float cast to that type
        const a_float = a.qt.isFloat(p.comp);
        const b_float = b.qt.isFloat(p.comp);
        if (a_float and b_float) {
            const a_complex = a.qt.is(p.comp, .complex);
            const b_complex = b.qt.is(p.comp, .complex);
            const a_rank = a.qt.floatRank(p.comp);
            const b_rank = b.qt.floatRank(p.comp);
            if ((a_rank >= QualType.decimal_float_rank) != (b_rank >= QualType.decimal_float_rank)) {
                try p.err(tok, .mixing_decimal_floats, .{});
                return;
            }

            const res_qt = if (a_rank > b_rank)
                (if (!a_complex and b_complex)
                    try a.qt.toComplex(p.comp)
                else
                    a.qt)
            else
                (if (!b_complex and a_complex)
                    try b.qt.toComplex(p.comp)
                else
                    b.qt);

            try a.castToFloat(p, res_qt);
            try b.castToFloat(p, res_qt);
            return;
        } else if (a_float) {
            try b.castToFloat(p, a.qt);
            return;
        } else if (b_float) {
            try a.castToFloat(p, b.qt);
            return;
        }

        if (a.qt.eql(b.qt, p.comp)) {
            // cast to promoted type
            try a.castToInt(p, a.qt, tok);
            try b.castToInt(p, b.qt, tok);
            return;
        }

        const a_real = a.qt.toReal(p.comp);
        const b_real = b.qt.toReal(p.comp);

        const type_order = a.qt.intRankOrder(b.qt, p.comp);
        const a_signed = a.qt.signedness(p.comp) == .signed;
        const b_signed = b.qt.signedness(p.comp) == .signed;

        var target_qt: QualType = .invalid;
        if (a_signed == b_signed) {
            // If both have the same sign, use higher-rank type.
            target_qt = switch (type_order) {
                .lt => b.qt,
                .eq, .gt => a_real,
            };
        } else if (type_order != if (a_signed) std.math.Order.gt else std.math.Order.lt) {
            // Only one is signed; and the unsigned type has rank >= the signed type
            // Use the unsigned type
            target_qt = if (b_signed) a_real else b_real;
        } else if (a_real.bitSizeof(p.comp) != b_real.bitSizeof(p.comp)) {
            // Signed type is higher rank and sizes are not equal
            // Use the signed type
            target_qt = if (a_signed) a_real else b_real;
        } else {
            // Signed type is higher rank but same size as unsigned type
            // e.g. `long` and `unsigned` on x86-linux-gnu
            // Use unsigned version of the signed type
            target_qt = if (a_signed) try a_real.makeIntUnsigned(p.comp) else try b_real.makeIntUnsigned(p.comp);
        }

        if (a.qt.is(p.comp, .complex) or b.qt.is(p.comp, .complex)) {
            target_qt = try target_qt.toComplex(p.comp);
        }

        if (target_qt.is(p.comp, .complex)) {
            // TODO implement complex int values
            try a.saveValue(p);
            try b.saveValue(p);
        }
        try a.castToInt(p, target_qt, tok);
        try b.castToInt(p, target_qt, tok);
    }

    fn invalidBinTy(a: *Result, tok: TokenIndex, b: *Result, p: *Parser, original_qts: [2]QualType) Error!void {
        try p.err(tok, .invalid_bin_types, .{ original_qts[0], original_qts[1] });
        a.val = .{};
        b.val = .{};
        a.qt = .invalid;
    }

    fn shouldEval(a: *Result, b: *Result, p: *Parser, eval: bool) Error!bool {
        if (!eval) return false;
        if (a.val.opt_ref != .none and b.val.opt_ref != .none)
            return true;

        try a.saveValue(p);
        try b.saveValue(p);
        return false;
    }

    /// Saves value and replaces it with `.unavailable`.
    fn saveValue(res: *Result, p: *Parser) !void {
        try res.putValue(p);
        res.val = .{};
    }

    /// Saves value without altering the result.
    fn putValue(res: *const Result, p: *Parser) !void {
        if (res.val.opt_ref == .none or res.val.opt_ref == .null) return;
        try p.tree.value_map.put(p.comp.gpa, res.node, res.val);
    }

    fn castType(res: *Result, p: *Parser, dest_qt: QualType, operand_tok: TokenIndex, l_paren: TokenIndex) !void {
        if (res.qt.isInvalid()) {
            res.val = .{};
            return;
        } else if (dest_qt.isInvalid()) {
            res.val = .{};
            res.qt = .invalid;
            return;
        }
        try res.atomicToNonAtomic(p);
        var cast_kind: Node.Cast.Kind = undefined;

        const dest_sk = dest_qt.scalarKind(p.comp);
        const src_sk = res.qt.scalarKind(p.comp);

        const dest_vec = dest_qt.is(p.comp, .vector);
        const src_vec = res.qt.is(p.comp, .vector);

        if (dest_qt.get(p.comp, .atomic)) |value_qt| {
            try res.castType(p, value_qt, operand_tok, l_paren);
            if (p.comp.langopts.standard.atLeast(.c23)) {
                if (dest_qt.isQualified()) try p.err(l_paren, .qual_cast, .{dest_qt});
                return;
            }
            cast_kind = .non_atomic_to_atomic;
        } else if (dest_qt.is(p.comp, .void)) {
            // everything can cast to void
            cast_kind = .to_void;
            res.val = .{};
        } else if (res.qt.is(p.comp, .void)) {
            try p.err(operand_tok, .invalid_cast_operand_type, .{res.qt});
            return error.ParsingFailed;
        } else if (dest_qt.is(p.comp, .storage_float) or res.qt.is(p.comp, .storage_float)) {
            if (dest_qt.is(p.comp, .storage_float) and dest_qt.eql(res.qt, p.comp)) {
                cast_kind = .no_op;
            } else if (dest_qt.is(p.comp, .storage_float)) {
                try p.err(l_paren, .invalid_cast_type, .{dest_qt});
                return error.ParsingFailed;
            } else {
                try p.err(operand_tok, .invalid_cast_operand_type, .{res.qt});
                return error.ParsingFailed;
            }
        } else if (dest_vec and src_vec) {
            if (dest_qt.eql(res.qt, p.comp)) {
                cast_kind = .no_op;
            } else if (dest_qt.sizeCompare(res.qt, p.comp) == .eq) {
                cast_kind = .bitcast;
            } else {
                try p.err(l_paren, .invalid_vec_conversion, .{ dest_qt, res.qt });
                return error.ParsingFailed;
            }
        } else if (dest_vec or src_vec) {
            const non_vec_sk = if (dest_vec) src_sk else dest_sk;
            const vec_qt = if (dest_vec) dest_qt else res.qt;
            const non_vec_qt = if (dest_vec) res.qt else dest_qt;
            const non_vec_tok = if (dest_vec) operand_tok else l_paren;
            if (non_vec_sk == .none) {
                try p.err(non_vec_tok, .invalid_cast_operand_type, .{non_vec_qt});
                return error.ParsingFailed;
            } else if (!non_vec_sk.isInt()) {
                try p.err(non_vec_tok, .invalid_vec_conversion_scalar, .{ vec_qt, non_vec_qt });
                return error.ParsingFailed;
            } else if (dest_qt.sizeCompare(res.qt, p.comp) != .eq) {
                try p.err(non_vec_tok, .invalid_vec_conversion_int, .{ vec_qt, non_vec_qt });
                return error.ParsingFailed;
            } else {
                cast_kind = .bitcast;
            }
        } else if (dest_sk == .nullptr_t) {
            res.val = .{};
            if (src_sk == .nullptr_t) {
                cast_kind = .no_op;
            } else {
                try p.err(l_paren, .invalid_object_cast, .{ res.qt, dest_qt });
                return error.ParsingFailed;
            }
        } else if (src_sk == .nullptr_t) {
            if (dest_sk == .bool) {
                try res.nullToPointer(p, res.qt);
                res.val.boolCast(p.comp);
                res.qt = .bool;
                try res.implicitCast(p, .pointer_to_bool);
                try res.saveValue(p);
            } else if (dest_sk.isPointer()) {
                try res.nullToPointer(p, dest_qt);
            } else {
                try p.err(l_paren, .invalid_object_cast, .{ res.qt, dest_qt });
                return error.ParsingFailed;
            }
            cast_kind = .no_op;
        } else if (res.val.isZero(p.comp) and dest_sk.isPointer()) {
            cast_kind = .null_to_pointer;
        } else if (dest_sk != .none) cast: {
            if (dest_sk.isFloat() and src_sk.isPointer()) {
                try p.err(l_paren, .invalid_cast_to_float, .{dest_qt});
                return error.ParsingFailed;
            } else if ((src_sk.isFloat() or !src_sk.isReal()) and dest_sk.isPointer()) {
                try p.err(l_paren, .invalid_cast_to_pointer, .{res.qt});
                return error.ParsingFailed;
            }

            if (dest_qt.eql(res.qt, p.comp)) {
                cast_kind = .no_op;
            } else if (dest_sk == .bool) {
                if (src_sk.isPointer()) {
                    cast_kind = .pointer_to_bool;
                } else if (src_sk.isInt()) {
                    if (!src_sk.isReal()) {
                        res.qt = res.qt.toReal(p.comp);
                        try res.implicitCast(p, .complex_int_to_real);
                    }
                    cast_kind = .int_to_bool;
                } else if (src_sk.isFloat()) {
                    if (!src_sk.isReal()) {
                        res.qt = res.qt.toReal(p.comp);
                        try res.implicitCast(p, .complex_float_to_real);
                    }
                    cast_kind = .float_to_bool;
                }
            } else if (dest_sk.isInt()) {
                if (src_sk == .bool) {
                    if (!dest_sk.isReal()) {
                        res.qt = dest_qt.toReal(p.comp);
                        try res.implicitCast(p, .bool_to_int);
                        cast_kind = .real_to_complex_int;
                    } else {
                        cast_kind = .bool_to_int;
                    }
                } else if (src_sk.isInt()) {
                    if (src_sk.isReal() and dest_sk.isReal()) {
                        cast_kind = .int_cast;
                    } else if (src_sk.isReal()) {
                        res.qt = dest_qt.toReal(p.comp);
                        try res.implicitCast(p, .int_cast);
                        cast_kind = .real_to_complex_int;
                    } else if (dest_sk.isReal()) {
                        res.qt = res.qt.toReal(p.comp);
                        try res.implicitCast(p, .complex_int_to_real);
                        cast_kind = .int_cast;
                    } else {
                        cast_kind = .complex_int_cast;
                    }
                } else if (src_sk.isPointer()) {
                    res.val = .{};
                    if (!dest_sk.isReal()) {
                        res.qt = dest_qt.toReal(p.comp);
                        try res.implicitCast(p, .pointer_to_int);
                        cast_kind = .real_to_complex_int;
                    } else {
                        cast_kind = .pointer_to_int;
                    }
                } else if (src_sk.isReal() and dest_sk.isReal()) {
                    cast_kind = .float_to_int;
                } else if (src_sk.isReal()) {
                    res.qt = dest_qt.toReal(p.comp);
                    try res.implicitCast(p, .float_to_int);
                    cast_kind = .real_to_complex_int;
                } else if (dest_sk.isReal()) {
                    res.qt = res.qt.toReal(p.comp);
                    try res.implicitCast(p, .complex_float_to_real);
                    cast_kind = .float_to_int;
                } else {
                    cast_kind = .complex_float_to_complex_int;
                }
            } else if (dest_sk.isPointer()) {
                if (src_sk.isPointer()) {
                    cast_kind = .bitcast;
                } else if (src_sk == .bool) {
                    cast_kind = .bool_to_pointer;
                } else if (src_sk.isInt()) {
                    if (!src_sk.isReal()) {
                        res.qt = res.qt.toReal(p.comp);
                        try res.implicitCast(p, .complex_int_to_real);
                    }
                    cast_kind = .int_to_pointer;
                } else if (res.qt.is(p.comp, .array)) {
                    cast_kind = .array_to_pointer;
                } else if (res.qt.is(p.comp, .func)) {
                    cast_kind = .function_to_pointer;
                } else {
                    try p.err(operand_tok, .invalid_cast_operand_type, .{res.qt});
                    return error.ParsingFailed;
                }
            } else if (dest_sk.isFloat()) {
                if (src_sk == .bool) {
                    if (!dest_sk.isReal()) {
                        res.qt = dest_qt.toReal(p.comp);
                        try res.implicitCast(p, .bool_to_float);
                        cast_kind = .real_to_complex_float;
                    } else {
                        cast_kind = .bool_to_float;
                    }
                } else if (src_sk.isInt()) {
                    if (src_sk.isReal() and dest_sk.isReal()) {
                        cast_kind = .int_to_float;
                    } else if (src_sk.isReal()) {
                        res.qt = dest_qt.toReal(p.comp);
                        try res.implicitCast(p, .int_to_float);
                        cast_kind = .real_to_complex_float;
                    } else if (dest_sk.isReal()) {
                        res.qt = res.qt.toReal(p.comp);
                        try res.implicitCast(p, .complex_int_to_real);
                        cast_kind = .int_to_float;
                    } else {
                        cast_kind = .complex_int_to_complex_float;
                    }
                } else if (src_sk.isReal() and dest_sk.isReal()) {
                    cast_kind = .float_cast;
                } else if (src_sk.isReal()) {
                    res.qt = dest_qt.toReal(p.comp);
                    try res.implicitCast(p, .float_cast);
                    cast_kind = .real_to_complex_float;
                } else if (dest_sk.isReal()) {
                    res.qt = res.qt.toReal(p.comp);
                    try res.implicitCast(p, .complex_float_to_real);
                    cast_kind = .float_cast;
                } else {
                    cast_kind = .complex_float_cast;
                }
            }
            if (res.val.opt_ref == .none) break :cast;

            const src_int = src_sk.isInt() or src_sk.isPointer();
            const dest_int = dest_sk.isInt() or dest_sk.isPointer();
            if (dest_sk == .bool) {
                res.val.boolCast(p.comp);
            } else if (src_sk.isFloat() and dest_int) {
                if (dest_qt.hasIncompleteSize(p.comp)) {
                    try p.err(l_paren, .cast_to_incomplete_type, .{dest_qt});
                    return error.ParsingFailed;
                }
                // Explicit cast, no conversion warning
                _ = try res.val.floatToInt(dest_qt, p.comp);
            } else if (dest_sk.isFloat() and src_int) {
                try res.val.intToFloat(dest_qt, p.comp);
            } else if (dest_sk.isFloat() and src_sk.isFloat()) {
                try res.val.floatCast(dest_qt, p.comp);
            } else if (src_int and dest_int) {
                if (dest_qt.hasIncompleteSize(p.comp)) {
                    try p.err(l_paren, .cast_to_incomplete_type, .{dest_qt});
                    return error.ParsingFailed;
                }
                _ = try res.val.intCast(dest_qt, p.comp);
            }
        } else if (dest_qt.eql(res.qt, p.comp)) {
            if (dest_qt.hasIncompleteSize(p.comp)) {
                try p.err(l_paren, .cast_to_incomplete_type, .{dest_qt});
                return error.ParsingFailed;
            }
            try p.err(l_paren, .cast_to_same_type, .{dest_qt});
            cast_kind = .no_op;
        } else if (dest_qt.get(p.comp, .@"union")) |union_ty| {
            if (union_ty.layout == null) {
                try p.err(l_paren, .cast_to_incomplete_type, .{dest_qt});
                return error.ParsingFailed;
            }

            for (union_ty.fields) |field| {
                if (field.qt.eql(res.qt, p.comp)) {
                    cast_kind = .union_cast;
                    try p.err(l_paren, .gnu_union_cast, .{});
                    break;
                }
            } else {
                try p.err(l_paren, .invalid_union_cast, .{res.qt});
                return error.ParsingFailed;
            }
        } else {
            try p.err(l_paren, .invalid_cast_type, .{dest_qt});
            return error.ParsingFailed;
        }

        if (dest_qt.isQualified()) try p.err(l_paren, .qual_cast, .{dest_qt});
        if (dest_sk.isInt() and src_sk.isPointer() and dest_qt.sizeCompare(res.qt, p.comp) == .lt) {
            try p.err(l_paren, .cast_to_smaller_int, .{ dest_qt, res.qt });
        }

        res.qt = dest_qt.unqualified();
        res.node = try p.addNode(.{
            .cast = .{
                .l_paren = l_paren,
                .qt = res.qt,
                .operand = res.node,
                .kind = cast_kind,
                .implicit = false,
            },
        });
    }

    fn intFitsInType(res: Result, p: *Parser, ty: QualType) !bool {
        const max_int = try Value.maxInt(ty, p.comp);
        const min_int = try Value.minInt(ty, p.comp);
        return res.val.compare(.lte, max_int, p.comp) and
            (res.qt.signedness(p.comp) == .unsigned or res.val.compare(.gte, min_int, p.comp));
    }

    const CoerceContext = union(enum) {
        assign,
        init,
        ret,
        arg: ?TokenIndex,
        test_coerce,

        fn note(c: CoerceContext, p: *Parser) !void {
            switch (c) {
                .arg => |opt_tok| if (opt_tok) |tok| try p.err(tok, .parameter_here, .{}),
                .test_coerce => unreachable,
                else => {},
            }
        }
    };

    /// Perform assignment-like coercion to `dest_ty`.
    fn coerce(res: *Result, p: *Parser, dest_ty: QualType, tok: TokenIndex, c: CoerceContext) Error!void {
        if (dest_ty.isInvalid()) {
            res.qt = .invalid;
            return;
        }
        return res.coerceExtra(p, dest_ty, tok, c) catch |er| switch (er) {
            error.CoercionFailed => unreachable,
            else => |e| return e,
        };
    }

    fn coerceExtra(
        res: *Result,
        p: *Parser,
        dest_qt: QualType,
        tok: TokenIndex,
        c: CoerceContext,
    ) (Error || error{CoercionFailed})!void {
        // Subject of the coercion does not need to be qualified.
        const src_original_qt = res.qt;
        switch (c) {
            .init, .ret, .assign => try res.lvalConversion(p),
            else => {},
        }
        if (res.qt.isInvalid()) return;
        try res.atomicToNonAtomic(p);
        if (dest_qt.get(p.comp, .atomic)) |value_qt| {
            try res.coerceExtra(p, value_qt, tok, c);
            if (!res.qt.eql(value_qt, p.comp)) return error.ParsingFailed;
            res.qt = dest_qt.unqualified();
            return res.implicitCast(p, .non_atomic_to_atomic);
        }
        const dest_unqual = dest_qt.unqualified();
        const dest_sk = dest_unqual.scalarKind(p.comp);
        const src_sk = res.qt.scalarKind(p.comp);

        if (dest_unqual.is(p.comp, .storage_float) and dest_unqual.eql(res.qt, p.comp)) {
            return;
        }
        if (c == .assign) {
            const base_type = dest_unqual.base(p.comp);
            switch (base_type.type) {
                .array => return p.err(tok, .array_not_assignable, .{dest_qt}),
                .func => return p.err(tok, .non_object_not_assignable, .{dest_qt}),
                else => if (base_type.qt.hasIncompleteSize(p.comp)) {
                    return p.err(tok, .incomplete_type_not_assignable, .{dest_qt});
                },
            }
        }

        const dest_opt_vec = dest_qt.get(p.comp, .vector);
        const res_opt_vec = res.qt.get(p.comp, .vector);

        if (dest_opt_vec != null and res_opt_vec != null) {
            const dest_vector = dest_opt_vec.?;
            const res_vector = res_opt_vec.?;

            if (dest_vector.eql(res_vector, p.comp, true)) return;
            if (dest_unqual.sizeCompare(res.qt, p.comp) == .eq) {
                res.qt = dest_unqual;
                return res.implicitCast(p, .bitcast);
            }
        } else if (dest_sk == .nullptr_t) {
            if (src_sk == .nullptr_t) return;
        } else if (dest_sk == .bool) {
            if (src_sk != .none and src_sk != .nullptr_t) {
                // this is ridiculous but it's what clang does
                try res.castToBool(p, dest_unqual, tok);
                return;
            }
        } else if (dest_sk.isInt()) {
            if (src_sk.isInt() or src_sk.isFloat()) {
                try res.castToInt(p, dest_unqual, tok);
                return;
            } else if (src_sk.isPointer() and src_sk != .block_pointer) {
                if (c == .test_coerce) return error.CoercionFailed;
                try p.err(tok, .implicit_ptr_to_int, .{ src_original_qt, dest_unqual });
                try c.note(p);
                try res.castToInt(p, dest_unqual, tok);
                return;
            }
        } else if (dest_sk.isFloat()) {
            if (src_sk.isInt() or src_sk.isFloat()) {
                try res.castToFloat(p, dest_unqual);
                return;
            }
        } else if (dest_unqual.is(p.comp, .storage_float)) {
            // Storage floats are copy-only; conversions from other scalar types
            // are diagnosed by the common switch statement below this
            // large if/else block
        } else if (dest_sk.isPointer() and dest_sk != .block_pointer) {
            if (src_sk == .nullptr_t or res.val.isZero(p.comp)) {
                try res.nullToPointer(p, dest_unqual);
                return;
            } else if (src_sk.isInt() and src_sk.isReal()) {
                if (c == .test_coerce) return error.CoercionFailed;
                try p.err(tok, .implicit_int_to_ptr, .{ src_original_qt, dest_unqual });
                try c.note(p);
                try res.castToPointer(p, dest_unqual);
                return;
            } else if (src_sk == .void_pointer or dest_unqual.eql(res.qt, p.comp)) {
                return res.castToPointer(p, dest_unqual);
            } else if (dest_sk == .void_pointer and src_sk.isPointer()) {
                return res.castToPointer(p, dest_unqual);
            } else if (src_sk.isPointer() and src_sk != .block_pointer) {
                const src_child = res.qt.childType(p.comp);
                const dest_child = dest_unqual.childType(p.comp);
                if (src_child.eql(dest_child, p.comp)) {
                    if ((src_child.@"const" and !dest_child.@"const") or
                        (src_child.@"volatile" and !dest_child.@"volatile") or
                        (src_child.restrict and !dest_child.restrict))
                    {
                        const data: struct { diag: Diagnostic, qts: [2]QualType } = switch (c) {
                            .assign => .{ .diag = .ptr_assign_discards_quals, .qts = .{ dest_qt, src_original_qt } },
                            .init => .{ .diag = .ptr_init_discards_quals, .qts = .{ dest_qt, src_original_qt } },
                            .ret => .{ .diag = .ptr_ret_discards_quals, .qts = .{ src_original_qt, dest_qt } },
                            .arg => .{ .diag = .ptr_arg_discards_quals, .qts = .{ src_original_qt, dest_qt } },
                            .test_coerce => return error.CoercionFailed,
                        };
                        try p.err(tok, data.diag, .{ data.qts[0], data.qts[1] });
                    }
                    try res.castToPointer(p, dest_unqual);
                    return;
                }

                const different_sign_only = src_child.sameRankDifferentSign(dest_child, p.comp);
                switch (c) {
                    .assign => try p.err(tok, if (different_sign_only) .incompatible_ptr_assign_sign else .incompatible_ptr_assign, .{ dest_qt, src_original_qt }),
                    .init => try p.err(tok, if (different_sign_only) .incompatible_ptr_init_sign else .incompatible_ptr_init, .{ dest_qt, src_original_qt }),
                    .ret => try p.err(tok, if (different_sign_only) .incompatible_return_sign else .incompatible_return, .{ src_original_qt, dest_qt }),
                    .arg => try p.err(tok, if (different_sign_only) .incompatible_ptr_arg_sign else .incompatible_ptr_arg, .{ src_original_qt, dest_qt }),
                    .test_coerce => return error.CoercionFailed,
                }
                try c.note(p);

                res.qt = dest_unqual;
                return res.implicitCast(p, .bitcast);
            } else if (src_sk == .block_pointer) {
                try p.err(tok, .incompatible_assign, .{ dest_qt, src_original_qt });
                try c.note(p);
                return;
            }
        } else if (dest_unqual.getRecord(p.comp) != null) {
            if (dest_unqual.eql(res.qt, p.comp)) {
                return; // ok
            }

            if (c == .arg) if (dest_unqual.get(p.comp, .@"union")) |union_ty| {
                if (dest_unqual.hasAttribute(&p.tree, .transparent_union)) transparent_union: {
                    res.coerceExtra(p, union_ty.fields[0].qt, tok, .test_coerce) catch |er| switch (er) {
                        error.CoercionFailed => break :transparent_union,
                        else => |e| return e,
                    };
                    res.node = try p.addNode(.{ .union_init_expr = .{
                        .field_index = 0,
                        .initializer = res.node,
                        .l_brace_tok = tok,
                        .union_qt = dest_unqual,
                    } });
                    res.qt = dest_unqual;
                    return;
                }
            };
        } else if (dest_unqual.is(p.comp, .vector)) {
            if (dest_unqual.eql(res.qt, p.comp)) {
                return; // ok
            }
        } else if (dest_sk == .block_pointer) {
            if (src_sk == .nullptr_t or res.val.isZero(p.comp)) {
                try res.nullToPointer(p, dest_unqual);
                return; // ok
            } else if (src_sk == .void_pointer) {
                try res.implicitCast(p, .bitcast);
                return; // ok
            } else if (dest_unqual.eql(res.qt, p.comp)) {
                return; // ok
            }
        } else {
            if (c == .test_coerce) {
                return error.CoercionFailed;
            }
            // This case should not be possible and an error should have already been emitted but we
            // might still have attempted to parse further so return error.ParsingFailed here to stop.
            return error.ParsingFailed;
        }

        switch (c) {
            .assign => try p.err(tok, .incompatible_assign, .{ dest_unqual, res.qt }),
            .init => try p.err(tok, .incompatible_init, .{ dest_unqual, res.qt }),
            .ret => try p.err(tok, .incompatible_return, .{ res.qt, dest_unqual }),
            .arg => try p.err(tok, .incompatible_arg, .{ res.qt, dest_unqual }),
            .test_coerce => return error.CoercionFailed,
        }
        try c.note(p);
    }
};

fn expect(p: *Parser, comptime func: fn (*Parser) Error!?Result) Error!Result {
    return p.expectResult(try func(p));
}

fn expectWithClosing(p: *Parser, comptime func: fn (*Parser) Error!?Result, closing: Token.Id) Error!Result {
    const opt_res = func(p) catch |er| {
        if (er == error.ParsingFailed) p.skipTo(closing);
        return er;
    };
    return opt_res orelse {
        try p.err(p.tok_i, .expected_expr, .{});
        p.skipTo(closing);
        return error.ParsingFailed;
    };
}

fn expectResult(p: *Parser, res: ?Result) Error!Result {
    return res orelse {
        try p.err(p.tok_i, .expected_expr, .{});
        return error.ParsingFailed;
    };
}

fn expr(p: *Parser) Error!?Result {
    return p.binaryExpr(.any, true);
}

fn assignExpr(p: *Parser) Error!?Result {
    return p.binaryExpr(.assign, true);
}

/// Returns a parse error if the expression is not an integer constant
/// integerConstExpr : constExpr
fn integerConstExpr(p: *Parser, decl_folding: ConstDeclFoldingMode) Error!Result {
    const start = p.tok_i;
    const res = try p.constExpr(decl_folding);
    if (!res.qt.isInvalid() and !res.qt.isRealInt(p.comp)) {
        try p.err(start, .expected_integer_constant_expr, .{});
        return error.ParsingFailed;
    }
    return res;
}

/// Caller is responsible for issuing a diagnostic if result is invalid/unavailable
/// constExpr : condExpr
fn constExpr(p: *Parser, decl_folding: ConstDeclFoldingMode) Error!Result {
    const const_decl_folding = p.const_decl_folding;
    defer p.const_decl_folding = const_decl_folding;
    p.const_decl_folding = decl_folding;

    const res = try p.expect(assignExpr);

    if (res.qt.isInvalid() or res.val.opt_ref == .none) return res;

    try res.putValue(p);
    return res;
}

fn unwrapNestedOperation(p: *Parser, node_idx: Node.Index) ?Node.DeclRef {
    return loop: switch (node_idx.get(&p.tree)) {
        inline .array_access_expr,
        .member_access_ptr_expr,
        .member_access_expr,
        => |memb_or_arr_access| continue :loop memb_or_arr_access.base.get(&p.tree),
        .cast => |cast| {
            if (!cast.implicit) return null;
            continue :loop cast.operand.get(&p.tree);
        },
        .paren_expr,
        .pre_inc_expr,
        .post_inc_expr,
        .pre_dec_expr,
        .post_dec_expr,
        => |unary| continue :loop unary.operand.get(&p.tree),
        .sub_expr,
        .add_expr,
        => |bin| continue :loop bin.lhs.get(&p.tree),
        .call_expr => |call| continue :loop call.callee.get(&p.tree),
        .decl_ref_expr => |decl_ref| decl_ref,
        else => null,
    };
}

fn issueDeclaredConstHereNote(p: *Parser, decl_ref: Tree.Node.DeclRef, var_name: []const u8) Compilation.Error!void {
    const location = switch (decl_ref.decl.get(&p.tree)) {
        .variable => |variable| variable.name_tok,
        .param => |param| param.name_tok,
        else => return,
    };
    try p.err(location, .declared_const_here, .{var_name});
}

fn issueBoundsDeclaredHereNote(p: *Parser, decl_ref: Tree.Node.DeclRef, var_name: []const u8, bounds: Type.Pointer.Bounds) Compilation.Error!void {
    const location = switch (decl_ref.decl.get(&p.tree)) {
        .variable => |variable| variable.name_tok,
        .param => |param| param.name_tok,
        else => return,
    };
    try p.err(location, .pointer_bounds_declared_here, .{ var_name, @tagName(bounds) });
}

fn issueConstAssignmentDiagnostics(p: *Parser, node_idx: Node.Index, tok: TokenIndex) Compilation.Error!void {
    if (p.unwrapNestedOperation(node_idx)) |unwrapped| {
        const name = p.tokSlice(unwrapped.name_tok);
        try p.err(tok, .const_var_assignment, .{ name, unwrapped.qt });
        try p.issueDeclaredConstHereNote(unwrapped, name);
    } else if (node_idx.get(&p.tree) == .cast) {
        try p.err(tok, .cast_not_assignable, .{});
    } else {
        try p.err(tok, .not_assignable, .{});
    }
}

/// expr : assignExpr (',' assignExpr)*
/// assignExpr
///  : condExpr
///  | unExpr ('=' | '*=' | '/=' | '%=' | '+=' | '-=' | '<<=' | '>>=' | '&=' | '^=' | '|=') assignExpr
/// condExpr : lorExpr ('?' expression? ':' condExpr)?
/// lorExpr : landExpr ('||' landExpr)*
/// landExpr : orExpr ('&&' orExpr)*
/// orExpr : xorExpr ('|' xorExpr)*
/// xorExpr : andExpr ('^' andExpr)*
/// andExpr : eqExpr ('&' eqExpr)*
/// eqExpr : compExpr (('==' | '!=') compExpr)*
/// compExpr : shiftExpr (('<' | '<=' | '>' | '>=') shiftExpr)*
/// shiftExpr : addExpr (('<<' | '>>') addExpr)*
/// addExpr : mulExpr (('+' | '-') mulExpr)*
/// mulExpr : unExpr (('*' | '/' | '%') unExpr)*´
fn binaryExpr(p: *Parser, min_prec: Token.Precedence, eval: bool) Error!?Result {
    var prev_errors = p.diagnostics.errors;

    var lhs = try p.unExpr(eval) orelse {
        if (min_prec.lt(.comma) and p.tok_ids[p.tok_i] == .comma) {
            try p.err(p.tok_i, .expected_expr, .{});
            return error.ParsingFailed;
        }
        return null;
    };

    while (true) {
        var op_prec = Token.precedence[@backingInt(p.tok_ids[p.tok_i])];
        if (op_prec.lt(min_prec)) {
            return lhs;
        }

        const operator = p.tok_i;
        p.tok_i += 1;

        // Special handling for binary conditionals.
        if (op_prec == .conditional and p.eatToken(.colon) != null) op_prec = .binary_conditional;

        const eval_rhs = switch (op_prec) {
            .bool_and, .conditional => if (lhs.val.opt_ref != .none) eval and lhs.val.toBool(p.comp) else eval,
            .bool_or, .binary_conditional => if (lhs.val.opt_ref != .none) eval and !lhs.val.toBool(p.comp) else eval,
            else => eval,
        };
        var rhs = try p.expectResult(try p.binaryExpr(op_prec.next(min_prec), eval_rhs));

        switch (op_prec) {
            _ => unreachable,
            .comma => {
                try p.diagnoseUnusedValue(lhs.node, prev_errors);
                prev_errors = p.diagnostics.total;

                try lhs.lvalConversion(p);
                try rhs.lvalConversion(p);
                lhs.val = rhs.val;
                lhs.qt = rhs.qt;
                try lhs.bin(p, .comma_expr, rhs, operator);
            },
            .assign => {
                const tag: std.meta.Tag(Node) = switch (p.tok_ids[operator]) {
                    .equal => .assign_expr,
                    .asterisk_equal => .mul_assign_expr,
                    .slash_equal => .div_assign_expr,
                    .percent_equal => .mod_assign_expr,
                    .plus_equal => .add_assign_expr,
                    .minus_equal => .sub_assign_expr,
                    .angle_bracket_angle_bracket_left_equal => .shl_assign_expr,
                    .angle_bracket_angle_bracket_right_equal => .shr_assign_expr,
                    .ampersand_equal => .bit_and_assign_expr,
                    .caret_equal => .bit_xor_assign_expr,
                    .pipe_equal => .bit_or_assign_expr,
                    else => unreachable,
                };

                var is_const: bool = undefined;
                if (!p.tree.isLvalExtra(lhs.node, &is_const) or is_const) {
                    try p.issueConstAssignmentDiagnostics(lhs.node, operator);
                    lhs.qt = .invalid;
                }
                lhs.val = .{};

                if (tag == .assign_expr) {
                    try rhs.coerce(p, lhs.qt, operator, .assign);

                    try lhs.bin(p, tag, rhs, operator);
                    continue;
                }

                var lhs_dummy = lhs;
                try lhs_dummy.un(p, .compound_assign_dummy_expr, operator);

                switch (tag) {
                    .mul_assign_expr,
                    .div_assign_expr,
                    .mod_assign_expr,
                    => {
                        try lhs_dummy.adjustTypes(operator, &rhs, p, if (tag == .mod_assign_expr) .integer else .arithmetic);
                        if (eval and !lhs.qt.isInvalid() and rhs.val.isZero(p.comp) and lhs_dummy.qt.isInt(p.comp)) {
                            switch (tag) {
                                .div_assign_expr => try p.err(operator, .division_by_zero, .{"division"}),
                                .mod_assign_expr => try p.err(operator, .division_by_zero, .{"remainder"}),
                                else => {},
                            }
                        }
                    },
                    .sub_assign_expr => try lhs_dummy.adjustTypes(operator, &rhs, p, .sub),
                    .add_assign_expr => try lhs_dummy.adjustTypes(operator, &rhs, p, .add),
                    .shl_assign_expr,
                    .shr_assign_expr,
                    .bit_and_assign_expr,
                    .bit_xor_assign_expr,
                    .bit_or_assign_expr,
                    => try lhs_dummy.adjustTypes(operator, &rhs, p, .integer),
                    else => unreachable,
                }

                const non_assign_tag: std.meta.Tag(Node) = switch (tag) {
                    .mul_assign_expr => .mul_expr,
                    .div_assign_expr => .div_expr,
                    .mod_assign_expr => .mod_expr,
                    .add_assign_expr => .add_expr,
                    .sub_assign_expr => .sub_expr,
                    .shl_assign_expr => .shl_expr,
                    .shr_assign_expr => .shr_expr,
                    .bit_and_assign_expr => .bit_and_expr,
                    .bit_xor_assign_expr => .bit_xor_expr,
                    .bit_or_assign_expr => .bit_or_expr,
                    else => unreachable,
                };

                _ = try lhs_dummy.bin(p, non_assign_tag, rhs, operator);
                try lhs_dummy.coerce(p, lhs.qt, operator, .assign);
                try lhs.bin(p, tag, lhs_dummy, operator);
            },
            .binary_conditional => {
                try lhs.lvalConversion(p);
                const cond_known = lhs.val.opt_ref != .none;
                const cond_true = cond_known and lhs.val.toBool(p.comp);

                if (!lhs.qt.isInvalid() and lhs.qt.scalarKind(p.comp) == .none) {
                    try p.err(operator, .cond_expr_type, .{lhs.qt});
                    lhs.qt = .invalid;
                }

                const cond_node = lhs.node;
                lhs.node = try p.addNode(.{
                    .cond_dummy_expr = .{
                        .op_tok = operator,
                        .operand = lhs.node,
                        .qt = lhs.qt,
                    },
                });
                try lhs.adjustTypes(operator, &rhs, p, .conditional);
                if (cond_known) {
                    lhs.val = if (cond_true) lhs.val else rhs.val;
                    try lhs.putValue(p);
                }
                lhs.qt = rhs.qt;
                lhs.node = try p.addNode(.{
                    .binary_cond_expr = .{
                        .cond_tok = operator,
                        .cond = cond_node,
                        .then_expr = lhs.node,
                        .else_expr = rhs.node,
                        .qt = lhs.qt,
                    },
                });
            },
            .conditional => {
                try lhs.lvalConversion(p);
                const cond_known = lhs.val.opt_ref != .none;
                const cond_true = cond_known and lhs.val.toBool(p.comp);

                if (!lhs.qt.isInvalid() and lhs.qt.scalarKind(p.comp) == .none) {
                    try p.err(operator, .cond_expr_type, .{lhs.qt});
                }

                const colon = try p.expectToken(.colon);

                var else_expr = try p.expectResult(try p.binaryExpr(op_prec, eval and !cond_true));

                try rhs.adjustTypes(colon, &else_expr, p, .conditional);

                lhs.qt = rhs.qt;
                lhs.node = try p.addNode(.{
                    .cond_expr = .{
                        .cond_tok = operator,
                        .qt = lhs.qt,
                        .cond = lhs.node,
                        .then_expr = rhs.node,
                        .else_expr = else_expr.node,
                    },
                });

                if (cond_known) {
                    lhs.val = if (cond_true) rhs.val else else_expr.val;
                    try lhs.putValue(p);
                } else {
                    try rhs.saveValue(p);
                    try else_expr.saveValue(p);
                }
            },
            .bool_or => {
                try lhs.adjustTypes(operator, &rhs, p, .boolean_logic);
                if (try lhs.shouldEval(&rhs, p, eval)) {
                    lhs.val = .fromBool(lhs.val.toBool(p.comp) or rhs.val.toBool(p.comp));
                } else {
                    lhs.val.boolCast(p.comp);
                }
                try lhs.boolRes(p, .bool_or_expr, rhs, operator);
            },
            .bool_and => {
                try lhs.adjustTypes(operator, &rhs, p, .boolean_logic);
                if (try lhs.shouldEval(&rhs, p, eval)) {
                    lhs.val = .fromBool(lhs.val.toBool(p.comp) and rhs.val.toBool(p.comp));
                } else {
                    lhs.val.boolCast(p.comp);
                }
                try lhs.boolRes(p, .bool_and_expr, rhs, operator);
            },
            .bit_or => {
                try lhs.adjustTypes(operator, &rhs, p, .integer);
                if (try lhs.shouldEval(&rhs, p, eval)) {
                    lhs.val = try lhs.val.bitOr(rhs.val, p.comp);
                }
                try lhs.bin(p, .bit_or_expr, rhs, operator);
            },
            .bit_xor => {
                try lhs.adjustTypes(operator, &rhs, p, .integer);
                if (try lhs.shouldEval(&rhs, p, eval)) {
                    lhs.val = try lhs.val.bitXor(rhs.val, p.comp);
                }
                try lhs.bin(p, .bit_xor_expr, rhs, operator);
            },
            .bit_and => {
                try lhs.adjustTypes(operator, &rhs, p, .integer);
                if (try lhs.shouldEval(&rhs, p, eval)) {
                    lhs.val = try lhs.val.bitAnd(rhs.val, p.comp);
                }
                try lhs.bin(p, .bit_and_expr, rhs, operator);
            },
            .equality => {
                const tag: std.meta.Tag(Node) = switch (p.tok_ids[operator]) {
                    .equal_equal => .equal_expr,
                    .bang_equal => .not_equal_expr,
                    else => unreachable,
                };

                try lhs.adjustTypes(operator, &rhs, p, .equality);
                if (try lhs.shouldEval(&rhs, p, eval)) {
                    const op: std.math.CompareOperator = if (tag == .equal_expr) .eq else .neq;

                    const res: ?bool = if (lhs.qt.isPointer(p.comp) or rhs.qt.isPointer(p.comp))
                        lhs.val.comparePointers(op, rhs.val, p.comp)
                    else
                        lhs.val.compare(op, rhs.val, p.comp);

                    if (p.record_static_assert_eval_note and res == false) {
                        try lhs.putValue(p);
                        try rhs.putValue(p);
                    }
                    lhs.val = if (res) |val| .fromBool(val) else .{};
                } else {
                    lhs.val.boolCast(p.comp);
                }
                try lhs.boolRes(p, tag, rhs, operator);
            },
            .comparison => {
                const tag: std.meta.Tag(Node) = switch (p.tok_ids[operator]) {
                    .angle_bracket_left => .less_than_expr,
                    .angle_bracket_left_equal => .less_than_equal_expr,
                    .angle_bracket_right => .greater_than_expr,
                    .angle_bracket_right_equal => .greater_than_equal_expr,
                    else => unreachable,
                };

                try lhs.adjustTypes(operator, &rhs, p, .relational);
                if (try lhs.shouldEval(&rhs, p, eval)) {
                    const op: std.math.CompareOperator = switch (tag) {
                        .less_than_expr => .lt,
                        .less_than_equal_expr => .lte,
                        .greater_than_expr => .gt,
                        .greater_than_equal_expr => .gte,
                        else => unreachable,
                    };

                    const res: ?bool = if (lhs.qt.isPointer(p.comp) or rhs.qt.isPointer(p.comp))
                        lhs.val.comparePointers(op, rhs.val, p.comp)
                    else
                        lhs.val.compare(op, rhs.val, p.comp);
                    if (p.record_static_assert_eval_note and res == false) {
                        try lhs.putValue(p);
                        try rhs.putValue(p);
                    }
                    lhs.val = if (res) |val| .fromBool(val) else .{};
                } else {
                    lhs.val.boolCast(p.comp);
                }
                try lhs.boolRes(p, tag, rhs, operator);
            },
            .shift => {
                const tag: std.meta.Tag(Node) = switch (p.tok_ids[operator]) {
                    .angle_bracket_angle_bracket_left => .shl_expr,
                    .angle_bracket_angle_bracket_right => .shr_expr,
                    else => unreachable,
                };

                try lhs.adjustTypes(operator, &rhs, p, .integer);
                if (try lhs.shouldEval(&rhs, p, eval)) {
                    if (rhs.val.compare(.lt, .zero, p.comp)) {
                        try p.err(operator, .negative_shift_count, .{});
                    }
                    if (rhs.val.compare(.gte, try .int(lhs.qt.bitSizeof(p.comp), p.comp), p.comp)) {
                        try p.err(operator, .too_big_shift_count, .{});
                    }
                    if (tag == .shl_expr) {
                        if (try lhs.val.shl(lhs.val, rhs.val, lhs.qt, p.comp) and
                            lhs.qt.signedness(p.comp) != .unsigned) try p.err(operator, .overflow, .{lhs});
                    } else {
                        lhs.val = try lhs.val.shr(rhs.val, lhs.qt, p.comp);
                    }
                }
                try lhs.bin(p, tag, rhs, operator);
            },
            .additive => {
                const tag: std.meta.Tag(Node) = switch (p.tok_ids[operator]) {
                    .plus => .add_expr,
                    .minus => .sub_expr,
                    else => unreachable,
                };
                // We'll want to check this for invalid pointer arithmetic.
                const original_lhs_qt = lhs.qt.nonAtomic(p.comp);

                try lhs.adjustTypes(operator, &rhs, p, if (tag == .add_expr) .add else .sub);
                if (try lhs.shouldEval(&rhs, p, eval)) {
                    const lhs_sk = lhs.qt.scalarKind(p.comp);
                    if (tag == .add_expr) {
                        if (try lhs.val.add(lhs.val, rhs.val, lhs.qt, p.comp)) {
                            if (lhs_sk.isPointer()) {
                                const increment = lhs;
                                const ptr_bits = p.comp.type_store.intptr.bitSizeof(p.comp);
                                const element_size = increment.qt.childType(p.comp).sizeofOrNull(p.comp) orelse 1;
                                const max_elems = p.comp.maxArrayBytes() / element_size;

                                try p.err(operator, .array_overflow, .{ increment, ptr_bits, element_size * 8, element_size, max_elems });
                            } else if (lhs.qt.signedness(p.comp) != .unsigned) {
                                try p.err(operator, .overflow, .{lhs});
                            }
                        }
                    } else {
                        const elem_size = if (original_lhs_qt.isPointer(p.comp)) original_lhs_qt.childType(p.comp).sizeofOrNull(p.comp) orelse 1 else 1;
                        if (elem_size == 0 and rhs.qt.isPointer(p.comp)) {
                            lhs.val = .{};
                        } else {
                            if (try lhs.val.sub(lhs.val, rhs.val, lhs.qt, elem_size, p.comp) and
                                lhs.qt.signedness(p.comp) != .unsigned)
                            {
                                try p.err(operator, .overflow, .{lhs});
                            }
                        }
                    }
                }
                if (!lhs.qt.isInvalid()) {
                    const lhs_sk = original_lhs_qt.scalarKind(p.comp);
                    if (lhs_sk == .pointer and original_lhs_qt.childType(p.comp).hasIncompleteSize(p.comp)) {
                        try p.err(operator, .ptr_arithmetic_incomplete, .{original_lhs_qt.childType(p.comp)});
                        lhs.qt = .invalid;
                    }
                }
                try lhs.bin(p, tag, rhs, operator);
            },
            .multiplicative => {
                const tag: std.meta.Tag(Node) = switch (p.tok_ids[operator]) {
                    .asterisk => .mul_expr,
                    .slash => .div_expr,
                    .percent => .mod_expr,
                    else => unreachable,
                };

                try lhs.adjustTypes(operator, &rhs, p, if (tag == .mod_expr) .integer else .arithmetic);
                if (eval and tag != .mul_expr and !lhs.qt.isInvalid() and lhs.qt.isInt(p.comp) and rhs.val.isZero(p.comp)) {
                    lhs.val = .{};
                    try p.err(operator, .division_by_zero, if (tag == .div_expr) .{"division"} else .{"remainder"});
                }

                if (try lhs.shouldEval(&rhs, p, eval)) {
                    switch (tag) {
                        .mul_expr => if (try lhs.val.mul(lhs.val, rhs.val, lhs.qt, p.comp) and
                            lhs.qt.signedness(p.comp) != .unsigned) try p.err(operator, .overflow, .{lhs}),
                        .div_expr => if (try lhs.val.div(lhs.val, rhs.val, lhs.qt, p.comp) and
                            lhs.qt.signedness(p.comp) != .unsigned) try p.err(operator, .overflow, .{lhs}),
                        .mod_expr => {
                            const res = try Value.rem(lhs.val, rhs.val, lhs.qt, p.comp);
                            if (res.opt_ref == .none) {
                                try lhs.saveValue(p);
                                try rhs.saveValue(p);
                            }
                            lhs.val = res;
                        },
                        else => unreachable,
                    }
                }

                try lhs.bin(p, tag, rhs, operator);
            },
        }
    }
}

/// builtinBitCast : __builtin_bit_cast '(' typeName ',' assignExpr ')'
fn builtinBitCast(p: *Parser, builtin_tok: TokenIndex) Error!Result {
    const l_paren = try p.expectToken(.l_paren);

    const res_qt = try p.expectTypeName(.comma);
    _ = try p.expectToken(.comma);

    var operand = try p.expectWithClosing(assignExpr, .r_paren);
    try operand.lvalConversion(p);

    try p.expectClosing(l_paren, .r_paren);

    return .{
        .qt = res_qt,
        .node = try p.addNode(.{
            .cast = .{
                .l_paren = builtin_tok,
                .qt = res_qt,
                .kind = .bitcast,
                .operand = operand.node,
                .implicit = false,
            },
        }),
    };
}

/// shufflevector : __builtin_shufflevector '(' assignExpr ',' assignExpr (',' integerConstExpr)* ')'
fn shufflevector(p: *Parser, builtin_tok: TokenIndex) Error!Result {
    const l_paren = try p.expectToken(.l_paren);

    const first_tok = p.tok_i;
    const lhs = try p.expect(assignExpr);
    _ = try p.expectToken(.comma);
    const second_tok = p.tok_i;
    const rhs = try p.expect(assignExpr);

    const max_index: ?Value = blk: {
        if (lhs.qt.isInvalid() or rhs.qt.isInvalid()) break :blk null;
        const lhs_vec = lhs.qt.get(p.comp, .vector) orelse break :blk null;
        const rhs_vec = rhs.qt.get(p.comp, .vector) orelse break :blk null;

        break :blk try Value.int(lhs_vec.len + rhs_vec.len, p.comp);
    };
    const negative_one = try Value.intern(p.comp, .{ .int = .{ .i64 = -1 } });

    const gpa = p.comp.gpa;
    const list_buf_top = p.list_buf.items.len;
    defer p.list_buf.items.len = list_buf_top;
    while (p.eatToken(.comma)) |_| {
        const index_tok = p.tok_i;
        const index = try p.integerConstExpr(.gnu_folding_extension);
        try p.list_buf.append(gpa, index.node);
        if (index.val.compare(.lt, negative_one, p.comp)) {
            try p.err(index_tok, .shufflevector_negative_index, .{});
        } else if (max_index != null and index.val.compare(.gte, max_index.?, p.comp)) {
            try p.err(index_tok, .shufflevector_index_too_big, .{});
        }
    }

    try p.expectClosing(l_paren, .r_paren);

    var res_qt: QualType = .invalid;
    if (!lhs.qt.isInvalid() and !lhs.qt.is(p.comp, .vector)) {
        try p.err(first_tok, .shufflevector_arg, .{"first"});
    } else if (!rhs.qt.isInvalid() and !rhs.qt.is(p.comp, .vector)) {
        try p.err(second_tok, .shufflevector_arg, .{"second"});
    } else if (!lhs.qt.eql(rhs.qt, p.comp)) {
        try p.err(builtin_tok, .shufflevector_same_type, .{});
    } else if (p.list_buf.items.len == list_buf_top) {
        res_qt = lhs.qt;
    } else {
        res_qt = try p.comp.type_store.put(gpa, .{ .vector = .{
            .elem = lhs.qt.childType(p.comp),
            .len = @intCast(p.list_buf.items.len - list_buf_top),
        } });
    }

    return .{
        .qt = res_qt,
        .node = try p.addNode(.{
            .builtin_shufflevector = .{
                .builtin_tok = builtin_tok,
                .qt = res_qt,
                .lhs = lhs.node,
                .rhs = rhs.node,
                .indexes = p.list_buf.items[list_buf_top..],
            },
        }),
    };
}

/// shuffle : __builtin_shuffle '(' assignExpr ',' assignExpr (',' assignExpr)? ')'
fn shuffle(p: *Parser, builtin_tok: TokenIndex) Error!Result {
    const l_paren = try p.expectToken(.l_paren);

    const vec0_tok = p.tok_i;
    const vec0 = try p.expect(assignExpr);
    _ = try p.expectToken(.comma);
    const vec1_tok = p.tok_i;
    const opt_vec1: ?Result, const mask_tok, const mask = blk: {
        const first = try p.expect(assignExpr);
        if (p.eatToken(.comma) == null) {
            break :blk .{ null, vec1_tok, first };
        }
        const mask_tok = p.tok_i;
        const mask = try p.expect(assignExpr);
        break :blk .{ first, mask_tok, mask };
    };

    try p.expectClosing(l_paren, .r_paren);

    const vec0_vector: ?Type.Vector = vector: {
        if (vec0.qt.isInvalid()) break :vector null;
        if (vec0.qt.get(p.comp, .vector)) |a| break :vector a;

        try p.err(vec0_tok, .shuffle_arg_vectors, .{});
        break :vector null;
    };
    if (opt_vec1) |vec1| {
        if (vec0_vector != null and !vec1.qt.isInvalid()) {
            if (!vec0.qt.eql(vec1.qt, p.comp)) {
                try p.err(vec0_tok, .shuffle_arg_match, .{});
            }
        }
    }
    mask: {
        if (mask.qt.isInvalid()) break :mask;
        if (mask.qt.get(p.comp, .vector)) |mask_vector| {
            if (mask_vector.elem.isInt(p.comp)) {
                if (vec0_vector) |arg_vector| {
                    if (mask_vector.len != arg_vector.len) {
                        try p.err(vec0_tok, .shuffle_vector_len, .{});
                    } else if (mask_vector.elem.bitSizeof(p.comp) != arg_vector.elem.bitSizeof(p.comp)) {
                        try p.err(vec0_tok, .shuffle_vector_elem_size, .{});
                    }
                }
                break :mask;
            }
        }
        try p.err(mask_tok, .shuffle_mask, .{});
    }

    const res_qt: QualType = if (vec0_vector != null) vec0.qt else .invalid;

    return .{
        .qt = res_qt,
        .node = try p.addNode(.{
            .builtin_shuffle = .{
                .builtin_tok = builtin_tok,
                .qt = res_qt,
                .vec0 = vec0.node,
                .vec1 = if (opt_vec1) |vec1| vec1.node else null,
                .mask = mask.node,
            },
        }),
    };
}

/// convertvector : __builtin_convertvector '(' assignExpr ',' typeName ')'
fn convertvector(p: *Parser, builtin_tok: TokenIndex) Error!Result {
    const l_paren = try p.expectToken(.l_paren);

    const operand = try p.expect(assignExpr);
    _ = try p.expectToken(.comma);

    var dest_qt = try p.expectTypeName(.r_paren);
    try p.expectClosing(l_paren, .r_paren);

    if (operand.qt.isInvalid() or dest_qt.isInvalid()) {
        dest_qt = .invalid;
    } else check: {
        const operand_vec = operand.qt.get(p.comp, .vector) orelse {
            try p.err(builtin_tok, .convertvector_arg, .{"first"});
            dest_qt = .invalid;
            break :check;
        };
        const dest_vec = dest_qt.get(p.comp, .vector) orelse {
            try p.err(builtin_tok, .convertvector_arg, .{"second"});
            dest_qt = .invalid;
            break :check;
        };
        if (operand_vec.len != dest_vec.len) {
            try p.err(builtin_tok, .convertvector_size, .{});
            dest_qt = .invalid;
        }
    }

    return .{
        .qt = dest_qt,
        .node = try p.addNode(.{
            .builtin_convertvector = .{
                .builtin_tok = builtin_tok,
                .dest_qt = dest_qt,
                .operand = operand.node,
            },
        }),
    };
}

/// typesCompatible : __builtin_types_compatible_p '(' typeName ',' typeName ')'
fn typesCompatible(p: *Parser, builtin_tok: TokenIndex) Error!Result {
    const l_paren = try p.expectToken(.l_paren);

    const lhs = try p.expectTypeName(.comma);
    _ = try p.expectToken(.comma);

    const rhs = try p.expectTypeName(.r_paren);
    try p.expectClosing(l_paren, .r_paren);

    const any_invalid = lhs.isInvalid() or rhs.isInvalid();
    const res: Result = .{
        .val = if (any_invalid) .{} else Value.fromBool(lhs.eql(rhs, p.comp)),
        .qt = if (any_invalid) .invalid else .int,
        .node = try p.addNode(.{
            .builtin_types_compatible_p = .{
                .builtin_tok = builtin_tok,
                .lhs = lhs,
                .rhs = rhs,
            },
        }),
    };
    try res.putValue(p);
    return res;
}

/// chooseExpr : __builtin_choose_expr '(' integerConstExpr ',' assignExpr ',' assignExpr ')'
fn builtinChooseExpr(p: *Parser) Error!Result {
    const l_paren = try p.expectToken(.l_paren);
    const cond_tok = p.tok_i;
    var cond = try p.integerConstExpr(.no_const_decl_folding);
    if (cond.val.opt_ref == .none) {
        try p.err(cond_tok, .builtin_choose_cond, .{});
        return error.ParsingFailed;
    }

    _ = try p.expectToken(.comma);

    const then_expr = try p.expectResult(try p.binaryExpr(.conditional, cond.val.toBool(p.comp)));
    _ = try p.expectToken(.comma);
    const else_expr = try p.expectResult(try p.binaryExpr(.conditional, !cond.val.toBool(p.comp)));

    try p.expectClosing(l_paren, .r_paren);

    if (cond.val.toBool(p.comp)) {
        cond.val = then_expr.val;
        cond.qt = then_expr.qt;
    } else {
        cond.val = else_expr.val;
        cond.qt = else_expr.qt;
    }
    cond.node = try p.addNode(.{
        .builtin_choose_expr = .{
            .cond_tok = cond_tok,
            .qt = cond.qt,
            .cond = cond.node,
            .then_expr = then_expr.node,
            .else_expr = else_expr.node,
        },
    });
    return cond;
}

/// vaArg : __builtin_va_arg '(' assignExpr ',' typeName ')'
fn builtinVaArg(p: *Parser, builtin_tok: TokenIndex) Error!Result {
    const l_paren = try p.expectToken(.l_paren);
    const va_list_tok = p.tok_i;
    var va_list = try p.expect(assignExpr);
    try va_list.lvalConversion(p);

    _ = try p.expectToken(.comma);

    const ty = try p.expectTypeName(.r_paren);
    try p.expectClosing(l_paren, .r_paren);

    if (!va_list.qt.eql(p.comp.type_store.va_list, p.comp)) {
        try p.err(va_list_tok, .incompatible_va_arg, .{va_list.qt});
        return error.ParsingFailed;
    }

    return .{
        .qt = ty,
        .node = try p.addNode(.{
            .builtin_call_expr = .{
                .builtin_tok = builtin_tok,
                .qt = ty,
                .args = &.{va_list.node},
            },
        }),
    };
}

/// vaArgPack : __builtin_va_arg_pack '(' ')'
fn builtinVaArgPack(p: *Parser, builtin_tok: TokenIndex) Error!Result {
    const l_paren = try p.expectToken(.l_paren);
    try p.expectClosing(l_paren, .r_paren);

    var res_qt: QualType = .invalid;
    if (!try p.checkVaPackFunc(builtin_tok, "__builtin_va_arg_pack")) {
        // Only add one error.
    } else if (!p.va_arg_pack_ctx.valid) {
        try p.err(builtin_tok, .va_pack_non_call, .{});
    } else if (!p.va_arg_pack_ctx.variadic) {
        try p.err(builtin_tok, .va_pack_non_variadic_call, .{});
    } else if (p.va_arg_pack_ctx.typed) {
        try p.err(builtin_tok, .va_pack_non_variadic_arg, .{});
    } else {
        res_qt = .void;
    }
    return .{
        .qt = res_qt,
        .node = try p.addNode(.{
            .builtin_va_arg_pack = .{ .builtin_tok = builtin_tok },
        }),
    };
}

/// vaArgPackLen : __builtin_va_arg_pack_len '(' ')'
fn builtinVaArgPackLen(p: *Parser, builtin_tok: TokenIndex) Error!Result {
    const l_paren = try p.expectToken(.l_paren);
    try p.expectClosing(l_paren, .r_paren);

    _ = try p.checkVaPackFunc(builtin_tok, "__builtin_va_arg_pack_len");

    return .{
        .qt = .int,
        .node = try p.addNode(.{
            .builtin_va_arg_pack_len = .{
                .builtin_tok = builtin_tok,
            },
        }),
    };
}

fn checkVaPackFunc(p: *Parser, builtin_tok: TokenIndex, va_func_name: []const u8) !bool {
    _ = (try p.checkVaFunc(builtin_tok, va_func_name)) orelse return false;

    const am = &p.tree.attr_map;
    for (am.attrs(p.func.decl)) |ref| {
        const attr = am.get(ref);
        switch (attr.args) {
            .always_inline, .gnu_inline => break,
            else => {},
        }
    } else {
        try p.err(builtin_tok, .va_func_not_always_inline, .{va_func_name});
        return false;
    }
    return true;
}

const OffsetKind = enum { bits, bytes };

/// offsetof
///  : __builtin_offsetof '(' typeName ',' offsetofMemberDesignator ')'
///  | __builtin_bitoffsetof '(' typeName ',' offsetofMemberDesignator ')'
fn builtinOffsetof(p: *Parser, builtin_tok: TokenIndex, offset_kind: OffsetKind) Error!Result {
    const l_paren = try p.expectToken(.l_paren);
    const ty_tok = p.tok_i;

    const operand_qt = try p.expectTypeName(.r_paren);
    if (operand_qt.isInvalid()) return error.ParsingFailed;

    const record_ty = operand_qt.getRecord(p.comp) orelse {
        try p.err(ty_tok, .offsetof_ty, .{operand_qt});
        p.skipTo(.r_paren);
        return error.ParsingFailed;
    };

    if (record_ty.layout == null) {
        try p.err(ty_tok, .offsetof_incomplete, .{operand_qt});
        p.skipTo(.r_paren);
        return error.ParsingFailed;
    }

    _ = try p.expectToken(.comma);

    const offsetof_expr = try p.offsetofMemberDesignator(record_ty, operand_qt, offset_kind, builtin_tok);

    try p.expectClosing(l_paren, .r_paren);

    const res: Result = .{
        .qt = p.comp.type_store.size,
        .val = offsetof_expr.val,
        .node = try p.addNode(.{
            .builtin_call_expr = .{
                .builtin_tok = builtin_tok,
                .qt = p.comp.type_store.size,
                .args = &.{offsetof_expr.node},
            },
        }),
    };
    try res.putValue(p);
    return res;
}

/// offsetofMemberDesignator : IDENTIFIER ('.' IDENTIFIER | '[' expr ']' )*
fn offsetofMemberDesignator(
    p: *Parser,
    base_record_ty: Type.Record,
    base_qt: QualType,
    offset_kind: OffsetKind,
    base_access_tok: TokenIndex,
) Error!Result {
    errdefer p.skipTo(.r_paren);
    const base_field_name_tok = try p.expectIdentifier();
    const base_field_name = try p.comp.internString(p.tokSlice(base_field_name_tok));

    const base_node = try p.addNode(.{ .default_init_expr = .{
        .last_tok = p.tok_i,
        .qt = base_qt,
    } });

    var lhs, const initial_offset = try p.fieldAccessExtra(base_node, base_record_ty, false, &.{
        .base_qt = base_qt,
        .target_name = base_field_name,
        .access_tok = base_access_tok,
        .name_tok = base_field_name_tok,
        .check_deprecated = false,
    });

    var total_offset: i64 = @intCast(initial_offset);
    var runtime_offset = false;
    while (true) switch (p.tok_ids[p.tok_i]) {
        .period => {
            const access_tok = p.tok_i;
            p.tok_i += 1;
            const field_name_tok = try p.expectIdentifier();
            const field_name = try p.comp.internString(p.tokSlice(field_name_tok));

            const lhs_record_ty = lhs.qt.getRecord(p.comp) orelse {
                try p.err(field_name_tok, .offsetof_ty, .{lhs.qt});
                return error.ParsingFailed;
            };
            lhs, const offset_bits = try p.fieldAccessExtra(lhs.node, lhs_record_ty, false, &.{
                .base_qt = base_qt,
                .target_name = field_name,
                .access_tok = access_tok,
                .name_tok = field_name_tok,
                .check_deprecated = false,
            });
            total_offset += @intCast(offset_bits);
        },
        .l_bracket => {
            const l_bracket_tok = p.tok_i;
            p.tok_i += 1;
            var index = try p.expect(expr);
            _ = try p.expectClosing(l_bracket_tok, .r_bracket);

            const array_ty = lhs.qt.get(p.comp, .array) orelse {
                try p.err(l_bracket_tok, .offsetof_array, .{lhs.qt});
                return error.ParsingFailed;
            };
            var ptr = lhs;
            try ptr.lvalConversion(p);
            try index.valueConversion(p);

            if (!index.qt.isInvalid() and index.qt.isRealInt(p.comp)) {
                try p.checkArrayBounds(index, lhs, l_bracket_tok);
            } else if (!index.qt.isInvalid()) {
                try p.err(l_bracket_tok, .invalid_index, .{});
            }

            if (index.val.toInt(i64, p.comp)) |index_int| {
                total_offset += @as(i64, @intCast(array_ty.elem.bitSizeof(p.comp))) * index_int;
            } else {
                runtime_offset = true;
            }

            try index.saveValue(p);
            ptr.node = try p.addNode(.{ .array_access_expr = .{
                .l_bracket_tok = l_bracket_tok,
                .base = ptr.node,
                .index = index.node,
                .qt = ptr.qt,
            } });
            lhs = ptr;
        },
        else => break,
    };
    return .{
        .qt = base_qt,
        .val = if (runtime_offset)
            .{}
        else
            try Value.int(if (offset_kind == .bits) total_offset else @divExact(total_offset, 8), p.comp),
        .node = lhs.node,
    };
}

fn computeOffsetExtra(p: *Parser, node: Node.Index, offset_so_far: *Value) !Value {
    switch (node.get(&p.tree)) {
        .cast => |cast| {
            return switch (cast.kind) {
                .lval_to_rval => .{},
                else => p.computeOffsetExtra(cast.operand, offset_so_far),
            };
        },
        .paren_expr => |un| return p.computeOffsetExtra(un.operand, offset_so_far),
        .decl_ref_expr => return p.pointerValue(node, offset_so_far.*),
        .array_access_expr => |access| {
            const index_val = p.tree.value_map.get(access.index) orelse return .{};
            var size = try Value.int(access.qt.sizeof(p.comp), p.comp);
            const mul_overflow = try size.mul(size, index_val, p.comp.type_store.ptrdiff, p.comp);

            const add_overflow = try offset_so_far.add(size, offset_so_far.*, p.comp.type_store.ptrdiff, p.comp);
            _ = mul_overflow;
            _ = add_overflow;
            return p.computeOffsetExtra(access.base, offset_so_far);
        },
        .member_access_expr, .member_access_ptr_expr => |access| {
            var ty = access.base.qt(&p.tree);
            ty = ty.nonAtomic(p.comp);
            if (ty.get(p.comp, .pointer)) |pointer| ty = pointer.child;
            ty = ty.nonAtomic(p.comp);
            const record_ty = ty.getRecord(p.comp) orelse return .{};

            const field_offset = try Value.int(@divExact(record_ty.fields[access.member_index].layout.offset_bits, 8), p.comp);
            _ = try offset_so_far.add(field_offset, offset_so_far.*, p.comp.type_store.ptrdiff, p.comp);
            return p.computeOffsetExtra(access.base, offset_so_far);
        },
        else => return .{},
    }
}

/// Compute the offset (in bytes) of an expression from a base pointer.
fn computeOffset(p: *Parser, res: Result) !Value {
    var val: Value = if (res.val.opt_ref == .none) .zero else res.val;
    return p.computeOffsetExtra(res.node, &val);
}

/// unExpr
///  : primaryExpr suffixExpr*
///  | ('&' | '*' | '+' | '-' | '~' | '!' | '++' | '--' | keyword_extension | keyword_imag | keyword_real) unExpr
///  | '&&' IDENTIFIER
///  | keyword_sizeof unExpr
///  | keyword_sizeof '(' typeName ')'
///  | keyword_alignof '(' typeName ')'
///  | keyword_c23_alignof '(' typeName ')'
fn unExpr(p: *Parser, eval: bool) Error!?Result {
    const gpa = p.comp.gpa;
    const tok = p.tok_i;
    switch (p.tok_ids[tok]) {
        .ampersand_ampersand => {
            const address_tok = p.tok_i;
            p.tok_i += 1;
            const name_tok = try p.expectIdentifier();
            try p.err(address_tok, .gnu_label_as_value, .{});
            p.contains_address_of_label = true;

            const str = p.tokSlice(name_tok);
            if (p.findLabel(str) == null) {
                try p.labels.append(gpa, .{ .unresolved_goto = name_tok });
            }

            return .{
                .node = try p.addNode(.{
                    .addr_of_label = .{
                        .label_tok = name_tok,
                        .qt = .void_pointer,
                    },
                }),
                .qt = .void_pointer,
            };
        },
        .ampersand => {
            const orig_tok_i = p.tok_i;
            p.tok_i += 1;
            var operand = try p.expectResult(try p.unExpr(eval));
            var addr_val: Value = .{};

            if (p.getNode(operand.node, .member_access_expr) orelse
                p.getNode(operand.node, .member_access_ptr_expr)) |access|
            {
                if (access.isBitFieldWidth(&p.tree) != null) try p.err(tok, .addr_of_bitfield, .{});
                const lhs_qt = access.base.qt(&p.tree);
                if (lhs_qt.hasAttribute(&p.tree, .@"packed")) {
                    const record_ty = lhs_qt.getRecord(p.comp).?;
                    try p.err(orig_tok_i, .packed_member_address, .{
                        record_ty.fields[access.member_index].name.lookup(p.comp),
                        record_ty.name.lookup(p.comp),
                    });
                }
            }
            if (!operand.qt.isInvalid()) {
                if (!p.tree.isLval(operand.node)) {
                    try p.err(tok, .addr_of_rvalue, .{});
                }
                addr_val = try p.computeOffset(operand);

                operand.qt = try p.comp.type_store.put(gpa, .{ .pointer = .{
                    .child = operand.qt,
                } });
            }
            if (p.getNode(operand.node, .decl_ref_expr)) |decl_ref| {
                switch (decl_ref.decl.get(&p.tree)) {
                    .variable => |variable| {
                        if (variable.storage_class == .register) try p.err(tok, .addr_of_register, .{});
                    },
                    else => {},
                }
            } else if (p.getNode(operand.node, .compound_literal_expr)) |literal| {
                switch (literal.storage_class) {
                    .register => try p.err(tok, .addr_of_register, .{}),
                    else => {},
                }
            }

            try operand.saveValue(p);
            try operand.un(p, .addr_of_expr, tok);
            operand.val = addr_val;
            return operand;
        },
        .asterisk => {
            p.tok_i += 1;
            var operand = try p.expectResult(try p.unExpr(eval));
            if (try operand.checkInvalidUn(p, .deref_expr, tok)) return operand;
            try operand.valueConversion(p);

            switch (operand.qt.base(p.comp).type) {
                .pointer => {
                    operand.qt = operand.qt.childType(p.comp);
                    operand.val = .{};
                },
                else => {
                    try p.err(tok, .indirection_ptr, .{});
                },
            }

            if (operand.qt.hasIncompleteSize(p.comp) and !operand.qt.is(p.comp, .void)) {
                try p.err(tok, .deref_incomplete_ty_ptr, .{operand.qt});
            }

            try operand.un(p, .deref_expr, tok);
            return operand;
        },
        .plus => {
            p.tok_i += 1;

            var operand = try p.expectResult(try p.unExpr(eval));
            try operand.lvalConversion(p);
            if (operand.qt.isInvalid()) return operand;

            const scalar_qt = if (operand.qt.get(p.comp, .vector)) |vec| vec.elem else operand.qt;
            if (!scalar_qt.isInt(p.comp) and !scalar_qt.isFloat(p.comp))
                try p.err(tok, .invalid_argument_un, .{operand.qt});

            try operand.usualUnaryConversion(p, tok);

            return operand;
        },
        .minus => {
            p.tok_i += 1;

            var operand = try p.expectResult(try p.unExpr(eval));
            if (try operand.checkInvalidUn(p, .negate_expr, tok)) return operand;

            try operand.lvalConversion(p);
            const scalar_qt = if (operand.qt.get(p.comp, .vector)) |vec| vec.elem else operand.qt;
            if (!scalar_qt.isInt(p.comp) and !scalar_qt.isFloat(p.comp))
                try p.err(tok, .invalid_argument_un, .{operand.qt});

            try operand.usualUnaryConversion(p, tok);
            if (operand.val.isArithmetic(p.comp)) {
                _ = try operand.val.negate(operand.val, operand.qt, p.comp);
            } else {
                operand.val = .{};
            }
            try operand.un(p, .negate_expr, tok);
            return operand;
        },
        .plus_plus => {
            p.tok_i += 1;

            var operand = try p.expectResult(try p.unExpr(eval));
            if (try operand.checkInvalidUn(p, .pre_inc_expr, tok)) return operand;

            const scalar_kind = operand.qt.scalarKind(p.comp);
            if (scalar_kind == .void_pointer)
                try p.err(tok, .gnu_pointer_arith, .{});
            if (scalar_kind == .none)
                try p.err(tok, .invalid_argument_un, .{operand.qt});
            if (!scalar_kind.isReal())
                try p.err(p.tok_i, .complex_prefix_postfix_op, .{operand.qt});

            if (!p.tree.isLval(operand.node) or operand.qt.@"const") {
                try p.err(tok, .not_assignable, .{});
                return error.ParsingFailed;
            }
            const value_qt = operand.qt.nonAtomic(p.comp);
            if (value_qt.get(p.comp, .pointer)) |pointer| {
                try p.checkPtrArithmeticAllowed(pointer, p.tok_i, operand.node);
            }

            if (operand.val.is(.int, p.comp) or operand.val.is(.int, p.comp)) {
                if (try operand.val.add(operand.val, .one, operand.qt, p.comp))
                    try p.err(tok, .overflow, .{operand});
            } else {
                operand.val = .{};
            }

            try operand.un(p, .pre_inc_expr, tok);
            return operand;
        },
        .minus_minus => {
            p.tok_i += 1;

            var operand = try p.expectResult(try p.unExpr(eval));
            if (try operand.checkInvalidUn(p, .pre_dec_expr, tok)) return operand;

            const scalar_kind = operand.qt.scalarKind(p.comp);
            if (scalar_kind == .void_pointer)
                try p.err(tok, .gnu_pointer_arith, .{});
            if (scalar_kind == .none)
                try p.err(tok, .invalid_argument_un, .{operand.qt});
            if (!scalar_kind.isReal())
                try p.err(p.tok_i, .complex_prefix_postfix_op, .{operand.qt});

            if (!p.tree.isLval(operand.node) or operand.qt.@"const") {
                try p.err(tok, .not_assignable, .{});
                return error.ParsingFailed;
            }
            const value_qt = operand.qt.nonAtomic(p.comp);
            if (value_qt.get(p.comp, .pointer)) |pointer| {
                try p.checkPtrArithmeticAllowed(pointer, p.tok_i, operand.node);
            }

            if (operand.val.is(.int, p.comp) or operand.val.is(.int, p.comp)) {
                if (try operand.val.decrement(operand.val, operand.qt, p.comp))
                    try p.err(tok, .overflow, .{operand});
            } else {
                operand.val = .{};
            }

            try operand.un(p, .pre_dec_expr, tok);
            return operand;
        },
        .tilde => {
            p.tok_i += 1;

            var operand = try p.expectResult(try p.unExpr(eval));
            if (try operand.checkInvalidUn(p, .bit_not_expr, tok)) return operand;

            try operand.lvalConversion(p);
            try operand.usualUnaryConversion(p, tok);

            const scalar_qt = if (operand.qt.get(p.comp, .vector)) |vec| vec.elem else operand.qt;
            const scalar_kind = scalar_qt.scalarKind(p.comp);
            if (!scalar_kind.isReal()) {
                try p.err(tok, .complex_conj, .{operand.qt});
                if (operand.val.is(.complex, p.comp)) {
                    operand.val = try operand.val.complexConj(operand.qt, p.comp);
                }
            } else if (scalar_kind.isInt()) {
                if (operand.val.is(.int, p.comp)) {
                    operand.val = try operand.val.bitNot(operand.qt, p.comp);
                }
            } else {
                try p.err(tok, .invalid_argument_un, .{operand.qt});
                operand.val = .{};
            }
            try operand.un(p, .bit_not_expr, tok);
            return operand;
        },
        .bang => {
            p.tok_i += 1;

            var operand = try p.expectResult(try p.unExpr(eval));
            if (try operand.checkInvalidUn(p, .bool_not_expr, tok)) return operand;

            try operand.lvalConversion(p);
            if (operand.qt.scalarKind(p.comp) == .none)
                try p.err(tok, .invalid_argument_un, .{operand.qt});

            try operand.usualUnaryConversion(p, tok);
            if (operand.val.is(.int, p.comp)) {
                operand.val = Value.fromBool(!operand.val.toBool(p.comp));
            } else if (operand.val.opt_ref == .null) {
                operand.val = .one;
            } else {
                operand.val = .{};
                if (operand.qt.get(p.comp, .pointer)) |pointer_ty| {
                    if (pointer_ty.decayed != null) operand.val = .zero;
                }
            }
            operand.qt = .int;
            try operand.un(p, .bool_not_expr, tok);
            return operand;
        },
        .keyword_sizeof => {
            p.tok_i += 1;
            const operand_tok = p.tok_i;

            const operand_qt, const opt_node = try p.nonCastUnExpr();
            var qt: QualType = .invalid;
            var val: Value = .{};

            if (!operand_qt.isInvalid()) {
                const base_type = operand_qt.base(p.comp);
                switch (base_type.type) {
                    .void => try p.err(tok, .pointer_arith_void, .{"sizeof"}),
                    .pointer => |pointer_ty| if (pointer_ty.decayed) |decayed_qt| {
                        try p.err(operand_tok, .sizeof_array_arg, .{ operand_qt, decayed_qt });
                    },
                    else => {},
                }

                if (operand_qt.sizeofOrNull(p.comp)) |size| {
                    if (size == 0 and p.comp.langopts.emulate == .msvc) {
                        try p.err(tok, .sizeof_returns_zero, .{});
                    }
                    val = try Value.int(size, p.comp);
                    qt = p.comp.type_store.size;
                } else if (!operand_qt.hasIncompleteSize(p.comp)) {
                    // sizeof variable lenght array
                    qt = p.comp.type_store.size;
                } else {
                    try p.err(tok, .invalid_sizeof, .{operand_qt});
                }
            }

            return .{
                .qt = qt,
                .node = try p.addNode(.{ .sizeof_expr = .{
                    .op_tok = tok,
                    .qt = qt,
                    .expr = opt_node,
                    .operand_qt = operand_qt,
                } }),
                .val = val,
            };
        },
        .keyword_alignof,
        .keyword_alignof1,
        .keyword_alignof2,
        .keyword_c23_alignof,
        => |id| {
            const gnu_keyword = switch (id) {
                .keyword_alignof1, .keyword_alignof2 => true,
                else => false,
            };
            switch (id) {
                .keyword_alignof => try p.diagnoseC11Keyword(),
                .keyword_c23_alignof => try p.diagnoseC23Keyword(),
                else => {},
            }
            p.tok_i += 1;

            const operand_qt, const opt_node = try p.nonCastUnExpr();
            if (opt_node != null and !gnu_keyword) try p.err(tok, .gnu_alignof_expr, .{p.tokSlice(tok)});
            var qt: QualType = .invalid;
            var val: Value = .{};

            if (operand_qt.is(p.comp, .void)) {
                try p.err(tok, .pointer_arith_void, .{p.tokSlice(tok)});
            }

            if (operand_qt.sizeofOrNull(p.comp) != null) {
                var requested_align: ?u32 = null;
                if (opt_node) |node| if (p.getNode(node, .decl_ref_expr)) |decl_ref| {
                    requested_align = p.tree.attr_map.requestedAlignment(decl_ref.decl, p.comp);
                };
                val = try Value.int(requested_align orelse operand_qt.alignof(p.comp), p.comp);
                qt = p.comp.type_store.size;
            } else if (!operand_qt.isInvalid()) {
                try p.err(tok, .invalid_alignof, .{operand_qt});
            }

            return .{
                .qt = qt,
                .node = try p.addNode(.{ .alignof_expr = .{
                    .op_tok = tok,
                    .qt = qt,
                    .expr = opt_node,
                    .operand_qt = operand_qt,
                } }),
                .val = val,
            };
        },
        .keyword_countof => {
            const c2y = p.comp.langopts.standard.atLeast(.c2y);
            try p.err(p.tok_i, if (c2y) .pre_c2y_countof else .c2y_countof, .{});
            p.tok_i += 1;
            const operand_tok = p.tok_i;

            const operand_qt, const opt_node = try p.nonCastUnExpr();
            var qt: QualType = .invalid;
            var val: Value = .{};

            if (operand_qt.get(p.comp, .array)) |array| {
                qt = p.comp.type_store.size;
                switch (array.len) {
                    .fixed, .static => |size| val = try .int(size, p.comp),
                    .variable => {},
                    .unspecified_variable, .incomplete => try p.err(operand_tok, .invalid_countof, .{operand_qt}),
                }
            } else if (!operand_qt.isInvalid()) {
                try p.err(operand_tok, .invalid_countof, .{operand_qt});
            }

            return .{
                .qt = qt,
                .node = try p.addNode(.{ .countof_expr = .{
                    .op_tok = tok,
                    .qt = qt,
                    .expr = opt_node,
                    .operand_qt = operand_qt,
                } }),
                .val = val,
            };
        },
        .keyword_extension => {
            p.tok_i += 1;
            const saved_extension = p.extension_suppressed;
            defer p.extension_suppressed = saved_extension;
            p.extension_suppressed = true;

            return try p.expectResult(try p.unExpr(eval));
        },
        .keyword_imag1, .keyword_imag2 => {
            const imag_tok = p.tok_i;
            p.tok_i += 1;

            var operand = try p.expectResult(try p.unExpr(eval));
            if (try operand.checkInvalidUn(p, .imag_expr, tok)) return operand;

            try operand.lvalConversion(p);
            const scalar_kind = operand.qt.scalarKind(p.comp);
            if (!scalar_kind.isArithmetic()) {
                try p.err(imag_tok, .invalid_imag, .{operand.qt});
            }
            if (!scalar_kind.isReal()) {
                operand.val = try operand.val.imaginaryPart(p.comp);
            } else switch (p.comp.langopts.emulate) {
                .msvc => {}, // Doesn't support `_Complex` or `__imag` in the first place
                .gcc => operand.val = .zero,
                .clang, .no => {
                    if (operand.val.is(.int, p.comp) or operand.val.is(.float, p.comp)) {
                        operand.val = .zero;
                    } else {
                        operand.val = .{};
                    }
                },
            }
            // convert _Complex T to T
            operand.qt = operand.qt.toReal(p.comp);
            try operand.un(p, .imag_expr, tok);
            return operand;
        },
        .keyword_real1, .keyword_real2 => {
            const real_tok = p.tok_i;
            p.tok_i += 1;

            var operand = try p.expectResult(try p.unExpr(eval));
            if (try operand.checkInvalidUn(p, .real_expr, tok)) return operand;

            try operand.lvalConversion(p);
            if (!operand.qt.isInt(p.comp) and !operand.qt.isFloat(p.comp)) {
                try p.err(real_tok, .invalid_real, .{operand.qt});
            }
            // convert _Complex T to T
            operand.qt = operand.qt.toReal(p.comp);
            operand.val = try operand.val.realPart(p.comp);
            try operand.un(p, .real_expr, tok);
            return operand;
        },
        else => {
            var lhs = (try p.primaryExpr(eval)) orelse return null;
            while (try p.suffixExpr(lhs)) |suffix| {
                lhs = suffix;
            }
            return lhs;
        },
    }
}

/// The operand of a sizeof/alignof expression is any non-cast unary expression.
fn nonCastUnExpr(p: *Parser) !struct { QualType, ?Node.Index } {
    const expected_paren = p.tok_i;

    if (try p.typeName()) |qt| {
        try p.err(expected_paren, .expected_parens_around_typename, .{});
        return .{ qt, null };
    }

    if (p.eatToken(.l_paren)) |l_paren| {
        if (try p.typeName()) |qt| {
            try p.expectClosing(l_paren, .r_paren);
            if (p.tok_ids[p.tok_i] == .l_brace) {
                const res = try p.compoundLiteral(l_paren, .{ .qt = qt });
                return .{ res.qt, res.node };
            }
            return .{ qt, null };
        }

        p.tok_i = expected_paren;
    }

    const res = try p.expectResult(try p.unExpr(false));
    return .{ res.qt, res.node };
}

/// compoundLiteral
///  : '(' storageClassSpec* type_name ')' '{' initializer_list '}'
///  | '(' storageClassSpec* type_name ')' '{' initializer_list ',' '}'
fn compoundLiteral(p: *Parser, l_paren: TokenIndex, decl_spec: DeclSpec) Error!Result {
    var d = decl_spec;
    switch (d.storage_class) {
        .auto, .@"extern", .typedef => |tok| {
            try p.err(tok, .invalid_compound_literal_storage_class, .{@tagName(d.storage_class)});
            d.storage_class = .none;
        },
        .register => if (p.func.qt == null) try p.err(p.tok_i, .register_on_global_compound_literal, .{}),
        .static, .none => {},
    }
    const qt = d.qt;

    var incomplete_array_ty = false;
    switch (qt.base(p.comp).type) {
        .func => try p.err(p.tok_i, .func_init, .{}),
        .array => |array_ty| if (array_ty.len == .variable) {
            try p.err(p.tok_i, .vla_init, .{});
        } else {
            incomplete_array_ty = array_ty.len == .incomplete;
        },
        else => if (qt.hasIncompleteSize(p.comp)) {
            try p.err(p.tok_i, .variable_incomplete_ty, .{qt});
            return error.ParsingFailed;
        },
    }

    const init_context = p.init_context;
    defer p.init_context = init_context;
    p.init_context = d.initContext(p);
    var init_list_expr = try p.initializer(qt);
    if (d.constexpr) |_| {
        // TODO error if not constexpr
    }

    if (!incomplete_array_ty) init_list_expr.qt = qt;

    init_list_expr.node = try p.addNode(.{ .compound_literal_expr = .{
        .l_paren_tok = l_paren,
        .storage_class = switch (d.storage_class) {
            .register => .register,
            .static => .static,
            else => .auto,
        },
        .thread_local = d.thread_local != null,
        .initializer = init_list_expr.node,
        .qt = init_list_expr.qt,
    } });
    return init_list_expr;
}

/// suffixExpr
///  : '[' expr ']'
///  | '(' argumentExprList? ')'
///  | '.' IDENTIFIER
///  | '->' IDENTIFIER
///  | '++'
///  | '--'
/// argumentExprList : assignExpr (',' assignExpr)*
fn suffixExpr(p: *Parser, lhs: Result) Error!?Result {
    switch (p.tok_ids[p.tok_i]) {
        .l_paren => return try p.callExpr(lhs),
        .plus_plus => {
            defer p.tok_i += 1;

            var operand = lhs;
            if (try operand.checkInvalidUn(p, .real_expr, p.tok_i)) return operand;

            const scalar_kind = operand.qt.scalarKind(p.comp);
            if (scalar_kind == .void_pointer)
                try p.err(p.tok_i, .gnu_pointer_arith, .{});
            if (scalar_kind == .none)
                try p.err(p.tok_i, .invalid_argument_un, .{operand.qt});
            if (!scalar_kind.isReal())
                try p.err(p.tok_i, .complex_prefix_postfix_op, .{operand.qt});

            if (!p.tree.isLval(operand.node) or operand.qt.@"const") {
                try p.err(p.tok_i, .not_assignable, .{});
                return error.ParsingFailed;
            }
            const value_qt = operand.qt.nonAtomic(p.comp);
            if (value_qt.get(p.comp, .pointer)) |pointer| {
                try p.checkPtrArithmeticAllowed(pointer, p.tok_i, operand.node);
            }

            try operand.un(p, .post_inc_expr, p.tok_i);
            return operand;
        },
        .minus_minus => {
            defer p.tok_i += 1;

            var operand = lhs;
            if (try operand.checkInvalidUn(p, .real_expr, p.tok_i)) return operand;

            const scalar_kind = operand.qt.scalarKind(p.comp);
            if (scalar_kind == .void_pointer)
                try p.err(p.tok_i, .gnu_pointer_arith, .{});
            if (scalar_kind == .none)
                try p.err(p.tok_i, .invalid_argument_un, .{operand.qt});
            if (!scalar_kind.isReal())
                try p.err(p.tok_i, .complex_prefix_postfix_op, .{operand.qt});

            if (!p.tree.isLval(operand.node) or operand.qt.@"const") {
                try p.err(p.tok_i, .not_assignable, .{});
                return error.ParsingFailed;
            }
            const value_qt = operand.qt.nonAtomic(p.comp);
            if (value_qt.get(p.comp, .pointer)) |pointer| {
                try p.checkPtrArithmeticAllowed(pointer, p.tok_i, operand.node);
            }

            try operand.un(p, .post_dec_expr, p.tok_i);
            return operand;
        },
        .l_bracket => {
            const l_bracket = p.tok_i;
            p.tok_i += 1;
            var index = try p.expect(expr);
            try p.expectClosing(l_bracket, .r_bracket);

            const array_before_conversion = lhs;
            const index_before_conversion = index;
            var ptr = lhs;

            try ptr.valueConversion(p);
            try index.valueConversion(p);
            if (ptr.qt.get(p.comp, .pointer)) |pointer_ty| {
                ptr.qt = pointer_ty.child;
                if (index.qt.isRealInt(p.comp)) {
                    try p.checkArrayBounds(index_before_conversion, array_before_conversion, l_bracket);
                } else {
                    try p.err(l_bracket, .invalid_index, .{});
                }
            } else if (index.qt.get(p.comp, .pointer)) |pointer_ty| {
                index.qt = pointer_ty.child;
                if (ptr.qt.isRealInt(p.comp)) {
                    try p.checkArrayBounds(array_before_conversion, index_before_conversion, l_bracket);
                } else {
                    try p.err(l_bracket, .invalid_index, .{});
                }
                std.mem.swap(Result, &ptr, &index);
            } else if (ptr.qt.get(p.comp, .vector)) |vector_ty| {
                ptr = array_before_conversion;
                ptr.qt = vector_ty.elem;
                if (!index.qt.isRealInt(p.comp)) {
                    try p.err(l_bracket, .invalid_index, .{});
                }
            } else if (!index.qt.isInvalid() and !ptr.qt.isInvalid()) {
                try p.err(l_bracket, .invalid_subscript, .{});
            }

            const item = try ptr.val.elem(index.val, p.comp);

            try ptr.saveValue(p);
            try index.saveValue(p);
            ptr.node = try p.addNode(.{ .array_access_expr = .{
                .l_bracket_tok = l_bracket,
                .base = ptr.node,
                .index = index.node,
                .qt = ptr.qt,
            } });
            ptr.val = item;
            return ptr;
        },
        .period => {
            const period = p.tok_i;
            p.tok_i += 1;
            const name = try p.expectIdentifier();
            return try p.fieldAccess(lhs, name, false, period);
        },
        .arrow => {
            const arrow = p.tok_i;
            p.tok_i += 1;
            const name = try p.expectIdentifier();
            var base = lhs;
            if (base.qt.is(p.comp, .atomic) or base.qt.is(p.comp, .array)) {
                try base.valueConversion(p);
            }
            return try p.fieldAccess(base, name, true, arrow);
        },
        else => return null,
    }
}

fn fieldAccess(
    p: *Parser,
    lhs: Result,
    field_name_tok: TokenIndex,
    is_arrow: bool,
    access_tok: TokenIndex,
) !Result {
    if (lhs.qt.isInvalid()) {
        const access: Node.MemberAccess = .{
            .access_tok = access_tok,
            .qt = .invalid,
            .base = lhs.node,
            .member_index = std.math.maxInt(u32),
        };
        return .{
            .qt = .invalid,
            .node = try p.addNode(if (is_arrow)
                .{ .member_access_ptr_expr = access }
            else
                .{ .member_access_expr = access }),
        };
    }

    const expr_qt = lhs.qt.nonAtomic(p.comp);
    const is_ptr = expr_qt.isPointer(p.comp);
    const expr_base_qt = if (is_ptr) expr_qt.childType(p.comp) else expr_qt;
    const record_qt = expr_base_qt.nonAtomic(p.comp);
    const record_ty = record_qt.getRecord(p.comp) orelse {
        try p.err(field_name_tok, .expected_record_ty, .{expr_qt});
        return error.ParsingFailed;
    };

    if (record_ty.layout == null) {
        // Invalid use of incomplete type, error reported elsewhere.
        if (!is_ptr) return error.ParsingFailed;

        try p.err(field_name_tok - 2, .deref_incomplete_ty_ptr, .{expr_base_qt});
        return error.ParsingFailed;
    }
    if (expr_qt != lhs.qt) try p.err(field_name_tok, .member_expr_atomic, .{lhs.qt});
    if (expr_base_qt != record_qt) try p.err(field_name_tok, .member_expr_atomic, .{expr_base_qt});

    if (is_arrow and !is_ptr) try p.err(field_name_tok, .member_expr_not_ptr, .{expr_qt});
    if (!is_arrow and is_ptr) try p.err(field_name_tok, .member_expr_ptr, .{expr_qt});

    const field_name = try p.comp.internString(p.tokSlice(field_name_tok));
    const result, _ = try p.fieldAccessExtra(lhs.node, record_ty, is_arrow, &.{
        .base_qt = record_qt,
        .target_name = field_name,
        .access_tok = access_tok,
        .name_tok = field_name_tok,
        .check_deprecated = true,
    });
    return result;
}

fn fieldAccessExtra(
    p: *Parser,
    base: Node.Index,
    record_ty: Type.Record,
    is_arrow: bool,
    ctx: *const struct {
        base_qt: QualType,
        target_name: StringId,
        access_tok: TokenIndex,
        name_tok: TokenIndex,
        check_deprecated: bool,
    },
) Error!struct { Result, u64 } {
    for (record_ty.fields, 0..) |field, field_index| {
        if (field.name_tok == 0) if (field.qt.getRecord(p.comp)) |field_record_ty| {
            if (!field_record_ty.hasField(p.comp, ctx.target_name)) continue;

            const access: Node.MemberAccess = .{
                .access_tok = ctx.access_tok,
                .qt = field.qt,
                .base = base,
                .member_index = @intCast(field_index),
            };
            const inner = try p.addNode(if (is_arrow)
                .{ .member_access_ptr_expr = access }
            else
                .{ .member_access_expr = access });

            const ret, const offset_bits = try p.fieldAccessExtra(inner, field_record_ty, false, ctx);
            return .{ ret, offset_bits + field.layout.offset_bits };
        };
        if (ctx.target_name == field.name) {
            if (ctx.check_deprecated) try p.checkDeprecatedUnavailable(field.field_decl, ctx.name_tok);

            const access: Node.MemberAccess = .{
                .access_tok = ctx.access_tok,
                .qt = field.qt,
                .base = base,
                .member_index = @intCast(field_index),
            };
            const result_node = try p.addNode(if (is_arrow)
                .{ .member_access_ptr_expr = access }
            else
                .{ .member_access_expr = access });
            return .{ .{ .qt = field.qt, .node = result_node }, field.layout.offset_bits };
        }
    }
    try p.err(ctx.name_tok, .no_such_member, .{ p.tokSlice(ctx.name_tok), ctx.base_qt });
    return error.ParsingFailed;
}

fn checkVaStartArg(p: *Parser, builtin_tok: TokenIndex, first_after: TokenIndex, param_tok: TokenIndex, arg: *Result, idx: u32) !void {
    assert(idx != 0);
    if (idx > 1) {
        try p.err(first_after, .closing_paren, .{});
        return error.ParsingFailed;
    }

    _, const func_ty = (try p.checkVaFunc(builtin_tok, "va_start")) orelse return;
    const last_param_name = func_ty.params[func_ty.params.len - 1].name;
    const decl_ref = p.getNode(arg.node, .decl_ref_expr);
    if (decl_ref == null or last_param_name != try p.comp.internString(p.tokSlice(decl_ref.?.name_tok))) {
        try p.err(param_tok, .va_start_not_last_param, .{});
    }
}

fn checkVaFunc(p: *Parser, builtin_tok: TokenIndex, va_func_name: []const u8) !?struct { QualType, Type.Func } {
    const func_qt = p.func.qt orelse {
        try p.err(builtin_tok, .va_func_not_in_func, .{va_func_name});
        return null;
    };
    const func_ty = func_qt.get(p.comp, .func) orelse return null;
    if (func_ty.kind != .variadic or func_ty.params.len == 0) {
        try p.err(builtin_tok, .va_func_fixed_args, .{va_func_name});
        return null;
    }
    return .{ func_qt, func_ty };
}

fn checkArithOverflowArg(p: *Parser, builtin_tok: TokenIndex, first_after: TokenIndex, param_tok: TokenIndex, arg: *Result, idx: u32) !void {
    _ = builtin_tok;
    _ = first_after;
    if (idx <= 1) {
        if (!arg.qt.isRealInt(p.comp)) {
            return p.err(param_tok, .overflow_builtin_requires_int, .{arg.qt});
        }
    } else if (idx == 2) {
        if (!arg.qt.isPointer(p.comp)) return p.err(param_tok, .overflow_result_requires_ptr, .{arg.qt});
        const child = arg.qt.childType(p.comp);
        if (child.scalarKind(p.comp) != .int or child.@"const") return p.err(param_tok, .overflow_result_requires_ptr, .{arg.qt});
    }
}

fn checkComplexArg(p: *Parser, builtin_tok: TokenIndex, first_after: TokenIndex, param_tok: TokenIndex, arg: *Result, idx: u32) !void {
    _ = builtin_tok;
    _ = first_after;
    if (idx <= 1 and !arg.qt.is(p.comp, .float)) {
        try p.err(param_tok, .not_floating_type, .{arg.qt});
    } else if (idx == 1) {
        const prev_idx = p.list_buf.items[p.list_buf.items.len - 1];
        const prev_qt = prev_idx.qt(&p.tree);
        if (!prev_qt.eql(arg.qt, p.comp)) {
            try p.err(param_tok, .argument_types_differ, .{ prev_qt, arg.qt });
        }
    }
}

fn checkARMExclusive(
    p: *Parser,
    tag: Builtins.Tag,
    builtin_tok: TokenIndex,
    param_tok: TokenIndex,
    arg: *Result,
    idx: u32,
) !void {
    const name = p.tokSlice(builtin_tok);
    const is_ldrex = switch (tag) {
        .aarch64 => |t| switch (t) {
            .__builtin_arm_ldrex, .__builtin_arm_ldaex => true,
            else => false,
        },
        .arm => |t| switch (t) {
            .__builtin_arm_ldrex, .__builtin_arm_ldrexd, .__builtin_arm_ldaex => true,
            else => false,
        },
        else => false,
    };
    const is_dword = switch (tag) {
        .arm => |t| switch (t) {
            .__builtin_arm_ldrexd, .__builtin_arm_strexd => true,
            else => false,
        },
        else => false,
    };

    // Fast-path return based on arg index
    switch (is_ldrex) {
        true => switch (idx) {
            0 => {},
            else => return, // Too many arguments
        },
        false => switch (idx) {
            0 => return, // We check source args for strex after checking the destination
            1 => {},
            else => return, // Too many arguments
        },
    }

    // Arg should be a pointer
    const orig_ptr_arg = arg.qt; // For errors
    const ptr_arg = orig_ptr_arg.get(p.comp, .pointer) orelse
        return p.err(param_tok, .builtin_arm_ldrex_strex_invalid_ptr_type, .{ name, orig_ptr_arg });

    const ptr_arg_child = ptr_arg.child;
    {
        // Insert implicit cast to "const volatile" (ldrex) or "volatile"
        // (strex).
        var ptr_arg_child_coerced = ptr_arg_child.unqualified();
        switch (is_ldrex) {
            true => {
                ptr_arg_child_coerced.@"const" = true;
                ptr_arg_child_coerced.@"volatile" = true;
            },
            false => {
                ptr_arg_child_coerced.@"volatile" = true;
            },
        }
        const qt = try p.comp.type_store.put(p.comp.gpa, .{ .pointer = .{
            .child = ptr_arg_child_coerced,
        } });
        try arg.coerce(p, qt, param_tok, .{ .arg = null });
    }

    // Child should be a int, float, or pointer
    const ptr_arg_child_scalar = ptr_arg_child.scalarKind(p.comp);
    const is_valid_number = (ptr_arg_child_scalar.isInt() or
        ptr_arg_child_scalar.isFloat()) and
        ptr_arg_child_scalar.isReal();
    if (!is_valid_number and !ptr_arg_child_scalar.isPointer()) {
        // Cannot continue without a valid child type
        return p.err(param_tok, .builtin_arm_ldrex_strex_invalid_ptr_type, .{ name, orig_ptr_arg });
    }

    {
        // Check child type size
        const ptr_arg_bit_size = ptr_arg_child.bitSizeof(p.comp);
        var mask: u4 = @bitCast(p.comp.langopts.arm_ldrex orelse ArmLdrex.none);

        if (is_dword) {
            // ldrexd has been used explicitly
            mask &= ArmLdrex.d_int;
        }

        if (mask == 0) {
            // Unsupported on this CPU, no point in continuing
            return p.err(builtin_tok, .builtin_arm_ldrex_strex_unsupported, .{name});
        }

        const supported = std.math.isPowerOfTwo(ptr_arg_bit_size) and
            ptr_arg_bit_size <= 64 and
            ptr_arg_bit_size >= 8 and
            (mask & (ptr_arg_bit_size / 8) != 0);
        if (!supported) {
            // "1, 2, 4 or 8" is max 12 bytes
            var buf: [12]u8 = undefined;
            var writer: Io.Writer = .fixed(&buf);
            const sizes: [4]u4 = .{ ArmLdrex.b_int, ArmLdrex.h_int, ArmLdrex.w_int, ArmLdrex.d_int };
            for (sizes) |size| {
                if (mask & size != 0) {
                    mask &= ~size;
                    if (writer.end == 0) {
                        // First element
                        writer.print("{d}", .{size}) catch break;
                    } else if (mask != 0) {
                        // Middle item(s) w/separator
                        writer.print(", {d}", .{size}) catch break;
                    } else {
                        // Last size with multiple sizes
                        writer.print(" or {d}", .{size}) catch break;
                    }
                }
            }

            try p.err(param_tok, .builtin_arm_ldrex_strex_unsupported_size, .{
                name,
                writer.buffered(),
                orig_ptr_arg,
            });
        }
    }

    if (is_ldrex) {
        return; // Done for ldrex
    }

    assert(idx == 1); // strex only has 2 args and we skip idx 0 at the start

    // Set up the coercion for the value arg for strex
    const value_idx = p.list_buf.items[p.list_buf.items.len - 1]; // Always previous arg to ptr arg
    var value_arg: Result = .{
        .node = value_idx,
        .qt = value_idx.qt(&p.tree),
    };
    try value_arg.coerce(p, ptr_arg_child, value_idx.tok(&p.tree), .{ .arg = null });
    p.list_buf.items[p.list_buf.items.len - 1] = value_arg.node;
}

fn checkElementwiseArg(
    p: *Parser,
    param_tok: TokenIndex,
    arg: *Result,
    idx: u32,
    kind: enum { sint_float, float, int, both },
) !void {
    if (idx == 0) {
        const scarlar_qt = if (arg.qt.get(p.comp, .vector)) |vec| vec.elem else arg.qt;
        const sk = scarlar_qt.scalarKind(p.comp);
        switch (kind) {
            .float => if (!sk.isFloat() or !sk.isReal()) {
                try p.err(param_tok, .elementwise_type, .{ " or a floating point type", arg.qt });
            },
            .int => if (!sk.isInt() or !sk.isReal()) {
                try p.err(param_tok, .elementwise_type, .{ " or an integer point type", arg.qt });
            },
            .sint_float => if (!((sk.isInt() and scarlar_qt.signedness(p.comp) == .signed) or sk.isFloat()) or !sk.isReal()) {
                try p.err(param_tok, .elementwise_type, .{ ", a signed integer or a floating point type", arg.qt });
            },
            .both => if (!(sk.isInt() or sk.isFloat()) or !sk.isReal()) {
                try p.err(param_tok, .elementwise_type, .{ ", an integer or a floating point type", arg.qt });
            },
        }
    } else {
        const prev_idx = p.list_buf.items[p.list_buf.items.len - 1];
        const prev_qt = prev_idx.qt(&p.tree);
        arg.coerceExtra(p, prev_qt, param_tok, .{ .arg = null }) catch |er| switch (er) {
            error.CoercionFailed => {
                try p.err(param_tok, .argument_types_differ, .{ prev_qt, arg.qt });
            },
            else => |e| return e,
        };
    }
}

fn checkNonTemporalArg(
    p: *Parser,
    param_tok: TokenIndex,
    arg: *Result,
    idx: u32,
    kind: enum { store, load },
) !void {
    if (kind == .store and idx == 0) return;
    const base_qt = if (arg.qt.get(p.comp, .pointer)) |ptr|
        ptr.child
    else
        return p.err(param_tok, .nontemporal_address_pointer, .{arg.qt});

    const scarlar_qt = if (base_qt.get(p.comp, .vector)) |vec| vec.elem else base_qt;
    const sk = scarlar_qt.scalarKind(p.comp);
    if (!(sk.isInt() or sk.isFloat()) or !sk.isReal() or sk.isPointer()) {
        try p.err(param_tok, .nontemporal_address_type, .{arg.qt});
    }

    if (kind == .store) {
        const prev_idx = p.list_buf.items[p.list_buf.items.len - 1];
        var prev_arg: Result = .{
            .node = prev_idx,
            .qt = prev_idx.qt(&p.tree),
        };
        try prev_arg.coerce(p, base_qt, prev_idx.tok(&p.tree), .{ .arg = null });
        p.list_buf.items[p.list_buf.items.len - 1] = prev_arg.node;
    }
}

fn checkSyncArg(
    p: *Parser,
    param_tok: TokenIndex,
    arg: *Result,
    idx: u32,
    max_count: u8,
) !void {
    if (idx >= max_count) return;
    if (idx == 0) {
        const ptr_ty = arg.qt.get(p.comp, .pointer) orelse
            return p.err(param_tok, .atomic_address_pointer, .{arg.qt});

        const child_sk = ptr_ty.child.scalarKind(p.comp);
        if (!((child_sk.isInt() and child_sk.isReal()) or child_sk.isPointer()))
            return p.err(param_tok, .atomic_address_type, .{arg.qt});
    } else {
        const first_idx = p.list_buf.items[p.list_buf.items.len - idx];
        const ptr_ty = first_idx.qt(&p.tree).get(p.comp, .pointer) orelse return;
        const prev_qt = ptr_ty.child;
        arg.coerceExtra(p, prev_qt, param_tok, .{ .arg = null }) catch |er| switch (er) {
            error.CoercionFailed => {
                try p.err(param_tok, .argument_types_differ, .{ prev_qt, arg.qt });
            },
            else => |e| return e,
        };
    }
}

fn callExpr(p: *Parser, lhs: Result) Error!Result {
    const gpa = p.comp.gpa;
    const l_paren = p.tok_i;
    p.tok_i += 1;

    var func = lhs;
    try func.valueConversion(p);

    // We cannot refer to the function type here because the pointer to
    // type_store.extra might get invalidated while parsing args.
    const func_qt, const typed_params_len, const func_kind_base, const maybe_nonnull: ?Attribute = blk: {
        var base_qt = func.qt;
        if (base_qt.get(p.comp, .pointer)) |pointer_ty| base_qt = pointer_ty.child else if (base_qt.get(p.comp, .block)) |block_ty| base_qt = block_ty.func;
        if (base_qt.isInvalid()) break :blk .{ base_qt, std.math.maxInt(usize), undefined, null };

        const func_type_qt = base_qt.base(p.comp);
        if (func_type_qt.type != .func) {
            try p.err(l_paren, .not_callable, .{lhs.qt});
            return error.ParsingFailed;
        }
        break :blk .{
            func_type_qt.qt,
            func_type_qt.type.func.params.len,
            func_type_qt.type.func.kind,
            if (p.tree.calledFunctionAttr(lhs.node, .nonnull)) |info| info.attr else null,
        };
    };

    const list_buf_top = p.list_buf.items.len;
    defer p.list_buf.items.len = list_buf_top;
    var arg_count: u32 = 0;
    var first_after = l_paren;

    const call_expr = CallExpr.init(p, lhs.node, func.node);

    const param_len_override = call_expr.paramCountOverride();
    const params_len = param_len_override orelse typed_params_len;
    const func_kind = if (param_len_override != null) .normal else func_kind_base;

    while (p.eatToken(.r_paren) == null) {
        const param_tok = p.tok_i;
        if (arg_count == params_len) first_after = p.tok_i;

        // Check for __builtin_va_arg_pack
        {
            var i = p.tok_i;
            loop: switch (p.tok_ids[i]) {
                .l_paren => {
                    i += 1;
                    continue :loop p.tok_ids[i];
                },
                .identifier => if (mem.eql(u8, p.tokSlice(i), "__builtin_va_arg_pack")) {
                    @branchHint(.cold);
                    p.va_arg_pack_ctx = .{
                        .valid = true,
                        .variadic = func_kind != .normal,
                        .typed = arg_count < typed_params_len,
                    };
                    defer p.va_arg_pack_ctx = .{};

                    const arg = try p.expect(assignExpr);
                    try p.list_buf.append(gpa, arg.node);
                    arg_count += 1;
                    if (p.eatToken(.comma)) |_| {
                        try p.err(i, .va_pack_non_final_arg, .{});
                        continue;
                    }
                    try p.expectClosing(l_paren, .r_paren);
                    break;
                },
                else => {},
            }
        }
        var arg = try p.expect(assignExpr);

        if (call_expr.shouldPerformLvalConversion(arg_count)) {
            try arg.valueConversion(p);
        }
        if ((arg.qt.hasIncompleteSize(p.comp) and !arg.qt.is(p.comp, .void)) or arg.qt.isInvalid()) return error.ParsingFailed;

        if (arg_count >= typed_params_len) {
            if (call_expr.shouldPromoteVarArg(arg_count)) switch (arg.qt.base(p.comp).type) {
                .int => |int_ty| if (int_ty == .int) try arg.castToInt(p, arg.qt.promoteInt(p.comp), param_tok),
                .float => |float_ty| if (float_ty == .double) try arg.castToFloat(p, .double),
                else => {},
            };

            try call_expr.checkVarArg(p, first_after, param_tok, &arg, arg_count);
            try arg.saveValue(p);
            try p.list_buf.append(gpa, arg.node);
            arg_count += 1;

            _ = p.eatToken(.comma) orelse {
                try p.expectClosing(l_paren, .r_paren);
                break;
            };
            continue;
        }

        if (func_qt.get(p.comp, .func)) |func_ty| {
            const param: Type.Func.Param = func_ty.params[arg_count];

            if (param.qt.get(p.comp, .pointer)) |pointer_ty| static_check: {
                const decayed_child_qt = pointer_ty.decayed orelse break :static_check;
                const param_array_ty = decayed_child_qt.get(p.comp, .array).?;
                if (param_array_ty.len != .static) break :static_check;
                const param_array_len = param_array_ty.len.static;
                const arg_array_len = arg.qt.arrayLen(p.comp);

                if (arg_array_len != null and arg_array_len.? < param_array_len) {
                    try p.err(param_tok, .array_argument_too_small, .{ arg_array_len.?, param_array_len });
                    try p.err(param.name_tok, .callee_with_static_array, .{});
                }
                if (arg.val.isZero(p.comp)) {
                    try p.err(param_tok, .non_null_argument, .{});
                    try p.err(param.name_tok, .callee_with_static_array, .{});
                }
            }

            const needs_nonnull = if (maybe_nonnull) |attr|
                if (attr.args.nonnull.len == 0)
                    param.qt.isPointer(p.comp)
                else
                    mem.findScalar(u32, attr.args.nonnull, @intCast(arg_count + 1)) != null
            else if (param.node.unpack()) |some|
                p.tree.attr_map.hasAttribute(some, .nonnull)
            else
                false;
            if (needs_nonnull and arg.val.isZero(p.comp)) {
                try p.err(param_tok, .non_null_argument, .{});
            }

            if (call_expr.shouldCoerceArg(arg_count)) {
                try arg.coerce(p, param.qt, param_tok, .{ .arg = param.name_tok });
            }
        }
        try arg.saveValue(p);
        try p.list_buf.append(gpa, arg.node);
        arg_count += 1;

        _ = p.eatToken(.comma) orelse {
            try p.expectClosing(l_paren, .r_paren);
            break;
        };
    }
    if (func_qt.isInvalid()) {
        // Skip argument count checks.
        return try call_expr.finish(p, func_qt, list_buf_top, l_paren, false);
    }

    const r_paren = p.tok_i - 1;
    var args_ok = true;
    switch (func_kind) {
        .normal => if (params_len != arg_count) {
            try p.err(
                if (arg_count < params_len) r_paren else first_after,
                .expected_arguments,
                .{ params_len, arg_count },
            );
            args_ok = false;
        },
        .variadic => if (arg_count < params_len) {
            try p.err(r_paren, .expected_at_least_arguments, .{ params_len, arg_count });
            args_ok = false;
        },
        .old_style => if (params_len != arg_count) {
            if (params_len == 0)
                try p.err(first_after, .passing_args_to_kr, .{})
            else
                try p.err(first_after, .expected_arguments_old, .{ params_len, arg_count });
        },
    }

    return try call_expr.finish(p, func_qt, list_buf_top, l_paren, args_ok);
}

fn boundsSafetyCheckArrayAccess(p: *Parser, lhs: Result, rhs: Result, l_bracket: TokenIndex) !void {
    if (!p.comp.hasClangStyleBoundsSafety()) return;

    const ptr_res, const pointer, const index = if (lhs.qt.get(p.comp, .pointer)) |pointer| .{ lhs, pointer, rhs } else .{ rhs, rhs.qt.get(p.comp, .pointer).?, lhs };

    switch (pointer.bounds) {
        .c, .unsafe_indexable => {},
        .single => {
            if (!index.val.isZero(p.comp)) {
                try p.err(l_bracket, .single_requires_zero_index, .{});
                if (p.unwrapNestedOperation(ptr_res.node)) |unwrapped| {
                    const name = p.tokSlice(unwrapped.name_tok);
                    try p.issueBoundsDeclaredHereNote(unwrapped, name, pointer.bounds);
                }
            }
        },
    }
}

fn boundsSafetyCheckPointerArithmetic(p: *Parser, lhs: QualType, rhs: QualType, tok: TokenIndex, node: Tree.Node.Index) !void {
    if (!p.comp.hasClangStyleBoundsSafety()) return;

    const pointer = if (rhs.isInt(p.comp))
        lhs.get(p.comp, .pointer) orelse return
    else if (lhs.isInt(p.comp))
        rhs.get(p.comp, .pointer) orelse return
    else
        return;

    try p.checkPtrArithmeticAllowed(pointer, tok, node);
}

fn checkPtrArithmeticAllowed(p: *Parser, pointer: Type.Pointer, tok: TokenIndex, node: Tree.Node.Index) !void {
    if (!p.comp.hasClangStyleBoundsSafety()) return;

    switch (pointer.bounds) {
        .c, .unsafe_indexable => {},
        .single => {
            // clang issues this diagnostic even with a constant `0` operand
            try p.err(tok, .pointer_arith_single, .{});
            if (p.unwrapNestedOperation(node)) |unwrapped| {
                const name = p.tokSlice(unwrapped.name_tok);
                try p.issueBoundsDeclaredHereNote(unwrapped, name, pointer.bounds);
            }
        },
    }
}

fn checkArrayBounds(p: *Parser, index: Result, array: Result, tok: TokenIndex) !void {
    try p.boundsSafetyCheckArrayAccess(array, index, tok);

    if (index.val.opt_ref == .none) return;

    const array_len = array.qt.arrayLen(p.comp) orelse return;
    if (array_len == 0) return;

    if (array_len == 1) {
        if (p.getNode(array.node, .member_access_expr) orelse p.getNode(array.node, .member_access_ptr_expr)) |access| {
            var base_ty = access.base.qt(&p.tree);
            if (base_ty.get(p.comp, .pointer)) |pointer_ty| {
                base_ty = pointer_ty.child;
            }
            if (base_ty.getRecord(p.comp)) |record_ty| {
                if (access.member_index + 1 == record_ty.fields.len) {
                    if (!index.val.isZero(p.comp)) {
                        try p.err(tok, .old_style_flexible_struct, .{index});
                    }
                    return;
                }
            }
        }
    }
    const index_int = index.val.toInt(u64, p.comp) orelse std.math.maxInt(u64);
    if (index.qt.signedness(p.comp) == .unsigned) {
        if (index_int >= array_len) {
            try p.err(tok, .array_after, .{index});
        }
    } else {
        if (index.val.compare(.lt, .zero, p.comp)) {
            try p.err(tok, .array_before, .{index});
        } else if (index_int >= array_len) {
            try p.err(tok, .array_after, .{index});
        }
    }
}

/// primaryExpr
///  : IDENTIFIER
///  | keyword_true
///  | keyword_false
///  | keyword_nullptr
///  | INTEGER_LITERAL
///  | FLOAT_LITERAL
///  | IMAGINARY_LITERAL
///  | CHAR_LITERAL
///  | STRING_LITERAL
///  | '(' expr ')'
///  | '(' compoundStmt ')'
///  | compoundLiteral
///  | genericSelection
///  | shufflevector
///  | shuffle
///  | convertvector
///  | typesCompatible
///  | chooseExpr
///  | vaStart
///  | offsetof
fn primaryExpr(p: *Parser, eval: bool) Error!?Result {
    const gpa = p.comp.gpa;
    switch (p.tok_ids[p.tok_i]) {
        .l_paren => {
            const l_paren = p.tok_i;
            p.tok_i += 1;

            // Statement expression ({ ... })
            if (p.tok_ids[p.tok_i] == .l_brace) {
                const l_brace = p.tok_i;

                try p.err(l_brace, .gnu_statement_expression, .{});
                if (p.func.qt == null) {
                    try p.err(l_brace, .stmt_expr_not_allowed_file_scope, .{});
                    return error.ParsingFailed;
                }
                var opt_node: ?Node.Index = null;
                const body_node = (try p.compoundStmt(false, &opt_node)).?; // compoundStmt only returns null if .l_brace isn't the first token

                var res: Result = .{
                    .node = body_node,
                    .qt = if (opt_node) |node| node.qt(&p.tree) else .void,
                };
                try p.expectClosing(l_paren, .r_paren);
                try res.un(p, .stmt_expr, l_brace);
                return res;
            }

            var decl_spec: DeclSpec = .{ .qt = .invalid };
            const any = if (p.comp.langopts.standard.atLeast(.c23))
                try p.storageClassSpec(&decl_spec)
            else
                false;

            if (try p.typeName()) |ty| {
                try p.expectClosing(l_paren, .r_paren);

                // Compound literal (type){ ... }
                if (p.tok_ids[p.tok_i] == .l_brace) {
                    decl_spec.qt = ty;
                    return try p.compoundLiteral(l_paren, decl_spec);
                } else if (any) {
                    try p.err(l_paren + 1, .expected_expr, .{});
                    return error.ParsingFailed;
                }

                // Cast (type)unExpr
                const operand_tok = p.tok_i;
                var operand = try p.expectResult(try p.unExpr(eval));
                try operand.lvalConversion(p);
                try operand.castType(p, ty, operand_tok, l_paren);
                return operand;
            } else if (any) {
                // If we saw a storage class specifier then this should
                // have been a compound literal
                try p.err(p.tok_i, .expected_type, .{});
                return error.ParsingFailed;
            }

            // Grouped expression (expr)
            var grouped_expr = (p.binaryExpr(.any, eval) catch |er| {
                if (er == error.ParsingFailed) p.skipTo(.r_paren);
                return er;
            }) orelse {
                try p.err(p.tok_i, .expected_expr, .{});
                p.skipTo(.r_paren);
                return error.ParsingFailed;
            };

            try p.expectClosing(l_paren, .r_paren);
            try grouped_expr.un(p, .paren_expr, l_paren);
            return grouped_expr;
        },
        .identifier, .extended_identifier => {
            const name_tok = try p.expectIdentifier();
            const name = p.tokSlice(name_tok);
            const interned_name = try p.comp.internString(name);
            if (interned_name == p.auto_type_decl_name) {
                try p.err(name_tok, .auto_type_self_initialized, .{name});
                return error.ParsingFailed;
            }

            if (p.syms.findSymbol(interned_name)) |sym| {
                if (sym.kind == .typedef) {
                    try p.err(name_tok, .unexpected_type_name, .{name});
                    return error.ParsingFailed;
                }
                if (sym.out_of_scope) {
                    try p.err(name_tok, .out_of_scope_use, .{name});
                    try p.err(sym.tok, .previous_definition, .{});
                }

                try p.checkDeprecatedUnavailable(sym.node, name_tok);
                p.markUsed(sym.node);

                if (sym.kind == .constexpr) {
                    return .{
                        .val = sym.val,
                        .qt = sym.qt,
                        .node = try p.addNode(.{
                            .decl_ref_expr = .{
                                .name_tok = name_tok,
                                .qt = sym.qt,
                                .decl = sym.node,
                            },
                        }),
                    };
                }
                if (sym.val.is(.int, p.comp)) {
                    switch (p.const_decl_folding) {
                        .gnu_folding_extension => try p.err(name_tok, .const_decl_folded, .{}),
                        .gnu_vla_folding_extension => try p.err(name_tok, .const_decl_folded_vla, .{}),
                        else => {},
                    }
                }

                const node = try p.addNode(if (sym.kind == .enumeration)
                    .{ .enumeration_ref = .{
                        .name_tok = name_tok,
                        .qt = sym.qt,
                        .decl = sym.node,
                    } }
                else
                    .{ .decl_ref_expr = .{
                        .name_tok = name_tok,
                        .qt = sym.qt,
                        .decl = sym.node,
                    } });

                const res: Result = .{
                    .val = if (p.const_decl_folding == .no_const_decl_folding and sym.kind != .enumeration) Value{} else sym.val,
                    .qt = sym.qt,
                    .node = node,
                };
                try res.putValue(p);
                return res;
            }

            // Check if this is a builtin call.
            if (try p.comp.builtins.getOrCreate(p.comp, name)) |some| {
                try p.checkBuiltinCalled(name_tok, name_tok);
                if (some.header != .none) {
                    try p.err(name_tok, .implicit_builtin, .{name});
                    try p.err(name_tok, .implicit_builtin_header_note, .{
                        @tagName(some.header), name,
                    });
                }

                switch (some.tag) {
                    .common => |tag| switch (tag) {
                        .__builtin_choose_expr => return try p.builtinChooseExpr(),
                        .__builtin_va_arg => return try p.builtinVaArg(name_tok),
                        .__builtin_va_arg_pack => return try p.builtinVaArgPack(name_tok),
                        .__builtin_va_arg_pack_len => return try p.builtinVaArgPackLen(name_tok),
                        .__builtin_offsetof => return try p.builtinOffsetof(name_tok, .bytes),
                        .__builtin_bitoffsetof => return try p.builtinOffsetof(name_tok, .bits),
                        .__builtin_types_compatible_p => return try p.typesCompatible(name_tok),
                        .__builtin_convertvector => return try p.convertvector(name_tok),
                        .__builtin_shufflevector => return try p.shufflevector(name_tok),
                        .__builtin_shuffle => return try p.shuffle(name_tok),
                        .__builtin_bit_cast => return try p.builtinBitCast(name_tok),
                        else => {},
                    },
                    else => {},
                }

                return .{
                    .qt = some.qt,
                    .node = try p.addNode(.{
                        .builtin_ref = .{
                            .name_tok = name_tok,
                            .qt = some.qt,
                        },
                    }),
                };
            }

            // Check for unknown builtin or implicit function declaration.
            if (p.tok_ids[p.tok_i] == .l_paren and !p.comp.langopts.standard.atLeast(.c23)) {
                // allow implicitly declaring functions before C99 like `puts("foo")`
                if (mem.startsWith(u8, name, "__builtin_"))
                    try p.err(name_tok, .unknown_builtin, .{name})
                else
                    try p.err(name_tok, .implicit_func_decl, .{name});

                const func_qt = try p.comp.type_store.put(gpa, .{ .func = .{
                    .return_type = .int,
                    .kind = .old_style,
                    .params = &.{},
                } });
                const node = try p.addNode(.{
                    .function = .{
                        .name_tok = name_tok,
                        .qt = func_qt,
                        .static = false,
                        .@"inline" = false,
                        .definition = null,
                        .body = null,
                    },
                });

                try p.decl_buf.append(gpa, node);
                _ = try p.syms.declareSymbol(p, interned_name, func_qt, name_tok, node);

                return .{
                    .qt = func_qt,
                    .node = try p.addNode(.{
                        .decl_ref_expr = .{
                            .name_tok = name_tok,
                            .qt = func_qt,
                            .decl = node,
                        },
                    }),
                };
            }

            try p.err(name_tok, .undeclared_identifier, .{p.tokSlice(name_tok)});
            return error.ParsingFailed;
        },
        .keyword_true, .keyword_false => |id| {
            const tok_i = p.tok_i;
            p.tok_i += 1;
            const res: Result = .{
                .val = .fromBool(id == .keyword_true),
                .qt = .bool,
                .node = try p.addNode(.{
                    .bool_literal = .{
                        .qt = .bool,
                        .literal_tok = tok_i,
                    },
                }),
            };
            try res.putValue(p);
            return res;
        },
        .keyword_nullptr => {
            defer p.tok_i += 1;
            try p.diagnoseC23Keyword();
            return .{
                .val = .null,
                .qt = .nullptr_t,
                .node = try p.addNode(.{
                    .nullptr_literal = .{
                        .qt = .nullptr_t,
                        .literal_tok = p.tok_i,
                    },
                }),
            };
        },
        .macro_func, .macro_function => {
            defer p.tok_i += 1;
            var ty: QualType = undefined;
            var tok = p.tok_i;

            if (p.func.ident) |some| {
                ty = some.qt;
                tok = some.node.get(&p.tree).variable.name_tok;
            } else if (p.func.qt) |_| {
                const strings_top = p.strings.items.len;
                defer p.strings.items.len = strings_top;

                const name = p.tokSlice(p.func.name);
                try p.strings.ensureUnusedCapacity(gpa, name.len + 1);

                p.strings.appendSliceAssumeCapacity(name);
                p.strings.appendAssumeCapacity(0);
                const predef = try p.makePredefinedIdentifier(p.strings.items[strings_top..]);
                ty = predef.qt;
                p.func.ident = predef;
            } else {
                const predef = try p.makePredefinedIdentifier("\x00");
                ty = predef.qt;
                p.func.ident = predef;
                try p.decl_buf.append(gpa, predef.node);
            }
            if (p.func.qt == null) try p.err(p.tok_i, .predefined_top_level, .{});

            return .{
                .qt = ty,
                .node = try p.addNode(.{
                    .decl_ref_expr = .{
                        .name_tok = tok,
                        .qt = ty,
                        .decl = p.func.ident.?.node,
                    },
                }),
            };
        },
        .macro_pretty_func => {
            defer p.tok_i += 1;
            var qt: QualType = undefined;
            if (p.func.pretty_ident) |some| {
                qt = some.qt;
            } else if (p.func.qt) |func_qt| {
                var bfa_buf: [1024]u8 = undefined;
                var bfa: std.heap.BufferFirstAllocator = .init(&bfa_buf, gpa);
                var allocating: Io.Writer.Allocating = .init(bfa.allocator());
                defer allocating.deinit();

                func_qt.printNamed(p.tokSlice(p.func.name), p.comp, &allocating.writer) catch return error.OutOfMemory;
                allocating.writer.writeByte(0) catch return error.OutOfMemory;

                const predef = try p.makePredefinedIdentifier(allocating.written());
                qt = predef.qt;
                p.func.pretty_ident = predef;
            } else {
                const predef = try p.makePredefinedIdentifier("top level\x00");
                qt = predef.qt;
                p.func.pretty_ident = predef;
                try p.decl_buf.append(gpa, predef.node);
            }
            if (p.func.qt == null) try p.err(p.tok_i, .predefined_top_level, .{});
            return .{
                .qt = qt,
                .node = try p.addNode(.{
                    .decl_ref_expr = .{
                        .name_tok = p.tok_i,
                        .qt = qt,
                        .decl = p.func.pretty_ident.?.node,
                    },
                }),
            };
        },
        .string_literal,
        .string_literal_utf_16,
        .string_literal_utf_8,
        .string_literal_utf_32,
        .string_literal_wide,
        .unterminated_string_literal,
        => return try p.stringLiteral(),
        .char_literal,
        .char_literal_utf_8,
        .char_literal_utf_16,
        .char_literal_utf_32,
        .char_literal_wide,
        .empty_char_literal,
        .unterminated_char_literal,
        => return try p.charLiteral(),
        .pp_num => return try p.ppNum(),
        .embed_byte => {
            const loc = p.pp.tokens.items(.loc)[p.tok_i];
            defer p.tok_i += 1;
            const buf = p.comp.getSource(.generated).buf[loc.byte_offset..];
            var byte: u8 = buf[0] - '0';
            for (buf[1..]) |c| {
                if (!std.ascii.isDigit(c)) break;
                byte *= 10;
                byte += c - '0';
            }
            const res: Result = .{
                .val = try Value.int(byte, p.comp),
                .qt = .int,
                .node = try p.addNode(.{ .int_literal = .{ .qt = .int, .literal_tok = p.tok_i } }),
            };
            try res.putValue(p);
            return res;
        },
        .keyword_generic => return p.genericSelection(),
        else => return null,
    }
}

fn makePredefinedIdentifier(p: *Parser, slice: []const u8) !Result {
    const gpa = p.comp.gpa;
    const array_qt = try p.comp.type_store.put(gpa, .{ .array = .{
        .elem = .{ .@"const" = true, ._index = .int_char },
        .len = .{ .fixed = slice.len },
    } });

    const val = try Value.intern(p.comp, .{ .bytes = slice });

    const str_lit = try p.addNode(.{ .string_literal_expr = .{ .qt = array_qt, .literal_tok = p.tok_i, .kind = .ascii } });
    try p.tree.value_map.put(gpa, str_lit, val);

    return .{ .qt = array_qt, .node = try p.addNode(.{
        .variable = .{
            .name_tok = p.tok_i,
            .qt = array_qt,
            .storage_class = .static,
            .thread_local = false,
            .implicit = true,
            .initializer = str_lit,
            .definition = null,
        },
    }) };
}

fn stringLiteral(p: *Parser) Error!Result {
    const gpa = p.comp.gpa;
    const string_start = p.tok_i;
    var string_end = p.tok_i;
    var string_kind: text_literal.Kind = .char;
    while (text_literal.Kind.classify(p.tok_ids[string_end], .string_literal)) |next| : (string_end += 1) {
        string_kind = string_kind.concat(next) catch {
            try p.err(string_end, .unsupported_str_cat, .{});
            while (p.tok_ids[p.tok_i].isStringLiteral()) : (p.tok_i += 1) {}
            return error.ParsingFailed;
        };
        if (string_kind == .unterminated) {
            // Diagnostic issued in preprocessor.
            p.tok_i = string_end + 1;
            return error.ParsingFailed;
        }
    }
    const count = string_end - p.tok_i;
    assert(count > 0);

    const char_width = string_kind.charUnitSize(p.comp);

    const strings_top = p.strings.items.len;
    defer p.strings.items.len = strings_top;

    const literal_start = mem.alignForward(usize, strings_top, @backingInt(char_width));
    try p.strings.resize(gpa, literal_start);

    while (p.tok_i < string_end) : (p.tok_i += 1) {
        const this_kind = text_literal.Kind.classify(p.tok_ids[p.tok_i], .string_literal).?;
        const slice = this_kind.contentSlice(p.tokSlice(p.tok_i));
        var char_literal_parser: text_literal.Parser = .{
            .comp = p.comp,
            .literal = slice,
            .kind = this_kind,
            .max_codepoint = 0x10ffff,
            .loc = p.pp.tokens.items(.loc)[p.tok_i],
            .expansion_locs = p.pp.expansionSlice(p.tok_i),
            .incorrect_encoding_is_error = count > 1,
        };

        try p.strings.ensureUnusedCapacity(gpa, (slice.len + 1) * @backingInt(char_width)); // +1 for null terminator
        while (try char_literal_parser.next()) |item| switch (item) {
            .value => |v| {
                switch (char_width) {
                    .@"1" => p.strings.appendAssumeCapacity(@intCast(v)),
                    .@"2" => {
                        const word: u16 = @intCast(v);
                        p.strings.appendSliceAssumeCapacity(mem.asBytes(&word));
                    },
                    .@"4" => p.strings.appendSliceAssumeCapacity(mem.asBytes(&v)),
                }
            },
            .codepoint => |c| {
                switch (char_width) {
                    .@"1" => {
                        var buf: [4]u8 = undefined;
                        const written = std.unicode.utf8Encode(c, &buf) catch unreachable;
                        const encoded = buf[0..written];
                        p.strings.appendSliceAssumeCapacity(encoded);
                    },
                    .@"2" => {
                        var utf16_buf: [2]u16 = undefined;
                        var utf8_buf: [4]u8 = undefined;
                        const utf8_written = std.unicode.utf8Encode(c, &utf8_buf) catch unreachable;
                        const utf16_written = std.unicode.utf8ToUtf16Le(&utf16_buf, utf8_buf[0..utf8_written]) catch unreachable;
                        const bytes = std.mem.sliceAsBytes(utf16_buf[0..utf16_written]);
                        p.strings.appendSliceAssumeCapacity(bytes);
                    },
                    .@"4" => {
                        const val: u32 = c;
                        p.strings.appendSliceAssumeCapacity(mem.asBytes(&val));
                    },
                }
            },
            .improperly_encoded => |bytes| {
                if (count > 1) {
                    return error.ParsingFailed;
                }
                p.strings.appendSliceAssumeCapacity(bytes);
            },
            .utf8_text => |view| {
                switch (char_width) {
                    .@"1" => p.strings.appendSliceAssumeCapacity(view.bytes),
                    .@"2" => {
                        const capacity_slice: []align(@alignOf(u16)) u8 = @alignCast(p.strings.allocatedSlice()[literal_start..]);
                        const dest_len = std.mem.alignBackward(usize, capacity_slice.len, 2);
                        const dest = std.mem.bytesAsSlice(u16, capacity_slice[0..dest_len]);
                        const words_written = std.unicode.utf8ToUtf16Le(dest, view.bytes) catch unreachable;
                        p.strings.resize(gpa, p.strings.items.len + words_written * 2) catch unreachable;
                    },
                    .@"4" => {
                        var it = view.iterator();
                        while (it.nextCodepoint()) |codepoint| {
                            const val: u32 = codepoint;
                            p.strings.appendSliceAssumeCapacity(mem.asBytes(&val));
                        }
                    },
                }
            },
        };
    }
    p.strings.appendNTimesAssumeCapacity(0, @backingInt(char_width));
    const slice = p.strings.items[literal_start..];

    // TODO this won't do anything if there is a cache hit
    const interned_align = mem.alignForward(
        usize,
        p.comp.interner.strings.items.len,
        string_kind.internalStorageAlignment(p.comp),
    );
    try p.comp.interner.strings.resize(gpa, interned_align);

    const val = try Value.intern(p.comp, .{ .bytes = slice });

    const array_qt = try p.comp.type_store.put(gpa, .{ .array = .{
        .elem = string_kind.elementType(p.comp),
        .len = .{ .fixed = @divExact(slice.len, @backingInt(char_width)) },
    } });
    const res: Result = .{
        .qt = array_qt,
        .val = val,
        .node = try p.addNode(.{ .string_literal_expr = .{
            .literal_tok = string_start,
            .qt = array_qt,
            .kind = switch (string_kind) {
                .char, .unterminated => .ascii,
                .wide => .wide,
                .utf_8 => .utf8,
                .utf_16 => .utf16,
                .utf_32 => .utf32,
            },
        } }),
    };
    try res.putValue(p);
    return res;
}

fn charLiteral(p: *Parser) Error!?Result {
    const literal = p.tok_i;
    p.tok_i += 1;

    const tok_id = p.tok_ids[literal];
    const char_kind = text_literal.Kind.classify(tok_id, .char_literal) orelse {
        if (tok_id == .empty_char_literal) {
            try p.err(literal, .empty_char_literal_error, .{});
        } else if (tok_id == .unterminated_char_literal) {
            try p.err(literal, .unterminated_char_literal_error, .{});
        } else unreachable;
        return .{
            .qt = .int,
            .val = .zero,
            .node = try p.addNode(.{ .char_literal = .{ .qt = .int, .literal_tok = literal, .kind = .ascii } }),
        };
    };

    var char_literal_parser: text_literal.Parser = .{
        .comp = p.comp,
        .literal = char_kind.contentSlice(p.tokSlice(literal)),
        .kind = char_kind,
        .max_codepoint = char_kind.maxCodepoint(p.comp),
        .loc = p.pp.tokens.items(.loc)[literal],
        .expansion_locs = p.pp.expansionSlice(literal),
    };
    const parsed = try char_literal_parser.parse();

    const char_literal_qt = char_kind.charLiteralType(p.comp);
    const res: Result = .{
        .qt = char_literal_qt,
        .val = switch (parsed) {
            inline else => |v| try Value.int(v, p.comp),
        },
        .node = try p.addNode(.{ .char_literal = .{
            .qt = char_literal_qt,
            .literal_tok = literal,
            .kind = switch (char_kind) {
                .char, .unterminated => .ascii,
                .wide => .wide,
                .utf_8 => .utf8,
                .utf_16 => .utf16,
                .utf_32 => .utf32,
            },
        } }),
    };
    try p.tree.value_map.put(p.comp.gpa, res.node, res.val);
    return res;
}

fn parseFloat(p: *Parser, buf: []const u8, suffix: number_literal.Suffix, tok_i: TokenIndex) !Result {
    const qt: QualType = switch (suffix) {
        .None, .I => .double,
        .F, .IF => .float,
        .F16, .IF16 => .float16,
        .BF16 => .bf16,
        .L, .IL => .long_double,
        .W, .IW => p.comp.float80Type().?,
        .Q, .IQ, .F128, .IF128 => .float128,
        .F32, .IF32 => .float32,
        .F64, .IF64 => .float64,
        .F32x, .IF32x => .float32x,
        .F64x, .IF64x => .float64x,
        .D32 => .dfloat32,
        .D64 => .dfloat64,
        .D128 => .dfloat128,
        .D64x => .dfloat64x,
        else => unreachable,
    };
    const val = try Value.intern(p.comp, key: {
        try p.strings.ensureUnusedCapacity(p.comp.gpa, buf.len);

        const strings_top = p.strings.items.len;
        defer p.strings.items.len = strings_top;
        for (buf) |c| {
            if (c != '\'') p.strings.appendAssumeCapacity(c);
        }

        const float = std.fmt.parseFloat(f128, p.strings.items[strings_top..]) catch unreachable;
        break :key switch (qt.bitSizeof(p.comp)) {
            16 => .{ .float = .{ .f16 = @floatCast(float) } },
            32 => .{ .float = .{ .f32 = @floatCast(float) } },
            64 => .{ .float = .{ .f64 = @floatCast(float) } },
            80 => .{ .float = .{ .f80 = @floatCast(float) } },
            128 => .{ .float = .{ .f128 = @floatCast(float) } },
            else => unreachable,
        };
    });
    var res: Result = .{
        .qt = qt,
        .node = try p.addNode(.{ .float_literal = .{ .qt = qt, .literal_tok = tok_i } }),
        .val = val,
    };
    if (suffix.isImaginary()) {
        try p.err(tok_i, .gnu_imaginary_constant, .{});
        res.qt = try qt.toComplex(p.comp);

        res.val = try Value.intern(p.comp, switch (qt.bitSizeof(p.comp)) {
            16 => .{ .complex = .{ .cf16 = .{ 0.0, val.toFloat(f16, p.comp) } } },
            32 => .{ .complex = .{ .cf32 = .{ 0.0, val.toFloat(f32, p.comp) } } },
            64 => .{ .complex = .{ .cf64 = .{ 0.0, val.toFloat(f64, p.comp) } } },
            80 => .{ .complex = .{ .cf80 = .{ 0.0, val.toFloat(f80, p.comp) } } },
            128 => .{ .complex = .{ .cf128 = .{ 0.0, val.toFloat(f128, p.comp) } } },
            else => unreachable,
        });
        try res.un(p, .imaginary_literal, tok_i);
    }
    return res;
}

fn fixedSizeInt(p: *Parser, base: u8, buf: []const u8, suffix: number_literal.Suffix, tok_i: TokenIndex) !Result {
    var val: u64 = 0;
    var overflow = false;
    for (buf) |c| {
        const digit: u64 = switch (c) {
            '0'...'9' => c - '0',
            'A'...'Z' => c - 'A' + 10,
            'a'...'z' => c - 'a' + 10,
            '\'' => continue,
            else => unreachable,
        };

        if (val != 0) {
            const product, const overflowed = @mulWithOverflow(val, base);
            if (overflowed != 0) {
                overflow = true;
            }
            val = product;
        }
        const sum, const overflowed = @addWithOverflow(val, digit);
        if (overflowed != 0) overflow = true;
        val = sum;
    }
    var res: Result = .{
        .val = try Value.int(val, p.comp),
        .node = undefined, // set later
    };
    if (overflow) {
        try p.err(tok_i, .int_literal_too_big, .{});
        res.qt = .ulong_long;
        res.node = try p.addNode(.{ .int_literal = .{ .qt = res.qt, .literal_tok = tok_i } });
        try res.putValue(p);
        return res;
    }
    const interned_val = try Value.int(val, p.comp);
    if (suffix.isSignedInteger() and base == 10) {
        const max_int = try Value.maxInt(p.comp.type_store.intmax, p.comp);
        if (interned_val.compare(.gt, max_int, p.comp)) {
            try p.err(tok_i, .implicitly_unsigned_literal, .{});
        }
    }

    const qts: []const QualType = if (suffix.signedness() == .unsigned)
        &.{ .uint, .ulong, .ulong_long }
    else if (base == 10)
        &.{ .int, .long, .long_long }
    else
        &.{ .int, .uint, .long, .ulong, .long_long, .ulong_long };

    const suffix_qt: QualType = switch (suffix) {
        .None, .I => .int,
        .U, .IU => .uint,
        .UL, .IUL => .ulong,
        .ULL, .IULL => .ulong_long,
        .L, .IL => .long,
        .LL, .ILL => .long_long,
        .I8 => p.getMSVCIntSuffixType(.@"8", .signed),
        .UI8 => p.getMSVCIntSuffixType(.@"8", .unsigned),
        .I16 => p.getMSVCIntSuffixType(.@"16", .signed),
        .UI16 => p.getMSVCIntSuffixType(.@"16", .unsigned),
        .I32 => p.getMSVCIntSuffixType(.@"32", .signed),
        .UI32 => p.getMSVCIntSuffixType(.@"32", .unsigned),
        .I64 => p.getMSVCIntSuffixType(.@"64", .signed),
        .UI64 => p.getMSVCIntSuffixType(.@"64", .unsigned),
        else => unreachable,
    };

    if (suffix.isMSVCExtension()) {
        res.qt = suffix_qt; // No type promotion for MSVC suffixes
        _ = try res.val.intCast(suffix_qt, p.comp); // No diagnostic for truncation or sign change for MSVC exact-width types
    } else {
        for (qts) |qt| {
            res.qt = qt;
            if (res.qt.intRankOrder(suffix_qt, p.comp).compare(.lt)) continue;
            const max_int = try Value.maxInt(res.qt, p.comp);
            if (interned_val.compare(.lte, max_int, p.comp)) break;
        } else switch (p.comp.langopts.emulate) {
            .no, .gcc => if (p.comp.target.hasInt128()) {
                res.qt = .int128;
            } else {
                res.qt = .long_long;
            },
            .msvc, .clang => res.qt = .ulong_long,
        }
    }

    res.node = try p.addNode(.{ .int_literal = .{ .qt = res.qt, .literal_tok = tok_i } });
    try res.putValue(p);
    return res;
}

fn parseInt(p: *Parser, prefix: number_literal.Prefix, buf: []const u8, suffix: number_literal.Suffix, tok_i: TokenIndex) !Result {
    const base = @backingInt(prefix);
    var res = if (suffix.isBitInt())
        try p.bitInt(base, buf, suffix, tok_i)
    else
        try p.fixedSizeInt(base, buf, suffix, tok_i);

    if (suffix.isImaginary()) {
        try p.err(tok_i, .gnu_imaginary_constant, .{});
        res.qt = try res.qt.toComplex(p.comp);
        res.val = .{};
        try res.un(p, .imaginary_literal, tok_i);
    }
    return res;
}

fn bitInt(p: *Parser, base: u8, buf: []const u8, suffix: number_literal.Suffix, tok_i: TokenIndex) Error!Result {
    const gpa = p.comp.gpa;

    var managed = try big.int.Managed.init(gpa);
    defer managed.deinit();

    {
        try p.strings.ensureUnusedCapacity(gpa, buf.len);

        const strings_top = p.strings.items.len;
        defer p.strings.items.len = strings_top;
        for (buf) |c| {
            if (c != '\'') p.strings.appendAssumeCapacity(c);
        }

        managed.setString(base, p.strings.items[strings_top..]) catch |e| switch (e) {
            error.InvalidBase => unreachable, // `base` is one of 2, 8, 10, 16
            error.InvalidCharacter => unreachable, // digits validated by Tokenizer
            else => |er| return er,
        };
    }
    const c = managed.toConst();
    const bits_needed: std.math.IntFittingRange(0, Compilation.bit_int_max_bits) = blk: {
        // Literal `0` requires at least 1 bit
        const count = @max(1, c.bitCountTwosComp());
        // The wb suffix results in a _BitInt that includes space for the sign bit even if the
        // value of the constant is positive or was specified in hexadecimal or octal notation.
        const sign_bits = @intFromBool(suffix.isSignedInteger());
        const bits_needed = count + sign_bits;
        break :blk @intCast(bits_needed);
    };

    const int_qt = try p.comp.type_store.put(gpa, .{ .bit_int = .{
        .bits = bits_needed,
        .signedness = suffix.signedness(),
    } });
    const res: Result = .{
        .val = try Value.intern(p.comp, .{ .int = .{ .big_int = c } }),
        .qt = int_qt,
        .node = try p.addNode(.{ .int_literal = .{ .qt = int_qt, .literal_tok = tok_i } }),
    };
    try res.putValue(p);
    return res;
}

/// Using an explicit `tok_i` parameter instead of `p.tok_i` makes it easier
/// to parse numbers in pragma handlers.
pub fn parseNumberToken(p: *Parser, num: TokenIndex) Error!Result {
    var number_literal_parser: number_literal.Parser = .{
        .comp = p.comp,
        .literal = p.tokSlice(num),
        .loc = p.pp.tokens.items(.loc)[num],
        .expansion_locs = p.pp.expansionSlice(num),
    };
    const parsed = try number_literal_parser.parse();

    if (parsed.is_float) {
        return p.parseFloat(parsed.bytes, parsed.suffix, num);
    } else {
        return p.parseInt(parsed.prefix, parsed.bytes, parsed.suffix, num);
    }
}

fn ppNum(p: *Parser) Error!Result {
    const num = p.tok_i;
    p.tok_i += 1;
    var res = try p.parseNumberToken(num);
    try res.putValue(p);
    return res;
}

/// genericSelection : keyword_generic '(' assignExpr ',' genericAssoc (',' genericAssoc)* ')'
/// genericAssoc
///  : typeName ':' assignExpr
///  | keyword_default ':' assignExpr
fn genericSelection(p: *Parser) Error!?Result {
    const gpa = p.comp.gpa;
    const kw_generic = p.tok_i;
    try p.diagnoseC11Keyword();
    p.tok_i += 1;
    const l_paren = try p.expectToken(.l_paren);
    const controlling_tok = p.tok_i;

    const controlling = try p.expectResult(try p.binaryExpr(.conditional, false));
    var controlling_qt = controlling.qt;
    if (controlling_qt.is(p.comp, .array)) {
        controlling_qt = try controlling_qt.decay(p.comp);
    } else if (p.tree.isLval(controlling.node)) {
        controlling_qt = controlling_qt.nonAtomic(p.comp).unqualified();
    }
    _ = try p.expectToken(.comma);

    const list_buf_top = p.list_buf.items.len;
    defer p.list_buf.items.len = list_buf_top;

    // Use param_buf to store the token indexes of previous cases
    const param_buf_top = p.param_buf.items.len;
    defer p.param_buf.items.len = param_buf_top;

    var default_tok: ?TokenIndex = null;
    var default: Result = undefined;
    var chosen_tok: ?TokenIndex = null;
    var chosen: Result = undefined;

    while (true) {
        const start = p.tok_i;
        if (try p.typeName()) |qt| blk: {
            switch (qt.base(p.comp).type) {
                .array => try p.err(start, .generic_array_type, .{}),
                .func => try p.err(start, .generic_func_type, .{}),
                else => if (qt.isQualified()) {
                    try p.err(start, .generic_qual_type, .{});
                },
            }

            const colon = try p.expectToken(.colon);
            var res = try p.genericAssocExpr();
            res.node = try p.addNode(.{
                .generic_association_expr = .{
                    .colon_tok = colon,
                    .association_qt = qt,
                    .expr = res.node,
                },
            });
            try p.list_buf.append(gpa, res.node);
            try p.param_buf.append(gpa, .{ .name = undefined, .qt = qt, .name_tok = start, .node = .null });

            if (qt.eql(controlling_qt, p.comp)) {
                if (chosen_tok == null) {
                    chosen = res;
                    chosen_tok = start;
                    break :blk;
                }
            }

            const previous_items = p.param_buf.items[0 .. p.param_buf.items.len - 1][param_buf_top..];
            for (previous_items) |prev_item| {
                if (prev_item.qt.eql(qt, p.comp)) {
                    try p.err(start, .generic_duplicate, .{qt});
                    try p.err(prev_item.name_tok, .generic_duplicate_here, .{qt});
                }
            }
        } else if (p.eatToken(.keyword_default)) |tok| {
            _ = try p.expectToken(.colon);
            var res = try p.genericAssocExpr();
            res.node = try p.addNode(.{
                .generic_default_expr = .{
                    .default_tok = tok,
                    .expr = res.node,
                },
            });

            if (default_tok) |prev| {
                try p.err(tok, .generic_duplicate_default, .{});
                try p.err(prev, .previous_case, .{});
            }
            default = res;
            default_tok = tok;
        } else {
            if (p.list_buf.items.len == list_buf_top) {
                try p.err(p.tok_i, .expected_type, .{});
                return error.ParsingFailed;
            }
            break;
        }
        if (p.eatToken(.comma) == null) break;
    }
    try p.expectClosing(l_paren, .r_paren);

    if (chosen_tok == null) {
        if (default_tok != null) {
            chosen = default;
        } else {
            try p.err(controlling_tok, .generic_no_match, .{controlling_qt});
            return error.ParsingFailed;
        }
    } else if (default_tok != null) {
        try p.list_buf.append(gpa, default.node);
    }

    for (p.list_buf.items[list_buf_top..], list_buf_top..) |item, i| {
        if (item == chosen.node) {
            _ = p.list_buf.orderedRemove(i);
            break;
        }
    }

    if (p.getBuiltinRef(chosen.node)) |builtin_ref| {
        try p.checkBuiltinCalled(builtin_ref.name_tok, kw_generic);
    }

    return .{
        .qt = chosen.qt,
        .val = chosen.val,
        .node = try p.addNode(.{
            .generic_expr = .{
                .generic_tok = kw_generic,
                .controlling = controlling.node,
                .chosen = chosen.node,
                .qt = chosen.qt,
                .rest = p.list_buf.items[list_buf_top..],
            },
        }),
    };
}

/// Parses the expression of a generic association. If that expression is just a
/// builtin function, the builtin is checked to be called once it is chosen.
fn genericAssocExpr(p: *Parser) Error!Result {
    const saved_assoc_start = p.generic_assoc_start;
    defer p.generic_assoc_start = saved_assoc_start;
    p.generic_assoc_start = p.tok_i;
    return p.expect(assignExpr);
}

test "Node locations" {
    var diagnostics: Diagnostics = .{
        .output = .ignore,
    };
    var comp = try Compilation.init(.testing);
    defer comp.deinit();
    comp.diagnostics = &diagnostics;

    const file = try comp.addSourceFromBuffer("file.c",
        \\int foo = 5;
        \\int bar = 10;
        \\int main(void) {}
        \\
    );

    const builtin_macros = try comp.generateBuiltinMacros(.no_system_defines);

    var pp = try Preprocessor.init(&comp, .testing);
    defer pp.deinit();
    try pp.addBuiltinMacros();

    _ = try pp.preprocess(builtin_macros);

    const eof = try pp.preprocess(file);
    try pp.addToken(eof);

    var tree = try Parser.parse(&pp);
    defer tree.deinit();

    for (tree.root_decls.items[tree.root_decls.items.len - 3 ..], 0..) |node, i| {
        const slice = tree.tokSlice(node.tok(&tree));
        const expected_slice = switch (i) {
            0 => "foo",
            1 => "bar",
            2 => "main",
            else => unreachable,
        };
        try std.testing.expectEqualStrings(expected_slice, slice);

        const loc = node.loc(&tree).expand(&comp);
        const expected_col: u32 = switch (i) {
            0 => 5,
            1 => 5,
            2 => 5,
            else => unreachable,
        };
        try std.testing.expectEqual(expected_col, loc.col);

        const expected_line_no = i + 1;
        try std.testing.expectEqual(expected_line_no, loc.line_no);

        const expected_source_path = "file.c";
        try std.testing.expectEqualStrings(expected_source_path, loc.path);

        const expected_source_kind = Source.Kind.user;
        try std.testing.expectEqual(expected_source_kind, loc.kind);
    }
}
