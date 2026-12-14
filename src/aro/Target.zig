const std = @import("std");
const Abi = std.Target.Abi;
const Cpu = std.Target.Cpu;
const mem = std.mem;
const Os = std.Target.Os;
const testing = std.testing;

const builtin = @import("builtin");

const LangOpts = @import("LangOpts.zig");
const QualType = @import("TypeStore.zig").QualType;

const assert = std.debug.assert;

pub const Vendor = enum {
    apple,
    pc,
    scei,
    sie,
    freescale,
    ibm,
    imagination_technologies,
    mips,
    nvidia,
    csr,
    amd,
    mesa,
    suse,
    open_embedded,
    intel,
    unknown,

    const vendor_strings = std.StaticStringMap(Vendor).initComptime(.{
        .{ "apple", .apple },
        .{ "pc", .pc },
        .{ "scei", .scei },
        .{ "sie", .scei },
        .{ "fsl", .freescale },
        .{ "ibm", .ibm },
        .{ "img", .imagination_technologies },
        .{ "mti", .mips },
        .{ "nvidia", .nvidia },
        .{ "csr", .csr },
        .{ "amd", .amd },
        .{ "mesa", .mesa },
        .{ "suse", .suse },
        .{ "oe", .open_embedded },
        .{ "intel", .intel },
    });

    pub fn parse(candidate: []const u8) ?Vendor {
        return vendor_strings.get(candidate);
    }
};

pub const SubArch = enum {
    arm_v4t,
    arm_v5,
    arm_v5te,
    arm_v6,
    arm_v6k,
    arm_v6m,
    arm_v6t2,
    arm_v7,
    arm_v7a,
    arm_v7r,
    arm_v7em,
    arm_v7k,
    arm_v7m,
    arm_v7s,
    arm_v7ve,
    arm_v8,
    arm_v8_1a,
    arm_v8_1m_mainline,
    arm_v8_2a,
    arm_v8_3a,
    arm_v8_4a,
    arm_v8_5a,
    arm_v8_6a,
    arm_v8_7a,
    arm_v8_8a,
    arm_v8_9a,
    arm_v8m_baseline,
    arm_v8m_mainline,
    arm_v8r,
    arm_v9,
    arm_v9_1a,
    arm_v9_2a,
    arm_v9_3a,
    arm_v9_4a,
    arm_v9_5a,
    arm_v9_6a,

    aarch64_arm64e,
    aarch64_arm64ec,

    mips_r6,

    powerpc_spe,

    spirv_v10,
    spirv_v11,
    spirv_v12,
    spirv_v13,
    spirv_v14,
    spirv_v15,
    spirv_v16,

    pub fn toFeature(sub: SubArch, arch: Cpu.Arch) ?std.Target.Cpu.Feature.Set.Index {
        // if (arch.isPowerPC()) {
        //     if (sub == .powerpc_spe) return @backingInt(std.Target.powerpc.Feature.spe);
        // } else
        if (arch.isMips32()) {
            return @backingInt(std.Target.mips.Feature.mips32r6);
        } else if (arch.isMips64()) {
            return @backingInt(std.Target.mips.Feature.mips64r6);
        } else if (arch.isSpirv()) {
            const spirv = std.Target.spirv.Feature;
            return @backingInt(switch (sub) {
                // .spirv_v10 => spirv.v1_0,
                .spirv_v11 => spirv.v1_1,
                .spirv_v12 => spirv.v1_2,
                .spirv_v13 => spirv.v1_3,
                .spirv_v14 => spirv.v1_4,
                .spirv_v15 => spirv.v1_5,
                .spirv_v16 => spirv.v1_6,
                else => return null,
            });
        } else if (arch.isAarch64()) {
            const aarch64 = std.Target.aarch64.Feature;
            return @backingInt(switch (sub) {
                .arm_v8_1a => aarch64.v8_1a,
                .arm_v8_2a => aarch64.v8_2a,
                .arm_v8_3a => aarch64.v8_3a,
                .arm_v8_4a => aarch64.v8_4a,
                .arm_v8_5a => aarch64.v8_5a,
                .arm_v8_6a => aarch64.v8_6a,
                .arm_v8_7a => aarch64.v8_7a,
                .arm_v8_8a => aarch64.v8_8a,
                .arm_v8_9a => aarch64.v8_9a,
                .arm_v8m_baseline => return null,
                .arm_v8r => aarch64.rclass,
                .arm_v9 => aarch64.v9a,
                .arm_v9_1a => aarch64.v9_1a,
                .arm_v9_2a => aarch64.v9_2a,
                .arm_v9_3a => aarch64.v9_3a,
                .arm_v9_4a => aarch64.v9_4a,
                .arm_v9_5a => aarch64.v9_5a,
                .arm_v9_6a => aarch64.v9_6a,

                .aarch64_arm64e => return null,
                .aarch64_arm64ec => return null,

                else => return null,
            });
        } else if (arch.isArm()) {
            const arm = std.Target.arm.Feature;
            return @backingInt(switch (sub) {
                .arm_v4t => arm.v4t,
                .arm_v5 => arm.v5t,
                .arm_v5te => arm.v5te,
                .arm_v6 => arm.v6,
                .arm_v6k => arm.v6k,
                .arm_v6m => arm.v6m,
                .arm_v6t2 => arm.v6t2,
                .arm_v7, .arm_v7a, .arm_v7r, .arm_v7em, .arm_v7m, .arm_v7ve => arm.v7,
                .arm_v7k => return null,
                .arm_v7s => return null,
                .arm_v8, .arm_v8r => arm.v8,
                .arm_v8_1a => arm.v8_1a,
                .arm_v8_1m_mainline => arm.v8_1m_main,
                .arm_v8_2a => arm.v8_2a,
                .arm_v8_3a => arm.v8_3a,
                .arm_v8_4a => arm.v8_4a,
                .arm_v8_5a => arm.v8_5a,
                .arm_v8_6a => arm.v8_6a,
                .arm_v8_7a => arm.v8_7a,
                .arm_v8_8a => arm.v8_8a,
                .arm_v8_9a => arm.v8_9a,
                .arm_v8m_baseline => arm.v8m,
                .arm_v8m_mainline => arm.v8m_main,
                .arm_v9 => arm.v9a,
                .arm_v9_1a => arm.v9_1a,
                .arm_v9_2a => arm.v9_2a,
                .arm_v9_3a => arm.v9_3a,
                .arm_v9_4a => arm.v9_4a,
                .arm_v9_5a => arm.v9_5a,
                .arm_v9_6a => arm.v9_6a,
                else => return null,
            });
        }
        return null;
    }

    pub fn toCpuModel(sub: SubArch, arch: Cpu.Arch) ?*const Cpu.Model {
        if (arch.isArm()) {
            const cpu = std.Target.arm.cpu;
            return switch (sub) {
                .arm_v4t => &cpu.arm7tdmi,
                .arm_v5 => &cpu.arm10tdmi,
                .arm_v5te => &cpu.arm1022e,
                .arm_v6 => &cpu.arm1136jf_s,
                .arm_v6k => &cpu.mpcore,
                .arm_v6t2 => &cpu.arm1156t2_s,
                .arm_v6m => &cpu.cortex_m0,
                .arm_v7, .arm_v7a => &cpu.armv7a,
                .arm_v7r => &cpu.cortex_r4,
                .arm_v7m => &cpu.cortex_m3,
                .arm_v7em => &cpu.cortex_m4,
                .arm_v7ve => &cpu.armv7ve,
                .arm_v8 => &cpu.armv8a,
                .arm_v8_1a => &cpu.armv8_1a,
                .arm_v8_2a => &cpu.armv8_2a,
                .arm_v8_3a => &cpu.armv8_3a,
                .arm_v8_4a => &cpu.armv8_4a,
                .arm_v8_5a => &cpu.armv8_5a,
                .arm_v8_6a => &cpu.armv8_6a,
                .arm_v8_7a => &cpu.armv8_7a,
                .arm_v8_8a => &cpu.armv8_8a,
                .arm_v8_9a => &cpu.armv8_9a,
                .arm_v8_1m_mainline => &cpu.armv8_1m_main,
                .arm_v8m_baseline => &cpu.armv8m,
                .arm_v8m_mainline => &cpu.armv8m_main,
                .arm_v8r => &cpu.armv8r,
                .arm_v9 => &cpu.armv9a,
                .arm_v9_1a => &cpu.armv9_1a,
                .arm_v9_2a => &cpu.armv9_2a,
                .arm_v9_3a => &cpu.armv9_3a,
                .arm_v9_4a => &cpu.armv9_4a,
                .arm_v9_5a => &cpu.armv9_5a,
                .arm_v9_6a => &cpu.armv9_6a,
                else => null,
            };
        } else if (arch.isMips32()) {
            return switch (sub) {
                .mips_r6 => &std.Target.mips.cpu.mips32r6,
                else => null,
            };
        } else if (arch.isMips64()) {
            return switch (sub) {
                .mips_r6 => &std.Target.mips.cpu.mips64r6,
                else => null,
            };
        }
        return null;
    }
};

const Target = @This();

cpu: Cpu,
vendor: Vendor,
os: Os,
abi: Abi,
ofmt: std.Target.ObjectFormat,
dynamic_linker: std.Target.DynamicLinker = .none,
/// The triple named no C ABI and isn't native, so `abi` is the per-OS default Zig
/// filled in. clang treats such a triple as having an unknown environment and applies
/// its own OS defaults instead, which differ from Zig's in some cases.
abi_is_default: bool = false,

pub const default: Target = .{
    .cpu = builtin.cpu,
    .vendor = .unknown,
    .os = builtin.os,
    .abi = builtin.abi,
    .ofmt = builtin.target.ofmt,
};

pub inline fn fromZigTarget(target: std.Target) Target {
    return .{
        .cpu = target.cpu,
        .vendor = .unknown,
        .os = target.os,
        .abi = target.abi,
        .ofmt = target.ofmt,
        .dynamic_linker = target.dynamic_linker,
    };
}

pub inline fn toZigTarget(target: *const Target) std.Target {
    return .{
        .cpu = target.cpu,
        .os = target.os,
        .abi = target.abi,
        .ofmt = target.ofmt,
        .dynamic_linker = target.dynamic_linker,
    };
}

