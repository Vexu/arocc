//! Intraprocedural control flow over the typed AST. Linear evaluation shares a
//! block and each event is an AST index, not a copy of the node. Event order is
//! a traversal order, not a C sequenced-before relation for unordered operands.
const CFG = @This();
const std = @import("std");
const Tree = @import("Tree.zig");
const QualType = @import("TypeStore.zig").QualType;
const Value = @import("Value.zig");
const Node = Tree.Node;
const Allocator = std.mem.Allocator;

pub const BlockId = enum(u32) { _ };
const OptBlock = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    fn pack(id: BlockId) OptBlock {
        return @fromBackingInt(@backingInt(id));
    }

    fn unpack(id: OptBlock) ?BlockId {
        return if (id == .none) null else @fromBackingInt(@backingInt(id));
    }
};

/// Separate columns keep the block table at 13 bytes per capacity slot
/// without reducing the range of event offsets or block IDs.
const BlockRepr = struct {
    event_start: u32,
    operands: [2]u32,
    tag: TermTag,
};

const TermTag = enum(u8) { stop, jump, branch, dispatch, ret, noreturn };

const Terminator = union(TermTag) {
    stop,
    jump: BlockId,
    branch: struct { yes: OptBlock, no: OptBlock },
    dispatch: struct { start: u32, len: u32 },
    ret,
    noreturn,

    fn pack(term: Terminator) [2]u32 {
        return switch (term) {
            .stop, .ret, .noreturn => .{ 0, 0 },
            .jump => |target| .{ @backingInt(target), 0 },
            .branch => |targets| .{ @backingInt(targets.yes), @backingInt(targets.no) },
            .dispatch => |range| .{ range.start, range.len },
        };
    }

    fn unpack(tag: TermTag, operands: [2]u32) Terminator {
        return switch (tag) {
            .stop => .stop,
            .ret => .ret,
            .noreturn => .noreturn,
            .jump => .{ .jump = @fromBackingInt(operands[0]) },
            .branch => .{ .branch = .{ .yes = @fromBackingInt(operands[0]), .no = @fromBackingInt(operands[1]) } },
            .dispatch => .{ .dispatch = .{ .start = operands[0], .len = operands[1] } },
        };
    }
};

const CaseEdge = struct {
    target: BlockId,
    /// A case label, or null for the default/no-match edge.
    label: Node.OptIndex,
};

pub const Edge = struct {
    target: BlockId,
    kind: union(enum) {
        flow,
        on_true,
        on_false,
        case: Node.Index,
        default,
        ret,
        noreturn,
    },

    /// Completion by reaching the end of the function body, not an explicit
    /// return or a noreturn call. Reachability is up to the consumer.
    pub fn exitsByFallingThrough(edge: Edge) bool {
        return edge.target == exit and edge.kind != .ret and edge.kind != .noreturn;
    }
};

pub const Successors = struct {
    first: ?Edge = null,
    second: ?Edge = null,
    cases: []const CaseEdge = &.{},

    pub fn next(iter: *Successors) ?Edge {
        if (iter.first) |edge| {
            iter.first = null;
            return edge;
        }
        if (iter.second) |edge| {
            iter.second = null;
            return edge;
        }
        if (iter.cases.len == 0) return null;
        const case = iter.cases[0];
        iter.cases = iter.cases[1..];
        return .{ .target = case.target, .kind = if (case.label.unpack()) |label| .{ .case = label } else .default };
    }
};

pub const entry: BlockId = @fromBackingInt(@intCast(0));
pub const exit: BlockId = @fromBackingInt(@intCast(1));
pub const BuildError = Allocator.Error || error{UnsupportedControlFlow};

blocks: std.MultiArrayList(BlockRepr) = .empty,
events: std.ArrayList(Node.Index) = .empty,
cases: std.ArrayList(CaseEdge) = .empty,
/// Alternate operand evaluation orders may change which transfers execute.
/// Analyses that require those alternatives must not assume this graph is exact.
ordered_transfer_approximation: bool = false,

