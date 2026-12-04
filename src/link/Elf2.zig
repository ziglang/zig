const Elf = @This();

const std = @import("std");
const Io = std.Io;
const assert = std.debug.assert;
const log = std.log.scoped(.link);

const codegen = @import("../codegen.zig");
const Compilation = @import("../Compilation.zig");
const Dwarf = @import("Dwarf2.zig");
const InternPool = @import("../InternPool.zig");
const link = @import("../link.zig");
const MappedFile = link.MappedFile;
const target_util = @import("../target.zig");
const tracy = @import("../tracy.zig");
const Type = @import("../Type.zig");
const Value = @import("../Value.zig");
const Zcu = @import("../Zcu.zig");
const Alignment = MappedFile.Alignment;

base: link.File,
options: link.File.OpenOptions,
mf: MappedFile,

/// These fields could simply be read from the ehdr node when needed, but it turns out that they are
/// accessed frequently enough that we see measurable performance gains from caching them here.
ehdr_fields: struct {
    class: std.elf.CLASS,
    type: EhdrType,
    machine: EhdrMachine,
},

ni: struct {
    elf: MappedFile.Node.Index,
    ehdr: MappedFile.Node.Index,
    shdr: MappedFile.Node.Index,
    rodata: MappedFile.Node.Index,
    phdr: MappedFile.Node.Index,
    text: MappedFile.Node.Index,
    data: MappedFile.Node.Index,
    data_rel_ro: MappedFile.Node.Index,
    tls: MappedFile.Node.Index.Optional,
    gnu_eh_frame: MappedFile.Node.Index.Optional,
},
archive: ?Archive,
nodes: std.MultiArrayList(Node),
/// Does not contain an item for `SHN_UNDEF`.
shdrs: std.ArrayList(Section),
phdrs: []MappedFile.Node.Index.Optional,
shndx: struct {
    got: Section.Index,
    /// Always `.UNDEF` on some targets (e.g. SPARC).
    got_plt: Section.Index,
    plt: Section.Index,
    /// Only created for x86 targets; `.UNDEF` everywhere else.
    plt_sec: Section.Index,
    dynsym: Section.Index,
    dynstr: Section.Index,
    dynamic: Section.Index,
    hash: Section.Index,
    tdata: Section.Index,
    rela_dyn: Section.Index,
    rela_plt: Section.Index,
    gnu_version: Section.Index,
    gnu_version_d: Section.Index,
    gnu_version_r: Section.Index,
    debug_abbrev: Section.Index,
    debug_addr: Section.Index,
    eh_frame_hdr: Section.Index,
    eh_frame: Section.Index,
    debug_frame: Section.Index,
    debug_info: Section.Index,
    debug_line: Section.Index,
    debug_rnglists: Section.Index,
    debug_str_offsets: Section.Index,
    bss: Section.Index,
    tbss: Section.Index,
    // These sections are created only as needed, and are initially `.UNDEF`.
    init_array: Section.Index,
    fini_array: Section.Index,
    preinit_array: Section.Index,
    symtab_shndx: Section.Index,
},
dynamic: struct {
    flags: u32,
    flags_1: u32,
    rpath: Section.Merge.Entry.Ref(.dynstr),
    soname: Section.Merge.Entry.Ref(.dynstr),
},
symtab: std.ArrayList(Symbol),
globals: std.ArrayList(Symbol.Global),
/// Accessed with `Symbol.Global.VersionedName.Adapter`. Items map 1--1 to `globals`.
globals_by_name: std.array_hash_map.Custom(void, void, void, true),
/// Accessed with `Symbol.Global.DefaultVersionAdapter`.
default_version_globals: std.array_hash_map.Custom(Symbol.Global.Index, void, void, true),
/// Set of all strong undef globals which we have also not yet seen defined in any input DSO. We
/// maintain this set to allow efficient reporting of "undefined global symbol" errors.
unknown_globals: std.array_hash_map.Auto(Symbol.Global.Index, void),
/// Key is a global which has multiple definitions, one an actual definition for that global, and
/// the other because it is an alias for another global (see `Symbol.Global.Index.resolveAlias`).
defined_alias_globals: std.array_hash_map.Auto(Symbol.Global.Index, void),
/// Key is an undef global for which we have created a "copy relocation" (`R_*_COPY`).
///
/// These globals are **not** in `bss_globals`, even though the copies are placed in `.bss`.
copied_globals: std.array_hash_map.Auto(Symbol.Global.Index, struct {
    /// The index of this global's runtime relocation in `.rela.dyn`.
    rela_index: Section.RelaIndex,
    bss_offset: u64,
    bss_size: u64,
}),
/// These globals are also in `bss_globals`.
common_globals: std.array_hash_map.Auto(Symbol.Global.Index, struct {
    size: u64,
    @"align": Alignment,
}),
/// When rearranging entries in the dynamic symbol table, we need to map a dynamic symbol index to
/// the corresponding `Symbol.Global.Index` which "owns" that dynsym entry. Usually this is usually
/// by simply looking up the dynamic symbol's name in `globals_by_name`, but versioned symbols may
/// have different names in the dynamic symbol table than the normal symbol table. If they do, they
/// are added to this map, which is checked in `Elf.globalByDynsym` before doing the aforementioned
/// name lookup.
///
/// Key is index into `.dynsym`.
versioned_dynsym_owners: std.array_hash_map.Auto(u32, Symbol.Global.Index),
/// Accessed with `VerdefAdapter`. Entries in `.gnu.version_d` are contiguous verdef/verdaux pairs
/// (see `VerdefEntry`), and the "base" version is not in this map, so a given `index` in this map
/// refers to the version defined at offset `(index + 1) * @sizeOf(VerdefEntry)` into the section.
verdef: std.array_hash_map.Custom(void, void, void, true),
/// Accessed with `VerneedAdapter`. Entries in `.gnu.version_r` are either `std.elf.Verneed` or
/// `std.elf.Vernaux`---these types are the same size, and the entry at a given `index` in this map
/// refers to the verneed/vernaux at offset `index * @sizeOf(VerneedEntry)`. The stored key
/// indicates whether the entry is a verneed or a vernaux.
verneed: std.array_hash_map.Custom(VerneedAdapter.StoredKey, void, void, true),
/// Index into `Elf.verneed` of the last entry which represented a file. Tracked so that new files
/// can be added to the linked list in the verneed section.
last_verneed_file_index: usize,
/// The next unused symbol version ID, referenced by entries in the `.gnu.version` section and
/// defined by entries in the `.gnu.version_d` and `.gnu.version_r` sections. Initially 2, because
/// 0 and 1 are reserved. When `verdefId` or `verneedId` adds a new version, they will assign it
/// the ID stored here (and increment this field).
///
/// Note that documentation and ELF headers call these "version indices" rather than "version IDs",
/// but that's a misnomer: they are opaque IDs with no requirement to be contiguous or to be defined
/// in order. That said, dynamic linker implementations may internally create a version lookup table
/// indexed by the ID, so for efficiency it's good to keep them dense.
next_version_id: u16,
/// See the definition of `DsoGlobals`.
dso_globals: DsoGlobals,

/// Indicates that the address of the `.bss` section needs to be updated.
///
/// Equivalent to a `PROGBITS` section's `MappedFile.Node` being marked as "moved".
bss_moved: bool,
/// The head of a linked list of relocations targeting a section. This is stored out-of-line because
/// it only applies to input `SHT_NOBITS` and a few other fixed sections.
section_first_target_reloc: std.array_hash_map.Auto(Section.Index, Reloc.Index),

/// Arena-allocated.
init_array_priorities: *InitFiniPriorities,
/// Arena-allocated.
fini_array_priorities: *InitFiniPriorities,

/// Indices map 1--1 to indices into the actual `.got` section.
///
/// Value is the output relocation in `.rela.dyn` for the GOT entry.
got: std.array_hash_map.Auto(GotKey, Section.RelaIndex.Optional),
/// Key is a global with a PLT entry.
///
/// Indices map 1--1 to indices into the actual `.got.plt` section. These also equal indices into
/// the relocations in `.rela.plt`, because every PLT entry has one output relocation (if a runtime
/// relocation is no longer necessary, then neither is the corresponding PLT entry!).
///
/// PLT entries in this map may be "dead", meaning the PLT entry has been deemed unnecessary so is
/// available for reuse---see `Elf.pltEntryIsDead`. Such entries must not be targeted by relocs.
plt: std.array_hash_map.Auto(Symbol.Global.Index, void),
/// The `.plt` section contains zero or more symbol relocations starting at this index.
plt_first_reloc: Reloc.Index,
/// The `.eh_frame_hdr` section contains zero or more symbol relocations starting at this index.
eh_frame_hdr_first_reloc: Reloc.Index,

needed: std.array_hash_map.Auto(Section.Merge.Entry.Ref(.dynstr), void),
inputs: std.ArrayList(Input),
input_pending_index: u32,
input_sections: std.ArrayList(Input.Section),
input_section_pending_index: u32,
merge_sections: std.array_hash_map.Custom(Section.Merge.Key, Section.Merge, void, true),
zav_ranges: std.EnumArray(Zav.Range.Key, std.array_hash_map.Custom(void, Zav.Range, void, true)),
/// SPARC has some weird relocations which involve setting some bits to fixed constant values. When
/// we encounter such a relocation, we queue the action here, and apply them during `idle`.
one_shot_fixups: std.ArrayList(struct {
    node: MappedFile.Node.Index,
    offset: u64,
    /// The syntax in these tag names matches the syntax used in `SymbolReloc.Type.Simple.dest`.
    action: enum {
        @"32[12:10] = 0b000",
        @"32[12:10] = 0b111",
        @"32[12:12] = 0b0",
    },
}),
navs: std.array_hash_map.Auto(InternPool.Nav.Index, Zav),
uavs: std.array_hash_map.Auto(InternPool.Index, Zav),
lazy: std.EnumArray(link.File.LazySymbol.Kind, struct {
    map: std.array_hash_map.Auto(InternPool.Index, Zav),
    pending_index: u32,
}),
pending_uavs: std.ArrayList(Node.UavMapIndex),
relocs: std.ArrayList(Reloc),
got_relocs: std.array_hash_map.Auto(Reloc.Index, void),
/// Set of relocations which must be re-applied if the size of the TLS segment changes.
tls_size_relocs: std.array_hash_map.Auto(Reloc.Index, void),
/// Index matches the index into `shdrs`. Like `shdrs`, this map excludes `SHN_UNDEF`.
section_by_name: std.array_hash_map.Auto(Section.Merge.Entry.Ref(.shstrtab), void),
/// Key is a global symbol which has been moved to a new index in the symbol table. Any relocation
/// entries which target that symbol must be updated to reference the correct symbol index.
///
/// * In an `ET_REL`, this means the index in `.symtab` has changed.
/// * In a DSO (or static PIE), this means the index in `.dynsym` has changed.
/// * Otherwise this is always empty.
changed_symtab_index: std.array_hash_map.Auto(Symbol.Global.Index, void),
/// Counts how many relocations are currently in `.rela.dyn` which would require a `DT_TEXTREL`
/// entry in the `.dynamic` section. This allows adding `DT_TEXTREL` to the output `.dynamic`
/// section in `flush` only when it is actually necessary. See also `nodeAllowsDynamicReloc`.
textrel_count: u32,
entry_gsi: Symbol.Global.Index.Optional,

dwarf: Dwarf,
debug_abbrev_first_target_reloc: Reloc.Index,
debug_addr_first_target_reloc: Reloc.Index,
debug_addr_relocs: std.ArrayList(Reloc.Index),
debug_frame_cie_first_target_reloc: Reloc.Index,
debug_info_header_first_reloc: Reloc.Index,
debug_line_header_first_target_reloc: Reloc.Index,
debug_line_header_first_reloc: Reloc.Index,
debug_line_str_msi: Section.Merge.Index,
debug_rnglists_header_first_target_reloc: Reloc.Index,
debug_rnglists_compile_unit_relocs: std.ArrayList(Reloc.Index),
debug_str_msi: Section.Merge.Index,
debug_str_offsets_first_target_reloc: Reloc.Index,
debug_str_offsets_relocs: std.ArrayList(Reloc.Index),
debug_consts: std.array_hash_map.Auto(link.ConstPool.Index, DebugConst),
debug_globals: std.ArrayList(DebugGlobal),
debug_funcs: std.ArrayList(DebugFunc),
debug_decls: std.array_hash_map.Auto(Dwarf.Decl.Index, DebugDecl),

overflowed_reloc_count: u32,
misaligned_reloc_count: u32,
illegal_dynamic_type_reloc_count: u32,
illegal_dynamic_section_reloc_count: u32,

const_prog_node: std.Progress.Node,
input_prog_node: std.Progress.Node,

const Error = link.Error || error{MappedFileIo};

const Node = union(enum) {
    deleted,

    /// Only used when emitting a static library.
    ///
    /// Contains a header node which is an `.archive_header`.
    ///
    /// Contains the following footer nodes:
    /// * One `.archive_input_member` for each external input in the archive
    /// * One `.archive_elf_member_header` containing the `ar_hdr` for the ZCU
    /// * One `.elf` containing the ZCU's actual ELF object
    ///
    /// Padding between the headers and footers is absorbed into the "//" member (whose actual
    /// content is in the `.archive_header` node).
    archive,
    /// Only used when emitting a static library.
    ///
    /// Contains the archive magic (`ARMAG`), as well as the `ar_hdr` and content for the long file
    /// name string table member ("//").
    archive_header,
    /// Only used when emitting a static library.
    ///
    /// Contains the `ar_hdr` and content for one non-ZCU archive member (external link input). Also
    /// includes the single byte '\n' padding at the end of this archive member, if necessary.
    archive_input_member: Input.Index,
    /// Only used when emitting a static library.
    ///
    /// Contains the `ar_hdr` for the `.elf` node.
    archive_elf_member_header,

    elf,
    ehdr,
    shdr,
    segment: u32,
    well_known_section: Section.Index,
    /// The section '.plt' may contain relocations via `elf.plt_first_reloc`.
    custom_section: Section.Index,
    /// May contain relocations.
    input_section: Input.Section.Index,
    merge_section: Section.Merge.Index,
    compile_unit_range: Zav.Range.Index(.compile_unit_ranges),
    zav_range_end,
    /// May contain relocations.
    nav: NavMapIndex,
    /// May contain relocations.
    uav: UavMapIndex,
    /// May contain relocations.
    lazy_code: LazyMapRef.Index(.code),
    /// May contain relocations.
    lazy_const_data: LazyMapRef.Index(.const_data),

    debug_abbrev,
    debug_addr,
    eh_frame_cie,
    eh_frame_fde: Dwarf.Func.Index,
    eh_frame_footer,
    debug_frame_cie,
    debug_frame_fde: Dwarf.Func.Index,
    debug_info_header,
    debug_info_module: Dwarf.Module.Index,
    debug_info_module_header: Dwarf.Module.Index,
    debug_info_qualified_type: Dwarf.QualifiedType.Index,
    debug_info_const: link.ConstPool.Index,
    debug_info_global: Dwarf.Global.Index,
    debug_info_func: Dwarf.Func.Index,
    debug_info_decl: Dwarf.Decl.Index,
    debug_info_footer,
    debug_line_header,
    debug_line_func: Dwarf.Func.Index,
    debug_rnglists_header,
    debug_rnglists_compile_unit,
    debug_rnglists_module: Dwarf.Module.Index,
    debug_str_offsets,

    const NavMapIndex = enum(u32) {
        _,

        fn nav(nmi: NavMapIndex, elf: *const Elf) InternPool.Nav.Index {
            return elf.navs.keys()[@backingInt(nmi)];
        }

        fn zav(nmi: NavMapIndex, elf: *const Elf) *Zav {
            return &elf.navs.values()[@backingInt(nmi)];
        }
    };

    const UavMapIndex = enum(u32) {
        _,

        fn value(umi: UavMapIndex, elf: *const Elf) InternPool.Index {
            return elf.uavs.keys()[@backingInt(umi)];
        }

        fn zav(umi: UavMapIndex, elf: *const Elf) *Zav {
            return &elf.uavs.values()[@backingInt(umi)];
        }
    };

    const LazyMapRef = struct {
        kind: link.File.LazySymbol.Kind,
        index: u32,

        fn Index(comptime kind: link.File.LazySymbol.Kind) type {
            return enum(u32) {
                _,

                fn ref(lmi: @This()) LazyMapRef {
                    return .{ .kind = kind, .index = @backingInt(lmi) };
                }

                fn lazySymbol(lmi: @This(), elf: *const Elf) link.File.LazySymbol {
                    return lmi.ref().lazySymbol(elf);
                }

                fn zav(lmi: @This(), elf: *const Elf) *Zav {
                    return lmi.ref().zav(elf);
                }
            };
        }

        fn lazySymbol(lmr: LazyMapRef, elf: *const Elf) link.File.LazySymbol {
            return .{ .kind = lmr.kind, .ty = elf.lazy.getPtrConst(lmr.kind).map.keys()[lmr.index] };
        }

        fn zav(lmr: LazyMapRef, elf: *const Elf) *Zav {
            return &elf.lazy.getPtrConst(lmr.kind).map.values()[lmr.index];
        }
    };

    comptime {
        if (!std.debug.runtime_safety) assert(@sizeOf(Node) == 8);
    }

    /// In this linker implementation, `link.File.AtomId` is a type-erased `MappedFile.Node.Index`.
    fn toAtom(ni: MappedFile.Node.Index) link.File.AtomId {
        return @bitCast(ni);
    }
    /// In this linker implementation, `link.File.AtomId` is a type-erased `MappedFile.Node.Index`.
    fn fromAtom(atom: link.File.AtomId) MappedFile.Node.Index {
        return @bitCast(atom);
    }

    fn fmtDebug(ni: MappedFile.Node.Index, elf: *const Elf) FormatDebug {
        return .{ .ni = ni, .elf = elf };
    }
    const FormatDebug = struct {
        ni: MappedFile.Node.Index,
        elf: *const Elf,
        pub fn format(ctx: FormatDebug, w: *Io.Writer) Io.Writer.Error!void {
            const elf = ctx.elf;
            const node = elf.getNode(ctx.ni);
            try w.writeAll(@tagName(node));
            try w.writeByte('(');
            switch (node) {
                .deleted,
                .archive,
                .archive_header,
                .archive_elf_member_header,
                .elf,
                .ehdr,
                .shdr,
                .zav_range_end,
                .debug_abbrev,
                .debug_addr,
                .eh_frame_cie,
                .eh_frame_footer,
                .debug_frame_cie,
                .debug_info_header,
                .debug_info_footer,
                .debug_line_header,
                .debug_rnglists_header,
                .debug_rnglists_compile_unit,
                .debug_str_offsets,
                => |no_payload| no_payload,

                .archive_input_member => |ii| {
                    const input = ii.ptr(elf);
                    try w.print("\"{f}{f}\"", .{
                        input.path.fmtEscapeString(),
                        fmtMemberString(input.member),
                    });
                },
                .segment => |phndx| switch (elf.phdrSlice()) {
                    inline else => |phdr| {
                        const ph = &phdr[phndx];
                        const pt = elf.targetLoad(&ph.type);
                        if (std.enums.tagName(std.elf.PT, pt)) |pt_name|
                            try w.writeAll(pt_name)
                        else inline for (@typeInfo(std.elf.PT).@"enum".decl_names) |decl_name| {
                            const decl_val = @field(std.elf.PT, decl_name);
                            if (@TypeOf(decl_val) != std.elf.PT) continue;
                            if (pt == @field(std.elf.PT, decl_name)) break try w.writeAll(decl_name);
                        } else try w.print("0x{x}", .{pt});
                        try w.writeAll(", ");
                        const pf = elf.targetLoad(&ph.flags);
                        if (pf.R) try w.writeByte('R');
                        if (pf.W) try w.writeByte('W');
                        if (pf.X) try w.writeByte('X');
                    },
                },
                .well_known_section, .custom_section => |shndx| try w.print("{q}", .{
                    shndx.name(elf).slice(elf),
                }),
                .input_section => |isi| {
                    const section = isi.ptr(elf);
                    const input = section.input.ptr(elf);
                    try w.print("\"{f}{f}\", {q}", .{
                        input.path.fmtEscapeString(),
                        fmtMemberString(input.member),
                        elf.getNodeShndx(section.node).name(elf).slice(elf),
                    });
                },
                .merge_section => |msi| {
                    const key = msi.key(elf);
                    try w.print("{}, {d}, {q}", .{
                        key.kind,
                        key.entrySize(),
                        msi.shndx(elf).name(elf).slice(elf),
                    });
                },
                inline .compile_unit_range => |zri| try w.print("{q}", .{
                    zri.shndx(elf).name(elf).slice(elf),
                }),
                .nav => |nmi| {
                    const ip = &elf.base.comp.zcu.?.intern_pool;
                    try w.print("{qf}", .{ip.getNav(nmi.nav(elf)).fqn.fmt(ip)});
                },
                .uav => |umi| {
                    const zcu = elf.base.comp.zcu.?;
                    const val: Value = .fromInterned(umi.value(elf));
                    try w.print("{f}, {f}", .{ val.typeOf(zcu).fmt(zcu), val.fmtValue(zcu) });
                },
                inline .lazy_code, .lazy_const_data => |lmi| try w.print("{f}", .{
                    Type.fromInterned(lmi.lazySymbol(elf).ty).fmt(elf.base.comp.zcu.?),
                }),
                .debug_info_module,
                .debug_info_module_header,
                .debug_rnglists_module,
                => |mi| try w.print("{q}", .{mi.zigModule(&elf.dwarf).fully_qualified_name}),
                .debug_info_qualified_type => |qti| {
                    const key = qti.key(&elf.dwarf);
                    const qt = qti.ptr(&elf.dwarf);
                    if (key.@"align".toByteUnits()) |a| try w.print("align({d}) ", .{a});
                    if (key.@"const") try w.writeAll("const ");
                    if (key.@"volatile") try w.writeAll("volatile ");
                    try w.print("{f}", .{Type.fromInterned(qt.type).fmt(elf.base.comp.zcu.?)});
                },
                .debug_info_const => |cpi| switch (cpi.val(&elf.dwarf.const_pool)) {
                    .generic_poison_type => try w.writeAll("anytype"),
                    else => |val| try w.print("{f}", .{
                        Value.fromInterned(val).fmtValue(elf.base.comp.zcu.?),
                    }),
                },
                .debug_info_global => |gi| {
                    const ip = &elf.base.comp.zcu.?.intern_pool;
                    try w.print("{qf}", .{ip.getNav(gi.nav(&elf.dwarf)).fqn.fmt(ip)});
                },
                .eh_frame_fde, .debug_frame_fde, .debug_info_func, .debug_line_func => |fi| {
                    const ip = &elf.base.comp.zcu.?.intern_pool;
                    try w.print("{qf}", .{ip.getNav(fi.nav(&elf.dwarf)).fqn.fmt(ip)});
                },
                .debug_info_decl => |di| {
                    const comp = elf.base.comp;
                    const zcu = comp.zcu.?;
                    const ip = &zcu.intern_pool;
                    const src_inst = di.srcInst(&elf.dwarf);
                    const path = zcu.fileByIndex(src_inst.resolveFile(ip)).path;
                    try w.print("{f}, ", .{path.fmt(comp)});
                    if (src_inst.resolve(ip)) |inst| {
                        try w.print("%{d}", .{inst});
                    } else {
                        try w.writeAll("lost");
                    }
                },
            }
            try w.writeByte(')');
        }
    };
};

const InitFiniPriorities = struct {
    all: [1 << 16]MappedFile.Node.Index.Optional,
    /// Indexed by `priority >> 8`; holds the last non-`.none` element of `all[priority..][0..256]`.
    ///
    /// This avoids large 65k-element iterations to find the right place to insert a node.
    last_in_chunk: [256]MappedFile.Node.Index.Optional,

    fn create(arena: std.mem.Allocator) std.mem.Allocator.Error!*InitFiniPriorities {
        const ptr = try arena.create(InitFiniPriorities);
        @memset(&ptr.all, .none);
        @memset(&ptr.last_in_chunk, .none);
        return ptr;
    }
};

const Input = struct {
    path: std.Build.Cache.Path,
    member: ?[]const u8,
    extra: union {
        /// Active for static libraries.
        node: MappedFile.Node.Index,
        /// Active otherwise.
        file_symbol: Symbol.LocalIndex,
    },

    const Index = enum(u32) {
        _,

        fn ptr(ii: Index, elf: *const Elf) *Input {
            return &elf.inputs.items[@backingInt(ii)];
        }
    };

    fn flush(input: *const Input, elf: *Elf) Error!void {
        const comp = elf.base.comp;
        const io = comp.io;
        const diags = &comp.link_diags;
        const path = input.path;
        const file = path.root_dir.handle.openFile(io, path.sub_path, .{}) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => |e| return diags.fail("failed to open input file \"{f}\": {t}", .{
                path.fmtEscapeString(), e,
            }),
        };
        defer file.close(io);

        const slice = input.extra.node.slice(&elf.mf);

        const member_ar_hdr: *const std.elf.ar_hdr = @ptrCast(slice[0..@sizeOf(std.elf.ar_hdr)]);
        const input_size: u32 = member_ar_hdr.size() catch |err| switch (err) {
            // We wrote the `ar_hdr` ourselves (in `loadObject`), so it is definitely valid.
            error.Overflow, error.InvalidCharacter => unreachable,
        };

        switch (slice.len - @sizeOf(std.elf.ar_hdr) - input_size) {
            0 => {},
            1 => {
                // Alignment added one padding byte, which the format requires to have value '\n'.
                slice[slice.len - 1] = '\n';
            },
            else => unreachable, // node size should agree with the value we wrote into `ar_hdr.ar_size`
        }

        var fr = file.reader(io, &.{});
        var w: Io.Writer = .fixed(slice[@sizeOf(std.elf.ar_hdr)..]);
        const n_bytes_read = w.sendFileAll(&fr, .limited(input_size)) catch |err| switch (err) {
            error.ReadFailed => return diags.fail("failed to read input \"{f}{f}\": {t}", .{
                path.fmtEscapeString(),
                fmtMemberString(input.member),
                fr.err.?,
            }),
            error.WriteFailed => unreachable, // `.limited(input_size)` prevents us writing too many bytes
        };
        if (n_bytes_read != input_size) {
            return diags.fail("failed to load input \"{f}{f}\": file truncated during compilation", .{
                path.fmtEscapeString(),
                fmtMemberString(input.member),
            });
        }
    }

    const Section = struct {
        input: Input.Index,
        file_location: MappedFile.Node.FileLocation,
        vaddr: u64,
        size: u64,
        compression: Compression,
        /// The node corresponding to this input section.
        node: MappedFile.Node.Index,
        /// The head of a linked list of symbols in this input section.
        first_symbol: Symbol.Id,
        /// The head of a linked list of relocations targeting this input section.
        first_target_reloc: Reloc.Index,
        /// The start index of the contiguous sequence of relocations in this input section.
        first_reloc: Reloc.Index,

        const Compression = enum { none, zlib, zstd };

        const Index = enum(u32) {
            _,

            fn ptr(isi: Input.Section.Index, elf: *const Elf) *Input.Section {
                return &elf.input_sections.items[@backingInt(isi)];
            }
        };

        fn flush(section: *const Input.Section, elf: *Elf) Error!void {
            if (section.file_location.size == 0) return;

            const comp = elf.base.comp;
            const io = comp.io;
            const gpa = comp.gpa;
            const diags = &comp.link_diags;
            const input = section.input.ptr(elf);
            const shndx = elf.getNodeShndx(section.node);

            const file = input.path.root_dir.handle.openFile(
                io,
                input.path.sub_path,
                .{},
            ) catch |err| switch (err) {
                error.Canceled => |e| return e,
                else => |e| return diags.fail("failed to open input file \"{f}\": {t}", .{
                    input.path.fmtEscapeString(), e,
                }),
            };
            defer file.close(io);

            var fr = file.reader(io, &.{});
            fr.seekTo(section.file_location.offset) catch |err| switch (err) {
                error.Canceled => |e| return e,
                else => |e| return diags.fail(
                    "failed to read input section {q} from \"{f}{f}\": {t}",
                    .{
                        shndx.name(elf).slice(elf),
                        input.path.fmtEscapeString(),
                        fmtMemberString(input.member),
                        e,
                    },
                ),
            };

            var nw: MappedFile.Node.Writer = undefined;
            section.node.writer(gpa, &elf.mf, &nw);
            defer nw.deinit();
            stream(
                elf,
                input,
                section.compression,
                &fr,
                section.file_location.size,
                shndx,
                &nw.interface,
                section.size,
            ) catch |err| switch (err) {
                error.ReadFailed => return diags.fail(
                    "failed to read input section {q} from \"{f}{f}\": {t}",
                    .{
                        shndx.name(elf).slice(elf),
                        input.path.fmtEscapeString(),
                        fmtMemberString(input.member),
                        fr.err.?,
                    },
                ),
                error.WriteFailed => return nw.err.?,
                else => |e| return e,
            };
            try section.node.moved(gpa, &elf.mf);
        }

        fn stream(
            elf: *Elf,
            input: *const Input,
            compression: Compression,
            fr: *Io.File.Reader,
            input_size: u64,
            shndx: Elf.Section.Index,
            w: *Io.Writer,
            output_size: u64,
        ) (Error || Io.Writer.Error || error{ReadFailed})!void {
            const comp = elf.base.comp;
            const gpa = comp.gpa;
            const diags = &comp.link_diags;

            var buf: [4096]u8 = undefined;
            switch (compression) {
                .none => if (try w.sendFileAll(fr, .limited64(output_size)) != input_size) {
                    return diags.fail("failed to read input section {q} from \"{f}{f}\": unexpected eof", .{
                        shndx.name(elf).slice(elf),
                        input.path.fmtEscapeString(),
                        fmtMemberString(input.member),
                    });
                },
                .zlib => {
                    const flate = std.compress.flate;
                    var r = fr.interface.limited(.limited64(input_size), &buf);
                    var decomp_buf: [flate.max_window_len]u8 = undefined;
                    var decomp: flate.Decompress = .init(&r.interface, .zlib, &decomp_buf);
                    decomp.reader.streamExact64(w, output_size) catch |err| switch (err) {
                        error.WriteFailed => |e| return e,
                        error.EndOfStream => return diags.fail(
                            "failed to load input section {q} from \"{f}{f}\": decompressed contents too short",
                            .{
                                shndx.name(elf).slice(elf),
                                input.path.fmtEscapeString(),
                                fmtMemberString(input.member),
                            },
                        ),
                        error.ReadFailed => switch (decomp.err.?) {
                            error.ReadFailed => |e| return e,
                            error.EndOfStream => return diags.fail(
                                "failed to decompress zlib input section {q} from \"{f}{f}\": unexpected eof",
                                .{
                                    shndx.name(elf).slice(elf),
                                    input.path.fmtEscapeString(),
                                    fmtMemberString(input.member),
                                },
                            ),
                            else => |e| return diags.fail(
                                "failed to decompress zlib input section {q} from \"{f}{f}\": {t}",
                                .{
                                    shndx.name(elf).slice(elf),
                                    input.path.fmtEscapeString(),
                                    fmtMemberString(input.member),
                                    e,
                                },
                            ),
                        },
                    };
                },
                .zstd => {
                    const zstd = std.compress.zstd;
                    var r = fr.interface.limited(.limited64(input_size), &buf);

                    // Allocating on heap since recommended window size is ~8MiB.
                    const decomp_buf = try gpa.alloc(u8, zstd.default_window_len + zstd.block_size_max);
                    defer gpa.free(decomp_buf);

                    var decomp: zstd.Decompress = .init(&r.interface, decomp_buf, .{});
                    decomp.reader.streamExact64(w, output_size) catch |err| switch (err) {
                        error.WriteFailed => |e| return e,
                        error.EndOfStream => return diags.fail(
                            "failed to load input section {q} from \"{f}{f}\": decompressed contents too short",
                            .{
                                shndx.name(elf).slice(elf),
                                input.path.fmtEscapeString(),
                                fmtMemberString(input.member),
                            },
                        ),
                        // This `orelse` is because `zstd.Decompress.stream` can directly propagate
                        // `error.ReadFailed` from its input reader in some cases.
                        error.ReadFailed => switch (decomp.err orelse error.ReadFailed) {
                            error.ReadFailed => |e| return e,
                            error.EndOfStream => return diags.fail(
                                "failed to decompress zstd input section {q} from \"{f}{f}\": unexpected eof",
                                .{
                                    shndx.name(elf).slice(elf),
                                    input.path.fmtEscapeString(),
                                    fmtMemberString(input.member),
                                },
                            ),
                            else => |e| return diags.fail(
                                "failed to decompress zstd input section {q} from \"{f}{f}\": {t}",
                                .{
                                    shndx.name(elf).slice(elf),
                                    input.path.fmtEscapeString(),
                                    fmtMemberString(input.member),
                                    e,
                                },
                            ),
                        },
                    };
                },
            }
        }
    };
};

const Archive = struct {
    ni: MappedFile.Node.Index,
    header_ni: MappedFile.Node.Index,
    elf_member_header_ni: MappedFile.Node.Index,

    elf_member_too_big: bool,
    strtab_member_too_big: bool,
};

const Section = struct {
    /// File-backed node corresponding to this section.
    /// This is `.none` for `SHT_NOBITS` sections.
    node: MappedFile.Node.Index.Optional,
    /// The head of a linked list of symbols in this section. This first symbol is the section
    /// symbol for relocatables.
    first_symbol: Symbol.Id,
    rela: union {
        /// This field is active if and only if this section is *not* a `SHT_RELA` section.
        ///
        /// This field's value refers to this section's corresponding relocation section, if it
        /// currently has one. If this section does not currently have a relocation section, the
        /// value is `.UNDEF`.
        ///
        /// This field is only ever non-`.UNDEF` when emitting a relocatable (`ET_REL`). While there
        /// are also output relocations in DSOs, they are all placed in the `.rela.dyn`
        /// (`elf.shdnx.rela_dyn`) and `.rela.plt` (`elf.shndx.rela_plt`) sections, rather than
        /// having separate relocation sections for each section.
        shndx: Section.Index,

        /// This field is active if and only if this section *is* a `SHT_RELA` section.
        ///
        /// This is the head of a single-linked list of free `ElfN.Rela` entries in this section.
        /// Entries in this list have `info.type` set to `R_*_NONE`, have `info.sym` set to 0, and
        /// have `offset` set to `@enumFromInt(next)` where `next` is `RelaIndex.Optional`. Also,
        /// `addend` is set to the length of the list starting from this point; so the last node in
        /// the list has `addend = 1`, the one before it has `addend = 2`, etc. This is so that the
        /// head node always contains the current length of the list.
        ///
        /// It would be okay to store these values (in the `offset` and `addend` fields) in the
        /// compiler's host endianness, because they will never be read by other tooling. However,
        /// we nonetheless use target endianness, because using host endianness would introduce an
        /// unnecessary dependency of the output binary on the compiler's host architecture.
        free_head: RelaIndex.Optional,
    },

    const NodeTag = enum { well_known, custom };

    const RelaIndex = enum(u32) {
        none,
        _,

        const Optional = enum(u32) {
            none = std.math.maxInt(u32),
            _,

            fn unwrap(opt: RelaIndex.Optional) ?RelaIndex {
                return switch (opt) {
                    .none => null,
                    _ => @bitCast(opt),
                };
            }
        };

        fn toOptional(i: RelaIndex) RelaIndex.Optional {
            return @bitCast(i);
        }
    };

    const Index = enum(Tag) {
        UNDEF = std.elf.SHN_UNDEF,
        LIVEPATCH = reserve(std.elf.SHN_LIVEPATCH),
        ABS = reserve(std.elf.SHN_ABS),
        COMMON = reserve(std.elf.SHN_COMMON),
        XINDEX = reserve(std.elf.SHN_XINDEX),

        symtab = 1,
        shstrtab,
        strtab,
        rodata,
        text,
        data,
        data_rel_ro,
        _,

        const Tag = u32;

        const LORESERVE: Index = .fromSection(std.elf.SHN_LORESERVE);
        const HIRESERVE: Index = .fromSection(std.elf.SHN_HIRESERVE);
        comptime {
            assert(@backingInt(HIRESERVE) == std.math.maxInt(Tag));
        }

        fn reserve(sec: std.elf.Section) Tag {
            assert(sec >= std.elf.SHN_LORESERVE and sec <= std.elf.SHN_HIRESERVE);
            return @as(Tag, std.math.maxInt(Tag) - std.elf.SHN_HIRESERVE) + sec;
        }

        fn fromSection(sec: std.elf.Section) Index {
            return switch (sec) {
                std.elf.SHN_UNDEF...std.elf.SHN_LORESERVE - 1 => @fromBackingInt(sec),
                std.elf.SHN_LORESERVE...std.elf.SHN_HIRESERVE => @fromBackingInt(reserve(sec)),
            };
        }
        fn toSection(shndx: Index, elf: *Elf) Error!std.elf.Section {
            return switch (@backingInt(shndx)) {
                std.elf.SHN_UNDEF...std.elf.SHN_LORESERVE - 1 => |sec| @intCast(sec),
                std.elf.SHN_LORESERVE...reserve(std.elf.SHN_LORESERVE) - 1 => {
                    if (elf.shndx.symtab_shndx == .UNDEF) {
                        @branchHint(.unlikely);
                        const section_size = @sizeOf(u32) * elf.symtab.items.len;
                        elf.shndx.symtab_shndx = try elf.addSection(elf.ni.elf, .{
                            .name = ".symtab_shndx",
                            .type = .SYMTAB_SHNDX,
                            .size = section_size,
                            .addralign = .@"4",
                            .entsize = @sizeOf(u32),
                            .node_align = elf.mf.flags.block_size,
                            .link = Section.Index.symtab.toSectionIndex().?,
                            .node_tag = .custom,
                        });
                        @memset(elf.shndx.symtab_shndx.node(elf).slice(&elf.mf)[0..section_size], 0);
                    }
                    return std.elf.SHN_XINDEX;
                },
                reserve(std.elf.SHN_LORESERVE)...reserve(std.elf.SHN_HIRESERVE) => |sec| @intCast(
                    sec - reserve(std.elf.SHN_LORESERVE) + std.elf.SHN_LORESERVE,
                ),
            };
        }
        fn toSectionIndex(shndx: Index) ?u32 {
            return switch (@backingInt(shndx)) {
                std.elf.SHN_UNDEF,
                reserve(std.elf.SHN_LORESERVE)...reserve(std.elf.SHN_HIRESERVE),
                => null,
                std.elf.SHN_UNDEF + 1...reserve(std.elf.SHN_LORESERVE) - 1 => |sec| sec,
            };
        }

        fn ptr(shndx: Index, elf: *const Elf) *Section {
            return &elf.shdrs.items[@backingInt(shndx) - 1]; // overflow means you tried to get the `.UNDEF` section
        }

        /// Convenience function for accessing a section's `MappedFile` node.
        ///
        /// Asserts that the section's `ni` is not `.none` (so, the section type is not `SHT_NOBITS`).
        pub fn node(shndx: Index, elf: *const Elf) MappedFile.Node.Index {
            return shndx.ptr(elf).node.unwrap().?;
        }

        fn getOrCreateSymbol(shndx: Index, elf: *Elf) Error!Symbol.Id {
            assert(elf.ehdrType() == .REL);
            const section_ptr = shndx.ptr(elf);
            switch (section_ptr.first_symbol.index(elf).type(elf)) {
                else => {
                    const section_symbol = try elf.addLocalSymbol(.{
                        .node = section_ptr.node,
                        .name = "",
                        .value = shndx.vaddr(elf),
                        .size = 0,
                        .type = .SECTION,
                        .shndx = shndx,
                    });
                    return section_symbol.id();
                },
                .SECTION => return section_ptr.first_symbol,
            }
        }

        fn flags(s: Index, elf: *const Elf) std.elf.SHF {
            return switch (elf.shdrPtr(s)) {
                inline else => |shdr| elf.targetLoad(&shdr.flags).shf,
            };
        }

        fn offset(s: Index, elf: *const Elf) u64 {
            return switch (elf.shdrPtr(s)) {
                inline else => |shdr| elf.targetLoad(&shdr.flags).offset,
            };
        }

        fn name(shndx: Index, elf: *const Elf) Section.Merge.Entry.Ref(.shstrtab) {
            return .{ .entry = @fromBackingInt(switch (elf.shdrPtr(shndx)) {
                inline else => |shdr| elf.targetLoad(&shdr.name),
            }) };
        }

        fn rename(shndx: Index, elf: *Elf, new_name: []const u8) Error!void {
            const name_ref: Section.Merge.Entry.Ref(.shstrtab) = try .fromSlice(.@"1", new_name, elf);
            switch (elf.shdrPtr(shndx)) {
                inline else => |shdr| elf.targetStore(&shdr.name, @backingInt(name_ref)),
            }
        }

        fn vaddr(shndx: Index, elf: *const Elf) u64 {
            return switch (elf.shdrPtr(shndx)) {
                inline else => |shdr| elf.targetLoad(&shdr.addr),
            };
        }

        fn size(shndx: Index, elf: *const Elf) u64 {
            return switch (elf.shdrPtr(shndx)) {
                inline else => |shdr| elf.targetLoad(&shdr.size),
            };
        }

        fn setSize(shndx: Index, elf: *const Elf, new_size: u64) void {
            return switch (elf.shdrPtr(shndx)) {
                inline else => |shdr| {
                    switch (elf.targetLoad(&shdr.type)) {
                        else => unreachable,
                        .NULL => if (new_size > 0) elf.targetStore(&shdr.type, .PROGBITS),
                        .PROGBITS => if (new_size == 0) elf.targetStore(&shdr.type, .NULL),
                        .STRTAB, .X86_64_UNWIND => {},
                    }
                    elf.targetStore(&shdr.size, @intCast(new_size));
                },
            };
        }

        fn entsize(shndx: Index, elf: *const Elf) u64 {
            return switch (elf.shdrPtr(shndx)) {
                inline else => |shdr| elf.targetLoad(&shdr.entsize),
            };
        }

        fn ensureAligned(shndx: Index, elf: *Elf, min_align: Alignment) Error!void {
            switch (elf.shdrPtr(shndx)) {
                inline else => |shdr| {
                    if (elf.targetLoad(&shdr.addralign) >= min_align.toByteUnits()) {
                        return; // already aligned
                    }
                    elf.targetStore(&shdr.addralign, @intCast(min_align.toByteUnits()));
                },
            }

            if (shndx.ptr(elf).node.unwrap()) |ni| {
                if (min_align.compare(.gt, ni.alignment(&elf.mf))) {
                    try ni.realign(elf.base.comp.gpa, &elf.mf, min_align);
                }
                switch (elf.getNode(ni.parent(&elf.mf).unwrap().?)) {
                    .elf => {},
                    .segment => |phndx| try elf.ensureSegmentAligned(phndx, min_align),
                    else => unreachable,
                }
            } else {
                // For sections without nodes (NOBITS), propagate alignment to the parent.
                switch (elf.shdrPtr(shndx)) {
                    inline else => |shdr| assert(elf.targetLoad(&shdr.type) == .NOBITS),
                }

                if (elf.ehdrType() == .REL) return;

                const segment_ni: MappedFile.Node.Index = seg: {
                    if (shndx == elf.shndx.bss) break :seg elf.ni.data;
                    if (shndx == elf.shndx.tbss) break :seg elf.ni.tls.unwrap().?;
                    // NOBITS sections other than `.bss` and `.tbss` are only emitted in `ET_REL`s.
                    unreachable;
                };

                try elf.ensureSegmentAligned(elf.getNode(segment_ni).segment, min_align);
            }
        }

        /// Asserts that `rela_shndx` is a `SHT_RELA` section and ensures that its node has enough
        /// unused space to hold `n` additional `ElfN.Rela` entries.
        fn relaEnsureAdditionalCapacity(rela_shndx: Index, elf: *Elf, n: usize) Error!void {
            const ni = rela_shndx.node(elf);
            const need_size: u64 = switch (elf.shdrPtr(rela_shndx)) {
                inline else => |shdr, class| need_size: {
                    assert(elf.targetLoad(&shdr.type) == .RELA);
                    const cur_size = elf.targetLoad(&shdr.size);
                    const ent_size = @sizeOf(class.ElfN().Rela);
                    assert(elf.targetLoad(&shdr.entsize) == ent_size);
                    const free_len: u32 = free_len: {
                        const opt_free_head = rela_shndx.ptr(elf).rela.free_head;
                        const free_head = opt_free_head.unwrap() orelse break :free_len 0;
                        const relas: []const class.ElfN().Rela = @ptrCast(@alignCast(
                            ni.slice(&elf.mf)[0..@intCast(cur_size)],
                        ));
                        const free_len = elf.targetLoad(&relas[@backingInt(free_head)].addend);
                        assert(free_len > 0);
                        break :free_len @intCast(free_len);
                    };
                    const need_additional = n -| free_len;
                    break :need_size cur_size + need_additional * ent_size;
                },
            };
            try ni.ensureMinimumSize(elf.base.comp.gpa, &elf.mf, need_size);
        }

        /// Asserts that `rela_shndx` is a `SHT_RELA` section and deletes the `ElfN.Rela` entry at
        /// the given `index` in it. The entry is added to the free-list for reuse later. Asserts
        /// that the relocation entry at `index` is not already free.
        fn relaDeleteOne(rela_shndx: Index, elf: *const Elf, index: RelaIndex) void {
            switch (elf.shdrPtr(rela_shndx)) {
                inline else => |shdr, class| {
                    assert(elf.targetLoad(&shdr.type) == .RELA);
                    assert(elf.targetLoad(&shdr.entsize) == @sizeOf(class.ElfN().Rela));
                    const relas: []class.ElfN().Rela = @ptrCast(@alignCast(
                        rela_shndx.node(elf).slice(&elf.mf)[0..@intCast(elf.targetLoad(&shdr.size))],
                    ));
                    const opt_free_head = rela_shndx.ptr(elf).rela.free_head;
                    const old_free_len: u32 = free_len: {
                        const free_head = opt_free_head.unwrap() orelse break :free_len 0;
                        const free_len = elf.targetLoad(&relas[@backingInt(free_head)].addend);
                        assert(free_len > 0);
                        break :free_len @intCast(free_len);
                    };
                    const none_reloc_type = MachineRelocType.none(elf).unwrap(elf);
                    {
                        const old_type = elf.targetLoad(&relas[@backingInt(index)].info).type;
                        assert(old_type != none_reloc_type); // bug: `index` is already in the free-list
                    }
                    relas[@backingInt(index)] = .{
                        .offset = @backingInt(opt_free_head), // next
                        .info = .{
                            .type = @intCast(none_reloc_type),
                            .sym = 0,
                        },
                        .addend = @intCast(old_free_len + 1), // list length
                    };
                    if (elf.targetEndian() != std.lang.Endian.native) {
                        std.mem.byteSwap(class.ElfN().Rela, &relas[@backingInt(index)]);
                    }
                },
            }
            rela_shndx.ptr(elf).rela.free_head = index.toOptional();
        }

        /// Asserts that `rela_shndx` is a `SHT_RELA` section and adds a new `ElfN.Rela` entry to it
        /// with the given field values. Returns the index of the populated entry. Asserts that
        /// capacity for this operation was already guaranteed using `relaEnsureAdditionalCapacity`.
        fn relaAddOneAssumeCapacity(rela_shndx: Index, elf: *const Elf, opts: struct {
            type: MachineRelocType,
            offset: u64,
            /// This is a raw `u32` because whether this is an index into `.symtab` (`Symbol.Index`)
            /// or an index into `.dynsym` is contextual.
            raw_sym_index: u32,
            addend: i64,
        }) RelaIndex {
            switch (elf.shdrPtr(rela_shndx)) {
                inline else => |shdr, class| {
                    assert(elf.targetLoad(&shdr.type) == .RELA);
                    const ent_size = @sizeOf(class.ElfN().Rela);
                    assert(elf.targetLoad(&shdr.entsize) == ent_size);
                    const new_index: RelaIndex = if (rela_shndx.ptr(elf).rela.free_head.unwrap()) |free_head| new_index: {
                        const relas: []class.ElfN().Rela = @ptrCast(@alignCast(
                            rela_shndx.node(elf).slice(&elf.mf)[0..@intCast(elf.targetLoad(&shdr.size))],
                        ));
                        const next: RelaIndex.Optional = @fromBackingInt(@intCast(elf.targetLoad(
                            &relas[@backingInt(free_head)].offset,
                        )));
                        rela_shndx.ptr(elf).rela.free_head = next;

                        const old_free_len: u32 = @intCast(
                            elf.targetLoad(&relas[@backingInt(free_head)].addend),
                        );
                        const new_free_len: u32 = if (next.unwrap()) |i| @intCast(
                            elf.targetLoad(&relas[@backingInt(i)].addend),
                        ) else 0;
                        assert(new_free_len == old_free_len - 1);

                        break :new_index free_head;
                    } else new_index: {
                        const old_size = elf.targetLoad(&shdr.size);
                        const new_size = old_size + ent_size;
                        elf.targetStore(&shdr.size, new_size);
                        break :new_index @fromBackingInt(@intCast(@divExact(old_size, ent_size)));
                    };
                    const relas: []class.ElfN().Rela = @ptrCast(@alignCast(
                        rela_shndx.node(elf).slice(&elf.mf)[0..@intCast(elf.targetLoad(&shdr.size))],
                    ));
                    relas[@backingInt(new_index)] = .{
                        .offset = @intCast(opts.offset),
                        .info = .{
                            .type = @intCast(opts.type.unwrap(elf)),
                            .sym = @intCast(opts.raw_sym_index),
                        },
                        .addend = @intCast(opts.addend),
                    };
                    if (elf.targetEndian() != std.lang.Endian.native) {
                        std.mem.byteSwap(class.ElfN().Rela, &relas[@backingInt(new_index)]);
                    }
                    return new_index;
                },
            }
        }

        /// Asserts that `rela_shndx` is a `SHT_RELA` section and updates the `info.sym` field of
        /// the `ElfN.Rela` entry at the given index. As with `relaAddOneAssumeCapacity`, the symbol
        /// index is a raw `u32`, because it may be an index into `.symtab` or an index into
        /// `.dynsym`. Asserts that `index` is not in the free-list (i.e. is not deleted).
        fn relaUpdateSym(rela_shndx: Index, elf: *const Elf, index: RelaIndex, raw_sym_index: u32) void {
            switch (elf.shdrPtr(rela_shndx)) {
                inline else => |shdr, class| {
                    assert(elf.targetLoad(&shdr.type) == .RELA);
                    assert(elf.targetLoad(&shdr.entsize) == @sizeOf(class.ElfN().Rela));
                    const relas: []class.ElfN().Rela = @ptrCast(@alignCast(
                        rela_shndx.node(elf).slice(&elf.mf)[0..@intCast(elf.targetLoad(&shdr.size))],
                    ));
                    const rela_info = elf.targetLoad(&relas[@backingInt(index)].info);
                    {
                        const none_reloc_type = MachineRelocType.none(elf).unwrap(elf);
                        assert(rela_info.type != none_reloc_type); // bug: `index` is in the free-list
                    }
                    elf.targetStore(&relas[@backingInt(index)].info, .{
                        .type = rela_info.type,
                        .sym = @intCast(raw_sym_index),
                    });
                },
            }
        }

        /// Asserts that `rela_shndx` is a `SHT_RELA` section and updates the `offset` field of the
        /// `ElfN.Rela` entry at the given index. Asserts that `index` is not in the free-list (i.e.
        /// it is not deleted).
        fn relaSetOffset(rela_shndx: Index, elf: *const Elf, index: RelaIndex, new_offset: u64) void {
            switch (elf.shdrPtr(rela_shndx)) {
                inline else => |shdr, class| {
                    assert(elf.targetLoad(&shdr.type) == .RELA);
                    assert(elf.targetLoad(&shdr.entsize) == @sizeOf(class.ElfN().Rela));
                    const relas: []class.ElfN().Rela = @ptrCast(@alignCast(
                        rela_shndx.node(elf).slice(&elf.mf)[0..@intCast(elf.targetLoad(&shdr.size))],
                    ));
                    {
                        const rela_info = elf.targetLoad(&relas[@backingInt(index)].info);
                        const none_reloc_type = MachineRelocType.none(elf).unwrap(elf);
                        assert(rela_info.type != none_reloc_type); // bug: `index` is in the free-list
                    }
                    elf.targetStore(&relas[@backingInt(index)].offset, @intCast(new_offset));
                },
            }
        }

        /// Asserts that `rela_shndx` is a `SHT_RELA` section and updates the `offset` field of the
        /// `ElfN.Rela` entry at the given index, by subtracting `old_base` and adding `new_base`.
        /// Asserts that `index` is not in the free-list (i.e. it is not deleted).
        fn relaAdjustOffset(rela_shndx: Index, elf: *const Elf, index: RelaIndex, old_base: u64, new_base: u64) void {
            switch (elf.shdrPtr(rela_shndx)) {
                inline else => |shdr, class| {
                    assert(elf.targetLoad(&shdr.type) == .RELA);
                    assert(elf.targetLoad(&shdr.entsize) == @sizeOf(class.ElfN().Rela));
                    const relas: []class.ElfN().Rela = @ptrCast(@alignCast(
                        rela_shndx.node(elf).slice(&elf.mf)[0..@intCast(elf.targetLoad(&shdr.size))],
                    ));
                    {
                        const rela_info = elf.targetLoad(&relas[@backingInt(index)].info);
                        const none_reloc_type = MachineRelocType.none(elf).unwrap(elf);
                        assert(rela_info.type != none_reloc_type); // bug: `index` is in the free-list
                    }
                    const old_offset = elf.targetLoad(&relas[@backingInt(index)].offset);
                    elf.targetStore(&relas[@backingInt(index)].offset, @intCast(
                        old_offset - old_base + new_base,
                    ));
                },
            }
        }

        /// Asserts that `rela_shndx` is a `SHT_RELA` section and updates the `addend` field of the
        /// `ElfN.Rela` entry at the given index. Asserts that `index` is not in the free-list (i.e.
        /// it is not deleted).
        fn relaSetAddend(rela_shndx: Index, elf: *const Elf, index: RelaIndex, new_addend: u64) void {
            switch (elf.shdrPtr(rela_shndx)) {
                inline else => |shdr, class| {
                    assert(elf.targetLoad(&shdr.type) == .RELA);
                    assert(elf.targetLoad(&shdr.entsize) == @sizeOf(class.ElfN().Rela));
                    const relas: []class.ElfN().Rela = @ptrCast(@alignCast(
                        rela_shndx.node(elf).slice(&elf.mf)[0..@intCast(elf.targetLoad(&shdr.size))],
                    ));
                    {
                        const rela_info = elf.targetLoad(&relas[@backingInt(index)].info);
                        const none_reloc_type = MachineRelocType.none(elf).unwrap(elf);
                        assert(rela_info.type != none_reloc_type); // bug: `index` is in the free-list
                    }
                    const unsigned: class.ElfN().Addr = @intCast(new_addend);
                    elf.targetStore(&relas[@backingInt(index)].addend, @bitCast(unsigned));
                },
            }
        }

        fn hasRuntimeLoadAddress(shndx: Index, elf: *const Elf) bool {
            return switch (elf.ehdrType()) {
                .REL => unreachable,
                .DYN => shndx != .UNDEF and
                    shndx != .ABS and
                    shndx != .COMMON and
                    shndx.flags(elf).ALLOC and
                    !shndx.flags(elf).TLS,
                .EXEC => false,
            };
        }
    };

    const Merge = struct {
        node: MappedFile.Node.Index,
        vaddr: u64,
        entry_map: std.array_hash_map.Custom(u32, void, void, true),
        free_list: std.ArrayList(u32),
        /// The head of a linked list of symbols in this merge section.
        first_symbol: Symbol.Id,
        /// The head of a linked list of relocations targeting this merge section.
        first_target_reloc: Reloc.Index,

        const Adapter = struct {
            elf: *const Elf,
            shndx: Section.Index,

            pub fn eql(
                adapter: Section.Merge.Adapter,
                lhs_key: Section.Merge.Key,
                rhs_key: Section.Merge.Key,
                rhs_index: usize,
            ) bool {
                const rhs_msi: Section.Merge.Index = @fromBackingInt(@intCast(rhs_index));
                return lhs_key == rhs_key and adapter.shndx == rhs_msi.shndx(adapter.elf);
            }

            pub fn hash(adapter: Section.Merge.Adapter, key: Section.Merge.Key) u32 {
                return @truncate(std.hash.Wyhash.hash(@backingInt(key), @ptrCast(&adapter.shndx)));
            }
        };

        const Key = bitpack struct(u4) {
            log2_entry_size: u3,
            kind: Section.Merge.Key.Kind,

            const Kind = enum(u1) { cst, str };

            const strtab: Key = .{ .log2_entry_size = 0, .kind = .str };

            fn get(entry_size: u64, kind: Section.Merge.Key.Kind) ?Section.Merge.Key {
                if (entry_size == 0) return null;
                const key: Section.Merge.Key = .{
                    .log2_entry_size = std.math.log2_int(
                        u8,
                        std.math.cast(u8, entry_size) orelse return null,
                    ),
                    .kind = kind,
                };
                return if (key.entrySize() == entry_size) key else null;
            }

            fn entrySize(key: Section.Merge.Key) u8 {
                return @as(u8, 1) << key.log2_entry_size;
            }
        };

        const Entry = enum(u32) {
            empty = 0,
            null = std.math.maxInt(u32),
            _,

            fn slice(mse: Section.Merge.Entry, msi: Section.Merge.Index, elf: *const Elf) []const u8 {
                const merge_key = msi.key(elf);
                const entry_size = merge_key.entrySize();
                const entry = msi.ptr(elf).node.sliceConst(&elf.mf)[@backingInt(mse)..];
                return switch (merge_key.kind) {
                    .cst => entry[0..entry_size],
                    .str => {
                        if (entry_size == 1) {
                            @branchHint(.likely);
                            return std.mem.sliceTo(entry, 0);
                        }
                        var end: u32 = 0;
                        while (true) : (end += entry_size)
                            if (std.mem.allEqual(u8, entry[end..][0..entry_size], 0))
                                return entry[0..end];
                    },
                };
            }

            fn Ref(comptime msi: Section.Merge.Index) type {
                return bitpack struct(u32) {
                    entry: Section.Merge.Entry,

                    const empty: @This() = .{ .entry = .empty };
                    const @"null": @This() = .{ .entry = .null };

                    fn fromString(entry: []const u8, elf: *Elf) Error!@This() {
                        return fromSlice(.@"1", entry, elf);
                    }
                    fn fromStringAssumeCapacity(entry: []const u8, elf: *Elf) @This() {
                        return fromSliceAssumeCapacity(.@"1", entry, elf);
                    }

                    fn fromSlice(need_align: Alignment, entry: []const u8, elf: *Elf) Error!@This() {
                        try msi.ensureAdditionalCapacity(need_align, entry.len, elf);
                        return fromSliceAssumeCapacity(need_align, entry, elf);
                    }
                    fn fromSliceAssumeCapacity(
                        need_align: Alignment,
                        entry: []const u8,
                        elf: *Elf,
                    ) @This() {
                        return .{ .entry = msi.getOrPutEntryAssumeCapacity(need_align, entry, elf) };
                    }

                    fn slice(mse_ref: @This(), elf: *const Elf) []const u8 {
                        return mse_ref.entry.slice(msi, elf);
                    }
                };
            }

            const Adapter = struct {
                key: Section.Merge.Key,
                slice: []const u8,

                pub fn eql(
                    adapter: Section.Merge.Entry.Adapter,
                    lhs_key: []const u8,
                    rhs_key: u32,
                    rhs_index: usize,
                ) bool {
                    _ = rhs_index;
                    return std.mem.startsWith(u8, adapter.slice[rhs_key..], lhs_key) and
                        switch (adapter.key.kind) {
                            .cst => true,
                            .str => std.mem.allEqual(
                                u8,
                                adapter.slice[rhs_key + lhs_key.len ..][0..adapter.key.entrySize()],
                                0,
                            ),
                        };
                }

                pub fn hash(_: Section.Merge.Entry.Adapter, key: []const u8) u32 {
                    return std.array_hash_map.hashString(key);
                }
            };
        };

        const Index = enum(u32) {
            shstrtab,
            strtab,
            dynstr,
            _,

            fn key(msi: Section.Merge.Index, elf: *const Elf) Section.Merge.Key {
                return elf.merge_sections.keys()[@backingInt(msi)];
            }

            pub fn ptr(msi: Section.Merge.Index, elf: *const Elf) *Section.Merge {
                return &elf.merge_sections.values()[@backingInt(msi)];
            }

            fn shndx(msi: Section.Merge.Index, elf: *const Elf) Section.Index {
                return elf.getNodeShndx(msi.ptr(elf).node);
            }

            pub fn ensureAdditionalCapacity(
                msi: Section.Merge.Index,
                need_align: Alignment,
                entry_len: usize,
                elf: *Elf,
            ) Error!void {
                const gpa = elf.base.comp.gpa;
                const merge_key = msi.key(elf);
                const merge = msi.ptr(elf);
                try merge.entry_map.ensureUnusedCapacity(gpa, 1);
                try merge.free_list.ensureUnusedCapacity(gpa, 1);
                try merge.node.ensureMinimumSize(gpa, &elf.mf, merge.free_list.items[0] +
                    need_align.toByteUnits() - 1 + entry_len + switch (merge_key.kind) {
                    .cst => 0,
                    .str => merge_key.entrySize(),
                });
                try elf.mf.updates.ensureUnusedCapacity(gpa, 1);
            }

            pub fn getOrPutEntryAssumeCapacity(
                msi: Section.Merge.Index,
                need_align: Alignment,
                entry: []const u8,
                elf: *Elf,
            ) Section.Merge.Entry {
                const merge_key = msi.key(elf);
                const merge = msi.ptr(elf);
                const entry_size = merge_key.entrySize();
                switch (merge_key.kind) {
                    .cst => assert(entry.len == entry_size),
                    .str => {
                        var char_it = std.mem.window(u8, entry, entry_size, entry_size);
                        while (char_it.next()) |char| {
                            assert(char.len == entry_size);
                            assert(!std.mem.allEqual(u8, char[0..entry_size], 0));
                        }
                    },
                }

                const entry_gop = merge.entry_map.getOrPutAssumeCapacityAdapted(
                    entry,
                    Section.Merge.Entry.Adapter{
                        .key = merge_key,
                        .slice = merge.node.sliceConst(&elf.mf),
                    },
                );
                if (entry_gop.found_existing and need_align.check(entry_gop.key_ptr.*))
                    return @fromBackingInt(entry_gop.key_ptr.*);
                errdefer _ = merge.entry_map.pop().?;

                const old_end = merge.free_list.items[0];
                var free_index = merge.free_list.items.len;
                while (true) {
                    free_index -= 1;
                    const free_offset = merge.free_list.items[free_index];
                    const offset: u32 = @intCast(need_align.forward(free_offset));
                    const free_offset_is_free = offset - free_offset > 0;
                    const next_offset: u32 = @intCast(offset + entry.len + switch (merge_key.kind) {
                        .cst => 0,
                        .str => entry_size,
                    });
                    const slice = merge.node.slice(&elf.mf);
                    switch (free_index) {
                        0 => {
                            merge.node.resizedAssumeCapacity(&elf.mf);
                            @memset(slice[free_offset..offset], 0);
                        },
                        else => if (offset >= old_end or !std.mem.allEqual(u8, switch (merge_key.kind) {
                            .cst => slice[offset..][0..entry_size],
                            .str => slice[offset - entry_size ..][0 .. entry_size * 2],
                        }, 0)) {
                            if (!free_offset_is_free) _ = merge.free_list.swapRemove(free_index);
                            continue;
                        },
                    }

                    entry_gop.key_ptr.* = offset;
                    @memcpy(slice[offset..][0..entry.len], entry);
                    switch (merge_key.kind) {
                        .cst => {},
                        .str => @memset(slice[offset + entry.len ..][0..entry_size], 0),
                    }

                    const next_offset_is_free = next_offset >= old_end or
                        std.mem.allEqual(u8, slice[next_offset..][0..entry_size], 0);
                    if (next_offset_is_free) {
                        merge.free_list.items[free_index] = next_offset;
                        if (free_offset_is_free) merge.free_list.appendAssumeCapacity(free_offset);
                    } else if (!free_offset_is_free) _ = merge.free_list.swapRemove(free_index);

                    return @fromBackingInt(offset);
                }
            }
        };

        fn deinit(merge: *Section.Merge, gpa: std.mem.Allocator) void {
            merge.entry_map.deinit(gpa);
            merge.free_list.deinit(gpa);
            merge.* = undefined;
        }

        fn getOrCreateAssumeCapacity(
            shndx: Section.Index,
            merge_key: Section.Merge.Key,
            need_align: Alignment,
            elf: *Elf,
        ) Error!Section.Merge.Index {
            const gpa = elf.base.comp.gpa;
            const entry_size = merge_key.entrySize();

            const merge_gop = elf.merge_sections.getOrPutAssumeCapacityAdapted(
                merge_key,
                Section.Merge.Adapter{ .elf = elf, .shndx = shndx },
            );
            const msi: Section.Merge.Index = @fromBackingInt(@intCast(merge_gop.index));
            if (merge_gop.found_existing) {
                const merge_ni = merge_gop.value_ptr.node;
                if (need_align.compare(.gt, merge_ni.alignment(&elf.mf)))
                    try merge_ni.realign(gpa, &elf.mf, need_align);
                return msi;
            }
            errdefer _ = elf.merge_sections.pop().?;

            merge_gop.key_ptr.* = merge_key;
            merge_gop.value_ptr.* = .{
                .node = undefined,
                // The section vaddr is initially 0, because the symbol
                // addresses are zero-based. This will eventually be updated
                // by `flushMoved`.
                .vaddr = 0,
                .entry_map = .empty,
                .free_list = .empty,
                .first_symbol = .null,
                .first_target_reloc = .none,
            };
            errdefer merge_gop.value_ptr.deinit(gpa);
            try merge_gop.value_ptr.entry_map.ensureUnusedCapacity(gpa, 1);
            try merge_gop.value_ptr.free_list.ensureUnusedCapacity(gpa, 1);

            merge_gop.value_ptr.node = elf.addNodeAssumeCapacity(
                try shndx.node(elf).addFloatingChild(gpa, &elf.mf, .{
                    .size = need_align.forward(entry_size),
                    .alignment = need_align,
                    .moved = true,
                }),
                .{ .merge_section = msi },
            );
            errdefer comptime unreachable;

            const slice = merge_gop.value_ptr.node.slice(&elf.mf);
            @memset(slice[0..entry_size], 0);
            const entry_gop = merge_gop.value_ptr.entry_map.getOrPutAssumeCapacityAdapted(
                slice[0..switch (merge_key.kind) {
                    .cst => entry_size,
                    .str => 0,
                }],
                Section.Merge.Entry.Adapter{ .key = merge_key, .slice = slice },
            );
            assert(!entry_gop.found_existing);
            entry_gop.key_ptr.* = 0;
            merge_gop.value_ptr.free_list.appendAssumeCapacity(entry_size);
            return msi;
        }
    };
};

/// nav, uav, or lazy symbol
const Zav = struct {
    /// The head of a linked list of symbols in this zav. This first symbol is a local symbol
    /// representing this zav.
    first_symbol: Symbol.Id,
    /// The start index of the contiguous sequence of relocations in this zav.
    first_reloc: Reloc.Index,

    /// The local symbol representing this zav.
    fn symbol(zav: *const Zav) Symbol.LocalIndex {
        return zav.first_symbol.unwrap().local;
    }

    fn node(zav: *const Zav, elf: *const Elf) MappedFile.Node.Index {
        return zav.symbol().index().ptr(elf).node.unwrap().?;
    }

    const Range = struct {
        node: MappedFile.Node.Index,
        first_target_reloc: Reloc.Index,
        end_first_target_reloc: Reloc.Index,

        const Key = enum { compile_unit_ranges };

        const Adapter = struct {
            elf: *const Elf,
            key: Key,

            pub fn eql(
                adapter: Zav.Range.Adapter,
                lhs_key: Section.Index,
                rhs_key: void,
                rhs_index: usize,
            ) bool {
                rhs_key;
                return lhs_key == adapter.elf.getNodeShndx(
                    adapter.elf.zav_ranges.getPtrConst(adapter.key).values()[rhs_index].node,
                );
            }

            pub fn hash(_: Zav.Range.Adapter, key: Section.Index) u32 {
                return std.hash.int(@backingInt(key));
            }
        };

        fn Index(comptime key: Key) type {
            return enum(u32) {
                _,

                fn ptr(zri: @This(), elf: *const Elf) *Range {
                    return &elf.zav_ranges.getPtrConst(key).values()[@backingInt(zri)];
                }

                fn shndx(zri: @This(), elf: *const Elf) Section.Index {
                    return elf.getNodeShndx(zri.ptr(elf).node);
                }
            };
        }

        fn getOrCreate(
            elf: *Elf,
            ni: MappedFile.Node.Index,
            key: Key,
            need_align: Alignment,
        ) Error!MappedFile.Node.Index {
            const debug_rnglists_ni =
                elf.dwarf.debug_rnglists.compile_unit_ni.unwrap() orelse return ni;
            const gpa = elf.base.comp.gpa;
            const alignment = elf.mf.flags.block_size.max(need_align);
            var parent_ni = ni;
            const shndx = while (true) {
                switch (elf.getNode(parent_ni)) {
                    else => unreachable,
                    .well_known_section, .custom_section => |shndx| break shndx,
                    .compile_unit_range => if (alignment.compare(.gt, parent_ni.alignment(&elf.mf)))
                        try parent_ni.realign(gpa, &elf.mf, alignment),
                }
                parent_ni = parent_ni.parent(&elf.mf).unwrap().?;
            };
            const range_gop = try elf.zav_ranges.getPtr(key).getOrPutAdapted(
                gpa,
                shndx,
                Zav.Range.Adapter{ .elf = elf, .key = key },
            );
            if (range_gop.found_existing) {
                const range_ni = range_gop.value_ptr.node;
                assert(range_ni.parent(&elf.mf).unwrap().? == ni);
                if (alignment.compare(.gt, range_ni.alignment(&elf.mf)))
                    try range_ni.realign(gpa, &elf.mf, alignment);
                return range_ni;
            }
            errdefer _ = elf.zav_ranges.getPtr(key).pop().?;
            const range_ni = elf.addNodeAssumeCapacity(try ni.addFloatingChild(gpa, &elf.mf, .{
                .alignment = alignment,
            }), switch (key) {
                .compile_unit_ranges => .{
                    .compile_unit_range = @fromBackingInt(@intCast(range_gop.index)),
                },
            });
            const range_end_ni = elf.addNodeAssumeCapacity(
                try range_ni.addOnlyFooterChild(gpa, &elf.mf, .{}),
                .zav_range_end,
            );
            range_gop.key_ptr.* = {};
            range_gop.value_ptr.* = .{
                .node = range_ni,
                .first_target_reloc = .none,
                .end_first_target_reloc = .none,
            };
            {
                try debug_rnglists_ni.nextMoved(gpa, &elf.mf);
                var dr_nw: MappedFile.Node.Writer = undefined;
                debug_rnglists_ni.writer(gpa, &elf.mf, &dr_nw);
                defer dr_nw.deinit();
                const first_ri = elf.relocs.items.len;
                elf.dwarf.genDebugRnglistsCompileUnitRange(
                    &dr_nw,
                    range_ni,
                    range_end_ni,
                ) catch |err| switch (err) {
                    else => |e| return e,
                    error.WriteFailed => return dr_nw.err.?,
                };
                try elf.debug_rnglists_compile_unit_relocs
                    .ensureUnusedCapacity(gpa, elf.relocs.items.len - first_ri);
                for (first_ri..elf.relocs.items.len) |ri| elf.debug_rnglists_compile_unit_relocs
                    .appendAssumeCapacity(@fromBackingInt(@intCast(ri)));
            }
            return range_ni;
        }
    };
};

const DebugConst = struct {
    debug_info_first_target_reloc: Reloc.Index,
    debug_info_first_reloc: Reloc.Index,

    fn ptr(cpi: link.ConstPool.Index, elf: *const Elf) *DebugConst {
        return elf.debug_consts.getPtr(cpi).?;
    }
};
const DebugGlobal = struct {
    debug_info_first_target_reloc: Reloc.Index,
    debug_info_first_reloc: Reloc.Index,

    fn ptr(gi: Dwarf.Global.Index, elf: *const Elf) *DebugGlobal {
        return &elf.debug_globals.items[@backingInt(gi)];
    }
};
const DebugFunc = struct {
    fde: union {
        eh_frame: struct {
            first_target_reloc: Reloc.Index,
            first_reloc: Reloc.Index,
        },
        debug_frame: struct {
            first_reloc: Reloc.Index,
        },
    },
    debug_info_first_reloc: Reloc.Index,
    debug_line_first_reloc: Reloc.Index,

    fn ptr(fi: Dwarf.Func.Index, elf: *const Elf) *DebugFunc {
        return &elf.debug_funcs.items[@backingInt(fi)];
    }
};
const DebugDecl = struct {
    debug_info_first_reloc: Reloc.Index,

    fn ptr(di: Dwarf.Decl.Index, elf: *const Elf) *DebugDecl {
        return elf.debug_decls.getPtr(di).?;
    }
};

const MachineRelocType = union {
    AARCH64: std.elf.R_AARCH64,
    LARCH: std.elf.R_LARCH,
    PPC64: std.elf.R_PPC64,
    RISCV: std.elf.R_RISCV,
    SPARC: std.elf.R_SPARC,
    X86_64: std.elf.R_X86_64,

    const Format = struct {
        rt: MachineRelocType,
        elf: *const Elf,

        pub fn format(f: Format, w: *Io.Writer) Io.Writer.Error!void {
            switch (f.elf.ehdrMachine()) {
                .AARCH64 => try w.print("R_AARCH64_{t}", .{f.rt.AARCH64}),
                .LOONGARCH => try w.print("R_LARCH_{t}", .{f.rt.LARCH}),
                .PPC64 => try w.print("R_PPC64_{t}", .{f.rt.PPC64}),
                .RISCV => try w.print("R_RISCV_{t}", .{f.rt.RISCV}),
                .SPARCV9 => try w.print("R_SPARC_{t}", .{f.rt.SPARC}),
                .X86_64 => try w.print("R_X86_64_{t}", .{f.rt.X86_64}),
            }
        }
    };

    fn fmt(rt: MachineRelocType, elf: *const Elf) Format {
        return .{ .rt = rt, .elf = elf };
    }

    fn none(elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = .NONE },
            .LOONGARCH => .{ .LARCH = .NONE },
            .PPC64 => .{ .PPC64 = .NONE },
            .RISCV => .{ .RISCV = .NONE },
            .SPARCV9 => .{ .SPARC = .NONE },
            .X86_64 => .{ .X86_64 = .NONE },
        };
    }
    fn copy(elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = .COPY },
            .LOONGARCH => .{ .LARCH = .COPY },
            .PPC64 => .{ .PPC64 = .COPY },
            .RISCV => .{ .RISCV = .COPY },
            .SPARCV9 => .{ .SPARC = .COPY },
            .X86_64 => .{ .X86_64 = .COPY },
        };
    }
    fn relative(elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = .RELATIVE },
            .LOONGARCH => .{ .LARCH = .RELATIVE },
            .PPC64 => .{ .PPC64 = .RELATIVE },
            .RISCV => .{ .RISCV = .RELATIVE },
            .SPARCV9 => .{ .SPARC = .RELATIVE },
            .X86_64 => .{ .X86_64 = .RELATIVE },
        };
    }
    fn jumpSlot(elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = .JUMP_SLOT },
            .LOONGARCH => .{ .LARCH = .JUMP_SLOT },
            .PPC64 => .{ .PPC64 = .JMP_SLOT },
            .RISCV => .{ .RISCV = .JUMP_SLOT },
            .SPARCV9 => .{ .SPARC = .JMP_SLOT },
            .X86_64 => .{ .X86_64 = .JUMP_SLOT },
        };
    }
    fn globDat(elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = .GLOB_DAT },
            .LOONGARCH => .{ .LARCH = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .@"32",
                .@"64" => .@"64",
            } },
            .PPC64 => .{ .PPC64 = .GLOB_DAT },
            .RISCV => .{ .RISCV = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .@"32",
                .@"64" => .@"64",
            } },
            .SPARCV9 => .{ .SPARC = .GLOB_DAT },
            .X86_64 => .{ .X86_64 = .GLOB_DAT },
        };
    }
    fn dtpMod(elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .P32_TLS_DTPMOD,
                .@"64" => .TLS_DTPMOD,
            } },
            .LOONGARCH => .{ .LARCH = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .TLS_DTPMOD32,
                .@"64" => .TLS_DTPMOD64,
            } },
            .PPC64 => .{ .PPC64 = .DTPMOD64 },
            .RISCV => .{ .RISCV = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .TLS_DTPMOD32,
                .@"64" => .TLS_DTPMOD64,
            } },
            .SPARCV9 => .{ .SPARC = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .TLS_DTPMOD32,
                .@"64" => .TLS_DTPMOD64,
            } },
            .X86_64 => .{ .X86_64 = .DTPMOD64 },
        };
    }
    fn dtpOff(elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .P32_TLS_DTPREL,
                .@"64" => .TLS_DTPREL,
            } },
            .LOONGARCH => .{ .LARCH = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .TLS_DTPREL32,
                .@"64" => .TLS_DTPREL64,
            } },
            .PPC64 => .{ .PPC64 = .DTPREL64 },
            .RISCV => .{ .RISCV = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .TLS_DTPREL32,
                .@"64" => .TLS_DTPREL64,
            } },
            .SPARCV9 => .{ .SPARC = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .TLS_DTPOFF32,
                .@"64" => .TLS_DTPOFF64,
            } },
            .X86_64 => .{ .X86_64 = .DTPOFF64 },
        };
    }
    fn tpOff(elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .P32_TLS_TPREL,
                .@"64" => .TLS_TPREL,
            } },
            .LOONGARCH => .{ .LARCH = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .TLS_TPREL32,
                .@"64" => .TLS_TPREL64,
            } },
            .PPC64 => .{ .PPC64 = .TPREL64 },
            .RISCV => .{ .RISCV = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .TLS_TPREL32,
                .@"64" => .TLS_TPREL64,
            } },
            .SPARCV9 => .{ .SPARC = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .TLS_TPOFF32,
                .@"64" => .TLS_TPOFF64,
            } },
            .X86_64 => .{ .X86_64 = .TPOFF64 },
        };
    }
    pub fn absAddr(elf: *const Elf) MachineRelocType {
        return switch (elf.identClass()) {
            .NONE, _ => unreachable,
            .@"32" => .abs32(elf),
            .@"64" => .abs64(elf),
        };
    }
    pub fn abs32(elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = .P32_ABS32 },
            .LOONGARCH => .{ .LARCH = .@"32" },
            .PPC64 => .{ .PPC64 = .ADDR32 },
            .RISCV => .{ .RISCV = .@"32" },
            .SPARCV9 => .{ .SPARC = .@"32" },
            .X86_64 => .{ .X86_64 = .@"32" },
        };
    }
    pub fn abs64(elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = .ABS64 },
            .LOONGARCH => .{ .LARCH = .@"64" },
            .PPC64 => .{ .PPC64 = .ADDR64 },
            .RISCV => .{ .RISCV = .@"64" },
            .SPARCV9 => .{ .SPARC = .@"64" },
            .X86_64 => .{ .X86_64 = .@"64" },
        };
    }
    pub fn rel32(elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = .PREL32 },
            .LOONGARCH => .{ .LARCH = .@"32_PCREL" },
            .PPC64 => .{ .PPC64 = .REL32 },
            .RISCV => .{ .RISCV = .@"32_PCREL" },
            .SPARCV9 => .{ .SPARC = .DISP32 },
            .X86_64 => .{ .X86_64 = .PC32 },
        };
    }
    pub fn rel64(elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = .PREL64 },
            .LOONGARCH => unreachable,
            .PPC64 => .{ .PPC64 = .REL64 },
            .RISCV => unreachable,
            .SPARCV9 => .{ .SPARC = .DISP64 },
            .X86_64 => .{ .X86_64 = .PC64 },
        };
    }
    fn size32(elf: *const Elf) ?MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64,
            .LOONGARCH,
            .PPC64,
            .RISCV,
            => null,

            .SPARCV9 => .{ .SPARC = .SIZE32 },
            .X86_64 => .{ .X86_64 = .SIZE32 },
        };
    }
    fn size64(elf: *const Elf) ?MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64,
            .LOONGARCH,
            .PPC64,
            .RISCV,
            => null,

            .SPARCV9 => .{ .SPARC = .SIZE64 },
            .X86_64 => .{ .X86_64 = .SIZE64 },
        };
    }

    fn wrap(int: u32, elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = @fromBackingInt(int) },
            .LOONGARCH => .{ .LARCH = @fromBackingInt(int) },
            .PPC64 => .{ .PPC64 = @fromBackingInt(int) },
            .RISCV => .{ .RISCV = @fromBackingInt(int) },
            .SPARCV9 => .{ .SPARC = @fromBackingInt(int) },
            .X86_64 => .{ .X86_64 = @fromBackingInt(int) },
        };
    }
    fn unwrap(rt: MachineRelocType, elf: *const Elf) u32 {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => @backingInt(rt.AARCH64),
            .LOONGARCH => @backingInt(rt.LARCH),
            .PPC64 => @backingInt(rt.PPC64),
            .RISCV => @backingInt(rt.RISCV),
            .SPARCV9 => @backingInt(rt.SPARC),
            .X86_64 => @backingInt(rt.X86_64),
        };
    }
};

/// A relocation with a fixed addend targeting either:
/// * a symbol
/// * a section
/// * a node (within a section) representing a relocation against the section symbol containing the
///   node with a variable addend that depends on the node's location
const Reloc = struct {
    /// The node containing this relocation. Possible values are:
    /// * An input section
    /// * A section
    /// * A NAV, UAV, or lazy code/data
    node: MappedFile.Node.Index,
    /// The offset of the relocation inside of `node`.
    offset: u64,
    /// The target of the relocation.
    ///
    /// Precise meaning depends on `bits.@"type"`.
    target_payload: Reloc.Target.Payload,
    /// A signed constant used to compute the relocated value.
    ///
    /// Precise meaning depends on `bits.@"type"`.
    addend: Reloc.Addend,
    bits: bitpack struct(u32) {
        deleted: bool,
        target_tag: Reloc.Target.Tag,
        /// Specifies how to apply the relocation.
        ///
        /// When emitting a relocatable, this field is `.none`.
        type: Reloc.Type,

        result: enum(u3) {
            ok,
            overflowed,
            misaligned,
            illegal_dynamic_type,
            illegal_dynamic_section,
        },

        relaxation: Relaxation,

        _: u7 = 0,
    },
    /// Forms a linked list of all relocations with the same `target`. This list exists so that all
    /// relocations targeting a particular symbol can be re-applied if that symbol moves.
    /// Doubly-linked so that relocations can be removed.
    next: Reloc.Index,
    /// Back-reference in a doubly-linked list---see `next`.
    prev: Reloc.Index,
    /// If this relocation has a corresponding output relocation, this is its index within the
    /// appropriate SHT_RELA section (see `relaSection`). If there is no output relocation
    /// corresponding to this relocation, this is `.none`.
    ///
    /// If we are producing a relocatable, this field is always populated, because all relocations
    /// are emitted as output relocations.
    ///
    /// If we are producing a DSO, this field is populated if this relocation requires a runtime
    /// relocation entry. The entry will be removed if we discover a definition which allows us to
    /// statically resolve the relocation.
    rela_index: Section.RelaIndex.Optional,

    const Target = union(enum(u2)) {
        symbol: Symbol.Id,
        section: Section.Index,
        node: MappedFile.Node.Index,

        const @"null": Reloc.Target = .{ .symbol = .null };

        const Tag = @typeInfo(Reloc.Target).@"union".tag_type.?;
        const Payload = Payload: {
            const info = @typeInfo(Reloc.Target).@"union";
            break :Payload @Union(.auto, null, info.field_names, info.field_types, &@splat(.{}));
        };

        fn hasMoved(reloc_target: Reloc.Target, elf: *const Elf) bool {
            return switch (reloc_target) {
                .symbol => |sym_id| sym_id.hasMoved(elf),
                .section => |shndx| if (shndx.ptr(elf).node.unwrap()) |node|
                    node.hasMoved(&elf.mf)
                else
                    false,
                .node => |ni| ni.hasMoved(&elf.mf),
            };
        }

        fn getOrCreateSymbol(reloc_target: Reloc.Target, elf: *Elf) Error!Symbol.Id {
            const shndx = switch (reloc_target) {
                .symbol => |sym_id| return sym_id,
                .section => |shndx| shndx,
                .node => |ni| elf.getNodeShndx(ni),
            };
            return shndx.getOrCreateSymbol(elf);
        }

        fn classifyValue(reloc_target: Reloc.Target, elf: *const Elf) Symbol.ValueClass {
            const shndx = switch (reloc_target) {
                .symbol => |sym_id| return sym_id.classifyValue(elf),
                .section => |shndx| shndx,
                .node => |ni| elf.getNodeShndx(ni),
            };
            if (shndx.hasRuntimeLoadAddress(elf)) {
                // This symbol's value is a virtual address relative to a runtime-known load
                // address.
                return .static_relative;
            }
            return .static;
        }

        fn value(reloc_target: Reloc.Target, elf: *const Elf) u64 {
            return switch (reloc_target) {
                .symbol => |sym_id| sym_id.value(elf),
                .section => |shndx| shndx.vaddr(elf),
                .node => |ni| elf.getNodeVAddr(ni),
            };
        }

        fn pltEntry(reloc_target: Reloc.Target, elf: *const Elf) ?PltEntry {
            return switch (reloc_target) {
                .symbol => |sym_id| switch (sym_id.unwrap()) {
                    .local => null,
                    .global => |gsi| gsi.pltEntry(elf),
                },
                .section, .node => null, // uses a local section symbol
            };
        }

        fn firstReloc(reloc_target: Reloc.Target, elf: *Elf) *Reloc.Index {
            return switch (reloc_target) {
                .symbol => |sym_id| &sym_id.index(elf).ptr(elf).first_target_reloc,
                .section => |shndx| elf.section_first_target_reloc.getPtr(shndx).?,
                .node => |ni| switch (elf.getNode(ni)) {
                    else => unreachable,
                    inline .input_section, .merge_section => |si| &si.ptr(elf).first_target_reloc,
                    inline .compile_unit_range => |zri| &zri.ptr(elf).first_target_reloc,
                    .zav_range_end => switch (elf.getNode(ni.parent(&elf.mf).unwrap().?)) {
                        else => unreachable,
                        inline .compile_unit_range => |zri| &zri.ptr(elf).end_first_target_reloc,
                    },
                    .debug_abbrev => &elf.debug_abbrev_first_target_reloc,
                    .debug_addr => &elf.debug_addr_first_target_reloc,
                    .eh_frame_fde => |fi| &DebugFunc.ptr(fi, elf).fde.eh_frame.first_target_reloc,
                    .debug_frame_cie => &elf.debug_frame_cie_first_target_reloc,
                    .debug_info_const => |cpi| &DebugConst.ptr(cpi, elf).debug_info_first_target_reloc,
                    .debug_info_global => |gi| &DebugGlobal.ptr(gi, elf).debug_info_first_target_reloc,
                    .debug_line_header => &elf.debug_line_header_first_target_reloc,
                    .debug_rnglists_header => &elf.debug_rnglists_header_first_target_reloc,
                    .debug_str_offsets => &elf.debug_str_offsets_first_target_reloc,
                },
            };
        }
    };

    const Addend = bitpack union(u64) {
        signed: i64,
        unsigned: u64,
        /// Only valid for `Type.special(.sparc_olo10)`.
        sparc_olo10: bitpack struct {
            /// The first addend from `r_addend`.
            a: u10,
            /// The second addend from the upper `r_info` type bits.
            o: i24,
            unused: u30 = 0,
        },
    };

    /// Instead of using the ELF relocation enums, we have our own internal representation for
    /// relocation types. This representation is more compact (requiring only 16 bits), and allows
    /// sharing a lot of relocation handling between multiple relocs and target architectures.
    ///
    /// A relocation type can be "simple" or "special".
    ///
    /// "Simple" relocations are designed to cover the majority of cases. They can represent most
    /// relocations which either write 8-bit, 16-bit, 32-bit, or 64-bit integers, or which write one
    /// contiguous bit-field within such an integer (e.g. an instruction operand). For more details,
    /// see `Reloc.Type.Simple`.
    ///
    /// "Special" relocations handle anything which does not fit into the above category, such as
    /// relocations which write multiple sequences of bits or which need to do unusual arithmetic on
    /// a symbol value. The representation is simply a big enum containing all of these exceptional
    /// cases---see `Reloc.Type.Special`. This representation is in use when
    /// `Reloc.Type.target == .special`.
    const Type = bitpack struct(u18) {
        const none: Reloc.Type = .{ .target = .special, .action = .{ .special = .none } };

        /// Helper function for constructing a "simple" relocation type. This mainly exists to
        /// improve readability in the relocation lowering logic in `addRelocAssumeCapacity`.
        fn simple(type_target: Reloc.Type.Target, action: Reloc.Type.Simple) Reloc.Type {
            assert(type_target != .special);
            return .{ .target = type_target, .action = .{ .simple = action } };
        }

        /// Helper function for constructing a "special" relocation type. This mainly exists to
        /// improve readability in the relocation lowering logic in `addRelocAssumeCapacity`.
        fn special(s: Reloc.Type.Special) Reloc.Type {
            return .{ .target = .special, .action = .{ .special = s } };
        }

        /// See doc comment on `Reloc.Type.Target`.
        target: Reloc.Type.Target,
        /// If `target == .special`, the `special` field is used.
        ///
        /// Otherwise, the `.simple` field is used.
        action: bitpack union {
            simple: Reloc.Type.Simple,
            special: Reloc.Type.Special,
        },

        /// If a relocation is "special", indicates that using the value `.@"special"`.
        ///
        /// Otherwise (for "simple" relocations), `Reloc.Type.Target` indicates the first step in
        /// computing the relocation---whether we care about the target symbol's absolute address,
        /// its PC-relative address, its PLT entry, etc.
        const Target = enum(u5) {
            /// This is a "special" relocation whose specific type is in the `action.special` field.
            special,

            /// Absolute value of the target symbol.
            abs,
            /// Offset from the relocation itself to the target symbol ("PC-relative").
            rel,

            /// Address of the target symbol's PLT entry.
            ///
            /// If the target symbol does not have a PLT entry, equivalent to `.abs`.
            pltabs,
            /// Offset from the relocation itself to the target symbol's PLT entry ("PC-relative").
            ///
            /// If the target symbol does not have a PLT entry, equivalent to `.rel`.
            pltrel,

            /// Offset of the target TLS symbol from the base of this DSO's own TLS region.
            dtpoff,
            /// Offset of the target TLS symbol from the raw thread pointer.
            tpoff,

            /// Size of the target symbol.
            size,

            /// Address of the GOT entry with key `.{ .symbol = target_symbol }`.
            gotabs_symbol,
            /// Offset from the relocation to the GOT entry with key `.{ .symbol = target_symbol }`.
            gotrel_symbol,
            /// Offset from the GOT base to the GOT entry with key `.{ .symbol = target_symbol }`.
            gotoff_symbol,

            /// Address of the GOT entry with key `.{ .tpoff = target_symbol }`.
            gotabs_tpoff,
            /// Offset from the relocation to the GOT entry with key `.{ .tpoff = target_symbol }`.
            gotrel_tpoff,
            /// Offset from the GOT base to the GOT entry with key `.{ .tpoff = target_symbol }`.
            gotoff_tpoff,

            /// Address of the GOT entry with key `.{ .tlsgd0 = target_symbol }`.
            gotabs_tlsgd,
            /// Offset from the relocation to the GOT entry with key `.{ .tlsgd0 = target_symbol }`.
            gotrel_tlsgd,
            /// Offset from the GOT base to the GOT entry with key `.{ .tlsgd0 = target_symbol }`.
            gotoff_tlsgd,
        };

        /// For a "simple" relocation, after the initial value is computed according to
        /// `Reloc.Type.Target`, a `Reloc.Type.Simple` value communicates how to shift, truncate,
        /// and store that value into memory.
        const Simple = bitpack struct(u13) {
            /// The field being written to, represented as a sequence of bits in a backing integer
            /// of 8, 16, 32, or 64 bits.
            ///
            /// The `.@"8"`, `.@"16"`, `.@"32"`, and `.@"64"` fields simply write to all bits of the
            /// backing integer; i.e. the existing value is entirely overwritten.
            ///
            /// Other fields are named like "B[H:L]", where "B" is the backing integer type, and
            /// "H" and "L" are the indices of the highest and lowest bits in the bit field (in
            /// other words, an inclusive bit range). This notation was chosen because it seems to
            /// be one of the more common ways that bit relocations are written in ABIs.
            ///
            /// e.g. 8[6:3] writes the relocated value to this 4-bit field in an 8-bit integer:
            ///
            ///        MSB ___ ### ### ### ### ___ ___ ___ LSB
            ///             7   6   5   4   3   2   1   0
            ///                       bit index
            ///
            /// This enum is not intended to be able to represent every possible bit field in the
            /// backing integer types. Instead, to keep `Reloc.Type` compact, fields are added to
            /// this enum only as needed. If the enum ever becomes full, some lesser-used tags can
            /// have their handling moved into `Reloc.Type.Special` to free up space.
            dest: enum(u6) {
                @"8",
                @"16",
                @"32",
                @"64",

                @"32[4:0]",
                @"32[5:0]",
                @"32[6:0]",
                @"32[9:0]",
                @"32[10:0]",
                @"32[11:0]",
                @"32[12:0]",
                @"32[18:0]",
                @"32[21:0]",
                @"32[21:10]",
                @"32[24:5]",
                @"32[25:10]",
                @"32[29:0]",

                /// Returns `true` iff `dest` writes a full address for the target.
                ///
                /// i.e. checks for `.@"32"` on 32-bit targets; for `.@"64"` on 64-bit targets.
                fn isAddr(dest: @This(), elf: *const Elf) bool {
                    return switch (elf.identClass()) {
                        .NONE, _ => unreachable,
                        .@"32" => dest == .@"32",
                        .@"64" => dest == .@"64",
                    };
                }
            },

            /// After the relocation value is shifted (see `shift`), it is truncated to the size of
            /// the bit field (see `dest`). This field specifies whether the linker will check for,
            /// and error in the case of, truncated bits (in other words, relocation overflow).
            cast: enum(u2) {
                /// Do not perform any check when truncating unused bits.
                trunc,
                /// Error if the truncated value cannot be zero-extended back to the original value,
                /// i.e. if the truncated value is different when interpreted as unsigned.
                unsigned,
                /// Error if the truncated value cannot be sign-extended back to the original value.
                /// i.e. if the truncated value is different when interpreted as signed.
                signed,
            },

            /// The relocation value (computed based on the `Reloc.Type.Target`) gets shifted to the
            /// right by this amount. By default, the shifted-out bits can be anything, but tags
            /// ending in "_exact" introduce a check that the shifted-out bits are all zeroes (an
            /// error is emitted if not), similar to the behavior of `@shrExact`.
            shift: enum(u5) {
                @"0",
                @"2_exact",
                @"10",
                @"12",
                @"22",
                @"32",
                @"42",
                @"52",
            },

            /// Given a value (computed based on the `Reloc.Type.Target`), applies the shift and
            /// truncation operations specified by `s`, then writes the result to the start of
            /// `dest_slice` as specified by `s.dest`.
            fn write(
                s: Reloc.Type.Simple,
                val: u64,
                dest_slice: []u8,
                target_endian: std.lang.Endian,
            ) error{ RelocationMisaligned, RelocationOverflow }!void {
                const shift: u6, const shift_exact: bool = switch (s.shift) {
                    .@"0" => .{ 0, false },
                    .@"2_exact" => .{ 2, true },
                    .@"10" => .{ 10, false },
                    .@"12" => .{ 12, false },
                    .@"22" => .{ 22, false },
                    .@"32" => .{ 32, false },
                    .@"42" => .{ 42, false },
                    .@"52" => .{ 52, false },
                };

                if (shift_exact and (val >> shift) << shift != val) {
                    return error.RelocationMisaligned;
                }

                const dest_word_bits: u8, const dest_high_bit: u6, const dest_low_bit: u6 = switch (s.dest) {
                    // zig fmt: off
                    .@"8"  => .{  8,  7, 0 },
                    .@"16" => .{ 16, 15, 0 },
                    .@"32" => .{ 32, 31, 0 },
                    .@"64" => .{ 64, 63, 0 },
                    .@"32[4:0]"   => .{ 32,  4,  0 },
                    .@"32[5:0]"   => .{ 32,  5,  0 },
                    .@"32[6:0]"   => .{ 32,  6,  0 },
                    .@"32[9:0]"   => .{ 32,  9,  0 },
                    .@"32[10:0]"  => .{ 32, 10,  0 },
                    .@"32[11:0]"  => .{ 32, 11,  0 },
                    .@"32[12:0]"  => .{ 32, 12,  0 },
                    .@"32[18:0]"  => .{ 32, 18,  0 },
                    .@"32[21:0]"  => .{ 32, 21,  0 },
                    .@"32[21:10]" => .{ 32, 21, 10 },
                    .@"32[24:5]"  => .{ 32, 24,  5 },
                    .@"32[25:10]" => .{ 32, 25, 10 },
                    .@"32[29:0]"  => .{ 32, 29,  0 },
                    // zig fmt: on
                };

                // The number of bits we are truncating from the full 64-bit relocation value.
                const trunc_bits: u6 = 63 - dest_high_bit + dest_low_bit;

                // When we shift, whether we do an arithmetic or logical shift depends on what cast
                // behavior we are going to use. If we'll be doing a signed int cast, we must shift
                // in sign bits so that we don't incorrectly cause a failure, and vice versa for an
                // unsigned int cast. Either is fine when truncating (here we pick logical shift).
                const shifted_val: u64 = switch (s.cast) {
                    .trunc => val >> shift,
                    inline else => |cast| shifted: {
                        const ShiftInt = if (cast == .signed) i64 else u64;
                        const x: ShiftInt = @bitCast(val);
                        const shifted: ShiftInt = x >> shift;

                        if ((shifted << trunc_bits) >> trunc_bits != shifted) {
                            return error.RelocationOverflow;
                        }

                        break :shifted @bitCast(shifted);
                    },
                };

                // Create a bit-mask for the field being populated, e.g. 8[3:1] -> 0b00001110
                const field_mask = (~@as(u64, 0) >> trunc_bits) << dest_low_bit;

                // Shift and mask the value to be in the correct bits, leaving the others zeroed.
                const masked_field: u64 = (shifted_val << dest_low_bit) & field_mask;

                // Now we just need to actually apply the relocation by loading a word, replacing
                // the field bits with those in `masked_field`, and storing the result back.
                switch (dest_word_bits) {
                    inline 8, 16, 32, 64 => |bits| {
                        const word_slice = dest_slice[0..@divExact(bits, 8)];
                        const Int = @Int(.unsigned, bits);
                        const old: u64 = std.mem.readInt(Int, word_slice, target_endian);
                        const new: u64 = (old & ~field_mask) | masked_field;
                        std.mem.writeInt(Int, word_slice, @intCast(new), target_endian);
                    },
                    else => unreachable,
                }
            }
        };

        /// Enum representing "special" relocation types, i.e. those which cannot be represented
        /// just with `Reloc.Type.Target` and `Reloc.Type.Simple`. These relocations have completely
        /// custom handling in the `Reloc.Type.Special.applyInner` function.
        const Special = enum(u13) {
            none,

            larch_pcala_hi20,
            larch_pcala64_lo20,
            larch_pcala64_hi12,
            larch_b21,
            larch_b26,
            larch_call36,
            larch_got_pcala_hi20,
            larch_got_pcala64_lo20,
            larch_got_pcala64_hi12,

            sparc_olo10,
            sparc_hix22,
            sparc_le_hix22,
            sparc_wdisp10,
            sparc_wdisp16,
            sparc_got_op_lox10,
            sparc_got_op_hix22,

            fn applyInner(
                s: Reloc.Type.Special,
                elf: *Elf,
                reloc_target: Reloc.Target,
                reloc_addend: Reloc.Addend,
                dest_vaddr: u64,
                dest_slice: []u8,
            ) error{ RelocationMisaligned, RelocationOverflow }!void {
                switch (s) {
                    .none => unreachable,
                    .larch_pcala_hi20 => {
                        const val = reloc_target.value(elf) +% reloc_addend.unsigned;
                        const inst: *align(1) link.loongarch.J20 = @ptrCast(dest_slice[0..4]);
                        elf.targetStore(inst, .{
                            .b0_4 = elf.targetLoad(inst).b0_4,
                            .j20 = link.loongarch.pcalaHi20(val, dest_vaddr),
                            .b25_31 = elf.targetLoad(inst).b25_31,
                        });
                    },
                    .larch_pcala64_lo20 => {
                        const val = reloc_target.value(elf) +% reloc_addend.unsigned;
                        const inst: *align(1) link.loongarch.J20 = @ptrCast(dest_slice[0..4]);
                        elf.targetStore(inst, .{
                            .b0_4 = elf.targetLoad(inst).b0_4,
                            .j20 = link.loongarch.pcala64Lo20(val, dest_vaddr),
                            .b25_31 = elf.targetLoad(inst).b25_31,
                        });
                    },
                    .larch_pcala64_hi12 => {
                        const val = reloc_target.value(elf) +% reloc_addend.unsigned;
                        const inst: *align(1) link.loongarch.K12 = @ptrCast(dest_slice[0..4]);
                        elf.targetStore(inst, .{
                            .b0_9 = elf.targetLoad(inst).b0_9,
                            .k12 = link.loongarch.pcala64Hi12(val, dest_vaddr),
                            .b22_31 = elf.targetLoad(inst).b22_31,
                        });
                    },
                    .larch_b21, .larch_b26, .larch_call36 => {
                        const target_vaddr = if (reloc_target.pltEntry(elf)) |plt_entry|
                            plt_entry.targetAddr(elf)
                        else
                            reloc_target.value(elf);
                        const jump_offset: i64 = @bitCast(target_vaddr +% reloc_addend.unsigned -% dest_vaddr);
                        if ((jump_offset >> 2) << 2 != jump_offset) {
                            return error.RelocationMisaligned;
                        }
                        const shifted_jump_offset: i64 = @shrExact(jump_offset, 2);
                        switch (s) {
                            .larch_b21 => {
                                if ((shifted_jump_offset << (64 - 21)) >> (64 - 21) != shifted_jump_offset) {
                                    return error.RelocationOverflow;
                                }
                                const truncated: i21 = @intCast(shifted_jump_offset);
                                const parts: bitpack struct { lo16: u16, hi5: u5 } = @bitCast(truncated);
                                const inst: *align(1) link.loongarch.D5K16 = @ptrCast(dest_slice[0..4]);
                                elf.targetStore(inst, .{
                                    .d5 = parts.hi5,
                                    .b5_9 = elf.targetLoad(inst).b5_9,
                                    .k16 = parts.lo16,
                                    .b26_31 = elf.targetLoad(inst).b26_31,
                                });
                            },
                            .larch_b26 => {
                                if ((shifted_jump_offset << (64 - 26)) >> (64 - 26) != shifted_jump_offset) {
                                    return error.RelocationOverflow;
                                }
                                const truncated: i26 = @intCast(shifted_jump_offset);
                                const parts: bitpack struct { lo16: u16, hi10: u10 } = @bitCast(truncated);
                                const inst: *align(1) link.loongarch.D10K16 = @ptrCast(dest_slice[0..4]);
                                elf.targetStore(inst, .{
                                    .d10 = parts.hi10,
                                    .k16 = parts.lo16,
                                    .b26_31 = elf.targetLoad(inst).b26_31,
                                });
                            },
                            .larch_call36 => {
                                // The allowed range of destination addresses here is non-trivial:
                                // [PC - 128 GiB - 0x20_000, PC + 128 GiB - 0x20_000 - 4]
                                const gib = 1024 * 1024 * 1024;
                                if (jump_offset < -128 * gib - 0x20_000 or
                                    jump_offset > 128 * gib - 0x20_000 - 4)
                                {
                                    return error.RelocationOverflow;
                                }
                                // The values we write into the instructions are a little weird too:
                                const hi: i20 = @intCast((shifted_jump_offset +% 0x8000) >> 16);
                                const lo: i16 = @truncate(shifted_jump_offset);

                                const inst0: *align(1) link.loongarch.J20 = @ptrCast(dest_slice[0..4]);
                                const inst1: *align(1) link.loongarch.K16 = @ptrCast(dest_slice[4..8]);

                                const old0 = elf.targetLoad(inst0);
                                elf.targetStore(inst0, .{ .b0_4 = old0.b0_4, .j20 = @bitCast(hi), .b25_31 = old0.b25_31 });

                                const old1 = elf.targetLoad(inst1);
                                elf.targetStore(inst1, .{ .b0_9 = old1.b0_9, .k16 = @bitCast(lo), .b26_31 = old1.b26_31 });
                            },
                            else => unreachable,
                        }
                    },

                    .larch_got_pcala_hi20 => {
                        const got_vaddr = elf.shndx.got.vaddr(elf);
                        const got_offset = elf.got.getIndex(.{ .symbol = reloc_target.symbol }).? * elf.targetPtrSize();
                        const val = got_vaddr +% got_offset +% reloc_addend.unsigned;
                        const inst: *align(1) link.loongarch.J20 = @ptrCast(dest_slice[0..4]);
                        elf.targetStore(inst, .{
                            .b0_4 = elf.targetLoad(inst).b0_4,
                            .j20 = link.loongarch.pcalaHi20(val, dest_vaddr),
                            .b25_31 = elf.targetLoad(inst).b25_31,
                        });
                    },
                    .larch_got_pcala64_lo20 => {
                        const got_vaddr = elf.shndx.got.vaddr(elf);
                        const got_offset = elf.got.getIndex(.{ .symbol = reloc_target.symbol }).? * elf.targetPtrSize();
                        const val = got_vaddr +% got_offset +% reloc_addend.unsigned;
                        const inst: *align(1) link.loongarch.J20 = @ptrCast(dest_slice[0..4]);
                        elf.targetStore(inst, .{
                            .b0_4 = elf.targetLoad(inst).b0_4,
                            .j20 = link.loongarch.pcala64Lo20(val, dest_vaddr),
                            .b25_31 = elf.targetLoad(inst).b25_31,
                        });
                    },
                    .larch_got_pcala64_hi12 => {
                        const got_vaddr = elf.shndx.got.vaddr(elf);
                        const got_offset = elf.got.getIndex(.{ .symbol = reloc_target.symbol }).? * elf.targetPtrSize();
                        const val = got_vaddr +% got_offset +% reloc_addend.unsigned;
                        const inst: *align(1) link.loongarch.K12 = @ptrCast(dest_slice[0..4]);
                        elf.targetStore(inst, .{
                            .b0_9 = elf.targetLoad(inst).b0_9,
                            .k12 = link.loongarch.pcala64Hi12(val, dest_vaddr),
                            .b22_31 = elf.targetLoad(inst).b22_31,
                        });
                    },

                    .sparc_olo10 => {
                        const addends = reloc_addend.sparc_olo10;
                        const lo10: i64 = @as(u10, @truncate(reloc_target.value(elf) +% addends.a));
                        const simm13 = std.math.cast(i13, lo10 + addends.o) orelse return error.RelocationOverflow;
                        const dest_ptr: *align(1) bitpack struct(u32) {
                            simm13: u13,
                            b13_31: u19,
                        } = @ptrCast(dest_slice);
                        elf.targetStore(dest_ptr, .{
                            .simm13 = @bitCast(simm13),
                            .b13_31 = elf.targetLoad(dest_ptr).b13_31,
                        });
                    },
                    .sparc_hix22 => {
                        const dest_ptr: *align(1) bitpack struct(u32) {
                            imm22: u22,
                            b22_31: u10,
                        } = @ptrCast(dest_slice);
                        elf.targetStore(dest_ptr, .{
                            .imm22 = @truncate(~(reloc_target.value(elf) +% reloc_addend.unsigned) >> 10),
                            .b22_31 = elf.targetLoad(dest_ptr).b22_31,
                        });
                    },
                    .sparc_le_hix22 => {
                        const tls_phndx = elf.getNode(elf.ni.tls.unwrap().?).segment;
                        const tls_size: u64 = switch (elf.phdrSlice()) {
                            inline else => |phdr| tls_size: {
                                assert(elf.targetLoad(&phdr[tls_phndx].type) == .TLS);
                                break :tls_size elf.targetLoad(&phdr[tls_phndx].memsz);
                            },
                        };
                        const dest_ptr: *align(1) bitpack struct(u32) {
                            imm22: u22,
                            b22_31: u10,
                        } = @ptrCast(dest_slice);
                        elf.targetStore(dest_ptr, .{
                            .imm22 = @truncate(~(reloc_target.value(elf) +% reloc_addend.unsigned -% tls_size) >> 10),
                            .b22_31 = elf.targetLoad(dest_ptr).b22_31,
                        });
                    },
                    .sparc_wdisp16, .sparc_wdisp10 => {
                        const target_vaddr = if (reloc_target.pltEntry(elf)) |plt_entry|
                            plt_entry.targetAddr(elf)
                        else
                            reloc_target.value(elf);
                        const jump_offset: i64 = @bitCast(target_vaddr +% reloc_addend.unsigned -% dest_vaddr);
                        if ((jump_offset >> 2) << 2 != jump_offset) {
                            return error.RelocationMisaligned;
                        }
                        const shifted_jump_offset: i64 = @shrExact(jump_offset, 2);
                        switch (s) {
                            .sparc_wdisp10 => {
                                if ((shifted_jump_offset << (64 - 10)) >> (64 - 10) != shifted_jump_offset) {
                                    return error.RelocationOverflow;
                                }
                                const truncated: i10 = @intCast(shifted_jump_offset);
                                const parts: bitpack struct { lo8: u8, hi2: u2 } = @bitCast(truncated);
                                const inst: *align(1) bitpack struct(u32) {
                                    b0_4: u5,
                                    disp10: u8,
                                    b13_18: u6,
                                    d2: u2,
                                    b21_31: u11,
                                } = @ptrCast(dest_slice[0..4]);
                                elf.targetStore(inst, .{
                                    .b0_4 = elf.targetLoad(inst).b0_4,
                                    .disp10 = parts.lo8,
                                    .b13_18 = elf.targetLoad(inst).b13_18,
                                    .d2 = parts.hi2,
                                    .b21_31 = elf.targetLoad(inst).b21_31,
                                });
                            },
                            .sparc_wdisp16 => {
                                if ((shifted_jump_offset << (64 - 16)) >> (64 - 16) != shifted_jump_offset) {
                                    return error.RelocationOverflow;
                                }
                                const truncated: i16 = @intCast(shifted_jump_offset);
                                const parts: bitpack struct { lo14: u14, hi2: u2 } = @bitCast(truncated);
                                const inst: *align(1) bitpack struct(u32) {
                                    disp14: u14,
                                    b14_19: u6,
                                    d2: u2,
                                    b22_31: u10,
                                } = @ptrCast(dest_slice[0..4]);
                                elf.targetStore(inst, .{
                                    .disp14 = parts.lo14,
                                    .b14_19 = elf.targetLoad(inst).b14_19,
                                    .d2 = parts.hi2,
                                    .b22_31 = elf.targetLoad(inst).b22_31,
                                });
                            },
                            else => unreachable,
                        }
                    },

                    .sparc_got_op_lox10 => {
                        const got_offset = elf.got.getIndex(.{ .symbol = reloc_target.symbol }).? * elf.targetPtrSize();
                        const dest_ptr: *align(1) bitpack struct(u32) {
                            imm13: u13,
                            b13_31: u19,
                        } = @ptrCast(dest_slice);
                        elf.targetStore(dest_ptr, .{
                            .imm13 = @as(u10, @truncate(got_offset)),
                            .b13_31 = elf.targetLoad(dest_ptr).b13_31,
                        });
                    },
                    .sparc_got_op_hix22 => {
                        const got_offset = elf.got.getIndex(.{ .symbol = reloc_target.symbol }).? * elf.targetPtrSize();
                        const dest_ptr: *align(1) bitpack struct(u32) {
                            imm22: u22,
                            b22_31: u10,
                        } = @ptrCast(dest_slice);
                        elf.targetStore(dest_ptr, .{
                            .imm22 = @truncate(got_offset >> 10),
                            .b22_31 = elf.targetLoad(dest_ptr).b22_31,
                        });
                    },
                }
            }
        };

        fn needsGotEntry(t: Reloc.Type) ?enum { symbol, tpoff, tlsgd } {
            return switch (t.target) {
                .abs,
                .rel,
                .pltabs,
                .pltrel,
                .dtpoff,
                .tpoff,
                .size,
                => null,

                .gotabs_symbol, .gotrel_symbol, .gotoff_symbol => .symbol,
                .gotabs_tpoff, .gotrel_tpoff, .gotoff_tpoff => .tpoff,
                .gotabs_tlsgd, .gotrel_tlsgd, .gotoff_tlsgd => .tlsgd,

                .special => switch (t.action.special) {
                    .none => unreachable,

                    .larch_pcala_hi20,
                    .larch_pcala64_lo20,
                    .larch_pcala64_hi12,
                    .larch_b21,
                    .larch_b26,
                    .larch_call36,
                    .sparc_olo10,
                    .sparc_hix22,
                    .sparc_le_hix22,
                    .sparc_wdisp10,
                    .sparc_wdisp16,
                    => null,

                    .larch_got_pcala_hi20,
                    .larch_got_pcala64_lo20,
                    .larch_got_pcala64_hi12,
                    .sparc_got_op_lox10,
                    .sparc_got_op_hix22,
                    => .symbol,
                },
            };
        }

        fn dependsOnGotAddress(t: Reloc.Type) bool {
            return switch (t.target) {
                .abs,
                .rel,
                .pltabs,
                .pltrel,
                .dtpoff,
                .tpoff,
                .size,
                => false,

                .gotabs_symbol,
                .gotrel_symbol,
                .gotabs_tpoff,
                .gotrel_tpoff,
                .gotabs_tlsgd,
                .gotrel_tlsgd,
                => true,

                .gotoff_symbol,
                .gotoff_tpoff,
                .gotoff_tlsgd,
                => false,

                .special => switch (t.action.special) {
                    .none => unreachable,

                    .larch_pcala_hi20,
                    .larch_pcala64_lo20,
                    .larch_pcala64_hi12,
                    .larch_b21,
                    .larch_b26,
                    .larch_call36,
                    .sparc_olo10,
                    .sparc_hix22,
                    .sparc_le_hix22,
                    .sparc_wdisp10,
                    .sparc_wdisp16,
                    => false,

                    .larch_got_pcala_hi20,
                    .larch_got_pcala64_lo20,
                    .larch_got_pcala64_hi12,
                    .sparc_got_op_lox10,
                    .sparc_got_op_hix22,
                    => true,
                },
            };
        }

        fn dependsOnTlsSize(t: Reloc.Type, elf: *const Elf) bool {
            return switch (elf.targetTlsVariant()) {
                // In TLS variant I, the executable's TLS block starts at a fixed offset from the
                // thread pointer, so everything is fine...
                .I_original, .I_modified => false,
                // ...but in variant II, the executable's TLS block *ends* at a fixed offset from
                // the thread pointer, so the offset from the thread pointer to the *start* of the
                // TLS block depends on the size of the block, and we need that offset to resolve
                // 'tpoff' relocations.
                .II => switch (t.target) {
                    .abs,
                    .rel,
                    .pltabs,
                    .pltrel,
                    .dtpoff,
                    .size,
                    .gotabs_symbol,
                    .gotrel_symbol,
                    .gotoff_symbol,
                    .gotabs_tpoff,
                    .gotrel_tpoff,
                    .gotoff_tpoff,
                    .gotabs_tlsgd,
                    .gotrel_tlsgd,
                    .gotoff_tlsgd,
                    => false,

                    .tpoff => true,

                    .special => switch (t.action.special) {
                        .none => unreachable,

                        .sparc_le_hix22 => true,

                        .larch_pcala_hi20,
                        .larch_pcala64_lo20,
                        .larch_pcala64_hi12,
                        .larch_b21,
                        .larch_b26,
                        .larch_call36,
                        .larch_got_pcala_hi20,
                        .larch_got_pcala64_lo20,
                        .larch_got_pcala64_hi12,

                        .sparc_olo10,
                        .sparc_hix22,
                        .sparc_wdisp10,
                        .sparc_wdisp16,
                        .sparc_got_op_lox10,
                        .sparc_got_op_hix22,
                        => false,
                    },
                },
            };
        }
    };

    const Relaxation = enum(u1) {
        none,
    };
    /// Updates `reloc.type` and `reloc.offset` as needed based on `reloc.bits.relaxation`. It is
    /// possible that `reloc` is already relaxed, and may need to be un-relaxed due to a change in
    /// the symbol definition.
    fn processRelaxation(reloc: *Reloc, elf: *Elf) void {
        _ = elf;
        switch (reloc.bits.relaxation) {
            .none => return,
        }
    }

    const Index = enum(u32) {
        none = std.math.maxInt(u32),
        _,

        fn ptr(ri: Reloc.Index, elf: *const Elf) *Reloc {
            return &elf.relocs.items[@backingInt(ri)];
        }

        fn delete(ri: Reloc.Index, elf: *Elf) void {
            const reloc = ri.ptr(elf);
            assert(!reloc.bits.deleted);
            reloc.deleteOutputRel(elf);
            if (elf.ehdrType() != .REL) {
                if (reloc.bits.type.dependsOnTlsSize(elf)) {
                    assert(elf.tls_size_relocs.swapRemove(ri));
                }
                if (reloc.bits.type.dependsOnGotAddress()) {
                    assert(elf.got_relocs.swapRemove(ri));
                }
            }

            switch (reloc.prev) {
                .none => {
                    const first_target_reloc = reloc.target().firstReloc(elf);
                    assert(first_target_reloc.* == ri);
                    first_target_reloc.* = reloc.next;
                },
                _ => |prev| prev.ptr(elf).next = reloc.next,
            }
            switch (reloc.next) {
                .none => {},
                _ => |next| next.ptr(elf).prev = reloc.prev,
            }
            switch (reloc.bits.result) {
                .ok => {},
                .overflowed => elf.overflowed_reloc_count -= 1,
                .misaligned => elf.misaligned_reloc_count -= 1,
                .illegal_dynamic_type => elf.illegal_dynamic_type_reloc_count -= 1,
                .illegal_dynamic_section => elf.illegal_dynamic_section_reloc_count -= 1,
            }

            reloc.* = undefined;
            reloc.bits = @fromBackingInt(0);
            reloc.bits.deleted = true;
        }

        /// Called when the classification of the target symbol changes.
        fn updateDynamicReloc(ri: Reloc.Index, elf: *Elf) Error!void {
            const trace = tracy.trace(@src());
            defer trace.end();

            assert(elf.ehdrType() != .REL);
            const reloc = ri.ptr(elf);
            assert(!reloc.bits.deleted);

            // Delete any current output relocation or error.
            switch (reloc.bits.result) {
                .ok, .overflowed, .misaligned => {
                    reloc.deleteOutputRel(elf);
                },
                .illegal_dynamic_type => {
                    elf.illegal_dynamic_type_reloc_count -= 1;
                    reloc.bits.result = .ok;
                },
                .illegal_dynamic_section => {
                    elf.illegal_dynamic_section_reloc_count -= 1;
                    reloc.bits.result = .ok;
                },
            }

            {
                const gpa = elf.base.comp.gpa;

                const old_depends_on_got_address = reloc.bits.type.dependsOnGotAddress();
                const old_depends_on_tls_size = reloc.bits.type.dependsOnTlsSize(elf);

                reloc.processRelaxation(elf);

                const new_depends_on_got_address = reloc.bits.type.dependsOnGotAddress();
                const new_depends_on_tls_size = reloc.bits.type.dependsOnTlsSize(elf);

                if (old_depends_on_got_address and !new_depends_on_got_address) {
                    assert(elf.got_relocs.swapRemove(ri));
                } else if (!old_depends_on_got_address and new_depends_on_got_address) {
                    try elf.got_relocs.putNoClobber(gpa, ri, {});
                }

                if (old_depends_on_tls_size and !new_depends_on_tls_size) {
                    assert(elf.tls_size_relocs.swapRemove(ri));
                } else if (!old_depends_on_tls_size and new_depends_on_tls_size) {
                    try elf.tls_size_relocs.putNoClobber(gpa, ri, {});
                }
            }

            assert(reloc.rela_index == .none);

            const reloc_target = reloc.target();
            const value_class = reloc_target.classifyValue(elf);
            switch (reloc_target) {
                .symbol => |target_sym_id| switch (target_sym_id.unwrap()) {
                    .local => {},
                    .global => |gsi| {
                        const status = &gsi.ptr(elf).status;
                        switch (value_class) {
                            .static => status.any_static_target_relocs = true,
                            .static_relative => status.any_static_relative_target_relocs = true,
                            .dynamic => status.any_dynamic_target_relocs = true,
                        }
                    },
                },
                .section, .node => {}, // uses a local section symbol
            }

            const want_dynamic_reloc: enum {
                /// `reloc` cannot be statically resolved, but is not an allowed dynamic relocation.
                illegal,
                relative,
                abs_addr,
                dtp_off,
                tp_off,
                size32,
                size64,
            } = switch (value_class) {
                .static => return,

                .static_relative => switch (reloc.bits.type.target) {
                    // We need a runtime relocation if the relocation depends on our load address, which
                    // is the case iff the relocation resolves to the absolute value of a symbol. Relocs
                    // which are PC-relative, or which resolve to something other than a symbol address
                    // (e.g. a symbol's size), are fine.

                    .pltrel,
                    .gotrel_symbol,
                    .gotoff_symbol,
                    .gotrel_tpoff,
                    .gotoff_tpoff,
                    .gotrel_tlsgd,
                    .gotoff_tlsgd,
                    .rel,
                    .size,
                    .dtpoff,
                    .tpoff,
                    => return,

                    .abs,
                    .pltabs,
                    .gotabs_symbol,
                    .gotabs_tpoff,
                    .gotabs_tlsgd,
                    => switch (reloc.bits.type.action.simple.dest.isAddr(elf)) {
                        true => .relative,
                        false => .illegal,
                    },

                    .special => switch (reloc.bits.type.action.special) {
                        .none => unreachable,

                        .larch_pcala_hi20,
                        .larch_pcala64_lo20,
                        .larch_pcala64_hi12,
                        .larch_b21,
                        .larch_b26,
                        .larch_call36,
                        .sparc_wdisp10,
                        .sparc_wdisp16,
                        .sparc_le_hix22,
                        .larch_got_pcala_hi20,
                        .larch_got_pcala64_lo20,
                        .larch_got_pcala64_hi12,
                        .sparc_got_op_lox10,
                        .sparc_got_op_hix22,
                        => return,

                        .sparc_olo10,
                        .sparc_hix22,
                        => .illegal,
                    },
                },

                .dynamic => switch (reloc.bits.type.target) {
                    // PLT/GOT relocations targeting dynamic symbols actually target that symbol's PLT
                    // or GOT entry, so we should emit an `R_*_RELATIVE` relocation instead.
                    .pltabs,
                    .gotabs_symbol,
                    .gotabs_tpoff,
                    .gotabs_tlsgd,
                    => switch (reloc.bits.type.action.simple.dest.isAddr(elf)) {
                        true => .relative,
                        false => .illegal,
                    },
                    // ...although PC-relative PLT/GOT relocations don't even need that that!
                    .pltrel,
                    .gotrel_symbol,
                    .gotoff_symbol,
                    .gotrel_tpoff,
                    .gotoff_tpoff,
                    .gotrel_tlsgd,
                    .gotoff_tlsgd,
                    => return,
                    // PC-relative relocations are not valid dynamic relocations.
                    .rel => .illegal,
                    // On the few targets supporting size relocations, they are valid at runtime.
                    .size => switch (reloc.bits.type.action.simple.dest) {
                        .@"32" => .size32,
                        .@"64" => .size64,
                        else => .illegal,
                    },
                    // Absolute addresses and TLS offsets can be lowered at runtime provided they
                    // are address-sized.
                    .dtpoff => switch (reloc.bits.type.action.simple.dest.isAddr(elf)) {
                        true => .dtp_off,
                        false => .illegal,
                    },
                    .tpoff => switch (reloc.bits.type.action.simple.dest.isAddr(elf)) {
                        true => .tp_off,
                        false => .illegal,
                    },
                    .abs => switch (reloc.bits.type.action.simple.dest.isAddr(elf)) {
                        true => .abs_addr,
                        false => .illegal,
                    },

                    .special => switch (reloc.bits.type.action.special) {
                        .none => unreachable,

                        .larch_b21,
                        .larch_b26,
                        .larch_call36,
                        .sparc_wdisp10,
                        .sparc_wdisp16,
                        .larch_got_pcala_hi20,
                        .larch_got_pcala64_lo20,
                        .larch_got_pcala64_hi12,
                        .sparc_got_op_lox10,
                        .sparc_got_op_hix22,
                        => return,

                        .larch_pcala_hi20,
                        .larch_pcala64_lo20,
                        .larch_pcala64_hi12,
                        .sparc_olo10,
                        .sparc_hix22,
                        .sparc_le_hix22,
                        => .illegal,
                    },
                },
            };

            const is_textrel: bool = switch (elf.nodeAllowsDynamicReloc(reloc.node)) {
                .not_alloc => {
                    // The section containing the relocation is not loaded into memory. These sections
                    // have slightly different rules. In other ELF linkers, they basically just let any
                    // relocation through at any time---they will bind to a local symbol definition if
                    // it exists, or just to 0 otherwise. I think that's a little scary though, so until
                    // I come across a compelling reason for us to mimic that behaviour, let's be more
                    // conservative and only allow what seems necessary:
                    const allow: bool = switch (want_dynamic_reloc) {
                        // Relocations which target the value/[d]tpoff of a symbol with a local
                        // definition, and which write their result to a full address-sized word, have
                        // clear use cases (e.g. DWARF uses these), so let them through.
                        .relative, .abs_addr, .dtp_off, .tp_off => switch (reloc_target) {
                            .symbol => |target_symbol| switch (target_symbol.unwrap()) {
                                .local => true,
                                .global => |gsi| gsi.resolveAlias(elf).defined(elf),
                            },
                            .section, .node => true, // uses a local section symbol
                        },

                        // Everything else I'm going to disallow for now. Remember that we're already in
                        // the dynamic case here, so this isn't disallowing (e.g.) all size relocations
                        // in these sections, just size relocations *targeting dynamic symbols*!
                        .size32, .size64, .illegal => false,
                    };
                    if (!allow) {
                        // ...but in this case we actually do need to trigger an error.
                        reloc.bits.result = .illegal_dynamic_section;
                        elf.illegal_dynamic_section_reloc_count += 1;
                    }
                    return;
                },
                .ok => false,
                .ok_textrel => true,
            };

            const rel_type: MachineRelocType = rel: switch (want_dynamic_reloc) {
                .illegal => {
                    reloc.bits.result = .illegal_dynamic_type;
                    elf.illegal_dynamic_type_reloc_count += 1;
                    return;
                },
                .relative => .relative(elf),
                .abs_addr => .absAddr(elf),
                .dtp_off => .dtpOff(elf),
                .tp_off => .tpOff(elf),
                .size32 => MachineRelocType.size32(elf) orelse continue :rel .illegal,
                .size64 => MachineRelocType.size64(elf) orelse continue :rel .illegal,
            };
            const target_dynsym: u32 = switch (want_dynamic_reloc) {
                .illegal => unreachable, // handled above
                .relative => 0,
                else => reloc_target.symbol.unwrap().global.dynsymIndex(elf).?,
            };

            try elf.shndx.rela_dyn.relaEnsureAdditionalCapacity(elf, 1);
            reloc.rela_index = elf.shndx.rela_dyn.relaAddOneAssumeCapacity(elf, .{
                .type = rel_type,
                .offset = elf.getNodeVAddr(reloc.node) + reloc.offset,
                .raw_sym_index = target_dynsym,
                .addend = reloc.addend.signed,
            }).toOptional();
            if (is_textrel) elf.textrel_count += 1;
        }
    };

    fn target(reloc: *const Reloc) Reloc.Target {
        return switch (reloc.bits.target_tag) {
            inline else => |tag| @unionInit(
                Reloc.Target,
                @tagName(tag),
                @field(reloc.target_payload, @tagName(tag)),
            ),
        };
    }

    fn apply(reloc: *Reloc, elf: *Elf) void {
        assert(!reloc.bits.deleted);
        if (reloc.node.hasMoved(&elf.mf)) {
            // There's no point applying the relocation now, because it will be re-applied by
            // `flushMoved` at some point anyway.
            return;
        }
        const reloc_target = reloc.target();
        if (reloc_target.hasMoved(elf)) {
            // There's no point applying the relocation now, because it will be re-applied by
            // `flushMoved` at some point anyway.
            return;
        }
        if (elf.ehdrType() == .REL) {
            // All we need to do is update the output relocation.
            const rela_shndx = reloc.relaSection(elf);
            const rela_index = reloc.rela_index.unwrap().?;
            rela_shndx.relaSetOffset(elf, rela_index, elf.getNodeVAddr(reloc.node) + reloc.offset);
            switch (reloc_target) {
                .symbol => {},
                .section => |target_shndx| rela_shndx.relaSetAddend(
                    elf,
                    rela_index,
                    target_shndx.vaddr(elf) +% reloc.addend.unsigned,
                ),
                .node => |target_ni| rela_shndx.relaSetAddend(
                    elf,
                    rela_index,
                    elf.getNodeVAddr(target_ni) +% reloc.addend.unsigned,
                ),
            }
            return;
        }
        switch (reloc.bits.result) {
            .ok => {},
            .overflowed => elf.overflowed_reloc_count -= 1,
            .misaligned => elf.misaligned_reloc_count -= 1,
            .illegal_dynamic_type, .illegal_dynamic_section => {
                // This status won't change until a call to `updateDynamicReloc`.
                return;
            },
        }
        if (reloc.applyInner(elf)) {
            @branchHint(.likely);
            reloc.bits.result = .ok;
        } else |err| switch (err) {
            error.RelocationOverflow => {
                reloc.bits.result = .overflowed;
                elf.overflowed_reloc_count += 1;
            },
            error.RelocationMisaligned => {
                reloc.bits.result = .misaligned;
                elf.misaligned_reloc_count += 1;
            },
        }
    }
    fn applyInner(reloc: *const Reloc, elf: *Elf) error{
        RelocationOverflow,
        RelocationMisaligned,
    }!void {
        const dest_vaddr = elf.getNodeVAddr(reloc.node) + reloc.offset;
        const dest_slice = reloc.node.slice(&elf.mf)[@intCast(reloc.offset)..];

        const reloc_target = reloc.target();
        const target_value: u64 = type: switch (reloc.bits.type.target) {
            .abs => reloc_target.value(elf) +% reloc.addend.unsigned,
            .rel => reloc_target.value(elf) +% reloc.addend.unsigned -% dest_vaddr,
            .pltabs => {
                const plt_entry = reloc_target.pltEntry(elf) orelse continue :type .abs;
                break :type plt_entry.targetAddr(elf) +% reloc.addend.unsigned;
            },
            .pltrel => {
                const plt_entry = reloc_target.pltEntry(elf) orelse continue :type .rel;
                break :type plt_entry.targetAddr(elf) +% reloc.addend.unsigned -% dest_vaddr;
            },
            .dtpoff => reloc_target.value(elf) +% reloc.addend.unsigned,
            .tpoff => switch (elf.targetTlsVariant()) {
                .I_original => |tls| tls.tcb_size +% reloc_target.value(elf) +% reloc.addend.unsigned,
                .I_modified => |tls| 0 -% tls.tp_off +% reloc_target.value(elf) +% reloc.addend.unsigned,
                .II => {
                    const tls_phndx = elf.getNode(elf.ni.tls.unwrap().?).segment;
                    const tls_size: u64 = switch (elf.phdrSlice()) {
                        inline else => |phdr| tls_size: {
                            assert(elf.targetLoad(&phdr[tls_phndx].type) == .TLS);
                            break :tls_size elf.targetLoad(&phdr[tls_phndx].memsz);
                        },
                    };
                    break :type reloc_target.value(elf) +% reloc.addend.unsigned -% tls_size;
                },
            },
            .size => switch (reloc.target()) {
                .symbol => |target_sym_id| target_sym_id.size(elf),
                .section, .node => 0, // uses a section symbol which always have a size of 0
            } +% reloc.addend.unsigned,

            .gotabs_symbol => {
                const got_vaddr = elf.shndx.got.vaddr(elf);
                const got_offset = elf.got.getIndex(.{ .symbol = reloc.target_payload.symbol }).? * elf.targetPtrSize();
                break :type (got_vaddr + got_offset) +% reloc.addend.unsigned;
            },
            .gotrel_symbol => {
                const got_vaddr = elf.shndx.got.vaddr(elf);
                const got_offset = elf.got.getIndex(.{ .symbol = reloc.target_payload.symbol }).? * elf.targetPtrSize();
                break :type (got_vaddr + got_offset) +% reloc.addend.unsigned -% dest_vaddr;
            },
            .gotoff_symbol => {
                const got_offset = elf.got.getIndex(.{ .symbol = reloc.target_payload.symbol }).? * elf.targetPtrSize();
                break :type got_offset +% reloc.addend.unsigned;
            },
            .gotabs_tpoff => {
                const got_vaddr = elf.shndx.got.vaddr(elf);
                const got_offset = elf.got.getIndex(.{ .tpoff = reloc.target_payload.symbol }).? * elf.targetPtrSize();
                break :type (got_vaddr + got_offset) +% reloc.addend.unsigned;
            },
            .gotrel_tpoff => {
                const got_vaddr = elf.shndx.got.vaddr(elf);
                const got_offset = elf.got.getIndex(.{ .tpoff = reloc.target_payload.symbol }).? * elf.targetPtrSize();
                break :type (got_vaddr + got_offset) +% reloc.addend.unsigned -% dest_vaddr;
            },
            .gotoff_tpoff => {
                const got_offset = elf.got.getIndex(.{ .tpoff = reloc.target_payload.symbol }).? * elf.targetPtrSize();
                break :type got_offset +% reloc.addend.unsigned;
            },
            .gotabs_tlsgd => {
                const got_vaddr = elf.shndx.got.vaddr(elf);
                const got_offset = elf.got.getIndex(.{ .tlsgd0 = reloc.target_payload.symbol }).? * elf.targetPtrSize();
                break :type (got_vaddr + got_offset) +% reloc.addend.unsigned;
            },
            .gotrel_tlsgd => {
                const got_vaddr = elf.shndx.got.vaddr(elf);
                const got_offset = elf.got.getIndex(.{ .tlsgd0 = reloc.target_payload.symbol }).? * elf.targetPtrSize();
                break :type (got_vaddr + got_offset) +% reloc.addend.unsigned -% dest_vaddr;
            },
            .gotoff_tlsgd => {
                const got_offset = elf.got.getIndex(.{ .tlsgd0 = reloc.target_payload.symbol }).? * elf.targetPtrSize();
                break :type got_offset +% reloc.addend.unsigned;
            },

            .special => return reloc.bits.type.action.special.applyInner(
                elf,
                reloc_target,
                reloc.addend,
                dest_vaddr,
                dest_slice,
            ),
        };

        // Check for the `R_*_RELATIVE` case now, because it is possible only when no shift or cast
        // is required, meaning we can handle it now and return early.
        if (reloc.rela_index.unwrap()) |rela_index| switch (reloc_target.classifyValue(elf)) {
            .static => unreachable,
            .dynamic => {
                // The relocation happens at runtime; we just need to update its offset.
                elf.shndx.rela_dyn.relaSetOffset(elf, rela_index, dest_vaddr);
                return;
            },
            .static_relative => {
                // We have emitted an R_*_RELATIVE relocation to help lower an absolute-address
                // relocation. The value computed above is valid, but instead of writing it to the
                // destination slice, we actually want to write it to the runtime relocation entry.
                switch (elf.identClass()) {
                    .NONE, _ => unreachable,
                    .@"32" => assert(reloc.bits.type.action.simple.dest == .@"32"),
                    .@"64" => assert(reloc.bits.type.action.simple.dest == .@"64"),
                }
                assert(reloc.bits.type.action.simple.cast == .unsigned);
                assert(reloc.bits.type.action.simple.shift == .@"0");
                elf.shndx.rela_dyn.relaSetOffset(elf, rela_index, dest_vaddr);
                elf.shndx.rela_dyn.relaSetAddend(elf, rela_index, target_value);
                return;
            },
        };

        try reloc.bits.type.action.simple.write(target_value, dest_slice, elf.targetEndian());
    }

    /// Determines the section in which this relocation will be placed if it is outstanding.
    ///
    /// When producing a relocatable (ET_REL), the relocation section is `Section.rela.shndx` for
    /// the section of `node`, and this function asserts that the aforementioned `rela.shndx` field
    /// is populated.
    ///
    /// When producing a DSO, the relocation section is always `.rela.dyn`. It is not `.rela.plt`
    /// because relocations in the GOTPLT are handled specially, without `SymbolReloc` entries.
    fn relaSection(reloc: *const Reloc, elf: *const Elf) Section.Index {
        assert(!reloc.bits.deleted);
        const shndx = switch (elf.ehdrType()) {
            .REL => elf.getNodeShndx(reloc.node).ptr(elf).rela.shndx,
            .EXEC, .DYN => elf.shndx.rela_dyn,
        };
        assert(shndx != .UNDEF);
        return shndx;
    }

    /// If `reloc.rela_index` is populated, reset it to `.none` and delete the relocation, updating
    /// `elf.textrel_count` if necessary.
    fn deleteOutputRel(reloc: *Reloc, elf: *Elf) void {
        assert(!reloc.bits.deleted);
        const rela_index = reloc.rela_index.unwrap() orelse return;
        reloc.relaSection(elf).relaDeleteOne(elf, rela_index);
        switch (elf.ehdrType()) {
            .REL => {},
            .EXEC, .DYN => switch (elf.nodeAllowsDynamicReloc(reloc.node)) {
                .not_alloc => unreachable, // there *was* a dynamic relocation!
                .ok => {},
                .ok_textrel => elf.textrel_count -= 1,
            },
        }
        reloc.rela_index = .none;
    }
};

/// Identifies a single entry in the GOT.
const GotKey = union(enum) {
    /// The entry is a reserved word, initialized to zero. `initHeaders` will add as many of these
    /// as the target machine ABI requires.
    ///
    /// This `u32` value exists to allow reserving multiple words with distinct keys.
    reserved: u32,

    /// Value is the address of the given symbol.
    symbol: Symbol.Id,

    /// Value is the section virtual address.
    section: Section.Index,

    /// Value is the signed offset of the given symbol from the TLS pointer.
    tpoff: Symbol.Id,

    /// Value is the TLS module ID for the given STT_TLS symbol. Alternatively, it may be set to
    /// `Symbol.Id.null` to resolve to the TLS module ID of this module (for TLSLD relocations).
    ///
    /// Alternative
    ///
    /// Used for the first of the two GOT entries generated by a TLSGD relocation.
    tlsgd0: Symbol.Id,
    /// Value is the offset of the given STT_TLS symbol from the base of the per-module TLS area.
    /// Alternatively, it may be set to `Symbol.Id.null` to resolve to 0 (for TLSLD relocations).
    ///
    /// Used for the second of the two GOT entries generated by a TLSGD relocation.
    tlsgd1: Symbol.Id,
};

/// Records all global symbols defined in any DSO we depend on. For each symbol, its name, version,
/// type, size, and alignment are all stored, as well as the soname of the DSO defining it. If one
/// of these symbols ends up being referenced by the ELF module we are producing, we need this
/// information for a few reasons:
///
/// * If an undefined symbol has an external definition with type `STT_FUNC`, we know to create a
///   PLT entry for it.
///
/// * If an undefined symbol has an external definition with type `STT_OBJECT`, we can create a copy
///   relocation for it if necessary.
///
/// * If an undefined versioned symbol has an external definition, we can add the required entry to
///   `.gnu.version_r` because we know the soname of the DSO defining it.
///
/// * Similarly, if an undefined unversioned symbol matches an external definition of a default
///   symbol version, we know to emit the default version for the dynamic symbol table entry even
///   though that symbol version was not explicitly requested.
///
/// * If an undefined symbol does *not* have any external definition, when emitting a dynamic
///   executable, we can emit an "undefined global symbol" link error for it.
const DsoGlobals = struct {
    string_bytes: std.ArrayList(u8),

    /// Contains all global symbols defined in any needed DSO.
    ///
    /// Accessed using `DsoGlobals.Symbol.Adapter`. Adapted key type is `DsoGlobals.Symbol.Key`.
    symbols: std.array_hash_map.Custom(DsoGlobals.Symbol, void, void, true),

    /// Contains all default-version global symbols defined in any needed DSO.
    ///
    /// Accessed using `DsoGlobals.Symbol.DefaultVersionAdapter`. Adapted key type is `[]const u8`.
    ///
    /// Stored key is an index into `DsoGlobals.symbols`.
    default_sym_vers: std.array_hash_map.Custom(u32, void, void, true),

    /// Index into `DsoGlobals.string_bytes`. This is a different type than `Elf.String` because
    /// these string bytes are in a `std.ArrayList` rather than a section of the output binary.
    const String = enum(u32) {
        _,
        fn slice(s: DsoGlobals.String, dso_globals: *const DsoGlobals) [:0]const u8 {
            const overlong = dso_globals.string_bytes.items[@backingInt(s)..];
            return overlong[0..std.mem.findScalar(u8, overlong, 0).? :0];
        }
        const Optional = enum(u32) {
            none = std.math.maxInt(u32),
            _,
            fn unwrap(os: DsoGlobals.String.Optional) ?DsoGlobals.String {
                return switch (os) {
                    .none => null,
                    _ => @bitCast(os),
                };
            }
            fn wrap(s: DsoGlobals.String) DsoGlobals.String.Optional {
                return @bitCast(s);
            }
        };
    };

    const Symbol = struct {
        name: DsoGlobals.String,
        /// `.none` if the symbol is unversioned.
        version: DsoGlobals.String.Optional,
        type: std.elf.STT,
        soname: Section.Merge.Entry.Ref(.dynstr),
        size: u64,
        /// This is usually unnecessary, but if a symbol is given a copy relocation (`R_*_COPY`) and
        /// so becomes a part of the executable's address space despite being defined by a different
        /// DSO, we need to know its alignment requirement so that we don't break other code. This
        /// isn't actually stored on the symbol---instead we compute a maximum alignment from the
        /// alignment of the section containing the symbol, and the symbol's offset within the
        /// section. I know this sounds like a terrible hack, but it is *genuinely* how you're
        /// supposed to do this. Copy relocations suck.
        alignment: Alignment,

        const Key = struct {
            name: []const u8,
            version: ?[]const u8,
        };

        const Adapter = struct {
            dso_globals: *const DsoGlobals,
            pub fn eql(ctx: Adapter, lhs_key: Key, rhs_symbol: DsoGlobals.Symbol, _: usize) bool {
                const dso_globals = ctx.dso_globals;
                const rhs_name = rhs_symbol.name.slice(dso_globals);
                if (!std.mem.eql(u8, lhs_key.name, rhs_name)) return false;
                if (lhs_key.version) |lhs_version| {
                    const rhs_version = rhs_symbol.version.unwrap() orelse return false;
                    if (!std.mem.eql(u8, lhs_version, rhs_version.slice(dso_globals))) return false;
                } else {
                    if (rhs_symbol.version != .none) return false;
                }
                return true;
            }

            pub fn hash(ctx: Adapter, key: Key) u32 {
                _ = ctx;
                var h: std.hash.Wyhash = .init(key.name.len);
                h.update(key.name);
                if (key.version) |version| {
                    h.update(&.{1});
                    h.update(version);
                } else {
                    h.update(&.{0});
                }
                return @truncate(h.final());
            }
        };

        const DefaultVersionAdapter = struct {
            dso_globals: *const DsoGlobals,
            pub fn eql(ctx: DefaultVersionAdapter, lhs_name: []const u8, rhs_symbol_index: u32, _: usize) bool {
                const rhs_symbol = &ctx.dso_globals.symbols.keys()[rhs_symbol_index];
                return std.mem.eql(u8, lhs_name, rhs_symbol.name.slice(ctx.dso_globals));
            }
            pub fn hash(ctx: DefaultVersionAdapter, name: []const u8) u32 {
                _ = ctx;
                return std.array_hash_map.hashString(name);
            }
        };
    };

    fn find(dso_globals: *const DsoGlobals, name: []const u8, version: ?[]const u8) ?*const DsoGlobals.Symbol {
        if (dso_globals.symbols.getIndexAdapted(@as(DsoGlobals.Symbol.Key, .{
            .name = name,
            .version = version,
        }), @as(DsoGlobals.Symbol.Adapter, .{
            .dso_globals = dso_globals,
        }))) |index| {
            return &dso_globals.symbols.keys()[index];
        } else {
            return null;
        }
    }

    fn findDefaultVersion(dso_globals: *const DsoGlobals, name: []const u8) ?*const DsoGlobals.Symbol {
        const adapter: DsoGlobals.Symbol.DefaultVersionAdapter = .{
            .dso_globals = dso_globals,
        };
        if (dso_globals.default_sym_vers.getIndexAdapted(name, adapter)) |default_index| {
            const symbol_index = dso_globals.default_sym_vers.keys()[default_index];
            return &dso_globals.symbols.keys()[symbol_index];
        } else {
            return null;
        }
    }
};

fn ensureDynsymHashCapacity(elf: *Elf, max_dynsym_count: u32) Error!void {
    const gpa = elf.base.comp.gpa;

    const min_buckets = max_dynsym_count / 2;

    const cur_dynsym_count: u32 = switch (elf.shdrPtr(elf.shndx.dynsym)) {
        inline else => |shdr, class| @intCast(@divExact(
            elf.targetLoad(&shdr.size),
            @sizeOf(class.ElfN().Sym),
        )),
    };

    switch (elf.targetDynsymHashInfo()) {
        inline else => |info| {
            {
                const section_slice: []align(@sizeOf(info.Int())) u8 = @alignCast(elf.shndx.hash.node(elf).slice(&elf.mf));
                const header: *info.Header() = @ptrCast(section_slice[0..@sizeOf(info.Header())]);
                assert(elf.targetLoad(&header.nchain) == cur_dynsym_count);
                const nbucket = elf.targetLoad(&header.nbucket);
                if (nbucket >= min_buckets) {
                    // We don't need to add any buckets, but we still need to make sure the section is large
                    // enough to fit `max_dynsym_count` chains.
                    const need_size = @sizeOf(info.Header()) + (nbucket + max_dynsym_count) * 4;
                    try elf.shndx.hash.node(elf).ensureMinimumSize(gpa, &elf.mf, need_size);
                    return;
                }
                // We need more buckets, so we'll have to rebuild the hash table.
            }

            // Rebuilding the hash table is quite expensive, so to avoid doing it too often we use a large
            // growth factor (* 2) for `nbucket`.
            const new_nbucket = min_buckets * 2;

            {
                const need_size = @sizeOf(info.Header()) + (new_nbucket + max_dynsym_count) * 4;
                try elf.shndx.hash.node(elf).ensureMinimumSize(gpa, &elf.mf, need_size);
            }

            elf.mf.nodes_lock.lock();
            defer elf.mf.nodes_lock.unlock();

            const section_slice: []align(@sizeOf(info.Int())) u8 = @alignCast(elf.shndx.hash.node(elf).slice(&elf.mf));
            const header: *info.Header() = @ptrCast(section_slice[0..@sizeOf(info.Header())]);
            const trailing: []info.Int() = @ptrCast(section_slice[@sizeOf(info.Header())..]);

            header.* = .{ .nbucket = new_nbucket, .nchain = cur_dynsym_count };
            if (elf.targetEndian() != std.lang.Endian.native) {
                std.mem.byteSwap(info.Header(), header);
            }
            const buckets: []info.Int() = trailing[0..@intCast(elf.targetLoad(&header.nbucket))];
            const chains: []info.Int() = trailing[@intCast(elf.targetLoad(&header.nbucket))..][0..@intCast(elf.targetLoad(&header.nchain))];

            @memset(buckets, 0);
            chains[0] = 0;
            for (1..cur_dynsym_count, chains[1..]) |dynsym_index_usize, *chain| {
                const dynsym_index: u32 = @intCast(dynsym_index_usize);
                const dynsym_name_ref: Section.Merge.Entry.Ref(.dynstr) =
                    @fromBackingInt(switch (elf.dynsymPtr(dynsym_index)) {
                        inline else => |sym| elf.targetLoad(&sym.name),
                    });
                const b = std.elf.hash.calculate(dynsym_name_ref.slice(elf)) % buckets.len;
                // Make this symbol the head of that bucket, and chain to the old head.
                chain.* = buckets[b];
                elf.targetStore(&buckets[b], dynsym_index);
            }
        },
    }
}

fn appendDynsymHashEntry(elf: *Elf, dynsym_index: u32) void {
    switch (elf.targetDynsymHashInfo()) {
        inline else => |info| {
            const section_slice: []align(@sizeOf(info.Int())) u8 = @alignCast(elf.shndx.hash.node(elf).slice(&elf.mf));
            const header: *info.Header() = @ptrCast(section_slice[0..@sizeOf(info.Header())]);
            assert(elf.targetLoad(&header.nchain) == dynsym_index);
            elf.targetStore(&header.nchain, dynsym_index + 1);

            switch (elf.shdrPtr(elf.shndx.hash)) {
                inline else => |shdr| elf.targetStore(&shdr.size, elf.targetLoad(&shdr.size) + @sizeOf(info.Int())),
            }
        },
    }

    elf.populateDynsymHashEntry(dynsym_index);
}
fn populateDynsymHashEntry(elf: *Elf, dynsym_index: u32) void {
    elf.mf.nodes_lock.lock();
    defer elf.mf.nodes_lock.unlock();

    assert(dynsym_index != 0);

    switch (elf.targetDynsymHashInfo()) {
        inline else => |info| {
            const section_slice: []align(@sizeOf(info.Int())) u8 = @alignCast(elf.shndx.hash.node(elf).slice(&elf.mf));
            const header: *info.Header() = @ptrCast(section_slice[0..@sizeOf(info.Header())]);
            const trailing: []info.Int() = @ptrCast(section_slice[@sizeOf(info.Header())..]);

            const buckets: []info.Int() = trailing[0..@intCast(elf.targetLoad(&header.nbucket))];
            const chains: []info.Int() = trailing[@intCast(elf.targetLoad(&header.nbucket))..][0..@intCast(elf.targetLoad(&header.nchain))];

            const dynsym_name_ref: Section.Merge.Entry.Ref(.dynstr) =
                @fromBackingInt(switch (elf.dynsymPtr(dynsym_index)) {
                    inline else => |sym| elf.targetLoad(&sym.name),
                });
            const b = std.elf.hash.calculate(dynsym_name_ref.slice(elf)) % buckets.len;
            // Make this symbol the head of that bucket, and chain to the old head.
            chains[dynsym_index] = buckets[b];
            elf.targetStore(&buckets[b], dynsym_index);
        },
    }
}
fn popDynsymHashEntry(elf: *Elf, dynsym_index: u32) void {
    elf.clearDynsymHashEntry(dynsym_index);

    switch (elf.targetDynsymHashInfo()) {
        inline else => |info| {
            const section_slice: []align(@sizeOf(info.Int())) u8 = @alignCast(elf.shndx.hash.node(elf).slice(&elf.mf));
            const header: *info.Header() = @ptrCast(section_slice[0..@sizeOf(info.Header())]);
            assert(elf.targetLoad(&header.nchain) == dynsym_index + 1);
            elf.targetStore(&header.nchain, dynsym_index);

            switch (elf.shdrPtr(elf.shndx.hash)) {
                inline else => |shdr| elf.targetStore(&shdr.size, elf.targetLoad(&shdr.size) - @sizeOf(info.Int())),
            }
        },
    }
}
fn clearDynsymHashEntry(elf: *Elf, dynsym_index: u32) void {
    elf.mf.nodes_lock.lock();
    defer elf.mf.nodes_lock.unlock();

    assert(dynsym_index != 0);

    switch (elf.targetDynsymHashInfo()) {
        inline else => |info| {
            const section_slice: []align(@sizeOf(info.Int())) u8 = @alignCast(elf.shndx.hash.node(elf).slice(&elf.mf));
            const header: *info.Header() = @ptrCast(section_slice[0..@sizeOf(info.Header())]);
            const trailing: []info.Int() = @ptrCast(section_slice[@sizeOf(info.Header())..]);

            const buckets: []info.Int() = trailing[0..@intCast(elf.targetLoad(&header.nbucket))];
            const chains: []info.Int() = trailing[@intCast(elf.targetLoad(&header.nbucket))..][0..@intCast(elf.targetLoad(&header.nchain))];

            const dynsym_name_ref: Section.Merge.Entry.Ref(.dynstr) =
                @fromBackingInt(switch (elf.dynsymPtr(dynsym_index)) {
                    inline else => |sym| elf.targetLoad(&sym.name),
                });
            const b = std.elf.hash.calculate(dynsym_name_ref.slice(elf)) % buckets.len;

            const next_dynsym_index = elf.targetLoad(&chains[dynsym_index]);
            elf.targetStore(&chains[dynsym_index], 0);

            // To remove `dynsym_index` from the singly-linked list, we need to iterate the chain to find
            // and replace it. But since this is, well, a hash table, that's actually fine.
            if (elf.targetLoad(&buckets[b]) == dynsym_index) {
                elf.targetStore(&buckets[b], next_dynsym_index);
            } else {
                var cur: usize = @intCast(elf.targetLoad(&buckets[b]));
                while (true) {
                    assert(cur != 0); // `dynsym_index` is definitely somewhere in the chain
                    if (elf.targetLoad(&chains[cur]) == dynsym_index) break;
                    cur = @intCast(elf.targetLoad(&chains[cur]));
                }
                // We found `dynsym_index`; replace it with `next_dynsym_index`.
                elf.targetStore(&chains[cur], next_dynsym_index);
            }
        },
    }
}

const AddLocalSymbolOptions = struct {
    node: MappedFile.Node.Index.Optional,
    name: []const u8,
    value: u64,
    size: u64,
    type: std.elf.STT,
    shndx: Section.Index,
};
fn addLocalSymbol(elf: *Elf, opts: AddLocalSymbolOptions) Error!Symbol.LocalIndex {
    const gpa = elf.base.comp.gpa;

    const trace = tracy.trace(@src());
    defer trace.end();
    trace.addText(opts.name);

    log.debug("addLocalSymbol({q})", .{switch (opts.type) {
        .SECTION => opts.shndx.name(elf).slice(elf),
        else => opts.name,
    }});

    assert(opts.shndx != .UNDEF);
    const shndx = try opts.shndx.toSection(elf);

    try elf.symtab.ensureUnusedCapacity(gpa, 1);
    const new_symtab_len = elf.symtab.items.len + 1;
    try elf.changed_symtab_index.ensureTotalCapacity(gpa, new_symtab_len);
    try Section.Index.symtab.node(elf).ensureMinimumSize(
        gpa,
        &elf.mf,
        @as(usize, switch (elf.identClass()) {
            .NONE, _ => unreachable,
            inline else => |class| @sizeOf(class.ElfN().Sym),
        }) * new_symtab_len,
    );
    switch (elf.shndx.symtab_shndx) {
        .UNDEF => {},
        else => |symtab_shndx| try symtab_shndx.node(elf).ensureMinimumSize(
            gpa,
            &elf.mf,
            @sizeOf(u32) * new_symtab_len,
        ),
    }

    const name_ref: Section.Merge.Entry.Ref(.strtab) = try .fromString(opts.name, elf);

    const new_index: Symbol.Index = @fromBackingInt(@intCast(elf.symtab.items.len));
    switch (elf.shdrPtr(.symtab)) {
        inline else => |shdr, class| {
            const Sym = class.ElfN().Sym;
            const old_size = @as(usize, @sizeOf(Sym)) * @backingInt(new_index);
            assert(old_size == elf.targetLoad(&shdr.size));
            const new_size = old_size + @sizeOf(Sym);
            const maybe_symtab_shndx: ?[]u32 = switch (elf.shndx.symtab_shndx) {
                .UNDEF => null,
                else => |symtab_shndx| symtab_shndx: {
                    const shndx_size_ptr = &@field(elf.shdrPtr(symtab_shndx), @tagName(class)).size;
                    const shndx_old_size = @as(usize, @sizeOf(u32)) * @backingInt(new_index);
                    assert(shndx_old_size == elf.targetLoad(shndx_size_ptr));
                    const shndx_new_size = shndx_old_size + @sizeOf(u32);
                    elf.targetStore(shndx_size_ptr, @intCast(shndx_new_size));
                    break :symtab_shndx @ptrCast(@alignCast(
                        symtab_shndx.node(elf).slice(&elf.mf)[0..shndx_new_size],
                    ));
                },
            };

            // `shdr.info` stores the index of the first global symbol. We will replace it with our
            // new local symbol, and move the global symbol to a new index at the end of the symtab.
            const local_index: Symbol.LocalIndex = @fromBackingInt(elf.targetLoad(&shdr.info));
            const target_index = local_index.index();

            elf.targetStore(&shdr.info, @backingInt(target_index) + 1);
            elf.targetStore(&shdr.size, @intCast(new_size));

            _ = elf.symtab.addOneAssumeCapacity();

            const target_sym = @field(elf.symPtr(target_index), @tagName(class));

            if (target_index != new_index) {
                // Move the global at `target_index` to `new_index`. First the symtab entry...
                const new_sym = @field(elf.symPtr(new_index), @tagName(class));
                new_sym.* = target_sym.*;
                if (maybe_symtab_shndx) |symtab_shndx|
                    symtab_shndx[@backingInt(new_index)] = symtab_shndx[@backingInt(target_index)];
                // ...then the `elf.symtab` metadata...
                new_index.ptr(elf).* = target_index.ptr(elf).*;
                // ...then update the `elf.globals` tracking.
                const gsi = elf.globalBySym(new_index);
                gsi.ptr(elf).symtab_index = new_index;

                if (elf.ehdrType() == .REL and target_index.ptr(elf).first_target_reloc != .none) {
                    // This symbol's index is changing, so queue an update of relocs targeting it.
                    elf.changed_symtab_index.putAssumeCapacity(gsi, {});
                }
            }

            const target_ptr = target_index.ptr(elf);
            target_ptr.* = .{
                .node = opts.node,
                .first_target_reloc = .none,
                .next_sibling = .null,
            };
            target_sym.* = .{
                .name = @backingInt(name_ref),
                .value = @intCast(opts.value),
                .size = @intCast(opts.size),
                .info = .{ .type = opts.type, .bind = .LOCAL },
                .other = .{ .visibility = .DEFAULT },
                .shndx = shndx,
            };
            if (elf.targetEndian() != std.lang.Endian.native) {
                std.mem.byteSwap(Sym, target_sym);
            }
            if (maybe_symtab_shndx) |symtab_shndx| elf.targetStore(
                &symtab_shndx[@backingInt(target_index)],
                switch (shndx) {
                    else => 0,
                    std.elf.SHN_XINDEX => opts.shndx.toSectionIndex().?,
                },
            ) else assert(shndx != std.elf.SHN_XINDEX);

            if (target_index.firstSibling(elf)) |first_sibling| {
                switch (first_sibling.unwrap()) {
                    .local => {}, // includes `.null`
                    .global => |next_gsi| {
                        const next_global_ptr = next_gsi.ptr(elf);
                        assert(next_global_ptr.prev_sibling == Symbol.Id.null);
                        next_global_ptr.prev_sibling = local_index.id();
                    },
                }
                target_ptr.next_sibling = first_sibling.*;
                first_sibling.* = local_index.id();
            }

            return @bitCast(target_index);
        },
    }
}

fn addGlobalSymbol(elf: *Elf, opts: Symbol.Global.AddOptions) (error{
    MultipleDefinitions,
    MultipleDefaultVersions,
    UndefinedDefaultVersion,
} || Error)!Symbol.Global.Index {
    _ = opts.lib_name; // TODO

    const trace = tracy.trace(@src());
    defer trace.end();
    trace.addText(opts.name);

    log.debug("addGlobalSymbol({q})", .{opts.name});

    const gpa = elf.base.comp.gpa;

    const new_symtab_len = elf.symtab.items.len + 1;
    try elf.symtab.ensureTotalCapacity(gpa, new_symtab_len);
    try elf.globals.ensureUnusedCapacity(gpa, 1);
    try elf.globals_by_name.ensureUnusedCapacity(gpa, 1);
    try Section.Index.symtab.node(elf).ensureMinimumSize(
        gpa,
        &elf.mf,
        @as(usize, switch (elf.identClass()) {
            .NONE, _ => unreachable,
            inline else => |class| @sizeOf(class.ElfN().Sym),
        }) * new_symtab_len,
    );
    switch (elf.shndx.symtab_shndx) {
        .UNDEF => {},
        else => |symtab_shndx| try symtab_shndx.node(elf).ensureMinimumSize(
            gpa,
            &elf.mf,
            @sizeOf(u32) * new_symtab_len,
        ),
    }

    const name = parseVersionedSymbolName(opts.name);

    if (name.version != null and name.is_default_version) {
        if (opts.shndx == .UNDEF) {
            return error.UndefinedDefaultVersion;
        }
    }

    const gop = elf.globals_by_name.getOrPutAssumeCapacityAdapted(@as(Symbol.Global.VersionedName, .{
        .name = name.name,
        .version = name.version,
    }), @as(Symbol.Global.VersionedName.Adapter, .{ .elf = elf }));
    const gsi: Symbol.Global.Index = @fromBackingInt(@intCast(gop.index));

    if (gop.found_existing) {
        var force_apply_relocs: bool = false;

        if (name.version != null and name.is_default_version) {
            const default_gop = try elf.default_version_globals.getOrPutAdapted(
                elf.base.comp.gpa,
                name.name,
                @as(Symbol.Global.DefaultVersionAdapter, .{ .elf = elf }),
            );
            if (!default_gop.found_existing) {
                // This symbol is becoming a default version.
                default_gop.key_ptr.* = gsi;
                const name_ref: Section.Merge.Entry.Ref(.strtab) = try .fromString(opts.name, elf);
                switch (elf.symPtr(gsi.ptr(elf).symtab_index)) {
                    inline else => |sym| elf.targetStore(&sym.name, @backingInt(name_ref)),
                }
                force_apply_relocs = true;
            } else if (default_gop.key_ptr.* != gsi) {
                return error.MultipleDefaultVersions;
            }
        }

        elf.mergeGlobalSymbolVisibility(gsi, opts.visibility);

        // There's already a symbol with this name, we just need to potentially set its value, and
        // to update its bind and visibility.
        if (opts.shndx == .UNDEF) {
            // We are not defining the symbol, so we won't set its value and we should only
            // update its bind if it is undefined and we won't weaken it.
            if (!gsi.defined(elf) and
                gsi.ptr(elf).status.bind == .weak and
                opts.bind == .strong)
            {
                elf.setGlobalSymbolBind(gsi, .strong);
            }
        } else if (opts.shndx == .COMMON) {
            assert(opts.node == .none);
            assert(opts.bind == .strong);
            const new_common_align: Alignment = .fromByteUnits(
                std.math.ceilPowerOfTwoAssert(u64, @max(opts.value, 1)),
            );
            const common_gop = try elf.common_globals.getOrPut(gpa, gsi);
            const common_changed: bool = changed: {
                if (!common_gop.found_existing) {
                    common_gop.value_ptr.* = .{
                        .size = opts.size,
                        .@"align" = new_common_align,
                    };
                    break :changed true;
                }
                var changed: bool = false;
                if (new_common_align.compare(.gt, common_gop.value_ptr.@"align")) {
                    common_gop.value_ptr.@"align" = new_common_align;
                    changed = true;
                }
                if (opts.size > common_gop.value_ptr.size) {
                    common_gop.value_ptr.size = opts.size;
                    changed = true;
                }
                break :changed changed;
            };

            const set_value: bool =
                !gsi.defined(elf) or // common definitions override undefined references
                gsi.ptr(elf).status.bind == .weak or // common definitions override weak definitions
                (gsi.ptr(elf).status.is_common and common_changed); // update to new size/alignment

            if (set_value) {
                elf.setGlobalSymbolBind(gsi, .strong);
                switch (elf.ehdrType()) {
                    .REL => try elf.setGlobalSymbolValue(gsi, .{
                        .node = .none,
                        .value = common_gop.value_ptr.@"align".toByteUnits(),
                        .size = common_gop.value_ptr.size,
                        .type = opts.type,
                        .shndx = .COMMON,
                        .is_common = true,
                    }),
                    .DYN, .EXEC => try elf.setGlobalSymbolValue(gsi, .{
                        .node = .none,
                        .value = elf.shndx.bss.vaddr(elf) + try elf.allocNobitsSpace(
                            elf.shndx.bss,
                            common_gop.value_ptr.@"align",
                            common_gop.value_ptr.size,
                        ),
                        .size = common_gop.value_ptr.size,
                        .type = opts.type,
                        .shndx = elf.shndx.bss,
                        .is_common = true,
                    }),
                }
                force_apply_relocs = true;
            }
        } else if (!gsi.defined(elf)) {
            elf.setGlobalSymbolBind(gsi, opts.bind);
            try elf.setGlobalSymbolValue(gsi, .{
                .node = opts.node,
                .value = opts.value,
                .size = opts.size,
                .type = opts.type,
                .shndx = opts.shndx,
                .is_common = false,
            });
            force_apply_relocs = true;
        } else switch (opts.bind) {
            .strong => switch (gsi.ptr(elf).status.bind) {
                .strong => if (gsi.ptr(elf).status.is_common) {
                    // The new definition overrides the common definition.
                    try elf.setGlobalSymbolValue(gsi, .{
                        .node = opts.node,
                        .value = opts.value,
                        .size = opts.size,
                        .type = opts.type,
                        .shndx = opts.shndx,
                        .is_common = false,
                    });
                    force_apply_relocs = true;
                } else {
                    return error.MultipleDefinitions;
                },
                .weak => {
                    elf.setGlobalSymbolBind(gsi, .strong);
                    try elf.setGlobalSymbolValue(gsi, .{
                        .node = opts.node,
                        .value = opts.value,
                        .size = opts.size,
                        .type = opts.type,
                        .shndx = opts.shndx,
                        .is_common = false,
                    });
                    force_apply_relocs = true;
                },
            },
            .weak => {},
        }

        try elf.updateGlobalDynamic(gsi, force_apply_relocs);

        return gsi;
    }

    assert(elf.globals.items.len == @backingInt(gsi));
    assert(elf.globals.addOneAssumeCapacity() == gsi.ptr(elf)); // populated later

    const name_ref: Section.Merge.Entry.Ref(.strtab) = try .fromString(opts.name, elf);

    // Create a symbol in a default state: SHN_UNDEF STB_WEAK STV_DEFAULT. After that we'll populate
    // the correct values using `mergeGlobalSymbolVisibility` and `setGlobalSymbolValue`.
    const sym_index: Symbol.Index = @fromBackingInt(@intCast(elf.symtab.items.len));
    elf.symtab.appendAssumeCapacity(.{
        .node = .none,
        .first_target_reloc = .none,
        .next_sibling = .null,
    });
    switch (elf.shdrPtr(.symtab)) {
        inline else => |shdr, class| {
            const Sym = class.ElfN().Sym;
            // Increase the symtab size...
            const old_size = @as(usize, @sizeOf(Sym)) * @backingInt(sym_index);
            assert(old_size == elf.targetLoad(&shdr.size));
            elf.targetStore(&shdr.size, @intCast(old_size + @sizeOf(Sym)));
            // ...then populate the newly-valid symbol pointer
            const sym = @field(elf.symPtr(sym_index), @tagName(class));
            sym.* = .{
                .name = @backingInt(name_ref),
                .value = 0,
                .size = 0,
                .info = .{ .type = .NOTYPE, .bind = .WEAK },
                .other = .{ .visibility = .DEFAULT },
                .shndx = std.elf.SHN_UNDEF,
            };
            if (elf.targetEndian() != std.lang.Endian.native) {
                std.mem.byteSwap(Sym, sym);
            }
            switch (elf.shndx.symtab_shndx) {
                .UNDEF => {},
                else => |symtab_shndx| {
                    const shndx_size_ptr = &@field(elf.shdrPtr(symtab_shndx), @tagName(class)).size;
                    const shndx_old_size = @as(usize, @sizeOf(u32)) * @backingInt(sym_index);
                    assert(shndx_old_size == elf.targetLoad(shndx_size_ptr));
                    const shndx_new_size = shndx_old_size + @sizeOf(u32);
                    elf.targetStore(shndx_size_ptr, @intCast(shndx_new_size));
                    @memset(symtab_shndx.node(elf).slice(&elf.mf)[shndx_old_size..shndx_new_size], 0);
                },
            }
        },
    }
    gsi.ptr(elf).* = .{
        .status = .{
            .bind = .weak,
            .is_common = false,
            .want_static_value = false,
            .owns_dynsym = false,
            .any_static_target_relocs = false,
            .any_static_relative_target_relocs = false,
            .any_dynamic_target_relocs = false,
        },
        .dynsym_index = 0,
        .symtab_index = sym_index,
        .prev_sibling = .null,
    };

    elf.mergeGlobalSymbolVisibility(gsi, opts.visibility);
    elf.setGlobalSymbolBind(gsi, opts.bind);
    if (opts.shndx == .COMMON) {
        assert(opts.node == .none);
        assert(opts.bind == .strong);
        const common_align: Alignment = .fromByteUnits(
            std.math.ceilPowerOfTwoAssert(u64, @max(opts.value, 1)),
        );
        try elf.common_globals.putNoClobber(gpa, gsi, .{
            .size = opts.size,
            .@"align" = common_align,
        });
        switch (elf.ehdrType()) {
            .REL => try elf.setGlobalSymbolValue(gsi, .{
                .node = .none,
                .value = common_align.toByteUnits(),
                .size = opts.size,
                .type = opts.type,
                .shndx = .COMMON,
                .is_common = true,
            }),
            .DYN, .EXEC => try elf.setGlobalSymbolValue(gsi, .{
                .node = .none,
                .value = elf.shndx.bss.vaddr(elf) + try elf.allocNobitsSpace(
                    elf.shndx.bss,
                    common_align,
                    opts.size,
                ),
                .size = opts.size,
                .type = opts.type,
                .shndx = elf.shndx.bss,
                .is_common = true,
            }),
        }
    } else {
        try elf.setGlobalSymbolValue(gsi, .{
            .node = opts.node,
            .value = opts.value,
            .size = opts.size,
            .type = opts.type,
            .shndx = opts.shndx,
            .is_common = false,
        });
    }

    if (name.version != null and name.is_default_version) {
        const default_gop = try elf.default_version_globals.getOrPutAdapted(
            elf.base.comp.gpa,
            name.name,
            @as(Symbol.Global.DefaultVersionAdapter, .{ .elf = elf }),
        );
        if (!default_gop.found_existing) {
            // This symbol is becoming a default version.
            default_gop.key_ptr.* = gsi;
        } else if (default_gop.key_ptr.* != gsi) {
            return error.MultipleDefaultVersions;
        }
    }

    // We must pass `force_apply_relocs` as `true` here, because even though `gsi` itself was only
    // just created (so there are no relocations targeting it yet), it is possible that another
    // symbol is now an alias of it, in which case that symbol *does* need target relocations to be
    // re-applied.
    try elf.updateGlobalDynamic(gsi, true);

    return gsi;
}

/// Updates the dynsym index associated with the given global symbol; populates that dynsym entry if
/// necessary; removes unnecessary dynamic relocations; creates/removes PLT entries as needed; and
/// creates/removes copy relocations as needed. Put simply, updates all state related to dynamic
/// linking for the given symbol.
///
/// As well as on creation, this function should be called whenever any of the following properties
/// of a global symbol changes:
///
/// * visibility
/// * type
/// * whether a copy relocation is required
/// * whether a PLT entry is required
/// * whether it is defined
/// * whether there is a matching symbol in `dso_globals`
/// * for versioned symbols, whether it is the default symbol version
/// * for unversioned symbols, this symbol's default version in `dso_globals`
///
/// This function may re-apply relocations targeting the global. If the caller has itself performed
/// some operation which requires relocations to be re-applied, it can pass `force_apply_relocs` as
/// `true` to guarantee this function to do so.
fn updateGlobalDynamic(elf: *Elf, orig_gsi: Symbol.Global.Index, force_apply_relocs: bool) Error!void {
    const trace = tracy.trace(@src());
    defer trace.end();

    const gpa = elf.base.comp.gpa;

    const gsi = orig_gsi.resolveAlias(elf);

    trace.addText(gsi.rawName(elf).slice(elf));

    const maybe_alias_gsi = gsi.findAliaser(elf);

    var apply_relocs: bool = force_apply_relocs;

    _ = elf.defined_alias_globals.swapRemove(gsi); // not an alias

    if (maybe_alias_gsi) |alias_gsi| {
        if (gsi.defined(elf) and
            alias_gsi.defined(elf) and
            gsi.ptr(elf).status.bind == .strong and
            alias_gsi.ptr(elf).status.bind == .strong)
        {
            // `gsi` and `alias_gsi` both have strong definitions. For now we've arbitrarily decided
            // that `gsi`'s definition wins, but this needs to cause a "multiple definitions" error!
            try elf.defined_alias_globals.put(gpa, alias_gsi, {});
        } else {
            _ = elf.defined_alias_globals.swapRemove(alias_gsi);
        }

        _ = elf.unknown_globals.swapRemove(alias_gsi);
        if (try elf.deleteOwnedDynsym(alias_gsi)) {
            apply_relocs = true;
        }
    }

    const maybe_dso_global: ?*const DsoGlobals.Symbol = dso_global: {
        if (gsi.defined(elf)) {
            break :dso_global null;
        }
        if (elf.dso_globals.find(gsi.name(elf), gsi.version(elf))) |dso_global| {
            break :dso_global dso_global;
        }
        if (gsi.version(elf) == null) {
            if (elf.dso_globals.findDefaultVersion(gsi.name(elf))) |dso_global| {
                break :dso_global dso_global;
            }
        }
        break :dso_global null;
    };

    const visibility: std.elf.STV, const sym_type: std.elf.STT = switch (elf.symPtr(gsi.ptr(elf).symtab_index)) {
        inline else => |sym| info: {
            // If the symbol is undefined with type `STT_NOTYPE`, but there is a type available in
            // an input DSO, then use that symbol type!
            if (maybe_dso_global) |dso_global| {
                if (elf.targetLoad(&sym.shndx) == std.elf.SHN_UNDEF and
                    elf.targetLoad(&sym.info).type == .NOTYPE and
                    dso_global.type != .NOTYPE)
                {
                    elf.targetStore(&sym.info, .{
                        .type = dso_global.type,
                        .bind = elf.targetLoad(&sym.info).bind,
                    });
                }
            }

            break :info .{
                elf.targetLoad(&sym.other).visibility,
                elf.targetLoad(&sym.info).type,
            };
        },
    };

    const have_dynsym: bool = switch (elf.shndx.dynsym) {
        .UNDEF => false,
        else => switch (visibility) {
            .HIDDEN, .INTERNAL => false,
            // An undefined protected dynamic symbol would be pointless, because protected symbols
            // don't bind to external definitions; so only add to dynsym if we have a definition.
            .PROTECTED => gsi.defined(elf),
            // Executables conventionally do not put symbols in their dynamic symbol table unless a
            // definition is seen, while dynamic libraries just chuck 'em all in.
            .DEFAULT => switch (elf.base.comp.config.output_mode) {
                .Exe => gsi.defined(elf) or maybe_dso_global != null,
                .Lib => true,
                .Obj => unreachable, // we have a dynamic symbol table
            },
        },
    };
    if (!have_dynsym) {
        if (try elf.deleteOwnedDynsym(gsi)) {
            apply_relocs = true;
        }
        if (gsi.ptr(elf).dynsym_index != 0) {
            gsi.ptr(elf).dynsym_index = 0;
            try elf.changed_symtab_index.put(gpa, gsi, {});
        }
        if (maybe_alias_gsi) |alias_gsi| {
            if (alias_gsi.ptr(elf).dynsym_index != 0) {
                alias_gsi.ptr(elf).dynsym_index = 0;
                try elf.changed_symtab_index.put(gpa, alias_gsi, {});
            }
        }

        if (!gsi.defined(elf) and
            gsi.ptr(elf).status.bind == .strong and
            maybe_dso_global == null)
        {
            try elf.unknown_globals.put(gpa, gsi, {});
        } else {
            _ = elf.unknown_globals.swapRemove(gsi);
        }

        if (elf.ehdrType() != .REL) {
            assert(gsi.id().classifyValue(elf) != .dynamic);
        }

        if (try gsi.updateDynamicTargetRelocs(elf)) {
            apply_relocs = true;
        }
        if (maybe_alias_gsi) |alias_gsi| {
            if (try alias_gsi.updateDynamicTargetRelocs(elf)) {
                apply_relocs = true;
            }
        }

        if (apply_relocs) {
            gsi.id().applyTargetRelocs(elf);
            if (maybe_alias_gsi) |alias_gsi| {
                alias_gsi.id().applyTargetRelocs(elf);
            }
        }
        return;
    }

    // We need an owned dynsym entry. We can either reuse an existing one or create a new one.
    const new_dynsym_index: u32 = owned_dynsym_index: {
        if (gsi.ptr(elf).status.owns_dynsym) {
            break :owned_dynsym_index gsi.ptr(elf).dynsym_index;
        }

        // We're going to add a new entry to dynsym; ensure there's space in the relevant sections.
        const dynsym_size: u64, const dynsym_ent_size: u32 = switch (elf.shdrPtr(elf.shndx.dynsym)) {
            inline else => |shdr, class| .{
                elf.targetLoad(&shdr.size),
                @sizeOf(class.ElfN().Sym),
            },
        };
        const need_dynsym_len: u32 = @intCast(@divExact(dynsym_size, dynsym_ent_size) + 1);

        try elf.shndx.dynsym.node(elf).ensureMinimumSize(gpa, &elf.mf, need_dynsym_len * dynsym_ent_size);
        try elf.shndx.gnu_version.node(elf).ensureMinimumSize(gpa, &elf.mf, need_dynsym_len * 2);
        try elf.ensureDynsymHashCapacity(need_dynsym_len);

        // Explicitly reserve space first because that reservation could invalidate the name slice.
        try Section.Merge.Index.dynstr.ensureAdditionalCapacity(.@"1", gsi.name(elf).len, elf);
        const name_ref: Section.Merge.Entry.Ref(.dynstr) =
            .fromStringAssumeCapacity(gsi.name(elf), elf);

        const dynsym_index: u32 = switch (elf.shdrPtr(elf.shndx.dynsym)) {
            inline else => |shdr, class| new_dynsym_index: {
                const Sym = class.ElfN().Sym;

                // Increase the dynamic symbol table size...
                const old_size = elf.targetLoad(&shdr.size);
                elf.targetStore(&shdr.size, old_size + @sizeOf(Sym));
                const dynsym_index: u32 = @intCast(@divExact(old_size, @sizeOf(Sym)));

                // ...and the same for the symbol version table.
                const versym_shdr = @field(elf.shdrPtr(elf.shndx.gnu_version), @tagName(class));
                assert(elf.targetLoad(&versym_shdr.size) == dynsym_index * 2);
                elf.targetStore(&versym_shdr.size, (dynsym_index + 1) * 2);

                // Populate the symbol name (the other fields are set later).
                const sym = @field(elf.dynsymPtr(dynsym_index), @tagName(class));
                elf.targetStore(&sym.name, @backingInt(name_ref));

                break :new_dynsym_index dynsym_index;
            },
        };

        elf.appendDynsymHashEntry(dynsym_index);

        if (gsi.version(elf) != null) {
            try elf.versioned_dynsym_owners.putNoClobber(gpa, dynsym_index, gsi);
        }

        break :owned_dynsym_index dynsym_index;
    };

    gsi.ptr(elf).status.owns_dynsym = true;

    if (gsi.ptr(elf).dynsym_index != new_dynsym_index) {
        gsi.ptr(elf).dynsym_index = new_dynsym_index;
        try elf.changed_symtab_index.put(gpa, gsi, {});
    }
    if (maybe_alias_gsi) |alias_gsi| {
        if (alias_gsi.ptr(elf).dynsym_index != new_dynsym_index) {
            alias_gsi.ptr(elf).dynsym_index = new_dynsym_index;
            try elf.changed_symtab_index.put(gpa, alias_gsi, {});
        }
    }

    // Populate the dynsym info from the symtab.
    switch (elf.dynsymPtr(new_dynsym_index)) {
        inline else => |dynsym, class| {
            const sym = @field(elf.symPtr(gsi.ptr(elf).symtab_index), @tagName(class));
            // No byte swaps needed here because src values are already in target endian.
            dynsym.* = .{
                .name = dynsym.name,
                .value = sym.value,
                .size = sym.size,
                .info = sym.info,
                .other = sym.other,
                .shndx = sym.shndx,
            };
        },
    }

    const need_plt_entry: bool = plt: {
        switch (sym_type) {
            .FUNC, .GNU_IFUNC => {},
            else => {
                // Only functions can have PLT entries.
                break :plt false;
            },
        }
        if (visibility == .PROTECTED) {
            // No need for a PLT entry, since any definition is guaranteed to be defined locally.
            break :plt false;
        }
        if (gsi.defined(elf) and elf.base.comp.config.output_mode == .Exe) {
            // No need for a PLT entry, since there's already a non-preemptible local definition.
            break :plt false;
        }
        break :plt true;
    };
    if (need_plt_entry) {
        if (try elf.ensurePltEntry(gsi)) {
            apply_relocs = true;
        }
    } else if (gsi.pltEntry(elf)) |plt_entry| {
        elf.shndx.rela_plt.relaDeleteOne(elf, plt_entry.rela());
        assert(plt_entry.isDead(elf));
        apply_relocs = true;
    }

    const copy: enum { no, copy_reloc, canonical_plt } = copy: {
        if (elf.base.comp.config.output_mode != .Exe) {
            // Only executables can contain copy relocations.
            break :copy .no;
        }
        if (gsi.defined(elf)) {
            // No need for a copy relocation when there's a local definition (which we know is not
            // preemptible because this is the executable).
            break :copy .no;
        }
        if (!gsi.ptr(elf).status.want_static_value) {
            // Nobody's actually requesting a copy relocation, so no need to make one... unless the
            // alias is actually the one who needs it!
            const alias_gsi = maybe_alias_gsi orelse break :copy .no;
            if (!alias_gsi.ptr(elf).status.want_static_value) break :copy .no;
        }
        if (need_plt_entry) {
            break :copy .canonical_plt;
        }
        const dso_global = maybe_dso_global orelse {
            // We cannot create a copy relocation until we see the symbol in an input DSO.
            break :copy .no;
        };
        if (dso_global.type != .OBJECT) {
            // We can only create copy relocations for `STT_OBJECT` symbols.
            break :copy .no;
        }
        // A copy relocation was requested and is possible!
        break :copy .copy_reloc;
    };
    switch (copy) {
        .no => {
            if (elf.copied_globals.fetchSwapRemove(gsi)) |copied_global_kv| {
                // We previously made a copy relocation, but now have deemed it unnecessary.
                elf.shndx.rela_dyn.relaDeleteOne(elf, copied_global_kv.value.rela_index);
                apply_relocs = true;
            }
            if (!gsi.defined(elf)) {
                // The symbol is undefined, so its value in the symtab should be nonzero iff it has
                // a canonical PLT entry. We don't want one of those, so set the value to 0.
                switch (elf.symPtr(gsi.ptr(elf).symtab_index)) {
                    inline else => |sym| {
                        elf.targetStore(&sym.size, 0);
                        elf.targetStore(&sym.value, 0);
                    },
                }
                switch (elf.dynsymPtr(new_dynsym_index)) {
                    inline else => |sym| {
                        elf.targetStore(&sym.size, 0);
                        elf.targetStore(&sym.value, 0);
                    },
                }
            }
        },
        .copy_reloc => {
            const bss_shndx = try elf.shndx.bss.toSection(elf);
            const dso_global = maybe_dso_global.?;

            try elf.shndx.bss.ensureAligned(elf, dso_global.alignment);

            switch (elf.symPtr(gsi.ptr(elf).symtab_index)) {
                inline else => |sym| elf.targetStore(&sym.size, @intCast(dso_global.size)),
            }
            switch (elf.dynsymPtr(new_dynsym_index)) {
                inline else => |dynsym| elf.targetStore(&dynsym.size, @intCast(dso_global.size)),
            }

            const gop = try elf.copied_globals.getOrPut(gpa, gsi);
            if (!gop.found_existing or
                !dso_global.alignment.check(gop.value_ptr.bss_offset) or
                dso_global.size > gop.value_ptr.bss_size)
            {
                // Either we haven't created this copy relocation yet, or we have but it now needs
                // to be bigger or to have a greater alignment.

                errdefer if (!gop.found_existing) assert(elf.copied_globals.pop().?.key == gsi);

                const bss_offset = try elf.allocNobitsSpace(
                    elf.shndx.bss,
                    dso_global.alignment,
                    dso_global.size,
                );
                const vaddr = elf.shndx.bss.vaddr(elf) + bss_offset;

                const rela_index: Section.RelaIndex = if (gop.found_existing) rela_index: {
                    elf.shndx.rela_dyn.relaSetOffset(elf, gop.value_ptr.rela_index, vaddr);
                    break :rela_index gop.value_ptr.rela_index;
                } else rela_index: {
                    try elf.shndx.rela_dyn.relaEnsureAdditionalCapacity(elf, 1);
                    break :rela_index elf.shndx.rela_dyn.relaAddOneAssumeCapacity(elf, .{
                        .type = .copy(elf),
                        .offset = vaddr,
                        .raw_sym_index = new_dynsym_index,
                        .addend = 0,
                    });
                };

                gop.value_ptr.* = .{
                    .rela_index = rela_index,
                    .bss_offset = bss_offset,
                    .bss_size = dso_global.size,
                };

                // We have added a copy relocation so we now own the canonical address of the symbol.
                switch (elf.symPtr(gsi.ptr(elf).symtab_index)) {
                    inline else => |sym| elf.targetStore(&sym.value, @intCast(vaddr)),
                }
                switch (elf.dynsymPtr(new_dynsym_index)) {
                    inline else => |sym| elf.targetStore(&sym.value, @intCast(vaddr)),
                }
                apply_relocs = true;
            }
            assert(dso_global.alignment.check(gop.value_ptr.bss_offset));
            // For a copy relocation we should also set the shndx to `.bss` in the dynamic symbol
            // table. We don't do it in the symtab, because if we did, `Symbol.Global.Index.defined`
            // would incorrectly believe there was actually a local definition.
            switch (elf.dynsymPtr(new_dynsym_index)) {
                inline else => |dynsym| elf.targetStore(&dynsym.shndx, bss_shndx),
            }
        },
        .canonical_plt => {
            const old_sym_val = gsi.id().value(elf);
            const plt_entry_addr = gsi.pltEntry(elf).?.targetAddr(elf);
            if (old_sym_val != plt_entry_addr) {
                switch (elf.symPtr(gsi.ptr(elf).symtab_index)) {
                    inline else => |sym| {
                        elf.targetStore(&sym.size, 0);
                        elf.targetStore(&sym.value, @intCast(plt_entry_addr));
                    },
                }
                switch (elf.dynsymPtr(new_dynsym_index)) {
                    inline else => |sym| {
                        elf.targetStore(&sym.size, 0);
                        elf.targetStore(&sym.value, @intCast(plt_entry_addr));
                    },
                }
                apply_relocs = true;
            }
        },
    }

    // We couldn't set up the symbol versioning entry until now because it could be affected by the
    // choice of whether we emit a copy relocation.
    {
        const dynsym_versym: std.elf.Versym = versym: {
            // If there's a definition, just use the version in the symbol name.
            if (gsi.defined(elf)) {
                if (gsi.version(elf)) |version| {
                    // We want to add the version to dynstr, but we need to explicitly reserve space
                    // first because that reservation could invalidate the version slice.
                    try Section.Merge.Index.dynstr.ensureAdditionalCapacity(.@"1", version.len, elf);
                    break :versym .{
                        .VERSION = try elf.verdefId(.fromStringAssumeCapacity(gsi.version(elf).?, elf)),
                        .HIDDEN = !gsi.isDefaultDefinition(elf),
                    };
                }
                break :versym .GLOBAL;
            }

            // ...but if it's undefined, we need to consult the matching input DSO global.
            if (maybe_dso_global) |dso_global| {
                if (dso_global.version.unwrap()) |version| break :versym .{
                    .VERSION = try elf.verneedId(
                        dso_global.soname,
                        try .fromString(version.slice(&elf.dso_globals), elf),
                    ),
                    .HIDDEN = false,
                };
            }

            // Otherwise, use `.LOCAL`, unless we emitted a copy relocation or canonical PLT entry,
            // in which case the symbol is technically defined so should be `.GLOBAL`.
            break :versym switch (copy) {
                .no => .LOCAL,
                .copy_reloc, .canonical_plt => .GLOBAL,
            };
        };

        elf.targetStore(&elf.versymSlice()[new_dynsym_index], dynsym_versym);
    }

    if (!gsi.defined(elf) and
        gsi.ptr(elf).status.bind == .strong and
        maybe_dso_global == null)
    {
        try elf.unknown_globals.put(gpa, gsi, {});
    } else {
        _ = elf.unknown_globals.swapRemove(gsi);
    }

    if (try gsi.updateDynamicTargetRelocs(elf)) {
        apply_relocs = true;
    }
    if (maybe_alias_gsi) |alias_gsi| {
        if (try alias_gsi.updateDynamicTargetRelocs(elf)) {
            apply_relocs = true;
        }
    }

    if (apply_relocs) {
        gsi.id().applyTargetRelocs(elf);
        if (maybe_alias_gsi) |alias_gsi| {
            alias_gsi.id().applyTargetRelocs(elf);
        }
    }
}
/// Every call to this function *must* be followed by a call to `updateGlobalDynamic` with the
/// `force_apply_relocs` argument set to `true`. This ensures that the dynamic symbol table is kept
/// up-to-date, unnecessary PLT entries or copy relocations are removed, and that relocations are
/// applied when necessary.
fn setGlobalSymbolValue(elf: *Elf, gsi: Symbol.Global.Index, new: struct {
    node: MappedFile.Node.Index.Optional,
    value: u64,
    size: ?u64,
    type: ?std.elf.STT,
    shndx: Section.Index,
    is_common: bool,
}) Error!void {
    const shndx = try new.shndx.toSection(elf);
    const global_ptr = gsi.ptr(elf);
    const symbol_ptr = global_ptr.symtab_index.ptr(elf);

    if (global_ptr.symtab_index.firstSibling(elf)) |first_sibling| {
        switch (symbol_ptr.next_sibling.unwrap()) {
            .local => {}, // includes `.null`
            .global => |next_gsi| {
                const next_global_ptr = next_gsi.ptr(elf);
                assert(next_global_ptr.prev_sibling.unwrap().global == gsi);
                next_global_ptr.prev_sibling = global_ptr.prev_sibling;
            },
        }
        switch (global_ptr.prev_sibling) {
            else => |prev_sibling| {
                const prev_symbol_ptr = prev_sibling.index(elf).ptr(elf);
                assert(prev_symbol_ptr.next_sibling.unwrap().global == gsi);
                prev_symbol_ptr.next_sibling = symbol_ptr.next_sibling;
            },
            .null => {
                assert(first_sibling.* == gsi.id());
                first_sibling.* = symbol_ptr.next_sibling;
            },
        }
    } else {
        assert(symbol_ptr.next_sibling == Symbol.Id.null);
        assert(global_ptr.prev_sibling == Symbol.Id.null);
    }

    global_ptr.status.is_common = new.is_common;
    symbol_ptr.node = new.node;
    switch (elf.symPtr(global_ptr.symtab_index)) {
        inline else => |sym| {
            elf.targetStore(&sym.value, @intCast(new.value));
            if (new.size) |size| elf.targetStore(&sym.size, @intCast(size));
            elf.targetStore(&sym.shndx, shndx);
            switch (elf.shndx.symtab_shndx) {
                .UNDEF => assert(shndx != std.elf.SHN_XINDEX),
                else => |symtab_shndx| elf.targetStore(
                    @as(*u32, @ptrCast(@alignCast(
                        symtab_shndx.node(elf).slice(&elf.mf)[@as(usize, @sizeOf(u32)) *
                            @backingInt(global_ptr.symtab_index) ..][0..4],
                    ))),
                    switch (shndx) {
                        else => 0,
                        std.elf.SHN_XINDEX => new.shndx.toSectionIndex().?,
                    },
                ),
            }
            if (new.type) |@"type"| {
                const old_bind = elf.targetLoad(&sym.info).bind;
                elf.targetStore(&sym.info, .{
                    .type = @"type",
                    .bind = old_bind,
                });
            }
        },
    }

    if (global_ptr.symtab_index.firstSibling(elf)) |first_sibling| {
        symbol_ptr.next_sibling = first_sibling.*;
        switch (first_sibling.unwrap()) {
            .local => {}, // includes `.null`
            .global => |next_gsi| {
                const next_global_ptr = next_gsi.ptr(elf);
                assert(next_global_ptr.prev_sibling == Symbol.Id.null);
                next_global_ptr.prev_sibling = gsi.id();
            },
        }
        first_sibling.* = gsi.id();
    } else symbol_ptr.next_sibling = .null;
    global_ptr.prev_sibling = .null;
}

fn setGlobalSymbolBind(
    elf: *Elf,
    gsi: Symbol.Global.Index,
    bind: Symbol.Global.Bind,
) void {
    gsi.ptr(elf).status.bind = bind;
    switch (elf.symPtr(gsi.ptr(elf).symtab_index)) {
        inline else => |sym| {
            const old_info = elf.targetLoad(&sym.info);
            elf.targetStore(&sym.info, .{
                .type = old_info.type,
                .bind = switch (old_info.bind) {
                    .LOCAL => .LOCAL, // demoted global
                    else => switch (bind) {
                        .strong => .GLOBAL,
                        .weak => .WEAK,
                    },
                },
            });
        },
    }
}

/// When the same global symbol appears in two inputs---even if one symbol is defined and the other
/// undefined---their visibility values are combined to determine the resulting visibility.
///
/// Every call to this function *must* be followed by a call to `updateGlobalDynamic` since changes
/// to symbol visibility can affect the dynamic symbol table entry.
fn mergeGlobalSymbolVisibility(
    elf: *Elf,
    gsi: Symbol.Global.Index,
    other_visibility: std.elf.STV,
) void {
    const old_visibility: std.elf.STV = switch (elf.symPtr(gsi.ptr(elf).symtab_index)) {
        inline else => |sym| elf.targetLoad(&sym.other).visibility,
    };

    // The new visibility is basically whichever of the old and new is "stricter", with the most
    // strict being INTERNAL, followed by HIDDEN, PROTECTED, DEFAULT.
    const new_visibility: std.elf.STV = switch (old_visibility) {
        .INTERNAL => .INTERNAL,
        .HIDDEN => switch (other_visibility) {
            .INTERNAL => .INTERNAL,
            .HIDDEN, .PROTECTED, .DEFAULT => .HIDDEN,
        },
        .PROTECTED => switch (other_visibility) {
            .INTERNAL => .INTERNAL,
            .HIDDEN => .HIDDEN,
            .PROTECTED, .DEFAULT => .PROTECTED,
        },
        .DEFAULT => switch (other_visibility) {
            .INTERNAL => .INTERNAL,
            .HIDDEN => .HIDDEN,
            .PROTECTED => .PROTECTED,
            .DEFAULT => .DEFAULT,
        },
    };
    switch (elf.symPtr(gsi.ptr(elf).symtab_index)) {
        inline else => |sym| elf.targetStore(
            &sym.other,
            .{ .visibility = new_visibility },
        ),
    }

    if (elf.ehdrType() == .REL) return;

    // We also need to deal with a concept I call "symbol demotion". If a symbol is `STV_HIDDEN` or
    // `STV_INTERNAL`, and we're emitting an ELF module (executable or shared object, as opposed to
    // a relocatable), then the symbol should be "demoted" to binding `STB_LOCAL` in the output.
    // TODO: after the latest batch of refactors, I'm unsure if this logic should be here anymore. I
    // think it should probably live in `updateGlobalDynamic` instead.
    const old_demoted: bool = switch (old_visibility) {
        .INTERNAL, .HIDDEN => true,
        .DEFAULT, .PROTECTED => false,
    };
    const new_demoted: bool = switch (new_visibility) {
        .INTERNAL, .HIDDEN => true,
        .DEFAULT, .PROTECTED => false,
    };
    if (!old_demoted and new_demoted) {
        switch (elf.symPtr(gsi.ptr(elf).symtab_index)) {
            inline else => |sym| elf.targetStore(&sym.info, .{
                .type = elf.targetLoad(&sym.info).type,
                .bind = .LOCAL,
            }),
        }
        elf.moveDemotedGlobal(gsi);
    }
}
/// If a symbol which was STB_GLOBAL/STB_WEAK becomes STB_LOCAL (see `mergeGlobalSymbolVisibility`),
/// the symbol must be moved from the "globals" part of the symtab to the "locals" part, because ELF
/// requires that all STB_LOCAL symbols in a symbol table appear before any global symbols.
fn moveDemotedGlobal(elf: *Elf, gsi: Symbol.Global.Index) void {
    assert(elf.ehdrType() != .REL); // demotion only happens when emitting an ELF module
    const global_ptr = gsi.ptr(elf);
    switch (elf.shdrPtr(.symtab)) {
        inline else => |shdr, class| {
            // `shdr.info` stores the index of the first global symbol. We are going to swap the
            // demoted symbol with that first global symbol, then increment that start index.
            const dest_index: Symbol.Index = @fromBackingInt(elf.targetLoad(&shdr.info));
            const src_index = global_ptr.symtab_index;

            // This global should currently be in the "global symbols" part of the symtab, since our
            // job is to move it *out* of that part:
            assert(@backingInt(src_index) >= @backingInt(dest_index));

            elf.targetStore(&shdr.info, @backingInt(dest_index) + 1);

            if (src_index != dest_index) {
                // The demoted global was not the first global in the symtab, so we need to swap it
                // to its new location.

                const src_sym_ptr = @field(elf.symPtr(src_index), @tagName(class));
                const dest_sym_ptr = @field(elf.symPtr(dest_index), @tagName(class));

                const other_gsi = elf.globalBySym(dest_index);
                assert(other_gsi.ptr(elf).symtab_index == dest_index);

                // First swap the symtab entries...
                std.mem.swap(class.ElfN().Sym, src_sym_ptr, dest_sym_ptr);
                // ...then the `elf.symtab` metadata...
                std.mem.swap(Symbol, src_index.ptr(elf), dest_index.ptr(elf));
                // ...then update the `elf.globals` tracking.
                global_ptr.symtab_index = dest_index;
                other_gsi.ptr(elf).symtab_index = src_index;
            }
        },
    }
}
/// If `gsi` owns a dynsym entry, deletes that entry from the `.dynsym` section and marks `gsi` as
/// no longer owning it. All state depending on the dynamic symbol is also deleted. To keep the
/// dynamic symbol table compact, the last entry in the table is swapped into the place of the
/// removed one (all associated bookkeeping is handled by this function).
///
/// Returns `true` if a PLT entry or copy relocation for the global symbol was removed, indicating
/// that the caller must at some point re-apply relocations targeting `gsi`.
fn deleteOwnedDynsym(elf: *Elf, gsi: Symbol.Global.Index) std.mem.Allocator.Error!bool {
    if (!gsi.ptr(elf).status.owns_dynsym) {
        return false;
    }

    const gpa = elf.base.comp.gpa;

    const dynsym_index = gsi.ptr(elf).dynsym_index;
    assert(dynsym_index != 0);
    gsi.ptr(elf).status.owns_dynsym = false;

    var apply_relocs: bool = false;
    if (elf.copied_globals.fetchSwapRemove(gsi)) |copied_global_kv| {
        elf.shndx.rela_dyn.relaDeleteOne(elf, copied_global_kv.value.rela_index);
        apply_relocs = true;
    }
    if (gsi.pltEntry(elf)) |plt_entry| {
        elf.shndx.rela_plt.relaDeleteOne(elf, plt_entry.rela());
        assert(plt_entry.isDead(elf));
        apply_relocs = true;
    }

    switch (elf.shdrPtr(elf.shndx.dynsym)) {
        inline else => |dynsym_shdr, class| {
            const ent_size = @sizeOf(class.ElfN().Sym);
            assert(elf.targetLoad(&dynsym_shdr.entsize) == ent_size);

            // We're going to decrease the size of `.dynsym`, thereby removing its last index.
            const old_size = elf.targetLoad(&dynsym_shdr.size);
            const new_size = old_size - ent_size;
            const pop_dynsym_index: u32 = @intCast(@divExact(new_size, ent_size));

            elf.popDynsymHashEntry(pop_dynsym_index);

            _ = elf.versioned_dynsym_owners.swapRemove(dynsym_index);

            if (dynsym_index != pop_dynsym_index) {
                // The demoted global wasn't the last entry, so move whatever entry we just
                // truncated out of dynsym into its place.

                const moved_gsi = elf.globalByDynsym(pop_dynsym_index);

                elf.clearDynsymHashEntry(dynsym_index);

                const src_dynsym_ptr = @field(elf.dynsymPtr(pop_dynsym_index), @tagName(class));
                const dest_dynsym_ptr = @field(elf.dynsymPtr(dynsym_index), @tagName(class));

                const versym = elf.versymSlice();

                dest_dynsym_ptr.* = src_dynsym_ptr.*;
                versym[dynsym_index] = versym[pop_dynsym_index];

                moved_gsi.ptr(elf).dynsym_index = @intCast(dynsym_index);

                elf.populateDynsymHashEntry(dynsym_index);

                if (elf.versioned_dynsym_owners.getIndex(pop_dynsym_index)) |map_index| {
                    elf.versioned_dynsym_owners.setKey(map_index, dynsym_index);
                }

                // Since that symbol's dynsym index has changed, we'll have to update any
                // relocation entries targeting it.
                try elf.changed_symtab_index.put(gpa, moved_gsi, {});

                // If `moved_gsi` is a versioned symbol, then it may have an unversioned
                // alias with the same dynsym index.
                if (moved_gsi.version(elf) != null) {
                    if (elf.globalByName(.{
                        .name = moved_gsi.name(elf),
                        .version = null,
                    })) |unversioned_gsi| {
                        if (unversioned_gsi.ptr(elf).dynsym_index == pop_dynsym_index) {
                            assert(!unversioned_gsi.ptr(elf).status.owns_dynsym);
                            unversioned_gsi.ptr(elf).dynsym_index = @intCast(dynsym_index);
                            try elf.changed_symtab_index.put(gpa, unversioned_gsi, {});
                        }
                    }
                }
            }

            // Now that we've given that symbol a new home, actually decrease the section size.
            elf.targetStore(&dynsym_shdr.size, new_size);

            const versym_shdr = @field(elf.shdrPtr(elf.shndx.gnu_version), @tagName(class));
            assert(elf.targetLoad(&versym_shdr.size) == (pop_dynsym_index + 1) * 2);
            elf.targetStore(&versym_shdr.size, pop_dynsym_index * 2);
        },
    }

    return apply_relocs;
}

const Symbol = struct {
    /// The node which this symbol's value is defined relative to. Possible values are:
    /// * `.none` for a SHN_ABS or SHN_COMMON or SHN_UNDEF symbol, *or* a symbol in `.bss`/`.tbss`
    /// * A section (the symbol's value is some vaddr in that section)
    /// * An input section (the symbol's value is some vaddr in that input section)
    /// * A NAV, UAV, or lazy code/data (the symbol's value is exactly the vaddr of that node)
    node: MappedFile.Node.Index.Optional,

    /// The head of a linked list of relocations targeting this symbol.
    first_target_reloc: Reloc.Index,

    /// The next entry in a linked list of symbols.
    /// If `node` is not `.none`, this list contains all symbols within that node.
    /// Otherwise if this is a bss/tbss symbol, this list contains all bss/tbss symbols.
    /// Otherwise this is `.null` for absolute and undefined symbols.
    next_sibling: Symbol.Id,

    const Global = struct {
        status: bitpack struct(u8) {
            /// We cannot reliably recover this information from the symbol table, because symbols
            /// with visibility `STV_HIDDEN` are "demoted" to `STB_LOCAL` binding, yet we must still
            /// consider them strong or weak for the purposes of the link.
            bind: Symbol.Global.Bind,
            is_common: bool,
            /// Initially set to `false`. If a relocation is added which targets this symbol and
            /// wants it to have a statically-known value, this flag is set to signal to
            /// `updateGlobalDynamic` that it may need to create a copy relocation.
            want_static_value: bool,
            /// Every entry in `.dynsym` is "owned" by exactly one `Symbol.Global`. If this flag is
            /// set, then `Symbol.Global.dynsym_index` is non-zero and refers to a dynsym entry
            /// owned by this global. Otherwise, if `Symbol.Global.dynsym_index` is non-zero, this
            /// `Symbol.Global` is an "alias" of a default version of this symbol (e.g. 'foo' is an
            /// alias of 'foo@@version') and `Symbol.Global.dynsym_index` refers to that symbol's
            /// dynsym entry
            owns_dynsym: bool,
            any_static_target_relocs: bool,
            any_static_relative_target_relocs: bool,
            any_dynamic_target_relocs: bool,
            _: u1 = 0,
        },

        dynsym_index: u32,

        /// The current index of the symtab entry for this global symbol.
        symtab_index: Symbol.Index,

        /// The previous entry in the same linked list as `Symbol.next_sibling`. This only exists
        /// for global symbols because local symbols never need to be removed.
        prev_sibling: Symbol.Id,

        /// The logical key of `Elf.globals_by_name`. Although versioned symbol names are stored in
        /// the form "foo@version" or "foo@@version" in the symbol table, it is generally convenient
        /// to consider the name and version as separate values.
        const VersionedName = struct {
            name: []const u8,
            version: ?[]const u8,

            const Adapter = struct {
                elf: *const Elf,
                pub fn eql(ctx: Adapter, lhs_key: VersionedName, _: void, rhs_index: usize) bool {
                    const elf = ctx.elf;
                    const rhs_gsi: Symbol.Global.Index = @fromBackingInt(@intCast(rhs_index));

                    if (!std.mem.eql(u8, lhs_key.name, rhs_gsi.name(elf))) return false;

                    if (lhs_key.version) |lhs_version| {
                        const rhs_version = rhs_gsi.version(elf) orelse return false;
                        return std.mem.eql(u8, lhs_version, rhs_version);
                    } else {
                        return rhs_gsi.version(elf) == null;
                    }
                }
                pub fn hash(ctx: Adapter, key: VersionedName) u32 {
                    _ = ctx;
                    var h: std.hash.Wyhash = .init(0);
                    h.update(key.name);
                    if (key.version) |version| {
                        h.update("@");
                        h.update(version);
                    }
                    return @truncate(h.final());
                }
            };
        };

        const DefaultVersionAdapter = struct {
            elf: *const Elf,
            pub fn eql(
                ctx: DefaultVersionAdapter,
                lhs_name: []const u8,
                rhs_gsi: Symbol.Global.Index,
                _: usize,
            ) bool {
                const elf = ctx.elf;
                return std.mem.eql(u8, lhs_name, rhs_gsi.name(elf));
            }
            pub fn hash(ctx: DefaultVersionAdapter, name: []const u8) u32 {
                _ = ctx;
                return std.array_hash_map.hashString(name);
            }
        };

        const Index = enum(u32) {
            _,

            fn ptr(gsi: Symbol.Global.Index, elf: *const Elf) *Symbol.Global {
                return &elf.globals.items[@backingInt(gsi)];
            }

            fn id(gsi: Symbol.Global.Index) Symbol.Id {
                return .{ .kind = .global, .raw = @intCast(@backingInt(gsi)) };
            }

            fn pltEntry(gsi: Symbol.Global.Index, elf: *const Elf) ?PltEntry {
                const plt_entry: PltEntry = @fromBackingInt(@intCast(
                    elf.plt.getIndex(gsi.resolveAlias(elf)) orelse return null,
                ));
                return if (plt_entry.isDead(elf)) null else plt_entry;
            }

            /// Does not traverse aliases: if 'foo' is an alias for 'foo@@version', then `false`
            /// will be returned for 'foo', even though 'foo@@version' is defined.
            fn defined(gsi: Symbol.Global.Index, elf: *const Elf) bool {
                return gsi.ptr(elf).symtab_index.shndx(elf) != .UNDEF;
            }

            fn rawName(gsi: Symbol.Global.Index, elf: *const Elf) Section.Merge.Entry.Ref(.strtab) {
                return @fromBackingInt(switch (elf.symPtr(gsi.ptr(elf).symtab_index)) {
                    inline else => |sym| elf.targetLoad(&sym.name),
                });
            }
            fn name(gsi: Symbol.Global.Index, elf: *const Elf) []const u8 {
                return parseVersionedSymbolName(gsi.rawName(elf).slice(elf)).name;
            }
            fn version(gsi: Symbol.Global.Index, elf: *const Elf) ?[]const u8 {
                return parseVersionedSymbolName(gsi.rawName(elf).slice(elf)).version;
            }
            fn isDefaultDefinition(gsi: Symbol.Global.Index, elf: *const Elf) bool {
                return parseVersionedSymbolName(gsi.rawName(elf).slice(elf)).is_default_version;
            }

            fn dynsymIndex(gsi: Symbol.Global.Index, elf: *const Elf) ?u32 {
                const dynsym_index = gsi.ptr(elf).dynsym_index;
                if (dynsym_index == 0) {
                    return null;
                } else {
                    return dynsym_index;
                }
            }

            /// One global symbol may be an "alias" of another, which means that the global's value
            /// is defined to be equal to the value of the other. The original global's symbol table
            /// entry is effectively ignored while it is acting as an alias, and it will not own an
            /// entry in the dynamic symbol table.
            ///
            /// This function will return the symbol for which `gsi` is an alias. If `gsi` is not an
            /// alias, then `gsi` itself is returned.
            ///
            /// At the time of writing, there is only one situation in which one global may alias
            /// another: if an unversioned symbol "foo" is undefined, and a default-versioned symbol
            /// "foo@@version" is defined, then "foo" is considered an alias for "foo@@version". We
            /// cannot simply combine the globals, because it is possible that a future incremental
            /// update would cause the globals to become separate again (e.g. due to a definition of
            /// "foo@@version" being replaced with a definition for "foo@version", which is the same
            /// symbol but no longer acting as a default version).
            ///
            /// See also `findAliaser`, which maps in the opposite direction, i.e. given a global,
            /// returns all globals which alias it.
            fn resolveAlias(gsi: Symbol.Global.Index, elf: *const Elf) Symbol.Global.Index {
                if (elf.ehdrType() == .REL) {
                    // It's too early to combine 'foo@@v' with 'foo'---let the final static linker
                    // invocation do that.
                    return gsi;
                }

                if (gsi.version(elf) != null) {
                    // An explicitly versioned symbol is not overriden by a default version.
                    return gsi;
                }

                const default_gsi: Symbol.Global.Index = default_gsi: {
                    if (elf.default_version_globals.getIndexAdapted(
                        gsi.name(elf),
                        @as(Symbol.Global.DefaultVersionAdapter, .{ .elf = elf }),
                    )) |index| {
                        break :default_gsi elf.default_version_globals.keys()[index];
                    }
                    if (elf.dso_globals.findDefaultVersion(gsi.name(elf))) |dso_global| {
                        if (elf.globalByName(.{
                            .name = gsi.name(elf),
                            .version = dso_global.version.unwrap().?.slice(&elf.dso_globals),
                        })) |default_gsi| {
                            break :default_gsi default_gsi;
                        }
                    }
                    return gsi; // no default symbol version exists
                };

                if (!gsi.defined(elf)) {
                    // Always use the default version if the unversioned symbol isn't defined.
                    return default_gsi;
                } else if (!default_gsi.defined(elf)) {
                    // If the unverisoned symbol is defined and the default version is undefined,
                    // then ignore the default version: local definitions always take priority.
                    return gsi;
                }

                // `gsi` and `default_gsi` are both defined: the winner depends on the symbol binds.
                // If both are strong, there will be an error, so the answer doesn't matter. In that
                // case, we arbitrarily choose to consider the versioned symbol the winner. This is
                // useful because it makes it easier for `updateGlobalDynamic` to detect this case
                // and track it in `elf.defined_alias_globals`.
                return switch (gsi.ptr(elf).status.bind) {
                    .strong => switch (default_gsi.ptr(elf).status.bind) {
                        .strong => default_gsi,
                        .weak => gsi,
                    },
                    .weak => default_gsi,
                };
            }

            /// Effectively the opposite of `resolveAlias`; given a global symbol, returns the index
            /// of the single other global which aliases it, if any. The signature of this function
            /// implies that each global may have at most one global which is an alias for it.
            fn findAliaser(gsi: Symbol.Global.Index, elf: *Elf) ?Symbol.Global.Index {
                if (gsi.version(elf) == null) {
                    return null;
                }
                const unversioned_gsi = elf.globalByName(.{
                    .name = gsi.name(elf),
                    .version = null,
                }) orelse {
                    return null;
                };
                assert(unversioned_gsi != gsi);
                if (unversioned_gsi.resolveAlias(elf) == gsi) {
                    return unversioned_gsi;
                }
                return null;
            }

            /// Like `dynsymIndex`, except also returns `null` if `gsi` is the unversioned alias for
            /// a default symbol version. This means that for each dynsym entry, there is exactly
            /// one `Symbol.Global` which will return that dynsym index here.
            fn ownedDynsymIndex(gsi: Symbol.Global.Index, elf: *Elf) ?u32 {
                if (gsi.ptr(elf).status.owns_dynsym) {
                    const dynsym_index = gsi.ptr(elf).dynsym_index;
                    assert(dynsym_index != 0);
                    return dynsym_index;
                }
                return null;
            }

            /// Updates the dynamic relocations associated with relocations targeting `gsi`, adding
            /// or removing them as needed based on the current classification of `gsi`.
            ///
            /// Returns `true` if any relocations were updated, in which case relocations targeting
            /// `gsi` must be re-applied by the caller.
            fn updateDynamicTargetRelocs(gsi: Symbol.Global.Index, elf: *Elf) Error!bool {
                const trace = tracy.trace(@src());
                defer trace.end();

                if (elf.shndx.dynamic == .UNDEF) return false;

                const status = &gsi.ptr(elf).status;
                switch (gsi.id().classifyValue(elf)) {
                    .static => {
                        if (!status.any_dynamic_target_relocs and
                            !status.any_static_relative_target_relocs)
                        {
                            return false;
                        }
                    },
                    .static_relative => {
                        if (!status.any_dynamic_target_relocs and
                            !status.any_static_target_relocs)
                        {
                            return false;
                        }
                    },
                    .dynamic => {
                        if (!status.any_static_target_relocs and
                            !status.any_static_relative_target_relocs)
                        {
                            return false;
                        }
                    },
                }
                status.any_static_target_relocs = false;
                status.any_static_relative_target_relocs = false;
                status.any_dynamic_target_relocs = false;

                var ri = gsi.ptr(elf).symtab_index.ptr(elf).first_target_reloc;
                while (ri != .none) {
                    const reloc = ri.ptr(elf);
                    assert(reloc.target_payload.symbol == gsi.id());
                    try ri.updateDynamicReloc(elf);
                    ri = reloc.next;
                }

                return true;
            }

            const Optional = enum(u32) {
                none = std.math.maxInt(u32),
                _,

                fn wrap(gsi: Symbol.Global.Index) Symbol.Global.Index.Optional {
                    return @bitCast(gsi);
                }
                fn unwrap(ogsi: Symbol.Global.Index.Optional) ?Symbol.Global.Index {
                    return switch (ogsi) {
                        .none => null,
                        _ => @bitCast(ogsi),
                    };
                }
            };
        };

        const Bind = enum(u1) { strong, weak };

        const AddOptions = struct {
            node: MappedFile.Node.Index.Optional,
            name: []const u8,
            lib_name: ?[]const u8 = null,
            value: u64,
            size: u64,
            type: std.elf.STT,
            bind: Symbol.Global.Bind,
            visibility: std.elf.STV,
            shndx: Section.Index,
        };
    };

    /// An index directly into the symtab. These values are not stable (global symbols are sometimes
    /// moved to new locations in the symtab) and therefore should only be used ephemerally.
    ///
    /// Local symbols *do* have stable indices into the symtab; see `Symbol.LocalIndex`.
    ///
    /// For a stable reference to an arbitrary symbol, see `Symbol.Id`.
    const Index = enum(u32) {
        null = 0,
        _,

        fn ptr(si: Symbol.Index, elf: *const Elf) *Symbol {
            return &elf.symtab.items[@backingInt(si)];
        }

        fn shndx(si: Symbol.Index, elf: *const Elf) Section.Index {
            return switch (elf.symPtr(si)) {
                inline else => |sym| .fromSection(elf.targetLoad(&sym.shndx)),
            };
        }

        fn @"type"(si: Symbol.Index, elf: *const Elf) std.elf.STT {
            return switch (elf.symPtr(si)) {
                inline else => |sym| elf.targetLoad(&sym.info).type,
            };
        }

        /// Returns the head of the linked list of symbols containing this symbol.
        fn firstSibling(symbol: Symbol.Index, elf: *const Elf) ?*Symbol.Id {
            const symbol_ptr = symbol.ptr(elf);
            const parent_shndx = parent_shndx: {
                const symbol_ni = symbol_ptr.node.unwrap() orelse switch (symbol.shndx(elf)) {
                    .UNDEF, .ABS, .COMMON => return null,
                    else => |parent_shndx| break :parent_shndx parent_shndx,
                };
                switch (elf.getNode(symbol_ni)) {
                    else => unreachable,
                    .well_known_section,
                    .custom_section,
                    => |parent_shndx| break :parent_shndx parent_shndx,
                    inline .input_section, .merge_section => |si| return &si.ptr(elf).first_symbol,
                    inline .nav, .uav, .lazy_code, .lazy_const_data => |mi| {
                        const zav = mi.zav(elf);
                        return switch (zav.symbol()) {
                            .null => &zav.first_symbol,
                            else => |zav_symbol| &zav_symbol.index().ptr(elf).next_sibling,
                        };
                    },
                }
            };
            // We want the section symbol to remain the first entry, so if it exists treat *its*
            // `next_sibling` as the linked list head.
            const first_symbol = &parent_shndx.ptr(elf).first_symbol;
            const first_index = first_symbol.index(elf);
            return switch (first_index.type(elf)) {
                else => first_symbol,
                .SECTION => &first_index.ptr(elf).next_sibling,
            };
        }
    };

    /// A `Symbol.LocalIndex` is a raw index into the symtab like `Symbol.Index`, but it guarantees
    /// that the symbol in question has STB_LOCAL binding, which guarantees that its symtab index is
    /// stable so can be stored long-term without needing to be updated
    ///
    /// This is because symbols which have STB_LOCAL binding in the output file gain fixed symtab
    /// indices, thanks to a combination of a few factors:
    /// * We never remove STB_LOCAL symbols
    /// * There is no symbol ordering requirement *within* the leading range of STB_LOCAL symbols
    /// * A symbol visibility which demotes a global to STB_LOCAL binding can never be reverted by
    ///   a subsequent operation (different visibilities resolve to the "strictest" one)
    const LocalIndex = enum(u32) {
        null = 0,
        _,

        fn index(lsi: Symbol.LocalIndex) Symbol.Index {
            return @bitCast(lsi);
        }

        fn id(lsi: Symbol.LocalIndex) Symbol.Id {
            return .{ .kind = .local, .raw = @intCast(@backingInt(lsi)) };
        }
    };

    /// Opaque, stable identifier for a symbol. Does not necessarily equal the index into the symtab.
    const Id = bitpack struct(u32) {
        kind: enum(u1) { local, global },
        raw: u31,

        const @"null" = Symbol.LocalIndex.null.id();

        fn unwrap(symbol: Symbol.Id) union(enum) {
            local: Symbol.LocalIndex,
            global: Symbol.Global.Index,
        } {
            return switch (symbol.kind) {
                .local => .{ .local = @fromBackingInt(symbol.raw) },
                .global => .{ .global = @fromBackingInt(symbol.raw) },
            };
        }

        fn toTypeErased(symbol: Symbol.Id) link.File.SymbolId {
            return @bitCast(symbol);
        }
        pub fn fromTypeErased(symbol: link.File.SymbolId) Symbol.Id {
            return @bitCast(symbol);
        }

        fn index(symbol: Symbol.Id, elf: *const Elf) Symbol.Index {
            return switch (symbol.unwrap()) {
                .local => |lsi| lsi.index(),
                .global => |gsi| gsi.ptr(elf).symtab_index,
            };
        }

        /// Returns the `Symbol.Id` which determines the resolved value, size, etc of `s`.
        ///
        /// See `Symbol.Global.Index.resolveAlias` for details.
        fn resolveAlias(symbol: Symbol.Id, elf: *const Elf) Symbol.Id {
            return switch (symbol.unwrap()) {
                .local => |lsi| lsi.id(),
                .global => |gsi| gsi.resolveAlias(elf).id(),
            };
        }

        /// Returns the value of this symbol, or 0 if it is undefined. If the symbol is an undefined
        /// global for which we have emitted a copy relocation, returns the virtual address of that
        /// copy relocation, which the symbol is guaranteed to resolve to at runtime.
        fn value(symbol: Symbol.Id, elf: *const Elf) u64 {
            return switch (elf.symPtr(symbol.resolveAlias(elf).index(elf))) {
                inline else => |sym| elf.targetLoad(&sym.value),
            };
        }

        fn size(symbol: Symbol.Id, elf: *const Elf) u64 {
            return switch (elf.symPtr(symbol.resolveAlias(elf).index(elf))) {
                inline else => |sym| elf.targetLoad(&sym.size),
            };
        }

        fn flushMoved(sym_id: Symbol.Id, elf: *Elf, new_value: u64) void {
            assert(sym_id != Symbol.Id.null);
            const sym_index = sym_id.index(elf);

            switch (elf.symPtr(sym_index)) {
                inline else => |sym| elf.targetStore(&sym.value, @intCast(new_value)),
            }

            switch (sym_id.unwrap()) {
                .local => {},
                .global => |gsi| if (gsi.ownedDynsymIndex(elf)) |dynsym_index| {
                    switch (elf.dynsymPtr(dynsym_index)) {
                        inline else => |sym| elf.targetStore(&sym.value, @intCast(new_value)),
                    }
                },
            }

            sym_id.applyTargetRelocs(elf);

            switch (sym_id.unwrap()) {
                .local => {},
                .global => |gsi| if (gsi.findAliaser(elf)) |alias_gsi| {
                    alias_gsi.id().applyTargetRelocs(elf);
                },
            }
        }

        fn applyTargetRelocs(sym_id: Symbol.Id, elf: *Elf) void {
            const trace = tracy.trace(@src());
            defer trace.end();

            var ri = sym_id.index(elf).ptr(elf).first_target_reloc;
            while (ri != .none) {
                const reloc = ri.ptr(elf);
                assert(reloc.target_payload.symbol == sym_id);
                reloc.apply(elf);
                ri = reloc.next;
            }

            if (elf.got.getIndex(.{ .symbol = sym_id })) |got_index| {
                elf.updateGotEntry(got_index);
            }
            if (elf.got.getIndex(.{ .tpoff = sym_id })) |got_index| {
                elf.updateGotEntry(got_index);
            }
            if (elf.got.getIndex(.{ .tlsgd0 = sym_id })) |got_index| {
                elf.updateGotEntry(got_index);
                elf.updateGotEntry(got_index + 1); // tlsgd1
            }
        }

        /// Returns `true` if the target of `s` has moved, meaning the symbol's value will change at
        /// some point due to a call to `flushMoved`.
        fn hasMoved(symbol: Symbol.Id, elf: *const Elf) bool {
            const resolved = symbol.resolveAlias(elf);
            if (resolved.index(elf).ptr(elf).node.unwrap()) |node| {
                return node.hasMoved(&elf.mf);
            }
            switch (resolved.unwrap()) {
                .local => {},
                .global => |gsi| if (elf.copied_globals.contains(gsi)) {
                    return elf.bss_moved or elf.ni.data.hasMoved(&elf.mf);
                },
            }
            return false;
        }

        fn classifyValue(symbol: Symbol.Id, elf: *const Elf) Symbol.ValueClass {
            const comp = elf.base.comp;

            const resolved_sym = symbol.resolveAlias(elf);

            const symtab_shndx: Section.Index, const visibility: std.elf.STV = switch (elf.symPtr(resolved_sym.index(elf))) {
                inline else => |sym_ptr| .{
                    .fromSection(elf.targetLoad(&sym_ptr.shndx)),
                    elf.targetLoad(&sym_ptr.other).visibility,
                },
            };

            const shndx = switch (resolved_sym.unwrap()) {
                .local => |lsi| shndx: {
                    assert(lsi == .null or symtab_shndx != .UNDEF);
                    assert(visibility == .DEFAULT);
                    break :shndx symtab_shndx;
                },
                .global => |gsi| shndx: {
                    const shndx: Section.Index = s: {
                        if (symtab_shndx == .UNDEF and gsi.dynsymIndex(elf) != null) {
                            // canonical PLT entry?
                            if (resolved_sym.value(elf) != 0) break :s elf.shndx.plt;
                            // copy relocation?
                            if (elf.copied_globals.contains(gsi)) break :s .data;
                        } else {
                            assert(!elf.copied_globals.contains(gsi));
                        }
                        break :s symtab_shndx;
                    };

                    // Check for dynamic symbols before falling into the static path.
                    if (gsi.dynsymIndex(elf) != null and visibility == .DEFAULT) {
                        if (shndx == .UNDEF) {
                            // There is no local definition of this symbol.
                            return .dynamic;
                        } else if (comp.config.output_mode != .Exe) {
                            // There is a local definition, but it is preemptible at runtime.
                            return .dynamic;
                        }
                    }

                    break :shndx shndx;
                },
            };

            if (shndx.hasRuntimeLoadAddress(elf)) {
                // This symbol's value is a virtual address relative to a runtime-known load address.
                return .static_relative;
            }

            return .static;
        }
    };

    const ValueClass = enum {
        /// This symbol's value is guaranteed to equal `sym.value(elf)`.
        static,
        /// This symbol's value is an offset of `sym.value(elf)` from the runtime-known load address of
        /// this DSO (which is position-independent).
        static_relative,
        /// This symbol's definition does not necessarily come from this DSO, so is not known until RTLD
        /// runs. Therefore, a dynamic (runtime) relocation is necessary.
        dynamic,
    };
};

fn globalByName(elf: *const Elf, name: Symbol.Global.VersionedName) ?Symbol.Global.Index {
    const adapter: Symbol.Global.VersionedName.Adapter = .{ .elf = elf };
    const index_raw = elf.globals_by_name.getIndexAdapted(name, adapter) orelse return null;
    return @fromBackingInt(@intCast(index_raw));
}
fn globalBySym(elf: *Elf, sym_index: Symbol.Index) Symbol.Global.Index {
    const name_ref: Section.Merge.Entry.Ref(.strtab) = @fromBackingInt(switch (elf.symPtr(sym_index)) {
        inline else => |sym| elf.targetLoad(&sym.name),
    });
    const name = parseVersionedSymbolName(name_ref.slice(elf));
    return elf.globalByName(.{ .name = name.name, .version = name.version }).?;
}
fn globalByDynsym(elf: *Elf, dynsym_index: u32) Symbol.Global.Index {
    // Versioned symbols have different names in the normal symbol table vs the dynamic symbol
    // table. In those cases, a hash map holds an "override":
    if (elf.versioned_dynsym_owners.get(dynsym_index)) |gsi| {
        assert(gsi.ownedDynsymIndex(elf) == dynsym_index);
        return gsi;
    }
    // For all other symbols, we can just take the name of the dynamic symbol table entry, and look
    // up the global with that name.
    const name_ref: Section.Merge.Entry.Ref(.dynstr) =
        @fromBackingInt(switch (elf.dynsymPtr(dynsym_index)) {
            inline else => |dynsym| elf.targetLoad(&dynsym.name),
        });
    const gsi = elf.globalByName(.{ .name = name_ref.slice(elf), .version = null }).?;
    assert(gsi.ownedDynsymIndex(elf) == dynsym_index);
    return gsi;
}

pub fn symbolForAtom(elf: *Elf, atom: link.File.AtomId) link.File.SymbolId {
    const lsi: Symbol.LocalIndex = switch (elf.getNode(Node.fromAtom(atom))) {
        .deleted,
        .archive,
        .archive_header,
        .archive_input_member,
        .archive_elf_member_header,
        .elf,
        .ehdr,
        .shdr,
        .segment,
        .well_known_section,
        .custom_section,
        .input_section,
        .merge_section,
        .compile_unit_range,
        .zav_range_end,
        .debug_abbrev,
        .debug_addr,
        .eh_frame_cie,
        .eh_frame_fde,
        .eh_frame_footer,
        .debug_frame_cie,
        .debug_frame_fde,
        .debug_str_offsets,
        .debug_info_header,
        .debug_info_qualified_type,
        .debug_info_const,
        .debug_info_global,
        .debug_info_func,
        .debug_info_decl,
        .debug_info_module,
        .debug_info_module_header,
        .debug_info_footer,
        .debug_line_header,
        .debug_line_func,
        .debug_rnglists_header,
        .debug_rnglists_compile_unit,
        .debug_rnglists_module,
        => unreachable,
        inline .nav, .uav, .lazy_code, .lazy_const_data => |mi| mi.zav(elf).symbol(),
    };
    return lsi.id().toTypeErased();
}
pub fn lazySymbol(elf: *Elf, lazy: link.File.LazySymbol) link.Error!link.File.SymbolId {
    return elf.lazySymbolInner(lazy) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return elf.base.comp.link_diags.fail("failed to write output file: {t}", .{elf.mf.io_err.?}),
    };
}
fn lazySymbolInner(elf: *Elf, lazy: link.File.LazySymbol) Error!link.File.SymbolId {
    const comp = elf.base.comp;
    const gpa = comp.gpa;

    try elf.nodes.ensureUnusedCapacity(gpa, 2); // parent_ni, node
    try elf.lazy.getPtr(lazy.kind).map.ensureUnusedCapacity(gpa, 1);

    const gop = elf.lazy.getPtr(lazy.kind).map.getOrPutAssumeCapacity(lazy.ty);
    if (!gop.found_existing) {
        const shndx: Section.Index, const sym_type: std.elf.STT = switch (lazy.kind) {
            .code => .{ .text, .FUNC },
            .const_data => .{ .rodata, .OBJECT },
        };
        const shndx_ni = shndx.node(elf);
        const alignment: Alignment = switch (lazy.kind) {
            .code => a: {
                const target = comp.getTarget();
                break :a .fromIp(switch (comp.root_mod.optimize_mode) {
                    .debug, .safe, .fast => target_util.defaultFunctionAlignment(target),
                    .small => target_util.minFunctionAlignment(target),
                });
            },
            .const_data => .@"1",
        };
        const parent_ni = switch (lazy.kind) {
            .code => try Zav.Range.getOrCreate(elf, shndx_ni, .compile_unit_ranges, alignment),
            .const_data => shndx_ni,
        };
        try shndx.ensureAligned(elf, alignment);
        const node = elf.addNodeAssumeCapacity(
            try parent_ni.addFloatingChild(gpa, &elf.mf, .{
                .alignment = alignment,
            }),
            switch (lazy.kind) {
                .code => .{ .lazy_code = @fromBackingInt(@intCast(gop.index)) },
                .const_data => .{ .lazy_const_data = @fromBackingInt(@intCast(gop.index)) },
            },
        );
        var name_buf: [std.fmt.count("__lazy_const_data_{d}", .{std.math.maxInt(u32)})]u8 = undefined;
        const name = std.mem.print(&name_buf, "__lazy_{t}_{d}", .{ lazy.kind, gop.index }) catch
            unreachable;
        gop.value_ptr.* = .{
            .first_symbol = .null,
            .first_reloc = .none,
        };
        _ = try elf.addLocalSymbol(.{
            .node = .wrap(node),
            .name = name,
            .value = 0,
            .size = 0,
            .type = sym_type,
            .shndx = shndx,
        });
        elf.base.comp.link_prog_node.increaseEstimatedTotalItems(1);
    }
    return gop.value_ptr.first_symbol.toTypeErased();
}
pub const ExternSymbolOpts = struct {
    name: []const u8,
    lib_name: ?[]const u8,
    type: std.elf.STT,
    linkage: std.lang.GlobalLinkage = .strong,
    visibility: std.lang.SymbolVisibility = .default,
};
pub fn externSymbol(elf: *Elf, opts: ExternSymbolOpts) link.Error!link.File.SymbolId {
    const diags = &elf.base.comp.link_diags;
    return (elf.externSymbolInner(opts) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return diags.fail("failed to write output file: {t}", .{elf.mf.io_err.?}),
    }).toTypeErased();
}
fn externSymbolInner(elf: *Elf, opts: ExternSymbolOpts) Error!Symbol.Id {
    const gsi = elf.addGlobalSymbol(.{
        .node = .none,
        .name = opts.name,
        .lib_name = opts.lib_name,
        .value = 0,
        .size = 0,
        .type = opts.type,
        .bind = switch (opts.linkage) {
            .strong => .strong,
            .weak => .weak,
        },
        .visibility = switch (opts.visibility) {
            .default => .DEFAULT,
            .hidden => .HIDDEN,
            .protected => .PROTECTED,
        },
        .shndx = .UNDEF,
    }) catch |err| switch (err) {
        error.MultipleDefinitions => unreachable, // shndx is undef
        error.MultipleDefaultVersions => unreachable, // shndx is undef
        error.UndefinedDefaultVersion => return elf.base.comp.link_diags.fail(
            "symbol {q} specifies default version without defining it",
            .{opts.name},
        ),
        else => |e| return e,
    };
    return gsi.id();
}
pub fn addAtomReloc(
    elf: *Elf,
    atom: link.File.AtomId,
    offset: u64,
    target: link.File.SymbolId,
    addend: i64,
    @"type": MachineRelocType,
) link.Error!void {
    return elf.addReloc(
        Node.fromAtom(atom),
        offset,
        .{ .symbol = .fromTypeErased(target) },
        addend,
        @"type",
    );
}
pub fn addReloc(
    elf: *Elf,
    node: MappedFile.Node.Index,
    offset: u64,
    target: Reloc.Target,
    addend: i64,
    @"type": MachineRelocType,
) link.Error!void {
    const diags = &elf.base.comp.link_diags;
    elf.ensureUnusedRelocCapacity(node, 1) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return diags.fail("failed to write output file: {t}", .{elf.mf.io_err.?}),
    };
    elf.addRelocAssumeCapacity(node, offset, target, addend, @"type") catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return diags.fail("failed to write output file: {t}", .{elf.mf.io_err.?}),
        error.UnknownRelocation => unreachable, // codegen bug
        error.NonStaticRelocation => unreachable, // codegen bug
        error.UnimplementedRelocation => unreachable, // codegen bug (asking Elf2 for a relocation it does not support)
    };
}
pub fn navSymbol(elf: *Elf, nav_index: InternPool.Nav.Index) link.Error!link.File.SymbolId {
    const diags = &elf.base.comp.link_diags;
    const zcu = elf.base.comp.zcu.?;
    const ip = &zcu.intern_pool;
    const nav = ip.getNav(nav_index);
    if (nav.getExtern(ip)) |@"extern"| {
        return elf.externSymbol(.{
            .name = @"extern".name.toSlice(ip),
            .lib_name = @"extern".lib_name.toSlice(ip),
            .type = elf.navType(nav.resolved.?),
            .linkage = @"extern".linkage,
            .visibility = @"extern".visibility,
        });
    }
    const nmi = elf.navMapIndex(zcu, nav_index) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return diags.fail("failed to write output file: {t}", .{elf.mf.io_err.?}),
    };
    return nmi.zav(elf).symbol().id().toTypeErased();
}
pub fn relocSymAddr(elf: *Elf, reloc_info: link.File.RelocInfo) link.Error!void {
    try elf.addReloc(
        switch (reloc_info.parent) {
            .none => unreachable,
            .atom_index => |atom_id| Node.fromAtom(atom_id),
            .debug_output => |debug_output| debug_output.dwarf2.info_writer.node,
        },
        reloc_info.offset,
        .{ .symbol = .fromTypeErased(reloc_info.target) },
        reloc_info.addend,
        .absAddr(elf),
    );
}
pub fn uavSymbol(
    elf: *Elf,
    pt: Zcu.PerThread,
    uav_val: InternPool.Index,
    uav_align: InternPool.Alignment,
) link.Error!link.File.SymbolId {
    _ = pt;
    const diags = &elf.base.comp.link_diags;
    const umi = elf.uavMapIndex(uav_val, uav_align) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return diags.fail("failed to write output file: {t}", .{elf.mf.io_err.?}),
    };
    return umi.zav(elf).symbol().id().toTypeErased();
}

pub fn open(
    arena: std.mem.Allocator,
    comp: *Compilation,
    path: std.Build.Cache.Path,
    options: link.File.OpenOptions,
) !*Elf {
    return create(arena, comp, path, options);
}
pub fn createEmpty(
    arena: std.mem.Allocator,
    comp: *Compilation,
    path: std.Build.Cache.Path,
    options: link.File.OpenOptions,
) !*Elf {
    return create(arena, comp, path, options);
}
fn create(
    arena: std.mem.Allocator,
    comp: *Compilation,
    path: std.Build.Cache.Path,
    options: link.File.OpenOptions,
) !*Elf {
    const io = comp.io;
    const target = &comp.root_mod.resolved_target.result;
    assert(target.ofmt == .elf);
    const class: std.elf.CLASS = switch (target.ptrBitWidth()) {
        0...32 => .@"32",
        33...64 => .@"64",
        else => return error.UnsupportedELFArchitecture,
    };
    const data: std.elf.DATA = switch (target.cpu.arch.endian()) {
        .little => .@"2LSB",
        .big => .@"2MSB",
    };
    const osabi: std.elf.OSABI = switch (target.os.tag) {
        else => .NONE, // might be changed to `.GNU` by `checkInputIdent`
        .freestanding, .other => .STANDALONE,
        .netbsd => .NETBSD,
        .illumos => .SOLARIS,
        .freebsd, .ps4 => .FREEBSD,
        .openbsd => .OPENBSD,
        .cuda => .CUDA,
        .amdhsa => .AMDGPU_HSA,
    };
    const @"type": EhdrType = switch (comp.config.output_mode) {
        .Exe => if (comp.config.pie or target.os.tag == .haiku) .DYN else .EXEC,
        .Lib => switch (comp.config.link_mode) {
            .static => .REL,
            .dynamic => .DYN,
        },
        .Obj => .REL,
    };
    const machine = EhdrMachine.fromElf(target.toElfMachine()) orelse {
        std.debug.panic("TODO(Elf2): add support for target machine '{t}'", .{target.toElfMachine()});
    };
    const maybe_interp = switch (comp.config.link_mode) {
        .static => null,
        .dynamic => switch (comp.config.output_mode) {
            .Exe => target.dynamic_linker.get(),
            .Lib => if (comp.root_mod.resolved_target.is_explicit_dynamic_linker)
                target.dynamic_linker.get()
            else
                null,
            .Obj => null,
        },
    };

    const elf = try arena.create(Elf);
    elf.* = .{
        .base = .{
            .tag = .elf2,

            .comp = comp,
            .emit = path,

            .file = null,
            .gc_sections = false,
            .print_gc_sections = false,
            .build_id = .none,
            .allow_shlib_undefined = false,
            .stack_size = 0,
        },
        .options = options,
        .mf = .init,
        .ehdr_fields = .{
            .class = class,
            .type = @"type",
            .machine = machine,
        },
        .ni = .{
            .elf = undefined,
            .ehdr = undefined,
            .shdr = undefined,
            .rodata = undefined,
            .phdr = undefined,
            .text = undefined,
            .data = undefined,
            .data_rel_ro = undefined,
            .tls = .none,
            .gnu_eh_frame = .none,
        },
        .archive = null,
        .nodes = .empty,
        .shdrs = .empty,
        .phdrs = &.{},
        .shndx = .{
            .got = .UNDEF,
            .got_plt = .UNDEF,
            .plt = .UNDEF,
            .plt_sec = .UNDEF,
            .dynsym = .UNDEF,
            .dynstr = .UNDEF,
            .dynamic = .UNDEF,
            .hash = .UNDEF,
            .tdata = .UNDEF,
            .rela_dyn = .UNDEF,
            .rela_plt = .UNDEF,
            .gnu_version = .UNDEF,
            .gnu_version_d = .UNDEF,
            .gnu_version_r = .UNDEF,
            .debug_abbrev = .UNDEF,
            .debug_addr = .UNDEF,
            .eh_frame_hdr = .UNDEF,
            .eh_frame = .UNDEF,
            .debug_frame = .UNDEF,
            .debug_info = .UNDEF,
            .debug_line = .UNDEF,
            .debug_rnglists = .UNDEF,
            .debug_str_offsets = .UNDEF,
            .bss = .UNDEF,
            .tbss = .UNDEF,
            .init_array = .UNDEF,
            .fini_array = .UNDEF,
            .preinit_array = .UNDEF,
            .symtab_shndx = .UNDEF,
        },
        .dynamic = .{
            .flags = 0,
            .flags_1 = 0,
            .rpath = .empty,
            .soname = .empty,
        },
        .symtab = .empty,
        .globals = .empty,
        .globals_by_name = .empty,
        .default_version_globals = .empty,
        .unknown_globals = .empty,
        .defined_alias_globals = .empty,
        .copied_globals = .empty,
        .common_globals = .empty,
        .versioned_dynsym_owners = .empty,
        .verdef = .empty,
        .verneed = .empty,
        .last_verneed_file_index = 0,
        // This is initially 2 because that is the first user-defined version index.
        // 0 and 1 are reserved for `VER_NDX_LOCAL` and `VER_NDX_GLOBAL`.
        .next_version_id = 2,
        .dso_globals = .{
            .string_bytes = .empty,
            .symbols = .empty,
            .default_sym_vers = .empty,
        },

        .bss_moved = false,
        .section_first_target_reloc = .empty,

        .init_array_priorities = try .create(arena),
        .fini_array_priorities = try .create(arena),

        .got = .empty,
        .plt = .empty,
        .plt_first_reloc = .none,
        .eh_frame_hdr_first_reloc = .none,
        .needed = .empty,
        .inputs = .empty,
        .input_pending_index = 0,
        .input_sections = .empty,
        .input_section_pending_index = 0,
        .merge_sections = .empty,
        .zav_ranges = comptime .initFill(.empty),
        .one_shot_fixups = .empty,
        .navs = .empty,
        .uavs = .empty,
        .lazy = comptime .initFill(.{
            .map = .empty,
            .pending_index = 0,
        }),
        .pending_uavs = .empty,
        .relocs = .empty,
        .got_relocs = .empty,
        .tls_size_relocs = .empty,
        .section_by_name = .empty,
        .changed_symtab_index = .empty,
        .textrel_count = 0,
        .entry_gsi = undefined,

        .dwarf = .init(&elf.base, switch (comp.config.debug_format) {
            .strip => .@"32", // for .eh_frame
            .dwarf => |v| v,
            .code_view, .nsdi => unreachable,
        }),
        .debug_abbrev_first_target_reloc = .none,
        .debug_addr_first_target_reloc = .none,
        .debug_addr_relocs = .empty,
        .debug_frame_cie_first_target_reloc = .none,
        .debug_info_header_first_reloc = .none,
        .debug_line_header_first_target_reloc = .none,
        .debug_line_header_first_reloc = .none,
        .debug_line_str_msi = undefined,
        .debug_rnglists_header_first_target_reloc = .none,
        .debug_rnglists_compile_unit_relocs = .empty,
        .debug_str_msi = undefined,
        .debug_str_offsets_first_target_reloc = .none,
        .debug_str_offsets_relocs = .empty,
        .debug_consts = .empty,
        .debug_globals = .empty,
        .debug_funcs = .empty,
        .debug_decls = .empty,

        .overflowed_reloc_count = 0,
        .misaligned_reloc_count = 0,
        .illegal_dynamic_type_reloc_count = 0,
        .illegal_dynamic_section_reloc_count = 0,

        .const_prog_node = .none,
        .input_prog_node = .none,
    };
    errdefer elf.base.destroy();

    const file = try path.root_dir.handle.createFile(io, path.sub_path, .{
        .read = true,
        .permissions = link.File.determinePermissions(comp.config.output_mode, comp.config.link_mode),
    });
    elf.base.file = file;
    try elf.mf.map(comp.gpa, io, file);

    try elf.initHeaders(arena, class, data, osabi, @"type", machine, maybe_interp);
    return elf;
}

pub fn deinit(elf: *Elf) void {
    const gpa = elf.base.comp.gpa;
    elf.mf.deinit(gpa);
    elf.nodes.deinit(gpa);
    elf.shdrs.deinit(gpa);
    gpa.free(elf.phdrs);
    elf.symtab.deinit(gpa);
    elf.globals.deinit(gpa);
    elf.globals_by_name.deinit(gpa);
    elf.default_version_globals.deinit(gpa);
    elf.unknown_globals.deinit(gpa);
    elf.defined_alias_globals.deinit(gpa);
    elf.copied_globals.deinit(gpa);
    elf.common_globals.deinit(gpa);
    elf.versioned_dynsym_owners.deinit(gpa);
    elf.verdef.deinit(gpa);
    elf.verneed.deinit(gpa);
    elf.dso_globals.string_bytes.deinit(gpa);
    elf.dso_globals.symbols.deinit(gpa);
    elf.dso_globals.default_sym_vers.deinit(gpa);
    elf.section_first_target_reloc.deinit(gpa);
    elf.got.deinit(gpa);
    elf.plt.deinit(gpa);
    elf.needed.deinit(gpa);
    for (elf.inputs.items) |input| if (input.member) |m| gpa.free(m);
    elf.inputs.deinit(gpa);
    elf.input_sections.deinit(gpa);
    for (elf.merge_sections.values()) |*merge_section| merge_section.deinit(gpa);
    elf.merge_sections.deinit(gpa);
    for (&elf.zav_ranges.values) |*zav_range| zav_range.deinit(gpa);
    elf.one_shot_fixups.deinit(gpa);
    elf.navs.deinit(gpa);
    elf.uavs.deinit(gpa);
    for (&elf.lazy.values) |*lazy| lazy.map.deinit(gpa);
    elf.pending_uavs.deinit(gpa);
    elf.relocs.deinit(gpa);
    elf.got_relocs.deinit(gpa);
    elf.tls_size_relocs.deinit(gpa);
    elf.section_by_name.deinit(gpa);
    elf.changed_symtab_index.deinit(gpa);

    elf.dwarf.deinit();
    elf.debug_addr_relocs.deinit(gpa);
    elf.debug_rnglists_compile_unit_relocs.deinit(gpa);
    elf.debug_str_offsets_relocs.deinit(gpa);
    elf.debug_consts.deinit(gpa);
    elf.debug_globals.deinit(gpa);
    elf.debug_funcs.deinit(gpa);
    elf.debug_decls.deinit(gpa);

    elf.* = undefined;
}

fn initHeaders(
    elf: *Elf,
    arena: std.mem.Allocator,
    class: std.elf.CLASS,
    data: std.elf.DATA,
    osabi: std.elf.OSABI,
    @"type": EhdrType,
    machine: EhdrMachine,
    maybe_interp: ?[]const u8,
) Error!void {
    const comp = elf.base.comp;
    const gpa = comp.gpa;

    const is_archive = comp.config.output_mode == .Lib and comp.config.link_mode == .static;
    const have_dynamic = switch (@"type") {
        .REL => false,
        .EXEC => comp.config.link_mode == .dynamic,
        .DYN => true,
    };
    const have_eh_frame = machine == .X86_64 and comp.config.any_unwind_tables;
    const have_self_hosted_debug_info = machine == .X86_64 and switch (comp.config.debug_format) {
        .strip => false,
        .dwarf => comp.zcu != null and !comp.config.use_llvm,
        .code_view, .nsdi => unreachable,
    };
    const addr_align: Alignment = switch (class) {
        .NONE, _ => unreachable,
        .@"32" => .@"4",
        .@"64" => .@"8",
    };

    // Minimum alignment for an arbitrarily-chosen set of "large" nodes in the file (e.g. common
    // sections), to allow `MappedFile` to perform operations more efficiently. The downside to
    // using `elf.mf.flags.block_size` is that it causes outputs to be potentially unreproducible
    // across host filesystems, so in the future we may want to set this to `.@"1"` when using a
    // build mode that requires reproducibility.
    //
    // It can be handy to temporarily set this to `.@"1"` when working on the linker, because it
    // prevents alignment bugs from being hidden by your filesystem's block alignment.
    const node_block_align = elf.mf.flags.block_size;

    const plt: PltInfo = .fromMachine(machine);

    const shnum: u32 = shnum: {
        var shnum: u32 = 1; // reserved ("null") shdr
        shnum += 1; // .symtab
        shnum += 1; // .shstrtab
        shnum += 1; // .strtab
        shnum += @intFromBool(maybe_interp != null); // .interp
        shnum += 1; // .rodata
        shnum += 1; // .text
        shnum += 1; // .data
        shnum += 1; // .bss
        shnum += @intFromBool(comp.config.any_non_single_threaded); // .tdata
        shnum += @intFromBool(comp.config.any_non_single_threaded); // .tbss
        shnum += 1; // .data.rel.ro
        if (have_dynamic) {
            shnum += 1; // .dynamic
            shnum += 1; // .dynstr
            shnum += 1; // .dynsym
            shnum += 1; // .hash
            shnum += 1; // .gnu.version
            shnum += 1; // .gnu.version_d
            shnum += 1; // .gnu.version_r
            shnum += 1; // .rela.dyn
            shnum += 1; // .rela.plt
        }
        if (have_eh_frame) {
            shnum += @intFromBool(@"type" != .REL); // .eh_frame_hdr
            shnum += 1; // .eh_frame
        }
        if (have_self_hosted_debug_info) {
            shnum += 1; // .debug_abbrev
            shnum += 1; // .debug_addr
            shnum += @intFromBool(!comp.config.any_unwind_tables); // .debug_frame
            shnum += 1; // .debug_info
            shnum += 1; // .debug_line
            shnum += 1; // .debug_line_str
            shnum += 1; // .debug_rnglists
            shnum += 1; // .debug_str
            shnum += 1; // .debug_str_offsets
        }
        if (@"type" != .REL) {
            shnum += 1; // .got
            shnum += @intFromBool(plt.got_plt != null); // .got.plt
            shnum += 1; // .plt
            shnum += @intFromBool(plt.plt_sec != null); // .plt_sec
        }
        break :shnum shnum;
    };

    const phndx: struct {
        phdr: u32,
        interp: u32,
        rodata: u32,
        text: u32,
        /// On most targets this is `undefined`, but on machines where JUMP_SLOT relocations write
        /// directly to the PLT, we place the PLT in its own segment in order to avoid making the
        /// general data segment RWX.
        plt: u32,
        data: u32,
        tls: u32,
        dynamic: u32,
        relro: u32,
        gnu_eh_frame: u32,
        gnu_stack: u32,
    }, const phnum: u32 = ph: {
        switch (@"type") {
            .REL => break :ph .{ undefined, 0 },
            .EXEC, .DYN => {},
        }
        var phnum: u32 = 0;
        break :ph .{
            .{
                .phdr = phndx: {
                    defer phnum += 1;
                    break :phndx phnum;
                },
                .interp = if (maybe_interp) |_| phndx: {
                    defer phnum += 1;
                    break :phndx phnum;
                } else undefined,
                .rodata = phndx: {
                    defer phnum += 1;
                    break :phndx phnum;
                },
                .text = phndx: {
                    defer phnum += 1;
                    break :phndx phnum;
                },
                .plt = if (plt.got_plt == null) phndx: {
                    defer phnum += 1;
                    break :phndx phnum;
                } else undefined,
                // `data` must be assigned after all other loadable segments so that it has the last
                // phndx of the loadable segments. This causes `updateSegmentLoadAddresses` to put
                // that segment's virtual address after the others, which is a de-facto requirement
                // on SPARC. More details are in a comment in `updateSegmentLoadAddresses`.
                .data = phndx: {
                    defer phnum += 1;
                    break :phndx phnum;
                },
                .tls = if (comp.config.any_non_single_threaded) phndx: {
                    defer phnum += 1;
                    break :phndx phnum;
                } else undefined,
                .dynamic = if (have_dynamic) phndx: {
                    defer phnum += 1;
                    break :phndx phnum;
                } else undefined,
                .relro = phndx: {
                    defer phnum += 1;
                    break :phndx phnum;
                },
                .gnu_eh_frame = if (have_eh_frame) phndx: {
                    defer phnum += 1;
                    break :phndx phnum;
                } else undefined,
                .gnu_stack = phndx: {
                    defer phnum += 1;
                    break :phndx phnum;
                },
            },
            // (I don't actually want the trailing comma below, but a `zig fmt` bug forces it.)
            phnum,
        };
    };

    // NOBITS sections don't contribute nodes.
    const nobits_shnum: u32 =
        @as(u32, 1) + @intFromBool(comp.config.any_non_single_threaded);

    const expected_merge_sections_len = @as(usize, 2) + // .shstrtab, .strtab
        @intFromBool(have_dynamic) + // .dynstr
        @as(usize, if (have_self_hosted_debug_info) 2 else 0); // .debug_line_str, .debug_str
    const expected_nodes_len =
        @as(usize, if (is_archive) 3 else 0) + // .archive, .archive_header, .archive_elf_member_header
        3 + // `.elf`, `.ehdr`, and `.shdr` nodes
        (shnum - 1 - nobits_shnum) + // -1 because the SHN_UNDEF shdr does not have a `.section` node
        (phnum -| 1) + // -1 because the GNU_STACK phdr does not have a `.segment` node
        expected_merge_sections_len +
        @intFromBool(have_eh_frame and @"type" != .REL); // eh_frame_footer

    try elf.nodes.ensureTotalCapacity(gpa, expected_nodes_len);
    try elf.shdrs.ensureTotalCapacity(gpa, shnum - 1); // -1 to exclude SHN_UNDEF
    elf.phdrs = try gpa.alloc(MappedFile.Node.Index.Optional, phnum);
    try elf.symtab.ensureTotalCapacity(gpa, 1);
    try elf.section_first_target_reloc.ensureUnusedCapacity(gpa, 3); // .got_plt, .eh_frame, .got
    try elf.merge_sections.ensureUnusedCapacity(gpa, expected_merge_sections_len);
    try elf.section_by_name.ensureUnusedCapacity(gpa, shnum - 1); // -1 to exclude SHN_UNDEF

    if (is_archive) {
        const archive_ni = elf.addNodeAssumeCapacity(.root, .archive);

        const archive_header_ni = elf.addNodeAssumeCapacity(
            try archive_ni.addOnlyHeaderChild(gpa, &elf.mf, .{
                // We intentionally do not set `.alignment = .@"2"` here, because the string table data
                // in this node does not need to have an aligned length. (This node's offset is aligned
                // regardless by virtue of it being a header.)
                .size = std.elf.ARMAG.len + @sizeOf(std.elf.ar_hdr),
                // The archive header uses 'next_moved' events to resize the "//" member, so that it
                // absorbs all padding between `archive_header_ni` and the actual object file members.
                .enable_next_moved = true,
                .next_moved = true,
            }),
            .archive_header,
        );
        const archive_header_slice = archive_header_ni.slice(&elf.mf);
        @memcpy(archive_header_slice[0..std.elf.ARMAG.len], std.elf.ARMAG);
        const strtab_ar_hdr: *std.elf.ar_hdr = @ptrCast(archive_header_slice[std.elf.ARMAG.len..]);
        strtab_ar_hdr.* = .{
            .ar_name = std.elf.STRNAME.*,
            .ar_date = @splat(' '),
            .ar_uid = @splat(' '),
            .ar_gid = @splat(' '),
            .ar_mode = @splat(' '),
            .ar_size = undefined, // populated by `flushNextMoved` for `archive_header_ni`
            .ar_fmag = std.elf.ARFMAG.*,
        };

        elf.ni.elf = elf.addNodeAssumeCapacity(try archive_ni.addOnlyFooterChild(gpa, &elf.mf, .{
            .alignment = node_block_align.max(.@"2"),
            .bubbles_moved = false,
            .resized = true, // ensure that this node's `ar_hdr.ar_size` is updated at least once
        }), .elf);

        const elf_ar_hdr_ni = elf.addNodeAssumeCapacity(
            try archive_ni.addFooterChildBefore(gpa, &elf.mf, .wrap(elf.ni.elf), .{
                .alignment = .@"2",
                .size = @sizeOf(std.elf.ar_hdr),
            }),
            .archive_elf_member_header,
        );

        // Must be populated before we call `populateArchiveMemberName` below.
        elf.archive = .{
            .ni = archive_ni,
            .header_ni = archive_header_ni,
            .elf_member_header_ni = elf_ar_hdr_ni,

            .elf_member_too_big = false,
            .strtab_member_too_big = false,
        };

        const elf_ar_hdr: *std.elf.ar_hdr = @ptrCast(elf_ar_hdr_ni.slice(&elf.mf));
        elf_ar_hdr.* = .{
            .ar_name = undefined, // populated below
            .ar_date = "0           ".*,
            .ar_uid = "0     ".*,
            .ar_gid = "0     ".*,
            .ar_mode = "644     ".*,
            .ar_size = undefined, // populated by `flushResized` for the `.elf` node
            .ar_fmag = std.elf.ARFMAG.*,
        };
        // After this call returns, `elf_ar_hdr` is invalidated.
        try elf.populateArchiveMemberName(elf_ar_hdr, try arena.print("{s}_zcu.o", .{comp.root_name}));
    } else elf.ni.elf = elf.addNodeAssumeCapacity(.root, .elf);

    const entsize: struct { ph: u32, sh: u32 } = switch (class) {
        .NONE, _ => unreachable,
        inline else => |ct_class| .{
            .ph = @sizeOf(ct_class.ElfN().Phdr),
            .sh = @sizeOf(ct_class.ElfN().Shdr),
        },
    };

    // We want to create the segment nodes *before* the ehdr, because the ehdr should go inside of
    // the rodata segment. Although to my knowledge neither ELF nor any ELF-based OS strictly
    // requires this, it is highly conventional and therefore sometimes relied upon.
    if (@"type" != .REL) {
        // This node will contain the ehdr, which must be at the start of the ELF file, so this
        // node must itself be a header of the `.elf` node.
        elf.ni.rodata = elf.addNodeAssumeCapacity(try elf.ni.elf.addOnlyHeaderChild(gpa, &elf.mf, .{
            // Must be at least `addr_align` for `elf.ni.phdr` to be placed inside this node
            .alignment = node_block_align.max(addr_align),
            .moved = true,
            .bubbles_moved = false, // see loadable segment handling in `flushMoved`
        }), .{ .segment = phndx.rodata });
        elf.phdrs[phndx.rodata] = .wrap(elf.ni.rodata);

        elf.ni.phdr = elf.addNodeAssumeCapacity(try elf.ni.rodata.addFloatingChild(gpa, &elf.mf, .{
            .size = @as(u64, phnum) * entsize.ph,
            .alignment = addr_align, // keep in sync with `elf.ni.rodata` alignment above
            .moved = true,
            .resized = true,
        }), .{ .segment = phndx.phdr });
        elf.phdrs[phndx.phdr] = .wrap(elf.ni.phdr);

        elf.ni.text = elf.addNodeAssumeCapacity(try elf.ni.elf.addFloatingChild(gpa, &elf.mf, .{
            .alignment = node_block_align,
            .moved = true,
            .bubbles_moved = false, // see loadable segment handling in `flushMoved`
        }), .{ .segment = phndx.text });
        elf.phdrs[phndx.text] = .wrap(elf.ni.text);

        elf.ni.data = elf.addNodeAssumeCapacity(try elf.ni.elf.addFloatingChild(gpa, &elf.mf, .{
            // Must be at least `addr_align` for `elf.ni.data_rel_ro` to be placed inside this node
            .alignment = node_block_align.max(addr_align),
            .moved = true,
            .bubbles_moved = false, // see loadable segment handling in `flushMoved`
        }), .{ .segment = phndx.data });
        elf.phdrs[phndx.data] = .wrap(elf.ni.data);

        if (plt.got_plt == null) elf.phdrs[phndx.plt] = .wrap(elf.addNodeAssumeCapacity(
            try elf.ni.elf.addFloatingChild(gpa, &elf.mf, .{
                .alignment = node_block_align,
                .moved = true,
                .bubbles_moved = false, // see loadable segment handling in `flushMoved`
            }),
            .{ .segment = phndx.plt },
        ));

        elf.ni.data_rel_ro = elf.addNodeAssumeCapacity(try elf.ni.data.addFloatingChild(gpa, &elf.mf, .{
            // Must be at least `addr_align` for the `PT_DYNAMIC` node to be placed inside this one
            // later (if `have_dynamic_section`). Keep in sync with `elf.ni.data` alignment above.
            .alignment = node_block_align.max(addr_align),
            .moved = true,
        }), .{ .segment = phndx.relro });
        elf.phdrs[phndx.relro] = .wrap(elf.ni.data_rel_ro);

        if (comp.config.any_non_single_threaded) {
            elf.ni.tls = .wrap(elf.addNodeAssumeCapacity(
                try elf.ni.rodata.addFloatingChild(gpa, &elf.mf, .{
                    .alignment = node_block_align,
                    .moved = true,
                    .bubbles_moved = false, // see TLS segment handling in `flushMoved`
                }),
                .{ .segment = phndx.tls },
            ));
            elf.phdrs[phndx.tls] = elf.ni.tls;
        }

        elf.phdrs[phndx.gnu_stack] = .none;
    } else {
        elf.ni.rodata = elf.ni.elf;
        elf.ni.text = elf.ni.elf;
        elf.ni.data = elf.ni.elf;
        elf.ni.data_rel_ro = elf.ni.elf;
        if (comp.config.any_non_single_threaded) {
            elf.ni.tls = .wrap(elf.ni.elf);
        }
    }

    switch (class) {
        .NONE, _ => unreachable,
        inline else => |ct_class| {
            const ElfN = ct_class.ElfN();
            // In loadable modules, the ehdr goes in the rodata segment, as described above.
            const parent_ni = switch (@"type") {
                .REL => elf.ni.elf,
                .DYN, .EXEC => elf.ni.rodata,
            };
            elf.ni.ehdr = elf.addNodeAssumeCapacity(try parent_ni.addOnlyHeaderChild(gpa, &elf.mf, .{
                .size = @sizeOf(ElfN.Ehdr),
                .alignment = addr_align,
            }), .ehdr);

            const ehdr: *ElfN.Ehdr = @ptrCast(@alignCast(elf.ni.ehdr.slice(&elf.mf)));
            ehdr.ident = .{
                .class = class,
                .data = data,
                .version = 1,
                .osabi = osabi,
                .abiversion = 0,
            };
            ehdr.type = @"type".toElf();
            ehdr.machine = machine.toElf();
            ehdr.version = 1;
            ehdr.entry = 0;
            ehdr.phoff = 0;
            ehdr.shoff = 0;
            ehdr.flags = switch (machine) {
                .AARCH64 => .{ .int = 0 },
                .LOONGARCH => .{ .loongarch = .{
                    .base_abi_modifier = switch (comp.getTarget().abi.float()) {
                        .soft => .s,
                        .hard32 => .f,
                        .hard64 => .d,
                    },
                    .abi_extension = .base,
                    .abi_version = 1,
                } },
                .SPARCV9 => .{ .sparc = .{
                    .mm = .rmo,
                    .ext = .{
                        .@"32plus" = false,
                        .sun_us1 = false,
                        .hal_r1 = false,
                        .sun_us3 = false,
                        .le_data = false,
                    },
                } },
                .X86_64 => .{ .int = 0 },
                .PPC64, .RISCV => @panic(@tagName(machine)),
            };
            ehdr.ehsize = @sizeOf(ElfN.Ehdr);
            ehdr.phentsize = @sizeOf(ElfN.Phdr);
            ehdr.phnum = @min(phnum, std.elf.PN_XNUM);
            ehdr.shentsize = @sizeOf(ElfN.Shdr);
            ehdr.shnum = 1; // Only the SHN_UNDEF shdr initially---will be incremented by `addSection`
            ehdr.shstrndx = std.elf.SHN_UNDEF;
            if (elf.targetEndian() != std.lang.Endian.native) std.mem.byteSwap(ElfN.Ehdr, ehdr);
        },
    }

    elf.ni.shdr = elf.addNodeAssumeCapacity(try elf.ni.elf.addFloatingChild(gpa, &elf.mf, .{
        .size = 1 * entsize.sh, // as above, only the null shdr initially
        .alignment = addr_align,
        .moved = true,
        .resized = true,
    }), .shdr);

    switch (class) {
        .NONE, _ => unreachable,
        inline else => |ct_class| {
            const ElfN = ct_class.ElfN();
            const target_endian = elf.targetEndian();

            if (@"type" != .REL) {
                // Initially we will give every `PT_LOAD` segment the base address. They will be
                // moved to non-overlapping addresses by `updateSegmentLoadAddresses`.
                const base_vaddr: u64 = elf.baseLoadableSegmentVAddr();

                // All `PT_LOAD` segments are given this `.@"align"`. However, to avoid bloating the
                // binary, their *nodes* are not aligned to this boundary---ELF only requires that
                // ecah segment's address equals its file offset modulo this alignment, not that its
                // file offset is actually aligned to this boundary. This property is maintained by
                // the segment virtual address space allocation logic.
                const page_align = elf.targetPageAlign();

                // We will populate elements in this slice (by index). The `PT_LOAD` segments are
                // actually `PT_NULL` for now, because we initialize `filesz` and `memsz` to zero.
                // Any which end up non-empty will have their size populated (and their type set to
                // `PT_LOAD`) by the segment virtual address space allocation logic.
                const phdr: []ElfN.Phdr = @ptrCast(@alignCast(
                    elf.ni.phdr.slice(&elf.mf)[0 .. @as(usize, @sizeOf(ElfN.Phdr)) * phnum],
                ));

                phdr[phndx.phdr] = .{
                    .type = .PHDR,
                    .offset = 0,
                    .vaddr = 0,
                    .paddr = 0,
                    .filesz = 0,
                    .memsz = 0,
                    .flags = .{ .R = true },
                    .@"align" = @intCast(elf.ni.phdr.alignment(&elf.mf).toByteUnits()),
                };

                if (maybe_interp) |_| phdr[phndx.interp] = .{
                    .type = .INTERP,
                    .offset = 0,
                    .vaddr = 0,
                    .paddr = 0,
                    .filesz = 0,
                    .memsz = 0,
                    .flags = .{ .R = true },
                    .@"align" = 1,
                };

                phdr[phndx.rodata] = .{
                    .type = .NULL,
                    .offset = 0,
                    .vaddr = @intCast(base_vaddr),
                    .paddr = @intCast(base_vaddr),
                    .filesz = 0,
                    .memsz = 0,
                    .flags = .{ .R = true },
                    .@"align" = @intCast(page_align.toByteUnits()),
                };

                phdr[phndx.text] = .{
                    .type = .NULL,
                    .offset = 0,
                    .vaddr = @intCast(base_vaddr),
                    .paddr = @intCast(base_vaddr),
                    .filesz = 0,
                    .memsz = 0,
                    .flags = .{ .R = true, .X = true },
                    .@"align" = @intCast(page_align.toByteUnits()),
                };

                phdr[phndx.data] = .{
                    .type = .NULL,
                    .offset = 0,
                    .vaddr = @intCast(base_vaddr),
                    .paddr = @intCast(base_vaddr),
                    .filesz = 0,
                    .memsz = 0,
                    .flags = .{ .R = true, .W = true },
                    .@"align" = @intCast(page_align.toByteUnits()),
                };

                if (plt.got_plt == null) phdr[phndx.plt] = .{
                    .type = .NULL,
                    .offset = 0,
                    .vaddr = @intCast(base_vaddr),
                    .paddr = @intCast(base_vaddr),
                    .filesz = 0,
                    .memsz = 0,
                    .flags = .{ .R = true, .W = true, .X = true },
                    .@"align" = @intCast(page_align.toByteUnits()),
                };

                if (elf.ni.tls.unwrap()) |tls_segment_ni| phdr[phndx.tls] = .{
                    .type = .TLS,
                    .offset = 0,
                    .vaddr = 0,
                    .paddr = 0,
                    .filesz = 0,
                    .memsz = 0,
                    .flags = .{ .R = true },
                    .@"align" = @intCast(tls_segment_ni.alignment(&elf.mf).toByteUnits()),
                };

                if (have_dynamic) phdr[phndx.dynamic] = .{
                    .type = .DYNAMIC,
                    .offset = 0,
                    .vaddr = 0,
                    .paddr = 0,
                    .filesz = 0,
                    .memsz = 0,
                    .flags = .{ .R = true, .W = true },
                    .@"align" = @intCast(addr_align.toByteUnits()),
                };

                phdr[phndx.relro] = .{
                    .type = .GNU_RELRO,
                    .offset = 0,
                    .vaddr = 0,
                    .paddr = 0,
                    .filesz = 0,
                    .memsz = 0,
                    .flags = .{ .R = true },
                    .@"align" = @intCast(elf.ni.data_rel_ro.alignment(&elf.mf).toByteUnits()),
                };

                if (have_eh_frame) phdr[phndx.gnu_eh_frame] = .{
                    .type = .GNU_EH_FRAME,
                    .offset = 0,
                    .vaddr = 0,
                    .paddr = 0,
                    .filesz = @sizeOf(Dwarf.EhFrameHdr),
                    .memsz = @sizeOf(Dwarf.EhFrameHdr),
                    .flags = .{ .R = true },
                    .@"align" = 4,
                };

                phdr[phndx.gnu_stack] = .{
                    .type = .GNU_STACK,
                    .offset = 0,
                    .vaddr = 0,
                    .paddr = 0,
                    .filesz = 0,
                    .memsz = @intCast(elf.options.stack_size orelse 0),
                    .flags = .{ .R = true, .W = true },
                    .@"align" = 1,
                };

                if (target_endian != std.lang.Endian.native) {
                    std.mem.byteSwapAllElements(ElfN.Phdr, phdr);
                }
            }

            const sh_undef: *ElfN.Shdr = @ptrCast(@alignCast(elf.ni.shdr.slice(&elf.mf)));
            sh_undef.* = .{
                .name = @backingInt(Section.Merge.Entry.Ref(.shstrtab).empty),
                .type = .NULL,
                .flags = .{ .shf = .{} },
                .addr = 0,
                .offset = 0,
                .size = if (shnum < std.elf.SHN_LORESERVE) 0 else shnum,
                .link = 0,
                .info = if (phnum < std.elf.PN_XNUM) 0 else phnum,
                .addralign = 0,
                .entsize = 0,
            };
            if (target_endian != std.lang.Endian.native) std.mem.byteSwap(ElfN.Shdr, sh_undef);

            elf.symtab.addOneAssumeCapacity().* = .{
                .node = .none,
                .first_target_reloc = .none,
                .next_sibling = .null,
            };
            assert(.symtab == try elf.addSection(elf.ni.elf, .{
                .name = "", // can't be set until shstrtab merge section exists
                .type = .SYMTAB,
                .size = @sizeOf(ElfN.Sym) * 1,
                .addralign = addr_align,
                .entsize = @sizeOf(ElfN.Sym),
                .node_align = node_block_align,
                .link = @backingInt(Section.Index.strtab),
                .info = 1, // index of first non-local symbol
                .node_tag = .custom,
            }));
            const symtab_null = @field(elf.symPtr(.null), @tagName(ct_class));
            symtab_null.* = .{
                .name = @backingInt(Section.Merge.Entry.Ref(.strtab).empty),
                .value = 0,
                .size = 0,
                .info = .{ .type = .NOTYPE, .bind = .LOCAL },
                .other = .{ .visibility = .DEFAULT },
                .shndx = std.elf.SHN_UNDEF,
            };
            if (target_endian != std.lang.Endian.native) std.mem.byteSwap(ElfN.Sym, symtab_null);

            const ehdr = @field(elf.ehdrPtr(), @tagName(ct_class));
            ehdr.shstrndx = ehdr.shnum;
        },
    }
    assert(.shstrtab == try elf.addSection(elf.ni.elf, .{
        .name = "", // can't be set until shstrtab merge section exists
        .type = .STRTAB,
        .size = 1,
        .entsize = 1,
        .node_align = node_block_align,
        .node_tag = .custom,
    }));
    assert(.shstrtab == try Section.Merge.getOrCreateAssumeCapacity(.shstrtab, .strtab, .@"1", elf));
    try Section.Index.symtab.rename(elf, ".symtab");
    try Section.Index.shstrtab.rename(elf, ".shstrtab");

    assert(.strtab == try elf.addSection(elf.ni.elf, .{
        .name = ".strtab",
        .type = .STRTAB,
        .size = 1,
        .entsize = 1,
        .node_align = node_block_align,
        .node_tag = .custom,
    }));
    assert(.strtab == try Section.Merge.getOrCreateAssumeCapacity(.strtab, .strtab, .@"1", elf));

    assert(.rodata == try elf.addSection(elf.ni.rodata, .{
        .name = ".rodata",
        .flags = .{ .ALLOC = true },
        .node_align = node_block_align,
        .node_tag = .well_known,
    }));
    assert(.text == try elf.addSection(elf.ni.text, .{
        .name = ".text",
        .flags = .{ .ALLOC = true, .EXECINSTR = true },
        .node_align = node_block_align,
        .node_tag = .well_known,
    }));
    assert(.data == try elf.addSection(elf.ni.data, .{
        .name = ".data",
        .flags = .{ .WRITE = true, .ALLOC = true },
        .node_align = node_block_align,
        .node_tag = .well_known,
    }));
    assert(.data_rel_ro == try elf.addSection(elf.ni.data_rel_ro, .{
        .name = ".data.rel.ro",
        .flags = .{ .WRITE = true, .ALLOC = true },
        .node_align = node_block_align,
        .node_tag = .well_known,
    }));

    elf.shndx.bss = try elf.addSection(elf.ni.data, .{
        .name = ".bss",
        .type = .NOBITS,
        .flags = .{ .WRITE = true, .ALLOC = true },
        .node_tag = null,
    });

    if (@"type" != .REL) {
        elf.shndx.got = try elf.addSection(elf.ni.data_rel_ro, .{
            .name = ".got",
            .type = .PROGBITS,
            // Reserve space for the reserved words, populated later.
            .size = switch (machine) {
                .AARCH64, .PPC64, .RISCV => @panic(@tagName(machine)),
                .X86_64 => 3 * elf.targetPtrSize(),
                .LOONGARCH, .SPARCV9 => elf.targetPtrSize(),
            },
            .flags = .{ .WRITE = true, .ALLOC = true },
            .addralign = addr_align,
            .entsize = @intCast(addr_align.toByteUnits()),
            .node_tag = .custom,
        });
        {
            const init_plt_size = plt.entry_size * plt.header_entries;
            if (plt.got_plt) |got_plt| {
                const got_plt_segment_ni = if (elf.options.z_now) elf.ni.data_rel_ro else elf.ni.data;
                elf.shndx.got_plt = try elf.addSection(got_plt_segment_ni, .{
                    .name = ".got.plt",
                    .type = .PROGBITS,
                    .flags = .{ .WRITE = true, .ALLOC = true },
                    .size = got_plt.header_entries * elf.targetPtrSize(),
                    .addralign = addr_align,
                    .entsize = @intCast(addr_align.toByteUnits()),
                    .node_tag = .custom,
                });
                elf.shndx.plt = try elf.addSection(elf.ni.text, .{
                    .name = ".plt",
                    .type = .PROGBITS,
                    .flags = .{ .ALLOC = true, .EXECINSTR = true },
                    .size = plt.@"align".forward(init_plt_size),
                    .addralign = plt.@"align",
                    .node_align = node_block_align,
                    .node_tag = .custom,
                });
            } else {
                elf.shndx.plt = try elf.addSection(elf.phdrs[phndx.plt].unwrap().?, .{
                    .name = ".plt",
                    .type = .PROGBITS,
                    .flags = .{ .ALLOC = true, .WRITE = true, .EXECINSTR = true },
                    .size = plt.@"align".forward(init_plt_size),
                    .addralign = plt.@"align",
                    .node_align = node_block_align,
                    .node_tag = .custom,
                });
            }
            // And the award for most annoying PLT requirement goes to SPARC, which decided that the
            // whole table should have a greater alignment than the size of the individual entries,
            // hence this bullshit:
            if (plt.@"align".forward(init_plt_size) != init_plt_size) {
                switch (elf.shdrPtr(elf.shndx.plt)) {
                    inline else => |shdr| elf.targetStore(&shdr.size, init_plt_size),
                }
            }
        }
        if (plt.plt_sec != null) elf.shndx.plt_sec = try elf.addSection(elf.ni.text, .{
            .name = ".plt.sec",
            .flags = .{ .ALLOC = true, .EXECINSTR = true },
            .addralign = plt.@"align",
            .node_align = node_block_align,
            .node_tag = .well_known,
        });
        if (maybe_interp) |interp| {
            const interp_ni = elf.addNodeAssumeCapacity(
                try elf.ni.rodata.addFloatingChild(gpa, &elf.mf, .{
                    .size = interp.len + 1,
                    .moved = true,
                    .resized = true,
                }),
                .{ .segment = phndx.interp },
            );
            elf.phdrs[phndx.interp] = .wrap(interp_ni);

            const sec_interp_shndx = try elf.addSection(interp_ni, .{
                .name = ".interp",
                .type = .PROGBITS,
                .flags = .{ .ALLOC = true },
                .size = @intCast(interp.len + 1),
                .node_tag = .custom,
            });
            const sec_interp = sec_interp_shndx.node(elf).slice(&elf.mf);
            @memcpy(sec_interp[0..interp.len], interp);
            sec_interp[interp.len] = 0;
        }
        if (have_dynamic) {
            assert(elf.ni.data_rel_ro.alignment(&elf.mf).compare(.gte, addr_align));
            const dynamic_ni = elf.addNodeAssumeCapacity(
                try elf.ni.data_rel_ro.addFloatingChild(gpa, &elf.mf, .{
                    .alignment = addr_align,
                    .moved = true,
                }),
                .{ .segment = phndx.dynamic },
            );
            elf.phdrs[phndx.dynamic] = .wrap(dynamic_ni);

            const dynstr_shndx = try elf.addSection(elf.ni.rodata, .{
                .name = ".dynstr",
                .type = .STRTAB,
                .flags = .{ .ALLOC = true },
                .size = 1,
                .entsize = 1,
                .node_align = node_block_align,
                .node_tag = .custom,
            });
            assert(.dynstr ==
                try Section.Merge.getOrCreateAssumeCapacity(dynstr_shndx, .strtab, .@"1", elf));
            elf.shndx.dynstr = dynstr_shndx;

            switch (class) {
                .NONE, _ => unreachable,
                inline else => |ct_class| {
                    const Sym = ct_class.ElfN().Sym;
                    elf.shndx.dynsym = try elf.addSection(elf.ni.rodata, .{
                        .name = ".dynsym",
                        .type = .DYNSYM,
                        .flags = .{ .ALLOC = true },
                        .size = @sizeOf(Sym) * 1,
                        .link = dynstr_shndx.toSectionIndex().?,
                        .info = 1,
                        .addralign = addr_align,
                        .entsize = @sizeOf(Sym),
                        .node_align = node_block_align,
                        .node_tag = .custom,
                    });
                    const dynsym_null = @field(elf.dynsymPtr(0), @tagName(ct_class));
                    dynsym_null.* = .{
                        .name = @backingInt(Section.Merge.Entry.Ref(.dynstr).empty),
                        .value = 0,
                        .size = 0,
                        .info = .{ .type = .NOTYPE, .bind = .LOCAL },
                        .other = .{ .visibility = .DEFAULT },
                        .shndx = std.elf.SHN_UNDEF,
                    };
                    if (elf.targetEndian() != std.lang.Endian.native) std.mem.byteSwap(
                        Sym,
                        dynsym_null,
                    );
                },
            }
            const rela_size: std.elf.Word = switch (class) {
                .NONE, _ => unreachable,
                inline else => |ct_class| @sizeOf(ct_class.ElfN().Rela),
            };
            elf.shndx.rela_dyn = try elf.addSection(elf.ni.rodata, .{
                .name = ".rela.dyn",
                .type = .RELA,
                .flags = .{ .ALLOC = true },
                .link = elf.shndx.dynsym.toSectionIndex().?,
                .addralign = addr_align,
                .entsize = rela_size,
                .node_align = node_block_align,
                .node_tag = .custom,
            });
            elf.shndx.rela_plt = try elf.addSection(elf.ni.rodata, .{
                .name = ".rela.plt",
                .type = .RELA,
                .flags = .{ .ALLOC = true, .INFO_LINK = true },
                .link = elf.shndx.dynsym.toSectionIndex().?,
                .info = (if (plt.got_plt != null) elf.shndx.got_plt else elf.shndx.plt)
                    .toSectionIndex().?,
                .addralign = addr_align,
                .entsize = rela_size,
                .node_align = node_block_align,
                .node_tag = .custom,
            });
            elf.shndx.dynamic = try elf.addSection(dynamic_ni, .{
                .name = ".dynamic",
                .type = .DYNAMIC,
                .flags = .{ .ALLOC = true, .WRITE = true },
                .link = dynstr_shndx.toSectionIndex().?,
                .entsize = @intCast(addr_align.toByteUnits() * 2),
                .addralign = addr_align,
                .node_tag = .custom,
            });

            elf.shndx.gnu_version = try elf.addSection(elf.ni.rodata, .{
                .name = ".gnu.version",
                .type = .GNU_VERSYM,
                .flags = .{ .ALLOC = true },
                .size = @sizeOf(std.elf.Versym), // "null" dynsym entry
                .link = elf.shndx.dynsym.toSectionIndex().?,
                .addralign = .@"2",
                .entsize = @sizeOf(std.elf.Versym),
                .node_tag = .custom,
            });
            elf.targetStore(&elf.versymSlice()[0], .LOCAL); // "null" dynsym entry

            elf.shndx.gnu_version_d = try elf.addSection(elf.ni.rodata, .{
                .name = ".gnu.version_d",
                .type = .GNU_VERDEF,
                .flags = .{ .ALLOC = true },
                .link = elf.shndx.dynstr.toSectionIndex().?,
                // It's completely undocumented outside of source code, but `sh_info` for this
                // section must hold the number of `Verdef` entries.
                .info = 1,
                .addralign = .@"4",
                .size = @sizeOf(VerdefEntry), // "file" entry
                .node_tag = .custom,
            });
            {
                const base_version_name: []const u8 = elf.options.soname orelse comp.root_name;
                const base_version_name_ref: Section.Merge.Entry.Ref(.dynstr) =
                    try .fromString(base_version_name, elf);
                const entry_ptr = &elf.verdefSlice()[0];
                entry_ptr.* = .{
                    .def = .{
                        .version = 1,
                        .flags = std.elf.VER_FLG_BASE,
                        .ndx = .GLOBAL,
                        .cnt = 1,
                        .hash = std.elf.hash.calculate(base_version_name),
                        .aux = @offsetOf(VerdefEntry, "aux"),
                        .next = 0,
                    },
                    .aux = .{
                        .name = @backingInt(base_version_name_ref),
                        .next = 0,
                    },
                };
                if (elf.targetEndian() != std.lang.Endian.native) {
                    std.mem.byteSwap(VerdefEntry, entry_ptr);
                }
            }

            elf.shndx.gnu_version_r = try elf.addSection(elf.ni.rodata, .{
                .name = ".gnu.version_r",
                .type = .GNU_VERNEED,
                .flags = .{ .ALLOC = true },
                .link = elf.shndx.dynstr.toSectionIndex().?,
                // It's completely undocumented outside of source code, but `sh_info` for this
                // section must hold the number of `Verneed` entries.
                .info = 0,
                .addralign = .@"4",
                .size = 0,
                .node_tag = .custom,
            });

            switch (elf.targetDynsymHashInfo()) {
                inline else => |info| {
                    elf.shndx.hash = try elf.addSection(elf.ni.rodata, .{
                        .name = ".hash",
                        .type = .HASH,
                        .flags = .{ .ALLOC = true },
                        .link = elf.shndx.dynsym.toSectionIndex().?,
                        // It's unclear what value is correct for the alignment. binutils uses 8 everywhere,
                        // while lld uses 4 everywhere (but lld lacks support for the alpha/s390x special
                        // case). Matching the hash word (= entry) size seems like the actually sane choice,
                        // and is what mold does too.
                        .addralign = .fromByteUnits(@sizeOf(info.Int())),
                        // initially: nbucket = 8 + nchain = 1
                        .size = @sizeOf(info.Header()) + @sizeOf(info.Int()) * (8 + 1),
                        .node_tag = .custom,
                    });
                    const hash_slice: []align(@sizeOf(info.Int())) u8 = @alignCast(elf.shndx.hash.node(elf).slice(&elf.mf));
                    const header: *info.Header() = @ptrCast(hash_slice[0..@sizeOf(info.Header())]);
                    header.* = .{ .nbucket = 8, .nchain = 1 };
                    if (elf.targetEndian() != std.lang.Endian.native) {
                        std.mem.byteSwap(info.Header(), header);
                    }
                    // The initial bucket and chain values are all 0.
                    @memset(hash_slice[@sizeOf(info.Header())..], 0);
                },
            }

            switch (machine) {
                .AARCH64, .PPC64, .RISCV => @panic(@tagName(machine)),
                .X86_64 => {
                    elf.section_first_target_reloc.putAssumeCapacityNoClobber(elf.shndx.got_plt, .none);
                    const plt_ni = elf.shndx.plt.node(elf);
                    @memcpy(plt_ni.slice(&elf.mf)[0..16], &[16]u8{
                        0xff, 0x35, 0x00, 0x00, 0x00, 0x00, // push 0x0(%rip)
                        0xff, 0x25, 0x00, 0x00, 0x00, 0x00, // jmp *0x0(%rip)
                        0x0f, 0x1f, 0x40, 0x00, // nopl 0x0(%rax)
                    });
                    elf.plt_first_reloc = @fromBackingInt(@intCast(elf.relocs.items.len));
                    try elf.ensureUnusedRelocCapacity(plt_ni, 2);
                    elf.addRelocAssumeCapacity(
                        plt_ni,
                        2,
                        .{ .section = elf.shndx.got_plt },
                        8 * 1 - 4,
                        .{ .X86_64 = .PC32 },
                    ) catch |err| switch (err) {
                        else => |e| return e,
                        error.UnknownRelocation => unreachable,
                        error.NonStaticRelocation => unreachable,
                        error.UnimplementedRelocation => unreachable,
                    };
                    elf.addRelocAssumeCapacity(
                        plt_ni,
                        8,
                        .{ .section = elf.shndx.got_plt },
                        8 * 2 - 4,
                        .{ .X86_64 = .PC32 },
                    ) catch |err| switch (err) {
                        else => |e| return e,
                        error.UnknownRelocation => unreachable,
                        error.NonStaticRelocation => unreachable,
                        error.UnimplementedRelocation => unreachable,
                    };
                },
                .LOONGARCH => {
                    elf.section_first_target_reloc.putAssumeCapacityNoClobber(elf.shndx.got_plt, .none);
                    const plt_ni = elf.shndx.plt.node(elf);
                    @memcpy(plt_ni.slice(&elf.mf)[0..32], switch (class) {
                        .NONE, _ => unreachable,
                        .@"32" => &[32]u8{
                            0x1a, 0x00, 0x00, 0x0e, // pcalau12i $t2, %pc_hi20(.got.plt)
                            0x00, 0x11, 0x3d, 0xad, // sub.w     $t1, $t1, $t3
                            0x28, 0x80, 0x01, 0xcf, // ld.w      $t3, $t2, %lo12(.got.plt) # _dl_runtime_resolve
                            0x02, 0xbf, 0x51, 0xad, // addi.w    $t1, $t1, -44             # .plt entry
                            0x02, 0x80, 0x01, 0xcc, // addi.w    $t0, $t2, %lo12(.got.plt) # &.got.plt
                            0x00, 0x44, 0x89, 0xad, // srli.w    $t1, $t1, 2               # .plt entry offset
                            0x28, 0x80, 0x11, 0x8c, // ld.w      $t0, $t0, 4               # link map
                            0x4c, 0x00, 0x01, 0xe0, // jr        $t3
                        },
                        .@"64" => &[32]u8{
                            0x1a, 0x00, 0x00, 0x0e, // pcalau12i $t2, %pc_hi20(.got.plt)
                            0x00, 0x11, 0xbd, 0xad, // sub.d     $t1, $t1, $t3
                            0x28, 0xc0, 0x01, 0xcf, // ld.d      $t3, $t2, %lo12(.got.plt) # _dl_runtime_resolve
                            0x02, 0xff, 0x51, 0xad, // addi.d    $t1, $t1, -44             # .plt entry
                            0x02, 0xc0, 0x01, 0xcc, // addi.d    $t0, $t2, %lo12(.got.plt) # &.got.plt
                            0x00, 0x45, 0x05, 0xad, // srli.d    $t1, $t1, 1               # .plt entry offset
                            0x28, 0xc0, 0x21, 0x8c, // ld.d      $t0, $t0, 8               # link map
                            0x4c, 0x00, 0x01, 0xe0, // jr        $t3
                        },
                    });
                    elf.plt_first_reloc = @fromBackingInt(@intCast(elf.relocs.items.len));
                    try elf.ensureUnusedRelocCapacity(plt_ni, 3);
                    elf.addRelocAssumeCapacity(
                        plt_ni,
                        0,
                        .{ .section = elf.shndx.got_plt },
                        0,
                        .{ .LARCH = .PCALA_HI20 },
                    ) catch |err| switch (err) {
                        else => |e| return e,
                        error.UnknownRelocation => unreachable,
                        error.NonStaticRelocation => unreachable,
                        error.UnimplementedRelocation => unreachable,
                    };
                    elf.addRelocAssumeCapacity(
                        plt_ni,
                        8,
                        .{ .section = elf.shndx.got_plt },
                        0,
                        .{ .LARCH = .PCALA_LO12 },
                    ) catch |err| switch (err) {
                        else => |e| return e,
                        error.UnknownRelocation => unreachable,
                        error.NonStaticRelocation => unreachable,
                        error.UnimplementedRelocation => unreachable,
                    };
                    elf.addRelocAssumeCapacity(
                        plt_ni,
                        16,
                        .{ .section = elf.shndx.got_plt },
                        0,
                        .{ .LARCH = .PCALA_LO12 },
                    ) catch |err| switch (err) {
                        else => |e| return e,
                        error.UnknownRelocation => unreachable,
                        error.NonStaticRelocation => unreachable,
                        error.UnimplementedRelocation => unreachable,
                    };
                },
                .SPARCV9 => {},
            }
        }
        if (have_eh_frame) {
            const gnu_eh_frame = elf.addNodeAssumeCapacity(
                try elf.ni.rodata.addFloatingChild(gpa, &elf.mf, .{
                    .size = @sizeOf(Dwarf.EhFrameHdr),
                    .alignment = .@"4",
                    .moved = true,
                }),
                .{ .segment = phndx.gnu_eh_frame },
            );
            elf.ni.gnu_eh_frame = .wrap(gnu_eh_frame);
            elf.phdrs[phndx.gnu_eh_frame] = elf.ni.gnu_eh_frame;

            elf.shndx.eh_frame_hdr = try elf.addSection(gnu_eh_frame, .{
                .name = ".eh_frame_hdr",
                .type = .PROGBITS,
                .flags = .{ .ALLOC = true },
                .size = @sizeOf(Dwarf.EhFrameHdr),
                .addralign = .@"4",
                .node_tag = .custom,
            });
            elf.shndx.eh_frame = try elf.addSection(elf.ni.rodata, .{
                .name = ".eh_frame",
                .flags = .{ .ALLOC = true },
                .addralign = addr_align,
                .node_align = elf.mf.flags.block_size,
                .node_tag = .custom,
            });

            elf.section_first_target_reloc.putAssumeCapacityNoClobber(elf.shndx.eh_frame, .none);
            const eh_frame_hdr_ni = elf.shndx.eh_frame_hdr.node(elf);
            elf.eh_frame_hdr_first_reloc = @fromBackingInt(@intCast(elf.relocs.items.len));
            const eh_frame_hdr: *Dwarf.EhFrameHdr =
                @ptrCast(@alignCast(eh_frame_hdr_ni.slice(&elf.mf)));
            eh_frame_hdr.* = .omit_table;
            try elf.addReloc(
                eh_frame_hdr_ni,
                @offsetOf(Dwarf.EhFrameHdr, "eh_frame_ptr"),
                .{ .section = elf.shndx.eh_frame },
                0,
                .rel32(elf),
            );
            _ = elf.addNodeAssumeCapacity(
                try elf.shndx.eh_frame.node(elf).addOnlyFooterChild(gpa, &elf.mf, .{
                    .size = addr_align.forward(4),
                    .alignment = addr_align,
                }),
                .eh_frame_footer,
            );
        }

        // Populate reserved GOT words.
        switch (machine) {
            .AARCH64, .PPC64, .RISCV => @panic(@tagName(machine)),
            .X86_64 => {
                // used by `GOTPC64`/`GOTPC32` in `addRelocAssumeCapacity`
                elf.section_first_target_reloc.putAssumeCapacityNoClobber(elf.shndx.got, .none);

                try elf.got.ensureUnusedCapacity(gpa, 3);
                elf.got.putAssumeCapacityNoClobber(switch (have_dynamic) {
                    true => .{ .section = elf.shndx.dynamic },
                    false => .{ .reserved = 0 },
                }, .none);
                elf.got.putAssumeCapacityNoClobber(.{ .reserved = 1 }, .none);
                elf.got.putAssumeCapacityNoClobber(.{ .reserved = 2 }, .none);
            },
            .LOONGARCH, .SPARCV9 => {
                try elf.got.ensureUnusedCapacity(gpa, 1);
                elf.got.putAssumeCapacityNoClobber(switch (have_dynamic) {
                    true => .{ .section = elf.shndx.dynamic },
                    false => .{ .reserved = 0 },
                }, .none);
            },
        }
        switch (elf.shdrPtr(elf.shndx.got)) {
            inline else => |shdr, ct_class| {
                const Addr = ct_class.ElfN().Addr;
                assert(elf.targetLoad(&shdr.size) == @as(usize, @sizeOf(Addr)) * elf.got.count());
            },
        }
        if (elf.shndx.dynamic != .UNDEF) {
            try elf.shndx.rela_dyn.relaEnsureAdditionalCapacity(elf, elf.got.count());
        }
        for (0..elf.got.count()) |got_index| {
            elf.updateGotEntry(got_index);
        }

        // Create any always-provided linker-defined symbols. The symbols marking the `INIT_ARRAY`/
        // `FINI_ARRAY`/`PREINIT_ARRAY` sections are created here with initial values, then updated
        // by `getOrCreateInitFiniArraySection` if/when the corresponding sections are created.

        // Despite the name, `__dso_handle` is necessary even in static binaries.
        _ = elf.addGlobalSymbol(.{
            .node = .wrap(Section.Index.text.node(elf)),
            .name = "__dso_handle",
            .value = Section.Index.text.vaddr(elf),
            .size = 0,
            .type = .NOTYPE,
            .bind = .weak,
            .visibility = .HIDDEN,
            .shndx = .text,
        }) catch |err| switch (err) {
            error.MultipleDefinitions => unreachable, // no inputs are processed yet
            error.MultipleDefaultVersions => unreachable, // not a versioned symbol
            error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
            else => |e| return e,
        };
        _ = elf.addGlobalSymbol(.{
            .node = .wrap(elf.shndx.plt.node(elf)),
            .name = "_PROCEDURE_LINKAGE_TABLE_",
            .value = elf.shndx.plt.vaddr(elf),
            .size = 0,
            .type = .NOTYPE,
            .bind = .strong,
            .visibility = .HIDDEN,
            .shndx = elf.shndx.plt,
        }) catch |err| switch (err) {
            error.MultipleDefinitions => unreachable, // no inputs are processed yet
            error.MultipleDefaultVersions => unreachable, // not a versioned symbol
            error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
            else => |e| return e,
        };
        _ = elf.addGlobalSymbol(.{
            .node = .wrap(elf.shndx.got.node(elf)),
            .name = "_GLOBAL_OFFSET_TABLE_",
            .value = switch (machine) {
                .AARCH64,
                .LOONGARCH,
                .PPC64,
                .RISCV,
                .SPARCV9,
                => elf.shndx.got.vaddr(elf),

                //.QDSP6,
                //.@"386",
                .X86_64,
                => elf.shndx.got_plt.vaddr(elf),
            },
            .size = 0,
            .type = .NOTYPE,
            .bind = .strong,
            .visibility = .HIDDEN,
            .shndx = elf.shndx.got,
        }) catch |err| switch (err) {
            error.MultipleDefinitions => unreachable, // no inputs are processed yet
            error.MultipleDefaultVersions => unreachable, // not a versioned symbol
            error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
            else => |e| return e,
        };
        _ = elf.addGlobalSymbol(.{
            .node = .none,
            .name = "__init_array_start",
            .value = 0,
            .size = 0,
            .type = .NOTYPE,
            .bind = .strong,
            .visibility = .HIDDEN,
            .shndx = .ABS,
        }) catch |err| switch (err) {
            error.MultipleDefinitions => unreachable, // no inputs are processed yet
            error.MultipleDefaultVersions => unreachable, // not a versioned symbol
            error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
            else => |e| return e,
        };
        _ = elf.addGlobalSymbol(.{
            .node = .none,
            .name = "__init_array_end",
            .value = 0,
            .size = 0,
            .type = .NOTYPE,
            .bind = .strong,
            .visibility = .HIDDEN,
            .shndx = .ABS,
        }) catch |err| switch (err) {
            error.MultipleDefinitions => unreachable, // no inputs are processed yet
            error.MultipleDefaultVersions => unreachable, // not a versioned symbol
            error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
            else => |e| return e,
        };
        _ = elf.addGlobalSymbol(.{
            .node = .none,
            .name = "__fini_array_start",
            .value = 0,
            .size = 0,
            .type = .NOTYPE,
            .bind = .strong,
            .visibility = .HIDDEN,
            .shndx = .ABS,
        }) catch |err| switch (err) {
            error.MultipleDefinitions => unreachable, // no inputs are processed yet
            error.MultipleDefaultVersions => unreachable, // not a versioned symbol
            error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
            else => |e| return e,
        };
        _ = elf.addGlobalSymbol(.{
            .node = .none,
            .name = "__fini_array_end",
            .value = 0,
            .size = 0,
            .type = .NOTYPE,
            .bind = .strong,
            .visibility = .HIDDEN,
            .shndx = .ABS,
        }) catch |err| switch (err) {
            error.MultipleDefinitions => unreachable, // no inputs are processed yet
            error.MultipleDefaultVersions => unreachable, // not a versioned symbol
            error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
            else => |e| return e,
        };
        _ = elf.addGlobalSymbol(.{
            .node = .none,
            .name = "__preinit_array_start",
            .value = 0,
            .size = 0,
            .type = .NOTYPE,
            .bind = .strong,
            .visibility = .HIDDEN,
            .shndx = .ABS,
        }) catch |err| switch (err) {
            error.MultipleDefinitions => unreachable, // no inputs are processed yet
            error.MultipleDefaultVersions => unreachable, // not a versioned symbol
            error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
            else => |e| return e,
        };
        _ = elf.addGlobalSymbol(.{
            .node = .none,
            .name = "__preinit_array_end",
            .value = 0,
            .size = 0,
            .type = .NOTYPE,
            .bind = .strong,
            .visibility = .HIDDEN,
            .shndx = .ABS,
        }) catch |err| switch (err) {
            error.MultipleDefinitions => unreachable, // no inputs are processed yet
            error.MultipleDefaultVersions => unreachable, // not a versioned symbol
            error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
            else => |e| return e,
        };
        if (have_dynamic) {
            _ = elf.addGlobalSymbol(.{
                .node = .wrap(elf.shndx.dynamic.node(elf)),
                .name = "_DYNAMIC",
                .value = elf.shndx.dynamic.vaddr(elf),
                .size = 0,
                .type = .NOTYPE,
                .bind = .strong,
                .visibility = .HIDDEN,
                .shndx = elf.shndx.dynamic,
            }) catch |err| switch (err) {
                error.MultipleDefinitions => unreachable, // no inputs are processed yet
                error.MultipleDefaultVersions => unreachable, // not a versioned symbol
                error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
                else => |e| return e,
            };
        }
    } else {
        assert(maybe_interp == null);
        assert(!have_dynamic);
        if (have_eh_frame) elf.shndx.eh_frame = try elf.addSection(elf.ni.rodata, .{
            .name = ".eh_frame",
            .type = if (machine == .X86_64) .X86_64_UNWIND else .NULL,
            .flags = .{ .ALLOC = true },
            .addralign = addr_align,
            .node_align = elf.mf.flags.block_size,
            .node_tag = .custom,
        });
    }
    if (elf.ni.tls.unwrap()) |tls_segment_ni| {
        elf.shndx.tdata = try elf.addSection(tls_segment_ni, .{
            .name = ".tdata",
            .flags = .{ .WRITE = true, .ALLOC = true, .TLS = true },
            .node_align = node_block_align,
            .node_tag = .well_known,
        });
        elf.shndx.tbss = try elf.addSection(tls_segment_ni, .{
            .name = ".tbss",
            .type = .NOBITS,
            .flags = .{ .WRITE = true, .ALLOC = true, .TLS = true },
            .node_tag = null,
        });
    }
    if (have_self_hosted_debug_info) {
        elf.shndx.debug_abbrev = try elf.addSection(elf.ni.elf, .{
            .name = ".debug_abbrev",
            .node_tag = .custom,
        });
        elf.shndx.debug_addr = try elf.addSection(elf.ni.elf, .{
            .name = ".debug_addr",
            .addralign = addr_align,
            .node_align = elf.mf.flags.block_size,
            .node_tag = .custom,
        });
        if (!comp.config.any_unwind_tables) elf.shndx.debug_frame = try elf.addSection(elf.ni.elf, .{
            .name = ".debug_frame",
            .addralign = addr_align,
            .node_align = elf.mf.flags.block_size,
            .node_tag = .custom,
        });
        elf.shndx.debug_info = try elf.addSection(elf.ni.elf, .{
            .name = ".debug_info",
            .node_align = elf.mf.flags.block_size,
            .node_tag = .custom,
        });
        elf.shndx.debug_line = try elf.addSection(elf.ni.elf, .{
            .name = ".debug_line",
            .node_align = elf.mf.flags.block_size,
            .node_tag = .custom,
        });
        const debug_line_str_shndx = try elf.addSection(elf.ni.elf, .{
            .name = ".debug_line_str",
            .flags = .{ .MERGE = true, .STRINGS = true },
            .entsize = 1,
            .node_tag = .custom,
        });
        elf.debug_line_str_msi =
            try Section.Merge.getOrCreateAssumeCapacity(debug_line_str_shndx, .strtab, .@"1", elf);
        elf.shndx.debug_rnglists = try elf.addSection(elf.ni.elf, .{
            .name = ".debug_rnglists",
            .node_align = elf.mf.flags.block_size,
            .node_tag = .custom,
        });
        const debug_str_shndx = try elf.addSection(elf.ni.elf, .{
            .name = ".debug_str",
            .flags = .{ .MERGE = true, .STRINGS = true },
            .entsize = 1,
            .node_tag = .custom,
        });
        elf.debug_str_msi =
            try Section.Merge.getOrCreateAssumeCapacity(debug_str_shndx, .strtab, .@"1", elf);
        elf.shndx.debug_str_offsets = try elf.addSection(elf.ni.elf, .{
            .name = ".debug_str_offsets",
            .addralign = switch (elf.dwarf.format) {
                .@"32" => .@"4",
                .@"64" => .@"8",
            },
            .node_align = elf.mf.flags.block_size,
            .node_tag = .custom,
        });

        try elf.dwarf.initDebugInfo(arena);
    }

    // If we have an entry point symbol, create the undefined reference now.
    elf.entry_gsi = entry: switch (elf.options.entry) {
        .default => switch (comp.config.output_mode) {
            .Exe => continue :entry .enabled,
            .Lib, .Obj => continue :entry .disabled,
        },
        .enabled => continue :entry .{ .named = "_start" },
        .disabled => .none,
        .named => |sym_name| .wrap(elf.addGlobalSymbol(.{
            .node = .none,
            .name = sym_name,
            .value = 0,
            .size = 0,
            .type = .NOTYPE,
            .bind = .strong,
            .visibility = .DEFAULT,
            .shndx = .UNDEF,
        }) catch |err| switch (err) {
            error.MultipleDefinitions => unreachable, // shndx is undef
            error.MultipleDefaultVersions => unreachable, // not a versioned symbol
            error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
            else => |e| return e,
        }),
    };

    assert(elf.nodes.len == expected_nodes_len);
    assert(elf.shdrs.items.len == shnum - 1); // -1 to exclude SHN_UNDEF
    assert(elf.merge_sections.count() == expected_merge_sections_len);

    for (1..shnum) |shndx_raw| { // start at 1 to exclude SHN_UNDEF
        const shndx: Section.Index = @fromBackingInt(@intCast(shndx_raw));
        elf.section_by_name.putAssumeCapacityNoClobber(shndx.name(elf), {});
    }

    if (have_dynamic) elf.dynamic = .{
        .flags = if (elf.options.z_now) std.elf.DF_BIND_NOW else 0,
        .flags_1 = flags_1: {
            var flags_1: u32 = 0;
            if (elf.options.z_now) flags_1 |= std.elf.DF_1_NOW;
            if (comp.config.output_mode == .Exe and comp.config.pie) flags_1 |= std.elf.DF_1_PIE;
            break :flags_1 flags_1;
        },
        .rpath = rpath: {
            var rpath: std.ArrayList(u8) = .empty;
            for (elf.options.rpath_list, 0..) |path, rpath_index| {
                if (rpath_index > 0) try rpath.append(arena, ':');
                try rpath.appendSlice(arena, path);
            }
            break :rpath try .fromString(rpath.items, elf);
        },
        .soname = soname: {
            const soname = elf.options.soname orelse break :soname .empty;
            break :soname try .fromString(soname, elf);
        },
    };

    try elf.updateSegmentLoadAddresses();
}

pub fn startProgress(elf: *Elf, prog_node: std.Progress.Node) void {
    prog_node.increaseEstimatedTotalItems(4);
    elf.const_prog_node = prog_node.start("Constants", elf.pending_uavs.items.len);
    elf.mf.update_prog_node = prog_node.start("Relocations", elf.mf.updates.items.len);
    elf.input_prog_node = prog_node.start("Inputs", (elf.inputs.items.len - elf.input_pending_index) +
        (elf.input_sections.items.len - elf.input_section_pending_index));
}

pub fn endProgress(elf: *Elf) void {
    elf.input_prog_node.end();
    elf.input_prog_node = .none;
    elf.mf.update_prog_node.end();
    elf.mf.update_prog_node = .none;
    elf.const_prog_node.end();
    elf.const_prog_node = .none;
}

pub fn getNode(elf: *const Elf, ni: MappedFile.Node.Index) Node {
    return elf.nodes.get(@backingInt(ni));
}
/// Asserts that `ni` is a section, input section, copied global, NAV, UAV, or lazy code/data.
fn getNodeShndx(elf: *const Elf, ni: MappedFile.Node.Index) Section.Index {
    return switch (elf.getNode(ni)) {
        .deleted,
        .archive,
        .archive_header,
        .archive_input_member,
        .archive_elf_member_header,
        .elf,
        .ehdr,
        .shdr,
        .segment,
        => unreachable,
        .well_known_section, .custom_section => |shndx| shndx,
        .input_section, .merge_section => switch (elf.getNode(ni.parent(&elf.mf).unwrap().?)) {
            else => unreachable,
            .well_known_section, .custom_section => |shndx| shndx,
        },
        .compile_unit_range, .zav_range_end, .nav, .uav, .lazy_code, .lazy_const_data => {
            var parent_ni = ni;
            while (true) {
                parent_ni = parent_ni.parent(&elf.mf).unwrap().?;
                switch (elf.getNode(parent_ni)) {
                    else => unreachable,
                    .well_known_section, .custom_section => |shndx| return shndx,
                    .compile_unit_range => {},
                }
            }
        },
        .debug_abbrev => elf.shndx.debug_abbrev,
        .debug_addr => elf.shndx.debug_addr,
        .eh_frame_cie, .eh_frame_fde, .eh_frame_footer => elf.shndx.eh_frame,
        .debug_frame_cie, .debug_frame_fde => elf.shndx.debug_frame,
        .debug_info_header,
        .debug_info_module,
        .debug_info_module_header,
        .debug_info_qualified_type,
        .debug_info_const,
        .debug_info_global,
        .debug_info_func,
        .debug_info_decl,
        .debug_info_footer,
        => elf.shndx.debug_info,
        .debug_line_header, .debug_line_func => elf.shndx.debug_line,
        .debug_rnglists_header,
        .debug_rnglists_module,
        .debug_rnglists_compile_unit,
        => elf.shndx.debug_rnglists,
        .debug_str_offsets => elf.shndx.debug_str_offsets,
    };
}
fn getNodeVAddr(elf: *const Elf, ni: MappedFile.Node.Index) u64 {
    return switch (elf.getNode(ni)) {
        .deleted,
        .archive,
        .archive_header,
        .archive_input_member,
        .archive_elf_member_header,
        .elf,
        .ehdr,
        .shdr,
        .segment,
        => unreachable,
        .well_known_section, .custom_section => |shndx| shndx.vaddr(elf),
        inline .input_section, .merge_section => |si| si.ptr(elf).vaddr,
        .compile_unit_range,
        .zav_range_end,
        .debug_abbrev,
        .debug_addr,
        .eh_frame_cie,
        .eh_frame_fde,
        .eh_frame_footer,
        .debug_frame_cie,
        .debug_frame_fde,
        .debug_info_header,
        .debug_info_module,
        .debug_info_module_header,
        .debug_info_qualified_type,
        .debug_info_const,
        .debug_info_global,
        .debug_info_func,
        .debug_info_decl,
        .debug_info_footer,
        .debug_line_header,
        .debug_line_func,
        .debug_rnglists_header,
        .debug_rnglists_compile_unit,
        .debug_rnglists_module,
        .debug_str_offsets,
        => elf.computeNodeVAddr(ni),
        inline .nav, .uav, .lazy_code, .lazy_const_data => |mi| mi.zav(elf).symbol().id().value(elf),
    };
}

fn tbssOffset(elf: *const Elf) u64 {
    // The `.tbss` section is placed exactly at the end of the TLS segment.
    const tls_phndx = elf.getNode(elf.ni.tls.unwrap().?).segment;
    return switch (elf.phdrSlice()) {
        inline else => |phdr| elf.targetLoad(&phdr[tls_phndx].filesz),
    };
}

fn computeNodeVAddr(elf: *const Elf, ni: MappedFile.Node.Index) u64 {
    var parent_ni = ni;
    var section_offset: u64 = 0;
    while (true) {
        const offset, _ = parent_ni.location(&elf.mf).resolve(&elf.mf);
        parent_ni = parent_ni.parent(&elf.mf).unwrap().?;
        section_offset += offset;
        const section_vaddr = switch (elf.getNode(parent_ni)) {
            .deleted,
            .archive,
            .archive_header,
            .archive_input_member,
            .archive_elf_member_header,
            .ehdr,
            .shdr,
            .input_section,
            .merge_section,
            .nav,
            .uav,
            .lazy_code,
            .lazy_const_data,
            .debug_abbrev,
            .debug_addr,
            .eh_frame_cie,
            .eh_frame_fde,
            .eh_frame_footer,
            .debug_frame_cie,
            .debug_frame_fde,
            .debug_info_header,
            .debug_info_module_header,
            .debug_info_qualified_type,
            .debug_info_const,
            .debug_info_global,
            .debug_info_func,
            .debug_info_decl,
            .debug_info_footer,
            .debug_line_header,
            .debug_line_func,
            .debug_rnglists_header,
            .debug_rnglists_compile_unit,
            .debug_rnglists_module,
            .debug_str_offsets,
            => unreachable,
            .elf => return 0,
            .segment => |phndx| switch (elf.phdrSlice()) {
                inline else => |phdr| elf.targetLoad(&phdr[phndx].vaddr),
            },
            .well_known_section,
            .custom_section,
            => |shndx| if (shndx == elf.shndx.tdata) 0 else shndx.vaddr(elf),
            .compile_unit_range, .zav_range_end, .debug_info_module => continue,
        };
        return section_vaddr + section_offset;
    }
}
fn computeNodeElfOffset(elf: *const Elf, ni: MappedFile.Node.Index) u64 {
    return ni.fileLocation(&elf.mf, false).offset - elf.ni.elf.fileLocation(&elf.mf, false).offset;
}

/// Deletes any existing relocations in the given node, and marks the start of the node's contiguous
/// sequence of relocations, so that the caller may append the node's updated relocations.
///
/// Asserts that `ni` must be a node which supports relocations (see `Elf.Node`). Does not support
/// the special-case sections '.plt', '.dynamic', and '.eh_frame_hdr'.
pub fn resetNodeRelocs(elf: *Elf, ni: MappedFile.Node.Index) void {
    const opts: struct {
        first_reloc: *Reloc.Index,
        skip_nodes: [2]MappedFile.Node.Index.Optional = @splat(.none),
    } = switch (elf.getNode(ni)) {
        .deleted,
        .archive,
        .archive_header,
        .archive_input_member,
        .archive_elf_member_header,
        .elf,
        .ehdr,
        .shdr,
        .segment,
        .well_known_section,
        .custom_section,
        .merge_section,
        .compile_unit_range,
        .zav_range_end,
        .debug_abbrev,
        .debug_addr,
        .eh_frame_cie,
        .eh_frame_footer,
        .debug_frame_cie,
        .debug_info_module,
        .debug_info_module_header,
        .debug_info_qualified_type,
        .debug_info_footer,
        .debug_rnglists_header,
        .debug_rnglists_compile_unit,
        .debug_rnglists_module,
        .debug_str_offsets,
        => unreachable,
        .input_section => |isi| .{ .first_reloc = &isi.ptr(elf).first_reloc },
        .nav => |nmi| .{
            .first_reloc = &nmi.zav(elf).first_reloc,
            .skip_nodes = if (elf.dwarf.getFuncIfExists(nmi.nav(elf))) |fi| .{
                fi.ptr(&elf.dwarf).debug_info_ni,
                fi.ptr(&elf.dwarf).debug_line_ni,
            } else @splat(.none),
        },
        .uav => |umi| .{ .first_reloc = &umi.zav(elf).first_reloc },
        inline .lazy_code, .lazy_const_data => |lmi| .{
            .first_reloc = &elf.lazy.getPtr(lmi.ref().kind).map.values()[lmi.ref().index].first_reloc,
        },
        .eh_frame_fde => |fi| .{ .first_reloc = &DebugFunc.ptr(fi, elf).fde.eh_frame.first_reloc },
        .debug_frame_fde => |fi| .{
            .first_reloc = &DebugFunc.ptr(fi, elf).fde.debug_frame.first_reloc,
        },
        .debug_info_header => .{ .first_reloc = &elf.debug_info_header_first_reloc },
        .debug_info_const => |cpi| .{ .first_reloc = &DebugConst.ptr(cpi, elf).debug_info_first_reloc },
        .debug_info_global => |gi| .{ .first_reloc = &DebugGlobal.ptr(gi, elf).debug_info_first_reloc },
        .debug_info_func => |fi| .{
            .first_reloc = &DebugFunc.ptr(fi, elf).debug_info_first_reloc,
            .skip_nodes = .{
                if (elf.navs.getPtr(fi.nav(&elf.dwarf))) |zav| .wrap(zav.node(elf)) else .none,
                fi.ptr(&elf.dwarf).debug_line_ni,
            },
        },
        .debug_info_decl => |di| .{ .first_reloc = &DebugDecl.ptr(di, elf).debug_info_first_reloc },
        .debug_line_header => .{ .first_reloc = &elf.debug_line_header_first_reloc },
        .debug_line_func => |fi| .{
            .first_reloc = &DebugFunc.ptr(fi, elf).debug_line_first_reloc,
            .skip_nodes = .{
                if (elf.navs.getPtr(fi.nav(&elf.dwarf))) |zav| .wrap(zav.node(elf)) else .none,
                fi.ptr(&elf.dwarf).debug_info_ni,
            },
        },
    };
    switch (opts.first_reloc.*) {
        .none => {},
        _ => |first_ri| for (
            elf.relocs.items[@backingInt(first_ri)..],
            @backingInt(first_ri)..,
        ) |*reloc, reloc_index| {
            if (reloc.bits.deleted) continue;
            if (reloc.node != ni) {
                for (opts.skip_nodes) |skip_node| {
                    if (reloc.node.toOptional() == skip_node) break;
                } else break;
                continue;
            }
            const ri: Reloc.Index = @fromBackingInt(@intCast(reloc_index));
            ri.delete(elf);
        },
    }
    opts.first_reloc.* = @fromBackingInt(@intCast(elf.relocs.items.len));
}

/// Given that `node` has moved, updates all relocations in `node` as needed. In relocatables, this
/// means updating the relocations' offsets. In ELF modules, this means applying the relocations.
fn applyNodeRelocs(
    elf: *Elf,
    node: MappedFile.Node.Index,
    opts: struct {
        first_reloc: Reloc.Index,
        skip_nodes: [2]MappedFile.Node.Index.Optional = @splat(.none),
    },
) void {
    switch (opts.first_reloc) {
        .none => {},
        else => |first_reloc| for (elf.relocs.items[@backingInt(first_reloc)..]) |*reloc| {
            if (reloc.bits.deleted) continue;
            if (reloc.node != node) {
                for (opts.skip_nodes) |skip_node| {
                    if (reloc.node.toOptional() == skip_node) break;
                } else break;
                continue;
            }
            reloc.apply(elf);
        },
    }
}

fn applyNodeTargetRelocs(elf: *Elf, node: MappedFile.Node.Index, first_target_reloc: Reloc.Index) void {
    var reloc_it = first_target_reloc;
    while (reloc_it != .none) {
        const reloc = reloc_it.ptr(elf);
        assert(reloc.target_payload.node == node);
        reloc.apply(elf);
        reloc_it = reloc.next;
    }
}

fn identClass(elf: *const Elf) std.elf.CLASS {
    // We used to get this value from `elf.ni.ehdr`, but it turns out this function is called often
    // enough to see measurable performance gains from memoizing its result on `Elf`.
    return elf.ehdr_fields.class;
}

/// Like `std.elf.ET`, but only includes the ELF machine architectures we support, so that we can
/// use exhaustive `switch` statements in the linker implementation.
const EhdrMachine = enum(u16) {
    AARCH64 = @backingInt(std.elf.EM.AARCH64),
    LOONGARCH = @backingInt(std.elf.EM.LOONGARCH),
    PPC64 = @backingInt(std.elf.EM.PPC64),
    RISCV = @backingInt(std.elf.EM.RISCV),
    SPARCV9 = @backingInt(std.elf.EM.SPARCV9),
    X86_64 = @backingInt(std.elf.EM.X86_64),

    fn toElf(m: EhdrMachine) std.elf.EM {
        return @bitCast(m);
    }
    /// Returns `null` if `m` is not a supported ELF machine architecture.
    fn fromElf(m: std.elf.EM) ?EhdrMachine {
        return std.enums.fromInt(EhdrMachine, @backingInt(m));
    }
};
/// Like `std.elf.ET`, but only includes the types of ELF file we can produce, so that we can use
/// exhaustive `switch` statements in the linker implementation.
const EhdrType = enum(u16) {
    REL = @backingInt(std.elf.ET.REL),
    EXEC = @backingInt(std.elf.ET.EXEC),
    DYN = @backingInt(std.elf.ET.DYN),
    fn toElf(t: EhdrType) std.elf.ET {
        return @bitCast(t);
    }
};
fn ehdrMachine(elf: *const Elf) EhdrMachine {
    // We used to get this value from `elf.ni.ehdr`, but it turns out this function is called often
    // enough to see measurable performance gains from memoizing its result on `Elf`.
    return elf.ehdr_fields.machine;
}
fn ehdrType(elf: *const Elf) EhdrType {
    // We used to get this value from `elf.ni.ehdr`, but it turns out this function is called often
    // enough to see measurable performance gains from memoizing its result on `Elf`.
    return elf.ehdr_fields.type;
}

fn baseLoadableSegmentVAddr(elf: *const Elf) u64 {
    return switch (elf.ehdrType()) {
        .REL => unreachable,
        .DYN => 0,
        .EXEC => switch (elf.ehdrMachine()) {
            .AARCH64 => 0x200000,
            .LOONGARCH => 0x10000,
            .PPC64 => 0x10000000,
            .RISCV => 0x10000,
            .SPARCV9 => 0x100000,
            .X86_64 => 0x200000,
        },
    };
}

fn targetPtrSize(elf: *const Elf) u8 {
    return elf.identClass().size();
}
/// Page alignment for the target platform.
/// Usually this returns the maximum page size supported on the
/// target to maximize compatibility but there can be exceptions.
fn targetPageAlign(elf: *const Elf) Alignment {
    return .fromByteUnits(switch (elf.ehdrMachine()) {
        .AARCH64 => 0x10000,
        .LOONGARCH => 0x10000,
        .PPC64 => 0x10000,
        .RISCV => 0x1000,
        .SPARCV9 => 0x100000,
        .X86_64 => 0x1000,

        //.@"68K" => 0x2000,
        //.AMDGPU => 0x10000,
        //.ARC_COMPACT2 => 0x2000,
        //.AVR => 0x1,
        //.BPF => 0x100000,
        //.MIPS => 0x10000,
        //.MSP430 => 0x4,
        //.PPC => 0x10000,
        //.QDSP6 => 0x10000,
        //.SPARC => 0x10000,
        //.SPARC32PLUS => 0x10000,
    });
}
fn targetEndian(elf: *const Elf) std.lang.Endian {
    const ident_data: std.elf.DATA = @fromBackingInt(elf.ni.elf.sliceConst(&elf.mf)[std.elf.EI.DATA]);
    return ident_data.endian();
}
fn targetTlsVariant(elf: *const Elf) union(enum) {
    /// TP points to the start of the TCB, which immediately precedes the executable's TLS block.
    I_original: struct { tcb_size: u8 },
    /// TP points at a fixed offset from the start of the executable's TLS block.
    I_modified: struct { tp_off: u32 },
    /// TP points to the TCB, which immediately *succeeds* the executable's TLS block. (In other
    /// words, TP points to the *end* of the executable's TLS block.)
    II,
} {
    return switch (elf.ehdrMachine()) {
        .AARCH64 => .{ .I_original = .{ .tcb_size = 2 * elf.targetPtrSize() } },
        .LOONGARCH => .{ .I_original = .{ .tcb_size = elf.targetPtrSize() } },
        .PPC64 => .{ .I_modified = .{ .tp_off = 0x7000 } },
        .RISCV => .{ .I_modified = .{ .tp_off = 0 } },
        .SPARCV9 => .II,
        .X86_64 => .II,
    };
}

const PltEntry = enum(u32) {
    _,

    fn symbol(plt_entry: PltEntry, elf: *const Elf) Symbol.Global.Index {
        return elf.plt.keys()[@backingInt(plt_entry)];
    }

    fn fromRela(ri: Section.RelaIndex) PltEntry {
        return @bitCast(ri);
    }
    fn rela(plt_entry: PltEntry) Section.RelaIndex {
        return @bitCast(plt_entry);
    }

    /// Returns the address of a PLT entry (specifically, the address which a branch to the PLT
    /// should target).
    fn targetAddr(plt_entry: PltEntry, elf: *const Elf) u64 {
        assert(!plt_entry.isDead(elf));
        const plt = elf.targetPltInfo();
        if (plt.plt_sec) |plt_sec| {
            return elf.shndx.plt_sec.vaddr(elf) +% @backingInt(plt_entry) * plt_sec.entry_size;
        } else {
            return elf.shndx.plt.vaddr(elf) +% (plt.header_entries + @backingInt(plt_entry)) * plt.entry_size;
        }
    }

    /// Given an index into the PLT, returns whether that PLT entry is dead, meaning it may be reused at
    /// any time and must not be targeted by relocations. See also the doc comment on `Elf.plt`.
    fn isDead(plt_entry: PltEntry, elf: *const Elf) bool {
        assert(elf.shndx.plt != .UNDEF);
        assert(@backingInt(plt_entry) <= elf.plt.count());
        // We track which PLT entries are alive based on the relocation entries, since there is a 1-1
        // mapping between PLT entries and `.rela.plt` entries and the relocation entries already have
        // a free-list mechanism.
        switch (elf.shdrPtr(elf.shndx.rela_plt)) {
            inline else => |rela_shdr, class| {
                const size = elf.targetLoad(&rela_shdr.size);
                const relas: []class.ElfN().Rela = @ptrCast(@alignCast(
                    elf.shndx.rela_plt.node(elf).slice(&elf.mf)[0..@intCast(size)],
                ));
                const rel_type = elf.targetLoad(&relas[@backingInt(plt_entry.rela())].info).type;
                return rel_type == MachineRelocType.none(elf).unwrap(elf);
            },
        }
    }
};

const PltInfo = struct {
    /// If not `null`, there is a `.got.plt` section containing the target addresses, and the PLT
    /// itself is immutable. If `false`, JUMP_SLOT relocations write directly to the `.plt` section,
    /// which must therefore be mutable.
    got_plt: ?struct { header_entries: u8 },
    /// If not `null`, there is a `.plt.sec` section, and every function in the PLT has both a
    /// `.plt` entry and a `.plt.sec` entry. Jumps targeting the PLT should jump to the `.plt.sec`
    /// entry, not the `.plt` entry. The `.plt.sec` section has no header entries, and is aligned to
    /// the same boundary as the `.plt` section.
    plt_sec: ?struct { entry_size: u8 },
    @"align": Alignment,
    entry_size: u8,
    header_entries: u8,

    fn fromMachine(machine: EhdrMachine) PltInfo {
        return switch (machine) {
            .AARCH64 => .{
                .got_plt = .{ .header_entries = 3 },
                .plt_sec = null,
                .@"align" = .@"16",
                .entry_size = 16,
                .header_entries = 2,
            },
            .PPC64, .RISCV => @panic(@tagName(machine)),
            .LOONGARCH => .{
                .got_plt = .{ .header_entries = 2 },
                .plt_sec = null,
                .@"align" = .@"4",
                .entry_size = 16,
                .header_entries = 2,
            },
            .SPARCV9 => .{
                .got_plt = null,
                .plt_sec = null,
                .@"align" = .fromByteUnits(256),
                .entry_size = 32,
                .header_entries = 4,
            },
            .X86_64 => .{
                .got_plt = .{ .header_entries = 3 },
                .plt_sec = .{ .entry_size = 16 },
                .@"align" = .@"16",
                .entry_size = 16,
                .header_entries = 1,
            },
        };
    }
};
fn targetPltInfo(elf: *const Elf) PltInfo {
    return .fromMachine(elf.ehdrMachine());
}

const DynsymHashInfo = enum(u32) {
    @"4" = 4,
    @"8" = 8,

    fn Int(comptime dhi: DynsymHashInfo) type {
        return switch (dhi) {
            .@"4" => u32,
            .@"8" => u64,
        };
    }

    fn Header(comptime dhi: DynsymHashInfo) type {
        return switch (dhi) {
            .@"4" => std.elf.hash.Header32,
            .@"8" => std.elf.hash.Header64,
        };
    }
};
fn targetDynsymHashInfo(elf: *const Elf) DynsymHashInfo {
    return switch (elf.ehdrMachine()) {
        else => .@"4",
        // TODO: Alpha and S390x will need to use either `."@4"` or `.@"8"` depending on `elf.identClass()`.
    };
}
fn targetLoad(elf: *const Elf, ptr: anytype) @typeInfo(@TypeOf(ptr)).pointer.child {
    const pointer_ty = @typeInfo(@TypeOf(ptr)).pointer;
    const Child = pointer_ty.child;
    const alignment = pointer_ty.attrs.@"align" orelse @alignOf(Child);
    return switch (@typeInfo(Child)) {
        else => @compileError(@typeName(Child)),
        .int => std.mem.toNative(Child, ptr.*, elf.targetEndian()),
        .@"enum" => |@"enum"| @fromBackingInt(elf.targetLoad(@as(*align(alignment) const @"enum".tag_type, @ptrCast(ptr)))),
        .@"struct" => |@"struct"| @bitCast(
            elf.targetLoad(@as(*align(alignment) @"struct".backing_integer.?, @ptrCast(ptr))),
        ),
    };
}
fn targetStore(elf: *const Elf, ptr: anytype, val: @typeInfo(@TypeOf(ptr)).pointer.child) void {
    const pointer_ty = @typeInfo(@TypeOf(ptr)).pointer;
    const Child = pointer_ty.child;
    const alignment = pointer_ty.attrs.@"align" orelse @alignOf(Child);
    return switch (@typeInfo(Child)) {
        else => @compileError(@typeName(Child)),
        .int => ptr.* = std.mem.nativeTo(Child, val, elf.targetEndian()),
        .@"enum" => |@"enum"| elf.targetStore(
            @as(*align(alignment) @"enum".tag_type, @ptrCast(ptr)),
            @backingInt(val),
        ),
        .@"struct" => |@"struct"| elf.targetStore(
            @as(*align(alignment) @"struct".backing_integer.?, @ptrCast(ptr)),
            @bitCast(val),
        ),
    };
}

const EhdrPtr = union(std.elf.CLASS) {
    NONE: noreturn,
    @"32": *std.elf.Elf32.Ehdr,
    @"64": *std.elf.Elf64.Ehdr,
};
fn ehdrPtr(elf: *const Elf) EhdrPtr {
    const slice = elf.ni.ehdr.slice(&elf.mf);
    return switch (elf.identClass()) {
        .NONE, _ => unreachable,
        inline else => |class| @unionInit(
            EhdrPtr,
            @tagName(class),
            @ptrCast(@alignCast(slice)),
        ),
    };
}

const PhdrSlice = union(std.elf.CLASS) {
    NONE: noreturn,
    @"32": []std.elf.Elf32.Phdr,
    @"64": []std.elf.Elf64.Phdr,
};
fn phdrSlice(elf: *const Elf) PhdrSlice {
    assert(elf.ehdrType() != .REL);
    return switch (elf.identClass()) {
        .NONE, _ => unreachable,
        inline else => |class| @unionInit(PhdrSlice, @tagName(class), @ptrCast(@alignCast(
            elf.ni.phdr.slice(&elf.mf)[0 .. elf.phdrs.len * @sizeOf(class.ElfN().Phdr)],
        ))),
    };
}

const ShdrPtr = union(std.elf.CLASS) {
    NONE: noreturn,
    @"32": *std.elf.Elf32.Shdr,
    @"64": *std.elf.Elf64.Shdr,
};
fn shdrPtr(elf: *const Elf, shndx: Section.Index) ShdrPtr {
    const slice = elf.ni.shdr.slice(&elf.mf);
    switch (elf.identClass()) {
        .NONE, _ => unreachable,
        inline else => |class| {
            const shdr_slice: []class.ElfN().Shdr = @ptrCast(@alignCast(
                slice[0 .. @sizeOf(class.ElfN().Shdr) * (1 + elf.shdrs.items.len)],
            ));
            const shdr_ptr = &shdr_slice[@backingInt(shndx)];
            return @unionInit(ShdrPtr, @tagName(class), shdr_ptr);
        },
    }
}

const SymPtr = union(std.elf.CLASS) {
    NONE: noreturn,
    @"32": *std.elf.Elf32.Sym,
    @"64": *std.elf.Elf64.Sym,
};
/// This function is marked as `inline` because performance measurements (specifically, using this
/// linker to link the Zig compiler against a static build of LLVM 23) show a measurable performance
/// improvement from doing so---it seems that this is one of the hottest functions in this linker!
inline fn symPtr(elf: *const Elf, index: Symbol.Index) SymPtr {
    const raw_slice = Section.Index.symtab.node(elf).slice(&elf.mf);
    // Avoid calling `shdrPtr` here: this function is extremely hot, so having to locate the shdr
    // actually noticably affects performance!
    switch (elf.identClass()) {
        .NONE, _ => unreachable,
        inline else => |class| {
            const size = elf.symtab.items.len * @sizeOf(class.ElfN().Sym);
            const slice: []class.ElfN().Sym = @ptrCast(@alignCast(raw_slice[0..@intCast(size)]));
            return @unionInit(SymPtr, @tagName(class), &slice[@backingInt(index)]);
        },
    }
}
fn dynsymPtr(elf: *const Elf, index: u32) SymPtr {
    const raw_slice = elf.shndx.dynsym.node(elf).slice(&elf.mf);
    switch (elf.shdrPtr(elf.shndx.dynsym)) {
        inline else => |shdr, class| {
            const size = elf.targetLoad(&shdr.size);
            const slice: []class.ElfN().Sym = @ptrCast(@alignCast(raw_slice[0..@intCast(size)]));
            return @unionInit(SymPtr, @tagName(class), &slice[index]);
        },
    }
}

fn versymSlice(elf: *const Elf) []std.elf.Versym {
    const raw_slice = elf.shndx.gnu_version.node(elf).slice(&elf.mf);
    const size = elf.shndx.gnu_version.size(elf);
    return @ptrCast(@alignCast(raw_slice[0..@intCast(size)]));
}

/// Although `.gnu.version_d` (the `SHT_VERDEF` section) can have essentially any layout, we always
/// organize it as an array of contiguous entries where each entry is a single `std.elf.Verdef` with
/// a single `std.elf.Verdaux`. This type represents a single such entry; the section contents is
/// then effectively an array of these.
const VerdefEntry = extern struct {
    def: std.elf.Verdef,
    aux: std.elf.Verdaux,
};
fn verdefSlice(elf: *const Elf) []VerdefEntry {
    const raw_slice = elf.shndx.gnu_version_d.node(elf).slice(&elf.mf);
    const size = elf.shndx.gnu_version_d.size(elf);
    return @ptrCast(@alignCast(raw_slice[0..@intCast(size)]));
}

const VerneedEntry = extern union {
    verneed: std.elf.Verneed,
    vernaux: std.elf.Vernaux,
    comptime {
        assert(@sizeOf(std.elf.Verneed) == @sizeOf(std.elf.Vernaux));
    }
};
fn verneedSlice(elf: *const Elf) []VerneedEntry {
    const raw_slice = elf.shndx.gnu_version_r.node(elf).slice(&elf.mf);
    const size = elf.shndx.gnu_version_r.size(elf);
    return @ptrCast(@alignCast(raw_slice[0..@intCast(size)]));
}

fn navType(elf: *const Elf, nav_resolved: InternPool.Nav.Resolved) std.elf.STT {
    const comp = elf.base.comp;
    const any_non_single_threaded = comp.config.any_non_single_threaded;
    return if (any_non_single_threaded and nav_resolved.@"threadlocal")
        .TLS
    else if (comp.zcu.?.intern_pool.isFunctionType(nav_resolved.type))
        .FUNC
    else
        .OBJECT;
}
fn mapInputSection(elf: *Elf, opts: struct {
    name: []const u8,
    flags: std.elf.SHF,
    entsize: std.elf.Xword,
    /// Must be one of:
    /// * `.PROGBITS`
    /// * `.NOBITS`
    /// * `.X86_64_UNWIND`
    /// * `.INIT_ARRAY`
    /// * `.FINI_ARRAY`
    /// * `.PREINIT_ARRAY`
    type: std.elf.SHT,
}) (Error || error{
    UnsupportedSectionFlags,
    TlsSectionUnavailable,
    StripSection,
    SectionFlagsConflict,
    SectionTypeConflict,
    UnsupportedNobitsSection,
})!Section.Index {
    const gpa = elf.base.comp.gpa;
    if (opts.flags.INFO_LINK or
        opts.flags.LINK_ORDER or
        opts.flags.OS_NONCONFORMING or
        (opts.flags.EXECINSTR and opts.flags.WRITE) or
        (opts.flags.EXECINSTR and opts.flags.TLS))
    {
        return error.UnsupportedSectionFlags;
    }
    if (opts.flags.TLS and elf.ni.tls == .none) {
        assert(!elf.base.comp.config.any_non_single_threaded);
        return error.TlsSectionUnavailable;
    }

    if (elf.base.comp.config.debug_format == .strip and
        opts.type == .PROGBITS and
        std.mem.startsWith(u8, opts.name, ".debug_") and
        !opts.flags.ALLOC)
    {
        return error.StripSection;
    }

    if (!elf.base.comp.config.any_unwind_tables and
        (opts.type == .PROGBITS or opts.type == std.elf.SHT.X86_64_UNWIND) and
        std.mem.eql(u8, opts.name, ".eh_frame"))
    {
        return error.StripSection;
    }

    const existing_shndx: Section.Index = existing: {
        const name: []const u8 = switch (elf.ehdrType()) {
            .REL => opts.name,
            .EXEC, .DYN => switch (opts.type) {
                else => unreachable,
                .PROGBITS, .NOBITS, .X86_64_UNWIND => name: {
                    if (std.mem.startsWith(u8, opts.name, ".text.")) break :name ".text";
                    if (std.mem.startsWith(u8, opts.name, ".rodata.")) break :name ".rodata";
                    if (std.mem.startsWith(u8, opts.name, ".data.rel.ro.")) break :name ".data.rel.ro";
                    if (std.mem.startsWith(u8, opts.name, ".data.")) break :name ".data";
                    if (std.mem.startsWith(u8, opts.name, ".tdata.")) break :name ".tdata";
                    if (std.mem.startsWith(u8, opts.name, ".gcc_except_table.")) break :name ".gcc_except_table";
                    if (std.mem.eql(u8, opts.name, ".bss")) break :name ".bss";
                    if (std.mem.startsWith(u8, opts.name, ".bss.")) break :name ".bss";
                    if (std.mem.eql(u8, opts.name, ".tbss")) break :name ".tbss";
                    if (std.mem.startsWith(u8, opts.name, ".tbss.")) break :name ".tbss";
                    break :name opts.name;
                },
                .INIT_ARRAY => break :existing try elf.getOrCreateInitFiniArraySection(
                    &elf.shndx.init_array,
                    .INIT_ARRAY,
                    ".init_array",
                    "__init_array_start",
                    "__init_array_end",
                ),
                .FINI_ARRAY => break :existing try elf.getOrCreateInitFiniArraySection(
                    &elf.shndx.fini_array,
                    .FINI_ARRAY,
                    ".fini_array",
                    "__fini_array_start",
                    "__fini_array_end",
                ),
                .PREINIT_ARRAY => break :existing try elf.getOrCreateInitFiniArraySection(
                    &elf.shndx.preinit_array,
                    .PREINIT_ARRAY,
                    ".preinit_array",
                    "__preinit_array_start",
                    "__preinit_array_end",
                ),
            },
        };
        const name_ref: Section.Merge.Entry.Ref(.shstrtab) = try .fromString(name, elf);
        const gop = try elf.section_by_name.getOrPut(gpa, name_ref);
        if (gop.found_existing) {
            break :existing @fromBackingInt(@intCast(gop.index + 1)); // +1 to account for SHN_UDNEF
        }
        errdefer assert(elf.section_by_name.pop().?.key == name_ref);
        const parent_node: MappedFile.Node.Index = parent: {
            if (!opts.flags.ALLOC) break :parent elf.ni.elf;
            if (opts.flags.EXECINSTR) break :parent elf.ni.text;
            if (opts.flags.TLS) break :parent elf.ni.tls.unwrap().?;
            if (opts.flags.WRITE) break :parent elf.ni.data;
            break :parent elf.ni.rodata;
        };
        assert(gop.index == elf.shdrs.items.len);
        return elf.addSection(parent_node, .{
            .name = name,
            .type = switch (opts.type) {
                else => unreachable,
                .PROGBITS => .NULL, // size is 0
                .NOBITS => switch (elf.ehdrType()) {
                    .REL => .NOBITS,
                    .EXEC, .DYN => return error.UnsupportedNobitsSection,
                },
                .X86_64_UNWIND,
                .INIT_ARRAY,
                .FINI_ARRAY,
                .PREINIT_ARRAY,
                => |t| t,
            },
            .flags = flags: {
                // We need to decompress the section for linking.
                var flags = opts.flags;
                flags.COMPRESSED = false;
                break :flags flags;
            },
            .entsize = switch (opts.type) {
                else => unreachable,
                .PROGBITS, .NOBITS, .X86_64_UNWIND => std.math.lossyCast(u32, opts.entsize),
                .INIT_ARRAY, .FINI_ARRAY, .PREINIT_ARRAY => elf.targetPtrSize(),
            },
            .addralign = switch (opts.type) {
                else => unreachable,
                .PROGBITS, .NOBITS, .X86_64_UNWIND => .@"1",
                .INIT_ARRAY, .FINI_ARRAY, .PREINIT_ARRAY => .fromByteUnits(elf.targetPtrSize()),
            },
            .node_tag = switch (opts.type) {
                else => unreachable,
                .PROGBITS, .X86_64_UNWIND, .INIT_ARRAY, .FINI_ARRAY, .PREINIT_ARRAY => .custom,
                .NOBITS => null,
            },
        });
    };
    switch (elf.shdrPtr(existing_shndx)) {
        inline else => |shdr| {
            // Validate that the input is compatible with this section
            const cur_flags = elf.targetLoad(&shdr.flags).shf;
            if (cur_flags.EXECINSTR != opts.flags.EXECINSTR or
                cur_flags.WRITE != opts.flags.WRITE or
                cur_flags.TLS != opts.flags.TLS)
            {
                return error.SectionFlagsConflict;
            }

            const existing_type = elf.targetLoad(&shdr.type);

            switch (opts.type) {
                else => unreachable,
                .PROGBITS, .X86_64_UNWIND => switch (existing_type) {
                    .NULL, .PROGBITS, .X86_64_UNWIND => {},
                    else => return error.SectionTypeConflict,
                },
                .NOBITS,
                .INIT_ARRAY,
                .FINI_ARRAY,
                .PREINIT_ARRAY,
                => |t| if (existing_type != t) return error.SectionTypeConflict,
            }

            // All okay, combine the section flags
            elf.targetStore(&shdr.flags, .{ .shf = .{
                .EXECINSTR = cur_flags.EXECINSTR,
                .WRITE = cur_flags.WRITE,
                .TLS = cur_flags.TLS,
                .ALLOC = cur_flags.ALLOC or opts.flags.ALLOC,
                .STRINGS = cur_flags.STRINGS and opts.flags.STRINGS,
                .MERGE = cur_flags.MERGE and opts.flags.MERGE,
            } });
        },
    }
    return existing_shndx;
}
fn navMapIndex(elf: *Elf, zcu: *Zcu, nav_index: InternPool.Nav.Index) Error!Node.NavMapIndex {
    const gpa = zcu.gpa;
    const ip = &zcu.intern_pool;
    const nav = ip.getNav(nav_index);

    try elf.nodes.ensureUnusedCapacity(gpa, 3); // shndx_ni, parent_ni, node
    try elf.navs.ensureUnusedCapacity(gpa, 1);

    const nav_gop = elf.navs.getOrPutAssumeCapacity(nav_index);
    const nmi: Node.NavMapIndex = @fromBackingInt(@intCast(nav_gop.index));
    if (!nav_gop.found_existing) {
        const is_code = ip.isFunctionType(nav.resolved.?.type);
        const shndx: Section.Index = section: {
            if (nav.resolved.?.@"linksection".toSlice(ip)) |@"linksection"| {
                if (elf.mapInputSection(.{
                    .name = @"linksection",
                    .flags = .{
                        .ALLOC = true,
                        .EXECINSTR = is_code,
                        .WRITE = !nav.resolved.?.@"const",
                        .TLS = elf.base.comp.config.any_non_single_threaded and
                            nav.resolved.?.@"threadlocal",
                    },
                    .entsize = 0,
                    .type = .PROGBITS,
                })) |shndx| {
                    break :section shndx;
                } else |err| switch (err) {
                    else => |e| return e,
                    error.StripSection,
                    error.TlsSectionUnavailable,
                    error.UnsupportedSectionFlags,
                    error.SectionTypeConflict,
                    error.SectionFlagsConflict,
                    error.UnsupportedNobitsSection,
                    => {}, // fall back to default behavior below

                }
            }
            if (elf.base.comp.config.any_non_single_threaded and nav.resolved.?.@"threadlocal") {
                break :section elf.shndx.tdata;
            } else if (!nav.resolved.?.@"const") {
                break :section .data;
            } else if (is_code) {
                break :section .text;
            } else {
                break :section .data_rel_ro; // TODO: it would be better to use `.rodata` if the NAV value doesn't have relocs
            }
        };
        const shndx_ni = shndx.node(elf);
        const alignment: Alignment = switch (Type.fromInterned(nav.resolved.?.type).zigTypeTag(zcu)) {
            .@"fn" => a: {
                const mod = zcu.navFileScope(nav_index).mod.?;
                const target = &mod.resolved_target.result;
                break :a .fromIp(switch (nav.resolved.?.@"align") {
                    else => |a| a.maxStrict(target_util.minFunctionAlignment(target)),
                    .none => switch (mod.optimize_mode) {
                        .debug, .safe, .fast => target_util.defaultFunctionAlignment(target),
                        .small => target_util.minFunctionAlignment(target),
                    }.maxStrict(Type.fromInterned(nav.resolved.?.type).abiAlignment(zcu)),
                });
            },
            else => switch (nav.resolved.?.@"align") {
                .none => .fromIp(Type.fromInterned(nav.resolved.?.type).abiAlignment(zcu)),
                else => |a| .fromIp(a),
            },
        };
        const parent_ni = if (is_code)
            try Zav.Range.getOrCreate(elf, shndx_ni, .compile_unit_ranges, alignment)
        else
            shndx_ni;
        try shndx.ensureAligned(elf, alignment);
        const node = elf.addNodeAssumeCapacity(try parent_ni.addFloatingChild(gpa, &elf.mf, .{
            .alignment = alignment,
        }), .{ .nav = nmi });
        nav_gop.value_ptr.* = .{
            .first_symbol = .null,
            .first_reloc = .none,
        };
        _ = try elf.addLocalSymbol(.{
            .node = .wrap(node),
            .name = nav.fqn.toSlice(ip),
            .value = 0,
            .size = 0,
            .type = elf.navType(nav.resolved.?),
            .shndx = shndx,
        });
    }
    return nmi;
}

fn uavMapIndex(
    elf: *Elf,
    uav_val: InternPool.Index,
    uav_align: InternPool.Alignment,
) Error!Node.UavMapIndex {
    const gpa = elf.base.comp.gpa;
    const zcu = elf.base.comp.zcu.?;

    try elf.nodes.ensureUnusedCapacity(gpa, 1);
    try elf.uavs.ensureUnusedCapacity(gpa, 1);
    try elf.pending_uavs.ensureUnusedCapacity(gpa, 1);

    const abi_align = Value.fromInterned(uav_val).typeOf(zcu).abiAlignment(zcu);
    const resolved_align: Alignment = switch (uav_align) {
        .none => .fromIp(abi_align),
        else => |a| .fromIp(a.maxStrict(abi_align)),
    };

    const uav_gop = elf.uavs.getOrPutAssumeCapacity(uav_val);
    const umi: Node.UavMapIndex = @fromBackingInt(@intCast(uav_gop.index));
    if (!uav_gop.found_existing) {
        const shndx: Section.Index = .data_rel_ro; // TODO: it would be better to use `.rodata` if the UAV value doesn't have relocs
        try shndx.ensureAligned(elf, resolved_align);
        const node = elf.addNodeAssumeCapacity(try shndx.node(elf).addFloatingChild(gpa, &elf.mf, .{
            .moved = true, // see assert at end of `genUav`
            .alignment = resolved_align,
        }), .{ .uav = umi });
        var name_buf: [std.fmt.count("__anon_{d}", .{std.math.maxInt(u32)})]u8 = undefined;
        const name = std.mem.print(&name_buf, "__anon_{d}", .{umi}) catch unreachable;
        uav_gop.value_ptr.* = .{
            .first_symbol = .null,
            .first_reloc = .none,
        };
        _ = try elf.addLocalSymbol(.{
            .node = .wrap(node),
            .name = name,
            .value = 0,
            .size = 0,
            .type = .OBJECT,
            .shndx = shndx,
        });
        elf.const_prog_node.increaseEstimatedTotalItems(1);
        elf.pending_uavs.appendAssumeCapacity(umi);
    } else {
        const node = uav_gop.value_ptr.node(elf);
        const shndx = elf.getNodeShndx(node);
        try shndx.ensureAligned(elf, resolved_align);
        if (resolved_align.order(node.alignment(&elf.mf)).compare(.gt)) {
            try node.realign(gpa, &elf.mf, resolved_align);
        }
    }
    return umi;
}

/// Internal error set used by input parsing functions `loadObject`, `loadArchive`, `loadDso`.
const LoadParseInputError = Error || Io.File.SeekError || Io.Reader.Error;

/// Returns `error.BadMagic` if a DSO or static archive has an incorrect magic number, which
/// indicates to the frontend that the input could be a GNU ld script instead.
pub fn loadInput(elf: *Elf, input: link.Input) (link.Error || error{BadMagic})!void {
    const diags = &elf.base.comp.link_diags;
    elf.loadInputInner(input) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return diags.fail(
            "failed to write output file: {t}",
            .{elf.mf.io_err.?},
        ),
    };
    try elf.updateSegmentLoadAddresses();
}
fn loadInputInner(elf: *Elf, input: link.Input) (Error || error{BadMagic})!void {
    const comp = elf.base.comp;
    const diags = &comp.link_diags;
    const io = comp.io;
    var buf: [4096]u8 = undefined;
    switch (input) {
        .object => |object| {
            var fr = object.file.reader(io, &buf);
            elf.loadObject(object.path, null, &fr, .{
                .offset = fr.logicalPos(),
                .size = fr.getSize() catch |err| switch (err) {
                    error.Canceled => |e| return e,
                    else => |e| return diags.fail(
                        "failed to stat \"{f}\": {t}",
                        .{ object.path.fmtEscapeString(), e },
                    ),
                },
            }) catch |err| switch (err) {
                else => |e| return e,
                error.EndOfStream => return diags.failParse(
                    object.path,
                    "unexpected eof",
                    .{},
                ),
                error.AccessDenied, error.Unexpected, error.Unseekable => |e| return diags.fail(
                    "failed to read \"{f}\": {t}",
                    .{ object.path.fmtEscapeString(), e },
                ),
                error.ReadFailed => switch (fr.err.?) {
                    error.Canceled => |e| return e,
                    else => |e| return diags.fail(
                        "failed to read \"{f}\": {t}",
                        .{ object.path.fmtEscapeString(), e },
                    ),
                },
            };
        },
        .archive => |archive| {
            var fr = archive.file.reader(io, &buf);
            elf.loadArchive(archive.path, &fr) catch |err| switch (err) {
                else => |e| return e,
                error.EndOfStream => return diags.failParse(
                    archive.path,
                    "unexpected eof",
                    .{},
                ),
                error.AccessDenied, error.Unexpected, error.Unseekable => |e| return diags.fail(
                    "failed to read \"{f}\": {t}",
                    .{ archive.path.fmtEscapeString(), e },
                ),
                error.ReadFailed => switch (fr.err.?) {
                    error.Canceled => |e| return e,
                    else => |e| return diags.fail(
                        "failed to read \"{f}\": {t}",
                        .{ archive.path.fmtEscapeString(), e },
                    ),
                },
            };
        },
        .dso => |dso| {
            try elf.needed.ensureUnusedCapacity(elf.base.comp.gpa, 1);
            var fr = dso.file.reader(io, &buf);
            elf.loadDso(dso.path, dso.fallback_soname, &fr) catch |err| switch (err) {
                else => |e| return e,
                error.EndOfStream => return diags.failParse(dso.path, "unexpected eof", .{}),
                error.AccessDenied, error.Unexpected, error.Unseekable => |e| return diags.fail(
                    "failed to read {qf}: {t}",
                    .{ dso.path, e },
                ),
                error.ReadFailed => switch (fr.err.?) {
                    error.Canceled => |e| return e,
                    else => |e| return diags.fail("failed to read {qf}: {t}", .{ dso.path, e }),
                },
            };
        },
        .res => unreachable,
        .tbd => unreachable,
    }
}
fn loadArchive(elf: *Elf, path: std.Build.Cache.Path, fr: *Io.File.Reader) (LoadParseInputError || error{BadMagic})!void {
    const trace = tracy.trace(@src());
    defer trace.end();
    trace.addTextFmt("{f}", .{path.fmtEscapeString()});

    const comp = elf.base.comp;
    const gpa = comp.gpa;
    const diags = &comp.link_diags;
    const r = &fr.interface;

    log.debug("loadArchive({f})", .{path.fmtEscapeString()});

    if (elf.ehdrType() == .REL) return; // this input does not affect the output artifact

    {
        const magic = r.take(std.elf.ARMAG.len) catch |err| switch (err) {
            error.ReadFailed => |e| return e,
            error.EndOfStream => return error.BadMagic,
        };
        if (!std.mem.eql(u8, magic, std.elf.ARMAG)) {
            return error.BadMagic;
        }
    }
    var strtab: Io.Writer.Allocating = .init(gpa);
    defer strtab.deinit();
    while (r.takeStruct(std.elf.ar_hdr, .native)) |header| {
        if (!std.mem.eql(u8, &header.ar_fmag, std.elf.ARFMAG))
            return diags.failParse(path, "bad file magic", .{});
        const offset = fr.logicalPos();
        const size = header.size() catch
            return diags.failParse(path, "bad member size", .{});
        if (std.mem.eql(u8, &header.ar_name, std.elf.STRNAME)) {
            strtab.clearRetainingCapacity();
            try strtab.ensureTotalCapacityPrecise(size);
            r.streamExact(&strtab.writer, size) catch |err| switch (err) {
                else => |e| return e,
                error.WriteFailed => return error.OutOfMemory,
            };
            continue;
        }
        load_object: {
            if (std.mem.eql(u8, &header.ar_name, std.elf.SYMNAME) or
                std.mem.eql(u8, &header.ar_name, std.elf.SYM64NAME) or
                std.mem.eql(u8, &header.ar_name, std.elf.SYMDEFNAME) or
                std.mem.eql(u8, &header.ar_name, std.elf.SYMDEFSORTEDNAME))
            {
                break :load_object;
            }
            const member = header.name() orelse (member: {
                const strtab_offset = (header.nameOffset() catch |err| switch (err) {
                    error.Overflow => break :member error.Overflow,
                    error.InvalidCharacter => break :load_object,
                }) orelse break :load_object;
                const strtab_written = strtab.written();
                if (strtab_offset > strtab_written.len) break :member error.Overflow;
                const member = std.mem.sliceTo(strtab_written[strtab_offset..], '\n');
                break :member if (std.mem.endsWith(u8, member, "/"))
                    member[0 .. member.len - "/".len]
                else
                    member;
            } catch |err| switch (err) {
                error.Overflow => return diags.failParse(path, "bad member name offset", .{}),
            });
            try elf.loadObject(path, member, fr, .{ .offset = offset, .size = size });
        }
        try fr.seekTo(std.mem.alignForward(u64, offset + size, 2));
    } else |err| switch (err) {
        else => |e| return e,
        error.EndOfStream => if (!fr.atEnd()) return error.EndOfStream,
    }
}
fn fmtMemberString(member: ?[]const u8) std.fmt.Alt(?[]const u8, memberStringEscape) {
    return .{ .data = member };
}
fn memberStringEscape(member: ?[]const u8, w: *Io.Writer) Io.Writer.Error!void {
    try w.print("({f})", .{std.zig.fmtString(member orelse return)});
}
fn loadObject(
    elf: *Elf,
    path: std.Build.Cache.Path,
    member: ?[]const u8,
    fr: *Io.File.Reader,
    fl: MappedFile.Node.FileLocation,
) LoadParseInputError!void {
    const trace = tracy.trace(@src());
    defer trace.end();
    trace.addTextFmt("{f}{f}", .{ path.fmtEscapeString(), fmtMemberString(member) });

    const comp = elf.base.comp;
    const gpa = comp.gpa;
    const diags = &comp.link_diags;
    const r = &fr.interface;

    const ii: Input.Index = @fromBackingInt(@intCast(elf.inputs.items.len));
    log.debug("loadObject({f}{f})", .{ path.fmtEscapeString(), fmtMemberString(member) });
    elf.checkInputIdent(path, r) catch |err| switch (err) {
        else => |e| return e,
        error.BadMagic => return diags.failParse(path, "bad ELF magic", .{}),
    };

    const input = try elf.inputs.addOne(gpa);
    input.* = .{
        .path = path,
        .member = if (member) |m| try gpa.dupe(u8, m) else null,
        .extra = undefined,
    };
    if (elf.archive) |*archive| {
        // We're creating a static library, so just add this input as an archive member.
        assert(member == null); // don't try to put static library members into other static libraries

        const first_member_oni = archive.header_ni.next(&elf.mf);

        if (first_member_oni.unwrap()) |first_member_ni| switch (elf.getNode(first_member_ni)) {
            .archive_input_member, .archive_elf_member_header => {},
            .elf => unreachable, // always preceded by `.archive_elf_member_header`
            else => unreachable, // never a child of `.archive`
        };

        try elf.nodes.ensureUnusedCapacity(gpa, 1);
        const new_member_ni = elf.addNodeAssumeCapacity(
            try archive.ni.addFooterChildBefore(gpa, &elf.mf, first_member_oni, .{
                .size = Alignment.@"2".forward(@sizeOf(std.elf.ar_hdr) + fl.size),
                .alignment = .@"2",
            }),
            .{ .archive_input_member = ii },
        );
        input.extra = .{ .node = new_member_ni };
        elf.input_prog_node.increaseEstimatedTotalItems(1);

        // The contents of the input will be written to the file by an idle task (`flushInput`), but
        // we do need to write the input's archive member header (`ar_hdr`) now, for two reasons:
        //
        // * If the input file has a long name, we need to add it to the archive member name string
        //   table, which must happen deterministically (i.e. not in an idle task).
        //
        // * `flushInput` needs to know the actual file size (before padding to the alignment).
        const member_ar_hdr: *std.elf.ar_hdr = @ptrCast(
            new_member_ni.slice(&elf.mf)[0..@sizeOf(std.elf.ar_hdr)],
        );
        member_ar_hdr.* = .{
            .ar_name = undefined, // populated below
            .ar_date = "0           ".*,
            .ar_uid = "0     ".*,
            .ar_gid = "0     ".*,
            .ar_mode = "644     ".*,
            .ar_size = undefined, // populated below
            .ar_fmag = std.elf.ARFMAG.*,
        };

        if (std.mem.print(&member_ar_hdr.ar_size, "{d}", .{fl.size})) |size_str| {
            @memset(member_ar_hdr.ar_size[size_str.len..], ' ');
        } else |err| switch (err) {
            error.NoSpaceLeft => return diags.failParse(
                path,
                "file size of {Bi} exceeds maximum size of archive member",
                .{fl.size},
            ),
        }

        const member_name = std.fs.path.basename(path.sub_path);
        // After this call returns, `member_ar_hdr` is invalidated.
        try elf.populateArchiveMemberName(member_ar_hdr, member_name);

        // Since we are not emitting the archive symbol table (yet?) we do not need to parse
        // the symbols in this input.
        return;
    }

    elf.input_pending_index += 1;
    input.extra = .{ .file_symbol = try elf.addLocalSymbol(.{
        .node = .none,
        .name = std.fs.path.stem(member orelse path.sub_path),
        .value = 0,
        .size = 0,
        .type = .FILE,
        .shndx = .ABS,
    }) };

    var input_has_bss = false;
    var input_has_tbss = false;
    const target_endian = elf.targetEndian();
    switch (elf.identClass()) {
        .NONE, _ => unreachable,
        inline else => |class| {
            const ElfN = class.ElfN();
            const ehdr = try r.peekStruct(ElfN.Ehdr, target_endian);

            if (ehdr.type != .REL) return diags.failParse(path, "unsupported object type", .{});
            if (ehdr.machine != elf.ehdrMachine().toElf())
                return diags.failParse(path, "bad machine", .{});
            if (ehdr.shoff == 0) return diags.failParse(path, "missing section headers", .{});
            try fr.seekTo(fl.offset + ehdr.shoff);
            const shnum = std.math.cast(usize, switch (ehdr.shnum) {
                0 => shnum: {
                    if (ehdr.shoff + @sizeOf(ElfN.Shdr) > fl.size) return error.EndOfStream;
                    const null_shdr = try r.peekStruct(ElfN.Shdr, target_endian);
                    break :shnum null_shdr.size;
                },
                1...std.elf.SHN_LORESERVE - 1 => |shnum| shnum,
                std.elf.SHN_LORESERVE...std.elf.SHN_HIRESERVE => return,
            }) orelse return error.OutOfMemory;
            if (shnum <= 1) return;
            if (ehdr.shoff + @as(u64, ehdr.shentsize) * @as(u64, shnum) > fl.size)
                return error.EndOfStream;
            if (ehdr.shentsize < @sizeOf(ElfN.Shdr))
                return diags.failParse(path, "unsupported shentsize", .{});

            const OffsetMap = struct {
                entries: []const Entry,
                const Entry = struct { input_offset: u32, output_offset: Section.Merge.Entry };
                const FindEntryContext = struct {
                    input_offset: u32,
                    fn order(lhs: @This(), rhs: Entry) std.math.Order {
                        return std.math.order(lhs.input_offset, rhs.input_offset);
                    }
                };
                fn get(map: @This(), input_offset: u64) u64 {
                    const entry_index = std.sort.upperBound(Entry, map.entries, FindEntryContext{
                        .input_offset = std.math.lossyCast(u32, input_offset),
                    }, FindEntryContext.order) - 1; // safe because index 0 is at offset 0 so never >rhs
                    const entry = &map.entries[entry_index];
                    return input_offset - entry.input_offset + @backingInt(entry.output_offset);
                }
            };
            const InputSection = struct {
                shdr: ElfN.Shdr,
                placement: union(enum) {
                    none,
                    progbits: Input.Section.Index,
                    merge: struct {
                        index: Section.Merge.Index,
                        map: OffsetMap,
                    },
                    nobits: struct {
                        shndx: Section.Index,
                        offset: u64,
                    },
                },
            };
            const sections = try gpa.alloc(InputSection, shnum);
            defer {
                for (sections) |section| switch (section.placement) {
                    else => {},
                    .merge => |merge| gpa.free(merge.map.entries),
                };
                gpa.free(sections);
            }

            for (sections) |*section| {
                section.* = .{
                    .shdr = try r.peekStruct(ElfN.Shdr, target_endian),
                    .placement = .none,
                };
                try r.discardAll(ehdr.shentsize);
                switch (section.shdr.type) {
                    .NULL, .NOBITS => {},
                    else => if (section.shdr.offset + section.shdr.size > fl.size)
                        return diags.failParse(path, "bad section location", .{}),
                }
            }
            const shstrtab = shstrtab: {
                const shstrndx = switch (ehdr.shstrndx) {
                    std.elf.SHN_UNDEF,
                    std.elf.SHN_LORESERVE...std.elf.SHN_HIRESERVE - 1,
                    => return diags.failParse(path, "missing section names", .{}),
                    std.elf.SHN_UNDEF + 1...std.elf.SHN_LORESERVE - 1 => |shndx| shndx,
                    std.elf.SHN_XINDEX => sections[0].shdr.link,
                };
                if (shstrndx >= shnum) return diags.failParse(path, "missing section names", .{});
                const shdr = &sections[shstrndx].shdr;
                if (shdr.type != .STRTAB) return diags.failParse(path, "invalid shstrtab type", .{});
                const shstrtab = try gpa.alloc(u8, @intCast(shdr.size));
                errdefer gpa.free(shstrtab);
                try fr.seekTo(fl.offset + shdr.offset);
                try r.readSliceAll(shstrtab);
                break :shstrtab shstrtab;
            };
            defer gpa.free(shstrtab);

            try elf.nodes.ensureUnusedCapacity(gpa, shnum - 1);
            try elf.input_sections.ensureUnusedCapacity(gpa, shnum - 1);

            {
                const sections_trace = tracy.traceNamed(@src(), "scan input sections");
                defer sections_trace.end();

                for (sections[1..]) |*section| {
                    if (section.shdr.name >= shstrtab.len) continue;
                    const name = std.mem.sliceTo(shstrtab[section.shdr.name..], 0);

                    switch (section.shdr.type) {
                        .NULL,
                        .REL,
                        .RELA,
                        .STRTAB,
                        .SYMTAB,
                        .SYMTAB_SHNDX,
                        => continue, // special section, handled elsewhere

                        .HASH,
                        .DYNAMIC,
                        .SHLIB,
                        .DYNSYM,
                        .RELR,
                        .GNU_HASH,
                        .GNU_VERDEF,
                        .GNU_VERNEED,
                        .GNU_VERSYM,
                        => |sht| return diags.failParse(
                            path,
                            "section {q} has type SHT_{s} which is illegal in relocatables",
                            .{ name, std.enums.tagName(std.elf.SHT, sht) orelse switch (sht) {
                                .GNU_HASH => "GNU_HASH",
                                .GNU_VERDEF => "GNU_VERDEF",
                                .GNU_VERNEED => "GNU_VERNEED",
                                .GNU_VERSYM => "GNU_VERSYM",
                                else => unreachable,
                            } },
                        ),

                        else => |sht| return diags.failParse(
                            path,
                            "section {q} has unknown type '0x{x}'",
                            .{ name, sht },
                        ),

                        .NOTE,
                        .GROUP,
                        .LLVM_ADDRSIG,
                        .GNU_SFRAME,
                        => continue, // TODO

                        .PROGBITS,
                        .NOBITS,
                        .X86_64_UNWIND,
                        .INIT_ARRAY,
                        .FINI_ARRAY,
                        .PREINIT_ARRAY,
                        => {},
                    }

                    const section_trace = tracy.traceNamed(@src(), "input section");
                    defer section_trace.end();
                    section_trace.addText(name);

                    const shndx = elf.mapInputSection(.{
                        .name = name,
                        .flags = section.shdr.flags.shf,
                        .entsize = section.shdr.entsize,
                        .type = section.shdr.type,
                    }) catch |err| switch (err) {
                        else => |e| return e,
                        error.StripSection => continue,
                        error.TlsSectionUnavailable => switch (section.shdr.size) {
                            0 => continue,
                            else => return diags.failParse(
                                path,
                                "thread-local storage section {q} is incompatible with -fsingle-threaded",
                                .{name},
                            ),
                        },
                        error.UnsupportedSectionFlags => return diags.failParse(
                            path,
                            "unsupported flags for section {q}",
                            .{name},
                        ),
                        error.SectionTypeConflict => return diags.failParse(
                            path,
                            "type of section {q} conflicts with other inputs",
                            .{name},
                        ),
                        error.SectionFlagsConflict => return diags.failParse(
                            path,
                            "flags of section {q} conflict with other inputs",
                            .{name},
                        ),
                        error.UnsupportedNobitsSection => return diags.failParse(
                            path,
                            "unsupported section type SHT_NOBITS for non-bss section {q}",
                            .{name},
                        ),
                    };

                    if (section.shdr.flags.shf.COMPRESSED) {
                        // SHF_COMPRESSED is only allowed on non-alloc sections.
                        if (section.shdr.flags.shf.ALLOC) return diags.failParse(
                            path,
                            "section {q} has conflicting flags SHF_ALLOC and SHF_COMPRESSED",
                            .{name},
                        );
                        if (section.shdr.type != .PROGBITS) return diags.failParse(
                            path,
                            "section {q} has flag SHF_COMPRESSED but is not SHT_PROGBITS",
                            .{name},
                        );
                    }

                    switch (section.shdr.type) {
                        else => unreachable, // handled above

                        .NOBITS => {
                            _ = try elf.section_first_target_reloc.getOrPutValue(gpa, shndx, .none);
                            section.placement = .{ .nobits = .{
                                .shndx = shndx,
                                .offset = try elf.allocNobitsSpace(
                                    shndx,
                                    .fromByteUnits(std.math.ceilPowerOfTwoAssert(
                                        u64,
                                        @max(section.shdr.addralign, 1),
                                    )),
                                    section.shdr.size,
                                ),
                            } };
                            if (shndx == elf.shndx.bss) {
                                input_has_bss = true;
                            } else if (shndx == elf.shndx.tbss) {
                                input_has_tbss = true;
                            } else {
                                assert(elf.ehdrType() == .REL);
                            }
                        },
                        .PROGBITS, .X86_64_UNWIND => {
                            const opts: struct {
                                compression: Input.Section.Compression,
                                addralign: u64,
                                offset: u64,
                                input_size: u64,
                                output_size: u64,
                            } = switch (section.shdr.flags.shf.COMPRESSED) {
                                false => .{
                                    .compression = .none,
                                    .addralign = section.shdr.addralign,
                                    .offset = section.shdr.offset,
                                    .input_size = section.shdr.size,
                                    .output_size = section.shdr.size,
                                },
                                true => opts: {
                                    try fr.seekTo(fl.offset + section.shdr.offset);
                                    const chdr = try r.peekStruct(ElfN.Chdr, target_endian);
                                    break :opts .{
                                        .compression = switch (chdr.type) {
                                            .ZLIB => .zlib,
                                            .ZSTD => .zstd,
                                            else => return diags.failParse(
                                                path,
                                                "unsupported compression type for section `{s}`",
                                                .{name},
                                            ),
                                        },
                                        .addralign = chdr.addralign,
                                        .offset = section.shdr.offset + @sizeOf(ElfN.Chdr),
                                        .input_size = section.shdr.size - @sizeOf(ElfN.Chdr),
                                        .output_size = chdr.size,
                                    };
                                },
                            };
                            const need_align: Alignment = .fromByteUnits(
                                std.math.ceilPowerOfTwoAssert(u64, @max(opts.addralign, 1)),
                            );
                            try shndx.ensureAligned(elf, need_align);

                            if (merge_key: {
                                if (!section.shdr.flags.shf.MERGE) break :merge_key null;
                                if (Section.Merge.Key.get(
                                    section.shdr.entsize,
                                    if (section.shdr.flags.shf.STRINGS) .str else .cst,
                                )) |merge_key| break :merge_key merge_key;
                                section.shdr.flags.shf.MERGE = false;
                                section.shdr.entsize = 0;
                                break :merge_key null;
                            }) |merge_key| {
                                var w: Io.Writer =
                                    .fixed(try gpa.alloc(u8, @intCast(opts.output_size)));
                                defer gpa.free(w.buffer);
                                try fr.seekTo(fl.offset + opts.offset);
                                Input.Section.stream(
                                    elf,
                                    input,
                                    opts.compression,
                                    fr,
                                    opts.input_size,
                                    shndx,
                                    &w,
                                    opts.output_size,
                                ) catch |err| switch (err) {
                                    else => |e| return e,
                                    error.WriteFailed => unreachable,
                                };

                                try elf.merge_sections.ensureUnusedCapacity(gpa, 1);
                                const msi = try Section.Merge.getOrCreateAssumeCapacity(
                                    shndx,
                                    merge_key,
                                    need_align,
                                    elf,
                                );

                                var offset_map: std.ArrayList(OffsetMap.Entry) = .empty;
                                defer offset_map.deinit(gpa);

                                const entry_size = merge_key.entrySize();
                                var offset: u32 = 0;
                                while (offset + entry_size <= w.buffer.len) {
                                    const entry_align = need_align.offset(offset);
                                    const entry = switch (merge_key.kind) {
                                        .cst => w.buffer[offset..][0..entry_size],
                                        .str => entry: {
                                            var end = offset;
                                            while (end + entry_size <= w.buffer.len) : ({
                                                end += entry_size;
                                            }) if (std.mem.allEqual(
                                                u8,
                                                w.buffer[end..][0..entry_size],
                                                0,
                                            )) break;
                                            break :entry w.buffer[offset..end];
                                        },
                                    };
                                    try msi.ensureAdditionalCapacity(entry_align, entry.len, elf);
                                    try offset_map.append(gpa, .{
                                        .input_offset = offset,
                                        .output_offset = msi.getOrPutEntryAssumeCapacity(
                                            entry_align,
                                            entry,
                                            elf,
                                        ),
                                    });
                                    offset += @intCast(entry.len + switch (merge_key.kind) {
                                        .cst => 0,
                                        .str => entry_size,
                                    });
                                }

                                section.placement = .{ .merge = .{
                                    .index = msi,
                                    .map = .{ .entries = try offset_map.toOwnedSlice(gpa) },
                                } };
                                continue;
                            }

                            // For well-known sections, we know that it's fine to have e.g. random
                            // padding, so there's no need to make the sections fixed. For custom
                            // sections, however, we do want fixed nodes to avoid padding.
                            const shndx_ni = shndx.node(elf);
                            const section_node_tag: Section.NodeTag = switch (elf.getNode(shndx_ni)) {
                                else => unreachable,
                                .well_known_section => .well_known,
                                .custom_section => .custom,
                            };

                            const add_node_opts: MappedFile.Node.AddOptions = .{
                                .size = need_align.forward(opts.output_size),
                                .alignment = need_align,
                                .moved = true, // see assert at end of `Input.Section.flush`
                            };
                            const isi: Input.Section.Index = @fromBackingInt(@intCast(
                                elf.input_sections.items.len,
                            ));
                            const ni = elf.addNodeAssumeCapacity(
                                switch (section_node_tag) {
                                    .well_known => try shndx_ni
                                        .addFloatingChild(gpa, &elf.mf, add_node_opts),
                                    .custom => try shndx_ni.addHeaderChildAfter(gpa, &elf.mf, after: {
                                        var node_it = shndx_ni.last(&elf.mf);
                                        while (node_it.unwrap()) |ni| : (node_it = ni.prev(&elf.mf))
                                            switch (ni.position(&elf.mf)) {
                                                .header => break :after .wrap(ni), // last header
                                                .footer, .floating => {},
                                            };
                                        break :after .none;
                                    }, add_node_opts),
                                },
                                .{ .input_section = isi },
                            );
                            elf.input_sections.addOneAssumeCapacity().* = .{
                                .input = ii,
                                .file_location = .{
                                    .offset = fl.offset + opts.offset,
                                    .size = opts.input_size,
                                },
                                // The section vaddr is initially 0, because the symbol addresses are
                                // zero-based. This will eventually be updated by `flushMoved`.
                                .vaddr = 0,
                                .size = opts.output_size,
                                .compression = opts.compression,
                                .node = ni,
                                .first_symbol = .null,
                                .first_target_reloc = .none,
                                .first_reloc = .none,
                            };
                            elf.input_prog_node.increaseEstimatedTotalItems(1);
                            switch (section_node_tag) {
                                .well_known => {},
                                .custom => if (ni == shndx_ni.last(&elf.mf).unwrap().?) {
                                    const offset, const size = ni.location(&elf.mf).resolve(&elf.mf);
                                    shndx.setSize(elf, offset + size);
                                },
                            }
                            section.placement = .{ .progbits = isi };
                        },
                        .INIT_ARRAY => {
                            switch (section.shdr.entsize) {
                                0, class.size() => {},
                                else => return diags.failParse(path, "bad entsize on SHT_INIT_ARRAY shdr", .{}),
                            }
                            if (section.shdr.addralign > class.size()) {
                                return diags.failParse(path, "bad addralign on SHT_INIT_ARRAY shdr", .{});
                            }
                            if (section.shdr.size % class.size() != 0) {
                                return diags.failParse(path, "bad size on SHT_INIT_ARRAY shdr", .{});
                            }
                            const isi = try elf.addInitFiniArrayInputSectionAssumeCapacity(.{
                                .shndx = shndx,
                                .input = ii,
                                .input_section_file_location = .{
                                    .offset = fl.offset + section.shdr.offset,
                                    .size = section.shdr.size,
                                },
                                .input_section_name = name,
                                .priorities = switch (elf.ehdrType()) {
                                    .REL => null,
                                    .DYN, .EXEC => elf.init_array_priorities,
                                },
                            });
                            section.placement = .{ .progbits = isi };
                        },
                        .FINI_ARRAY => {
                            switch (section.shdr.entsize) {
                                0, class.size() => {},
                                else => return diags.failParse(path, "bad entsize on SHT_FINI_ARRAY shdr", .{}),
                            }
                            if (section.shdr.addralign > class.size()) {
                                return diags.failParse(path, "bad addralign on SHT_FINI_ARRAY shdr", .{});
                            }
                            if (section.shdr.size % class.size() != 0) {
                                return diags.failParse(path, "bad size on SHT_FINI_ARRAY shdr", .{});
                            }
                            const isi = try elf.addInitFiniArrayInputSectionAssumeCapacity(.{
                                .shndx = shndx,
                                .input = ii,
                                .input_section_file_location = .{
                                    .offset = fl.offset + section.shdr.offset,
                                    .size = section.shdr.size,
                                },
                                .input_section_name = name,
                                .priorities = switch (elf.ehdrType()) {
                                    .REL => null,
                                    .DYN, .EXEC => elf.fini_array_priorities,
                                },
                            });
                            section.placement = .{ .progbits = isi };
                        },
                        .PREINIT_ARRAY => {
                            switch (section.shdr.entsize) {
                                0, class.size() => {},
                                else => return diags.failParse(path, "bad entsize on SHT_PREINIT_ARRAY shdr", .{}),
                            }
                            if (section.shdr.addralign > class.size()) {
                                return diags.failParse(path, "bad addralign on SHT_PREINIT_ARRAY shdr", .{});
                            }
                            if (section.shdr.size % class.size() != 0) {
                                return diags.failParse(path, "bad size on SHT_PREINIT_ARRAY shdr", .{});
                            }
                            const isi = try elf.addInitFiniArrayInputSectionAssumeCapacity(.{
                                .shndx = shndx,
                                .input = ii,
                                .input_section_file_location = .{
                                    .offset = fl.offset + section.shdr.offset,
                                    .size = section.shdr.size,
                                },
                                .input_section_name = name,
                                // Unlike `SHT_INIT_ARRAY` and `SHT_FINI_ARRAY`, `SHT_PREINIT_ARRAY`
                                // does not support specifying "priority" values via section names
                                // like `.preinit_array.00000` and `.preinit_array.12345`.
                                .priorities = null,
                            });
                            section.placement = .{ .progbits = isi };
                        },
                    }
                }
            }

            // This array will exclude the "null" symbol (symtab index 0).
            var symmap: std.ArrayList(union(enum) {
                symbol: Symbol.Id,
                input_section: u32,
            }) = .empty;
            defer symmap.deinit(gpa);

            const symtab_shndx, const symtab_xindices: []const u32 = symtab: {
                var symtab_shndx: u32 = std.elf.SHN_UNDEF;
                var symtab_shndx_section: ?*const InputSection = null;
                for (sections[1..], 1..) |*section, shndx| switch (section.shdr.type) {
                    else => {},
                    .SYMTAB => {
                        if (symtab_shndx == std.elf.SHN_UNDEF) symtab_shndx = @intCast(shndx);
                        if (symtab_shndx != shndx) return diags.failParse(
                            path,
                            "multiple SHT_SYMTAB sections",
                            .{},
                        );
                    },
                    .SYMTAB_SHNDX => {
                        if (symtab_shndx == std.elf.SHN_UNDEF) {
                            if (section.shdr.link == std.elf.SHN_UNDEF) continue;
                            if (section.shdr.link >= shnum) continue;
                            if (sections[section.shdr.link].shdr.type != .SYMTAB) continue;
                            symtab_shndx = section.shdr.link;
                        } else if (section.shdr.link != symtab_shndx) continue;
                        if (symtab_shndx_section) |_| return diags.failParse(
                            path,
                            "multiple SHT_SYMTAB_SHNDX sections target the same SHT_SYMTAB section",
                            .{},
                        );
                        symtab_shndx_section = section;
                    },
                };
                if (symtab_shndx == std.elf.SHN_UNDEF) break :symtab .{ std.elf.SHN_UNDEF, &.{} };
                const section = symtab_shndx_section orelse break :symtab .{ symtab_shndx, &.{} };
                try fr.seekTo(fl.offset + section.shdr.offset);
                if (section.shdr.entsize != @sizeOf(u32)) return diags.failParse(
                    path,
                    "unsupported symtab shndx entsize '{d}'",
                    .{section.shdr.entsize},
                );
                const symnum = std.math.divExact(
                    u32,
                    @intCast(section.shdr.size),
                    @intCast(section.shdr.entsize),
                ) catch return diags.failParse(
                    path,
                    "symtab shndx section size (0x{x}) is not a multiple of entsize (0x{x})",
                    .{ section.shdr.size, section.shdr.entsize },
                );
                break :symtab .{
                    symtab_shndx,
                    try r.readSliceEndianAlloc(gpa, u32, symnum, target_endian),
                };
            };
            defer gpa.free(symtab_xindices);

            if (symtab_shndx != std.elf.SHN_UNDEF) {
                const symtab = &sections[symtab_shndx];

                const symbols_trace = tracy.traceNamed(@src(), "scan input symbols");
                defer symbols_trace.end();

                if (symtab.shdr.entsize < @sizeOf(ElfN.Sym)) return diags.failParse(
                    path,
                    "unsupported symtab entsize '{d}'",
                    .{symtab.shdr.entsize},
                );

                const strtab = strtab: {
                    if (symtab.shdr.link == std.elf.SHN_UNDEF or symtab.shdr.link >= shnum)
                        return diags.failParse(path, "missing symbol names", .{});
                    const shdr = &sections[symtab.shdr.link].shdr;
                    if (shdr.type != .STRTAB)
                        return diags.failParse(path, "invalid strtab type", .{});
                    const strtab = try gpa.alloc(u8, @intCast(shdr.size));
                    errdefer gpa.free(strtab);
                    try fr.seekTo(fl.offset + shdr.offset);
                    try r.readSliceAll(strtab);
                    break :strtab strtab;
                };
                defer gpa.free(strtab);

                const symnum = std.math.divExact(
                    u32,
                    @intCast(symtab.shdr.size),
                    @intCast(symtab.shdr.entsize),
                ) catch return diags.failParse(
                    path,
                    "symtab section size (0x{x}) is not a multiple of entsize (0x{x})",
                    .{ symtab.shdr.size, symtab.shdr.entsize },
                );
                if (symtab_xindices.len > 0 and symtab_xindices.len != symnum) return diags.failParse(
                    path,
                    "symtab shndx count '{d}' does not match symtab count '{d}'",
                    .{ symtab_xindices.len, symnum },
                );

                try symmap.resize(gpa, symnum -| 1); // -1 to exclude "null" symbol
                try fr.seekTo(fl.offset + symtab.shdr.offset + symtab.shdr.entsize); // +entsize to skip "null" symbol
                for (symmap.items, 1..) |*symbol, symndx| {
                    symbol.* = .{ .symbol = .null };
                    const input_symbol = try r.peekStruct(ElfN.Sym, target_endian);
                    try r.discardAll64(symtab.shdr.entsize);

                    if (input_symbol.name >= strtab.len) return diags.failParse(
                        path,
                        "symbol '{d}' invalid name",
                        .{symndx},
                    );

                    const input_shndx = switch (input_symbol.shndx) {
                        std.elf.SHN_UNDEF...std.elf.SHN_LORESERVE - 1 => |shndx| shndx,
                        std.elf.SHN_LORESERVE...std.elf.SHN_HIRESERVE - 1 => std.elf.SHN_UNDEF,
                        std.elf.SHN_XINDEX => if (symtab_xindices.len > 0)
                            symtab_xindices[symndx]
                        else
                            return diags.failParse(path, "missing symtab shndx table", .{}),
                    };
                    if (input_shndx >= shnum) return diags.failParse(
                        path,
                        "invalid symbol '{d}' shndx '{d}'",
                        .{ symndx, input_symbol.shndx },
                    );

                    const name = std.mem.sliceTo(strtab[input_symbol.name..], 0);

                    const symbol_trace = tracy.traceNamed(@src(), "input symbol");
                    defer symbol_trace.end();
                    symbol_trace.addText(name);

                    const sym_type: std.elf.STT = switch (input_symbol.info.type) {
                        .NOTYPE, .OBJECT, .FUNC, .TLS => |t| t,
                        .SECTION => switch (input_symbol.shndx) {
                            std.elf.SHN_UNDEF, std.elf.SHN_ABS, std.elf.SHN_COMMON => {
                                return diags.failParse(
                                    path,
                                    "non-section symbol {q} has type STT_SECTION",
                                    .{
                                        std.mem.sliceTo(
                                            shstrtab[sections[input_symbol.shndx].shdr.name..],
                                            0,
                                        ),
                                    },
                                );
                            },
                            else => {
                                symbol.* = .{ .input_section = input_shndx };
                                continue;
                            },
                        },
                        .COMMON => switch (input_symbol.shndx) {
                            else => return diags.failParse(
                                path,
                                "non-common symbol {q} has type STT_COMMON",
                                .{name},
                            ),
                            std.elf.SHN_COMMON => .COMMON,
                        },
                        .FILE, _ => continue,
                    };

                    const symbol_oni: MappedFile.Node.Index.Optional, const output_shndx: Section.Index, const symbol_value: u64 = switch (input_symbol.shndx) {
                        std.elf.SHN_UNDEF => switch (input_symbol.info.bind) {
                            else => |bind| return diags.failParse(
                                path,
                                "symbol {q} has unsupported binding (0x{x})",
                                .{ name, bind },
                            ),
                            .LOCAL => continue,
                            .GLOBAL, .WEAK, .GNU_UNIQUE => |bind| {
                                const gsi = elf.addGlobalSymbol(.{
                                    .node = .none,
                                    .name = name,
                                    .value = input_symbol.value,
                                    .size = input_symbol.size,
                                    .type = sym_type,
                                    .bind = switch (bind) {
                                        .WEAK, .GNU_UNIQUE => .weak,
                                        .GLOBAL => .strong,
                                        else => unreachable,
                                    },
                                    .visibility = input_symbol.other.visibility,
                                    .shndx = .UNDEF,
                                }) catch |err| switch (err) {
                                    error.MultipleDefinitions => unreachable, // shndx is .UNDEF
                                    error.MultipleDefaultVersions => unreachable, // shndx is .UNDEF
                                    error.UndefinedDefaultVersion => return diags.failParse(
                                        path,
                                        "symbol {q} specifies default version without defining it",
                                        .{name},
                                    ),
                                    else => |e| return e,
                                };
                                symbol.* = .{ .symbol = gsi.id() };
                                continue;
                            },
                        },

                        std.elf.SHN_COMMON => sym: {
                            if (input_symbol.info.bind != .GLOBAL) {
                                return diags.failParse(
                                    path,
                                    "common symbol {q} must have bind STB_GLOBAL",
                                    .{name},
                                );
                            }
                            if (sym_type != .COMMON and sym_type != .OBJECT) {
                                return diags.failParse(
                                    path,
                                    "common symbol {q} must have type STT_COMMON or STT_OBJECT",
                                    .{name},
                                );
                            }
                            break :sym .{ .none, .COMMON, input_symbol.value };
                        },

                        std.elf.SHN_ABS => .{ .none, .ABS, input_symbol.value },

                        else => sym: {
                            const node, const value = switch (sections[input_shndx].placement) {
                                .none => continue,
                                .progbits => |isi| .{ isi.ptr(elf).node, input_symbol.value },
                                .merge => |merge| .{
                                    merge.index.ptr(elf).node,
                                    merge.map.get(input_symbol.value),
                                },
                                .nobits => |nobits| {
                                    const section_base: u64 = switch (elf.ehdrType()) {
                                        .REL => 0,
                                        .EXEC, .DYN => base: {
                                            if (elf.ni.tls != .none and nobits.shndx == elf.shndx.tbss)
                                                break :base elf.tbssOffset();
                                            assert(nobits.shndx == elf.shndx.bss);
                                            break :base nobits.shndx.vaddr(elf);
                                        },
                                    };
                                    break :sym .{
                                        .none,
                                        nobits.shndx,
                                        section_base + nobits.offset + input_symbol.value,
                                    };
                                },
                            };
                            break :sym .{
                                .wrap(node),
                                elf.getNodeShndx(node),
                                elf.getNodeVAddr(node) + value,
                            };
                        },
                    };

                    switch (input_symbol.info.bind) {
                        else => |bind| return diags.failParse(
                            path,
                            "symbol {q} has unsupported binding (0x{x})",
                            .{ name, bind },
                        ),
                        .LOCAL => {
                            const lsi = try elf.addLocalSymbol(.{
                                .node = symbol_oni,
                                .name = name,
                                .value = symbol_value,
                                .size = input_symbol.size,
                                .type = sym_type,
                                .shndx = output_shndx,
                            });
                            symbol.* = .{ .symbol = lsi.id() };
                        },
                        .GLOBAL, .WEAK, .GNU_UNIQUE => |bind| {
                            const gsi = elf.addGlobalSymbol(.{
                                .node = symbol_oni,
                                .name = name,
                                .value = symbol_value,
                                .size = input_symbol.size,
                                .type = sym_type,
                                .bind = switch (bind) {
                                    .WEAK, .GNU_UNIQUE => .weak,
                                    .GLOBAL => .strong,
                                    else => unreachable,
                                },
                                .visibility = input_symbol.other.visibility,
                                .shndx = output_shndx,
                            }) catch |err| switch (err) {
                                error.MultipleDefinitions => return diags.failParse(
                                    path,
                                    "multiple definitions of {q}",
                                    .{name},
                                ),
                                error.MultipleDefaultVersions => return diags.failParse(
                                    path,
                                    "multiple default versions of {q}",
                                    .{parseVersionedSymbolName(name).name},
                                ),
                                error.UndefinedDefaultVersion => unreachable, // shndx is not `.UNDEF` (i.e. the symbol is defined)
                                else => |e| return e,
                            };
                            symbol.* = .{ .symbol = gsi.id() };
                        },
                    }
                }
            }

            {
                const all_relocs_trace = tracy.traceNamed(@src(), "scan input relocations");
                defer all_relocs_trace.end();
                for (sections[1..]) |*rel_sec| switch (rel_sec.shdr.type) {
                    else => {},
                    inline .REL, .RELA => |sht| {
                        const relocs_trace = tracy.traceNamed(@src(), "input relocation section");
                        defer relocs_trace.end();

                        if (symtab_shndx == std.elf.SHN_UNDEF or rel_sec.shdr.link != symtab_shndx) {
                            return diags.failParse(path, "relocation section does not link to SHT_SYMTAB section", .{});
                        }
                        if (rel_sec.shdr.info == std.elf.SHN_UNDEF or rel_sec.shdr.info >= shnum) {
                            return diags.failParse(
                                path,
                                "relocation section 'sh_info' refers to invalid section index '{d}'",
                                .{rel_sec.shdr.info},
                            );
                        }
                        const Rel = switch (sht) {
                            else => comptime unreachable,
                            .REL => ElfN.Rel,
                            .RELA => ElfN.Rela,
                        };
                        if (rel_sec.shdr.entsize < @sizeOf(Rel))
                            return diags.failParse(path, "unsupported rel entsize", .{});

                        const loc_sec = &sections[rel_sec.shdr.info];
                        relocs_trace.addText(std.mem.sliceTo(shstrtab[loc_sec.shdr.name..], 0));
                        const loc_node = switch (loc_sec.placement) {
                            .none => continue,
                            .progbits => |isi| isi.ptr(elf).node,
                            .merge, .nobits => |_, placement| return diags.failParse(
                                path,
                                "cannot apply relocation in {s} section {q}",
                                .{
                                    switch (placement) {
                                        else => unreachable,
                                        .merge => "SHF_MERGE",
                                        .nobits => "SHT_NOBITS",
                                    },
                                    std.mem.sliceTo(shstrtab[loc_sec.shdr.name..], 0),
                                },
                            ),
                        };
                        elf.resetNodeRelocs(loc_node);

                        const relnum = std.math.divExact(
                            u32,
                            @intCast(rel_sec.shdr.size),
                            @intCast(rel_sec.shdr.entsize),
                        ) catch return diags.failParse(
                            path,
                            "relocation section size (0x{x}) is not a multiple of entsize (0x{x})",
                            .{ rel_sec.shdr.size, rel_sec.shdr.entsize },
                        );
                        try elf.ensureUnusedRelocCapacity(loc_node, relnum);
                        try fr.seekTo(fl.offset + rel_sec.shdr.offset);
                        for (0..relnum) |_| {
                            const rel = try r.peekStruct(Rel, target_endian);
                            try r.discardAll64(rel_sec.shdr.entsize);
                            if (rel.info.sym == 0) continue;
                            const si = rel.info.sym - 1;
                            if (si > symmap.items.len) return diags.failParse(
                                path,
                                "relocation target symbol index {d} exceeds symtab size",
                                .{rel.info.sym},
                            );
                            const target: Reloc.Target, const addend: i64 = switch (symmap.items[si]) {
                                .symbol => |symbol| switch (symbol) {
                                    .null => {
                                        diags.addParseError(
                                            path,
                                            "unsupported symbol at index {d} required for relocation",
                                            .{rel.info.sym},
                                        );
                                        continue;
                                    },
                                    else => .{ .{ .symbol = symbol }, rel.addend },
                                },
                                .input_section => |input_shndx| switch (sections[input_shndx].placement) {
                                    .none => {
                                        if (sections[input_shndx].shdr.type == .NOTE) {
                                            // TODO: don't emit this error for now, it breaks
                                            // linking libc on some systems
                                            continue;
                                        }
                                        diags.addParseError(
                                            path,
                                            "unsupported section symbol at index {d} required for relocation",
                                            .{rel.info.sym},
                                        );
                                        continue;
                                    },
                                    .progbits => |isi| .{
                                        .{ .node = isi.ptr(elf).node },
                                        rel.addend,
                                    },
                                    .merge => |merge| .{
                                        .{ .node = merge.index.ptr(elf).node },
                                        @bitCast(merge.map.get(std.math.cast(u32, rel.addend) orelse {
                                            diags.addParseError(
                                                path,
                                                "unsupported addend {d} for merge section",
                                                .{rel.addend},
                                            );
                                            continue;
                                        })),
                                    },
                                    .nobits => |nobits| .{
                                        .{ .section = nobits.shndx },
                                        @as(i64, @bitCast(nobits.offset)) +% rel.addend,
                                    },
                                },
                            };
                            const rt: MachineRelocType = .wrap(rel.info.type, elf);
                            elf.addRelocAssumeCapacity(
                                loc_node,
                                rel.offset - loc_sec.shdr.addr,
                                target,
                                addend,
                                rt,
                            ) catch |err| switch (err) {
                                else => |e| return e,
                                error.UnknownRelocation => diags.addParseError(
                                    path,
                                    "unknown relocation type '{f}'",
                                    .{rt.fmt(elf)},
                                ),
                                error.NonStaticRelocation => diags.addParseError(
                                    path,
                                    "non-static relocation type '{f}'",
                                    .{rt.fmt(elf)},
                                ),
                                error.UnimplementedRelocation => diags.addParseError(
                                    path,
                                    "TODO(Elf2): unimplemented relocation type '{f}'",
                                    .{rt.fmt(elf)},
                                ),
                            };
                        }
                    },
                };
            }
            if (input_has_bss) try elf.ni.data.resized(gpa, &elf.mf);
            if (input_has_tbss) try elf.ni.tls.unwrap().?.resized(gpa, &elf.mf);
        },
    }
}
/// This function may resize the archive header, so therefore invalidates `member_ar_hdr`.
fn populateArchiveMemberName(elf: *Elf, member_ar_hdr: *std.elf.ar_hdr, member_name: []const u8) Error!void {
    if (std.mem.print(&member_ar_hdr.ar_name, "{s}/", .{member_name})) |name_str| {
        @memset(member_ar_hdr.ar_name[name_str.len..], ' ');
        return;
    } else |err| switch (err) {
        error.NoSpaceLeft => {}, // handled below
    }

    const gpa = elf.base.comp.gpa;
    const archive_header_ni = elf.archive.?.header_ni;

    // The member's name is too big to put directly in the `ar_name` field, so it needs to go in the
    // "long name" string table instead (in the special member named "//").

    _, const old_archive_header_size = archive_header_ni.location(&elf.mf).resolve(&elf.mf);

    // We're going to add a new string at the end of the table. Update `member_ar_hdr` first,
    // because resizing the string table will invalidate it.
    const string_table_offset = old_archive_header_size - (std.elf.ARMAG.len + @sizeOf(std.elf.ar_hdr));
    if (std.mem.print(&member_ar_hdr.ar_name, "/{d}", .{string_table_offset})) |name_str| {
        @memset(member_ar_hdr.ar_name[name_str.len..], ' ');
    } else |inner_err| switch (inner_err) {
        error.NoSpaceLeft => {
            // The string table offset is itself too big to represent. This means the string table's
            // *size* is definitely too big to represent (we only get 10 bytes for that whereas we
            // get 16 here!), so as long as we still add the string, we're guaranteed to get a link
            // error for that reason. Therefore, we can just ignore this error and carry on.
        },
    }

    // We set the size of the archive header node exactly, because we want padding bytes to go into
    // the root `.archive` node. That way, those bytes could still be used to grow the string table
    // if necessary, but they could also be used for new archive members.
    try archive_header_ni.resizeLeaf(gpa, &elf.mf, old_archive_header_size + member_name.len + 2);

    const dest_slice = archive_header_ni.slice(&elf.mf)[@intCast(old_archive_header_size)..];
    @memcpy(dest_slice[0 .. dest_slice.len - 2], member_name);
    @memcpy(dest_slice[dest_slice.len - 2 ..], "/\n"); // yes, the terminator is weird
}
fn loadDso(
    elf: *Elf,
    path: std.Build.Cache.Path,
    fallback_soname: link.Input.Dso.FallbackSoname,
    fr: *Io.File.Reader,
) (LoadParseInputError || error{BadMagic})!void {
    const trace = tracy.trace(@src());
    defer trace.end();
    trace.addTextFmt("{f}", .{path.fmtEscapeString()});

    const comp = elf.base.comp;
    const gpa = comp.gpa;
    const diags = &comp.link_diags;
    const r = &fr.interface;

    log.debug("loadDso({f})", .{path.fmtEscapeString()});
    try elf.checkInputIdent(path, r);

    if (elf.ehdrType() == .REL) return; // this input does not affect the output artifact

    const target_endian = elf.targetEndian();
    switch (elf.identClass()) {
        .NONE, _ => unreachable,
        inline else => |class| {
            const ElfN = class.ElfN();
            const ehdr = try r.peekStruct(ElfN.Ehdr, target_endian);
            if (ehdr.type != .DYN) return diags.failParse(path, "unsupported dso type", .{});
            if (ehdr.machine != elf.ehdrMachine().toElf())
                return diags.failParse(path, "bad machine", .{});
            if (ehdr.shoff == 0) return diags.failParse(path, "missing section headers", .{});
            try fr.seekTo(ehdr.shoff);
            const shnum = std.math.cast(usize, switch (ehdr.shnum) {
                0 => shnum: {
                    const null_shdr = try r.peekStruct(ElfN.Shdr, target_endian);
                    break :shnum null_shdr.size;
                },
                1...std.elf.SHN_LORESERVE - 1 => |shnum| shnum,
                std.elf.SHN_LORESERVE...std.elf.SHN_HIRESERVE => return,
            }) orelse return error.OutOfMemory;
            // We're going to need to know the alignment of every section later.
            const section_aligns = try gpa.alloc(Alignment, shnum);
            defer gpa.free(section_aligns);
            const shdr: struct {
                dynamic: ElfN.Shdr,
                dynsym: ElfN.Shdr,
                dynstr: ElfN.Shdr,
                verdef: ?ElfN.Shdr,
                versym: ?ElfN.Shdr,
            } = shdr: {
                const InputSh = struct {
                    shndx: u32,
                    sh: ElfN.Shdr,
                };
                var opt_dynamic: ?InputSh = null;
                var opt_dynsym: ?InputSh = null;
                var opt_verdef: ?InputSh = null;
                var opt_versym: ?InputSh = null;
                for (section_aligns, 0..) |*section_align, shndx| {
                    const sh = try r.peekStruct(ElfN.Shdr, target_endian);
                    try r.discardAll(ehdr.shentsize);
                    section_align.* = .fromByteUnits(std.math.ceilPowerOfTwoAssert(
                        usize,
                        @intCast(@max(sh.addralign, 1)),
                    ));
                    const ptr: *?InputSh = switch (sh.type) {
                        else => continue,
                        .DYNAMIC => &opt_dynamic,
                        .DYNSYM => &opt_dynsym,
                        .GNU_VERDEF => &opt_verdef,
                        .GNU_VERSYM => &opt_versym,
                    };
                    if (ptr.* != null) {
                        return diags.failParse(path, "multiple SHT_{t} sections", .{sh.type});
                    }
                    ptr.* = .{ .shndx = @intCast(shndx), .sh = sh };
                }

                const dynamic = opt_dynamic orelse {
                    return diags.failParse(path, "missing SHT_DYNAMIC section", .{});
                };
                const dynsym = opt_dynsym orelse {
                    return diags.failParse(path, "missing SHT_DYNSYM section", .{});
                };

                const dynstr_shndx = dynamic.sh.link;
                if (dynstr_shndx >= shnum) {
                    return diags.failParse(path, "SHT_DYNAMIC section does not link to a valid section", .{});
                }
                try fr.seekTo(ehdr.shoff + dynstr_shndx * ehdr.shentsize);
                const dynstr_sh = try r.peekStruct(ElfN.Shdr, target_endian);
                if (dynstr_sh.type != .STRTAB) {
                    return diags.failParse(path, "SHT_DYNAMIC section does not link to a SHT_STRTAB section", .{});
                }

                // Validate all the other shdr `link` fields. After this we won't need the shndx
                // values for anything else.
                if (dynsym.sh.link != dynstr_shndx) {
                    return diags.failParse(path, "SHT_DYNSYM section does not link to the dynamic string table section", .{});
                }
                if (opt_verdef) |verdef| if (verdef.sh.link != dynstr_shndx) {
                    return diags.failParse(path, "SHT_GNU_VERDEF section does not link to the dynamic string table section", .{});
                };
                if (opt_versym) |versym| if (versym.sh.link != dynsym.shndx) {
                    return diags.failParse(path, "SHT_GNU_VERSYM section does not link to the dynamic symbol table section", .{});
                };

                break :shdr .{
                    .dynamic = dynamic.sh,
                    .dynsym = dynsym.sh,
                    .dynstr = dynstr_sh,
                    .verdef = if (opt_verdef) |verdef| verdef.sh else null,
                    .versym = if (opt_versym) |versym| versym.sh else null,
                };
            };

            if (shdr.dynamic.entsize != @sizeOf(ElfN.Addr) * 2) {
                return diags.failParse(path, "bad SHT_DYNAMIC section entsize", .{});
            }
            const dynnum = std.math.divExact(
                u32,
                @intCast(shdr.dynamic.size),
                @sizeOf(ElfN.Addr) * 2,
            ) catch return diags.failParse(
                path,
                "SHT_DYNAMIC section size (0x{x}) is not a multiple of entsize (0x{x})",
                .{ shdr.dynamic.size, @sizeOf(ElfN.Addr) * 2 },
            );

            if (shdr.dynsym.entsize < @sizeOf(ElfN.Sym)) {
                return diags.failParse(path, "dynamic symbol table has invalid entsize", .{});
            }
            const symnum = std.math.divExact(
                u32,
                @intCast(shdr.dynsym.size),
                @intCast(shdr.dynsym.entsize),
            ) catch return diags.failParse(
                path,
                "dynamic symbol table size (0x{x}) is not a multiple of entsize (0x{x})",
                .{ shdr.dynsym.size, shdr.dynsym.entsize },
            );

            const dynstr = try gpa.alloc(u8, @intCast(shdr.dynstr.size));
            defer gpa.free(dynstr);
            try fr.seekTo(shdr.dynstr.offset);
            try r.readSliceAll(dynstr);

            const versym: []std.elf.Versym = versym: {
                const versym_sh = shdr.versym orelse break :versym &.{};
                if (versym_sh.size != symnum * 2) return diags.failParse(
                    path,
                    "SHT_GNU_VERSYM section has invalid size (expected 0x{x}, got 0x{x})",
                    .{ symnum * 2, versym_sh.size },
                );
                const versym = try gpa.alloc(std.elf.Versym, symnum);
                errdefer gpa.free(versym);
                try fr.seekTo(versym_sh.offset);
                try r.readSliceEndian(std.elf.Versym, versym, target_endian);
                break :versym versym;
            };
            defer gpa.free(versym);

            const verdef: []DsoGlobals.String.Optional = verdef: {
                const verdef_sh = shdr.verdef orelse break :verdef &.{};

                const versions_trace = tracy.traceNamed(@src(), "dso versions");
                defer versions_trace.end();

                // This parsing is a bit of a mess because it appears that at this moment in history
                // nobody at GNU was yet aware of the concept of an "array".

                const num_versions = verdef_sh.info;
                if (num_versions > std.math.maxInt(u16)) {
                    return diags.failParse(path, "entry count of SHT_GNU_VERDEF section is too large", .{});
                }

                // First pass: find the largest version index, because they're not actually indices,
                // but rather arbitrary IDs. But it's okay to allocate memory proportional to the
                // largest ID, because (a) glibc does this which suggests that the values should be
                // dense in practice, and more importantly (b) the IDs are only 16 bits long anyway
                // so this will never allocate more than 65k entries.
                var max_ver_ndx: u16 = 0;
                var verdef_offset: u64 = 0;
                for (0..num_versions) |_| {
                    if (verdef_offset + @sizeOf(std.elf.Verdef) > verdef_sh.size) {
                        return diags.failParse(path, "verdef entry exceeds section bounds", .{});
                    }
                    try fr.seekTo(verdef_sh.offset + verdef_offset);
                    const def = try r.peekStruct(std.elf.Verdef, target_endian);
                    if (def.cnt != 0 and def.flags & std.elf.VER_FLG_BASE == 0) {
                        max_ver_ndx = @max(max_ver_ndx, @backingInt(def.ndx));
                    }
                    verdef_offset += def.next;
                }

                const verdef = try gpa.alloc(DsoGlobals.String.Optional, @intCast(max_ver_ndx + 1));
                errdefer gpa.free(verdef);

                @memset(verdef, .none);

                // Second pass: for each version definition, look at its first verdaux entry to get
                // the actual version name.
                verdef_offset = 0;
                for (0..num_versions) |_| {
                    try fr.seekTo(verdef_sh.offset + verdef_offset);
                    const def = try r.peekStruct(std.elf.Verdef, target_endian);
                    if (def.cnt != 0 and def.flags & std.elf.VER_FLG_BASE == 0) {
                        const ver_ndx = @backingInt(def.ndx);
                        if (verdef[ver_ndx] != .none) {
                            return diags.failParse(path, "multiple definitions for symbol version index '{d}'", .{ver_ndx});
                        }
                        if (verdef_offset + def.aux + @sizeOf(std.elf.Verdaux) > verdef_sh.size) {
                            return diags.failParse(path, "verdaux entry exceeds section bounds", .{});
                        }
                        try fr.seekTo(verdef_sh.offset + verdef_offset + def.aux);
                        const aux = try r.peekStruct(std.elf.Verdaux, target_endian);
                        if (aux.name >= shdr.dynstr.size) {
                            return diags.failParse(path, "bad verdaux entry name string", .{});
                        }
                        const version_name = std.mem.sliceTo(dynstr[aux.name..], 0);
                        verdef[ver_ndx] = @fromBackingInt(@intCast(elf.dso_globals.string_bytes.items.len));
                        try elf.dso_globals.string_bytes.ensureUnusedCapacity(gpa, version_name.len + 1);
                        elf.dso_globals.string_bytes.appendSliceAssumeCapacity(version_name);
                        elf.dso_globals.string_bytes.appendAssumeCapacity(0);
                    }
                    verdef_offset += def.next;
                }

                break :verdef verdef;
            };
            defer gpa.free(verdef);

            // Find the DT_SONAME dynamic entry so that it can become our DT_NEEDED entry.
            try fr.seekTo(shdr.dynamic.offset);
            const soname: []const u8 = for (0..dynnum) |_| {
                const tag = try r.takeInt(ElfN.Addr, target_endian);
                const val = try r.takeInt(ElfN.Addr, target_endian);
                if (tag == std.elf.DT_SONAME) {
                    // val is a dynstr index
                    if (val >= dynstr.len) {
                        return diags.failParse(path, "bad soname string", .{});
                    }
                    break std.mem.sliceTo(dynstr[@intCast(val)..], 0);
                }
            } else switch (fallback_soname) {
                .basename => std.fs.path.basename(path.sub_path),
                .full_path => try path.toString(comp.arena),
            };
            const soname_ref: Section.Merge.Entry.Ref(.dynstr) = try .fromString(soname, elf);
            try elf.needed.put(gpa, soname_ref, {});

            const symbols_trace = tracy.traceNamed(@src(), "dso symbols");
            defer symbols_trace.end();

            // Scan the symbol table and populate `elf.dso_globals`.
            const first_global = @min(shdr.dynsym.info, symnum);
            try elf.dso_globals.symbols.ensureUnusedCapacity(gpa, symnum - first_global);
            try fr.seekTo(shdr.dynsym.offset + first_global * shdr.dynsym.entsize);
            for (first_global..symnum) |in_dynsym_index| {
                const sym = try r.peekStruct(ElfN.Sym, target_endian);
                try r.discardAll(@intCast(shdr.dynsym.entsize));

                switch (sym.info.bind) {
                    else => continue,
                    .GLOBAL, .WEAK, .GNU_UNIQUE => {},
                }
                // STV_HIDDEN/STV_INTERNAL symbols should be marked as STB_LOCAL and hence skipped
                // above, but we might as well double-check.
                switch (sym.other.visibility) {
                    .HIDDEN, .INTERNAL => continue,
                    .DEFAULT, .PROTECTED => {},
                }

                if (sym.shndx == std.elf.SHN_UNDEF) continue;
                if (sym.shndx >= shnum) continue;

                if (sym.name >= dynstr.len) {
                    return diags.failParse(path, "bad symbol name string", .{});
                }

                const maybe_version: DsoGlobals.String.Optional, const is_default_version: bool = if (versym.len > 0) switch (versym[in_dynsym_index]) {
                    .LOCAL, .GLOBAL => .{ .none, false },
                    else => |v| version: {
                        if (v.VERSION >= verdef.len or verdef[v.VERSION] == .none) {
                            return diags.failParse(path, "bad symbol version index '{d}'", .{v.VERSION});
                        }
                        break :version .{ verdef[v.VERSION], !v.HIDDEN };
                    },
                } else .{ .none, false };

                // We need to guess the worst-case alignment of the symbol. Yes, I know this seems
                // insane---refer to the doc comment on `DsoGlobals.Symbol.alignment`.
                const sym_align: Alignment = switch (sym.value) {
                    0 => section_aligns[sym.shndx],
                    else => section_aligns[sym.shndx].min(@fromBackingInt(@intCast(@ctz(sym.value)))),
                };

                const name = std.mem.sliceTo(dynstr[sym.name..], 0);

                const gop = elf.dso_globals.symbols.getOrPutAssumeCapacityAdapted(@as(DsoGlobals.Symbol.Key, .{
                    .name = name,
                    .version = if (maybe_version.unwrap()) |version| slice: {
                        break :slice version.slice(&elf.dso_globals);
                    } else null,
                }), @as(DsoGlobals.Symbol.Adapter, .{ .dso_globals = &elf.dso_globals }));

                if (gop.found_existing and gop.key_ptr.type != .NOTYPE) {
                    if (sym.size > gop.key_ptr.size or
                        sym_align.compare(.gt, gop.key_ptr.alignment))
                    {
                        gop.key_ptr.size = @max(gop.key_ptr.size, sym.size);
                        gop.key_ptr.alignment = gop.key_ptr.alignment.max(sym_align);
                    }
                } else {
                    gop.key_ptr.* = .{
                        .name = name: {
                            if (gop.found_existing) break :name gop.key_ptr.name;
                            const name_str_off = elf.dso_globals.string_bytes.items.len;
                            try elf.dso_globals.string_bytes.ensureUnusedCapacity(gpa, name.len + 1);
                            elf.dso_globals.string_bytes.appendSliceAssumeCapacity(name);
                            elf.dso_globals.string_bytes.appendAssumeCapacity(0);
                            break :name @fromBackingInt(@intCast(name_str_off));
                        },
                        .version = maybe_version,
                        .soname = soname_ref,
                        .type = sym.info.type,
                        .size = sym.size,
                        .alignment = sym_align,
                    };
                }

                if (is_default_version) {
                    const adapter: DsoGlobals.Symbol.DefaultVersionAdapter = .{
                        .dso_globals = &elf.dso_globals,
                    };
                    const default_gop = try elf.dso_globals.default_sym_vers.getOrPutAdapted(gpa, name, adapter);
                    if (!default_gop.found_existing) {
                        default_gop.key_ptr.* = @intCast(gop.index);
                    }
                }

                // Update any global(s) which may care about this input DSO global.
                if (maybe_version.unwrap()) |version| {
                    if (elf.globalByName(.{ .name = name, .version = version.slice(&elf.dso_globals) })) |gsi| {
                        try elf.updateGlobalDynamic(gsi, false);
                    }
                }
                if (maybe_version == .none or is_default_version) {
                    if (elf.globalByName(.{ .name = name, .version = null })) |gsi| {
                        try elf.updateGlobalDynamic(gsi, false);
                    }
                }
            }
        },
    }
}

/// Validates that the `std.elf.Ident` present at the start of `r` is a compatible link input.
///
/// Returns an error if it is incompatible, or if the ident is broken or missing---usually
/// `error.AlreadyReported`, but if the magic number is missing or incorrect, returns
/// `error.BadMagic` instead.
///
/// If necessary, modifies our own ident to use `ELF_OSABI_GNU` instead of `ELF_OSABI_NONE`.
///
/// Does not advance the position of `r`. Requires `r` to have a 16-byte buffer.
fn checkInputIdent(
    elf: *Elf,
    path: std.Build.Cache.Path,
    r: *Io.Reader,
) error{ BadMagic, EndOfStream, AlreadyReported, ReadFailed }!void {
    const diags = &elf.base.comp.link_diags;

    const magic = r.peek(std.elf.MAGIC.len) catch |err| switch (err) {
        error.ReadFailed => |e| return e,
        error.EndOfStream => return error.BadMagic,
    };
    if (!std.mem.eql(u8, magic, std.elf.MAGIC)) {
        return error.BadMagic;
    }

    const ident = try r.peekStructPointer(std.elf.Ident);
    const target: *std.elf.Ident = @ptrCast(
        elf.ni.elf.slice(&elf.mf)[0..@sizeOf(std.elf.Ident)],
    );

    if (ident.class != target.class) return diags.failParse(
        path,
        "bad ELF class ({?s})",
        .{std.enums.tagName(std.elf.CLASS, ident.class)},
    );
    if (ident.data != target.data) return diags.failParse(
        path,
        "bad ELF data encoding ({?s})",
        .{std.enums.tagName(std.elf.DATA, ident.data)},
    );
    if (ident.version != target.version) return diags.failParse(
        path,
        "bad ELF version ({d})",
        .{ident.version},
    );
    // OSABI is a bit more complex.
    const expect_abiversion: u8 = switch (ident.osabi) {
        .NONE => 0,
        .GNU => abiversion: {
            // If we're currently emitting `ELF_OSABI_NONE` then prefer `ELF_OSABI_GNU` to signify
            // the GNU-specific features, but if we're already emitting a target-specific osabi then
            // just leave it alone.
            if (target.osabi == .NONE) target.osabi = .GNU;
            // Either way, allow the `ELF_OSABI_GNU` input through.
            break :abiversion 0;
        },
        else => if (ident.osabi == target.osabi) abiversion: {
            break :abiversion target.abiversion;
        } else return diags.failParse(
            path,
            "bad ELF OS/ABI ({?s})",
            .{std.enums.tagName(std.elf.OSABI, ident.osabi)},
        ),
    };
    if (ident.abiversion != expect_abiversion) return diags.failParse(
        path,
        "bad ELF ABI version ({d})",
        .{ident.abiversion},
    );
}

fn getOrCreateInitFiniArraySection(
    elf: *Elf,
    shndx: *Section.Index,
    @"type": std.elf.SHT,
    name: []const u8,
    start_sym_name: []const u8,
    end_sym_name: []const u8,
) Error!Section.Index {
    assert(elf.ehdrType() != .REL);
    if (shndx.* == .UNDEF) {
        const gpa = elf.base.comp.gpa;
        assert(elf.section_by_name.count() == elf.shdrs.items.len);
        try elf.section_by_name.ensureUnusedCapacity(gpa, 1);
        shndx.* = try elf.addSection(elf.ni.data_rel_ro, .{
            .name = name,
            .type = @"type",
            .flags = .{ .WRITE = true, .ALLOC = true },
            .addralign = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .@"4",
                .@"64" => .@"8",
            },
            .entsize = elf.identClass().size(),
            .node_tag = .custom,
        });
        const shndx_ni = shndx.node(elf);
        const shndx_vaddr = shndx.vaddr(elf);
        elf.section_by_name.putAssumeCapacityNoClobber(shndx.name(elf), {});
        // These symbols definitely already exist with strong definitions, because we added them
        // alongside the other linker-defined symbols, all the way back in `initHeaders`.
        const start_gsi = elf.globalByName(.{ .name = start_sym_name, .version = null }).?;
        const end_gsi = elf.globalByName(.{ .name = end_sym_name, .version = null }).?;
        try elf.setGlobalSymbolValue(start_gsi, .{
            .node = .wrap(shndx_ni),
            .value = shndx_vaddr,
            .size = 0,
            .type = .NOTYPE,
            .shndx = shndx.*,
            .is_common = false,
        });
        try elf.updateGlobalDynamic(start_gsi, true);
        try elf.setGlobalSymbolValue(end_gsi, .{
            .node = .wrap(shndx_ni),
            .value = shndx_vaddr,
            .size = 0,
            .type = .NOTYPE,
            .shndx = shndx.*,
            .is_common = false,
        });
        try elf.updateGlobalDynamic(end_gsi, true);
    }
    return shndx.*;
}
fn addInitFiniArrayInputSectionAssumeCapacity(elf: *Elf, opts: struct {
    shndx: Section.Index,
    input: Input.Index,
    input_section_file_location: MappedFile.Node.FileLocation,
    input_section_name: []const u8,
    priorities: ?*InitFiniPriorities,
}) Error!Input.Section.Index {
    const gpa = elf.base.comp.gpa;
    const shndx = opts.shndx;

    {
        const new_size: u64 = switch (elf.shdrPtr(shndx)) {
            inline else => |shdr| new_size: {
                const old_size = elf.targetLoad(&shdr.size);
                const new_size = old_size + opts.input_section_file_location.size;
                elf.targetStore(&shdr.size, @intCast(new_size));
                break :new_size new_size;
            },
        };
        if (elf.ehdrType() != .REL) {
            const section_end_sym: []const u8 = name: {
                if (shndx == elf.shndx.init_array) break :name "__init_array_end";
                if (shndx == elf.shndx.fini_array) break :name "__fini_array_end";
                if (shndx == elf.shndx.preinit_array) break :name "__preinit_array_end";
                unreachable;
            };
            // The symbol was created back in `initHeaders`, we just need to update its value to the new
            // end of the section.
            elf.globalByName(.{
                .name = section_end_sym,
                .version = null,
            }).?.id().flushMoved(
                elf,
                shndx.vaddr(elf) + new_size,
            );
        }
    }

    const priority: ?u16 = priority: {
        if (opts.priorities == null) {
            break :priority null;
        }
        const dot_index = std.mem.findScalarLast(u8, opts.input_section_name, '.') orelse {
            break :priority null;
        };
        break :priority std.fmt.parseInt(
            u16,
            opts.input_section_name[dot_index + 1 ..],
            10,
        ) catch |err| switch (err) {
            error.Overflow, error.InvalidCharacter => null,
        };
    };

    const after_oni: MappedFile.Node.Index.Optional = after: {
        const p = priority orelse {
            break :after shndx.node(elf).last(&elf.mf);
        };
        const priorities = opts.priorities.?;

        const chunk_start = (p >> 8) << 8;
        var cur_priority = @as(u32, p) + 1;
        while (cur_priority > chunk_start) {
            cur_priority -= 1;
            if (priorities.all[cur_priority].unwrap()) |last| {
                break :after .wrap(last);
            }
        }

        var cur_chunk: u8 = @intCast(p >> 8);
        while (cur_chunk > 0) {
            cur_chunk -= 1;
            if (priorities.last_in_chunk[cur_chunk].unwrap()) |last| {
                break :after .wrap(last);
            }
        }

        break :after .none;
    };

    const isi: Input.Section.Index = @fromBackingInt(@intCast(
        elf.input_sections.items.len,
    ));
    const ni = elf.addNodeAssumeCapacity(
        try shndx.node(elf).addHeaderChildAfter(gpa, &elf.mf, after_oni, .{
            .size = opts.input_section_file_location.size,
            .alignment = .fromByteUnits(elf.targetPtrSize()),
            .moved = true, // see assert at end of `Input.Section.flush`
        }),
        .{ .input_section = isi },
    );
    elf.input_sections.addOneAssumeCapacity().* = .{
        .input = opts.input,
        .file_location = opts.input_section_file_location,
        // The section vaddr is initially 0, because the symbol addresses are
        // zero-based. This will eventually be updated by `flushMoved`.
        .vaddr = 0,
        .size = opts.input_section_file_location.size,
        .compression = .none,
        .node = ni,
        .first_symbol = .null,
        .first_target_reloc = .none,
        .first_reloc = .none,
    };
    elf.input_prog_node.increaseEstimatedTotalItems(1);

    if (priority) |p| {
        const priorities = opts.priorities.?;
        priorities.all[p] = .wrap(ni);
        const chunk: u8 = @intCast(p >> 8);
        const chunk_end = (@as(u32, chunk) << 8) + 256;
        var cur = chunk_end;
        priorities.last_in_chunk[chunk] = while (cur > p) {
            cur -= 1;
            if (priorities.all[cur].unwrap()) |last| {
                break .wrap(last);
            }
        } else unreachable;
    }

    return isi;
}

pub fn prelink(elf: *Elf, prog_node: std.Progress.Node) link.Error!void {
    const prelink_prog_node = prog_node.start("ELF Prelink", 0);
    defer prelink_prog_node.end();

    const diags = &elf.base.comp.link_diags;
    elf.prelinkInner() catch |err| switch (err) {
        error.MappedFileIo => return diags.fail("failed to write output file: {t}", .{elf.mf.io_err.?}),
        else => |e| return e,
    };
    try elf.updateSegmentLoadAddresses();
}
fn prelinkInner(elf: *Elf) Error!void {
    const comp = elf.base.comp;
    const gpa = comp.gpa;
    const addr_align: Alignment = switch (elf.identClass()) {
        .NONE, _ => unreachable,
        .@"32" => .@"4",
        .@"64" => .@"8",
    };

    if (comp.zcu) |_| self_hosted_codegen: {
        if (comp.config.use_llvm) break :self_hosted_codegen;

        if (elf.archive == null) {
            // Self-hosted codegen is logically emitting a relocatable which is then immediately
            // being linked into the output file, so add that fictional Zig object file input.
            try elf.inputs.ensureUnusedCapacity(gpa, 1);
            const zcu_name = try gpa.print("{s}_zcu", .{comp.root_name});
            defer gpa.free(zcu_name);
            const zcu_file_symbol = try elf.addLocalSymbol(.{
                .node = .none,
                .name = zcu_name,
                .value = 0,
                .size = 0,
                .type = .FILE,
                .shndx = .ABS,
            });
            elf.inputs.addOneAssumeCapacity().* = .{
                .path = elf.base.emit,
                .member = null,
                .extra = .{ .file_symbol = zcu_file_symbol },
            };
            elf.input_pending_index += 1;
        }

        try elf.nodes.ensureUnusedCapacity(gpa, 10);
        switch (elf.shndx.debug_abbrev) {
            .UNDEF => {},
            else => |debug_abbrev_shndx| {
                const debug_abbrev_ni = debug_abbrev_shndx.node(elf);
                elf.dwarf.debug_abbrev.ni = .wrap(elf.addNodeAssumeCapacity(
                    try debug_abbrev_ni.addHeaderChildAfter(
                        gpa,
                        &elf.mf,
                        debug_abbrev_ni.last(&elf.mf),
                        .{ .moved = true },
                    ),
                    .debug_abbrev,
                ));
            },
        }
        switch (elf.shndx.debug_addr) {
            .UNDEF => {},
            else => |debug_addr_shndx| {
                const debug_addr_ni = debug_addr_shndx.node(elf);
                elf.dwarf.debug_addr.ni = .wrap(elf.addNodeAssumeCapacity(
                    try debug_addr_ni.addHeaderChildAfter(gpa, &elf.mf, debug_addr_ni.last(&elf.mf), .{
                        .alignment = addr_align,
                        .moved = true,
                    }),
                    .debug_addr,
                ));
            },
        }
        switch (elf.shndx.eh_frame) {
            .UNDEF => {},
            else => |eh_frame_shndx| {
                const eh_frame_ni = eh_frame_shndx.node(elf);
                elf.dwarf.frame.eh_cie_ni = .wrap(elf.addNodeAssumeCapacity(
                    try eh_frame_ni.addHeaderChildAfter(gpa, &elf.mf, after: {
                        var node_it = eh_frame_ni.last(&elf.mf);
                        while (node_it.unwrap()) |ni| : ({
                            node_it = ni.prev(&elf.mf);
                        }) switch (ni.position(&elf.mf)) {
                            .header => break :after .wrap(ni), // last header
                            .footer => {},
                            .floating => unreachable,
                        };
                        break :after .none;
                    }, .{
                        .alignment = addr_align,
                        .enable_next_moved = true,
                        .moved = true,
                        .next_moved = true,
                    }),
                    .eh_frame_cie,
                ));
            },
        }
        switch (elf.shndx.debug_frame) {
            .UNDEF => {},
            else => |debug_frame_shndx| {
                const debug_frame_ni = debug_frame_shndx.node(elf);
                elf.dwarf.frame.debug_cie_ni = .wrap(elf.addNodeAssumeCapacity(
                    try debug_frame_ni.addHeaderChildAfter(
                        gpa,
                        &elf.mf,
                        debug_frame_ni.last(&elf.mf),
                        .{
                            .alignment = addr_align,
                            .enable_next_moved = true,
                            .moved = true,
                            .next_moved = true,
                        },
                    ),
                    .debug_frame_cie,
                ));
            },
        }
        switch (elf.shndx.debug_info) {
            .UNDEF => {},
            else => |debug_info_shndx| {
                const debug_info_ni = debug_info_shndx.node(elf);
                elf.dwarf.debug_info.header_ni = .wrap(elf.addNodeAssumeCapacity(
                    try debug_info_ni.addHeaderChildAfter(gpa, &elf.mf, debug_info_ni.last(&elf.mf), .{
                        .enable_next_moved = true,
                        .moved = true,
                        .next_moved = true,
                    }),
                    .debug_info_header,
                ));
                footer: {
                    if (debug_info_ni.last(&elf.mf).unwrap()) |last_child_ni| {
                        switch (last_child_ni.position(&elf.mf)) {
                            .footer => break :footer,
                            .header, .floating => {},
                        }
                    }
                    _ = elf.addNodeAssumeCapacity(try debug_info_ni.addOnlyFooterChild(gpa, &elf.mf, .{
                        .size = comptime Dwarf.uleb128Size(@backingInt(Dwarf.AbbrevCode.null)),
                    }), .debug_info_footer);
                }
            },
        }
        switch (elf.shndx.debug_line) {
            .UNDEF => {},
            else => |debug_line_shndx| {
                const debug_line_ni = debug_line_shndx.node(elf);
                elf.dwarf.debug_line.header_ni = .wrap(elf.addNodeAssumeCapacity(
                    try debug_line_ni.addHeaderChildAfter(gpa, &elf.mf, debug_line_ni.last(&elf.mf), .{
                        .enable_next_moved = true,
                        .moved = true,
                        .next_moved = true,
                    }),
                    .debug_line_header,
                ));
            },
        }
        switch (elf.shndx.debug_rnglists) {
            .UNDEF => {},
            else => |debug_rnglists_shndx| {
                const debug_rnglists_ni = debug_rnglists_shndx.node(elf);
                elf.dwarf.debug_rnglists.header_ni = .wrap(
                    elf.addNodeAssumeCapacity(try debug_rnglists_ni.addHeaderChildAfter(
                        gpa,
                        &elf.mf,
                        debug_rnglists_ni.last(&elf.mf),
                        .{
                            .enable_next_moved = true,
                            .moved = true,
                            .next_moved = true,
                        },
                    ), .debug_rnglists_header),
                );
                elf.dwarf.debug_rnglists.compile_unit_ni = .wrap(
                    elf.addNodeAssumeCapacity(try debug_rnglists_ni.addFloatingChild(gpa, &elf.mf, .{
                        .size = 1,
                        .enable_next_moved = true,
                        .moved = true,
                        .next_moved = true,
                    }), .debug_rnglists_compile_unit),
                );
            },
        }
        switch (elf.shndx.debug_str_offsets) {
            .UNDEF => {},
            else => |debug_str_offsets_shndx| {
                const debug_str_offsets_ni = debug_str_offsets_shndx.node(elf);
                elf.dwarf.debug_str_offsets.ni = .wrap(elf.addNodeAssumeCapacity(
                    try debug_str_offsets_ni.addHeaderChildAfter(
                        gpa,
                        &elf.mf,
                        debug_str_offsets_ni.last(&elf.mf),
                        .{
                            .alignment = switch (elf.dwarf.format) {
                                .@"32" => .@"4",
                                .@"64" => .@"8",
                            },
                            .moved = true,
                        },
                    ),
                    .debug_str_offsets,
                ));
            },
        }

        if (elf.dwarf.debug_addr.ni.unwrap()) |debug_addr_ni| {
            var dah_nw: MappedFile.Node.Writer = undefined;
            debug_addr_ni.writer(gpa, &elf.mf, &dah_nw);
            defer dah_nw.deinit();
            const first_ri = elf.relocs.items.len;
            defer assert(first_ri == elf.relocs.items.len);
            elf.dwarf.genDebugAddrHeader(&dah_nw.interface) catch |err| switch (err) {
                else => |e| return e,
                error.WriteFailed => return dah_nw.err.?,
            };
        }
        if (elf.dwarf.frame.eh_cie_ni.unwrap()) |eh_frame_cie_ni| {
            try eh_frame_cie_ni.nextMoved(gpa, &elf.mf);
            var efc_nw: MappedFile.Node.Writer = undefined;
            eh_frame_cie_ni.writer(gpa, &elf.mf, &efc_nw);
            defer efc_nw.deinit();
            const first_ri = elf.relocs.items.len;
            defer assert(first_ri == elf.relocs.items.len);
            elf.dwarf.genCie(&efc_nw.interface, switch (elf.ehdrMachine()) {
                else => unreachable,
                .X86_64 => .x86_64,
            }, .eh_frame) catch |err| switch (err) {
                else => |e| return e,
                error.WriteFailed => return efc_nw.err.?,
            };
        }
        if (elf.dwarf.frame.debug_cie_ni.unwrap()) |debug_frame_cie_ni| {
            try debug_frame_cie_ni.nextMoved(gpa, &elf.mf);
            var dfc_nw: MappedFile.Node.Writer = undefined;
            debug_frame_cie_ni.writer(gpa, &elf.mf, &dfc_nw);
            defer dfc_nw.deinit();
            const first_ri = elf.relocs.items.len;
            defer assert(first_ri == elf.relocs.items.len);
            elf.dwarf.genCie(&dfc_nw.interface, switch (elf.ehdrMachine()) {
                else => unreachable,
                .X86_64 => .x86_64,
            }, .debug_frame) catch |err| switch (err) {
                else => |e| return e,
                error.WriteFailed => return dfc_nw.err.?,
            };
        }
        if (elf.dwarf.debug_info.header_ni.unwrap()) |debug_info_header_ni| {
            try debug_info_header_ni.nextMoved(gpa, &elf.mf);
            var dih_nw: MappedFile.Node.Writer = undefined;
            debug_info_header_ni.writer(gpa, &elf.mf, &dih_nw);
            defer dih_nw.deinit();
            elf.resetNodeRelocs(debug_info_header_ni);
            elf.dwarf.genDebugInfoHeader(&dih_nw) catch |err| switch (err) {
                else => |e| return e,
                error.WriteFailed => return dih_nw.err.?,
            };
        }
        if (elf.dwarf.debug_str_offsets.ni.unwrap()) |debug_str_offsets_ni| {
            try debug_str_offsets_ni.resized(gpa, &elf.mf);
            var dsoh_nw: MappedFile.Node.Writer = undefined;
            debug_str_offsets_ni.writer(gpa, &elf.mf, &dsoh_nw);
            defer dsoh_nw.deinit();
            const first_ri = elf.relocs.items.len;
            defer assert(first_ri == elf.relocs.items.len);
            elf.dwarf.genDebugStrOffsetsHeader(&dsoh_nw.interface) catch |err| switch (err) {
                else => |e| return e,
                error.WriteFailed => return dsoh_nw.err.?,
            };
        }
    }
}

pub fn zcuFilesReady(elf: *Elf, zcu: *const Zcu) link.Error!void {
    const gpa = zcu.gpa;
    if (elf.shndx.debug_line == .UNDEF) return;

    if (elf.dwarf.modules.len == 0) {
        @branchHint(.unlikely);
        try elf.dwarf.initModules(gpa, zcu.module_roots.count());
    }
    const umr = try elf.dwarf.updateModules(zcu);
    if (umr == Dwarf.UpdateModulesResult.nothing_changed) return;
    if (umr.modules_changed) elf.updateModules(zcu) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return elf.base.comp.link_diags.fail(
            "failed to write output file: {t}",
            .{elf.mf.io_err.?},
        ),
    };
    if (umr.files_changed) if (elf.dwarf.debug_line.header_ni.unwrap()) |debug_line_header_ni| {
        try debug_line_header_ni.nextMoved(gpa, &elf.mf);
        var dlh_nw: MappedFile.Node.Writer = undefined;
        debug_line_header_ni.writer(gpa, &elf.mf, &dlh_nw);
        defer dlh_nw.deinit();
        elf.resetNodeRelocs(debug_line_header_ni);
        elf.dwarf.genDebugLineHeader(&dlh_nw, elf.base.comp.zcu.?) catch |err| switch (err) {
            else => |e| return e,
            error.WriteFailed => switch (dlh_nw.err.?) {
                else => |e| return e,
                error.MappedFileIo => return elf.base.comp.link_diags.fail(
                    "failed to write output file: {t}",
                    .{elf.mf.io_err.?},
                ),
            },
        };
    };
    try elf.updateSegmentLoadAddresses();
}
fn updateModules(elf: *Elf, zcu: *const Zcu) Error!void {
    const gpa = zcu.gpa;
    try elf.nodes.ensureUnusedCapacity(gpa, 4 * elf.dwarf.modules.len);
    for (elf.dwarf.modules, 0..) |*module, module_index| if (module.alive) {
        const mi: Dwarf.Module.Index = @fromBackingInt(@intCast(module_index));
        switch (elf.shndx.debug_info) {
            .UNDEF => {},
            else => |debug_info_shndx| {
                const debug_info_ni = module.debug_info_ni.unwrap() orelse debug_info_ni: {
                    const debug_info_ni = elf.addNodeAssumeCapacity(
                        try debug_info_shndx.node(elf).addFloatingChild(gpa, &elf.mf, .{
                            .alignment = elf.mf.flags.block_size,
                            .enable_next_moved = true,
                            .moved = true,
                        }),
                        .{ .debug_info_module = mi },
                    );
                    module.debug_info_ni = .wrap(debug_info_ni);
                    break :debug_info_ni debug_info_ni;
                };
                header: {
                    if (debug_info_ni.first(&elf.mf).unwrap()) |first_child_ni| {
                        switch (first_child_ni.position(&elf.mf)) {
                            .header => break :header,
                            .footer, .floating => {},
                        }
                    }
                    _ = elf.addNodeAssumeCapacity(try debug_info_ni.addOnlyHeaderChild(gpa, &elf.mf, .{
                        .enable_next_moved = true,
                        .moved = true,
                        .next_moved = true,
                    }), .{ .debug_info_module_header = mi });
                }
                footer: {
                    if (debug_info_ni.last(&elf.mf).unwrap()) |last_child_ni| {
                        switch (last_child_ni.position(&elf.mf)) {
                            .footer => break :footer,
                            .header, .floating => {},
                        }
                    }
                    _ = elf.addNodeAssumeCapacity(try debug_info_ni.addOnlyFooterChild(gpa, &elf.mf, .{
                        .size = comptime Dwarf.uleb128Size(@backingInt(Dwarf.AbbrevCode.null)),
                    }), .debug_info_footer);
                }
            },
        }
        switch (elf.shndx.debug_rnglists) {
            .UNDEF => {},
            else => |debug_rnglists_shndx| if (module.debug_rnglists_ni == .none) {
                module.debug_rnglists_ni = .wrap(elf.addNodeAssumeCapacity(
                    try debug_rnglists_shndx.node(elf).addFloatingChild(gpa, &elf.mf, .{
                        .size = 1,
                        .enable_next_moved = true,
                        .moved = true,
                        .next_moved = true,
                    }),
                    .{ .debug_rnglists_module = mi },
                ));
            },
        }
    };
    if (elf.dwarf.debug_rnglists.header_ni.unwrap()) |debug_rnglists_header_ni| {
        try debug_rnglists_header_ni.nextMoved(gpa, &elf.mf);
        var drh_nw: MappedFile.Node.Writer = undefined;
        debug_rnglists_header_ni.writer(gpa, &elf.mf, &drh_nw);
        defer drh_nw.deinit();
        const first_ri = elf.relocs.items.len;
        defer assert(first_ri == elf.relocs.items.len);
        elf.dwarf.genDebugRnglistsHeader(&drh_nw) catch |err| switch (err) {
            else => |e| return e,
            error.WriteFailed => return drh_nw.err.?,
        };
    }
}

pub fn zcuFileRootTypeReady(elf: *Elf, pt: Zcu.PerThread, zfi: Zcu.File.Index) link.Error!void {
    if (elf.dwarf.modules.len == 0) return;
    const mi = elf.dwarf.getModule(pt.zcu.fileByIndex(zfi).mod.?);
    const module = mi.ptr(&elf.dwarf);
    assert(module.alive);
    const debug_info_ni = module.debug_info_ni.unwrap() orelse return;
    if (mi.zigRootFile(&elf.dwarf) != zfi) return;
    elf.zcuFileRootTypeReadyInner(
        pt,
        mi,
        debug_info_ni.first(&elf.mf).unwrap().?,
    ) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return elf.base.comp.link_diags.fail(
            "failed to write output file: {t}",
            .{elf.mf.io_err.?},
        ),
    };
    try elf.genPending(pt);
    try elf.dwarf.const_pool.flushPending(pt, .{ .elf2 = elf });
    try elf.updateSegmentLoadAddresses();
}
fn zcuFileRootTypeReadyInner(
    elf: *Elf,
    pt: Zcu.PerThread,
    mi: Dwarf.Module.Index,
    debug_info_header_ni: MappedFile.Node.Index,
) Error!void {
    assert(elf.getNode(debug_info_header_ni) == .debug_info_module_header);
    try debug_info_header_ni.nextMoved(elf.base.comp.gpa, &elf.mf);
    var dim_nw: MappedFile.Node.Writer = undefined;
    debug_info_header_ni.writer(elf.base.comp.gpa, &elf.mf, &dim_nw);
    defer dim_nw.deinit();
    elf.dwarf.genDebugInfoModule(pt, mi, &dim_nw) catch |err| switch (err) {
        else => |e| return e,
        error.WriteFailed => return dim_nw.err.?,
    };
}

fn prepareDynamic(elf: *Elf) Error!void {
    const comp = elf.base.comp;

    if (elf.shndx.dynamic == .UNDEF) return;

    // Static PIEs don't need a PLT, so we shouldn't emit the associated dynamic entries.
    const use_plt = !(comp.config.output_mode == .Exe and
        comp.config.link_mode == .static and
        comp.config.pie);

    const dynamic_len: u64 = elf.needed.count() +
        @intFromBool(elf.dynamic.soname.entry != .empty) +
        @intFromBool(elf.dynamic.rpath.entry != .empty) +
        @intFromBool(elf.dynamic.flags != 0) + @intFromBool(elf.dynamic.flags_1 != 0) +
        @as(usize, @intFromBool(elf.shndx.init_array != .UNDEF)) * 2 +
        @as(usize, @intFromBool(elf.shndx.fini_array != .UNDEF)) * 2 +
        @as(usize, @intFromBool(elf.shndx.preinit_array != .UNDEF)) * 2 +
        @as(usize, @intFromBool(use_plt)) * 4 +
        @as(usize, @intFromBool(elf.verneed.count() > 0)) * 2 +
        @intFromBool(comp.config.output_mode == .Exe) +
        @intFromBool(elf.textrel_count > 0) + 12;

    const dynamic_size = dynamic_len * 2 * elf.targetPtrSize();

    try elf.shndx.dynamic.node(elf).resizeLeaf(comp.gpa, &elf.mf, dynamic_size);
    switch (elf.shdrPtr(elf.shndx.dynamic)) {
        inline else => |shdr| elf.targetStore(&shdr.size, @intCast(dynamic_size)),
    }
}

fn flushDynamic(elf: *Elf) void {
    const comp = elf.base.comp;

    if (elf.shndx.dynamic == .UNDEF) return;

    switch (elf.identClass()) {
        .NONE, _ => unreachable,
        inline else => |class| {
            const ElfN = class.ElfN();

            // Static PIEs don't need a PLT, so we shouldn't emit the associated dynamic entries.
            const use_plt = !(comp.config.output_mode == .Exe and
                comp.config.link_mode == .static and
                comp.config.pie);

            const dynamic_size = elf.targetLoad(&@field(elf.shdrPtr(elf.shndx.dynamic), @tagName(class)).size);
            const dynamic_slice = elf.shndx.dynamic.node(elf).slice(&elf.mf)[0..@intCast(dynamic_size)];
            const dynamic_entries: [][2]ElfN.Addr = @ptrCast(@alignCast(dynamic_slice));

            var dynamic_index: usize = 0;

            for (
                dynamic_entries[dynamic_index..][0..elf.needed.count()],
                elf.needed.keys(),
            ) |*dynamic_entry, needed| {
                dynamic_entry.* = .{ std.elf.DT_NEEDED, @backingInt(needed) };
            }
            dynamic_index += elf.needed.count();

            if (elf.dynamic.soname.entry != .empty) {
                dynamic_entries[dynamic_index] = .{ std.elf.DT_SONAME, @backingInt(elf.dynamic.soname) };
                dynamic_index += 1;
            }
            if (elf.dynamic.rpath.entry != .empty) {
                dynamic_entries[dynamic_index] = .{ std.elf.DT_RUNPATH, @backingInt(elf.dynamic.rpath) };
                dynamic_index += 1;
            }
            if (elf.dynamic.flags != 0) {
                dynamic_entries[dynamic_index] = .{ std.elf.DT_FLAGS, elf.dynamic.flags };
                dynamic_index += 1;
            }
            if (elf.dynamic.flags_1 != 0) {
                dynamic_entries[dynamic_index] = .{ std.elf.DT_FLAGS_1, elf.dynamic.flags_1 };
                dynamic_index += 1;
            }
            if (comp.config.output_mode == .Exe) {
                dynamic_entries[dynamic_index] = .{ std.elf.DT_DEBUG, 0 };
                dynamic_index += 1;
            }
            if (elf.textrel_count > 0) {
                dynamic_entries[dynamic_index] = .{ std.elf.DT_TEXTREL, 0 };
                dynamic_index += 1;
            }
            if (elf.shndx.init_array != .UNDEF) {
                dynamic_entries[dynamic_index..][0..2].* = .{
                    .{ std.elf.DT_INIT_ARRAY, @intCast(elf.shndx.init_array.vaddr(elf)) },
                    .{ std.elf.DT_INIT_ARRAYSZ, @intCast(elf.shndx.init_array.size(elf)) },
                };
                dynamic_index += 2;
            }
            if (elf.shndx.fini_array != .UNDEF) {
                dynamic_entries[dynamic_index..][0..2].* = .{
                    .{ std.elf.DT_FINI_ARRAY, @intCast(elf.shndx.fini_array.vaddr(elf)) },
                    .{ std.elf.DT_FINI_ARRAYSZ, @intCast(elf.shndx.fini_array.size(elf)) },
                };
                dynamic_index += 2;
            }
            if (elf.shndx.preinit_array != .UNDEF) {
                dynamic_entries[dynamic_index..][0..2].* = .{
                    .{ std.elf.DT_PREINIT_ARRAY, @intCast(elf.shndx.preinit_array.vaddr(elf)) },
                    .{ std.elf.DT_PREINIT_ARRAYSZ, @intCast(elf.shndx.preinit_array.size(elf)) },
                };
                dynamic_index += 2;
            }
            if (use_plt) {
                // The `DT_PLTGOT` entry usually points to `.got.plt`, but on targets where that
                // section does not exist it instead points to `.plt`.
                const pltgot_shndx: Section.Index = switch (elf.targetPltInfo().got_plt != null) {
                    true => elf.shndx.got_plt,
                    false => elf.shndx.plt,
                };
                dynamic_entries[dynamic_index..][0..4].* = .{
                    .{ std.elf.DT_JMPREL, @intCast(elf.shndx.rela_plt.vaddr(elf)) },
                    .{ std.elf.DT_PLTGOT, @intCast(pltgot_shndx.vaddr(elf)) },
                    .{ std.elf.DT_PLTRELSZ, @intCast(elf.shndx.rela_plt.size(elf)) },
                    .{ std.elf.DT_PLTREL, std.elf.DT_RELA },
                };
                dynamic_index += 4;
            }
            if (elf.verneed.count() > 0) {
                dynamic_entries[dynamic_index..][0..2].* = .{
                    .{ std.elf.DT_VERNEED, @intCast(elf.shndx.gnu_version_r.vaddr(elf)) },
                    .{ std.elf.DT_VERNEEDNUM, verneed_num: {
                        const shdr = @field(elf.shdrPtr(elf.shndx.gnu_version_r), @tagName(class));
                        break :verneed_num elf.targetLoad(&shdr.info);
                    } },
                };
                dynamic_index += 2;
            }
            {
                // We need `verdef` even if no versioned symbols are defined because we are emitting
                // a `DT_VERSYM` which will define symbols using `VER_NDX_GLOBAL`. We could omit
                // this if we also omitted `DT_VERSYM`.
                dynamic_entries[dynamic_index..][0..2].* = .{
                    .{ std.elf.DT_VERDEF, @intCast(elf.shndx.gnu_version_d.vaddr(elf)) },
                    .{ std.elf.DT_VERDEFNUM, @intCast(elf.verdef.count() + 1) },
                };
                dynamic_index += 2;
            }

            dynamic_entries[dynamic_index..][0..10].* = .{
                .{ std.elf.DT_RELA, @intCast(elf.shndx.rela_dyn.vaddr(elf)) },
                .{ std.elf.DT_RELASZ, @intCast(elf.shndx.rela_dyn.size(elf)) },
                .{ std.elf.DT_RELAENT, @sizeOf(ElfN.Rela) },
                .{ std.elf.DT_SYMTAB, @intCast(elf.shndx.dynsym.vaddr(elf)) },
                .{ std.elf.DT_SYMENT, @sizeOf(ElfN.Sym) },
                .{ std.elf.DT_STRTAB, @intCast(elf.shndx.dynstr.vaddr(elf)) },
                .{ std.elf.DT_STRSZ, @intCast(elf.shndx.dynstr.size(elf)) },
                .{ std.elf.DT_VERSYM, @intCast(elf.shndx.gnu_version.vaddr(elf)) },
                .{ std.elf.DT_HASH, @intCast(elf.shndx.hash.vaddr(elf)) },
                .{ std.elf.DT_NULL, 0 },
            };
            dynamic_index += 10;

            assert(dynamic_index == dynamic_entries.len);
            if (elf.targetEndian() != std.lang.Endian.native) for (dynamic_entries) |*dynamic_entry|
                std.mem.byteSwap(@TypeOf(dynamic_entry.*), dynamic_entry);
        },
    }
}

fn addSection(elf: *Elf, segment_ni: MappedFile.Node.Index, opts: struct {
    name: []const u8,
    /// If this is `.NOBITS`, then the section's address is initialized to 0, and it is the caller's
    /// responsibility to populate it.
    type: std.elf.SHT = .NULL,
    flags: std.elf.SHF = .{},
    size: std.elf.Xword = 0,
    link: std.elf.Word = 0,
    info: std.elf.Word = 0,
    addralign: Alignment = .@"1",
    entsize: std.elf.Word = 0,
    node_align: Alignment = .@"1",
    /// `null` means no `MappedFile.Node` should be created.
    node_tag: ?Section.NodeTag,
}) Error!Section.Index {
    switch (opts.type) {
        .NULL => assert(opts.size == 0),
        .PROGBITS => assert(opts.size > 0),
        else => {},
    }
    if (opts.flags.ALLOC and elf.ehdrType() != .REL) {
        const phndx = elf.getNode(segment_ni).segment;
        try elf.ensureSegmentAligned(phndx, opts.addralign);
    }
    const gpa = elf.base.comp.gpa;
    if (opts.type != .NOBITS) {
        try elf.nodes.ensureUnusedCapacity(gpa, 1);
    }
    try elf.shdrs.ensureUnusedCapacity(gpa, 1);

    const shndx: Section.Index, const new_shdr_size = shndx: switch (elf.ehdrPtr()) {
        inline else => |ehdr, class| {
            const shndx, const shnum = alloc_shndx: switch (elf.targetLoad(&ehdr.shnum)) {
                1...std.elf.SHN_LORESERVE - 2 => |shndx| {
                    const shnum = shndx + 1;
                    elf.targetStore(&ehdr.shnum, shnum);
                    break :alloc_shndx .{ shndx, shnum };
                },
                std.elf.SHN_LORESERVE - 1 => |shndx| {
                    const shnum = shndx + 1;
                    elf.targetStore(&ehdr.shnum, 0);
                    elf.targetStore(&@field(elf.shdrPtr(.UNDEF), @tagName(class)).size, shnum);
                    break :alloc_shndx .{ shndx, shnum };
                },
                std.elf.SHN_LORESERVE...std.elf.SHN_HIRESERVE => unreachable,
                0 => {
                    const shnum_ptr = &@field(elf.shdrPtr(.UNDEF), @tagName(class)).size;
                    const shndx: u32 = @intCast(elf.targetLoad(shnum_ptr));
                    if (shndx >= @backingInt(Section.Index.LORESERVE))
                        return elf.base.comp.link_diags.fail("too many sections", .{});
                    const shnum = shndx + 1;
                    elf.targetStore(shnum_ptr, shnum);
                    break :alloc_shndx .{ shndx, shnum };
                },
            };
            break :shndx .{
                @fromBackingInt(shndx),
                @as(u64, elf.targetLoad(&ehdr.shentsize)) * @as(u64, shnum),
            };
        },
    };
    try elf.ni.shdr.ensureMinimumSize(gpa, &elf.mf, new_shdr_size);
    const name_ref: Section.Merge.Entry.Ref(.shstrtab) =
        if (opts.name.len > 0) try .fromString(opts.name, elf) else .empty;
    const parent_ni = switch (elf.ehdrType()) {
        .REL => elf.ni.elf,
        .EXEC, .DYN => segment_ni,
    };
    assert(opts.addralign.check(opts.size));
    const oni: MappedFile.Node.Index.Optional = if (opts.node_tag) |node_tag| oni: {
        assert(opts.type != .NOBITS);
        break :oni .wrap(elf.addNodeAssumeCapacity(try parent_ni.addFloatingChild(gpa, &elf.mf, .{
            .size = opts.node_align.forward(opts.size),
            .alignment = opts.addralign.max(opts.node_align),
            .resized = opts.size > 0,
            .bubbles_moved = opts.flags.ALLOC, // see handling in `flushMoved`
        }), switch (node_tag) {
            .well_known => .{ .well_known_section = shndx },
            .custom => .{ .custom_section = shndx },
        }));
    } else oni: {
        assert(opts.type == .NOBITS);
        break :oni .none;
    };
    const addr = if (oni.unwrap()) |ni| elf.computeNodeVAddr(ni) else 0;
    const offset = if (oni.unwrap()) |ni| elf.computeNodeElfOffset(ni) else 0;
    const section = elf.shdrs.addOneAssumeCapacity();
    section.* = .{
        .node = oni,
        .first_symbol = .null,
        .rela = switch (opts.type) {
            .REL => unreachable,
            .RELA => .{ .free_head = .none },
            else => .{ .shndx = .UNDEF },
        },
    };
    switch (elf.shdrPtr(shndx)) {
        inline else => |shdr, class| {
            shdr.* = .{
                .name = @backingInt(name_ref),
                .type = opts.type,
                .flags = .{ .shf = opts.flags },
                .addr = @intCast(addr),
                .offset = @intCast(offset),
                .size = @intCast(opts.size),
                .link = opts.link,
                .info = opts.info,
                .addralign = @intCast(opts.addralign.toByteUnits()),
                .entsize = opts.entsize,
            };
            if (elf.targetEndian() != std.lang.Endian.native) std.mem.byteSwap(class.ElfN().Shdr, shdr);
        },
    }
    return shndx;
}

fn ensureUnusedRelocCapacity(elf: *Elf, node: MappedFile.Node.Index, len: usize) Error!void {
    if (len == 0) return;
    const gpa = elf.base.comp.gpa;
    try elf.relocs.ensureUnusedCapacity(gpa, len);
    const class = elf.identClass();
    switch (elf.ehdrType()) {
        .REL => {
            const shndx = elf.getNodeShndx(node);
            if (shndx.ptr(elf).rela.shndx == .UNDEF) {
                var bfa_buf: [32]u8 = undefined;
                var bfa: std.heap.BufferFirstAllocator = .init(&bfa_buf, gpa);
                const allocator = bfa.allocator();

                const rela_name = try allocator.print(".rela{s}", .{shndx.name(elf).slice(elf)});
                defer allocator.free(rela_name);

                assert(elf.section_by_name.count() == elf.shdrs.items.len);
                try elf.section_by_name.ensureUnusedCapacity(gpa, 1);
                const rela_shndx = try elf.addSection(elf.ni.elf, .{
                    .name = rela_name,
                    .type = .RELA,
                    .link = Section.Index.symtab.toSectionIndex().?,
                    .info = shndx.toSectionIndex().?,
                    .addralign = switch (class) {
                        .NONE, _ => unreachable,
                        .@"32" => .@"4",
                        .@"64" => .@"8",
                    },
                    .entsize = switch (class) {
                        .NONE, _ => unreachable,
                        inline else => |ct_class| @sizeOf(ct_class.ElfN().Rela),
                    },
                    .node_align = elf.mf.flags.block_size,
                    .node_tag = .custom,
                });
                elf.section_by_name.putAssumeCapacityNoClobber(rela_shndx.name(elf), {});
                shndx.ptr(elf).rela.shndx = rela_shndx;
            }
            try shndx.ptr(elf).rela.shndx.relaEnsureAdditionalCapacity(elf, len);
        },
        .EXEC, .DYN => {
            const new_got_entries = len * 2; // at worst, every reloc is a new TLSGD
            try elf.got.ensureUnusedCapacity(gpa, new_got_entries);
            const need_got_size = switch (class) {
                .NONE, _ => unreachable,
                inline else => |ct_class| (elf.got.count() + new_got_entries) * @sizeOf(ct_class.ElfN().Addr),
            };
            try elf.shndx.got.node(elf).ensureMinimumSize(gpa, &elf.mf, need_got_size);

            if (elf.shndx.dynamic != .UNDEF) {
                try elf.shndx.rela_dyn.relaEnsureAdditionalCapacity(elf, new_got_entries);
            }
        },
    }
}
/// Although this function requires a preceding call to `ensureUnusedRelocCapacity`, it is still
/// fallible, because there are some rare cases for which we cannot reserve capacity upfront.
fn addRelocAssumeCapacity(
    elf: *Elf,
    node: MappedFile.Node.Index,
    offset: u64,
    target: Reloc.Target,
    addend: i64,
    @"type": MachineRelocType,
) (Error || error{ UnknownRelocation, NonStaticRelocation, UnimplementedRelocation })!void {
    const trace = tracy.trace(@src());
    defer trace.end();
    switch (elf.ehdrType()) {
        .REL => {
            const target_symbol = try target.getOrCreateSymbol(elf);
            const rela_shndx = elf.getNodeShndx(node).ptr(elf).rela.shndx;
            const rela_index = rela_shndx.relaAddOneAssumeCapacity(elf, .{
                .type = @"type",
                // This field needs to equal the offset into the section, which is *not* necessarily
                // the same thing as our `offset`, which is the offset into `node`. We could compute
                // the section offset now, but there's no point, because `flushMovedNodeRelocs` will
                // eventually do it for us anyway, so just init to 0.
                .offset = 0,
                .raw_sym_index = @backingInt(target_symbol.index(elf)),
                .addend = addend,
            });
            const ri: Reloc.Index = @fromBackingInt(@intCast(elf.relocs.items.len));
            const first_target_reloc = target.firstReloc(elf);
            const next = first_target_reloc.*;
            first_target_reloc.* = ri;
            if (next != .none) next.ptr(elf).prev = ri;
            elf.relocs.appendAssumeCapacity(.{
                .node = node,
                .offset = offset,
                .bits = .{
                    .deleted = false,
                    .target_tag = target,
                    .type = .none,
                    .result = .ok,
                    .relaxation = .none,
                },
                .target_payload = switch (target) {
                    inline else => |payload, tag| @unionInit(
                        Reloc.Target.Payload,
                        @tagName(tag),
                        payload,
                    ),
                },
                .addend = .{ .signed = addend },
                .next = next,
                .prev = .none,
                .rela_index = rela_index.toOptional(),
            });
            ri.ptr(elf).apply(elf);
        },
        .DYN, .EXEC => switch (elf.ehdrMachine()) {
            .AARCH64 => switch (@"type".AARCH64) {
                .NONE => {},
                _ => return error.UnknownRelocation,
                else => return error.UnimplementedRelocation,
            },
            .LOONGARCH => rel_type: switch (@"type".LARCH) {
                .NONE => {},
                _ => return error.UnknownRelocation,

                .COPY,
                .JUMP_SLOT,
                .RELATIVE,
                .IRELATIVE,
                => return error.NonStaticRelocation,

                else => return error.UnimplementedRelocation,

                // These relocations signal that certain relaxations are legal, but this linker does
                // not yet implement relaxation, so these are ignored.
                .RELAX, .TLS_LE_ADD_R => {},

                // Relaxable versions of other relocations. Since we don't yet implement relaxation,
                // just use the handling for the non-relaxable versions.
                .TLS_LE_LO12_R => continue :rel_type .TLS_LE_LO12,
                .TLS_LE_HI20_R => continue :rel_type .TLS_LE_HI20,

                // zig fmt: off
                .@"32"        => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32",        .cast = .unsigned, .shift = .@"0" })),
                .@"64"        => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"64",        .cast = .unsigned, .shift = .@"0" })),
                .@"32_PCREL"  => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"32",        .cast = .signed,   .shift = .@"0" })),
                .@"64_PCREL"  => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"64",        .cast = .signed,   .shift = .@"0" })),
                .ABS_LO12     => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[21:10]", .cast = .trunc,    .shift = .@"0" })),
                .ABS_HI20     => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[24:5]",  .cast = .trunc,    .shift = .@"12" })),
                .ABS64_LO20   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[24:5]",  .cast = .trunc,    .shift = .@"32" })),
                .ABS64_HI12   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[21:10]", .cast = .unsigned, .shift = .@"52" })),
                .PCALA_LO12   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[21:10]", .cast = .trunc,    .shift = .@"0" })),
                .PCALA_HI20   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.larch_pcala_hi20)),
                .PCALA64_LO20 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.larch_pcala64_lo20)),
                .PCALA64_HI12 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.larch_pcala64_hi12)),

                .B16    => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.pltrel, .{ .dest = .@"32[25:10]", .cast = .signed, .shift = .@"2_exact" })),
                .B21    => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.larch_b21)),
                .B26    => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.larch_b26)),
                .CALL36 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.larch_call36)),

                .TLS_LE_LO12   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.tpoff, .{ .dest = .@"32[21:10]", .cast = .trunc,    .shift = .@"0" })),
                .TLS_LE_HI20   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.tpoff, .{ .dest = .@"32[24:5]",  .cast = .trunc,    .shift = .@"12" })),
                .TLS_LE64_LO20 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.tpoff, .{ .dest = .@"32[24:5]",  .cast = .trunc,    .shift = .@"32" })),
                .TLS_LE64_HI12 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.tpoff, .{ .dest = .@"32[21:10]", .cast = .unsigned, .shift = .@"52" })),

                .GOT_PC_LO12   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotabs_symbol, .{ .dest = .@"32[21:10]", .cast = .trunc, .shift = .@"0" })),
                .GOT_PC_HI20   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.larch_got_pcala_hi20)),
                .GOT64_PC_LO20 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.larch_got_pcala64_lo20)),
                .GOT64_PC_HI12 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.larch_got_pcala64_hi12)),
                .GOT_LO12      => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotabs_symbol, .{ .dest = .@"32[21:10]", .cast = .trunc,    .shift = .@"0" })),
                .GOT_HI20      => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotabs_symbol, .{ .dest = .@"32[24:5]",  .cast = .trunc,    .shift = .@"12" })),
                .GOT64_LO20    => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotabs_symbol, .{ .dest = .@"32[24:5]",  .cast = .trunc,    .shift = .@"32" })),
                .GOT64_HI12    => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotabs_symbol, .{ .dest = .@"32[21:10]", .cast = .unsigned, .shift = .@"52" })),
                // zig fmt: on
            },
            .PPC64 => switch (@"type".PPC64) {
                .NONE => {},
                _ => return error.UnknownRelocation,
                else => return error.UnimplementedRelocation,
            },
            .RISCV => switch (@"type".RISCV) {
                .NONE => {},
                _ => return error.UnknownRelocation,
                else => return error.UnimplementedRelocation,
            },
            // For SPARC, only the 8 lower bits represent the type. See the `R_SPARC_OLO10` prong below for more info.
            .SPARCV9 => switch (@as(std.elf.R_SPARC, @fromBackingInt(@as(u8, @truncate(@backingInt(@"type".SPARC)))))) {
                .NONE => {},
                _ => return error.UnknownRelocation,

                .COPY,
                .GLOB_DAT,
                .JMP_SLOT,
                .RELATIVE,
                .IRELATIVE,
                .TLS_DTPMOD32,
                .TLS_DTPMOD64,
                .TLS_TPOFF32,
                .TLS_TPOFF64,
                => return error.NonStaticRelocation,

                // Nobody seems to support these.
                .HIPLT22,
                .LOPLT10,
                .PCPLT22,
                .PCPLT10,
                => return error.UnimplementedRelocation,

                // Does not patch any bytes. Together with `STT_SPARC_REGISTER`, this is used to indicate that an object
                // file owns a global register and what value it should be initialized to. I don't think this sees any
                // real-world use.
                .REGISTER => return error.UnimplementedRelocation,

                // These need similar handling to `R_X86_64_GOTOFF64`. No compiler seems to emit them though.
                .GOTDATA_HIX22,
                .GOTDATA_LOX10,
                => return error.UnimplementedRelocation,

                // These relocations signal that certain relaxations are legal, but this linker does
                // not yet implement relaxation, so these are ignored.
                .GOTDATA_OP,
                .TLS_GD_ADD,
                .TLS_LDM_ADD,
                .TLS_LDO_ADD,
                .TLS_IE_LD,
                .TLS_IE_LDX,
                .TLS_IE_ADD,
                => {},

                // zig fmt: off
                .@"8"         => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"8",  .cast = .unsigned, .shift = .@"0" })),
                .@"16", .UA16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"16", .cast = .unsigned, .shift = .@"0" })),
                .@"32", .UA32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32", .cast = .unsigned, .shift = .@"0" })),
                .@"64", .UA64 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"64", .cast = .unsigned, .shift = .@"0" })),

                .@"5"         => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[4:0]", .cast = .unsigned, .shift = .@"0" })),
                .@"6"         => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[5:0]", .cast = .unsigned, .shift = .@"0" })),
                .@"7"         => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[6:0]", .cast = .unsigned, .shift = .@"0" })),
                .@"10"        => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[9:0]", .cast = .unsigned, .shift = .@"0" })),
                .@"11"        => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[10:0]", .cast = .unsigned, .shift = .@"0" })),
                .@"13"        => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[12:0]", .cast = .unsigned, .shift = .@"0" })),
                .@"22"        => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[21:0]", .cast = .unsigned, .shift = .@"0" })),

                .DISP8  => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"8",  .cast = .signed, .shift = .@"0" })),
                .DISP16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"16", .cast = .signed, .shift = .@"0" })),
                .DISP32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"32", .cast = .signed, .shift = .@"0" })),
                .DISP64 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"64", .cast = .signed, .shift = .@"0" })),

                .SIZE32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.size, .{ .dest = .@"32", .cast = .unsigned, .shift = .@"0" })),
                .SIZE64 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.size, .{ .dest = .@"64", .cast = .unsigned, .shift = .@"0" })),

                .PCPLT32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.pltrel, .{ .dest = .@"32", .cast = .signed,   .shift = .@"0" })),
                .PLT32   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.pltabs, .{ .dest = .@"32", .cast = .unsigned, .shift = .@"0" })),
                .PLT64   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.pltabs, .{ .dest = .@"64", .cast = .unsigned, .shift = .@"0" })),

                .WDISP10          => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.sparc_wdisp10)),
                .WDISP16          => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.sparc_wdisp16)),
                .WDISP19          => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.pltrel, .{ .dest = .@"32[18:0]", .cast = .signed,   .shift = .@"2_exact" })),
                .WDISP22          => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.pltrel, .{ .dest = .@"32[21:0]", .cast = .signed,   .shift = .@"2_exact" })),
                .WDISP30, .WPLT30 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.pltrel, .{ .dest = .@"32[29:0]", .cast = .signed,   .shift = .@"2_exact" })),
                .PC22             => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel,    .{ .dest = .@"32[21:0]", .cast = .unsigned, .shift = .@"10" })),
                .PC_LM22          => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel,    .{ .dest = .@"32[21:0]", .cast = .trunc,    .shift = .@"10" })),
                .PC_HH22          => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel,    .{ .dest = .@"32[21:0]", .cast = .unsigned, .shift = .@"42" })),
                .HI22             => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs,    .{ .dest = .@"32[21:0]", .cast = .unsigned, .shift = .@"10" })),
                .LM22             => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs,    .{ .dest = .@"32[21:0]", .cast = .trunc,    .shift = .@"10" })),
                .HH22             => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs,    .{ .dest = .@"32[21:0]", .cast = .unsigned, .shift = .@"42" })),
                .HIX22            => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.sparc_hix22)),
                .H34              => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs,    .{ .dest = .@"32[21:0]", .cast = .unsigned, .shift = .@"12" })),
                .H44              => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs,    .{ .dest = .@"32[21:0]", .cast = .unsigned, .shift = .@"22" })),
                .M44              => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs,    .{ .dest = .@"32[9:0]",  .cast = .trunc,    .shift = .@"12" })),

                .TLS_LDO_HIX22 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.dtpoff, .{ .dest = .@"32[21:0]", .cast = .trunc, .shift = .@"10" })),
                .TLS_LE_HIX22  => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.sparc_le_hix22)),
                .TLS_DTPOFF32  => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.dtpoff, .{ .dest = .@"32", .cast = .unsigned, .shift = .@"0" })),
                .TLS_DTPOFF64  => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.dtpoff, .{ .dest = .@"64", .cast = .unsigned, .shift = .@"0" })),

                .GOT13            => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_symbol, .{ .dest = .@"32[12:0]", .cast = .unsigned, .shift = .@"0" })),
                .GOT22            => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_symbol, .{ .dest = .@"32[21:0]", .cast = .trunc,    .shift = .@"10" })),
                .GOTDATA_OP_LOX10 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.sparc_got_op_lox10)),
                .GOTDATA_OP_HIX22 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.sparc_got_op_hix22)),
                .TLS_GD_HI22      => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_tlsgd, .{ .dest = .@"32[21:0]", .cast = .trunc, .shift = .@"10" })),
                .TLS_LDM_HI22     => try elf.addRelocAssumeCapacityInner(node, offset, .null,  .{ .signed = addend }, .simple(.gotoff_tlsgd, .{ .dest = .@"32[21:0]", .cast = .trunc, .shift = .@"10" })),
                .TLS_IE_HI22      => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_tpoff, .{ .dest = .@"32[21:0]", .cast = .trunc, .shift = .@"10" })),
                // zig fmt: on

                .TLS_GD_CALL, .TLS_LDM_CALL => try elf.addRelocAssumeCapacityInner(node, offset, .{ .symbol = try elf.externSymbolInner(.{
                    .lib_name = null,
                    .name = "__tls_get_addr",
                    .type = .FUNC,
                }) }, .{ .signed = addend }, .simple(.pltrel, .{ .dest = .@"32[29:0]", .cast = .signed, .shift = .@"2_exact" })),

                // `R_SPARC_OLO10` packs a secondary addend into the upper 24 bits. Conceptually, this relocation is
                // just `R_SPARC_LO10` (with `r_addend`) + `R_SPARC_13` (with `r_info` addend) applied in sequence. We
                // can neatly fit both into the single `addend` value, to be handled by `SymbolReloc.Special.applyInner`.
                .OLO10 => |t| try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .sparc_olo10 = .{
                    .a = @truncate(@as(u64, @bitCast(addend))),
                    .o = @truncate(@as(i32, @bitCast(@backingInt(t) >> 8))),
                } }, .special(.sparc_olo10)),

                // The following relocations are all represented by the ABI as writing to a 13 bit
                // field (32[12:0]), but masking out some bits of the value. To simplify our logic
                // for applying relocations, we split this action up: we create a relocation writing
                // to the 10--12 bit long field which is actually variable, and queue a one-shot
                // task to set the constant bits. We can't just write the bits now unfortunately
                // because they may be in an input section which has not yet been loaded.
                .PC10 => {
                    try elf.one_shot_fixups.append(elf.base.comp.gpa, .{ .node = node, .offset = offset, .action = .@"32[12:10] = 0b000" });
                    try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"32[9:0]", .cast = .trunc, .shift = .@"0" }));
                },
                .PC_HM10 => {
                    try elf.one_shot_fixups.append(elf.base.comp.gpa, .{ .node = node, .offset = offset, .action = .@"32[12:10] = 0b000" });
                    try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"32[9:0]", .cast = .trunc, .shift = .@"32" }));
                },
                .LO10 => {
                    try elf.one_shot_fixups.append(elf.base.comp.gpa, .{ .node = node, .offset = offset, .action = .@"32[12:10] = 0b000" });
                    try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[9:0]", .cast = .trunc, .shift = .@"0" }));
                },
                .HM10 => {
                    try elf.one_shot_fixups.append(elf.base.comp.gpa, .{ .node = node, .offset = offset, .action = .@"32[12:10] = 0b000" });
                    try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[9:0]", .cast = .trunc, .shift = .@"32" }));
                },
                .LOX10 => {
                    try elf.one_shot_fixups.append(elf.base.comp.gpa, .{ .node = node, .offset = offset, .action = .@"32[12:10] = 0b111" });
                    try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[9:0]", .cast = .trunc, .shift = .@"0" }));
                },
                .L44 => {
                    try elf.one_shot_fixups.append(elf.base.comp.gpa, .{ .node = node, .offset = offset, .action = .@"32[12:12] = 0b0" });
                    try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[11:0]", .cast = .trunc, .shift = .@"0" }));
                },
                .TLS_LDO_LOX10 => {
                    try elf.one_shot_fixups.append(elf.base.comp.gpa, .{ .node = node, .offset = offset, .action = .@"32[12:10] = 0b000" });
                    try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.dtpoff, .{ .dest = .@"32[9:0]", .cast = .trunc, .shift = .@"0" }));
                },
                .TLS_LE_LOX10 => {
                    try elf.one_shot_fixups.append(elf.base.comp.gpa, .{ .node = node, .offset = offset, .action = .@"32[12:10] = 0b111" });
                    try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.tpoff, .{ .dest = .@"32[9:0]", .cast = .trunc, .shift = .@"0" }));
                },
                .GOT10 => {
                    try elf.one_shot_fixups.append(elf.base.comp.gpa, .{ .node = node, .offset = offset, .action = .@"32[12:10] = 0b000" });
                    try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_symbol, .{ .dest = .@"32[9:0]", .cast = .trunc, .shift = .@"0" }));
                },
                .TLS_GD_LO10 => {
                    try elf.one_shot_fixups.append(elf.base.comp.gpa, .{ .node = node, .offset = offset, .action = .@"32[12:10] = 0b000" });
                    try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_tlsgd, .{ .dest = .@"32[9:0]", .cast = .trunc, .shift = .@"0" }));
                },
                .TLS_LDM_LO10 => {
                    try elf.one_shot_fixups.append(elf.base.comp.gpa, .{ .node = node, .offset = offset, .action = .@"32[12:10] = 0b000" });
                    try elf.addRelocAssumeCapacityInner(node, offset, .null, .{ .signed = addend }, .simple(.gotoff_tlsgd, .{ .dest = .@"32[9:0]", .cast = .trunc, .shift = .@"0" }));
                },
                .TLS_IE_LO10 => {
                    try elf.one_shot_fixups.append(elf.base.comp.gpa, .{ .node = node, .offset = offset, .action = .@"32[12:10] = 0b000" });
                    try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_tpoff, .{ .dest = .@"32[9:0]", .cast = .trunc, .shift = .@"0" }));
                },
            },
            .X86_64 => rel_type: switch (@"type".X86_64) {
                .NONE => {},
                _ => return error.UnknownRelocation,

                .COPY,
                .GLOB_DAT,
                .JUMP_SLOT,
                .RELATIVE64,
                .RELATIVE,
                .IRELATIVE,
                .DTPMOD64,
                => return error.NonStaticRelocation,

                // TODO: the psABI links to https://www.fsfla.org/~lxoliva/writeups/TLS/RFC-TLSDESC-x86.txt
                .GOTPC32_TLSDESC => return error.UnimplementedRelocation,
                .TLSDESC_CALL => return error.UnimplementedRelocation,
                .TLSDESC => return error.UnimplementedRelocation,

                // TODO: these are the address of an arbitrary symbol (or PLT entry) relative to the
                // base of the GOT, which is quite annoying. Luckily, they seem to be rare, so I'm
                // probably just going to introduce a set (ArrayHashMap) of SymbolReloc.Index which
                // need to be re-applied whenever the GOT moves.
                .GOTOFF64 => return error.UnimplementedRelocation, // offset of symbol from GOT base
                .PLTOFF64 => return error.UnimplementedRelocation, // offset of PLT entry from GOT base (yes, I know, the name is stupid)

                // TODO: figure out how to do relaxations

                // Relaxable versions of other relocations. Since we don't yet implement relaxation,
                // just use the handling for the non-relaxable versions.
                .GOTPCRELX, .REX_GOTPCRELX => continue :rel_type .GOTPCREL,

                // This relocation was a historical attempt to help linkers optimize uses of symbols
                // which have both GOT entries and PLT entries, by encouraging the linker to create
                // a `.got.plt` entry instead of a `.got` entry. This makes no sense, because the
                // linker already has sufficient knowledge to do that optimization, while compilers
                // actually do *not* have sufficient knowledge (since the PLT and GOT relocations
                // may not be in the same compilation unit). This relocation has since been removed
                // from the psABI, but just in case it appears, we can easily support it by just
                // disregarding the PLT stuff and lowering to a normal GOT entry.
                //
                // More details: https://sourceware.org/pipermail/binutils/2014-November/086548.html
                .GOTPLT64 => continue :rel_type .GOT64,

                // zig fmt: off
                .@"8"     => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs,    .{ .dest = .@"8",  .cast = .unsigned, .shift = .@"0" })),
                .@"16"    => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs,    .{ .dest = .@"16", .cast = .unsigned, .shift = .@"0" })),
                .@"32"    => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs,    .{ .dest = .@"32", .cast = .unsigned, .shift = .@"0" })),
                .@"32S"   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs,    .{ .dest = .@"32", .cast = .signed,   .shift = .@"0" })),
                .@"64"    => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs,    .{ .dest = .@"64", .cast = .unsigned, .shift = .@"0" })),
                .PC8      => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel,    .{ .dest = .@"8",  .cast = .signed,   .shift = .@"0" })),
                .PC16     => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel,    .{ .dest = .@"16", .cast = .signed,   .shift = .@"0" })),
                .PC32     => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel,    .{ .dest = .@"32", .cast = .signed,   .shift = .@"0" })),
                .PC64     => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel,    .{ .dest = .@"64", .cast = .signed,   .shift = .@"0" })),
                .PLT32    => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.pltrel, .{ .dest = .@"32", .cast = .signed,   .shift = .@"0" })),
                .SIZE32   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.size,   .{ .dest = .@"32", .cast = .unsigned, .shift = .@"0" })),
                .SIZE64   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.size,   .{ .dest = .@"64", .cast = .unsigned, .shift = .@"0" })),
                .DTPOFF32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.dtpoff, .{ .dest = .@"32", .cast = .unsigned, .shift = .@"0" })),
                .DTPOFF64 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.dtpoff, .{ .dest = .@"64", .cast = .unsigned, .shift = .@"0" })),
                .TPOFF32  => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.tpoff,  .{ .dest = .@"32", .cast = .signed,   .shift = .@"0" })),
                .TPOFF64  => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.tpoff,  .{ .dest = .@"64", .cast = .signed,   .shift = .@"0" })),

                .GOT32      => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_symbol, .{ .dest = .@"32", .cast = .unsigned, .shift = .@"0" })),
                .GOT64      => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_symbol, .{ .dest = .@"64", .cast = .unsigned, .shift = .@"0" })),
                .GOTPCREL   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotrel_symbol, .{ .dest = .@"32", .cast = .signed,   .shift = .@"0" })),
                .GOTPCREL64 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotrel_symbol, .{ .dest = .@"64", .cast = .signed,   .shift = .@"0" })),
                .TLSGD      => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotrel_tlsgd,  .{ .dest = .@"32", .cast = .signed,   .shift = .@"0" })),
                .TLSLD      => try elf.addRelocAssumeCapacityInner(node, offset, .null,  .{ .signed = addend }, .simple(.gotrel_tlsgd,  .{ .dest = .@"32", .cast = .signed,   .shift = .@"0" })),
                .GOTTPOFF   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotrel_tpoff,  .{ .dest = .@"32", .cast = .signed,   .shift = .@"0" })),
                // zig fmt: on

                .GOTPC64 => try elf.addRelocAssumeCapacityInner(node, offset, .{ .section = elf.shndx.got }, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"64", .cast = .signed, .shift = .@"0" })),
                .GOTPC32 => try elf.addRelocAssumeCapacityInner(node, offset, .{ .section = elf.shndx.got }, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"32", .cast = .signed, .shift = .@"0" })),
            },
        },
    }
}
fn addRelocAssumeCapacityInner(
    elf: *Elf,
    node: MappedFile.Node.Index,
    offset: u64,
    target: Reloc.Target,
    addend: Reloc.Addend,
    @"type": Reloc.Type,
) Error!void {
    assert(elf.ehdrType() != .REL);

    const trace = tracy.trace(@src());
    defer trace.end();

    const gpa = elf.base.comp.gpa;

    request_static_target: {
        if (elf.shndx.dynamic == .UNDEF) break :request_static_target;
        const gsi: Symbol.Global.Index = switch (target) {
            .symbol => |target_sym_id| switch (target_sym_id.unwrap()) {
                .local => break :request_static_target,
                .global => |gsi| gsi,
            },
            .section, .node => break :request_static_target, // uses a local section symbol
        };
        // The target symbol may be dynamic, in which case its value cannot be resolved statically.
        // However, there are strategies (such as copy relocations) the linker can employ which can
        // effectively convert dynamic symbols into static symbols. If statically resolving this
        // relocation would require knowing the symbol value, we can set a flag so that those
        // strategies are used when possible to make this relocation statically resolvable.
        //
        // (This `switch` should return `false` for TLS relocations, because we can't do anything
        // about TLS symbols being dynamic.)
        const want_static_value: bool = switch (@"type".target) {
            .rel, .abs => true,

            .pltrel,
            .pltabs,
            .dtpoff,
            .tpoff,
            .size,
            .gotabs_symbol,
            .gotrel_symbol,
            .gotoff_symbol,
            .gotabs_tpoff,
            .gotrel_tpoff,
            .gotoff_tpoff,
            .gotabs_tlsgd,
            .gotrel_tlsgd,
            .gotoff_tlsgd,
            => false,

            .special => switch (@"type".action.special) {
                .none => unreachable,

                .larch_pcala_hi20,
                .larch_pcala64_lo20,
                .larch_pcala64_hi12,

                .sparc_olo10,
                .sparc_hix22,
                => true,

                .larch_b21,
                .larch_b26,
                .larch_call36,
                .larch_got_pcala_hi20,
                .larch_got_pcala64_lo20,
                .larch_got_pcala64_hi12,

                .sparc_le_hix22,
                .sparc_wdisp10,
                .sparc_wdisp16,
                .sparc_got_op_lox10,
                .sparc_got_op_hix22,
                => false,
            },
        };
        if (!want_static_value) break :request_static_target;

        if (!gsi.ptr(elf).status.want_static_value) {
            gsi.ptr(elf).status.want_static_value = true;
            try elf.updateGlobalDynamic(gsi, false);
        }
    }

    if (@"type".needsGotEntry()) |got_kind| {
        const new_index: usize, const new_len: u32 = switch (got_kind) {
            .symbol => new: {
                const gop = try elf.got.getOrPut(gpa, .{ .symbol = target.symbol });
                if (gop.found_existing) break :new .{ 0, 0 };
                gop.value_ptr.* = .none;
                break :new .{ gop.index, 1 };
            },
            .tpoff => new: {
                const gop = try elf.got.getOrPut(gpa, .{ .tpoff = target.symbol });
                if (gop.found_existing) break :new .{ 0, 0 };
                gop.value_ptr.* = .none;
                break :new .{ gop.index, 1 };
            },
            .tlsgd => new: {
                try elf.got.ensureUnusedCapacity(gpa, 2);
                const gop = elf.got.getOrPutAssumeCapacity(.{ .tlsgd0 = target.symbol });
                if (gop.found_existing) break :new .{ 0, 0 };
                gop.value_ptr.* = .none;
                elf.got.putAssumeCapacityNoClobber(.{ .tlsgd1 = target.symbol }, .none);
                break :new .{ gop.index, 1 };
            },
        };

        switch (elf.shdrPtr(elf.shndx.got)) {
            inline else => |got_shdr, class| {
                const new_size = elf.targetLoad(&got_shdr.size) + new_len * @sizeOf(class.ElfN().Addr);
                elf.targetStore(&got_shdr.size, new_size);
                try elf.shndx.got.node(elf).ensureMinimumSize(gpa, &elf.mf, new_size);
            },
        }
        for (new_index..new_index + new_len) |got_index| {
            elf.updateGotEntry(got_index);
        }
    }

    const ri: Reloc.Index = @fromBackingInt(@intCast(elf.relocs.items.len));
    const first_target_reloc = target.firstReloc(elf);
    const next = first_target_reloc.*;
    first_target_reloc.* = ri;
    if (next != .none) next.ptr(elf).prev = ri;
    elf.relocs.appendAssumeCapacity(.{
        .node = node,
        .offset = offset,
        .target_payload = switch (target) {
            inline else => |payload, tag| @unionInit(
                Reloc.Target.Payload,
                @tagName(tag),
                payload,
            ),
        },
        .addend = addend,
        .bits = .{
            .deleted = false,
            .target_tag = target,
            .type = @"type",
            .result = .ok,
            .relaxation = .none,
        },
        .next = next,
        .prev = .none,
        .rela_index = .none,
    });
    if (@"type".dependsOnTlsSize(elf)) {
        try elf.tls_size_relocs.putNoClobber(gpa, ri, {});
    }
    if (@"type".dependsOnGotAddress()) {
        try elf.got_relocs.put(gpa, ri, {});
    }
    try ri.updateDynamicReloc(elf);
    ri.ptr(elf).apply(elf);
}

fn updateGotEntry(elf: *Elf, got_index: usize) void {
    assert(elf.ehdrType() != .REL);
    const entry_value: union(enum) {
        unsigned: u64,
        signed: i64,
        reloc: struct {
            type: MachineRelocType,
            dynsym_index: u32,
            addend: i64,
        },
    } = switch (elf.got.keys()[got_index]) {
        .reserved => .{ .unsigned = 0 },
        .symbol => |sym| switch (sym.classifyValue(elf)) {
            .static => .{ .unsigned = sym.value(elf) },
            .static_relative => .{ .reloc = .{
                .type = .relative(elf),
                .dynsym_index = 0,
                .addend = @bitCast(sym.value(elf)),
            } },
            .dynamic => .{ .reloc = .{
                .type = .globDat(elf),
                .dynsym_index = sym.unwrap().global.dynsymIndex(elf).?,
                .addend = 0,
            } },
        },
        .section => |shndx| if (shndx.hasRuntimeLoadAddress(elf)) .{ .reloc = .{
            .type = .relative(elf),
            .dynsym_index = 0,
            .addend = @bitCast(shndx.vaddr(elf)),
        } } else .{ .unsigned = shndx.vaddr(elf) },
        .tpoff => |symbol| val: {
            // Only the executable's per-module TLS block is at a known offset from the TLS pointer.
            if (elf.base.comp.config.output_mode == .Exe and symbol.classifyValue(elf) != .dynamic) {
                const tls_phndx = elf.getNode(elf.ni.tls.unwrap().?).segment;
                const tls_size: u64 = switch (elf.phdrSlice()) {
                    inline else => |phdr| tls_size: {
                        assert(elf.targetLoad(&phdr[tls_phndx].type) == .TLS);
                        break :tls_size elf.targetLoad(&phdr[tls_phndx].memsz);
                    },
                };
                const sym_value = symbol.value(elf);
                break :val .{ .signed = @bitCast(sym_value -% tls_size) };
            }
            switch (symbol.unwrap()) {
                .global => |gsi| if (gsi.dynsymIndex(elf)) |dynsym_index| {
                    // When there is a dynsym entry, just target that with no addend.
                    break :val .{ .reloc = .{
                        .type = .tpOff(elf),
                        .dynsym_index = dynsym_index,
                        .addend = 0,
                    } };
                },
                .local => {},
            }
            // Otherwise, we know the offset of the symbol into our own TLS block, so target the
            // null symbol (index 0) so we get the offset to the base of that block, and use the
            // addend to offset to the correct symbol.
            break :val .{ .reloc = .{
                .type = .tpOff(elf),
                .dynsym_index = 0,
                .addend = @intCast(symbol.value(elf)),
            } };
        },
        .tlsgd0 => |sym| switch (elf.base.comp.config.link_mode) {
            .static => val: {
                assert(elf.base.comp.config.output_mode == .Exe); // static libraries don't have GOTs
                break :val .{ .unsigned = 1 }; // TLS module ID for executable
            },
            .dynamic => .{ .reloc = .{
                .type = .dtpMod(elf),
                .dynsym_index = switch (sym) {
                    .null => 0,
                    else => switch (sym.classifyValue(elf)) {
                        .static, .static_relative => 0,
                        .dynamic => sym.unwrap().global.dynsymIndex(elf).?,
                    },
                },
                .addend = 0,
            } },
        },
        .tlsgd1 => |sym| switch (sym) {
            .null => .{ .unsigned = 0 },
            else => switch (sym.classifyValue(elf)) {
                .static => .{ .unsigned = sym.value(elf) },
                .static_relative => unreachable, // TLS variables should be in TLS sections, which do not return `.static_relative`
                .dynamic => .{ .reloc = .{
                    .type = .dtpOff(elf),
                    .dynsym_index = sym.unwrap().global.dynsymIndex(elf).?,
                    .addend = 0,
                } },
            },
        },
    };

    // First, write to the GOT itself. If we're planning to use a relocation, we'll just write zeroes.
    const got_entry_addr: u64 = switch (elf.shdrPtr(elf.shndx.got)) {
        inline else => |got_shdr, class| got_entry_addr: {
            const addr_size = @sizeOf(class.ElfN().Addr);
            const offset = got_index * addr_size;
            const entry_ptr: *class.ElfN().Addr = @ptrCast(@alignCast(
                elf.shndx.got.node(elf).slice(&elf.mf)[offset..][0..addr_size],
            ));
            elf.targetStore(entry_ptr, switch (entry_value) {
                .unsigned => |x| @intCast(x),
                .signed => |x| switch (class) {
                    .NONE, _ => comptime unreachable,
                    .@"32" => @bitCast(@as(i32, @intCast(x))),
                    .@"64" => @bitCast(x),
                },
                .reloc => 0,
            });
            break :got_entry_addr elf.targetLoad(&got_shdr.addr) + offset;
        },
    };

    // Then, add or remove the relocation entry if needed.
    if (elf.shndx.dynamic == .UNDEF) {
        // There are no relocations in the output file, so there's no reloc to delete and we can't
        // add a reloc in any case. (If we *are* requesting a reloc, it'll be because the value of
        // this GOT entry is not yet known, e.g. because a symbol is currently undefined.)
        return;
    }
    if (elf.got.values()[got_index].unwrap()) |rela_index| {
        // Clear the old relocation entry (although we might immediately re-use it below).
        elf.shndx.rela_dyn.relaDeleteOne(elf, rela_index);
    }
    elf.got.values()[got_index] = switch (entry_value) {
        .unsigned, .signed => .none, // no relocation needed
        .reloc => |reloc| elf.shndx.rela_dyn.relaAddOneAssumeCapacity(elf, .{
            .type = reloc.type,
            .offset = got_entry_addr,
            .raw_sym_index = reloc.dynsym_index,
            .addend = reloc.addend,
        }).toOptional(),
    };
}

/// If `node` cannot contain dynamic relocations because it is not loaded into memory at runtime,
/// returns `.not_alloc`.
///
/// Otherwise, returns `.ok_textrel` if placing a dynamic relocation in this node requires the
/// presence of a `DT_TEXTREL` dynamic entry, or `.ok` otherwise.
fn nodeAllowsDynamicReloc(
    elf: *const Elf,
    node: MappedFile.Node.Index,
) enum { ok, ok_textrel, not_alloc } {
    const shndx = elf.getNodeShndx(node);
    const shf: std.elf.SHF = switch (elf.shdrPtr(shndx)) {
        inline else => |shdr| elf.targetLoad(&shdr.flags).shf,
    };
    if (!shf.ALLOC) return .not_alloc;
    if (!shf.WRITE) return .ok_textrel;
    return .ok;
}

pub fn updateNav(elf: *Elf, pt: Zcu.PerThread, nav_index: InternPool.Nav.Index) link.Error!void {
    elf.updateNavInner(pt, nav_index) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return elf.base.comp.link_diags.fail(
            "failed to write output file: {t}",
            .{elf.mf.io_err.?},
        ),
    };
    try elf.updateSegmentLoadAddresses();
}
fn updateNavInner(elf: *Elf, pt: Zcu.PerThread, nav_index: InternPool.Nav.Index) Error!void {
    const comp = elf.base.comp;
    const gpa = comp.gpa;
    const zcu = comp.zcu.?;
    const ip = &zcu.intern_pool;

    const nav = ip.getNav(nav_index);
    const mod = zcu.fileByIndex(nav.srcInst(ip).resolveFile(ip)).mod.?;
    switch (ip.indexToKey(nav.resolved.?.value)) {
        .@"extern" => {
            if (mod.strip or elf.ehdrMachine() != .X86_64) return;
            const gi = try elf.dwarf.getGlobal(nav_index);
            const debug_info_ni = gi.ptr(&elf.dwarf).debug_info_ni.unwrap().?;
            try debug_info_ni.nextMoved(gpa, &elf.mf);
            var di_nw: MappedFile.Node.Writer = undefined;
            debug_info_ni.writer(gpa, &elf.mf, &di_nw);
            defer di_nw.deinit();
            elf.resetNodeRelocs(debug_info_ni);
            try elf.dwarf.updateExtern(pt, &di_nw, nav_index);
            gi.ptr(&elf.dwarf).debug_info_size = di_nw.interface.end;
        },
        else => if (Type.fromInterned(nav.resolved.?.type).hasRuntimeBits(zcu)) runtime: {
            const nmi = try elf.navMapIndex(zcu, nav_index);
            const zav = nmi.zav(elf);
            const lsi = zav.symbol();
            const ni = zav.node(elf);

            {
                var nw: MappedFile.Node.Writer = undefined;
                ni.writer(gpa, &elf.mf, &nw);
                defer nw.deinit();
                elf.resetNodeRelocs(ni);
                codegen.generateSymbol(
                    &elf.base,
                    pt,
                    .fromInterned(nav.resolved.?.value),
                    &nw.interface,
                    .{ .atom_index = Node.toAtom(ni) },
                ) catch |err| switch (err) {
                    else => |e| return e,
                    error.WriteFailed => return nw.err.?,
                };
                switch (elf.symPtr(lsi.index())) {
                    inline else => |sym| elf.targetStore(&sym.size, @intCast(nw.interface.end)),
                }
            }

            if (mod.strip or elf.ehdrMachine() != .X86_64) break :runtime;
            const gi = try elf.dwarf.getGlobal(nav_index);
            const debug_info_ni = gi.ptr(&elf.dwarf).debug_info_ni.unwrap().?;
            try debug_info_ni.nextMoved(gpa, &elf.mf);
            var di_nw: MappedFile.Node.Writer = undefined;
            debug_info_ni.writer(gpa, &elf.mf, &di_nw);
            defer di_nw.deinit();
            elf.resetNodeRelocs(debug_info_ni);
            try elf.dwarf.updateGlobal(pt, &di_nw, switch (elf.ehdrMachine()) {
                else => unreachable,
                .X86_64 => .x86_64,
            }, lsi.id().toTypeErased(), nav_index);
            gi.ptr(&elf.dwarf).debug_info_size = di_nw.interface.end;
        } else {
            if (mod.strip or elf.ehdrMachine() != .X86_64) return;
            try elf.dwarf.updateComptimeGlobal(pt, nav_index);
        },
    }

    // The NAV's node is done---now generate any UAVs or lazy code/data which the NAV needs.
    try elf.genPending(pt);
    try elf.dwarf.const_pool.flushPending(pt, .{ .elf2 = elf });
}

pub fn updateContainerType(
    elf: *Elf,
    pt: Zcu.PerThread,
    ty: InternPool.Index,
    success: bool,
) link.Error!void {
    elf.updateContainerTypeInner(pt, ty, success) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return elf.base.comp.link_diags.fail(
            "failed to write output file: {t}",
            .{elf.mf.io_err.?},
        ),
    };
    try elf.updateSegmentLoadAddresses();
}
fn updateContainerTypeInner(
    elf: *Elf,
    pt: Zcu.PerThread,
    ty: InternPool.Index,
    success: bool,
) Error!void {
    switch (elf.base.comp.config.debug_format) {
        .strip => {},
        .dwarf => {
            try elf.dwarf.const_pool.updateContainerType(pt, .{ .elf2 = elf }, ty, success);
            try elf.dwarf.const_pool.flushPending(pt, .{ .elf2 = elf });
        },
        .code_view, .nsdi => unreachable,
    }
    if (!success) return;
    var lazy_it = elf.lazy.iterator();
    while (lazy_it.next()) |lazy| if (lazy.value.map.getIndex(ty)) |lmi| {
        if (lazy.value.pending_index <= lmi) continue;
        // This type has changed on this incremental update, so update the lazy code/data.
        try elf.genLazy(pt, .{ .kind = lazy.key, .index = @intCast(lmi) });
    };
}

pub fn addConst(
    elf: *Elf,
    _: Zcu.PerThread,
    cpi: link.ConstPool.Index,
    val: InternPool.Index,
) link.Error!void {
    switch (elf.base.comp.config.debug_format) {
        .strip => {},
        .dwarf => {
            const gpa = elf.base.comp.gpa;
            try elf.nodes.ensureUnusedCapacity(gpa, 1);
            try elf.dwarf.consts.ensureUnusedCapacity(gpa, 1);
            try elf.debug_consts.ensureUnusedCapacity(gpa, 1);
            try elf.dwarf.addConst(cpi, val, &addConstNode);
        },
        .code_view, .nsdi => unreachable,
    }
}
fn addConstNode(
    lf: *link.File,
    parent: ?Dwarf.Module.Index,
    cpi: link.ConstPool.Index,
) link.Error!MappedFile.Node.Index {
    const elf = lf.cast(.elf2).?;
    const parent_ni = if (parent) |mi|
        mi.ptr(&elf.dwarf).debug_info_ni.unwrap().?
    else
        elf.shndx.debug_info.node(elf);
    const debug_info_ni = elf.addNodeAssumeCapacity(parent_ni.addFloatingChild(lf.comp.gpa, &elf.mf, .{
        .enable_next_moved = true,
    }) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return lf.comp.link_diags.fail("failed to write output file: {t}", .{
            elf.mf.io_err.?,
        }),
    }, .{ .debug_info_const = cpi });
    elf.debug_consts.putAssumeCapacityNoClobber(cpi, .{
        .debug_info_first_target_reloc = .none,
        .debug_info_first_reloc = .none,
    });
    return debug_info_ni;
}

pub fn updateConst(
    elf: *Elf,
    pt: Zcu.PerThread,
    cpi: link.ConstPool.Index,
    val: InternPool.Index,
) link.Error!void {
    switch (val) {
        .anyerror_type => {}, // handled in `updateErrorData` instead
        else => try elf.updateConstInner(pt, cpi, val, .complete),
    }
}
pub fn updateConstIncomplete(
    elf: *Elf,
    pt: Zcu.PerThread,
    cpi: link.ConstPool.Index,
    val: InternPool.Index,
) link.Error!void {
    return elf.updateConstInner(pt, cpi, val, .incomplete);
}
fn updateConstInner(
    elf: *Elf,
    pt: Zcu.PerThread,
    cpi: link.ConstPool.Index,
    val: InternPool.Index,
    complete: enum { incomplete, complete },
) link.Error!void {
    switch (elf.base.comp.config.debug_format) {
        .strip => {},
        .dwarf => {
            switch (pt.zcu.intern_pool.indexToKey(val)) {
                else => {},
                .@"extern" => return,
                .func => |func| {
                    const fi = try elf.dwarf.getFunc(func.owner_nav);
                    switch (fi.ptr(&elf.dwarf).state) {
                        .unresolved => {},
                        .resolved => return,
                    }
                },
            }
            {
                const gpa = elf.base.comp.gpa;
                const debug_info_ni = Dwarf.Const.ptr(cpi, &elf.dwarf).debug_info_ni.unwrap().?;
                try debug_info_ni.nextMoved(gpa, &elf.mf);
                var di_nw: MappedFile.Node.Writer = undefined;
                debug_info_ni.writer(gpa, &elf.mf, &di_nw);
                defer di_nw.deinit();
                elf.resetNodeRelocs(debug_info_ni);
                switch (complete) {
                    .incomplete => try elf.dwarf.updateConstIncomplete(pt, &di_nw, val),
                    .complete => try elf.dwarf.updateConst(pt, &di_nw, val),
                }
                switch (elf.getNode(debug_info_ni)) {
                    else => unreachable,
                    .debug_info_const => Dwarf.Const.ptr(cpi, &elf.dwarf).debug_info_size =
                        di_nw.interface.end,
                    .debug_info_global => |gi| gi.ptr(&elf.dwarf).debug_info_size = di_nw.interface.end,
                    .debug_info_func => |fi| fi.ptr(&elf.dwarf).debug_info_size = di_nw.interface.end,
                }
            }
            try elf.genPending(pt);
        },
        .code_view, .nsdi => unreachable,
    }
}

pub fn updateFunc(
    elf: *Elf,
    pt: Zcu.PerThread,
    func_index: InternPool.Index,
    mir: *const codegen.AnyMir,
) link.Error!void {
    elf.updateFuncInner(pt, func_index, mir) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return elf.base.comp.link_diags.fail(
            "failed to write output file: {t}",
            .{elf.mf.io_err.?},
        ),
    };
    try elf.updateSegmentLoadAddresses();
}
fn updateFuncInner(
    elf: *Elf,
    pt: Zcu.PerThread,
    func_index: InternPool.Index,
    mir: *const codegen.AnyMir,
) Error!void {
    const zcu = pt.zcu;
    const gpa = zcu.gpa;
    const ip = &zcu.intern_pool;
    const func = zcu.funcInfo(func_index);
    const nav = ip.getNav(func.owner_nav);

    const nmi = try elf.navMapIndex(zcu, func.owner_nav);
    log.debug("updateFunc({f})", .{nav.fqn.fmt(ip)});
    const zav = nmi.zav(elf);
    const lsi = zav.symbol();
    const ni = zav.node(elf);

    {
        var nw: MappedFile.Node.Writer = undefined;
        ni.writer(gpa, &elf.mf, &nw);
        defer nw.deinit();
        var debug_output_buf: Dwarf.WipFunc.Debug = undefined;
        const debug_output: link.File.DebugInfoOutput, const dwarf_fi = debug_output: {
            if (elf.ehdrMachine() != .X86_64) break :debug_output .{ .none, undefined };
            const dwarf = &elf.dwarf;
            const mod = zcu.fileByIndex(nav.srcInst(ip).resolveFile(ip)).mod.?;
            if (mod.strip and mod.unwind_tables == .none) break :debug_output .{ .none, undefined };

            try elf.nodes.ensureUnusedCapacity(gpa, 4);
            const dwarf_fi = try dwarf.getFunc(func.owner_nav);

            const wip_func = &debug_output_buf.wip_func;
            wip_func.* = .{
                .dwarf = dwarf,
                .module = dwarf.getModule(mod),
                .func = dwarf_fi,
                .func_si = lsi.id().toTypeErased(),
                .cfi = .{
                    .loc = 0,
                    .cfa = dwarf.frame.header.initial_instructions[0].def_cfa,
                },
                .frame_format = switch (mod.unwind_tables) {
                    .none => .debug_frame,
                    .sync, .async => .eh_frame,
                },
                .fde_writer = undefined,
                .frame_func_length = undefined,
            };

            const frame_align: Alignment = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .@"4",
                .@"64" => .@"8",
            };
            const dwarf_func = dwarf_fi.ptr(dwarf);
            const fde_ni = if (dwarf_func.fde_ni.unwrap()) |fde_ni| fde_ni: {
                try fde_ni.nextMoved(gpa, &elf.mf);
                break :fde_ni fde_ni;
            } else fde_ni: {
                const fde_ni = elf.addNodeAssumeCapacity(try switch (wip_func.frame_format) {
                    .eh_frame => elf.shndx.eh_frame,
                    .debug_frame => elf.shndx.debug_frame,
                }.node(elf).addFloatingChild(gpa, &elf.mf, .{
                    .alignment = frame_align,
                    .enable_next_moved = true,
                    .next_moved = true,
                }), switch (wip_func.frame_format) {
                    .eh_frame => .{ .eh_frame_fde = dwarf_fi },
                    .debug_frame => .{ .debug_frame_fde = dwarf_fi },
                });
                dwarf_func.fde_ni = .wrap(fde_ni);
                break :fde_ni fde_ni;
            };
            fde_ni.writer(gpa, &elf.mf, &wip_func.fde_writer);

            if (mod.strip) break :debug_output .{ .{ .eh_frame = wip_func }, dwarf_fi };

            const debug = &debug_output_buf;
            debug.init(pt);
            dwarf_func.state = .resolved;

            const debug_info_ni = dwarf_func.debug_info_ni.unwrap().?;
            try debug_info_ni.nextMoved(gpa, &elf.mf);
            debug_info_ni.writer(gpa, &elf.mf, &debug.info_writer);

            const debug_line_ni =
                if (dwarf_func.debug_line_ni.unwrap()) |debug_line_ni| debug_line_ni: {
                    try debug_line_ni.nextMoved(gpa, &elf.mf);
                    break :debug_line_ni debug_line_ni;
                } else debug_line_ni: {
                    const debug_line_ni = elf.addNodeAssumeCapacity(
                        try elf.shndx.debug_line.node(elf).addFloatingChild(gpa, &elf.mf, .{
                            .enable_next_moved = true,
                            .moved = true,
                            .next_moved = true,
                        }),
                        .{ .debug_line_func = dwarf_fi },
                    );
                    dwarf_func.debug_line_ni = .wrap(debug_line_ni);
                    break :debug_line_ni debug_line_ni;
                };
            debug_line_ni.writer(gpa, &elf.mf, &debug.line_writer);

            break :debug_output .{ .{ .dwarf2 = debug }, dwarf_fi };
        };
        defer switch (debug_output) {
            .dwarf => unreachable,
            inline .eh_frame, .dwarf2 => |dwarf| dwarf.deinit(),
            .none => {},
        };
        switch (debug_output) {
            .dwarf => unreachable,
            .eh_frame => |wip_func| {
                const dwarf_func = dwarf_fi.ptr(&elf.dwarf);
                elf.resetNodeRelocs(dwarf_func.fde_ni.unwrap().?);
                try wip_func.startFde();
            },
            .dwarf2 => |debug| {
                const dwarf_func = dwarf_fi.ptr(&elf.dwarf);
                elf.resetNodeRelocs(dwarf_func.fde_ni.unwrap().?);
                try debug.wip_func.startFde();
                elf.resetNodeRelocs(dwarf_func.debug_line_ni.unwrap().?);
                try debug.startDebugLine();
                elf.resetNodeRelocs(dwarf_func.debug_info_ni.unwrap().?);
                try debug.startDebugInfo();
            },
            .none => {},
        }
        elf.resetNodeRelocs(ni);
        codegen.emitFunction(
            &elf.base,
            pt,
            func_index,
            Node.toAtom(ni),
            mir,
            &nw.interface,
            debug_output,
        ) catch |err| switch (err) {
            else => |e| return e,
            error.WriteFailed => if (nw.err) |e| return e,
        };
        const func_length = nw.interface.end;
        switch (elf.symPtr(lsi.index())) {
            inline else => |sym| elf.targetStore(&sym.size, @intCast(func_length)),
        }
        switch (debug_output) {
            .dwarf => unreachable,
            .eh_frame => |wip_func| wip_func.finishFde(func_length),
            .dwarf2 => |debug| {
                try debug.finishDebugInfo(func_length);
                dwarf_fi.ptr(&elf.dwarf).debug_line_size = debug.line_writer.interface.end;
                const module = debug.wip_func.module.ptr(debug.wip_func.dwarf);
                {
                    const debug_rnglists_ni = module.debug_rnglists_ni.unwrap().?;
                    try debug_rnglists_ni.nextMoved(gpa, &elf.mf);
                    var dr_nw: MappedFile.Node.Writer = undefined;
                    debug_rnglists_ni.writer(gpa, &elf.mf, &dr_nw);
                    defer dr_nw.deinit();
                    const first_ri = elf.relocs.items.len;
                    defer assert(first_ri == elf.relocs.items.len);
                    debug.wip_func.dwarf.genDebugRnglistsModuleRange(
                        module,
                        &dr_nw,
                        debug.wip_func.func_si,
                        func_length,
                    ) catch |err| switch (err) {
                        else => |e| return e,
                        error.WriteFailed => return dr_nw.err.?,
                    };
                }
                debug.wip_func.finishFde(func_length);
                if (func.analysisUnordered(ip).inferred_error_set) {
                    const ies = ip.getIfExists(.{ .inferred_error_set_type = func_index }).?;
                    if (elf.dwarf.const_pool.getIfExists(ies)) |cpi|
                        try elf.updateConstInner(pt, cpi, ies, .complete);
                }
            },
            .none => {},
        }
    }

    // The NAV's node is done---now generate any UAVs or lazy code/data which the NAV needs.
    try elf.genPending(pt);
    try elf.dwarf.const_pool.flushPending(pt, .{ .elf2 = elf });
}

pub fn updateLineNumber(
    elf: *Elf,
    _: Zcu.PerThread,
    inst: InternPool.TrackedInst.Index,
    line: u32,
) void {
    elf.dwarf.updateLineNumber(&elf.mf, inst, line);
}

pub fn lostTracking(
    elf: *Elf,
    _: Zcu.PerThread,
    inst: InternPool.TrackedInst.Index,
) link.Error!void {
    const comp = elf.base.comp;
    const di = elf.dwarf.getDeclIfExists(inst) orelse return;
    const decl_ni = di.ptr(&elf.dwarf).debug_info_ni.unwrap() orelse return;
    try decl_ni.nextMoved(comp.gpa, &elf.mf);
    var di_nw: MappedFile.Node.Writer = undefined;
    decl_ni.writer(comp.gpa, &elf.mf, &di_nw);
    defer di_nw.deinit();
    elf.resetNodeRelocs(decl_ni);
    elf.dwarf.resetNodeRelocs(decl_ni);
    elf.dwarf.lostTracking(&di_nw) catch |err| switch (err) {
        else => |e| return e,
        error.WriteFailed => unreachable,
    };
    switch (elf.getNode(decl_ni)) {
        else => unreachable,
        .debug_info_const => |cpi| Dwarf.Const.ptr(cpi, &elf.dwarf).debug_info_size =
            di_nw.interface.end,
        .debug_info_global => |gi| gi.ptr(&elf.dwarf).debug_info_size = di_nw.interface.end,
        .debug_info_func => |fi| fi.ptr(&elf.dwarf).debug_info_size = di_nw.interface.end,
        .debug_info_decl => di.ptr(&elf.dwarf).debug_info_size = di_nw.interface.end,
    }
    decl_ni.resizeLeaf(comp.gpa, &elf.mf, di_nw.interface.end) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return comp.link_diags.fail("failed to write output file: {t}", .{
            elf.mf.io_err.?,
        }),
    };
    try elf.updateSegmentLoadAddresses();
}

pub fn updateErrorData(elf: *Elf, pt: Zcu.PerThread) link.Error!void {
    if (elf.lazy.getPtr(.const_data).map.getIndex(.anyerror_type)) |lmi| try elf.genLazyInner(pt, .{
        .kind = .const_data,
        .index = @intCast(lmi),
    });
    if (elf.dwarf.const_pool.getIfExists(.anyerror_type)) |cpi|
        try elf.updateConstInner(pt, cpi, .anyerror_type, .complete);
    try elf.updateSegmentLoadAddresses();
}

pub fn flush(
    elf: *Elf,
    arena: std.mem.Allocator,
    tid: Zcu.PerThread.Id,
    prog_node: std.Progress.Node,
) link.Error!void {
    _ = tid;
    elf.flushInner(arena, prog_node) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return elf.base.comp.link_diags.fail(
            "failed to write output file: {t}",
            .{elf.mf.io_err.?},
        ),
    };
}
fn flushInner(elf: *Elf, arena: std.mem.Allocator, prog_node: std.Progress.Node) Error!void {
    const comp = elf.base.comp;
    const diags = &comp.link_diags;
    _ = arena;

    const flush_prog_node = prog_node.start("ELF Flush", 0);
    defer flush_prog_node.end();

    if (comp.config.output_mode == .Exe and elf.unknown_globals.count() > 0) {
        for (elf.unknown_globals.keys()) |gsi| {
            diags.addError("undefined global symbol {q}", .{gsi.rawName(elf).slice(elf)});
        }
        return error.AlreadyReported;
    }

    if (elf.defined_alias_globals.count() > 0) {
        for (elf.defined_alias_globals.keys()) |gsi| {
            diags.addError("multiple definitions of {q}", .{gsi.name(elf)});
        }
        return error.AlreadyReported;
    }

    try elf.prepareDynamic();
    try elf.updateSegmentLoadAddresses();
    while (try elf.idle()) {}

    assert(elf.input_pending_index == elf.inputs.items.len);
    assert(elf.input_section_pending_index == elf.input_sections.items.len);
    assert(elf.pending_uavs.items.len == 0);
    assert(elf.dwarf.const_pool.pending.items.len == 0);
    assert(!elf.dwarf.debug_addr.anyPending());
    assert(!elf.dwarf.debug_str_offsets.anyPending());

    // We've done the final `idle` loop, so everything is at its final place in the file. We have a
    // few more things to check and write now that addresses and offsets are finalized.
    elf.mf.nodes_lock.lock();
    defer elf.mf.nodes_lock.unlock();

    const overflowed_reloc_count = elf.overflowed_reloc_count + elf.dwarf.overflowed_reloc_count;
    if (overflowed_reloc_count > 0) diags.addError("failed to apply {d} relocations: overflow", .{
        overflowed_reloc_count,
    });
    if (elf.misaligned_reloc_count > 0) diags.addError(
        "failed to apply {d} relocations: misaligned value",
        .{elf.misaligned_reloc_count},
    );
    if (elf.illegal_dynamic_type_reloc_count > 0) diags.addError(
        "refusing to emit {d} dynamic relocations with illegal types",
        .{elf.illegal_dynamic_type_reloc_count},
    );
    if (elf.illegal_dynamic_section_reloc_count > 0) diags.addError(
        "refusing to emit {d} dynamic relocations in non-allocated sections",
        .{elf.illegal_dynamic_section_reloc_count},
    );

    if (elf.archive) |*archive| {
        if (archive.elf_member_too_big) diags.addError(
            "file size of {Bi} exceeds maximum size of archive member",
            .{elf.ni.elf.location(&elf.mf).resolve(&elf.mf)[1]},
        );
        if (archive.strtab_member_too_big) diags.addError(
            "archive file name string table exceeds maximum size",
            .{},
        );
    }

    elf.flushDynamic();

    const entry_addr: u64 = entry: {
        const entry_gsi = elf.entry_gsi.unwrap() orelse break :entry 0;

        // Even though we already reported undefined globals earlier, we also need to check here
        // whether the entry point is defined. There are two reasons for this:
        //
        // * If we are emitting something other than an executable, we skipped the undefined globals
        //   check, but there could still be an entry point (e.g. due to `-fentry=foo` on the CLI).
        //
        // * The entry point might be defined in an input DSO, which would satisfy the undefined
        //   symbol reference but is insufficient here: the entry point needs a local definition.

        if (!entry_gsi.resolveAlias(elf).defined(elf)) {
            return diags.fail("undefined entry point symbol {q}", .{entry_gsi.name(elf)});
        }

        break :entry entry_gsi.id().value(elf);
    };
    switch (elf.ehdrPtr()) {
        inline else => |ehdr| elf.targetStore(&ehdr.entry, @intCast(entry_addr)),
    }

    try elf.mf.flush();

    if (elf.options.enable_link_snapshots) {
        elf.dumpStderr() catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => |e| return diags.fail("dumping link snapshot failed: {t}", .{e}),
        };
    }
}

pub fn idle(elf: *Elf) link.Error!bool {
    // This function is called non-deterministically, and so must not affect the layout of any nodes.
    elf.mf.nodes_lock.lock();
    defer elf.mf.nodes_lock.unlock();

    const trace = tracy.trace(@src());
    defer trace.end();

    const comp = elf.base.comp;
    const diags = &comp.link_diags;

    assert(elf.pending_uavs.items.len == 0);
    assert(elf.dwarf.const_pool.pending.items.len == 0);

    task: {
        if (elf.inputs.items.len - elf.input_pending_index > 0) {
            const ii: Input.Index = @fromBackingInt(elf.input_pending_index);
            elf.input_pending_index += 1;
            const input_ptr = ii.ptr(elf);
            const idle_prog_node =
                elf.startIdleProgress(elf.input_prog_node, elf.getNode(input_ptr.extra.node));
            defer idle_prog_node.end();
            input_ptr.flush(elf) catch |err| switch (err) {
                else => |e| return e,
                error.MappedFileIo => return diags.fail("failed to write output file: {t}", .{
                    elf.mf.io_err.?,
                }),
            };
            break :task;
        }
        if (elf.input_sections.items.len - elf.input_section_pending_index > 0) {
            const isi: Input.Section.Index = @fromBackingInt(elf.input_section_pending_index);
            elf.input_section_pending_index += 1;
            const input_section_ptr = isi.ptr(elf);
            const idle_prog_node =
                elf.startIdleProgress(elf.input_prog_node, elf.getNode(input_section_ptr.node));
            defer idle_prog_node.end();
            input_section_ptr.flush(elf) catch |err| switch (err) {
                else => |e| return e,
                error.MappedFileIo => return diags.fail("failed to write output file: {t}", .{
                    elf.mf.io_err.?,
                }),
            };
            break :task;
        }
        if (elf.one_shot_fixups.items.len > 0) {
            // Each of these is very simple, so an unreasonable amount of overhead would be
            // introduced if we only did one per `idle` call. Also, there is no risk of this work
            // being invalidated. So let's just flush the entire queue at once.
            for (elf.one_shot_fixups.items) |isw| {
                const dest_slice = isw.node.slice(&elf.mf)[@intCast(isw.offset)..][0..4];
                const old: u32 = std.mem.readInt(u32, dest_slice, elf.targetEndian());
                const new: u32 = switch (isw.action) {
                    // zig fmt: off
                    .@"32[12:10] = 0b000" => old & 0b11111111_11111111_11100011_11111111,
                    .@"32[12:10] = 0b111" => old | 0b00000000_00000000_00011100_00000000,
                    .@"32[12:12] = 0b0"   => old & 0b11111111_11111111_11101111_11111111,
                    // zig fmt: on
                };
                std.mem.writeInt(u32, dest_slice, new, elf.targetEndian());
            }
            elf.one_shot_fixups.clearRetainingCapacity();
            break :task;
        }
        if (elf.changed_symtab_index.pop()) |kv| {
            const gsi = kv.key;

            const idle_prog_node = elf.mf.update_prog_node.start(gsi.rawName(elf).slice(elf), 0);
            defer idle_prog_node.end();

            const sym_id = gsi.id();
            const symtab_index = gsi.ptr(elf).symtab_index;

            switch (elf.ehdrType()) {
                .REL => {
                    // Index in `.symtab` has changed. Relocatables are easy, we just need to update
                    // all of the output relocations.
                    var ri = symtab_index.ptr(elf).first_target_reloc;
                    while (ri != .none) {
                        const reloc = ri.ptr(elf);
                        assert(reloc.target_payload.symbol == sym_id);
                        // In relocatables, every symbol relocation has an output relocation.
                        const rela_index = reloc.rela_index.unwrap().?;
                        reloc.relaSection(elf).relaUpdateSym(elf, rela_index, @backingInt(symtab_index));
                        ri = reloc.next;
                    }
                },
                // For other `ET_*` values, the index in `.dynsym` has changed. There are a few
                // places we might have emitted output relocations, depending on whether or not the
                // symbol's value is statically known.
                .EXEC, .DYN => switch (sym_id.classifyValue(elf)) {
                    .static, .static_relative => {
                        // Since the symbol value is statically known, we definitely aren't emitting
                        // any relocation targeting it (we might have `R_*_RELATIVE` relocs but they
                        // don't care about the dynsym index). The only exception is a copy reloc
                        // could exist (and be the *reason* the symbol value is statically known).
                        if (elf.copied_globals.get(gsi)) |copied| {
                            const dynsym_index = gsi.dynsymIndex(elf).?;
                            elf.shndx.rela_dyn.relaUpdateSym(elf, copied.rela_index, dynsym_index);
                        }
                    },
                    .dynamic => {
                        assert(!elf.copied_globals.contains(gsi)); // value would be statically known

                        const dynsym_index = gsi.dynsymIndex(elf).?;

                        // Update symbol relocs:
                        var ri = symtab_index.ptr(elf).first_target_reloc;
                        while (ri != .none) {
                            const reloc = ri.ptr(elf);
                            assert(reloc.target_payload.symbol == sym_id);
                            // There may or may not be a runtime relocation for this symbol reloc.
                            if (reloc.rela_index.unwrap()) |rela_index| {
                                elf.shndx.rela_dyn.relaUpdateSym(elf, rela_index, dynsym_index);
                            }
                            ri = reloc.next;
                        }

                        // Update the PLT entry's reloc if there is one:
                        if (elf.plt.getIndex(gsi)) |plt_index| {
                            // PLT indices exactly match `.rela.plt` relocation indices.
                            elf.shndx.rela_plt.relaUpdateSym(elf, @fromBackingInt(@intCast(plt_index)), dynsym_index);
                        }

                        // Update relocs for any relevant GOT entries:
                        if (elf.got.getIndex(.{ .symbol = sym_id })) |got_index| {
                            elf.updateGotEntry(got_index);
                        }
                        if (elf.got.getIndex(.{ .tpoff = sym_id })) |got_index| {
                            elf.updateGotEntry(got_index);
                        }
                        if (elf.got.getIndex(.{ .tlsgd0 = sym_id })) |got_index| {
                            elf.updateGotEntry(got_index);
                            elf.updateGotEntry(got_index + 1); // tlsgd1
                        }
                    },
                },
            }

            break :task;
        }
        while (elf.mf.updates.pop()) |ni| : (elf.mf.update_prog_node.completeOne()) {
            ni.cleanUpdated(&elf.mf);
            const clean_moved = ni.cleanMoved(&elf.mf);
            const clean_resized = ni.cleanResized(&elf.mf);
            const clean_next_moved = ni.cleanNextMoved(&elf.mf);
            if (!clean_moved and !clean_resized and !clean_next_moved) continue;
            const idle_prog_node = elf.startIdleProgress(elf.mf.update_prog_node, elf.getNode(ni));
            defer idle_prog_node.end();
            if (clean_moved) try elf.flushMoved(ni);
            if (clean_resized) try elf.flushResized(ni);
            if (clean_moved or clean_resized or clean_next_moved) try elf.flushPadding(ni);
            break :task;
        }
        if (elf.bss_moved) {
            elf.bss_moved = false;

            assert(elf.ehdrType() != .REL);

            const idle_prog_node = elf.mf.update_prog_node.start(".bss", 0);
            defer idle_prog_node.end();

            const data_phndx = elf.getNode(elf.ni.data).segment;
            const data_offset: u64, const data_vaddr: u64, const data_filesz: u64 = switch (elf.phdrSlice()) {
                inline else => |phdr| .{
                    elf.targetLoad(&phdr[data_phndx].offset),
                    elf.targetLoad(&phdr[data_phndx].vaddr),
                    elf.targetLoad(&phdr[data_phndx].filesz),
                },
            };

            const old_bss_addr = elf.shndx.bss.vaddr(elf);
            const new_bss_addr = data_vaddr + data_filesz;

            switch (elf.shdrPtr(elf.shndx.bss)) {
                inline else => |shdr| {
                    elf.targetStore(&shdr.offset, @intCast(data_offset + data_filesz));
                    elf.targetStore(&shdr.addr, @intCast(new_bss_addr));
                },
            }

            var symbol_it = elf.shndx.bss.ptr(elf).first_symbol;
            while (symbol_it != Symbol.Id.null) : ({
                symbol_it = symbol_it.index(elf).ptr(elf).next_sibling;
            }) {
                symbol_it.flushMoved(elf, symbol_it.value(elf) - old_bss_addr + new_bss_addr);
            }

            var target_reloc_it = elf.section_first_target_reloc.get(elf.shndx.bss) orelse .none;
            while (target_reloc_it != .none) {
                const target_reloc = target_reloc_it.ptr(elf);
                assert(target_reloc.target_payload.section == elf.shndx.bss);
                target_reloc.apply(elf);
                target_reloc_it = target_reloc.next;
            }

            for (elf.copied_globals.keys(), elf.copied_globals.values()) |copied_gsi, *copied| {
                const copied_global_addr = new_bss_addr + copied.bss_offset;
                elf.shndx.rela_dyn.relaSetOffset(elf, copied.rela_index, copied_global_addr);
                copied_gsi.id().flushMoved(elf, copied_global_addr);
            }

            break :task;
        }
    }
    if (elf.inputs.items.len - elf.input_pending_index > 0) return true;
    if (elf.input_sections.items.len - elf.input_section_pending_index > 0) return true;
    if (elf.one_shot_fixups.items.len > 0) return true;
    if (elf.changed_symtab_index.count() > 0) return true;
    if (elf.mf.updates.items.len > 0) return true;
    if (elf.bss_moved) return true;
    return false;
}

fn startIdleProgress(
    elf: *Elf,
    prog_node: std.Progress.Node,
    node: Node,
) std.Progress.Node {
    var name: [std.Progress.Node.max_name_len]u8 = undefined;
    return prog_node.start(name: switch (node) {
        else => |tag| @tagName(tag),
        .well_known_section, .custom_section => |shndx| shndx.name(elf).slice(elf),
        .nav => |nmi| {
            const ip = &elf.base.comp.zcu.?.intern_pool;
            break :name ip.getNav(nmi.nav(elf)).fqn.toSlice(ip);
        },
        .uav => |umi| std.mem.print(&name, "{f}", .{
            Value.fromInterned(umi.value(elf)).fmtValue(elf.base.comp.zcu.?),
        }) catch &name,
        .debug_abbrev => "abbreviation info",
        .debug_addr, .debug_rnglists_header => "address info",
        .debug_info_header, .debug_info_footer => "debug info",
        .debug_line_header => "line info",
        .debug_info_module,
        .debug_info_module_header,
        .debug_rnglists_module,
        => |mi, tag| std.mem.print(&name, "{s} info for {s}", .{
            switch (tag) {
                else => unreachable,
                .debug_info_module, .debug_info_module_header => "debug",
                .debug_rnglists_module => "address",
            },
            mi.zigModule(&elf.dwarf).fully_qualified_name,
        }) catch &name,
        .debug_info_const => |cpi| switch (cpi.val(&elf.dwarf.const_pool)) {
            .generic_poison_type => "debug info for anytype",
            else => |value| std.mem.print(&name, "debug info for {f}", .{
                Value.fromInterned(value).fmtValue(elf.base.comp.zcu.?),
            }) catch &name,
        },
        .debug_info_global => |gi| {
            const ip = &elf.base.comp.zcu.?.intern_pool;
            break :name std.mem.print(&name, "debug info for {f}", .{
                ip.getNav(gi.nav(&elf.dwarf)).fqn.fmt(ip),
            }) catch &name;
        },
        .eh_frame_fde, .debug_frame_fde, .debug_info_func, .debug_line_func => |fi, tag| {
            const ip = &elf.base.comp.zcu.?.intern_pool;
            break :name std.mem.print(&name, "{s} info for {f}", .{
                switch (tag) {
                    else => unreachable,
                    .eh_frame_fde, .debug_frame_fde => "unwind",
                    .debug_info_func => "debug",
                    .debug_line_func => "line",
                },
                ip.getNav(fi.nav(&elf.dwarf)).fqn.fmt(ip),
            }) catch &name;
        },
        .debug_info_decl => |di| {
            const comp = elf.base.comp;
            const zcu = comp.zcu.?;
            break :name std.mem.print(&name, "debug info for {f}", .{
                zcu.fileByIndex(di.srcInst(&elf.dwarf).resolveFile(&zcu.intern_pool)).path.fmt(comp),
            }) catch &name;
        },
        .debug_str_offsets => "string info",
    }, 0);
}

fn genPending(elf: *Elf, pt: Zcu.PerThread) link.Error!void {
    const zcu = elf.base.comp.zcu.?;
    while (elf.pending_uavs.pop()) |umi| {
        var prog_name_buf: [std.Progress.Node.max_name_len]u8 = undefined;
        const prog_name = std.mem.print(&prog_name_buf, "{f}", .{
            Value.fromInterned(umi.value(elf)).fmtValue(zcu),
        }) catch &prog_name_buf;
        const prog_node = elf.const_prog_node.start(prog_name, 0);
        defer prog_node.end();
        try elf.genUav(pt, umi);
    }
    var lazy_it = elf.lazy.iterator();
    while (lazy_it.next()) |lazy| while (lazy.value.map.count() - lazy.value.pending_index > 0) {
        try elf.genLazy(pt, .{ .kind = lazy.key, .index = lazy.value.pending_index });
        lazy.value.pending_index += 1;
    };
    const gpa = elf.base.comp.gpa;
    while (elf.dwarf.pending_decl.instance != .none) {
        const pending = elf.dwarf.pending_decl;
        elf.dwarf.pending_decl = .{ .di = undefined, .instance = .none };
        const debug_info_ni = pending.di.ptr(&elf.dwarf).debug_info_ni.unwrap().?;
        try debug_info_ni.nextMoved(gpa, &elf.mf);
        var di_nw: MappedFile.Node.Writer = undefined;
        debug_info_ni.writer(gpa, &elf.mf, &di_nw);
        defer di_nw.deinit();
        elf.resetNodeRelocs(debug_info_ni);
        try elf.dwarf.genDecl(pt, &di_nw, pending.instance);
        pending.di.ptr(&elf.dwarf).debug_info_size = di_nw.interface.end;
    }
    while (elf.dwarf.qualified_types.count() - elf.dwarf.pending_qualified_type > 0) {
        const qti: Dwarf.QualifiedType.Index = @fromBackingInt(elf.dwarf.pending_qualified_type);
        const debug_info_ni = qti.ptr(&elf.dwarf).debug_info_ni.unwrap().?;
        try debug_info_ni.nextMoved(gpa, &elf.mf);
        var di_nw: MappedFile.Node.Writer = undefined;
        debug_info_ni.writer(gpa, &elf.mf, &di_nw);
        defer di_nw.deinit();
        const first_ri = elf.relocs.items.len;
        defer assert(first_ri == elf.relocs.items.len);
        try elf.dwarf.genDebugInfoQualifiedType(pt, &di_nw, qti);
        elf.dwarf.pending_qualified_type += 1;
    }
    if (elf.dwarf.debug_addr.map.count() - elf.dwarf.debug_addr.pending_index > 0) {
        const debug_addr_ni = elf.dwarf.debug_addr.ni.unwrap().?;
        try debug_addr_ni.resized(gpa, &elf.mf);
        var da_nw: MappedFile.Node.Writer = undefined;
        debug_addr_ni.writer(gpa, &elf.mf, &da_nw);
        defer da_nw.deinit();
        const first_ri = elf.relocs.items.len;
        try elf.dwarf.genPendingDebugAddr(&da_nw);
        try elf.debug_addr_relocs.ensureUnusedCapacity(gpa, elf.relocs.items.len - first_ri);
        for (first_ri..elf.relocs.items.len) |ri|
            elf.debug_addr_relocs.appendAssumeCapacity(@fromBackingInt(@intCast(ri)));
    }
    if (elf.dwarf.debug_str_offsets.map.count() - elf.dwarf.debug_str_offsets.pending_index > 0) {
        const debug_str_offsets_ni = elf.dwarf.debug_str_offsets.ni.unwrap().?;
        try debug_str_offsets_ni.resized(gpa, &elf.mf);
        var dso_nw: MappedFile.Node.Writer = undefined;
        debug_str_offsets_ni.writer(gpa, &elf.mf, &dso_nw);
        defer dso_nw.deinit();
        const first_ri = elf.relocs.items.len;
        try elf.dwarf.genPendingDebugStrOffsets(elf.debug_str_msi.ptr(elf).node, &dso_nw);
        try elf.debug_str_offsets_relocs.ensureUnusedCapacity(gpa, elf.relocs.items.len - first_ri);
        for (first_ri..elf.relocs.items.len) |ri|
            elf.debug_str_offsets_relocs.appendAssumeCapacity(@fromBackingInt(@intCast(ri)));
    }
}

fn genUav(
    elf: *Elf,
    pt: Zcu.PerThread,
    umi: Node.UavMapIndex,
) link.Error!void {
    const comp = elf.base.comp;
    const gpa = comp.gpa;

    const uav_val = umi.value(elf);
    const zav = umi.zav(elf);
    const lsi = zav.symbol();
    const ni = zav.node(elf);

    var nw: MappedFile.Node.Writer = undefined;
    ni.writer(gpa, &elf.mf, &nw);
    defer nw.deinit();
    elf.resetNodeRelocs(ni);
    codegen.generateSymbol(
        &elf.base,
        pt,
        .fromInterned(uav_val),
        &nw.interface,
        .{ .atom_index = Node.toAtom(ni) },
    ) catch |err| switch (err) {
        else => |e| return e,
        error.WriteFailed => switch (nw.err.?) {
            else => |e| return e,
            error.MappedFileIo => return comp.link_diags.fail("failed to write output file: {t}", .{elf.mf.io_err.?}),
        },
    };
    switch (elf.symPtr(lsi.index())) {
        inline else => |sym| elf.targetStore(&sym.size, @intCast(nw.interface.end)),
    }
    // The UAV should already be considered to have moved, because it is created as moved and
    // pending calls to `genUav` always happen before pending calls to `flushMoved`.
    assert(ni.hasMoved(&elf.mf));
}

fn genLazy(elf: *Elf, pt: Zcu.PerThread, lmr: Node.LazyMapRef) link.Error!void {
    const zcu = elf.base.comp.zcu.?;
    const lazy = lmr.lazySymbol(elf);
    if (lazy.ty == .anyerror_type) return;
    const lazy_ty: Type = .fromInterned(lazy.ty);
    var prog_name_buf: [std.Progress.Node.max_name_len]u8 = undefined;
    const prog_name: []const u8 = switch (lazy_ty.zigTypeTag(zcu)) {
        .@"enum" => std.mem.print(&prog_name_buf, "@tagName({f})", .{lazy_ty.fmt(zcu)}) catch &prog_name_buf,
        .error_set => switch (lmr.kind) {
            .code => std.mem.print(&prog_name_buf, "@errorCast({f})", .{lazy_ty.fmt(zcu)}) catch &prog_name_buf,
            .const_data => "@errorName(anyerror)",
        },
        else => unreachable,
    };
    const prog_node = elf.base.comp.link_prog_node.start(prog_name, 0);
    defer prog_node.end();
    try elf.genLazyInner(pt, lmr);
}
fn genLazyInner(elf: *Elf, pt: Zcu.PerThread, lmr: Node.LazyMapRef) link.Error!void {
    const zcu = pt.zcu;
    const gpa = zcu.gpa;

    const lazy = lmr.lazySymbol(elf);
    const zav = lmr.zav(elf);
    const lsi = zav.symbol();
    const ni = zav.node(elf);

    var required_align: InternPool.Alignment = .none;
    {
        var nw: MappedFile.Node.Writer = undefined;
        ni.writer(gpa, &elf.mf, &nw);
        defer nw.deinit();
        elf.resetNodeRelocs(ni);
        codegen.generateLazySymbol(
            &elf.base,
            pt,
            lazy,
            &required_align,
            &nw.interface,
            .none,
            .{ .atom_index = Node.toAtom(ni) },
        ) catch |err| switch (err) {
            else => |e| return e,
            error.WriteFailed => return switch (nw.err.?) {
                else => |e| return e,
                error.MappedFileIo => return zcu.comp.link_diags.fail(
                    "failed to write output file: {t}",
                    .{elf.mf.io_err.?},
                ),
            },
        };
        switch (elf.symPtr(lsi.index())) {
            inline else => |sym| elf.targetStore(&sym.size, @intCast(nw.interface.end)),
        }
    }
    switch (lazy.kind) {
        .code => {},
        .const_data => {
            const resolved_align: Alignment = .fromIp(required_align);
            var parent_ni = ni;
            while (true) {
                switch (elf.getNode(parent_ni)) {
                    else => unreachable,
                    .well_known_section, .custom_section => |shndx| {
                        shndx.ensureAligned(elf, resolved_align) catch |err| switch (err) {
                            else => |e| return e,
                            error.MappedFileIo => return zcu.comp.link_diags.fail(
                                "failed to write output file: {t}",
                                .{elf.mf.io_err.?},
                            ),
                        };
                        break;
                    },
                    .compile_unit_range,
                    .lazy_code,
                    .lazy_const_data,
                    => if (resolved_align.compare(.gt, parent_ni.alignment(&elf.mf)))
                        parent_ni.realign(gpa, &elf.mf, resolved_align) catch |err| switch (err) {
                            else => |e| return e,
                            error.MappedFileIo => return zcu.comp.link_diags.fail(
                                "failed to write output file: {t}",
                                .{elf.mf.io_err.?},
                            ),
                        },
                }
                parent_ni = parent_ni.parent(&elf.mf).unwrap().?;
            }
        },
    }
}

fn flushElfOffset(elf: *Elf, ni: MappedFile.Node.Index) void {
    const elf_offset = elf.computeNodeElfOffset(ni);
    switch (elf.getNode(ni)) {
        else => unreachable,
        .ehdr => assert(elf_offset == 0),
        .shdr => switch (elf.ehdrPtr()) {
            inline else => |ehdr| elf.targetStore(&ehdr.shoff, @intCast(elf_offset)),
        },
        .segment => |phndx| {
            switch (elf.phdrSlice()) {
                inline else => |phdr, class| {
                    const ph = &phdr[phndx];
                    elf.targetStore(&ph.offset, @intCast(elf_offset));
                    switch (elf.targetLoad(&ph.type)) {
                        .PHDR => {
                            const ehdr = @field(elf.ehdrPtr(), @tagName(class));
                            elf.targetStore(&ehdr.phoff, @intCast(elf_offset));
                        },
                        .TLS => {
                            // The `.tbss` section's offset should be at the end of the TLS segment.
                            const tls_filesz = elf.targetLoad(&ph.filesz);
                            const tbss_shdr = @field(elf.shdrPtr(elf.shndx.tbss), @tagName(class));
                            elf.targetStore(&tbss_shdr.offset, @intCast(elf_offset + tls_filesz));
                        },
                        else => if (ni == elf.ni.data) {
                            // The `.bss` section's offset should be at the end of the data segment.
                            const data_filesz = elf.targetLoad(&ph.filesz);
                            const bss_shdr = @field(elf.shdrPtr(elf.shndx.bss), @tagName(class));
                            elf.targetStore(&bss_shdr.offset, @intCast(elf_offset + data_filesz));
                        },
                    }
                },
            }
            var child_oni = ni.first(&elf.mf);
            while (child_oni.unwrap()) |child_ni| : (child_oni = child_ni.next(&elf.mf)) {
                elf.flushElfOffset(child_ni);
            }
        },
        .well_known_section, .custom_section => |shndx| switch (elf.shdrPtr(shndx)) {
            inline else => |shdr| elf.targetStore(&shdr.offset, @intCast(elf_offset)),
        },
    }
}

fn flushMoved(elf: *Elf, ni: MappedFile.Node.Index) std.mem.Allocator.Error!void {
    const trace = tracy.trace(@src());
    defer trace.end();
    trace.addTextFmt("{f}", .{Node.fmtDebug(ni, elf)});

    switch (elf.getNode(ni)) {
        .deleted => unreachable,
        .archive, .archive_header => unreachable,
        .archive_input_member, .archive_elf_member_header, .elf => {
            assert(elf.archive != null);
            return;
        },
        .ehdr, .shdr => elf.flushElfOffset(ni),
        .segment => |phndx| {
            elf.flushElfOffset(ni);
            switch (elf.phdrSlice()) {
                inline else => |phdr| {
                    const ph = &phdr[phndx];
                    switch (elf.targetLoad(&ph.type)) {
                        else => unreachable,

                        .NULL, .LOAD => {
                            // Our address changes are handled by `updateSegmentLoadAddresses`, so
                            // there's nothing we need to do here. Don't bubble moved, because our
                            // child nodes only care if our virtual address changes, which is
                            // handled by that other function.
                            return;
                        },

                        .DYNAMIC,
                        .INTERP,
                        .PHDR,
                        .GNU_EH_FRAME,
                        .GNU_RELRO,
                        => {
                            const new_vaddr = elf.computeNodeVAddr(ni);
                            elf.targetStore(&ph.vaddr, @intCast(new_vaddr));
                            elf.targetStore(&ph.paddr, @intCast(new_vaddr));
                        },

                        .TLS => {
                            const new_vaddr = elf.computeNodeVAddr(ni);
                            elf.targetStore(&ph.vaddr, @intCast(new_vaddr));
                            elf.targetStore(&ph.paddr, @intCast(new_vaddr));

                            // Update the address of the `.tbss` section at the end of this segment:
                            const tbss_addr = new_vaddr + elf.tbssOffset();
                            switch (elf.shdrPtr(elf.shndx.tbss)) {
                                inline else => |shdr| elf.targetStore(&shdr.addr, @intCast(tbss_addr)),
                            }
                            const maybe_tbss_symbol = elf.shndx.tbss.ptr(elf).first_symbol;
                            switch (maybe_tbss_symbol.index(elf).type(elf)) {
                                else => {}, // no tbss section symbol
                                .SECTION => maybe_tbss_symbol.flushMoved(elf, tbss_addr),
                            }

                            // Do not bubble moved---our child nodes don't care about our virtual
                            // address changing, because symbols in the TLS segment have values
                            // defined relative to the base of the segment. (This is also why we
                            // don't update tbss symbols here.)
                            return;
                        },
                    }
                },
            }
        },
        .well_known_section, .custom_section => |shndx| {
            elf.flushElfOffset(ni);
            const addr = elf.computeNodeVAddr(ni);
            const old_addr: u64, const flags: std.elf.SHF = switch (elf.shdrPtr(shndx)) {
                inline else => |shdr| .{ elf.targetLoad(&shdr.addr), elf.targetLoad(&shdr.flags).shf },
            };

            if (flags.ALLOC) {
                switch (elf.shdrPtr(shndx)) {
                    inline else => |shdr| elf.targetStore(&shdr.addr, @intCast(addr)),
                }

                var symbol_it = shndx.ptr(elf).first_symbol;
                while (symbol_it != Symbol.Id.null) : ({
                    symbol_it = symbol_it.index(elf).ptr(elf).next_sibling;
                }) symbol_it.flushMoved(elf, symbol_it.value(elf) - old_addr + addr);
            }

            var target_reloc_it = elf.section_first_target_reloc.get(shndx) orelse .none;
            while (target_reloc_it != .none) {
                const target_reloc = target_reloc_it.ptr(elf);
                assert(target_reloc.target_payload.section == shndx);
                target_reloc.apply(elf);
                target_reloc_it = target_reloc.next;
            }

            if (elf.got.getIndex(.{ .section = shndx })) |got_index| elf.updateGotEntry(got_index);

            if (shndx == elf.shndx.got) {
                const rela_dyn_shndx = elf.shndx.rela_dyn;
                for (elf.got.values()) |opt_rela_index| {
                    const rela_index = opt_rela_index.unwrap() orelse continue;
                    rela_dyn_shndx.relaAdjustOffset(elf, rela_index, old_addr, addr);
                }
                for (elf.got_relocs.keys()) |ri| ri.ptr(elf).apply(elf);
            } else if (shndx == elf.shndx.got_plt) {
                elf.flushMovedPltSection(.got_plt, old_addr, addr);
            } else if (shndx == elf.shndx.plt) {
                elf.applyNodeRelocs(ni, .{ .first_reloc = elf.plt_first_reloc });
                elf.flushMovedPltSection(.plt, old_addr, addr);
            } else if (shndx == elf.shndx.plt_sec) {
                elf.flushMovedPltSection(.plt_sec, old_addr, addr);
            } else if (shndx == elf.shndx.eh_frame_hdr) {
                elf.applyNodeRelocs(ni, .{ .first_reloc = elf.eh_frame_hdr_first_reloc });
            }

            if (!flags.ALLOC) {
                // Do not bubble moved---our virtual address hasn't changed (because it's always 0
                // for non-ALLOC sections), so there's nothing for our children to worry about.
                return;
            }
        },
        .input_section => |isi| {
            const input_section = isi.ptr(elf);
            const old_section_addr = input_section.vaddr;
            const new_section_addr = elf.computeNodeVAddr(ni);
            input_section.vaddr = new_section_addr;

            var symbol_it = input_section.first_symbol;
            while (symbol_it != Symbol.Id.null) : ({
                symbol_it = symbol_it.index(elf).ptr(elf).next_sibling;
            }) symbol_it.flushMoved(elf, symbol_it.value(elf) - old_section_addr + new_section_addr);

            elf.applyNodeTargetRelocs(ni, input_section.first_target_reloc);
            elf.applyNodeRelocs(ni, .{ .first_reloc = input_section.first_reloc });
        },
        .merge_section => |msi| {
            const merge_section = msi.ptr(elf);
            const old_section_addr = merge_section.vaddr;
            const new_section_addr = elf.computeNodeVAddr(ni);
            merge_section.vaddr = new_section_addr;

            var symbol_it = merge_section.first_symbol;
            while (symbol_it != Symbol.Id.null) : ({
                symbol_it = symbol_it.index(elf).ptr(elf).next_sibling;
            }) symbol_it.flushMoved(elf, symbol_it.value(elf) - old_section_addr + new_section_addr);

            elf.applyNodeTargetRelocs(ni, merge_section.first_target_reloc);
        },
        inline .compile_unit_range,
        => |zri| elf.applyNodeTargetRelocs(ni, zri.ptr(elf).first_target_reloc),
        .zav_range_end => switch (elf.getNode(ni.parent(&elf.mf).unwrap().?)) {
            else => unreachable,
            inline .compile_unit_range,
            => |zri| elf.applyNodeTargetRelocs(ni, zri.ptr(elf).end_first_target_reloc),
        },
        inline .nav, .uav, .lazy_code, .lazy_const_data => |mi, tag| {
            const new_addr = elf.computeNodeVAddr(ni);
            const zav = mi.zav(elf);

            var symbol_it = zav.first_symbol;
            while (symbol_it != Symbol.Id.null) : ({
                symbol_it = symbol_it.index(elf).ptr(elf).next_sibling;
            }) symbol_it.flushMoved(elf, new_addr);

            elf.applyNodeRelocs(ni, .{
                .first_reloc = zav.first_reloc,
                .skip_nodes = switch (tag) {
                    else => comptime unreachable,
                    .nav => if (elf.dwarf.getFuncIfExists(mi.nav(elf))) |fi| .{
                        fi.ptr(&elf.dwarf).debug_info_ni,
                        fi.ptr(&elf.dwarf).debug_line_ni,
                    } else @splat(.none),
                    .uav, .lazy_code, .lazy_const_data => @splat(.none),
                },
            });
        },
        .debug_abbrev => elf.applyNodeTargetRelocs(ni, elf.debug_abbrev_first_target_reloc),
        .debug_addr => {
            elf.applyNodeTargetRelocs(ni, elf.debug_addr_first_target_reloc);
            for (elf.debug_addr_relocs.items) |ri| {
                const reloc = ri.ptr(elf);
                assert(reloc.node == ni);
                reloc.apply(elf);
            }
        },
        .eh_frame_cie, .eh_frame_footer => {},
        .eh_frame_fde => |fi| {
            const debug_fde = &DebugFunc.ptr(fi, elf).fde.eh_frame;
            elf.dwarf.applyNodeTargetRelocs(&elf.mf, ni, fi.ptr(&elf.dwarf).fde.eh_frame
                .first_target_reloc);
            elf.applyNodeTargetRelocs(ni, debug_fde.first_target_reloc);
            elf.applyNodeRelocs(ni, .{ .first_reloc = debug_fde.first_reloc });
        },
        .debug_frame_cie => elf.applyNodeTargetRelocs(ni, elf.debug_frame_cie_first_target_reloc),
        .debug_frame_fde => |fi| elf.applyNodeRelocs(ni, .{
            .first_reloc = DebugFunc.ptr(fi, elf).fde.debug_frame.first_reloc,
        }),
        .debug_info_header => elf.applyNodeRelocs(ni, .{
            .first_reloc = elf.debug_info_header_first_reloc,
        }),
        .debug_info_module => |mi| elf.dwarf.applyNodeTargetRelocs(&elf.mf, ni, mi.ptr(&elf.dwarf)
            .debug_info_first_target_reloc),
        .debug_info_module_header => {},
        .debug_info_qualified_type => |qti| elf.dwarf.applyNodeTargetRelocs(
            &elf.mf,
            ni,
            qti.ptr(&elf.dwarf).debug_info_first_target_reloc,
        ),
        .debug_info_const => |cpi| {
            const debug_const: *const DebugConst = .ptr(cpi, elf);
            elf.dwarf.applyNodeTargetRelocs(&elf.mf, ni, Dwarf.Const.ptr(cpi, &elf.dwarf)
                .debug_info_first_target_reloc);
            elf.applyNodeTargetRelocs(ni, debug_const.debug_info_first_target_reloc);
            elf.applyNodeRelocs(ni, .{ .first_reloc = debug_const.debug_info_first_reloc });
        },
        .debug_info_global => |gi| {
            const debug_global: *const DebugGlobal = .ptr(gi, elf);
            elf.dwarf.applyNodeTargetRelocs(&elf.mf, ni, gi.ptr(&elf.dwarf)
                .debug_info_first_target_reloc);
            elf.applyNodeTargetRelocs(ni, debug_global.debug_info_first_target_reloc);
            elf.applyNodeRelocs(ni, .{ .first_reloc = debug_global.debug_info_first_reloc });
        },
        .debug_info_func => |fi| {
            elf.dwarf.applyNodeTargetRelocs(&elf.mf, ni, fi.ptr(&elf.dwarf)
                .debug_info_first_target_reloc);
            elf.applyNodeRelocs(ni, .{
                .first_reloc = DebugFunc.ptr(fi, elf).debug_info_first_reloc,
                .skip_nodes = .{
                    if (elf.navs.getPtr(fi.nav(&elf.dwarf))) |zav| .wrap(zav.node(elf)) else .none,
                    fi.ptr(&elf.dwarf).debug_line_ni,
                },
            });
        },
        .debug_info_decl => |di| {
            elf.dwarf.applyNodeTargetRelocs(&elf.mf, ni, di.ptr(&elf.dwarf)
                .debug_info_first_target_reloc);
            elf.applyNodeRelocs(ni, .{ .first_reloc = DebugDecl.ptr(di, elf).debug_info_first_reloc });
        },
        .debug_info_footer => {},
        .debug_line_header => {
            elf.applyNodeTargetRelocs(ni, elf.debug_line_header_first_target_reloc);
            elf.applyNodeRelocs(ni, .{ .first_reloc = elf.debug_line_header_first_reloc });
        },
        .debug_line_func => |fi| elf.applyNodeRelocs(ni, .{
            .first_reloc = DebugFunc.ptr(fi, elf).debug_line_first_reloc,
            .skip_nodes = .{
                if (elf.navs.getPtr(fi.nav(&elf.dwarf))) |zav| .wrap(zav.node(elf)) else .none,
                fi.ptr(&elf.dwarf).debug_info_ni,
            },
        }),
        .debug_rnglists_header => elf.applyNodeTargetRelocs(ni, elf
            .debug_rnglists_header_first_target_reloc),
        .debug_rnglists_compile_unit => {
            for (elf.debug_rnglists_compile_unit_relocs.items) |ri| {
                const reloc = ri.ptr(elf);
                assert(reloc.node == ni);
                reloc.apply(elf);
            }
            elf.dwarf.applyNodeTargetRelocs(&elf.mf, ni, elf.dwarf
                .debug_rnglists.compile_unit_first_target_reloc);
        },
        .debug_rnglists_module => |mi| elf.dwarf.applyNodeTargetRelocs(&elf.mf, ni, mi.ptr(&elf.dwarf)
            .debug_rnglists_first_target_reloc),
        .debug_str_offsets => {
            elf.applyNodeTargetRelocs(ni, elf.debug_str_offsets_first_target_reloc);
            for (elf.debug_str_offsets_relocs.items) |ri| {
                const reloc = ri.ptr(elf);
                assert(reloc.node == ni);
                reloc.apply(elf);
            }
        },
    }
    try ni.childrenMoved(elf.base.comp.gpa, &elf.mf);
}

/// If any loadable segments have invalid virtual addresses, assigns them new valid addresses and
/// queues the necessary idle tasks (e.g. re-applying relocations targeting those segments).
///
/// This function must be called at the end of every link task in case the task invalidated segment
/// addresses (which can happen in response to any node movement/resize, or any section resize). It
/// cannot be called from `idle` as this function does not have the required idempotency guarantee
/// so calling it non-deterministically it would lead to unreproducible output files.
fn updateSegmentLoadAddresses(elf: *Elf) std.mem.Allocator.Error!void {
    if (elf.ehdrType() == .REL) return;

    const page_align = elf.targetPageAlign();

    switch (elf.phdrSlice()) {
        inline else => |phdr| {
            // Somewhere in the phdrs is a contiguous sequence of all "loadable" segments (segments
            // with a `type` of `PT_NULL` or `PT_LOAD`); find the start of that sequence. In theory
            // we could memoize this, but there's no real need since the number of phdrs is tiny.
            const load_phdrs_start = for (phdr, 0..) |*ph, phndx| {
                switch (elf.targetLoad(&ph.type)) {
                    .NULL, .LOAD => break phndx,
                    else => continue,
                }
            } else unreachable; // we always create loadable (`PT_NULL`/`PT_LOAD`) segments

            // Update these fields for each loadable segment:
            //
            // * `memsz`
            // * `type` (`PT_NULL` vs `PT_LOAD`)
            // * `align`
            // * `offset` (in theory this should happen in `updateElfOffset`, but this logic needs
            //             to track that value, so it's easier to just populate it here instead)
            //
            // ...and check if the current `vaddr` values for the loadable segments are valid (i.e.
            // compatible with the segments' file offsets and address ranges do not overlap).
            var vaddrs_valid: bool = true;
            var first_free_vaddr: u64 = elf.baseLoadableSegmentVAddr();
            const load_phdrs_end: usize = for (
                phdr[load_phdrs_start..],
                elf.phdrs[load_phdrs_start..],
                load_phdrs_start..,
            ) |*ph, segment_oni, phndx| {
                switch (elf.targetLoad(&ph.type)) {
                    .NULL, .LOAD => {},
                    else => break phndx, // reached end of loadable segments
                }
                const segment_ni = segment_oni.unwrap().?; // all loadable segments have nodes

                // We need to know the segment's file offset here anyway, so we may as well just
                // populate the phdr `offset` field now instead of in `flushElfOffset`.
                const ph_offset = elf.computeNodeElfOffset(segment_ni);
                elf.targetStore(&ph.offset, @intCast(ph_offset));

                // The alignment of the segment affects which virtual addresses are valid.
                const ph_align = segment_ni.alignment(&elf.mf).max(page_align);
                elf.targetStore(&ph.@"align", @intCast(ph_align.toByteUnits()));

                // The size of the segment in memory is equal to the size of the segment in the file
                // plus the size of any `SHT_NOBITS` section(s) at the end of the segment.
                const ph_memsz: u64 = memsz: {
                    _, const file_size: u64 = segment_ni.location(&elf.mf).resolve(&elf.mf);
                    if (segment_ni == elf.ni.data) {
                        break :memsz file_size + elf.shndx.bss.size(elf);
                    } else {
                        break :memsz file_size;
                    }
                };
                elf.targetStore(&ph.memsz, @intCast(ph_memsz));
                elf.targetStore(&ph.type, if (ph_memsz == 0) .NULL else .LOAD);

                // Check if the existing virtual address of the segment is valid.
                const ph_vaddr = elf.targetLoad(&ph.vaddr);
                assert(elf.targetLoad(&ph.paddr) == ph_vaddr);
                if (ph_vaddr < first_free_vaddr or
                    ph_offset % ph_align.toByteUnits() != ph_vaddr % ph_align.toByteUnits())
                {
                    @branchHint(.unlikely);
                    vaddrs_valid = false;
                }

                // The next segment's pages must not overlap our own.
                first_free_vaddr = page_align.forward(ph_vaddr + ph_memsz);
            } else phdr.len;

            // There should be no more loadable segments after the contiguous range.
            for (phdr[load_phdrs_end..]) |*ph| switch (elf.targetLoad(&ph.type)) {
                .NULL, .LOAD => unreachable, // non-contiguous loadable segment
                else => {},
            };

            if (vaddrs_valid) {
                @branchHint(.likely);
                return;
            }

            // It's time to actually allocate virtual addresses for all segments. Our current
            // strategy for this preserves the order of segments in memory, but this isn't a hard
            // requirement in general.
            //
            // However, a warning! If this logic *is* ever changed to re-order segments, it may need
            // to abide by target-specific restrictions. For instance, on SPARC, because the GOT is
            // usually accessed with the unsigned relocations `R_SPARC_PC{10,22}`, it is effectively
            // a requirement for all code to have a lower virtual address than the GOT, which means
            // that the "text" segment must be ordered before the "data" segment on that target.

            const gpa = elf.base.comp.gpa;

            // If we determine that a segment's virtual address needs to move, then it's a good idea
            // to space it out a bit from the surrounding segments, making it less likely that more
            // segment moves are necessary in the future (because every segment movement invalidates
            // a lot of idle work). We do that by multiplying each segment's size by this multiplier
            // and treating that amount of space as "reserved" for the segment to grow into.
            //
            // TODO: we might want to decrease this multiplier, or even omit it entirely, in cases
            // where the virtual address space is constrained; for instance, 32-bit targets, or
            // targets where short PC-relative relocations between segments are common.
            const reserve_size_multiplier = 4;

            first_free_vaddr = elf.baseLoadableSegmentVAddr();
            var preferred_vaddr = first_free_vaddr;

            for (load_phdrs_start..load_phdrs_end) |phndx| {
                const ph_align: Alignment = .fromByteUnits(elf.targetLoad(&phdr[phndx].@"align"));
                assert(ph_align.compare(.gte, page_align));
                const ph_offset = elf.targetLoad(&phdr[phndx].offset);
                const ph_memsz = elf.targetLoad(&phdr[phndx].memsz);

                // If the existing address is valid, then don't do anything.
                const ph_vaddr: u64 = elf.targetLoad(&phdr[phndx].vaddr);
                if (ph_vaddr >= first_free_vaddr and
                    ph_vaddr % ph_align.toByteUnits() == ph_offset % ph_align.toByteUnits())
                {
                    // The current virtual address is already valid, so just stay put. Perhaps the
                    // next segment will have to move, but the only alternative was *us* moving!
                    first_free_vaddr = page_align.forward(ph_vaddr + ph_memsz);
                    preferred_vaddr = page_align.forward(ph_vaddr + ph_memsz * reserve_size_multiplier);
                    continue;
                }

                // Otherwise, put ourselves at a new address just after the previous segment.
                const new_vaddr = ph_align.forward(preferred_vaddr) + ph_offset % ph_align.toByteUnits();
                assert(new_vaddr != ph_vaddr); // `ph_vaddr` was not valid

                elf.targetStore(&phdr[phndx].vaddr, @intCast(new_vaddr));
                elf.targetStore(&phdr[phndx].paddr, @intCast(new_vaddr));
                const segment_ni = elf.phdrs[phndx].unwrap().?;
                try segment_ni.childrenMoved(gpa, &elf.mf);
                if (segment_ni == elf.ni.data) elf.bss_moved = true;

                first_free_vaddr = page_align.forward(new_vaddr + ph_memsz);
                preferred_vaddr = page_align.forward(new_vaddr + ph_memsz * reserve_size_multiplier);
            }
        },
    }
}

fn flushResized(elf: *Elf, ni: MappedFile.Node.Index) std.mem.Allocator.Error!void {
    const trace = tracy.trace(@src());
    defer trace.end();
    trace.addTextFmt("{f}", .{Node.fmtDebug(ni, elf)});

    const offset, const size = ni.location(&elf.mf).resolve(&elf.mf);
    switch (elf.getNode(ni)) {
        .deleted => unreachable,
        .archive, .archive_header => {},
        .archive_input_member => unreachable,
        .archive_elf_member_header => unreachable,
        .elf => if (elf.archive) |*archive| {
            const member_ar_hdr: *std.elf.ar_hdr = @ptrCast(
                archive.elf_member_header_ni.slice(&elf.mf),
            );
            if (std.mem.print(&member_ar_hdr.ar_size, "{d}", .{size})) |size_str| {
                @memset(member_ar_hdr.ar_size[size_str.len..], ' ');
                archive.elf_member_too_big = false;
            } else |err| switch (err) {
                error.NoSpaceLeft => archive.elf_member_too_big = true,
            }
        },
        .ehdr => unreachable,
        .shdr => {},
        .segment => |phndx| switch (elf.phdrSlice()) {
            inline else => |phdr, class| {
                assert(elf.phdrs[phndx].unwrap() == ni);
                const ph = &phdr[phndx];
                switch (elf.targetLoad(&ph.type)) {
                    else => unreachable,
                    .NULL, .LOAD => {
                        elf.targetStore(&ph.filesz, @intCast(size));
                        if (ni == elf.ni.data) elf.bss_moved = true;
                    },
                    .DYNAMIC, .INTERP, .PHDR, .GNU_EH_FRAME, .GNU_RELRO => {
                        elf.targetStore(&ph.filesz, @intCast(size));
                        elf.targetStore(&ph.memsz, @intCast(size));
                    },
                    .TLS => {
                        // We must fetch this value before modifying our `filesz`.
                        const old_tbss_offset = elf.tbssOffset();
                        elf.targetStore(&ph.filesz, @intCast(size));
                        const new_tbss_offset = elf.tbssOffset();

                        // Our memsz must include the `.tbss` section. After adding that in, we will
                        // realign to the TLS segment alignment. This is not strictly required, but
                        // the TLS runtime will pad the module's TLS block to the segment alignment
                        // anyway, so it's simpler for us to just make the memsz aligned so that our
                        // memsz matches the size of the module's TLS block.
                        const tls_align: Alignment = .fromByteUnits(elf.targetLoad(&ph.@"align"));
                        elf.targetStore(&ph.memsz, @intCast(
                            tls_align.forward(size + elf.shndx.tbss.size(elf)),
                        ));

                        // `.tbss` section goes at the end of this segment. Update its offset:
                        const tls_offset = elf.targetLoad(&ph.offset);
                        const tbss_shdr = @field(elf.shdrPtr(elf.shndx.tbss), @tagName(class));
                        elf.targetStore(&tbss_shdr.offset, @intCast(tls_offset + size));
                        // and its address:
                        const tls_vaddr = elf.targetLoad(&ph.vaddr);
                        elf.targetStore(&tbss_shdr.addr, @intCast(tls_vaddr + size));

                        // and update the values of symbols in that section:
                        var symbol_it = elf.shndx.tbss.ptr(elf).first_symbol;
                        while (symbol_it != Symbol.Id.null) : ({
                            symbol_it = symbol_it.index(elf).ptr(elf).next_sibling;
                        }) symbol_it.flushMoved(
                            elf,
                            symbol_it.value(elf) - old_tbss_offset + new_tbss_offset,
                        );

                        // and apply relocations targeting that section:
                        var target_reloc_it =
                            elf.section_first_target_reloc.get(elf.shndx.tbss) orelse .none;
                        while (target_reloc_it != .none) {
                            const target_reloc = target_reloc_it.ptr(elf);
                            assert(target_reloc.target_payload.section == elf.shndx.tbss);
                            target_reloc.apply(elf);
                            target_reloc_it = target_reloc.next;
                        }

                        // TPOFF relocations care about the size of the TLS segment. Re-apply
                        // those, and also update any GOT entries from GOTTPOFF relocations.
                        for (elf.tls_size_relocs.keys()) |reloc| {
                            reloc.ptr(elf).apply(elf);
                        }
                        for (elf.got.keys(), 0..) |got_key, got_index| switch (got_key) {
                            .reserved, .symbol, .section, .tlsgd0, .tlsgd1 => {
                                @branchHint(.likely);
                                continue;
                            },
                            .tpoff => elf.updateGotEntry(got_index),
                        };
                        try ni.childrenMoved(elf.base.comp.gpa, &elf.mf);
                    },
                }
            },
        },
        .well_known_section => |shndx| switch (elf.shdrPtr(shndx)) {
            inline else => |shdr| {
                switch (elf.targetLoad(&shdr.type)) {
                    else => unreachable,
                    .NULL => if (size > 0) elf.targetStore(&shdr.type, .PROGBITS),
                    .PROGBITS => if (size == 0) elf.targetStore(&shdr.type, .NULL),
                    .X86_64_UNWIND => {},
                }
                elf.targetStore(&shdr.size, @intCast(size));
            },
        },
        .custom_section, .input_section => {},
        .merge_section => |msi| switch (elf.getNode(ni.parent(&elf.mf).unwrap().?)) {
            else => unreachable,
            .well_known_section => {},
            .custom_section => |shndx| switch (ni.next(&elf.mf)) {
                _ => {},
                .none => shndx.setSize(elf, offset + msi.ptr(elf).free_list.items[0]),
            },
        },
        .compile_unit_range, .zav_range_end => {},
        .nav, .uav, .lazy_code, .lazy_const_data => {},
        .debug_abbrev => elf.shndx.debug_abbrev.setSize(elf, offset + elf.dwarf.debug_abbrev.size()),
        .debug_addr => {
            const unit_length = elf.dwarf.debug_addr.size(&elf.dwarf);
            elf.dwarf.updateUnitLength(elf.dwarf.debug_addr.ni.unwrap().?.slice(&elf.mf), unit_length);
            elf.shndx.debug_addr.setSize(elf, offset + unit_length);
        },
        .eh_frame_cie,
        .eh_frame_fde,
        .eh_frame_footer,
        .debug_frame_cie,
        .debug_frame_fde,
        .debug_info_header,
        .debug_info_module,
        .debug_info_module_header,
        .debug_info_qualified_type,
        .debug_info_const,
        .debug_info_global,
        .debug_info_func,
        .debug_info_decl,
        .debug_info_footer,
        .debug_line_header,
        .debug_line_func,
        .debug_rnglists_header,
        .debug_rnglists_compile_unit,
        .debug_rnglists_module,
        => {},
        .debug_str_offsets => {
            const unit_length = elf.dwarf.debug_str_offsets.size(&elf.dwarf);
            elf.dwarf.updateUnitLength(
                elf.dwarf.debug_str_offsets.ni.unwrap().?.slice(&elf.mf),
                unit_length,
            );
            elf.shndx.debug_str_offsets.setSize(elf, offset + unit_length);
        },
    }
}

fn flushPadding(elf: *Elf, ni: MappedFile.Node.Index) link.Error!void {
    const trace = tracy.trace(@src());
    defer trace.end();
    trace.addTextFmt("{f}", .{Node.fmtDebug(ni, elf)});

    const node = elf.getNode(ni);
    switch (node) {
        .deleted => unreachable,
        .archive => {},
        .archive_header => {
            const archive = &elf.archive.?;

            // Because we can't just throw padding bytes in the middle of an archive file, we need
            // the member name string table (the "//" member) to absorb all the padding bytes
            // between it (in the `.archive_header` node) and the first actual member.
            const next_member_ni = ni.next(&elf.mf).unwrap() orelse {
                // I guess there are no link inputs yet? But there will be eventually!
                return;
            };
            const next_member_offset: u64, _ = next_member_ni.location(&elf.mf).resolve(&elf.mf);
            const strtab_member_offset = std.elf.ARMAG.len + @sizeOf(std.elf.ar_hdr);
            assert(Alignment.@"2".check(next_member_offset));
            assert(Alignment.@"2".check(strtab_member_offset));
            const strtab_size = next_member_offset - strtab_member_offset;

            const member_ar_hdr: *std.elf.ar_hdr = @ptrCast(
                archive.header_ni.slice(&elf.mf)[std.elf.ARMAG.len..][0..@sizeOf(std.elf.ar_hdr)],
            );
            if (std.mem.print(&member_ar_hdr.ar_size, "{d}", .{strtab_size})) |size_str| {
                @memset(member_ar_hdr.ar_size[size_str.len..], ' ');
                archive.strtab_member_too_big = false;
            } else |err| switch (err) {
                error.NoSpaceLeft => archive.strtab_member_too_big = true,
            }
        },
        .archive_input_member,
        .archive_elf_member_header,
        .elf,
        .ehdr,
        .shdr,
        .segment,
        .well_known_section,
        .custom_section,
        .merge_section,
        .input_section,
        .compile_unit_range,
        .zav_range_end,
        .nav,
        .uav,
        .lazy_code,
        .lazy_const_data,
        .debug_abbrev,
        .debug_addr,
        => {},
        .eh_frame_cie,
        .eh_frame_fde,
        .debug_frame_cie,
        .debug_frame_fde,
        => elf.dwarf.updateUnitLength(ni.slice(&elf.mf), unit_length: {
            const shndx, const frame_format: Dwarf.Frame.Format = switch (node) {
                else => unreachable,
                .eh_frame_cie, .eh_frame_fde => .{ elf.shndx.eh_frame, .eh_frame },
                .debug_frame_cie, .debug_frame_fde => .{ elf.shndx.debug_frame, .debug_frame },
            };
            const offset, _ = ni.location(&elf.mf).resolve(&elf.mf);
            const size = switch (node) {
                else => unreachable,
                .eh_frame_cie => elf.dwarf.frame.eh_cie_size,
                .debug_frame_cie => elf.dwarf.frame.debug_cie_size,
                .eh_frame_fde, .debug_frame_fde => |fi| fi.ptr(&elf.dwarf).fde_size,
            };
            const end_offset = offset + size;
            if (ni.next(&elf.mf).unwrap()) |next_sibling_ni| {
                const section_file_loc = shndx.node(elf).fileLocation(&elf.mf, false);
                const section_padding = elf.mf.memory_map
                    .memory[@intCast(section_file_loc.offset)..][0..@intCast(section_file_loc.size)];
                switch (next_sibling_ni.position(&elf.mf)) {
                    .header => unreachable,
                    .footer => {
                        assert(elf.getNode(next_sibling_ni) == .eh_frame_footer);
                        const footer = section_padding[@intCast(end_offset)..][0..4];
                        std.mem.writeInt(u32, footer, 0, elf.targetEndian());
                        shndx.setSize(elf, end_offset + footer.len);
                    },
                    .floating => {
                        const next_offset, _ = next_sibling_ni.location(&elf.mf).resolve(&elf.mf);
                        var padding_fw: Io.Writer =
                            .fixed(section_padding[@intCast(end_offset)..@intCast(next_offset)]);
                        const first_ri = elf.relocs.items.len;
                        defer assert(first_ri == elf.relocs.items.len);
                        elf.dwarf.genCie(&padding_fw, null, frame_format) catch |err| switch (err) {
                            error.WriteFailed => {
                                Dwarf.genFramePadding(padding_fw.buffer);
                                break :unit_length next_offset - offset;
                            },
                        };
                        elf.dwarf.updateUnitLength(padding_fw.buffer, padding_fw.buffer.len);
                    },
                }
            } else shndx.setSize(elf, end_offset);
            break :unit_length size;
        }),
        .eh_frame_footer => {},
        .debug_info_header,
        .debug_info_module,
        .debug_info_module_header,
        .debug_info_qualified_type,
        .debug_info_const,
        .debug_info_global,
        .debug_info_func,
        .debug_info_decl,
        => {
            const shndx = elf.shndx.debug_info;
            const section_ni = shndx.node(elf);
            var cur_ni = ni;
            var end_offset: u64 = node: switch (node) {
                else => unreachable,
                .debug_info_header => elf.dwarf.debug_info.header_size,
                .debug_info_module => {
                    cur_ni = cur_ni.last(&elf.mf).unwrap().?;
                    assert(elf.getNode(cur_ni) == .debug_info_footer);
                    cur_ni = cur_ni.prev(&elf.mf).unwrap().?;
                    assert(cur_ni.position(&elf.mf) != .footer);
                    continue :node elf.getNode(cur_ni);
                },
                .debug_info_module_header => |mi| mi.ptr(&elf.dwarf).debug_info_header_size,
                .debug_info_qualified_type => |qti| qti.ptr(&elf.dwarf).debug_info_size,
                .debug_info_const => |cpi| Dwarf.Const.ptr(cpi, &elf.dwarf).debug_info_size,
                inline .debug_info_global,
                .debug_info_func,
                .debug_info_decl,
                => |i| i.ptr(&elf.dwarf).debug_info_size,
            };
            var parent_file_offset = cur_ni.fileLocation(&elf.mf, false).offset;
            while (cur_ni != section_ni) {
                const parent_ni = cur_ni.parent(&elf.mf).unwrap().?;
                const offset, _ = cur_ni.location(&elf.mf).resolve(&elf.mf);
                parent_file_offset -= offset;
                end_offset += offset;

                const next_sibling_ni = cur_ni.next(&elf.mf).unwrap().?;
                switch (next_sibling_ni.position(&elf.mf)) {
                    .header => unreachable,
                    .footer => {
                        std.leb.writeUnsignedExtended(
                            elf.mf.memory_map.memory[@intCast(parent_file_offset + end_offset)..][0..1],
                            @backingInt(Dwarf.AbbrevCode.null),
                        );
                        end_offset += 1;
                        cur_ni = parent_ni;
                    },
                    .floating => {
                        const next_offset, _ = next_sibling_ni.location(&elf.mf).resolve(&elf.mf);
                        try elf.dwarf.genDebugInfoPadding(
                            &elf.mf,
                            parent_file_offset + end_offset,
                            next_offset - end_offset,
                        );
                        break;
                    },
                }
            } else {
                const header_ni = elf.dwarf.debug_info.header_ni.unwrap().?;
                const header_offset, const header_size = header_ni.location(&elf.mf).resolve(&elf.mf);
                if (header_size > 0)
                    elf.dwarf.updateUnitLength(header_ni.slice(&elf.mf), end_offset - header_offset);
                shndx.setSize(elf, end_offset);
            }
        },
        .debug_info_footer => {},
        .debug_line_header, .debug_line_func => {
            const shndx = elf.shndx.debug_line;
            const offset, _ = ni.location(&elf.mf).resolve(&elf.mf);
            const end_offset = offset + switch (node) {
                else => unreachable,
                .debug_line_header => elf.dwarf.debug_line.header_size,
                .debug_line_func => |fi| fi.ptr(&elf.dwarf).debug_line_size,
            };
            if (ni.next(&elf.mf).unwrap()) |next_sibling_ni| {
                const next_offset, _ = next_sibling_ni.location(&elf.mf).resolve(&elf.mf);
                try elf.dwarf.genDebugLinePadding(
                    &elf.mf,
                    shndx.node(elf).fileLocation(&elf.mf, false).offset + end_offset,
                    next_offset - end_offset,
                );
            } else {
                const header_ni = elf.dwarf.debug_line.header_ni.unwrap().?;
                const header_offset, const header_size = header_ni.location(&elf.mf).resolve(&elf.mf);
                if (header_size > 0)
                    elf.dwarf.updateUnitLength(header_ni.slice(&elf.mf), end_offset - header_offset);
                shndx.setSize(elf, end_offset);
            }
        },
        .debug_rnglists_header, .debug_rnglists_compile_unit, .debug_rnglists_module => {
            const shndx = elf.shndx.debug_rnglists;
            const offset, _ = ni.location(&elf.mf).resolve(&elf.mf);
            const end_offset = offset + switch (node) {
                else => unreachable,
                .debug_rnglists_header => elf.dwarf.debug_rnglists.header_size,
                .debug_rnglists_compile_unit => elf.dwarf.debug_rnglists.compileUnitSize(),
                .debug_rnglists_module => |mi| Dwarf.Rnglists.moduleSize(&elf.dwarf, mi),
            };
            if (ni.next(&elf.mf).unwrap()) |next_sibling_ni| {
                const next_offset, _ = next_sibling_ni.location(&elf.mf).resolve(&elf.mf);
                try elf.dwarf.genDebugRnglistsPadding(
                    &elf.mf,
                    shndx.node(elf).fileLocation(&elf.mf, false).offset + end_offset,
                    next_offset - end_offset,
                );
            } else {
                const header_ni = elf.dwarf.debug_rnglists.header_ni.unwrap().?;
                const header_offset, const header_size = header_ni.location(&elf.mf).resolve(&elf.mf);
                if (header_size > 0)
                    elf.dwarf.updateUnitLength(header_ni.slice(&elf.mf), end_offset - header_offset);
                shndx.setSize(elf, end_offset);
            }
        },
        .debug_str_offsets => {},
    }
}

/// If `gsi` does not have a PLT entry, adds one and returns `true`. If `gsi` already has a PLT
/// entry, does nothing and returns `false`.
///
/// Asserts that `gsi` owns a `.dynsym` entry.
fn ensurePltEntry(elf: *Elf, gsi: Symbol.Global.Index) Error!bool {
    const target_endian = elf.targetEndian();

    const maybe_dead_plt_entry: ?PltEntry = dead_plt_entry: {
        const old_plt_entry: PltEntry =
            @fromBackingInt(@intCast(elf.plt.getIndex(gsi) orelse break :dead_plt_entry null));
        if (!old_plt_entry.isDead(elf)) return false;
        break :dead_plt_entry old_plt_entry;
    };

    const plt = elf.targetPltInfo();

    const gpa = elf.base.comp.gpa;
    try elf.shndx.rela_plt.relaEnsureAdditionalCapacity(elf, 1);
    try elf.plt.ensureUnusedCapacity(gpa, 1);
    try elf.shndx.plt.node(elf).ensureMinimumSize(
        gpa,
        &elf.mf,
        plt.entry_size * (plt.header_entries + elf.plt.count() + 1),
    );
    if (plt.got_plt) |got_plt| try elf.shndx.got_plt.node(elf).ensureMinimumSize(
        gpa,
        &elf.mf,
        elf.targetPtrSize() * (got_plt.header_entries + elf.plt.count() + 1),
    );
    if (plt.plt_sec) |plt_sec| try elf.shndx.plt_sec.node(elf).ensureMinimumSize(
        gpa,
        &elf.mf,
        plt_sec.entry_size * (elf.plt.count() + 1),
    );

    // We use the existing free-list tracking of the `.rela.plt` section to also behave as a
    // free-list for the PLT itself---see `pltEntryIsDead` for details.
    const plt_entry: PltEntry = .fromRela(elf.shndx.rela_plt.relaAddOneAssumeCapacity(elf, .{
        .type = .jumpSlot(elf),
        .offset = 0, // populated later
        .raw_sym_index = gsi.ownedDynsymIndex(elf).?,
        .addend = 0,
    }));

    // On architectures without `.got.plt` (e.g. SPARC) these values actually refer to `.plt`.
    const got_plt_section: Section.Index, const got_plt_offset: u64 = if (plt.got_plt) |got_plt| .{
        elf.shndx.got_plt,
        elf.targetPtrSize() * (got_plt.header_entries + @backingInt(plt_entry)),
    } else .{
        elf.shndx.plt,
        plt.entry_size * (plt.header_entries + @backingInt(plt_entry)),
    };

    // Now that we know the index, we can set the relocation's offset.
    elf.shndx.rela_plt.relaSetOffset(elf, plt_entry.rela(), got_plt_section.vaddr(elf) + got_plt_offset);

    if (@backingInt(plt_entry) < elf.plt.count()) {
        // We reused a free entry, so we're already done! However, if this global has a dead PLT
        // entry, then `gsi` is already a key in `elf.plt`, so we'll need to swap it out for some
        // other dead key.
        if (maybe_dead_plt_entry) |dead_plt_entry| {
            elf.plt.setKey(@backingInt(dead_plt_entry), plt_entry.symbol(elf));
        }
        elf.plt.setKey(@backingInt(plt_entry), gsi);
        return true;
    }

    assert(maybe_dead_plt_entry == null); // if there were a dead entry we would have reused it

    // We added a new entry, so we now need to extend the PLT sections.
    assert(@backingInt(plt_entry) == elf.plt.count());
    elf.plt.putAssumeCapacityNoClobber(gsi, {});

    switch (elf.ehdrMachine()) {
        .AARCH64, .PPC64, .RISCV => |machine| @panic(@tagName(machine)),
        .X86_64 => {
            const plt_ni = elf.shndx.plt.node(elf);
            const plt_addr = plt_addr: switch (elf.shdrPtr(elf.shndx.plt)) {
                inline else => |shdr| {
                    const old_size = 16 * (1 + @backingInt(plt_entry));
                    assert(elf.targetLoad(&shdr.size) == old_size);
                    elf.targetStore(&shdr.size, old_size + 16);
                    const plt_slice = plt_ni.slice(&elf.mf)[old_size..][0..16];
                    @memcpy(plt_slice, &[16]u8{
                        0xf3, 0x0f, 0x1e, 0xfa, // endbr64
                        0x68, 0x00, 0x00, 0x00, 0x00, // push $0x0
                        0xe9, 0x00, 0x00, 0x00, 0x00, // jmp 0
                        0x66, 0x90, // xchg %ax,%ax
                    });
                    std.mem.writeInt(u32, plt_slice[5..][0..4], @backingInt(plt_entry), target_endian);
                    std.mem.writeInt(
                        i32,
                        plt_slice[10..][0..4],
                        -@as(i32, @intCast(old_size + 14)),
                        target_endian,
                    );
                    break :plt_addr elf.targetLoad(&shdr.addr) + old_size;
                },
            };

            const got_plt_ni = elf.shndx.got_plt.node(elf);
            switch (elf.shdrPtr(elf.shndx.got_plt)) {
                inline else => |shdr, class| {
                    assert(elf.targetLoad(&shdr.size) == got_plt_offset);
                    elf.targetStore(&shdr.size, @intCast(got_plt_offset + @sizeOf(class.ElfN().Addr)));
                    std.mem.writeInt(
                        class.ElfN().Addr,
                        got_plt_ni.slice(&elf.mf)[@intCast(got_plt_offset)..][0..@sizeOf(class.ElfN().Addr)],
                        @intCast(plt_addr),
                        target_endian,
                    );
                },
            }

            const plt_sec_ni = elf.shndx.plt_sec.node(elf);
            switch (elf.shdrPtr(elf.shndx.plt_sec)) {
                inline else => |shdr| {
                    const old_size = 16 * @backingInt(plt_entry);
                    elf.targetStore(&shdr.size, old_size + 16);
                    const plt_sec_slice = plt_sec_ni.slice(&elf.mf)[old_size..][0..16];
                    @memcpy(plt_sec_slice, &[16]u8{
                        0xf3, 0x0f, 0x1e, 0xfa, // endbr64
                        0xff, 0x25, 0x00, 0x00, 0x00, 0x00, // jmp *0x0(%rip)
                        0x66, 0x0f, 0x1f, 0x44, 0x00, 0x00, // nopw 0x0(%rax,%rax,1)
                    });
                    std.mem.writeInt(
                        i32,
                        plt_sec_slice[6..][0..4],
                        @intCast(@as(i64, @bitCast(
                            (got_plt_section.vaddr(elf) + got_plt_offset) -% (elf.targetLoad(&shdr.addr) + old_size + 10),
                        ))),
                        target_endian,
                    );
                },
            }
        },
        .LOONGARCH => {
            // add a .PLT entry, writing the template
            const plt_ni = elf.shndx.plt.node(elf);
            const plt_addr, const plt_slice = plt_entry: switch (elf.shdrPtr(elf.shndx.plt)) {
                inline else => |shdr| {
                    const old_size = 16 * (1 + @backingInt(plt_entry));
                    assert(elf.targetLoad(&shdr.size) == old_size);
                    elf.targetStore(&shdr.size, old_size + 16);
                    const plt_slice = plt_ni.slice(&elf.mf)[old_size..][0..16];
                    @memcpy(plt_slice, source: switch (elf.identClass()) {
                        .NONE, _ => unreachable,
                        inline .@"32", .@"64" => |elf_class| {
                            const ld_byte = if (elf_class == .@"64") 0xc0 else 0x80;
                            break :source &[16]u8{
                                0x1a, 0x00, 0x00, 0x0f, //    pcalau12i $t3, %pc_hi20(func@.got.plt)
                                0x28, ld_byte, 0x01, 0xef, // ld.w/d    $t3, $t3, %lo12(func@.got.plt)
                                0x4c, 0x00, 0x01, 0xed, //    jirl      $t1, $t3, 0
                                0x00, 0x2a, 0x00, 0x00, //    break
                            };
                        },
                    });
                    break :plt_entry .{ elf.targetLoad(&shdr.addr) + old_size, plt_slice };
                },
            };

            // add a .GOT.PLT entry, writing the address of the corresponding .PLT entry
            const got_plt_ni = elf.shndx.got_plt.node(elf);
            switch (elf.shdrPtr(elf.shndx.got_plt)) {
                inline else => |shdr, class| {
                    assert(elf.targetLoad(&shdr.size) == got_plt_offset);
                    elf.targetStore(&shdr.size, @intCast(got_plt_offset + @sizeOf(class.ElfN().Addr)));
                    std.mem.writeInt(
                        class.ElfN().Addr,
                        got_plt_ni.slice(&elf.mf)[@intCast(got_plt_offset)..][0..@sizeOf(class.ElfN().Addr)],
                        @intCast(plt_addr),
                        target_endian,
                    );
                },
            }

            // relocate the PLT entry to point to the .GOT.PLT entry
            const got_plt_abs = got_plt_section.vaddr(elf) + got_plt_offset;
            const inst0: *align(1) link.loongarch.J20 = @ptrCast(plt_slice[0..4]);
            const inst1: *align(1) link.loongarch.K12 = @ptrCast(plt_slice[4..8]);
            elf.targetStore(inst0, .{
                .b0_4 = elf.targetLoad(inst0).b0_4,
                .j20 = link.loongarch.pcalaHi20(got_plt_abs, plt_addr),
                .b25_31 = elf.targetLoad(inst0).b25_31,
            });
            elf.targetStore(inst1, .{
                .b0_9 = elf.targetLoad(inst1).b0_9,
                .k12 = @truncate(got_plt_abs),
                .b22_31 = elf.targetLoad(inst1).b22_31,
            });
        },
        .SPARCV9 => {
            // add a .PLT entry, writing the template
            const plt_ni = elf.shndx.plt.node(elf);
            switch (elf.shdrPtr(elf.shndx.plt)) {
                inline else => |shdr| {
                    assert(elf.targetLoad(&shdr.size) == got_plt_offset);
                    elf.targetStore(&shdr.size, @intCast(got_plt_offset + 32));
                    const Inst = bitpack union(u32) {
                        raw: u32,
                        imm22: bitpack struct { imm: u22, op: u10 },
                        disp19: bitpack struct { disp: u19, op: u13 },
                    };
                    const plt_slice: []Inst = @ptrCast(@alignCast(plt_ni.slice(&elf.mf)[@intCast(got_plt_offset)..][0..32]));
                    @memcpy(plt_slice, &[8]Inst{
                        // sethi (. - .plt[0]), %g1
                        .{ .imm22 = .{ .imm = @truncate(got_plt_offset), .op = 0b0000001100 } },
                        // ba,a %xcc, .plt[1]
                        .{ .disp19 = .{ .disp = @truncate((32 -% (got_plt_offset + 4)) >> 2), .op = 0b0011000001101 } },
                        // nop
                        .{ .raw = 0x0100_0000 },
                        // nop
                        .{ .raw = 0x0100_0000 },
                        // nop
                        .{ .raw = 0x0100_0000 },
                        // nop
                        .{ .raw = 0x0100_0000 },
                        // nop
                        .{ .raw = 0x0100_0000 },
                        // nop
                        .{ .raw = 0x0100_0000 },
                    });
                    if (elf.targetEndian() != std.lang.Endian.native) {
                        std.mem.byteSwapAllElements(Inst, plt_slice);
                    }
                },
            }
        },
    }

    return true;
}
fn flushMovedPltSection(elf: *Elf, which: enum { plt, plt_sec, got_plt }, old_addr: u64, addr: u64) void {
    const target_endian = elf.targetEndian();

    const update_plt_relocs: bool = switch (which) {
        .plt => elf.targetPltInfo().plt_sec == null,
        .plt_sec => true,
        .got_plt => false,
    };
    if (update_plt_relocs) {
        for (elf.plt.keys()) |gsi| {
            const sym_id = gsi.id();
            if (gsi.dynsymIndex(elf) != null and
                !gsi.defined(elf) and
                sym_id.value(elf) != 0)
            {
                // Non-zero value on an undefined symbol in the PLT means we are treating the PLT
                // entry as canonical, so we need to update the symbol's address (this call will
                // re-apply relocations for us).
                sym_id.flushMoved(elf, sym_id.value(elf) - old_addr + addr);
            } else {
                // Just re-apply the PLT relocations. If a symbol is in the PLT then probably most
                // of its relocations are PLT relocations, so we don't bother specifically tracking
                // PLT relocations---instead just re-apply all relocations targeting this symbol.
                sym_id.applyTargetRelocs(elf);
            }
        }
    }

    switch (elf.ehdrMachine()) {
        .AARCH64, .PPC64, .RISCV => |machine| @panic(@tagName(machine)),
        .X86_64 => {
            switch (which) {
                .plt => return,
                .plt_sec => {
                    // We need to update all of the references from `.plt.sec` to `.got.plt`.
                    // However, if there's also a flush pending for `.got.plt`, don't bother doing
                    // this now, because we'll do it when `.got.plt` is flushed anyway.
                    if (elf.shndx.got_plt.node(elf).hasMoved(&elf.mf)) {
                        return;
                    }
                    // Exit this `switch` to update those references.
                },
                .got_plt => {
                    // Update the offsets of the relocation entries in `.rela.plt`.
                    const rela_plt_shndx = elf.shndx.rela_plt;
                    for (0..elf.plt.count()) |plt_index| {
                        const plt_entry: PltEntry = @fromBackingInt(@intCast(plt_index));
                        if (plt_entry.isDead(elf)) continue;
                        rela_plt_shndx.relaAdjustOffset(elf, plt_entry.rela(), old_addr, addr);
                    }
                    // We also need to update all of the references from `.plt.sec` to `.got.plt`.
                    // However, if there's also a flush pending for `.plt.sec`, don't bother doing
                    // this now, because we'll do it when `.plt.sec` is flushed anyway.
                    if (elf.shndx.plt_sec.node(elf).hasMoved(&elf.mf)) {
                        return;
                    }
                    // Exit this `switch` to update those references.
                },
            }
            // We are updating the references from `.plt.sec` to `.got.plt`.
            const got_plt_addr = elf.shndx.got_plt.vaddr(elf);
            const plt_sec_addr = elf.shndx.plt_sec.vaddr(elf);
            const plt_sec_slice = elf.shndx.plt_sec.node(elf).slice(&elf.mf);
            switch (elf.identClass()) {
                .NONE, _ => unreachable,
                inline else => |class| {
                    const Addr = class.ElfN().Addr;
                    for (0..elf.plt.count()) |plt_index| {
                        const plt_sec_offset = 16 * plt_index;
                        const got_plt_offset = @sizeOf(Addr) * (3 + plt_index);
                        std.mem.writeInt(
                            i32,
                            plt_sec_slice[plt_sec_offset + 6 ..][0..4],
                            @intCast(@as(i64, @bitCast(
                                (got_plt_addr + got_plt_offset) -% (plt_sec_addr + plt_sec_offset + 10),
                            ))),
                            target_endian,
                        );
                    }
                },
            }
        },
        .LOONGARCH => {
            switch (which) {
                .plt => {
                    // We need to update all of the references from `.plt` to `.got.plt`. However,
                    // if there's also a flush pending for `.got.plt`, don't bother doing this now,
                    // because we'll do it when `.got.plt` is flushed anyway.
                    if (elf.shndx.got_plt.node(elf).hasMoved(&elf.mf)) {
                        return;
                    }
                    // Exit this `switch` to update those references.
                },
                .plt_sec => unreachable,
                .got_plt => {
                    // Update the offsets of the relocation entries in `.rela.plt`.
                    const rela_plt_shndx = elf.shndx.rela_plt;
                    for (0..elf.plt.count()) |plt_index| {
                        const plt_entry: PltEntry = @fromBackingInt(@intCast(plt_index));
                        if (plt_entry.isDead(elf)) continue;
                        rela_plt_shndx.relaAdjustOffset(elf, plt_entry.rela(), old_addr, addr);
                    }
                    // We also need to update all of the references from `.plt` to `.got.plt`.
                    // However, if there's also a flush pending for `.plt`, don't bother doing
                    // this now, because we'll do it when `.plt` is flushed anyway.
                    if (elf.shndx.plt.node(elf).hasMoved(&elf.mf)) {
                        return;
                    }
                    // Exit this `switch` to update those references.
                },
            }
            // We are updating the references from `.plt` to `.got.plt`.
            const got_plt_addr = elf.shndx.got_plt.vaddr(elf);
            const plt_addr = elf.shndx.plt.vaddr(elf);
            const plt_slice = elf.shndx.plt.node(elf).slice(&elf.mf);
            switch (elf.identClass()) {
                .NONE, _ => unreachable,
                inline else => |class| {
                    const Addr = class.ElfN().Addr;
                    for (0..elf.plt.count()) |plt_index| {
                        const plt_offset = 16 * plt_index;
                        const got_plt_offset = @sizeOf(Addr) * (2 + plt_index);
                        const target_slice = plt_slice[plt_offset..];

                        const got_plt_abs: u64 = got_plt_addr + got_plt_offset;
                        const inst0: *align(1) link.loongarch.J20 = @ptrCast(target_slice[0..4]);
                        const inst1: *align(1) link.loongarch.K12 = @ptrCast(target_slice[4..8]);

                        elf.targetStore(inst0, .{
                            .b0_4 = elf.targetLoad(inst0).b0_4,
                            .j20 = link.loongarch.pcalaHi20(got_plt_abs, plt_addr + plt_offset),
                            .b25_31 = elf.targetLoad(inst0).b25_31,
                        });

                        elf.targetStore(inst1, .{
                            .b0_9 = elf.targetLoad(inst1).b0_9,
                            .k12 = @truncate(got_plt_abs),
                            .b22_31 = elf.targetLoad(inst1).b22_31,
                        });
                    }
                },
            }
        },
        .SPARCV9 => switch (which) {
            .plt => {
                // Update the offsets of the relocation entries in `.rela.plt`.
                const rela_plt_shndx = elf.shndx.rela_plt;
                for (0..elf.plt.count()) |plt_index| {
                    const plt_entry: PltEntry = @fromBackingInt(@intCast(plt_index));
                    if (plt_entry.isDead(elf)) continue;
                    rela_plt_shndx.relaAdjustOffset(elf, plt_entry.rela(), old_addr, addr);
                }
            },
            .plt_sec, .got_plt => unreachable,
        },
    }
}

pub fn updateExports(
    elf: *Elf,
    pt: Zcu.PerThread,
    export_indices: []const Zcu.Export.Index,
) link.Error!void {
    for (export_indices) |export_index| {
        elf.updateExportInner(export_index) catch |err| switch (err) {
            else => |e| return e,
            error.MappedFileIo => return elf.base.comp.link_diags.fail(
                "failed to write output file: {t}",
                .{elf.mf.io_err.?},
            ),
        };
    }
    try elf.genPending(pt);
    try elf.updateSegmentLoadAddresses();
}
fn updateExportInner(elf: *Elf, export_index: Zcu.Export.Index) Error!void {
    const zcu = elf.base.comp.zcu.?;
    const ip = &zcu.intern_pool;

    const @"export" = export_index.ptr(zcu);

    switch (@"export".exported) {
        .nav => |nav| log.debug("updateExports({f})", .{ip.getNav(nav).fqn.fmt(ip)}),
        .uav => |uav| log.debug("updateExports(@as({f}, {f}))", .{
            Type.fromInterned(ip.typeOf(uav)).fmt(zcu),
            Value.fromInterned(uav).fmtValue(zcu),
        }),
    }
    const exported_zav = switch (@"export".exported) {
        .nav => |nav| (try elf.navMapIndex(zcu, nav)).zav(elf),
        .uav => |uav| (try elf.uavMapIndex(uav, .none)).zav(elf),
    };

    // Initialize the global symbol with the same values that the local one currently has. If the
    // NAV/UAV is updated, then `updateNavInner` or `genUav` will update the global symbol sizes,
    // and `flushMoved` will update their values.
    const cur_value: u64, const cur_size: u64, const @"type": std.elf.STT, const shndx: Section.Index = switch (elf.symPtr(exported_zav.symbol().index())) {
        inline else => |exported_sym| .{
            elf.targetLoad(&exported_sym.value),
            elf.targetLoad(&exported_sym.size),
            elf.targetLoad(&exported_sym.info).type,
            .fromSection(elf.targetLoad(&exported_sym.shndx)),
        },
    };

    const name = @"export".opts.name.toSlice(ip);
    _ = elf.addGlobalSymbol(.{
        .node = .wrap(exported_zav.node(elf)),
        .name = name,
        .value = cur_value,
        .size = cur_size,
        .type = @"type",
        .bind = switch (@"export".opts.linkage) {
            .strong => .strong,
            .weak => .weak,
        },
        .visibility = switch (@"export".opts.visibility) {
            .default => .DEFAULT,
            .hidden => .HIDDEN,
            .protected => .PROTECTED,
        },
        .shndx = shndx,
    }) catch |err| switch (err) {
        error.MultipleDefinitions => {
            // HACK: because we currently don't/can't delete these exports, we would typically
            // get these errors on every non-initial incremental update. Hack around that by
            // only emitting this error if the symbol we're conflicting with comes from an input
            // section (as opposed to the ZCU).
            const parsed = parseVersionedSymbolName(name);
            const conflicting_global = elf.globalByName(.{
                .name = parsed.name,
                .version = parsed.version,
            }).?;
            if (conflicting_global.ptr(elf).symtab_index.ptr(elf).node.unwrap()) |conflicting_node| {
                if (elf.getNode(conflicting_node) == .input_section) {
                    return elf.base.comp.link_diags.fail(
                        "multiple definitions of {q}",
                        .{name},
                    );
                }
            }
        },
        error.MultipleDefaultVersions => return elf.base.comp.link_diags.fail(
            "multiple default versions of {q}",
            .{parseVersionedSymbolName(name).name},
        ),
        error.UndefinedDefaultVersion => unreachable, // this is an export, so the symbol is defined
        else => |e| return e,
    };
}

fn dumpStderr(elf: *const Elf) Io.File.Writer.Error!void {
    const comp = elf.base.comp;
    const io = comp.io;
    var buffer: [512]u8 = undefined;
    const stderr = try io.lockStderr(&buffer, null);
    defer io.unlockStderr();
    const w = &stderr.file_writer.interface;
    _ = elf.dump(w) catch |err| switch (err) {
        error.WriteFailed => return stderr.file_writer.err.?,
    };
    try stderr.file_writer.flush();
}

fn dumpNodeStderr(elf: *const Elf, ni: MappedFile.Node.Index) Io.File.Writer.Error!void {
    const comp = elf.base.comp;
    const io = comp.io;
    var buffer: [512]u8 = undefined;
    const stderr = try io.lockStderr(&buffer, null);
    defer io.unlockStderr();
    const w = &stderr.file_writer.interface;
    _ = elf.printNode(w, ni, 0) catch |err| switch (err) {
        error.WriteFailed => return stderr.file_writer.err.?,
    };
    try stderr.file_writer.flush();
}

pub fn dump(elf: *const Elf, w: *Io.Writer) Io.Writer.Error!link.File.DumpResult {
    if (elf.options.enable_link_snapshots) {
        try elf.printNode(w, .root, 0);
        return .enabled;
    }
    return .disabled;
}

fn printNode(
    elf: *const Elf,
    w: *Io.Writer,
    ni: MappedFile.Node.Index,
    indent: usize,
) Io.Writer.Error!void {
    try w.splatByteAll(' ', indent);
    try w.print("{f}", .{Node.fmtDebug(ni, elf)});
    {
        const mf_node = &elf.mf.nodes.items[@backingInt(ni)];
        const off, const size = mf_node.location().resolve(&elf.mf);
        try w.print(" index={d} offset=0x{x} size=0x{x} align=0x{x} {t}{s}{s}{s}{s}{s}{s}\n", .{
            @backingInt(ni),
            off,
            size,
            mf_node.flags.alignment.toByteUnits(),
            mf_node.flags.position,
            if (mf_node.flags.bubbles_moved) " bubbles_moved" else "",
            if (mf_node.flags.moved) " moved" else "",
            if (mf_node.flags.resized) " resized" else "",
            if (mf_node.flags.enable_next_moved) " enable_next_moved" else "",
            if (mf_node.flags.next_moved) " next_moved" else "",
            if (mf_node.flags.has_content) " has_content" else "",
        });
    }
    if (ni.first(&elf.mf).unwrap()) |first_ni| {
        // non-leaf, just print children
        var child_ni = first_ni;
        while (true) {
            try elf.printNode(w, child_ni, indent + 1);
            child_ni = child_ni.next(&elf.mf).unwrap() orelse break;
        }
        return;
    }
    const start_address: usize, const end_address: usize = file_loc: {
        const file_loc = ni.fileLocation(&elf.mf, false);
        break :file_loc .{ @intCast(file_loc.offset), @intCast(file_loc.offset + file_loc.size) };
    };
    var address = start_address;
    const line_len = 0x10;
    while (true) : (address = @min(std.mem.alignForward(usize, address + 1, line_len), end_address)) {
        try w.splatByteAll(' ', indent + 1);
        try w.print("{x:0>8}", .{address});
        if (address == end_address) break try w.writeByte('\n');
        try w.splatByteAll(' ', 2);
        const start_byte_address = std.mem.alignBackward(usize, address, line_len);
        const end_byte_address = start_byte_address + line_len;
        for (start_byte_address..end_byte_address) |byte_address|
            if (byte_address < start_address or byte_address >= end_address)
                try w.splatByteAll(' ', 3)
            else
                try w.print("{x:0>2} ", .{elf.mf.memory_map.memory[byte_address]});
        try w.writeByte(' ');
        for (start_byte_address..@min(end_address, end_byte_address)) |byte_address|
            try w.writeByte(if (byte_address < start_address or byte_address >= end_address) ' ' else char: {
                const byte = elf.mf.memory_map.memory[byte_address];
                break :char if (std.ascii.isPrint(byte)) byte else '.';
            });
        try w.writeByte('\n');
    }
}

fn ensureSegmentAligned(elf: *Elf, start_phndx: u32, min_align: Alignment) Error!void {
    const gpa = elf.base.comp.gpa;
    // We need to loop through parent nodes because segments may be nested (e.g. a PT_TLS segment
    // inside a PT_LOAD segment).
    var phndx = start_phndx;
    while (true) {
        // Align the actual node
        const seg_ni = elf.phdrs[phndx].unwrap().?;
        if (min_align.compare(.gt, seg_ni.alignment(&elf.mf))) {
            try seg_ni.realign(gpa, &elf.mf, min_align);
        }
        // Update the phdr `@"align"` field if necessary
        switch (elf.phdrSlice()) {
            inline else => |phdr| switch (elf.targetLoad(&phdr[phndx].type)) {
                .NULL, .LOAD => {
                    // The `@"align"` field is managed by `updateSegmentLoadAddresses`, which will
                    // be called at the end of the current link task.
                },
                else => elf.targetStore(&phdr[phndx].@"align", @intCast(@max(
                    elf.targetLoad(&phdr[phndx].@"align"),
                    min_align.toByteUnits(),
                ))),
            },
        }
        // Continue on to the parent segment, if any
        switch (elf.getNode(seg_ni.parent(&elf.mf).unwrap().?)) {
            else => unreachable,
            .elf => return,
            .segment => |parent_phndx| phndx = parent_phndx,
        }
    }
}

pub fn addNodeAssumeCapacity(elf: *Elf, ni: MappedFile.Node.Index, node: Node) MappedFile.Node.Index {
    assert(node != .deleted);
    if (elf.nodes.len - @backingInt(ni) > 0) {
        assert(elf.getNode(ni) == .deleted);
        elf.nodes.set(@backingInt(ni), node);
    } else elf.nodes.appendAssumeCapacity(node);
    return ni;
}

pub fn deleteNode(elf: *Elf, node: MappedFile.Node.Index) std.mem.Allocator.Error!void {
    try node.delete(elf.base.comp.gpa, &elf.mf);
    elf.nodes.set(@backingInt(node), .deleted);
}

fn parseVersionedSymbolName(raw_name: []const u8) struct {
    name: []const u8,
    version: ?[]const u8,
    is_default_version: bool,
} {
    const split_index = std.mem.findScalar(u8, raw_name, '@') orelse {
        return .{ .name = raw_name, .version = null, .is_default_version = false };
    };
    if (std.mem.startsWith(u8, raw_name[split_index..], "@@")) {
        return .{
            .name = raw_name[0..split_index],
            .version = raw_name[split_index + 2 ..],
            .is_default_version = true,
        };
    } else {
        return .{
            .name = raw_name[0..split_index],
            .version = raw_name[split_index + 1 ..],
            .is_default_version = false,
        };
    }
}

const VerdefAdapter = struct {
    elf: *Elf,
    pub fn eql(
        ctx: VerdefAdapter,
        lhs_name: Section.Merge.Entry.Ref(.dynstr),
        _: void,
        rhs_index: usize,
    ) bool {
        const elf = ctx.elf;
        const rhs_entry = &elf.verdefSlice()[rhs_index + 1];
        const rhs_name: Section.Merge.Entry.Ref(.dynstr) =
            @fromBackingInt(elf.targetLoad(&rhs_entry.aux.name));
        return lhs_name == rhs_name;
    }
    pub fn hash(ctx: VerdefAdapter, name: Section.Merge.Entry.Ref(.dynstr)) u32 {
        _ = ctx;
        return @truncate(std.hash.int(@backingInt(name)));
    }
};

fn verdefId(elf: *Elf, version: Section.Merge.Entry.Ref(.dynstr)) Error!u15 {
    const gpa = elf.base.comp.gpa;
    const adapter: VerdefAdapter = .{ .elf = elf };
    try elf.shndx.gnu_version_d.node(elf).ensureMinimumSize(gpa, &elf.mf, (elf.verdef.count() + 2) * @sizeOf(VerdefEntry));
    const gop = try elf.verdef.getOrPutAdapted(gpa, version, adapter);

    if (gop.found_existing) {
        const verdef_ptr = &elf.verdefSlice()[gop.index + 1].def;
        return @intCast(@backingInt(elf.targetLoad(&verdef_ptr.ndx)));
    }

    const version_id = std.math.cast(u15, elf.next_version_id) orelse {
        return elf.base.comp.link_diags.fail(
            "symbol version identifier '{d}' out of range",
            .{elf.next_version_id},
        );
    };
    elf.next_version_id += 1;

    errdefer comptime unreachable;

    switch (elf.shdrPtr(elf.shndx.gnu_version_d)) {
        inline else => |shdr| {
            const old_size = elf.targetLoad(&shdr.size);
            const old_info = elf.targetLoad(&shdr.info);
            assert(old_info == gop.index + 1);
            assert(old_size == old_info * @sizeOf(VerdefEntry));
            elf.targetStore(&shdr.info, old_info + 1);
            elf.targetStore(&shdr.size, old_size + @sizeOf(VerdefEntry));
        },
    }
    const verdef_slice = elf.verdefSlice();
    elf.targetStore(&verdef_slice[gop.index].def.next, @sizeOf(VerdefEntry));
    const entry_ptr = &verdef_slice[gop.index + 1];
    entry_ptr.* = .{
        .def = .{
            .version = 1,
            .flags = 0,
            .ndx = @fromBackingInt(version_id),
            .cnt = 1,
            .hash = std.elf.hash.calculate(version.slice(elf)),
            .aux = @offsetOf(VerdefEntry, "aux"),
            .next = 0,
        },
        .aux = .{
            .name = @backingInt(version),
            .next = 0,
        },
    };
    if (elf.targetEndian() != std.lang.Endian.native) {
        std.mem.byteSwap(VerdefEntry, entry_ptr);
    }

    return version_id;
}

const VerneedAdapter = struct {
    elf: *const Elf,
    const Key = extern struct {
        file: Section.Merge.Entry.Ref(.dynstr),
        /// If this is `.null`, key refers to a `std.elf.Verneed` entry; otherwise it refers to a
        /// `std.elf.Vernaux` entry.
        version: Section.Merge.Entry.Ref(.dynstr),
    };
    const StoredKey = struct {
        kind: enum(u8) { verneed, vernaux },
        /// If `kind == .verneed`, this is the index in `.gnu.version_r` of the last
        /// `std.elf.Vernaux` in this `std.elf.Verneed`.
        ///
        /// If `kind == .vernaux`, this is the index in `.gnu.version_r` of the `std.elf.Verneed`
        /// associated with this `std.elf.Vernaux`.
        last_or_verneed_index: u32,
    };
    pub fn eql(ctx: VerneedAdapter, lhs: Key, rhs_stored: StoredKey, rhs_index: usize) bool {
        const elf = ctx.elf;

        if (lhs.version.entry == .null) {
            if (rhs_stored.kind != .verneed) return false;
            const rhs_file: Section.Merge.Entry.Ref(.dynstr) = @fromBackingInt(elf.targetLoad(
                &elf.verneedSlice()[rhs_index].verneed.file,
            ));
            return lhs.file == rhs_file;
        }

        if (rhs_stored.kind != .vernaux) return false;
        const rhs_file: Section.Merge.Entry.Ref(.dynstr) = @fromBackingInt(elf.targetLoad(
            &elf.verneedSlice()[rhs_stored.last_or_verneed_index].verneed.file,
        ));
        const rhs_version: Section.Merge.Entry.Ref(.dynstr) = @fromBackingInt(elf.targetLoad(
            &elf.verneedSlice()[rhs_index].vernaux.name,
        ));

        return lhs.file == rhs_file and lhs.version == rhs_version;
    }
    pub fn hash(ctx: VerneedAdapter, key: Key) u32 {
        _ = ctx;
        return @truncate(std.hash.Wyhash.hash(0, @ptrCast(&key)));
    }
};

fn verneedId(
    elf: *Elf,
    file: Section.Merge.Entry.Ref(.dynstr),
    version: Section.Merge.Entry.Ref(.dynstr),
) Error!u15 {
    const gpa = elf.base.comp.gpa;
    const adapter: VerneedAdapter = .{ .elf = elf };
    try elf.shndx.gnu_version_r.node(elf).ensureMinimumSize(gpa, &elf.mf, (elf.verneed.count() + 2) * @sizeOf(VerneedEntry));

    if (elf.verneed.getIndexAdapted(@as(VerneedAdapter.Key, .{
        .file = file,
        .version = version,
    }), adapter)) |index| {
        const vernaux_ptr = &elf.verneedSlice()[index].vernaux;
        return @intCast(elf.targetLoad(&vernaux_ptr.other));
    }

    const file_gop = try elf.verneed.getOrPutAdapted(gpa, @as(VerneedAdapter.Key, .{
        .file = file,
        .version = .null,
    }), adapter);

    const predicted_vernaux_index: u32 = @intCast(elf.verneed.count());

    if (!file_gop.found_existing) {
        switch (elf.shdrPtr(elf.shndx.gnu_version_r)) {
            inline else => |shdr| {
                const old_size = elf.targetLoad(&shdr.size);
                const old_info = elf.targetLoad(&shdr.info);
                elf.targetStore(&shdr.info, old_info + 1);
                elf.targetStore(&shdr.size, old_size + @sizeOf(VerneedEntry));
            },
        }
        const new_verneed = &elf.verneedSlice()[file_gop.index].verneed;
        new_verneed.* = .{
            .version = 1,
            .cnt = 1,
            .file = @backingInt(file),
            .aux = @sizeOf(VerneedEntry),
            .next = 0,
        };
        if (elf.targetEndian() != std.lang.Endian.native) {
            std.mem.byteSwap(std.elf.Verneed, new_verneed);
        }
        file_gop.key_ptr.* = .{
            .kind = .verneed,
            .last_or_verneed_index = predicted_vernaux_index,
        };

        if (file_gop.index != 0) {
            const prev_verneed = &elf.verneedSlice()[elf.last_verneed_file_index].verneed;
            const off = (file_gop.index - elf.last_verneed_file_index) * @sizeOf(VerneedEntry);
            assert(off > 0);
            elf.targetStore(&prev_verneed.next, @intCast(off));
        }
        elf.last_verneed_file_index = file_gop.index;
    } else {
        const verneed_ptr = &elf.verneedSlice()[file_gop.index].verneed;
        const old_cnt = elf.targetLoad(&verneed_ptr.cnt);
        assert(old_cnt > 0);
        elf.targetStore(&verneed_ptr.cnt, old_cnt + 1);

        const last_vernaux_index = file_gop.key_ptr.last_or_verneed_index;
        const last_vernaux = &elf.verneedSlice()[last_vernaux_index].vernaux;
        assert(elf.targetLoad(&last_vernaux.next) == 0);
        const off = (predicted_vernaux_index - last_vernaux_index) * @sizeOf(VerneedEntry);
        assert(off > 0);
        elf.targetStore(&last_vernaux.next, @intCast(off));
        file_gop.key_ptr.last_or_verneed_index = predicted_vernaux_index;
    }

    const version_gop = try elf.verneed.getOrPutAdapted(gpa, @as(VerneedAdapter.Key, .{
        .file = file,
        .version = version,
    }), adapter);
    assert(!version_gop.found_existing); // already checked `contains` earlier
    assert(version_gop.index == predicted_vernaux_index);
    switch (elf.shdrPtr(elf.shndx.gnu_version_r)) {
        inline else => |shdr| {
            const old_size = elf.targetLoad(&shdr.size);
            elf.targetStore(&shdr.size, old_size + @sizeOf(VerneedEntry));
        },
    }
    version_gop.key_ptr.* = .{
        .kind = .vernaux,
        .last_or_verneed_index = @intCast(file_gop.index),
    };

    const version_id = std.math.cast(u15, elf.next_version_id) orelse {
        return elf.base.comp.link_diags.fail(
            "symbol version identifier '{d}' out of range",
            .{elf.next_version_id},
        );
    };
    elf.next_version_id += 1;

    const new_vernaux = &elf.verneedSlice()[version_gop.index].vernaux;
    new_vernaux.* = .{
        .hash = std.elf.hash.calculate(version.slice(elf)),
        .flags = 0,
        .other = version_id,
        .name = @backingInt(version),
        .next = 0,
    };
    if (elf.targetEndian() != std.lang.Endian.native) {
        std.mem.byteSwap(std.elf.Vernaux, new_vernaux);
    }

    return version_id;
}

/// Returns the offset into `shndx` of the allocated region.
fn allocNobitsSpace(
    elf: *Elf,
    shndx: Section.Index,
    @"align": Alignment,
    size: u64,
) Error!u64 {
    assert(shndx.ptr(elf).node == .none); // must be a SHT_NOBITS section
    try shndx.ensureAligned(elf, @"align");
    switch (elf.shdrPtr(shndx)) {
        inline else => |shdr| {
            const old_size: u64 = elf.targetLoad(&shdr.size);
            const offset = @"align".forward(old_size);
            elf.targetStore(&shdr.size, @intCast(offset + size));
            return offset;
        },
    }
}