/// intmax_t for this target
pub fn intMaxType(target: *const Target) QualType {
    switch (target.cpu.arch) {
        .aarch64,
        .aarch64be,
        .sparc64,
        => {
            if (target.os.tag == .openbsd) return .long_long;
            if (target.os.tag == .windows) return .long_long;
            if (target.os.tag.isDarwin() and target.abi == .ilp32) return .long_long;
            return .long;
        },

        .bpfel,
        .bpfeb,
        .loongarch64,
        .riscv64,
        .powerpc64,
        .powerpc64le,
        .ve,
        => return .long,

        .x86_64 => switch (target.os.tag) {
            .windows, .openbsd, .uefi => {},
            else => switch (target.abi) {
                .gnux32,
                .muslx32,
                .x32,
                .gnuabin32,
                .muslabin32,
                .abin32,
                .ilp32,
                => {},
                else => return .long,
            },
        },

        .mips, .mipsel, .sparc => {}, // TODO

        else => {},
    }
    return .long_long;
}

/// intptr_t for this target
pub fn intPtrType(target: *const Target) QualType {
    if (target.os.tag == .haiku) return .long;

    switch (target.cpu.arch) {
        .aarch64, .aarch64be => switch (target.os.tag) {
            .windows => return .long_long,
            else => {},
        },

        .msp430,
        .csky,
        .loongarch32,
        .riscv32,
        .xcore,
        .hexagon,
        .m68k,
        .spirv32,
        .arc,
        .avr,
        => return .int,

        .sparc => switch (target.os.tag) {
            .netbsd, .openbsd => {},
            else => return .int,
        },

        .powerpc, .powerpcle => switch (target.os.tag) {
            .linux, .freebsd, .netbsd => return .int,
            else => {},
        },

        // 32-bit x86 Darwin, OpenBSD, and RTEMS use long (the default); others use int
        .x86 => switch (target.os.tag) {
            .openbsd, .rtems => {},
            else => if (!target.os.tag.isDarwin()) return .int,
        },

        .x86_64 => switch (target.os.tag) {
            .windows => return .long_long,
            else => switch (target.abi) {
                .gnux32, .muslx32 => return .int,
                else => {},
            },
        },

        else => {},
    }

    return .long;
}

/// int16_t for this target
pub fn int16Type(target: *const Target) QualType {
    return switch (target.cpu.arch) {
        .avr => .int,
        else => .short,
    };
}

/// sig_atomic_t for this target
pub fn sigAtomicType(target: *const Target) QualType {
    if (target.cpu.arch.isWasm()) return .long;
    return switch (target.cpu.arch) {
        .avr => .schar,
        .msp430 => .long,
        else => .int,
    };
}

/// int64_t for this target
pub fn int64Type(target: *const Target) QualType {
    switch (target.cpu.arch) {
        .loongarch64,
        .ve,
        .riscv64,
        .powerpc64,
        .powerpc64le,
        .bpfel,
        .bpfeb,
        => return .long,

        .sparc64 => return intMaxType(target),

        .x86, .x86_64 => if (!target.os.tag.isDarwin()) return intMaxType(target),
        .aarch64, .aarch64be => if (!target.os.tag.isDarwin() and target.os.tag != .openbsd and target.os.tag != .windows) return .long,
        else => {},
    }
    return .long_long;
}

pub fn float80Type(target: *const Target) ?QualType {
    switch (target.cpu.arch) {
        .x86, .x86_64 => return .long_double,
        else => {},
    }
    return null;
}

/// This function returns 1 if function alignment is not observable or settable.
pub fn defaultFunctionAlignment(target: *const Target) u8 {
    // Overrides of the minimum for performance.
    return switch (target.cpu.arch) {
        .csky,
        .thumb,
        .thumbeb,
        .xcore,
        => 4,
        .aarch64,
        .aarch64be,
        .hexagon,
        .powerpc,
        .powerpcle,
        .powerpc64,
        .powerpc64le,
        .s390x,
        .x86,
        .x86_64,
        => 16,
        .loongarch32,
        .loongarch64,
        => 32,
        else => minFunctionAlignment(target),
    };
}

/// This function returns 1 if function alignment is not observable or settable.
pub fn minFunctionAlignment(target: *const Target) u8 {
    return switch (target.cpu.arch) {
        .riscv32,
        .riscv32be,
        .riscv64,
        .riscv64be,
        => if (target.cpu.hasAny(.riscv, &.{ .c, .zca })) 2 else 4,
        .thumb,
        .thumbeb,
        .csky,
        .m68k,
        .msp430,
        .sh,
        .sheb,
        .s390x,
        .xcore,
        => 2,
        .aarch64,
        .aarch64be,
        .alpha,
        .arc,
        .arceb,
        .arm,
        .armeb,
        .hexagon,
        .hppa,
        .hppa64,
        .lanai,
        .loongarch32,
        .loongarch64,
        .microblaze,
        .microblazeel,
        .mips,
        .mipsel,
        .powerpc,
        .powerpcle,
        .powerpc64,
        .powerpc64le,
        .sparc,
        .sparc64,
        .xtensa,
        .xtensaeb,
        => 4,
        .bpfeb,
        .bpfel,
        .mips64,
        .mips64el,
        => 8,
        .ve,
        => 16,
        else => 1,
    };
}

pub fn isBlocksSupported(target: *const Target) bool {
    if (target.os.tag.isDarwin()) {
        // per https://clang.llvm.org/docs/Block-ABI-Apple.html#id1, usage on macos prior to 10.6 is undefined
        if (target.os.isAtLeast(.macos, .{ .major = 10, .minor = 6, .patch = 0 })) |sup| return sup;
        // TODO: do iOS or other OSes have a min version?
        return target.os.tag != .macos;
    }

    return false;
}

pub fn isTlsSupported(target: *const Target) bool {
    if (target.os.tag.isDarwin()) {
        var supported = false;
        switch (target.os.tag) {
            .macos => supported = !(target.os.isAtLeast(.macos, .{ .major = 10, .minor = 7, .patch = 0 }) orelse false),
            else => {},
        }
        return supported;
    }
    return switch (target.cpu.arch) {
        .bpfel, .bpfeb, .msp430, .nvptx, .nvptx64, .x86, .arm, .armeb, .thumb, .thumbeb => false,
        else => true,
    };
}

pub fn ignoreNonZeroSizedBitfieldTypeAlignment(target: *const Target) bool {
    switch (target.cpu.arch) {
        .avr => return true,
        .arm => {
            if (std.Target.arm.featureSetHas(target.cpu.features, .v7)) {
                switch (target.os.tag) {
                    .ios => return true,
                    else => return false,
                }
            }
        },
        else => return false,
    }
    return false;
}

pub fn ignoreZeroSizedBitfieldTypeAlignment(target: *const Target) bool {
    switch (target.cpu.arch) {
        .avr => return true,
        else => return false,
    }
}

pub fn minZeroWidthBitfieldAlignment(target: *const Target) ?u29 {
    switch (target.cpu.arch) {
        .avr => return 8,
        .arm => {
            if (std.Target.arm.featureSetHas(target.cpu.features, .v7)) {
                switch (target.os.tag) {
                    .ios => return 32,
                    else => return null,
                }
            } else return null;
        },
        else => return null,
    }
}

pub fn unnamedFieldAffectsAlignment(target: *const Target) bool {
    switch (target.cpu.arch) {
        .aarch64 => {
            if (target.os.tag.isDarwin() or target.os.tag == .windows) return false;
            return true;
        },
        .armeb => {
            if (std.Target.arm.featureSetHas(target.cpu.features, .v7)) {
                if (Abi.default(target.cpu.arch, target.os.tag) == .sf) return true;
            }
        },
        .arm => return true,
        .avr => return true,
        .thumb => {
            if (target.os.tag == .windows) return false;
            return true;
        },
        else => return false,
    }
    return false;
}

pub fn packAllEnums(target: *const Target) bool {
    return switch (target.cpu.arch) {
        .hexagon => true,
        else => false,
    };
}

/// Default alignment (in bytes) for __attribute__((aligned)) when no alignment is specified
pub fn defaultAlignment(target: *const Target) u29 {
    switch (target.cpu.arch) {
        .avr => return 1,
        .arm => if (target.abi.isAndroid() or target.os.tag == .ios) return 16 else return 8,
        .sparc => if (std.Target.sparc.featureSetHas(target.cpu.features, .v9)) return 16 else return 8,
        .mips,
        .mipsel,
        .mipsf32,
        .mipsf32el,
        .mipsf64,
        .mipsf64el,
        .mipsf64n8,
        .mipsf64n8el,
        .mipsn8,
        .mipsn8el,
        .mipsr6,
        .mipsr6el,
        => switch (target.abi) {
            .none => return 16,
            else => return 8,
        },
        .s390x, .armeb, .thumbeb, .thumb => return 8,
        else => return 16,
    }
}
pub fn systemCompiler(target: *const Target) LangOpts.Compiler {
    // Android is linux but not gcc, so these checks go first
    // the rest for documentation as fn returns .clang
    if (target.os.tag.isDarwin() or
        target.abi.isAndroid() or
        target.os.tag == .freebsd or
        target.os.tag == .openbsd or
        target.os.tag == .fuchsia or
        target.cpu.arch == .hexagon)
    {
        return .clang;
    }
    if (target.os.tag == .uefi) return .msvc;
    // this is before windows to grab WindowsGnu
    if (target.abi.isGnu() or
        target.os.tag == .linux)
    {
        return .gcc;
    }
    if (target.os.tag == .windows) {
        return .msvc;
    }
    if (target.cpu.arch == .avr) return .gcc;
    return .clang;
}

pub fn hasFloat128(target: *const Target) bool {
    if (target.os.tag.isDarwin()) return false;
    if (target.os.tag == .windows) return false;
    if (target.cpu.arch.isX86()) return true;
    return target.cTypeBitSize(.longdouble) == 128;
}

pub fn hasInt128(target: *const Target) bool {
    if (target.cpu.arch == .wasm32) return true;
    if (target.cpu.arch == .x86_64) return true;
    return target.ptrBitWidth() >= 64;
}

pub fn hasHalfPrecisionFloatABI(target: *const Target) bool {
    return switch (target.cpu.arch) {
        .thumb, .thumbeb, .arm, .aarch64 => true,
        else => false,
    };
}

pub fn hasAArch64ACLETypes(target: *const Target) bool {
    return target.cpu.arch.isAarch64();
}

pub fn hasProtectedVisibility(target: *const Target) bool {
    if (target.cpu.arch.isWasm()) return false;
    if (target.ofmt == .macho) return false;
    return true;
}