/// The tree must outlive uses of the node indices in the graph.
pub fn build(tree: *const Tree, gpa: Allocator, body: Node.Index) BuildError!CFG {
    var b: Builder = .{ .tree = tree, .gpa = gpa };
    errdefer b.cfg.deinit(gpa);
    defer b.labels.deinit(gpa);
    defer b.gotos.deinit(gpa);
    defer b.pending_cases.deinit(gpa);
    _ = try b.block(.stop);
    const end = try b.block(.stop);
    b.seal(end);
    const first = try b.stmt(body, exit, .{});
    b.setTerminator(entry, .{ .jump = first });
    for (b.gotos.items) |jump| {
        const target = b.labels.get(tree.tokSlice(jump.label_tok)) orelse return error.UnsupportedControlFlow;
        b.setTerminator(jump.source, .{ .jump = target });
    }
    // Building backwards lets us append without allocating a list per block.
    // Reverse each block in place to expose events in traversal order.
    for (b.cfg.blocks.items(.event_start), 0..) |start, i| {
        std.mem.reverse(Node.Index, b.cfg.events.items[start..b.cfg.eventEnd(i)]);
    }
    return b.cfg;
}

pub fn deinit(cfg: *CFG, gpa: Allocator) void {
    cfg.blocks.deinit(gpa);
    cfg.events.deinit(gpa);
    cfg.cases.deinit(gpa);
    cfg.* = undefined;
}

pub fn blockCount(cfg: *const CFG) usize {
    return cfg.blocks.len;
}

fn eventEnd(cfg: *const CFG, index: usize) usize {
    return if (index + 1 == cfg.blockCount()) cfg.events.items.len else cfg.blocks.items(.event_start)[index + 1];
}

pub fn blockEvents(cfg: *const CFG, id: BlockId) []const Node.Index {
    const i = @backingInt(id);
    const start = cfg.blocks.items(.event_start)[i];
    const branch_operand: usize = @intFromBool(cfg.blocks.items(.tag)[i] == .branch);
    return cfg.events.items[start .. cfg.eventEnd(i) - branch_operand];
}

/// The expression tested by this block, not a second evaluation event.
pub fn branchCondition(cfg: *const CFG, id: BlockId) ?Node.Index {
    const i = @backingInt(id);
    return if (cfg.blocks.items(.tag)[i] == .branch) cfg.events.items[cfg.eventEnd(i) - 1] else null;
}

pub fn successors(cfg: *const CFG, id: BlockId) Successors {
    const i = @backingInt(id);
    const blocks = cfg.blocks.slice();
    return switch (Terminator.unpack(blocks.items(.tag)[i], blocks.items(.operands)[i])) {
        .stop => .{},
        .jump => |target| .{ .first = .{ .target = target, .kind = .flow } },
        .branch => |branch| .{
            .first = if (branch.yes.unpack()) |target| .{ .target = target, .kind = .on_true } else null,
            .second = if (branch.no.unpack()) |target| .{ .target = target, .kind = .on_false } else null,
        },
        .dispatch => |range| .{ .cases = cfg.cases.items[range.start..][0..range.len] },
        .ret => .{ .first = .{ .target = exit, .kind = .ret } },
        .noreturn => .{ .first = .{ .target = exit, .kind = .noreturn } },
    };
}

