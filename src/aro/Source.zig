const std = @import("std");
const Compilation = @import("Compilation.zig");

pub const Id = bitpack struct(u32) {
    index: enum(u24) {
        unused = std.math.maxInt(u24) - 0,
        generated = std.math.maxInt(u24) - 1,
        _,
    },
    alias: bool = false,
    /// Expansion metadata shares the source ID word to keep Location at 12 bytes.
    macro_parameter: bool = false,
    /// Zero for non-invocations; the maximum value means the length is stored separately.
    macro_name_len: MacroNameLen = 0,

    pub const MacroNameLen = u6;
    pub const long_macro_name = std.math.maxInt(MacroNameLen);

    pub const unused: Id = .{ .index = .unused };
    pub const generated: Id = .{ .index = .generated };
};

/// Classifies the file for line marker output in -E mode
pub const Kind = enum {
    /// regular file
    user,
    /// Included from a system include directory
    system,
    /// Included from an "implicit extern C" directory
    extern_c_system,
};

pub const Location = struct {
    id: Id = .unused,
    byte_offset: u32 = 0,
    /// For long macro names in expansion frames, this indexes Compilation.long_macro_names.
    line: u32 = 0,

    pub fn asMacroParameter(loc: Location) Location {
        return .{
            .id = .{
                .index = loc.id.index,
                .alias = loc.id.alias,
                .macro_parameter = true,
                .macro_name_len = loc.id.macro_name_len,
            },
            .byte_offset = loc.byte_offset,
            .line = loc.line,
        };
    }

    pub fn eql(a: Location, b: Location, comp: *const Compilation) bool {
        return a.id == b.id and a.byte_offset == b.byte_offset and comp.expansionLine(a) == comp.expansionLine(b);
    }

    pub fn expand(loc: Location, comp: *const Compilation) ExpandedLocation {
        return loc.expandImpl(comp, false);
    }

    pub fn expandByteColumn(loc: Location, comp: *const Compilation) ExpandedLocation {
        return loc.expandImpl(comp, true);
    }

    fn expandImpl(loc: Location, comp: *const Compilation, byte_column: bool) ExpandedLocation {
        var result = comp.getSource(loc.id).lineColImpl(loc, byte_column);
        result.line_no = comp.expansionLine(loc);
        return result;
    }
};

pub const ExpandedLocation = struct {
    path: []const u8,
    line: []const u8,
    line_no: u32,
    col: u32,
    width: u32,
    end_with_splice: bool,
    kind: Kind,
};

const Source = @This();

path: []const u8,
buf: [:0]const u8,
id: Id,
/// each entry represents a byte position within `buf` where a backslash+newline was deleted
/// from the original raw buffer. The same position can appear multiple times if multiple
/// consecutive splices happened. Guaranteed to be non-decreasing
splice_locs: []const u32,
kind: Kind,

// Path of the umbrella framework. Slice of `path`.
umbrella_framework_path: ?[]const u8 = null,

pub fn lineCol(source: Source, loc: Location) ExpandedLocation {
    return source.lineColImpl(loc, false);
}

fn lineColImpl(source: Source, loc: Location, byte_column: bool) ExpandedLocation {
    var start: usize = 0;
    // find the start of the line which is either a newline or a splice
    if (std.mem.findScalarLast(u8, source.buf[0..loc.byte_offset], '\n')) |some| start = some + 1;
    const splice_index: u32 = for (source.splice_locs, 0..) |splice_offset, i| {
        if (splice_offset > start) {
            if (splice_offset < loc.byte_offset) {
                start = splice_offset;
                break @as(u32, @intCast(i)) + 1;
            }
            break @intCast(i);
        }
    } else @intCast(source.splice_locs.len);
    var i: usize = start;
    var col: u32 = 1;
    var width: u32 = 0;

    while (i < loc.byte_offset) : (col += 1) { // TODO this is still incorrect, but better
        const len = std.unicode.utf8ByteSequenceLength(source.buf[i]) catch {
            i += 1;
            continue;
        };
        const slice = source.buf[i..];
        if (len > slice.len) {
            break;
        }
        const cp = switch (len) {
            1 => slice[0],
            2 => std.unicode.utf8Decode2(slice[0..2].*),
            3 => std.unicode.utf8Decode3(slice[0..3].*),
            4 => std.unicode.utf8Decode4(slice[0..4].*),
            else => unreachable,
        } catch {
            i += 1;
            continue;
        };
        width += codepointWidth(cp);
        i += len;
    }

    // find the end of the line which is either a newline, EOF or a splice
    var nl = source.buf.len;
    var end_with_splice = false;
    if (std.mem.findScalar(u8, source.buf[start..], '\n')) |some| nl = some + start;
    if (source.splice_locs.len > splice_index and nl > source.splice_locs[splice_index] and source.splice_locs[splice_index] > start) {
        end_with_splice = true;
        nl = source.splice_locs[splice_index];
    }
    return .{
        .path = source.path,
        .line = source.buf[start..nl],
        .line_no = loc.line,
        .col = if (byte_column) @intCast(loc.byte_offset - start + 1) else col,
        .width = width,
        .end_with_splice = end_with_splice,
        .kind = source.kind,
    };
}

fn codepointWidth(cp: u32) u32 {
    return switch (cp) {
        0x1100...0x115F,
        0x2329,
        0x232A,
        0x2E80...0x303F,
        0x3040...0x3247,
        0x3250...0x4DBF,
        0x4E00...0xA4C6,
        0xA960...0xA97C,
        0xAC00...0xD7A3,
        0xF900...0xFAFF,
        0xFE10...0xFE19,
        0xFE30...0xFE6B,
        0xFF01...0xFF60,
        0xFFE0...0xFFE6,
        0x1B000...0x1B001,
        0x1F200...0x1F251,
        0x20000...0x3FFFD,
        0x1F300...0x1F5FF,
        0x1F900...0x1F9FF,
        => 2,
        else => 1,
    };
}