pub const FPSemantics = enum {
    None,
    IEEEHalf,
    BFloat,
    IEEESingle,
    IEEEDouble,
    IEEEQuad,
    /// Minifloat 5-bit exponent 2-bit mantissa
    E5M2,
    /// Minifloat 4-bit exponent 3-bit mantissa
    E4M3,
    x87ExtendedDouble,
    IBMExtendedDouble,

    /// Only intended for generating float.h macros for the preprocessor
    pub fn forType(ty: std.Target.CType, target: *const Target) FPSemantics {
        std.debug.assert(ty == .float or ty == .double or ty == .longdouble);
        return switch (target.cTypeBitSize(ty)) {
            32 => .IEEESingle,
            64 => .IEEEDouble,
            80 => .x87ExtendedDouble,
            128 => switch (target.cpu.arch) {
                .powerpc, .powerpcle, .powerpc64, .powerpc64le => .IBMExtendedDouble,
                else => .IEEEQuad,
            },
            else => unreachable,
        };
    }

    pub fn halfPrecisionType(target: *const Target) ?FPSemantics {
        switch (target.cpu.arch) {
            .aarch64,
            .aarch64be,
            .arm,
            .armeb,
            .hexagon,
            .riscv32,
            .riscv64,
            .spirv32,
            .spirv64,
            => return .IEEEHalf,
            .x86, .x86_64 => if (std.Target.x86.featureSetHas(target.cpu.features, .sse2)) return .IEEEHalf,
            else => {},
        }
        return null;
    }

    pub fn chooseValue(self: FPSemantics, comptime T: type, values: [6]T) T {
        return switch (self) {
            .IEEEHalf => values[0],
            .IEEESingle => values[1],
            .IEEEDouble => values[2],
            .x87ExtendedDouble => values[3],
            .IBMExtendedDouble => values[4],
            .IEEEQuad => values[5],
            else => unreachable,
        };
    }
};

pub fn isLP64(target: *const Target) bool {
    return target.cTypeBitSize(.int) == 32 and target.ptrBitWidth() == 64;
}

pub fn isKnownWindowsMSVCEnvironment(target: *const Target) bool {
    return target.os.tag == .windows and target.abi == .msvc;
}

pub fn isWindowsMSVCEnvironment(target: *const Target) bool {
    return target.os.tag == .windows and (target.abi == .msvc or target.abi == .none);
}

pub fn isMinGW(target: *const Target) bool {
    return target.os.tag == .windows and target.abi.isGnu();
}

pub fn isPS(target: *const Target) bool {
    return (target.os.tag == .ps4 or target.os.tag == .ps5) and target.cpu.arch == .x86_64;
}

fn toLower(src: []const u8, dest: []u8) ?[]const u8 {
    if (src.len > dest.len) return null;
    for (src, dest[0..src.len]) |a, *b| {
        b.* = std.ascii.toLower(a);
    }
    return dest[0..src.len];
}

pub fn parseArch(result: *std.Target.Query, text: []const u8, sub_arch: *?SubArch) !void {
    if (std.mem.eql(u8, text, "aarch64_32")) {
        result.cpu_arch = .aarch64;
        result.abi = .ilp32;
        return;
    }
    result.cpu_arch, sub_arch.* = parseArchName(text) orelse return error.UnknownArch;
}

pub const ArchSubArch = struct { std.Target.Cpu.Arch, ?SubArch };
pub fn parseArchName(query: []const u8) ?ArchSubArch {
    var buf: [64]u8 = undefined;
    const lower = toLower(query, &buf) orelse return null;
    if (std.meta.stringToEnum(std.Target.Cpu.Arch, lower)) |arch| return .{ arch, null };
    if (std.StaticStringMap(ArchSubArch).initComptime(.{
        .{ "i86", .{ .x86_16, null } }, // llvm name -> zig name
        .{ "i386", .{ .x86, null } },
        .{ "i486", .{ .x86, null } },
        .{ "i586", .{ .x86, null } },
        .{ "i686", .{ .x86, null } },
        .{ "i786", .{ .x86, null } },
        .{ "i886", .{ .x86, null } },
        .{ "i986", .{ .x86, null } },
        .{ "amd64", .{ .x86_64, null } },
        .{ "x86_64h", .{ .x86_64, null } },
        .{ "powerpcspe", .{ .powerpc, .powerpc_spe } },
        .{ "ppc", .{ .powerpc, null } },
        .{ "ppc32", .{ .powerpc, null } },
        .{ "ppcle", .{ .powerpcle, null } },
        .{ "ppc32le", .{ .powerpcle, null } },
        .{ "ppu", .{ .powerpc64, null } },
        .{ "ppc64", .{ .powerpc64, null } },
        .{ "ppc64le", .{ .powerpc64le, null } },
        .{ "xscale", .{ .arm, null } },
        .{ "xscaleeb", .{ .armeb, null } },
        .{ "arm64", .{ .aarch64, null } },
        .{ "arm64e", .{ .aarch64, .aarch64_arm64e } },
        .{ "arm64ec", .{ .aarch64, .aarch64_arm64ec } },
        .{ "aarch64_be", .{ .aarch64be, null } }, // llvm name -> zig name
        .{ "mipseb", .{ .mips, null } },
        .{ "mipsallegrex", .{ .mips, null } },
        .{ "mipsisa32r6", .{ .mipsr6, .mips_r6 } },
        .{ "mipsr6", .{ .mipsr6, .mips_r6 } },
        .{ "mipsallegrexel", .{ .mipsel, null } },
        .{ "mipsisa32r6el", .{ .mipsr6el, .mips_r6 } },
        .{ "mipsr6el", .{ .mipsr6el, .mips_r6 } },
        .{ "mips64eb", .{ .mips64, null } },
        .{ "mipsn32", .{ .mips64, null } },
        .{ "mipsisa32r6", .{ .mipsr6, .mips_r6 } },
        .{ "mipsisa64r6", .{ .mips64r6, .mips_r6 } },
        .{ "mips64r6", .{ .mips64r6, .mips_r6 } },
        .{ "mipsn32r6", .{ .mips64, .mips_r6 } },
        .{ "mipsn32el", .{ .mips64el, null } },
        .{ "mipsisa64r6el", .{ .mips64r6el, .mips_r6 } },
        .{ "mips64r6el", .{ .mips64r6el, .mips_r6 } },
        .{ "mipsn32r6el", .{ .mips64r6el, .mips_r6 } },
        .{ "systemz", .{ .s390x, null } },
        .{ "sparcv9", .{ .sparc64, null } },
        .{ "spirv32", .{ .spirv32, null } },
        .{ "spirv32v1.0", .{ .spirv32, .spirv_v10 } },
        .{ "spirv32v1.1", .{ .spirv32, .spirv_v11 } },
        .{ "spirv32v1.2", .{ .spirv32, .spirv_v12 } },
        .{ "spirv32v1.3", .{ .spirv32, .spirv_v13 } },
        .{ "spirv32v1.4", .{ .spirv32, .spirv_v14 } },
        .{ "spirv32v1.5", .{ .spirv32, .spirv_v15 } },
        .{ "spirv32v1.6", .{ .spirv32, .spirv_v16 } },
        .{ "spirv64v1.0", .{ .spirv64, .spirv_v10 } },
        .{ "spirv64v1.1", .{ .spirv64, .spirv_v11 } },
        .{ "spirv64v1.2", .{ .spirv64, .spirv_v12 } },
        .{ "spirv64v1.3", .{ .spirv64, .spirv_v13 } },
        .{ "spirv64v1.4", .{ .spirv64, .spirv_v14 } },
        .{ "spirv64v1.5", .{ .spirv64, .spirv_v15 } },
        .{ "spirv64v1.6", .{ .spirv64, .spirv_v16 } },
    }).get(lower)) |arch_sub_arch| return arch_sub_arch;

    const arm_subarch = std.StaticStringMap(SubArch).initComptime(.{
        .{ "v4t", .arm_v4t },
        .{ "v5", .arm_v5 },
        .{ "v5t", .arm_v5 },
        .{ "v5e", .arm_v5te },
        .{ "v5te", .arm_v5te },
        .{ "v5tel", .arm_v5te },
        .{ "v6", .arm_v6 },
        .{ "v6j", .arm_v6 },
        .{ "v6k", .arm_v6k },
        .{ "v6hl", .arm_v6k },
        .{ "v6m", .arm_v6m },
        .{ "v6sm", .arm_v6m },
        .{ "v6s-m", .arm_v6m },
        .{ "v6-m", .arm_v6m },
        .{ "v6z", .arm_v6k },
        .{ "v6zk", .arm_v6k },
        .{ "v6kz", .arm_v6k },
        .{ "v7", .arm_v7 },
        .{ "v7a", .arm_v7a },
        .{ "v7-a", .arm_v7a },
        .{ "v7hl", .arm_v7 },
        .{ "v7l", .arm_v7 },
        .{ "v7r", .arm_v7r },
        .{ "v7m", .arm_v7m },
        .{ "v7-m", .arm_v7m },
        .{ "v7em", .arm_v7em },
        .{ "v7e-m", .arm_v7em },
        .{ "v8", .arm_v8 },
        .{ "v8a", .arm_v8 },
        .{ "v8l", .arm_v8 },
        .{ "v8-a", .arm_v8 },
        .{ "v8.1a", .arm_v8_1a },
        .{ "v8.1-a", .arm_v8_1a },
        .{ "v8.2a", .arm_v8_2a },
        .{ "v8.2-a", .arm_v8_2a },
        .{ "v8.3a", .arm_v8_3a },
        .{ "v8.3-a", .arm_v8_3a },
        .{ "v8.4a", .arm_v8_4a },
        .{ "v8.4-a", .arm_v8_4a },
        .{ "v8.5a", .arm_v8_5a },
        .{ "v8.5-a", .arm_v8_5a },
        .{ "v8.6a", .arm_v8_6a },
        .{ "v8.6-a", .arm_v8_6a },
        .{ "v8.7a", .arm_v8_7a },
        .{ "v8.7-a", .arm_v8_7a },
        .{ "v8.8a", .arm_v8_8a },
        .{ "v8.8-a", .arm_v8_8a },
        .{ "v8.9a", .arm_v8_9a },
        .{ "v8.9-a", .arm_v8_9a },
        .{ "v8r", .arm_v8r },
        .{ "v8-r", .arm_v8r },
        .{ "v9", .arm_v9 },
        .{ "v9a", .arm_v9_1a },
        .{ "v9-a", .arm_v9_1a },
        .{ "v9.1a", .arm_v9_1a },
        .{ "v9.1-a", .arm_v9_1a },
        .{ "v9.2a", .arm_v9_2a },
        .{ "v9.2-a", .arm_v9_2a },
        .{ "v9.3a", .arm_v9_3a },
        .{ "v9.3-a", .arm_v9_3a },
        .{ "v9.4a", .arm_v9_4a },
        .{ "v9.4-a", .arm_v9_4a },
        .{ "v9.5a", .arm_v9_5a },
        .{ "v9.5-a", .arm_v9_5a },
        .{ "v9.6a", .arm_v9_6a },
        .{ "v9.6-a", .arm_v9_6a },
        .{ "v8m.base", .arm_v8m_baseline },
        .{ "v8-m.base", .arm_v8m_baseline },
        .{ "v8m.main", .arm_v8m_mainline },
        .{ "v8-m.main", .arm_v8m_mainline },
        .{ "v8.1m.main", .arm_v8_1m_mainline },
        .{ "v8.1-m.main", .arm_v8_1m_mainline },
    });

    for ([_]Cpu.Arch{ .arm, .armeb, .thumb, .thumbeb, .aarch64, .aarch64be }) |arch| {
        const name = @tagName(arch);
        if (!mem.startsWith(u8, lower, name)) continue;
        var actual_arch = arch;
        var trimmed = lower[name.len..];
        if (arch == .arm and mem.endsWith(u8, trimmed, "eb")) {
            actual_arch = .armeb;
            trimmed.len -= 2;
        } else if (arch == .thumb and mem.endsWith(u8, trimmed, "eb")) {
            actual_arch = .thumbeb;
            trimmed.len -= 2;
        }

        if (arm_subarch.get(trimmed)) |sub_arch| {
            if (actual_arch.isThumb()) {
                switch (sub_arch) {
                    .arm_v6m, .arm_v7em, .arm_v7m => {},
                    else => if (actual_arch == .thumb) {
                        actual_arch = .arm;
                    } else {
                        actual_arch = .armeb;
                    },
                }
            } else if (actual_arch.isArm()) {
                switch (sub_arch) {
                    .arm_v6m, .arm_v7em, .arm_v7m => if (actual_arch == .arm) {
                        actual_arch = .thumb;
                    } else {
                        actual_arch = .thumbeb;
                    },
                    else => {},
                }
            }
            return .{ actual_arch, sub_arch };
        }
    }

    if (mem.startsWith(u8, lower, "bpf")) {
        if (lower.len == 3) return switch (@import("builtin").cpu.arch.endian()) {
            .little => return .{ .bpfel, null },
            .big => return .{ .bpfeb, null },
        };
        const rest = lower[3..];
        if (mem.eql(u8, rest, "_le") or mem.eql(u8, rest, "el")) return .{ .bpfel, null };
        if (mem.eql(u8, rest, "_be") or mem.eql(u8, rest, "eb")) return .{ .bpfeb, null };
    }

    return null;
}