pub fn dump(cfg: *const CFG, tree: *const Tree, gpa: Allocator, w: *std.Io.Writer) (Allocator.Error || std.Io.Writer.Error)!void {
    var live = try cfg.reachable(gpa);
    defer live.deinit(gpa);
    if (cfg.ordered_transfer_approximation) try w.writeAll("  transfer order approximated\n");
    for (0..cfg.blockCount()) |i| {
        const id: BlockId = @fromBackingInt(@intCast(i));
        try w.print("  B{d}", .{i});
        if (id == entry) try w.writeAll(" entry");
        if (id == exit) try w.writeAll(" exit");
        if (!live.isSet(i)) try w.writeAll(if (cfg.ordered_transfer_approximation) " not reached in chosen order" else " unreachable");
        try w.writeByte('\n');
        for (cfg.blockEvents(id)) |node| {
            try w.print("    {t} (AST {d})\n", .{ std.meta.activeTag(node.get(tree)), @backingInt(node) });
        }
        if (cfg.branchCondition(id)) |node| try w.print("    branch (AST {d})\n", .{@backingInt(node)});
        var iter = cfg.successors(id);
        while (iter.next()) |edge| {
            try w.print("    -> B{d} [{t}]", .{ @backingInt(edge.target), std.meta.activeTag(edge.kind) });
            if (edge.kind == .case) try w.print(" (AST {d})", .{@backingInt(edge.kind.case)});
            try w.writeByte('\n');
        }
    }
}

/// Reachable blocks in the represented graph. The caller owns the bit set.
pub fn reachable(cfg: *const CFG, gpa: Allocator) Allocator.Error!std.DynamicBitSetUnmanaged {
    var visited = try std.DynamicBitSetUnmanaged.initEmpty(gpa, cfg.blockCount());
    errdefer visited.deinit(gpa);
    try cfg.walk(gpa, &visited, {}, struct {
        fn stop(_: void, _: BlockId) WalkAction {
            return .follow;
        }
    }.stop);
    return visited;
}

/// Matches Clang's exit-cutoff rule: stop traversal at direct self calls.
/// Warn only if a self call was reached and no path reaches the exit first.
pub fn hasInfiniteRecursion(cfg: *const CFG, tree: *const Tree, gpa: Allocator, function: Node.Index) Allocator.Error!bool {
    if (cfg.ordered_transfer_approximation or !cfg.hasExitPredecessor()) return false;

    var visited = try std.DynamicBitSetUnmanaged.initEmpty(gpa, cfg.blockCount());
    defer visited.deinit(gpa);
    const Search = struct {
        cfg: *const CFG,
        tree: *const Tree,
        function: Node.Index,
        found: bool = false,

        fn visit(search: *@This(), id: BlockId) WalkAction {
            if (id == exit) return .finish;
            for (search.cfg.blockEvents(id)) |index| {
                if (!search.isSelfCall(index.get(search.tree))) continue;
                search.found = true;
                return .skip_successors;
            }
            return .follow;
        }

        fn isSelfCall(search: *const @This(), event: Node) bool {
            var node = event;
            if (node == .builtin_call_expr) {
                // Match Clang's warning for a direct self-call used as the
                // argument, without making it a runtime evaluation event.
                const call = node.builtin_call_expr;
                if (call.args.len != 1 or !std.mem.eql(u8, search.tree.tokSlice(call.builtin_tok), "__builtin_constant_p")) return false;
                node = call.args[0].get(search.tree);
                while (true) switch (node) {
                    .paren_expr => |paren| node = paren.operand.get(search.tree),
                    .cast => |cast| node = cast.operand.get(search.tree),
                    else => break,
                };
            }
            if (node != .call_expr) return false;
            const decl = directCallee(search.tree, node.call_expr.callee) orelse return false;
            return decl == search.function or decl.get(search.tree).function.definition == search.function;
        }
    };
    var search: Search = .{ .cfg = cfg, .tree = tree, .function = function };
    try cfg.walk(gpa, &visited, &search, Search.visit);
    return search.found and !visited.isSet(@backingInt(exit));
}

fn hasExitPredecessor(cfg: *const CFG) bool {
    for (0..cfg.blockCount()) |i| {
        var iter = cfg.successors(@fromBackingInt(@intCast(i)));
        while (iter.next()) |edge| if (edge.target == exit) return true;
    }
    return false;
}

const WalkAction = enum { follow, skip_successors, finish };