test parseArchName {
    {
        const arch, const sub_arch = parseArchName("spirv64v1.6").?;
        try testing.expect(arch == .spirv64);
        try testing.expect(sub_arch == .spirv_v16);
    }
    {
        const arch, const sub_arch = parseArchName("i786").?;
        try testing.expect(arch == .x86);
        try testing.expect(sub_arch == null);
    }
    {
        const arch, const sub_arch = parseArchName("bpf_le").?;
        try testing.expect(arch == .bpfel);
        try testing.expect(sub_arch == null);
    }
    {
        const arch, const sub_arch = parseArchName("armv8eb").?;
        try testing.expect(arch == .armeb);
        try testing.expect(sub_arch == .arm_v8);
    }
}

pub fn parseOsName(query: []const u8) ?Os.Tag {
    var buf: [64]u8 = undefined;
    const lower = toLower(query, &buf) orelse return null;
    return std.meta.stringToEnum(Os.Tag, lower) orelse
        std.StaticStringMap(Os.Tag).initComptime(.{
            .{ "darwin", .macos },
            .{ "macosx", .macos },
            .{ "win32", .windows },
            .{ "xros", .visionos },
            .{ "lv2", .ps3 },
        }).get(lower) orelse return null;
}

pub fn isOs(target: *const Target, query_str: []const u8) bool {
    var query: std.Target.Query = .{};
    parseOs(&query, query_str, null) catch return false;
    if (query.os_tag) |tag| {
        if (tag.isDarwin()) {
            // clang treats all darwin OS's as equivalent
            return target.os.tag.isDarwin();
        }
        return target.os.tag == tag;
    }
    return false;
}

pub fn parseVendorName(query: []const u8) ?Vendor {
    var buf: [64]u8 = undefined;
    const lower = toLower(query, &buf) orelse return null;
    return Vendor.parse(lower);
}

const abi_aliases = std.StaticStringMap(Abi).initComptime(.{
    .{ "abin32", .n32 },
    .{ "eabi", .sf },
    .{ "eabihf", .none },
    .{ "gnuabi64", .gnu },
    .{ "gnuabin32", .gnun32 },
    .{ "gnueabi", .gnusf },
    .{ "gnueabihf", .gnu },
    .{ "muslabi64", .musl },
    .{ "muslabin32", .musln32 },
    .{ "musleabi", .muslsf },
    .{ "musleabihf", .musl },
});

pub fn parseAbiName(query: []const u8) ?Abi {
    var buf: [64]u8 = undefined;
    const lower = toLower(query, &buf) orelse return null;
    return std.meta.stringToEnum(Abi, lower) orelse abi_aliases.get(lower);
}

pub fn isAbi(target: *const Target, query: []const u8) bool {
    var buf: [64]u8 = undefined;
    const lower = toLower(query, &buf) orelse return false;
    if (std.meta.stringToEnum(Abi, lower) orelse abi_aliases.get(lower)) |some| {
        if (some == .none and target.os.tag == .maccatalyst) {
            // Clang thinks maccatalyst has macabi
            return false;
        }
        return target.abi == some;
    }
    if (mem.eql(u8, lower, "macabi")) {
        return target.os.tag == .maccatalyst;
    }
    return false;
}

pub fn defaultFpEvalMethod(target: *const Target) LangOpts.FPEvalMethod {
    switch (target.cpu.arch) {
        .x86, .x86_64 => {
            if (target.ptrBitWidth() == 32 and target.os.tag == .netbsd) {
                if (target.os.version_range.semver.min.order(.{ .major = 6, .minor = 99, .patch = 26 }) != .gt) {
                    // NETBSD <= 6.99.26 on 32-bit x86 defaults to double
                    return .double;
                }
            }
            if (std.Target.x86.featureSetHas(target.cpu.features, .sse)) {
                return .source;
            }
            return .extended;
        },
        else => {},
    }
    return .source;
}

/// Value of the `-m` flag for `ld` for this target
pub fn ldEmulationOption(target: *const Target, arm_endianness: ?std.builtin.Endian) ?[]const u8 {
    return switch (target.cpu.arch) {
        .arm,
        .armeb,
        .thumb,
        .thumbeb,
        => switch (arm_endianness orelse target.cpu.arch.endian()) {
            .little => "armelf_linux_eabi",
            .big => "armelfb_linux_eabi",
        },
        .aarch64 => "aarch64linux",
        .aarch64be => "aarch64linuxb",
        .csky => "cskyelf_linux",
        .loongarch32 => "elf32loongarch",
        .loongarch64 => "elf64loongarch",
        .m68k => "m68kelf",
        .mips => "elf32btsmip",
        .mips64 => switch (target.abi) {
            .gnuabin32, .muslabin32 => "elf32btsmipn32",
            else => "elf64btsmip",
        },
        .mips64el => switch (target.abi) {
            .gnuabin32, .muslabin32 => "elf32ltsmipn32",
            else => "elf64ltsmip",
        },
        .mipsel => "elf32ltsmip",
        .powerpc => if (target.os.tag == .linux) "elf32ppclinux" else "elf32ppc",
        .powerpc64 => "elf64ppc",
        .powerpc64le => "elf64lppc",
        .powerpcle => if (target.os.tag == .linux) "elf32lppclinux" else "elf32lppc",
        .riscv32 => "elf32lriscv",
        .riscv64 => "elf64lriscv",
        .sparc => "elf32_sparc",
        .sparc64 => "elf64_sparc",
        .ve => "elf64ve",
        .x86 => "elf_i386",
        .x86_64 => switch (target.abi) {
            .gnux32, .muslx32 => "elf32_x86_64",
            else => "elf_x86_64",
        },
        else => null,
    };
}

pub fn get32BitArchVariant(target: *const Target) ?Target {
    var copy = target.*;
    switch (target.cpu.arch) {
        .alpha,
        .amdgcn,
        .avr,
        .bpfeb,
        .bpfel,
        .ez80,
        .kvx,
        .msp430,
        .s390x,
        .spork8,
        .ve,
        .z80,
        => return null,

        .arc,
        .arceb,
        .arm,
        .armeb,
        .csky,
        .hexagon,
        .hppa,
        .lanai,
        .loongarch32,
        .m68k,
        .m88k,
        .microblaze,
        .microblazeel,
        .mips,
        .mipsel,
        .mipsf32,
        .mipsf32el,
        .mipsf64,
        .mipsf64el,
        .mipsf64n8,
        .mipsf64n8el,
        .mipsn8,
        .mipsn8el,
        .mipsr6,
        .mipsr6el,
        .nvptx,
        .or1k,
        .powerpc,
        .powerpcle,
        .propeller,
        .riscv32,
        .riscv32be,
        .sh,
        .sheb,
        .sparc,
        .spirv32,
        .thumb,
        .thumbeb,
        .wasm32,
        .x86,
        .x86c16,
        .xcore,
        .xtensa,
        .xtensaeb,
        => {}, // Already 32 bit

        .aarch64 => copy.cpu.arch = .arm,
        .aarch64be => copy.cpu.arch = .armeb,
        .hppa64 => copy.cpu.arch = .hppa,
        .loongarch64 => copy.cpu.arch = .loongarch32,
        .mips64 => copy.cpu.arch = .mips,
        .mips64el => copy.cpu.arch = .mipsel,
        .mips64n8 => copy.cpu.arch = .mipsn8,
        .mips64n8el => copy.cpu.arch = .mipsn8el,
        .mips64r6 => copy.cpu.arch = .mipsr6,
        .mips64r6el => copy.cpu.arch = .mipsr6el,
        .nvptx64 => copy.cpu.arch = .nvptx,
        .powerpc64 => copy.cpu.arch = .powerpc,
        .powerpc64le => copy.cpu.arch = .powerpcle,
        .riscv64 => copy.cpu.arch = .riscv32,
        .riscv64be => copy.cpu.arch = .riscv32be,
        .sparc64 => copy.cpu.arch = .sparc,
        .spirv64 => copy.cpu.arch = .spirv32,
        .wasm64 => copy.cpu.arch = .wasm32,
        .x86_16 => copy.cpu.arch = .x86,
        .x86_64 => copy.cpu.arch = .x86,
    }
    return copy;
}

pub fn get64BitArchVariant(target: *const Target) ?Target {
    var copy = target.*;
    switch (target.cpu.arch) {
        .arc,
        .arceb,
        .avr,
        .csky,
        .ez80,
        .hexagon,
        .lanai,
        .m68k,
        .m88k,
        .microblaze,
        .microblazeel,
        .msp430,
        .or1k,
        .propeller,
        .sh,
        .sheb,
        .spork8,
        .xcore,
        .xtensa,
        .xtensaeb,
        .z80,
        => return null,

        .aarch64be,
        .aarch64,
        .alpha,
        .amdgcn,
        .bpfeb,
        .bpfel,
        .hppa64,
        .kvx,
        .loongarch64,
        .mips64,
        .mips64el,
        .mips64n8,
        .mips64n8el,
        .mips64r6,
        .mips64r6el,
        .nvptx64,
        .powerpc64,
        .powerpc64le,
        .riscv64,
        .riscv64be,
        .s390x,
        .sparc64,
        .spirv64,
        .ve,
        .wasm64,
        .x86_64,
        => {}, // Already 64 bit

        .arm => copy.cpu.arch = .aarch64,
        .armeb => copy.cpu.arch = .aarch64be,
        .hppa => copy.cpu.arch = .hppa64,
        .loongarch32 => copy.cpu.arch = .loongarch64,
        .mips, .mipsf32, .mipsf64 => copy.cpu.arch = .mips64,
        .mipsel, .mipsf32el, .mipsf64el => copy.cpu.arch = .mips64el,
        .mipsn8, .mipsf64n8 => copy.cpu.arch = .mips64n8,
        .mipsn8el, .mipsf64n8el => copy.cpu.arch = .mips64n8el,
        .mipsr6 => copy.cpu.arch = .mips64r6,
        .mipsr6el => copy.cpu.arch = .mips64r6el,
        .nvptx => copy.cpu.arch = .nvptx64,
        .powerpc => copy.cpu.arch = .powerpc64,
        .powerpcle => copy.cpu.arch = .powerpc64le,
        .riscv32 => copy.cpu.arch = .riscv64,
        .riscv32be => copy.cpu.arch = .riscv64be,
        .sparc => copy.cpu.arch = .sparc64,
        .spirv32 => copy.cpu.arch = .spirv64,
        .thumb => copy.cpu.arch = .aarch64,
        .thumbeb => copy.cpu.arch = .aarch64be,
        .wasm32 => copy.cpu.arch = .wasm64,
        .x86, .x86c16 => copy.cpu.arch = .x86_64,
        .x86_16 => copy.cpu.arch = .x86_64,
    }
    return copy;
}

/// Adapted from Zig's src/codegen/llvm.zig
pub fn toLLVMTriple(target: *const Target, buf: []u8) []const u8 {
    // 64 bytes is assumed to be large enough to hold any target triple; increase if necessary
    std.debug.assert(buf.len >= 64);

    var writer: std.Io.Writer = .fixed(buf);

    const llvm_arch = switch (target.cpu.arch) {
        .aarch64 => if (target.abi == .ilp32) "aarch64_32" else "aarch64",
        .aarch64be => "aarch64_be",
        .amdgcn => "amdgcn",
        .arc => "arc",
        .arm => "arm",
        .armeb => "armeb",
        .avr => "avr",
        .bpfeb => "bpfeb",
        .bpfel => "bpfel",
        .csky => "csky",
        .hexagon => "hexagon",
        .lanai => "lanai",
        .loongarch32 => "loongarch32",
        .loongarch64 => "loongarch64",
        .m68k => "m68k",
        .mips,
        .mipsf32,
        .mipsf64,
        .mipsf64n8,
        .mipsn8,
        => "mips",
        .mipsel,
        .mipsf32el,
        .mipsf64el,
        .mipsf64n8el,
        .mipsn8el,
        => "mipsel",
        .mips64,
        .mips64n8,
        => "mips64",
        .mips64el,
        .mips64n8el,
        => "mips64el",
        .mipsr6 => "mipsisa32r6",
        .mipsr6el => "mipsisa32r6el",
        .mips64r6 => "mipsisa64r6",
        .mips64r6el => "mipsisa64r6el",
        .msp430 => "msp430",
        .nvptx => "nvptx",
        .nvptx64 => "nvptx64",
        .powerpc => "powerpc",
        .powerpc64 => "powerpc64",
        .powerpc64le => "powerpc64le",
        .powerpcle => "powerpcle",
        .riscv32 => "riscv32",
        .riscv32be => "riscv32be",
        .riscv64 => "riscv64",
        .riscv64be => "riscv64be",
        .s390x => "s390x",
        .sparc => "sparc",
        .sparc64 => "sparc64",
        .spirv32 => "spirv32",
        .spirv64 => "spirv64",
        .thumb => "thumb",
        .thumbeb => "thumbeb",
        .ve => "ve",
        .wasm32 => "wasm32",
        .wasm64 => "wasm64",
        .x86, .x86c16 => "i386",
        .x86_64 => "x86_64",
        .xcore => "xcore",
        .xtensa => "xtensa",

        // Note: these are not supported in LLVM; this is the Zig arch name
        .alpha => "alpha",
        .arceb => "arceb",
        .ez80 => "ez80",
        .hppa => "hppa",
        .hppa64 => "hppa64",
        .kvx => "kvx",
        .microblaze => "microblaze",
        .microblazeel => "microblazeel",
        .m88k => "m88k",
        .or1k => "or1k",
        .propeller => "propeller",
        .sh => "sh",
        .sheb => "sheb",
        .spork8 => "spork8",
        .x86_16 => "i86",
        .xtensaeb => "xtensaeb",
        .z80 => "z80",
    };
    writer.writeAll(llvm_arch) catch unreachable;
    writer.writeByte('-') catch unreachable;

    const llvm_os = switch (target.os.tag) {
        .amdhsa => "amdhsa",
        .cuda => "cuda",
        .dragonfly => "dragonfly",
        .driverkit => "driverkit",
        .emscripten => "emscripten",
        .freebsd => "freebsd",
        .freestanding => "unknown",
        .fuchsia => "fuchsia",
        .haiku => "haiku",
        .hurd => "hurd",
        .illumos => "illumos",
        .ios, .maccatalyst => "ios",
        .linux => "linux",
        .macos => "macosx",
        .managarm => "managarm",
        .netbsd => "netbsd",
        .nvcl => "nvcl",
        .openbsd => "openbsd",
        .ps3 => "lv2",
        .ps4 => "ps4",
        .ps5 => "ps5",
        .rtems => "rtems",
        .serenity => "serenity",
        .tvos => "tvos",
        .uefi => "uefi",
        .visionos => "xros",
        .vulkan => "vulkan",
        .wasi => "wasi",
        .watchos => "watchos",
        .windows => "windows",

        .@"3ds",
        .ashetos,
        .gba,
        .wiiu,
        .@"switch",
        .opencl,
        .opengl,
        .other,
        .plan9,
        .psp,
        .psx,
        .tios,
        .vita,
        => "unknown",
    };
    writer.writeAll(llvm_os) catch unreachable;

    if (target.os.tag.isDarwin()) {
        const min_version = target.os.version_range.semver.min;
        writer.print("{d}.{d}.{d}", .{
            min_version.major,
            min_version.minor,
            min_version.patch,
        }) catch unreachable;
    }
    writer.writeByte('-') catch unreachable;

    const llvm_abi = switch (target.abi) {
        .none => if (target.cpu.arch.isArm()) "eabihf" else if (target.os.tag == .maccatalyst) "macabi" else "unknown",
        .call0,
        .f32,
        .ilp32,
        => "unknown",

        .android => "android",
        .gnu => if (target.cpu.arch.isArm() and target.os.tag != .windows) "gnueabihf" else "gnu",
        .gnun32, .gnun32sf => "gnuabin32",
        .gnuf32 => "gnuf32",
        .gnusf => if (target.cpu.arch.isArm()) "gnueabi" else "gnusf",
        .gnux32 => "gnux32",
        .msvc => "msvc",
        .musl => if (target.cpu.arch.isArm()) "musleabihf" else "musl",
        .musln32, .musln32sf => "muslabin32",
        .muslf32 => "muslf32",
        .muslsf => if (target.cpu.arch.isArm()) "musleabi" else "muslsf",
        .muslx32 => "muslx32",
        .n32, .n32f32, .n32sf => "muslabin32", // https://github.com/ziglang/zig/issues/25649
        .ohos, .ohossf => "ohos",
        .sf => if (target.cpu.arch.isArm()) "eabi" else "unknown",
        .simulator => "simulator",
        .x32, .x32sf => "muslx32", // https://github.com/ziglang/zig/issues/25649
    };
    writer.writeAll(llvm_abi) catch unreachable;
    return writer.buffered();
}