fn walk(cfg: *const CFG, gpa: Allocator, visited: *std.DynamicBitSetUnmanaged, context: anytype, comptime visit: fn (@TypeOf(context), BlockId) WalkAction) Allocator.Error!void {
    var work: std.ArrayList(BlockId) = .empty;
    defer work.deinit(gpa);
    try work.append(gpa, entry);
    visited.set(@backingInt(entry));
    while (work.pop()) |id| {
        switch (visit(context, id)) {
            .finish => return,
            .skip_successors => continue,
            .follow => {},
        }
        var iter = cfg.successors(id);
        while (iter.next()) |edge| {
            const index = @backingInt(edge.target);
            if (visited.isSet(index)) continue;
            visited.set(index);
            try work.append(gpa, edge.target);
        }
    }
}

fn directCallee(tree: *const Tree, callee: Node.Index) ?Node.Index {
    var node = callee;
    while (true) switch (node.get(tree)) {
        .paren_expr, .addr_of_expr, .deref_expr => |un| node = un.operand,
        .cast => |cast| if (cast.kind == .function_to_pointer) {
            node = cast.operand;
        } else return null,
        .decl_ref_expr => |ref| return if (ref.decl.get(tree) == .function) ref.decl else null,
        else => return null,
    };
}

const Builder = struct {
    const Context = struct {
        break_target: ?BlockId = null,
        continue_target: ?BlockId = null,
        switch_context: ?*Switch = null,
    };
    const Switch = struct {
        value: ?Value,
        matched: bool = false,
        has_default: bool = false,
        fallback: BlockId,
    };
    const OperandGroup = struct { events: bool = false, abrupt: bool = false };

    tree: *const Tree,
    gpa: Allocator,
    cfg: CFG = .{},
    /// Only the newest block may take more events. Seal it before exposing
    /// its start as an independent target (join, label or loop continuation).
    open: OptBlock = .none,
    abrupt_events: usize = 0,
    labels: std.StringHashMapUnmanaged(BlockId) = .empty,
    gotos: std.ArrayList(struct { source: BlockId, label_tok: Tree.TokenIndex }) = .empty,
    pending_cases: std.ArrayList(CaseEdge) = .empty,

    fn block(b: *Builder, terminator: Terminator) Allocator.Error!BlockId {
        const id: BlockId = @fromBackingInt(@intCast(b.cfg.blockCount()));
        try b.cfg.blocks.append(b.gpa, .{
            .event_start = @intCast(b.cfg.events.items.len),
            .operands = terminator.pack(),
            .tag = terminator,
        });
        b.open = OptBlock.pack(id);
        return id;
    }

    fn seal(b: *Builder, id: BlockId) void {
        if (b.open == OptBlock.pack(id)) b.open = .none;
    }

    fn setTerminator(b: *Builder, id: BlockId, terminator: Terminator) void {
        const blocks = b.cfg.blocks.slice();
        const i = @backingInt(id);
        blocks.items(.operands)[i] = terminator.pack();
        blocks.items(.tag)[i] = terminator;
    }

    fn step(b: *Builder, node: Node.Index, next: BlockId) Allocator.Error!BlockId {
        const id = if (b.open == OptBlock.pack(next)) next else try b.block(.{ .jump = next });
        try b.cfg.events.append(b.gpa, node);
        return id;
    }

    fn terminalEvent(b: *Builder, node: Node.Index, term: Terminator) Allocator.Error!BlockId {
        return b.step(node, try b.block(term));
    }

    fn constant(b: *Builder, node: Node.Index) ?Value {
        const value = b.tree.value_map.get(node) orelse return null;
        return if (value.opt_ref == .none) null else value;
    }

    /// Bounds live in the type, but can execute at the declaration or use
    /// site. Until evaluation is modeled, do not build a graph that omits it.
    fn rejectVariablyModified(b: *const Builder, initial: QualType) BuildError!void {
        var qt = initial;
        while (!qt.isInvalid() and !qt.isAuto()) {
            switch (qt.base(b.tree.comp).type) {
                .array => |array| {
                    if (array.len == .variable or array.len == .unspecified_variable) return error.UnsupportedControlFlow;
                    qt = array.elem;
                },
                .pointer => |pointer| qt = pointer.child,
                else => return,
            }
        }
    }

    // Build backwards: the continuation of each statement already exists.
    // Loops allocate an empty header first and connect its back edge afterward.
    fn stmt(b: *Builder, node: Node.Index, next: BlockId, ctx: Context) BuildError!BlockId {
        switch (node.get(b.tree)) {
            inline .compound_stmt, .decl_stmt => |s| {
                const children = switch (@TypeOf(s)) {
                    Node.CompoundStmt => s.body,
                    Node.DeclStmt => s.decls,
                    else => comptime unreachable,
                };
                var dest = next;
                var i = children.len;
                while (i > 0) {
                    i -= 1;
                    dest = try b.stmt(children[i], dest, ctx);
                }
                return dest;
            },
            .if_stmt => |s| {
                b.seal(next);
                const yes = try b.stmt(s.then_body, next, ctx);
                const no = if (s.else_body) |child| try b.stmt(child, next, ctx) else next;
                const cond = try b.condition(s.cond, yes, no, ctx);
                return if (s.init) |init| b.stmt(init, cond, ctx) else cond;
            },
            inline .while_stmt, .do_while_stmt => |s| {
                const header = try b.block(.stop);
                b.seal(header);
                var inner = ctx;
                inner.break_target = next;
                inner.continue_target = header;
                const body = try b.stmt(s.body, header, inner);
                const cond = try b.condition(s.cond, body, next, ctx);
                b.setTerminator(header, .{ .jump = cond });
                // The condition is a back-edge target, not a place to prepend
                // statements that precede the do-while in source order.
                b.seal(cond);
                return if (@TypeOf(s) == Node.WhileStmt) header else body;
            },
            .for_stmt => |s| {
                const header = try b.block(.stop);
                b.seal(header);
                const incr = if (s.incr) |increment| try b.expr(increment, header, ctx) else header;
                b.seal(incr);
                var inner = ctx;
                inner.break_target = next;
                inner.continue_target = incr;
                const body = try b.stmt(s.body, incr, inner);
                const cond = if (s.cond) |cond| try b.condition(cond, body, next, ctx) else body;
                b.setTerminator(header, .{ .jump = cond });
                return if (s.init) |init| b.stmt(init, header, ctx) else header;
            },
            .switch_stmt => |s| {
                b.seal(next);
                const top = b.pending_cases.items.len;
                var sw: Switch = .{ .fallback = next, .value = b.constant(s.cond) };
                var inner = ctx;
                inner.break_target = next;
                inner.switch_context = &sw;
                _ = try b.stmt(s.body, next, inner);
                if (!sw.matched) try b.pending_cases.append(b.gpa, .{ .target = sw.fallback, .label = .null });
                const cases = b.pending_cases.items[top..];
                const start: u32 = @intCast(b.cfg.cases.items.len);
                const len: u32 = @intCast(cases.len);
                try b.cfg.cases.appendSlice(b.gpa, cases);
                b.pending_cases.shrinkRetainingCapacity(top);
                const dispatch = try b.terminalEvent(node, .{ .dispatch = .{ .start = start, .len = len } });
                const cond = try b.expr(s.cond, dispatch, ctx);
                return if (s.init) |init| b.stmt(init, cond, ctx) else cond;
            },
            .case_stmt => |s| {
                const sw = ctx.switch_context orelse return error.UnsupportedControlFlow;
                const dest = try b.stmt(s.body, next, ctx);
                const label = try b.step(node, dest);
                b.seal(label);
                if (sw.value) |value| {
                    if (b.constant(s.start)) |lo| {
                        if (b.constant(s.end orelse s.start)) |hi| {
                            if (!value.compare(.gte, lo, b.tree.comp) or !value.compare(.lte, hi, b.tree.comp)) return label;
                            sw.matched = true;
                        }
                    }
                }
                try b.pending_cases.append(b.gpa, .{ .target = label, .label = .pack(node) });
                return label;
            },
            .default_stmt => |s| {
                const sw = ctx.switch_context orelse return error.UnsupportedControlFlow;
                if (sw.has_default) return error.UnsupportedControlFlow;
                sw.has_default = true;
                const dest = try b.stmt(s.body, next, ctx);
                const label = try b.step(node, dest);
                b.seal(label);
                sw.fallback = label;
                return label;
            },
            .break_stmt => |s| return if (s.label == null) b.terminalEvent(node, .{ .jump = ctx.break_target orelse return error.UnsupportedControlFlow }) else error.UnsupportedControlFlow,
            .continue_stmt => |s| return if (s.label == null) b.terminalEvent(node, .{ .jump = ctx.continue_target orelse return error.UnsupportedControlFlow }) else error.UnsupportedControlFlow,
            .return_stmt => |s| {
                if (s.operand == .implicit) return b.terminalEvent(node, .{ .jump = exit });
                const ret = try b.terminalEvent(node, .ret);
                return switch (s.operand) {
                    .expr => |operand| b.expr(operand, ret, ctx),
                    else => ret,
                };
            },
            .labeled_stmt => |s| {
                const dest = try b.stmt(s.body, next, ctx);
                const label = try b.step(node, dest);
                b.seal(label);
                const result = try b.labels.getOrPut(b.gpa, b.tree.tokSlice(s.label_tok));
                if (result.found_existing) return error.UnsupportedControlFlow;
                result.value_ptr.* = label;
                return label;
            },
            .goto_stmt => |s| {
                const jump = try b.terminalEvent(node, .stop);
                try b.gotos.append(b.gpa, .{ .source = jump, .label_tok = s.label_tok });
                return jump;
            },
            .computed_goto_stmt => return error.UnsupportedControlFlow,
            .asm_stmt => |s| {
                if (s.quals.goto) return error.UnsupportedControlFlow;
                var dest = try b.step(node, next);
                var group: OperandGroup = .{};
                for (s.outputs) |operand| dest = try b.unorderedOperand(operand.expr, dest, ctx, &group);
                for (s.inputs) |operand| dest = try b.unorderedOperand(operand.expr, dest, ctx, &group);
                return dest;
            },
            .variable => |s| {
                try b.rejectVariablyModified(s.qt);
                const dest = try b.step(node, next);
                return if (s.initializer) |init| b.expr(init, dest, ctx) else dest;
            },
            .typedef => |s| {
                try b.rejectVariablyModified(s.qt);
                return b.step(node, next);
            },
            else => return b.expr(node, next, ctx),
        }
    }

    fn condition(b: *Builder, node: Node.Index, yes: BlockId, no: BlockId, ctx: Context) BuildError!BlockId {
        b.seal(yes);
        b.seal(no);
        switch (node.get(b.tree)) {
            .paren_expr => |s| return b.condition(s.operand, yes, no, ctx),
            .bool_not_expr => |s| return b.condition(s.operand, no, yes, ctx),
            .bool_and_expr => |s| return b.condition(s.lhs, try b.condition(s.rhs, yes, no, ctx), no, ctx),
            .bool_or_expr => |s| return b.condition(s.lhs, yes, try b.condition(s.rhs, yes, no, ctx), ctx),
            .cond_expr => |s| {
                const lhs = try b.condition(s.then_expr, yes, no, ctx);
                const rhs = try b.condition(s.else_expr, yes, no, ctx);
                return b.condition(s.cond, lhs, rhs, ctx);
            },
            .binary_cond_expr => |s| return b.condition(s.cond, yes, try b.condition(s.else_expr, yes, no, ctx), ctx),
            .comma_expr => |s| return b.expr(s.lhs, try b.condition(s.rhs, yes, no, ctx), ctx),
            else => {
                if (yes == no) return b.expr(node, yes, ctx);
                const truth = if (b.constant(node)) |value| value.toBool(b.tree.comp) else null;
                const branch = try b.block(.{ .branch = .{
                    .yes = if (truth != false) .pack(yes) else .none,
                    .no = if (truth != true) .pack(no) else .none,
                } });
                // Stored after the evaluation events once the block is reversed.
                try b.cfg.events.append(b.gpa, node);
                return b.expr(node, branch, ctx);
            },
        }
    }

    // Do not enumerate permutations. Most operands cannot change the path to
    // another operand; when they can, flag the graph for cautious consumers.
    fn unorderedOperand(b: *Builder, node: Node.Index, next: BlockId, ctx: Context, group: *OperandGroup) BuildError!BlockId {
        const event_count = b.cfg.events.items.len;
        const abrupt_count = b.abrupt_events;
        const first = try b.expr(node, next, ctx);
        const abrupt = b.abrupt_events != abrupt_count;
        const events = abrupt or b.cfg.events.items.len != event_count;
        if ((abrupt and group.events) or (events and group.abrupt)) {
            b.cfg.ordered_transfer_approximation = true;
        }
        group.events = group.events or events;
        group.abrupt = group.abrupt or abrupt;
        return first;
    }

    fn unorderedList(b: *Builder, nodes: []const Node.Index, next: BlockId, ctx: Context, group: *OperandGroup) BuildError!BlockId {
        var dest = next;
        var i = nodes.len;
        while (i > 0) {
            i -= 1;
            dest = try b.unorderedOperand(nodes[i], dest, ctx, group);
        }
        return dest;
    }

    fn expr(b: *Builder, node: Node.Index, next: BlockId, ctx: Context) BuildError!BlockId {
        switch (node.get(b.tree)) {
            .bool_and_expr, .bool_or_expr, .cond_expr => return b.condition(node, next, next, ctx),
            .binary_cond_expr => |s| {
                b.seal(next);
                return b.condition(s.cond, next, try b.expr(s.else_expr, next, ctx), ctx);
            },
            .builtin_choose_expr => |s| {
                const truth = b.constant(s.cond) orelse return error.UnsupportedControlFlow;
                return b.expr(if (truth.toBool(b.tree.comp)) s.then_expr else s.else_expr, next, ctx);
            },
            .generic_expr => |s| return b.expr(s.chosen, next, ctx),
            .generic_association_expr => |s| return b.expr(s.expr, next, ctx),
            .generic_default_expr => |s| return b.expr(s.expr, next, ctx),
            .paren_expr => |s| return b.expr(s.operand, next, ctx),
            .stmt_expr => |s| {
                b.abrupt_events += 1;
                return b.stmt(s.operand, next, ctx);
            },
            .call_expr => |s| {
                const never_returns = if (b.tree.calledFunctionAttr(s.callee, .noreturn)) |info| info.attr != null else false;
                if (never_returns) b.abrupt_events += 1;
                const call = if (never_returns) try b.terminalEvent(node, .noreturn) else try b.step(node, next);
                var group: OperandGroup = .{};
                const args = try b.unorderedList(s.args, call, ctx, &group);
                return b.unorderedOperand(s.callee, args, ctx, &group);
            },
            .builtin_call_expr => |s| {
                const name = b.tree.tokSlice(s.builtin_tok);
                if (std.mem.eql(u8, name, "__builtin_constant_p")) return b.step(node, next);
                const never_returns = std.mem.eql(u8, name, "__builtin_unreachable") or std.mem.eql(u8, name, "__builtin_trap");
                if (never_returns) b.abrupt_events += 1;
                const call = if (never_returns) try b.terminalEvent(node, .noreturn) else try b.step(node, next);
                var group: OperandGroup = .{};
                return b.unorderedList(s.args, call, ctx, &group);
            },
            .builtin_convertvector => |s| return b.expr(s.operand, try b.step(node, next), ctx),
            .builtin_shufflevector => |s| {
                var group: OperandGroup = .{};
                return b.unorderedList(&.{ s.lhs, s.rhs }, try b.step(node, next), ctx, &group);
            },
            .builtin_shuffle => |s| {
                var group: OperandGroup = .{};
                var dest = try b.unorderedOperand(s.mask, try b.step(node, next), ctx, &group);
                if (s.vec1) |vec| dest = try b.unorderedOperand(vec, dest, ctx, &group);
                return b.unorderedOperand(s.vec0, dest, ctx, &group);
            },
            .array_access_expr => |s| {
                var group: OperandGroup = .{};
                return b.unorderedList(&.{ s.base, s.index }, try b.step(node, next), ctx, &group);
            },
            .member_access_expr, .member_access_ptr_expr => |s| return b.expr(s.base, try b.step(node, next), ctx),
            .compound_literal_expr => |s| return b.expr(s.initializer, try b.step(node, next), ctx),
            .array_init_expr, .struct_init_expr => |s| {
                var group: OperandGroup = .{};
                return b.unorderedList(s.items, try b.step(node, next), ctx, &group);
            },
            .union_init_expr => |s| {
                const dest = try b.step(node, next);
                return if (s.initializer) |init| b.expr(init, dest, ctx) else dest;
            },
            .cast => |s| {
                if (!s.implicit) try b.rejectVariablyModified(s.qt);
                return b.expr(s.operand, try b.step(node, next), ctx);
            },
            .comma_expr => |s| return b.expr(s.lhs, try b.expr(s.rhs, try b.step(node, next), ctx), ctx),
            .cond_dummy_expr, .compound_assign_dummy_expr => return next,
            .sizeof_expr, .countof_expr => |s| {
                try b.rejectVariablyModified(s.operand_qt);
                return b.step(node, next);
            },
            .alignof_expr => return b.step(node, next),
            inline else => |s| {
                if (@TypeOf(s) == Node.Binary) {
                    var group: OperandGroup = .{};
                    return b.unorderedList(&.{ s.lhs, s.rhs }, try b.step(node, next), ctx, &group);
                }
                if (@TypeOf(s) == Node.Unary) return b.expr(s.operand, try b.step(node, next), ctx);
                return b.step(node, next);
            },
        }
    }
};