test toLLVMTriple {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    for (std.enums.values(Cpu.Arch)) |arch| {
        for (std.enums.values(Os.Tag)) |os_tag| {
            for (std.enums.values(Abi)) |abi| {
                unknown: {
                    const target: Target = .{
                        .cpu = .{ .arch = arch, .model = Cpu.Model.generic(arch) orelse switch (arch) {
                            .avr => &std.Target.avr.cpu.avr1,
                            .amdgcn => &std.Target.amdgcn.cpu.gfx600,
                            else => std.debug.panic("no generic cpu model available for {t}, needs a default for this test", .{arch}),
                        }, .features = .empty },
                        .os = .{ .tag = os_tag, .version_range = .default(arch, os_tag, abi) },
                        .abi = abi,
                        .vendor = .unknown,
                        .ofmt = .default(os_tag, arch),
                    };
                    var query: std.Target.Query = .{
                        .dynamic_linker = .init(null),
                        .cpu_model = .{ .explicit = target.cpu.model },
                    };

                    var buf: [64]u8 = undefined;
                    const llvm_triple = target.toLLVMTriple(&buf);
                    var it = std.mem.splitScalar(u8, llvm_triple, '-');

                    const llvm_arch = it.next().?;
                    if (std.mem.eql(u8, llvm_arch, "unknown")) break :unknown;
                    var sub_arch: ?SubArch = undefined;
                    parseArch(&query, llvm_arch, &sub_arch) catch |e| {
                        std.debug.print("unsupported llvm arch name: {s} in {s}, from {t}-{t}-{t}\n", .{ llvm_arch, llvm_triple, arch, os_tag, abi });
                        return e;
                    };

                    const llvm_os = it.next().?;
                    if (std.mem.eql(u8, llvm_os, "unknown")) break :unknown;
                    parseOs(&query, llvm_os, null) catch |e| {
                        std.debug.print("unsupported llvm os name: {s} in {s}, from {t}-{t}-{t}\n", .{ llvm_os, llvm_triple, arch, os_tag, abi });
                        return e;
                    };

                    const llvm_abi = it.next().?;
                    parseAbi(&query, llvm_abi, null) catch |e| {
                        std.debug.print("unsupported llvm abi name: {s} in {s}, from {t}-{t}-{t}\n", .{ llvm_abi, llvm_triple, arch, os_tag, abi });
                        return e;
                    };

                    const zig_target = b: {
                        var zig_target_arena: std.heap.ArenaAllocator = .init(gpa);
                        defer zig_target_arena.deinit();
                        var zig_target_diags: std.zig.system.ResolveTargetDiagnostics = .none;
                        break :b std.zig.system.resolveTargetQuery(io, zig_target_arena.allocator(), query, &zig_target_diags) catch |e| {
                            std.debug.print("could not resolve target from query {f} (from target: {t}-{t}-{t})\n", .{ std.fmt.alt(&query, .printZigTriple), arch, os_tag, abi });
                            return e;
                        };
                    };

                    const reparsed_target: Target = .{
                        .cpu = zig_target.cpu,
                        .os = zig_target.os,
                        .abi = zig_target.abi,
                        .vendor = .unknown,
                        .ofmt = zig_target.ofmt,
                        .dynamic_linker = zig_target.dynamic_linker,
                    };

                    checkTargetRoundtrip(target, reparsed_target) catch |e| {
                        std.debug.print("{t}-{t}-{t} -> {s} -> {t}-{t}-{t}\n", .{ arch, os_tag, abi, llvm_triple, reparsed_target.cpu.arch, reparsed_target.os.tag, reparsed_target.abi });
                        return e;
                    };
                }
            }
        }
    }
}

fn checkTargetRoundtrip(target: Target, reparsed_target: Target) !void {
    switch (target.cpu.arch) {
        // No equivalent LLVM arch so cannot roundtrip
        .mipsf32,
        .mipsf64,
        .mipsf64n8,
        .mipsn8,
        .mipsf32el,
        .mipsf64el,
        .mipsf64n8el,
        .mipsn8el,
        .mips64n8,
        .mips64n8el,
        .x86c16,
        => {},
        else => try std.testing.expectEqual(target.cpu.arch, reparsed_target.cpu.arch),
    }
    switch (target.os.tag) {
        // No equivalent LLVM OS so cannot roundtrip
        .maccatalyst => {},
        else => try std.testing.expectEqual(target.os.tag, reparsed_target.os.tag),
    }
    switch (target.abi) {
        // No equivalent LLVM ABI so cannot roundtrip
        .gnun32sf, .musln32sf, .ohossf, .call0, .f32 => {},
        // An equivalent only exists when targeting ARM
        .sf => if (target.cpu.arch.isArm()) try std.testing.expectEqual(target.abi, reparsed_target.abi),
        // Can only roundtrip via aarch64_32
        .ilp32 => if (target.cpu.arch == .aarch64) try std.testing.expectEqual(target.abi, reparsed_target.abi),
        // https://github.com/ziglang/zig/issues/25649
        .n32, .n32f32, .n32sf => try std.testing.expectEqual(.musln32, reparsed_target.abi),
        // https://github.com/ziglang/zig/issues/25649
        .x32, .x32sf => try std.testing.expectEqual(.muslx32, reparsed_target.abi),
        else => try std.testing.expectEqual(target.abi, reparsed_target.abi),
    }
}

pub const DefaultPIStatus = enum { yes, no, depends_on_linker };

pub fn isPIEDefault(target: *const Target) DefaultPIStatus {
    return switch (target.os.tag) {
        .haiku,

        .maccatalyst,
        .macos,
        .ios,
        .tvos,
        .watchos,
        .visionos,
        .driverkit,

        .dragonfly,
        .netbsd,
        .freebsd,
        .illumos,

        .cuda,
        .amdhsa,

        .ps4,
        .ps5,

        .hurd,
        => .no,

        .openbsd,
        .fuchsia,
        => .yes,

        .linux => {
            if (target.abi == .ohos)
                return .yes;

            switch (target.cpu.arch) {
                .ve => return .no,
                else => return if (target.os.tag == .linux or target.abi.isAndroid() or target.abi.isMusl() or target.abi.isOpenHarmony()) .yes else .no,
            }
        },

        .windows => {
            if (target.isMinGW())
                return .no;

            if (target.abi == .msvc or target.abi == .none)
                return .depends_on_linker;

            return .no;
        },

        else => {
            switch (target.cpu.arch) {
                .hexagon => {
                    // CLANG_DEFAULT_PIE_ON_LINUX
                    return if (target.os.tag == .linux or target.abi.isAndroid() or target.abi.isMusl() or target.abi.isOpenHarmony()) .yes else .no;
                },

                else => return .no,
            }
        },
    };
}

pub fn ppcElfVersion(target: *const Target) u32 {
    std.debug.assert(target.cpu.arch.isPowerpc());
    return switch (target.cpu.arch) {
        .powerpc64le => 2,
        .powerpc64 => if ((target.os.isAtLeast(.freebsd, .{ .major = 13, .minor = 0, .patch = 0 }) orelse false) or target.os.tag == .openbsd or target.abi.isMusl() or target.abi.isOpenHarmony())
            2
        else
            1,
        else => 1,
    };
}

pub fn isPICdefault(target: *const Target) DefaultPIStatus {
    return switch (target.os.tag) {
        .haiku,

        .maccatalyst,
        .macos,
        .ios,
        .tvos,
        .watchos,
        .visionos,
        .driverkit,

        .amdhsa,

        .ps4,
        .ps5,
        => .yes,

        .fuchsia,
        .cuda,
        => .no,

        .dragonfly,
        .openbsd,
        .netbsd,
        .freebsd,
        .illumos,
        .hurd,
        => {
            return switch (target.cpu.arch) {
                .mips64, .mips64el => .yes,
                else => .no,
            };
        },

        .linux => {
            if (target.abi == .ohos)
                return .no;

            return switch (target.cpu.arch) {
                .mips64, .mips64el => .yes,
                else => .no,
            };
        },

        .windows => {
            if (target.isMinGW())
                return if (target.cpu.arch == .x86_64 or target.cpu.arch == .aarch64) .yes else .no;

            if (target.abi == .msvc or target.abi == .none)
                return .depends_on_linker;

            if (target.ofmt == .macho)
                return .yes;

            return switch (target.cpu.arch) {
                .x86_64, .mips64, .mips64el => .yes,
                else => .no,
            };
        },

        else => {
            if (target.ofmt == .macho)
                return .yes;

            return switch (target.cpu.arch) {
                .mips64, .mips64el => .yes,
                else => .no,
            };
        },
    };
}

pub fn isPICDefaultForced(target: *const Target) DefaultPIStatus {
    return switch (target.os.tag) {
        .amdhsa => .yes,

        .haiku,
        .dragonfly,
        .openbsd,
        .netbsd,
        .freebsd,
        .illumos,
        .cuda,
        .ps4,
        .ps5,
        .hurd,
        .linux,
        .fuchsia,
        => .no,

        .windows => {
            if (target.isMinGW())
                return .yes;

            // if (bfd) return target.cpu.arch == .x86_64 else target.cpu.arch == .x86_64 or target.cpu.arch == .aarch64;
            if (target.abi == .msvc or target.abi == .none)
                return .depends_on_linker;

            if (target.ofmt == .macho)
                return if (target.cpu.arch == .aarch64 or target.cpu.arch == .x86_64) .yes else .no;

            return if (target.cpu.arch == .x86_64) .yes else .no;
        },

        .maccatalyst,
        .macos,
        .ios,
        .tvos,
        .watchos,
        .visionos,
        .driverkit,
        => if (target.cpu.arch == .x86_64 or target.cpu.arch == .aarch64) .yes else .no,

        else => {
            return switch (target.cpu.arch) {
                .hexagon,
                .lanai,
                .avr,
                .riscv32,
                .riscv64,
                .csky,
                .xcore,
                .wasm32,
                .wasm64,
                .ve,
                .spirv32,
                .spirv64,
                => .no,

                .msp430 => .yes,

                else => {
                    if (target.ofmt == .macho)
                        return if (target.cpu.arch == .aarch64 or target.cpu.arch == .x86_64) .yes else .no;
                    return .no;
                },
            };
        },
    };
}

test "alignment functions - smoke test" {
    const linux: Os = .{ .tag = .linux, .version_range = .{ .none = {} } };
    const x86_64_target: Target = .{
        .abi = .default(.x86_64, linux.tag),
        .vendor = .unknown,
        .cpu = Cpu.Model.generic(.x86_64).?.toCpu(.x86_64),
        .os = linux,
        .ofmt = .elf,
    };

    try std.testing.expect(isTlsSupported(&x86_64_target));
    try std.testing.expect(!ignoreNonZeroSizedBitfieldTypeAlignment(&x86_64_target));
    try std.testing.expect(minZeroWidthBitfieldAlignment(&x86_64_target) == null);
    try std.testing.expect(!unnamedFieldAffectsAlignment(&x86_64_target));
    try std.testing.expect(defaultAlignment(&x86_64_target) == 16);
    try std.testing.expect(!packAllEnums(&x86_64_target));
    try std.testing.expect(systemCompiler(&x86_64_target) == .gcc);
}

test "target size/align tests" {
    var comp: @import("Compilation.zig") = .{
        .gpa = undefined,
        .arena = undefined,
        .io = undefined,
        .cwd = undefined,
        .diagnostics = undefined,
    };

    const linux: Os = .{ .tag = .linux, .version_range = .{ .none = {} } };
    const x86_target: Target = .{
        .abi = .default(.x86, linux.tag),
        .vendor = .unknown,
        .cpu = Cpu.Model.generic(.x86).?.toCpu(.x86),
        .os = linux,
        .ofmt = .elf,
    };
    comp.target = x86_target;

    const tt: QualType = .long_long;

    try std.testing.expectEqual(@as(u64, 8), tt.sizeof(&comp));
    try std.testing.expectEqual(@as(u64, 4), tt.alignof(&comp));
}

/// The canonical integer representation of nullptr_t.
pub fn nullRepr(_: *const Target) u64 {
    return 0;
}

pub fn ptrBitWidth(target: *const Target) u16 {
    return std.Target.ptrBitWidth_cpu_abi(target.cpu, target.abi);
}

pub fn cCharSignedness(target: *const Target) std.builtin.Signedness {
    return target.toZigTarget().cCharSignedness().?;
}

pub fn cTypeBitSize(target: *const Target, c_type: std.Target.CType) u16 {
    return target.toZigTarget().cTypeBitSize(c_type).?;
}

pub fn cTypeByteSize(target: *const Target, c_type: std.Target.CType) u16 {
    return target.toZigTarget().cTypeByteSize(c_type).?;
}

pub fn cTypeAlignment(target: *const Target, c_type: std.Target.CType) u16 {
    return target.toZigTarget().cTypeAlignment(c_type).?;
}

pub fn standardDynamicLinkerPath(target: *const Target) std.Target.DynamicLinker {
    return .standard(target.cpu.arch, target.os.tag, target.abi);
}

/// Parse ABI string in `<abi>(.?<version>)?` format.
///
/// Poplates `abi`, `glibc_version`, `musl_version` and `android_api_level` fields of `result`.
///
/// If given `version_string` will be populated when `InvalidAbiVersion` or `InvalidApiVerson` is returned.
pub fn parseAbi(
    result: *std.Target.Query,
    text: []const u8,
    version_string: ?*[]const u8,
) error{ UnknownAbi, InvalidAbiVersion, InvalidApiVersion }!void {
    const abi, const version_text = for (text, 0..) |c, i| switch (c) {
        '0'...'9' => {
            if (parseAbiName(text[0..i])) |abi| {
                break .{ abi, text[i..] };
            }
        },
        '.' => break .{
            parseAbiName(text[0..i]) orelse return error.UnknownAbi, text[i + 1 ..],
        },
        else => {},
    } else .{
        parseAbiName(text) orelse {
            if (mem.eql(u8, text, "macabi")) {
                if (result.os_tag == .ios) {
                    result.os_tag = .maccatalyst;
                    return;
                }
            } else if (mem.eql(u8, text, "unknown")) {
                // If the ABI was previously populated, keep it.
                if (result.abi == null) result.abi = .none;
                return;
            }
            return error.UnknownAbi;
        },
        "",
    };
    result.abi = abi;
    if (version_string) |ptr| ptr.* = version_text;

    if (version_text.len != 0) {
        if (abi.isGnu()) {
            result.glibc_version = std.Target.Query.parseVersion(version_text) catch |er| switch (er) {
                error.Overflow, error.InvalidVersion => return error.InvalidAbiVersion,
            };
        } else if (abi.isMusl()) {
            result.musl_version = std.Target.Query.parseVersion(version_text) catch |er| switch (er) {
                error.Overflow, error.InvalidVersion => return error.InvalidAbiVersion,
            };
        } else if (abi.isAndroid()) {
            result.android_api_level = std.fmt.parseUnsigned(u32, version_text, 10) catch |er| switch (er) {
                error.Overflow, error.InvalidCharacter => return error.InvalidApiVersion,
            };
        } else return error.InvalidAbiVersion;
    }
}

test parseAbi {
    const V = std.SemanticVersion;
    var query: std.Target.Query = .{};
    try parseAbi(&query, "gnuabin322.3", null);
    try testing.expect(query.abi == .gnun32);
    try testing.expectEqual(query.glibc_version, V{ .major = 2, .minor = 3, .patch = 0 });

    try parseAbi(&query, "gnuabin32.2.3", null);
    try testing.expect(query.abi == .gnun32);
    try testing.expectEqual(query.glibc_version, V{ .major = 2, .minor = 3, .patch = 0 });

    try parseAbi(&query, "android17", null);
    try testing.expect(query.abi == .android);
    try testing.expectEqual(query.android_api_level, 17);

    try parseAbi(&query, "android.17", null);
    try testing.expect(query.abi == .android);
    try testing.expectEqual(query.android_api_level, 17);

    try testing.expectError(error.InvalidAbiVersion, parseAbi(&query, "ilp322", null));
    try testing.expect(query.abi == .ilp32);

    try testing.expectError(error.InvalidAbiVersion, parseAbi(&query, "ilp32.2", null));
    try testing.expect(query.abi == .ilp32);
}

/// Version of `std.Target.Query.parseVersion`, but with following changes:
/// * Supports only 1, 2 or 3 version components (major, minor, [patch]). If 2nd or 3rd component is omitted, it will be 0.
pub fn parseVersion(ver: []const u8) error{ InvalidVersion, Overflow }!std.SemanticVersion {
    const parseVersionComponentFn = (struct {
        fn parseVersionComponentInner(component: []const u8) error{ InvalidVersion, Overflow }!usize {
            return std.fmt.parseUnsigned(usize, component, 10) catch |err| switch (err) {
                error.InvalidCharacter => return error.InvalidVersion,
                error.Overflow => |e| return e,
            };
        }
    }).parseVersionComponentInner;

    var version_components = mem.splitScalar(u8, ver, '.');

    const major = version_components.first();
    const minor = version_components.next() orelse "0";
    const patch = version_components.next() orelse "0";
    if (version_components.next() != null) return error.InvalidVersion;

    return .{
        .major = try parseVersionComponentFn(major),
        .minor = try parseVersionComponentFn(minor),
        .patch = try parseVersionComponentFn(patch),
    };
}

/// Parse OS string with common aliases in `<os>(.?<version>(...<version>))?` format.
///
/// `native` <os> results in `builtin.os.tag`.
///
/// Poplates `os_tag`, `os_version_min` and `os_version_max` fields of `result`.
///
/// If given `version_string` will be populated when `InvalidOsVersion` is returned.
pub fn parseOs(
    result: *std.Target.Query,
    text: []const u8,
    version_string: ?*[]const u8,
) error{ UnknownOs, InvalidOsVersion }!void {
    const checkOs = struct {
        fn checkOs(os_text: []const u8) ?Os.Tag {
            const os_is_native = mem.eql(u8, os_text, "native");
            if (os_is_native) return @import("builtin").os.tag;
            return parseOsName(os_text);
        }
    }.checkOs;

    var seen_digit = false;
    const tag, const version_text = for (text, 0..) |c, i| switch (c) {
        '0'...'9' => {
            if (i == 0) continue;
            if (checkOs(text[0..i])) |os| {
                break .{ os, text[i..] };
            }
            seen_digit = true;
        },
        '.' => break .{
            checkOs(text[0..i]) orelse return error.UnknownOs, text[i + 1 ..],
        },
        else => if (seen_digit) {
            if (checkOs(text[0..i])) |os| {
                break .{ os, text[i..] };
            }
        },
    } else .{ checkOs(text) orelse return error.UnknownOs, "" };

    result.os_tag = tag;
    if (version_string) |ptr| ptr.* = version_text;

    if (version_text.len > 0) switch (tag.versionRangeTag()) {
        .none => return error.InvalidOsVersion,
        .semver, .hurd, .linux => {
            var range_it = mem.splitSequence(u8, version_text, "...");
            result.os_version_min = .{
                .semver = parseVersion(range_it.first()) catch |er| switch (er) {
                    error.Overflow, error.InvalidVersion => return error.InvalidOsVersion,
                },
            };
            if (range_it.next()) |v| {
                result.os_version_max = .{
                    .semver = parseVersion(v) catch |er| switch (er) {
                        error.Overflow, error.InvalidVersion => return error.InvalidOsVersion,
                    },
                };
            }
        },
        .windows => {
            var range_it = mem.splitSequence(u8, version_text, "...");
            result.os_version_min = .{
                .windows = Os.WindowsVersion.parse(range_it.first()) catch |er| switch (er) {
                    error.InvalidOperatingSystemVersion => return error.InvalidOsVersion,
                },
            };
            if (range_it.next()) |v| {
                result.os_version_max = .{
                    .windows = Os.WindowsVersion.parse(v) catch |er| switch (er) {
                        error.InvalidOperatingSystemVersion => return error.InvalidOsVersion,
                    },
                };
            }
        },
    };
}

pub fn armVersion(target: Target) ?struct { version: u8, string: []const u8 } {
    assert(target.cpu.arch.isArm());
    const string = armVersionString(target.cpu) orelse return null;
    return .{
        .version = string[0] - '0',
        .string = string,
    };
}

fn armVersionString(cpu: Cpu) ?[]const u8 {
    for ([_]struct { []const std.Target.arm.Feature, []const u8 }{
        .{ &.{ .rclass, .v8 }, "8R" },
        .{ &.{.v9_6a}, "9_6A" },
        .{ &.{.v9_5a}, "9_5A" },
        .{ &.{.v9_4a}, "9_4A" },
        .{ &.{.v9_3a}, "9_3A" },
        .{ &.{.v9_2a}, "9_2A" },
        .{ &.{.v9_1a}, "9_1A" },
        .{ &.{.v9a}, "9A" },
        .{ &.{.v8_9a}, "8_9A" },
        .{ &.{.v8_8a}, "8_8A" },
        .{ &.{.v8_7a}, "8_7A" },
        .{ &.{.v8_6a}, "8_6A" },
        .{ &.{.v8_5a}, "8_5A" },
        .{ &.{.v8_4a}, "8_4A" },
        .{ &.{.v8_3a}, "8_3A" },
        .{ &.{.v8_2a}, "8_2A" },
        .{ &.{.v8_1a}, "8_1A" },
        .{ &.{.v8}, "8A" },
        .{ &.{.v8_1m_main}, "8_1M_MAIN" },
        .{ &.{.v8m_main}, "8M_MAIN" },
        .{ &.{ .mclass, .dsp, .v7 }, "7EM" },
        .{ &.{ .mclass, .v7 }, "7M" },
        .{ &.{ .rclass, .v7 }, "7R" },
        .{ &.{ .v7, .virtualization }, "7VE" },
        .{ &.{.v7}, "7A" },
        .{ &.{.v6t2}, "6T2" },
        .{ &.{.v8m}, "8M_BASE" },
        .{ &.{.v6m}, "6M" },
        .{ &.{ .trustzone, .v6k }, "6KZ" },
        .{ &.{.v6k}, "6K" },
        .{ &.{.v6}, "6" },
        .{ &.{.v5te}, "5TE" },
        .{ &.{.v5t}, "5T" },
        .{ &.{.v4t}, "4T" },
        .{ &.{.v4}, "4" },
        .{ &.{.v3m}, "3M" },
        .{ &.{.v3}, "3" },
        .{ &.{.v2a}, "2A" },
        .{ &.{.v2}, "2" },
    }) |entry| {
        if (cpu.hasAll(.arm, entry[0])) return entry[1];
    }
    return null;
}