test "compact block storage and terminator round-trip" {
    try std.testing.expectEqual(13, std.MultiArrayList(BlockRepr).capacityInBytes(1));
    const far: BlockId = @fromBackingInt(std.math.maxInt(u32) - 1);
    const terms = [_]Terminator{
        .stop,
        .{ .jump = far },
        .{ .branch = .{ .yes = .none, .no = OptBlock.pack(far) } },
        .{ .dispatch = .{ .start = 7, .len = 3 } },
        .ret,
        .noreturn,
    };
    for (terms) |term| {
        try std.testing.expectEqualDeep(term, Terminator.unpack(term, term.pack()));
    }
}

test "CFG edge classification distinguishes normal completion" {
    const expectations = [_]struct { edge: Edge, fallthrough: bool }{
        .{ .edge = .{ .target = exit, .kind = .flow }, .fallthrough = true },
        .{ .edge = .{ .target = exit, .kind = .on_false }, .fallthrough = true },
        .{ .edge = .{ .target = exit, .kind = .default }, .fallthrough = true },
        .{ .edge = .{ .target = exit, .kind = .ret }, .fallthrough = false },
        .{ .edge = .{ .target = exit, .kind = .noreturn }, .fallthrough = false },
        .{ .edge = .{ .target = entry, .kind = .flow }, .fallthrough = false },
    };
    for (expectations) |item| {
        try std.testing.expectEqual(item.fallthrough, item.edge.exitsByFallingThrough());
    }
}