test parseOs {
    const V = std.Target.Query.OsVersion;
    var query: std.Target.Query = .{};
    try parseOs(&query, "3ds2.3", null);
    try testing.expect(query.os_tag == .@"3ds");
    try testing.expectEqual(query.os_version_min, V{ .semver = .{ .major = 2, .minor = 3, .patch = 0 } });

    try parseOs(&query, "3ds.2.3", null);
    try testing.expect(query.os_tag == .@"3ds");
    try testing.expectEqual(query.os_version_min, V{ .semver = .{ .major = 2, .minor = 3, .patch = 0 } });

    try testing.expectError(error.InvalidOsVersion, parseOs(&query, "ps33.3", null));
    try testing.expect(query.os_tag == .ps3);

    try testing.expectError(error.InvalidOsVersion, parseOs(&query, "ps3.3.3", null));
    try testing.expect(query.os_tag == .ps3);

    try parseOs(&query, "linux6.17", null);
    try testing.expect(query.os_tag == .linux);
    try testing.expectEqual(query.os_version_min, V{ .semver = .{ .major = 6, .minor = 17, .patch = 0 } });

    try parseOs(&query, "linux.6.17", null);
    try testing.expect(query.os_tag == .linux);
    try testing.expectEqual(query.os_version_min, V{ .semver = .{ .major = 6, .minor = 17, .patch = 0 } });

    try parseOs(&query, "win32win10", null);
    try testing.expect(query.os_tag == .windows);
    try testing.expectEqual(query.os_version_min, V{ .windows = .win10 });

    try parseOs(&query, "win32.win10", null);
    try testing.expect(query.os_tag == .windows);
    try testing.expectEqual(query.os_version_min, V{ .windows = .win10 });

    try parseOs(&query, "ios17", null);
    try testing.expect(query.os_tag == .ios);
    try testing.expectEqual(query.os_version_min, V{ .semver = .{ .major = 17, .minor = 0, .patch = 0 } });

    try parseOs(&query, "darwin26", null);
    try testing.expect(query.os_tag == .macos);
    try testing.expectEqual(query.os_version_min, V{ .semver = .{ .major = 26, .minor = 0, .patch = 0 } });
}

pub const MipsAbi = enum { o32, n32, n64 };

pub fn mipsAbi(target: *const Target) MipsAbi {
    return switch (target.abi) {
        .gnun32, .musln32, .n32 => .n32,
        else => switch (target.cpu.arch) {
            .mips,
            .mipsel,
            .mipsf32,
            .mipsf32el,
            .mipsf64,
            .mipsf64el,
            .mipsf64n8,
            .mipsf64n8el,
            .mipsn8,
            .mipsn8el,
            .mipsr6,
            .mipsr6el,
            => .o32,
            .mips64,
            .mips64el,
            .mips64n8,
            .mips64n8el,
            .mips64r6,
            .mips64r6el,
            => .n64,
            inline else => |arch| {
                if (arch.isMips()) @compileError(std.fmt.comptimePrint("unhandled arch: {t}", .{arch}));
                unreachable;
            },
        },
    };
}

pub const MipsFpMode = enum { fp32, fp64, fpxx };

/// Returns the default MIPS floating-point mode for the target.
pub fn defaultMipsFpMode(target: *const Target) MipsFpMode {
    const cpu = std.Target.mips.cpu;
    if (target.cpu.model == &cpu.mips32r6 or
        target.mipsAbi() == .n32 or target.mipsAbi() == .n64) return .fp64;
    if (target.cpu.model == &cpu.mips1) return .fp32;
    return .fpxx;
}

pub fn mipsIsaRev(target: *const Target) u8 {
    const cpu = std.Target.mips.cpu;
    const model = target.cpu.model;
    // clang: MipsTargetInfo::getISARev, clang/lib/Basic/Targets/Mips.cpp
    if (model == &cpu.mips32 or model == &cpu.mips64) return 1;
    if (model == &cpu.mips32r2 or model == &cpu.mips64r2 or
        model == &cpu.octeon or model == &cpu.@"octeon+") return 2;
    if (model == &cpu.mips32r3 or model == &cpu.mips64r3) return 3;
    if (model == &cpu.mips32r5 or model == &cpu.mips64r5 or model == &cpu.p5600) return 5;
    if (model == &cpu.mips32r6 or model == &cpu.mips64r6 or
        model == &cpu.i6400 or model == &cpu.i6500) return 6;
    return 0;
}

/// Returns the CPU model based on arch, os, abi and vendor
pub fn cpuModelForTargetQuadruple(
    arch: Cpu.Arch,
    opt_os_tag: ?Os.Tag,
    opt_abi: ?Abi,
    vendor: Vendor,
    sub_arch: ?SubArch,
) ?*const Cpu.Model {
    const os_tag = opt_os_tag orelse builtin.os.tag;
    const abi = opt_abi orelse builtin.abi;

    switch (arch) {
        .arm, .armeb, .thumb, .thumbeb => {
            const cpu = std.Target.arm.cpu;

            if (sub_arch) |sub| {
                switch (os_tag) {
                    .freebsd, .netbsd, .openbsd, .haiku => switch (sub) {
                        .arm_v6 => return &cpu.arm1176jzf_s,
                        .arm_v7 => return &cpu.cortex_a8,
                        else => {},
                    },
                    // clang: `parseArchVersion(MArch) <= 7`
                    .windows => switch (sub) {
                        .arm_v4t,
                        .arm_v5,
                        .arm_v5te,
                        .arm_v6,
                        .arm_v6k,
                        .arm_v6m,
                        .arm_v6t2,
                        .arm_v7,
                        .arm_v7a,
                        .arm_v7r,
                        .arm_v7em,
                        .arm_v7k,
                        .arm_v7m,
                        .arm_v7s,
                        .arm_v7ve,
                        => return &cpu.cortex_a9,
                        else => {},
                    },
                    .ios, .macos, .tvos, .watchos, .driverkit, .visionos => switch (sub) {
                        .arm_v7k => return &cpu.cortex_a7,
                        else => {},
                    },
                    else => {},
                }
                return null;
            }

            return switch (os_tag) {
                .windows => &cpu.cortex_a9,
                .haiku => &cpu.arm1176jzf_s,
                .netbsd => switch (abi) {
                    .eabi, .eabihf, .gnueabi, .gnueabihf => &cpu.arm926ej_s,
                    else => &cpu.strongarm,
                },
                .openbsd => &cpu.cortex_a8,
                .fuchsia => &cpu.cortex_a53,
                else => switch (abi) {
                    .eabihf, .gnueabihf, .musleabihf => &cpu.arm1176jzf_s,
                    else => &cpu.arm7tdmi,
                },
            };
        },
        .mips, .mipsel, .mips64, .mips64el => {
            const cpu = std.Target.mips.cpu;
            const is_64 = arch.isMips64();

            // see clang: `mips::getMipsCPUAndABI`,
            var model: *const Cpu.Model = if (is_64) &cpu.mips64r2 else &cpu.mips32r2;

            if (vendor == .imagination_technologies and abi.isGnu())
                model = if (is_64) &cpu.mips64r6 else &cpu.mips32r6;

            if (sub_arch == .mips_r6)
                model = if (is_64) &cpu.mips64r6 else &cpu.mips32r6;

            if (os_tag == .openbsd and is_64)
                model = &cpu.mips3;

            if (os_tag == .freebsd)
                model = if (is_64) &cpu.mips3 else &cpu.mips2;

            return model;
        },
        else => return null,
    }
}

pub fn armHasDsp(target: *const Target) bool {
    assert(target.cpu.arch.isArm());

    if (target.cpu.has(.arm, .mclass)) return target.cpu.has(.arm, .dsp);

    const v = target.armVersion() orelse return false;
    return v.version >= 6 or mem.startsWith(u8, v.string, "5TE");
}

pub const ArmFloatAbi = enum {
    soft,
    soft_fp,
    hard,
};

pub fn armFloatAbi(target: *const Target) ArmFloatAbi {
    assert(target.cpu.arch.isArm());

    // if (target.cpu.has(.arm, .soft_float)) return .soft;
    if (target.abi.float() == .soft) return .soft;

    const abi: Abi = if (target.abi_is_default) .none else target.abi;
    return switch (target.os.tag) {
        .watchos => .hard,
        // Darwin defaults to softfp for v6 and v7, soft otherwise.
        .ios, .macos, .tvos, .driverkit, .visionos => blk: {
            const v = target.armVersion() orelse break :blk .soft;
            break :blk if (v.version == 6 or v.version == 7) .soft_fp else .soft;
        },
        .windows => .hard,
        .netbsd => switch (abi) {
            .none, .gnu => .hard,
            else => .soft,
        },
        // FreeBSD honours only `gnueabihf`, not `eabihf`.
        .freebsd => switch (abi) {
            .gnu => .hard,
            else => .soft,
        },
        .openbsd, .haiku => .soft_fp,
        .fuchsia => .hard,
        else => switch (abi) {
            // clang checks `Triple.isOHOSFamily()` ahead of the environment switch.
            .ohos, .ohossf => .soft,
            .none, .gnu, .musl => .hard,
            // EABI is always AAPCS, and if it was not marked 'hard', it's softfp.
            .sf, .gnusf, .muslsf, .android => .soft_fp,
            else => .soft,
        },
    };
}
