const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const fs = std.fs;
const process = std.process;
const Allocator = std.mem.Allocator;
const Color = std.zig.Color;
const fatal = std.process.fatal;
const Serializer = std.zon.Serializer;

const usage_fmt =
    \\Usage: zig fmt [file]...
    \\
    \\   Formats the input files and modifies them in-place.
    \\   Arguments can be files or directories, which are searched
    \\   recursively.
    \\
    \\Options:
    \\  -h, --help             Print this help and exit
    \\  --color [auto|off|on]  Enable or disable colored error messages
    \\  --stdin                Format code from stdin; output to stdout
    \\  --check                List non-conforming files and exit with an error
    \\                         if the list is non-empty
    \\  --ast-check            Run zig ast-check on every file
    \\  --exclude [file]       Exclude file or directory from formatting
    \\  --zon                  Treat all input files as ZON, regardless of file extension
    \\  --stats                Print aggregated statistics in ZON format to stdout
    \\  --upgrade              Fix any ambiguous operator precedence errors by adding
    \\                         parentheses maintaining the order from 0.17.x
    \\
    \\
;

const Fmt = struct {
    seen: SeenMap,
    any_error: bool,
    check_ast: bool,
    force_zon: bool,
    color: Color,
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    out_buffer: std.Io.Writer.Allocating,
    stdout_writer: *Io.File.Writer,
    stats: ?*Stats,
    fix_precedence: bool,

    const SeenMap = std.AutoHashMap(Io.File.INode, void);
};

const Stats = struct {
    serializer: Serializer,
    root_struct: Serializer.Struct,

    files: u32,
    tokens: u64,
    nodes: u64,
    source_size: u64,
    /// Count per token tag index
    token_stats: []u64,
    /// Count per node tag index
    node_stats: []u64,
};

pub fn run(gpa: Allocator, arena: Allocator, io: Io, args: []const []const u8) !void {
    var color: Color = .auto;
    var stdin_flag = false;
    var check_flag = false;
    var check_ast_flag = false;
    var force_zon = false;
    var enable_stats = false;
    var fix_precedence = false;

    var input_files: std.ArrayList([]const u8) = .empty;
    defer input_files.deinit(gpa);

    var excluded_files: std.ArrayList([]const u8) = .empty;
    defer excluded_files.deinit(gpa);

    {
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (mem.startsWith(u8, arg, "-")) {
                if (mem.eql(u8, arg, "-h") or mem.eql(u8, arg, "--help")) {
                    try Io.File.stdout().writeStreamingAll(io, usage_fmt);
                    return process.cleanExit(io);
                } else if (mem.eql(u8, arg, "--color")) {
                    if (i + 1 >= args.len) {
                        fatal("expected [auto|on|off] after --color", .{});
                    }
                    i += 1;
                    const next_arg = args[i];
                    color = std.meta.stringToEnum(Color, next_arg) orelse {
                        fatal("expected [auto|on|off] after --color, found {q}", .{next_arg});
                    };
                } else if (mem.eql(u8, arg, "--stdin")) {
                    stdin_flag = true;
                } else if (mem.eql(u8, arg, "--check")) {
                    check_flag = true;
                } else if (mem.eql(u8, arg, "--ast-check")) {
                    check_ast_flag = true;
                } else if (mem.eql(u8, arg, "--stats")) {
                    enable_stats = true;
                } else if (mem.eql(u8, arg, "--exclude")) {
                    if (i + 1 >= args.len) {
                        fatal("expected parameter after --exclude", .{});
                    }
                    i += 1;
                    const next_arg = args[i];
                    try excluded_files.append(gpa, next_arg);
                } else if (mem.eql(u8, arg, "--zon")) {
                    force_zon = true;
                } else if (mem.eql(u8, arg, "--upgrade")) {
                    fix_precedence = true;
                } else {
                    fatal("unrecognized parameter: {q}", .{arg});
                }
            } else {
                try input_files.append(gpa, arg);
            }
        }
    }

    if (stdin_flag) {
        if (input_files.items.len != 0) {
            fatal("cannot use --stdin with positional arguments", .{});
        }

        const stdin: Io.File = .stdin();
        var stdio_buffer: [1024]u8 = undefined;
        var file_reader: Io.File.Reader = stdin.reader(io, &stdio_buffer);
        const source_code = std.zig.readSourceFileToEndAlloc(gpa, &file_reader) catch |err| {
            fatal("unable to read stdin: {}", .{err});
        };
        defer gpa.free(source_code);

        var tree = std.zig.Ast.parse(gpa, source_code, .{
            .mode = if (force_zon) .zon else .zig,
        }) catch |err| {
            fatal("error parsing stdin: {}", .{err});
        };
        defer tree.deinit(gpa);

        var fixups = try fixupTree(gpa, &tree, fix_precedence);
        defer fixups.deinit(gpa);

        if (check_ast_flag) {
            if (!force_zon) {
                var zir = try std.zig.AstGen.generate(gpa, tree);
                defer zir.deinit(gpa);

                if (zir.hasCompileErrors()) {
                    var wip_errors: std.zig.ErrorBundle.Wip = try .init(gpa);
                    defer wip_errors.deinit();
                    try wip_errors.addZirErrorMessages(zir, tree, source_code, "<stdin>");
                    var error_bundle = try wip_errors.toOwnedBundle("");
                    defer error_bundle.deinit(gpa);
                    error_bundle.renderToStderr(io, .{}, color) catch {};
                    process.exit(2);
                }
            } else {
                const zoir = try std.zig.ZonGen.generate(gpa, tree, .{});
                defer zoir.deinit(gpa);

                if (zoir.hasCompileErrors()) {
                    var wip_errors: std.zig.ErrorBundle.Wip = try .init(gpa);
                    defer wip_errors.deinit();
                    try wip_errors.addZoirErrorMessages(zoir, tree, source_code, "<stdin>");
                    var error_bundle = try wip_errors.toOwnedBundle("");
                    defer error_bundle.deinit(gpa);
                    error_bundle.renderToStderr(io, .{}, color) catch {};
                    process.exit(2);
                }
            }
        } else if (tree.errors.len != 0) {
            std.zig.printAstErrorsToStderr(gpa, io, tree, "<stdin>", color) catch {};
            process.exit(2);
        }

        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        tree.render(gpa, &aw.writer, fixups) catch |err| switch (err) {
            error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
        };
        const formatted = aw.written();

        if (check_flag) {
            const code: u8 = @intFromBool(!mem.eql(u8, formatted, source_code));
            process.exit(code);
        }

        return Io.File.stdout().writeStreamingAll(io, formatted);
    }

    if (input_files.items.len == 0) {
        fatal("expected at least one file or directory argument", .{});
    }

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = Io.File.stdout().writer(io, &stdout_buffer);

    var fmt: Fmt = .{
        .gpa = gpa,
        .arena = arena,
        .io = io,
        .seen = .empty,
        .any_error = false,
        .check_ast = check_ast_flag,
        .force_zon = force_zon,
        .color = color,
        .out_buffer = .init(gpa),
        .stdout_writer = &stdout_writer,
        .stats = null,
        .fix_precedence = fix_precedence,
    };
    defer fmt.seen.deinit(gpa);
    defer fmt.out_buffer.deinit();

    if (enable_stats) {
        const stats = try arena.create(Stats);
        fmt.stats = stats;
        stats.* = .{
            .files = 0,
            .tokens = 0,
            .nodes = 0,
            .source_size = 0,
            .serializer = .{ .writer = &stdout_writer.interface },
            .root_struct = try stats.serializer.beginStruct(.{}),
            .token_stats = try arena.alloc(u64, @typeInfo(std.zig.Token.Tag).@"enum".field_names.len),
            .node_stats = try arena.alloc(u64, @typeInfo(std.zig.Ast.Node.Tag).@"enum".field_names.len),
        };
        @memset(stats.token_stats, 0);
        @memset(stats.node_stats, 0);
    }

    // Mark any excluded files/directories as already seen,
    // so that they are skipped later during actual processing
    for (excluded_files.items) |file_path| {
        const stat = Io.Dir.cwd().statFile(io, file_path, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            // On Windows, statFile does not work for directories
            error.IsDir => dir: {
                var dir = try Io.Dir.cwd().openDir(io, file_path, .{});
                defer dir.close(io);
                break :dir try dir.stat(io);
            },
            else => |e| return e,
        };
        try fmt.seen.put(gpa, stat.inode, {});
    }

    for (input_files.items) |file_path| {
        try fmtPath(&fmt, file_path, check_flag, Io.Dir.cwd(), file_path);
    }

    if (fmt.stats) |stats| {
        if (stats.files > 1) {
            var agg_struct = try stats.root_struct.beginStructField("aggregate", .{});
            try agg_struct.field("file_count", stats.files, .{});
            try agg_struct.field("token_count", stats.tokens, .{});
            try agg_struct.field("node_count", stats.nodes, .{});
            try agg_struct.field("source_size", stats.source_size, .{});

            const token_names = @typeInfo(std.zig.Token.Tag).@"enum".field_names;
            const node_names = @typeInfo(std.zig.Ast.Node.Tag).@"enum".field_names;

            var token_order: [token_names.len]usize = undefined;
            var node_order: [node_names.len]usize = undefined;
            {
                for (&token_order, 0..) |*elem, i| elem.* = i;
                std.mem.sortContext(0, token_names.len, @as(SortContext, .{
                    .stats = stats.token_stats,
                    .order = &token_order,
                }));
                var tokens_struct = try agg_struct.beginStructField("tokens", .{});
                for (&token_order) |i| {
                    const n = stats.token_stats[i];
                    if (n != 0) try tokens_struct.field(token_names[i], n, .{});
                }
                try tokens_struct.end();
            }
            {
                for (&node_order, 0..) |*elem, i| elem.* = i;
                std.mem.sortContext(0, node_names.len, @as(SortContext, .{
                    .stats = stats.node_stats,
                    .order = &node_order,
                }));
                var nodes_struct = try agg_struct.beginStructField("nodes", .{});
                for (&node_order) |i| {
                    const n = stats.node_stats[i];
                    if (n != 0) try nodes_struct.field(node_names[i], n, .{});
                }
                try nodes_struct.end();
            }

            try agg_struct.end();
        }
        try stats.root_struct.end();
        try fmt.stdout_writer.interface.writeByte('\n');
    }

    try fmt.stdout_writer.flush();
    if (fmt.any_error) {
        process.exit(1);
    }
}

fn fmtPath(fmt: *Fmt, file_path: []const u8, check_mode: bool, dir: Io.Dir, sub_path: []const u8) !void {
    fmtPathFile(fmt, file_path, check_mode, dir, sub_path) catch |err| switch (err) {
        error.IsDir, error.AccessDenied => return fmtPathDir(fmt, file_path, check_mode, dir, sub_path),
        else => {
            std.log.err("formatting {q}: {t}", .{ file_path, err });
            fmt.any_error = true;
            return;
        },
    };
}

fn fmtPathDir(
    fmt: *Fmt,
    file_path: []const u8,
    check_mode: bool,
    parent_dir: Io.Dir,
    parent_sub_path: []const u8,
) !void {
    const io = fmt.io;
    const gpa = fmt.gpa;

    var dir = try parent_dir.openDir(io, parent_sub_path, .{ .iterate = true });
    defer dir.close(io);

    const stat = try dir.stat(io);
    if (try fmt.seen.fetchPut(gpa, stat.inode, {})) |_| return;

    var dir_it = dir.iterate();
    while (try dir_it.next(io)) |entry| {
        const is_dir = entry.kind == .directory;

        if (mem.startsWith(u8, entry.name, ".")) continue;

        const is_zig_or_zon = entry.kind == .file and (mem.endsWith(u8, entry.name, ".zig") or mem.endsWith(u8, entry.name, ".zon"));
        if (is_dir or is_zig_or_zon) {
            const full_path = try fs.path.join(gpa, &[_][]const u8{ file_path, entry.name });
            defer gpa.free(full_path);

            if (is_dir) {
                try fmtPathDir(fmt, full_path, check_mode, dir, entry.name);
            } else {
                fmtPathFile(fmt, full_path, check_mode, dir, entry.name) catch |err| {
                    std.log.err("unable to format {q}: {t}", .{ full_path, err });
                    fmt.any_error = true;
                    return;
                };
            }
        }
    }
}

fn fmtPathFile(
    fmt: *Fmt,
    file_path: []const u8,
    check_mode: bool,
    dir: Io.Dir,
    sub_path: []const u8,
) !void {
    const io = fmt.io;

    const source_file = try dir.openFile(io, sub_path, .{});
    var file_closed = false;
    errdefer if (!file_closed) source_file.close(io);

    const stat = try source_file.stat(io);

    if (stat.kind == .directory)
        return error.IsDir;

    var read_buffer: [1024]u8 = undefined;
    var file_reader: Io.File.Reader = source_file.reader(io, &read_buffer);
    file_reader.size = stat.size;

    const gpa = fmt.gpa;
    const source_code = std.zig.readSourceFileToEndAlloc(gpa, &file_reader) catch |err| switch (err) {
        error.ReadFailed => return file_reader.err.?,
        else => |e| return e,
    };
    defer gpa.free(source_code);

    source_file.close(io);
    file_closed = true;

    // Add to set after no longer possible to get error.IsDir.
    if (try fmt.seen.fetchPut(gpa, stat.inode, {})) |_| return;

    const mode: std.zig.Ast.Mode = mode: {
        if (fmt.force_zon) break :mode .zon;
        if (mem.endsWith(u8, sub_path, ".zon")) break :mode .zon;
        break :mode .zig;
    };

    var tree = try std.zig.Ast.parse(gpa, source_code, .{ .mode = mode });
    defer tree.deinit(gpa);

    var fixups = try fixupTree(gpa, &tree, fmt.fix_precedence);
    defer fixups.deinit(gpa);

    if (tree.errors.len != 0) {
        try std.zig.printAstErrorsToStderr(gpa, io, tree, file_path, fmt.color);
        fmt.any_error = true;
        return;
    }

    if (fmt.check_ast) {
        if (stat.size > std.zig.max_src_size)
            return error.FileTooBig;

        switch (mode) {
            .zig => {
                var zir = try std.zig.AstGen.generate(gpa, tree);
                defer zir.deinit(gpa);

                if (zir.hasCompileErrors()) {
                    var wip_errors: std.zig.ErrorBundle.Wip = try .init(gpa);
                    defer wip_errors.deinit();
                    try wip_errors.addZirErrorMessages(zir, tree, source_code, file_path);
                    var error_bundle = try wip_errors.toOwnedBundle("");
                    defer error_bundle.deinit(gpa);
                    try error_bundle.renderToStderr(io, .{}, fmt.color);
                    fmt.any_error = true;
                }
            },
            .zon => {
                var zoir = try std.zig.ZonGen.generate(gpa, tree, .{});
                defer zoir.deinit(gpa);

                if (zoir.hasCompileErrors()) {
                    var wip_errors: std.zig.ErrorBundle.Wip = try .init(gpa);
                    defer wip_errors.deinit();
                    try wip_errors.addZoirErrorMessages(zoir, tree, source_code, file_path);
                    var error_bundle = try wip_errors.toOwnedBundle("");
                    defer error_bundle.deinit(gpa);
                    try error_bundle.renderToStderr(io, .{}, fmt.color);
                    fmt.any_error = true;
                }
            },
        }
    }

    var zon_struct: Serializer.Struct = undefined;

    if (fmt.stats) |stats| {
        zon_struct = try stats.root_struct.beginStructField(file_path, .{});

        try zon_struct.field("token_count", tree.tokens.len, .{});
        try zon_struct.field("node_count", tree.nodes.len, .{});
        try zon_struct.field("source_size", stat.size, .{});

        const token_names = @typeInfo(std.zig.Token.Tag).@"enum".field_names;
        const node_names = @typeInfo(std.zig.Ast.Node.Tag).@"enum".field_names;

        var token_stats: [token_names.len]u64 = @splat(0);
        var token_order: [token_names.len]usize = undefined;
        var node_stats: [node_names.len]u64 = @splat(0);
        var node_order: [node_names.len]usize = undefined;

        for (tree.tokens.items(.tag)) |tag| {
            stats.token_stats[@backingInt(tag)] += 1;
            token_stats[@backingInt(tag)] += 1;
        }

        for (tree.nodes.items(.tag)) |tag| {
            stats.node_stats[@backingInt(tag)] += 1;
            node_stats[@backingInt(tag)] += 1;
        }

        {
            for (&token_order, 0..) |*elem, i| elem.* = i;
            std.mem.sortContext(0, token_names.len, @as(SortContext, .{
                .stats = &token_stats,
                .order = &token_order,
            }));
            var s = try zon_struct.beginStructField("tokens", .{});
            for (&token_order) |i| {
                const n = token_stats[i];
                if (n != 0) try s.field(token_names[i], n, .{});
            }
            try s.end();
        }

        {
            for (&node_order, 0..) |*elem, i| elem.* = i;
            std.mem.sortContext(0, node_names.len, @as(SortContext, .{
                .stats = &node_stats,
                .order = &node_order,
            }));
            var s = try zon_struct.beginStructField("nodes", .{});
            for (&node_order) |i| {
                const n = node_stats[i];
                if (n != 0) try s.field(node_names[i], n, .{});
            }
            try s.end();
        }

        stats.tokens += tree.tokens.len;
        stats.nodes += tree.nodes.len;
        stats.files += 1;
        stats.source_size += stat.size;
    }

    // As a heuristic, we make enough capacity for the same as the input source.
    fmt.out_buffer.clearRetainingCapacity();
    try fmt.out_buffer.ensureTotalCapacity(source_code.len);

    tree.render(gpa, &fmt.out_buffer.writer, fixups) catch |err| switch (err) {
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
    };
    if (!mem.eql(u8, fmt.out_buffer.written(), source_code)) {
        if (check_mode) {
            fmt.any_error = true;
        } else {
            var af = try dir.createFileAtomic(io, sub_path, .{ .permissions = stat.permissions, .replace = true });
            defer af.deinit(io);

            try af.file.writeStreamingAll(io, fmt.out_buffer.written());
            try af.replace(io);
        }
        if (fmt.stats != null) {
            try zon_struct.field("dirty", true, .{});
        } else {
            try fmt.stdout_writer.interface.print("{s}\n", .{file_path});
        }
    }

    if (fmt.stats != null) try zon_struct.end();
}

/// Make any modifications to the tree and/or define any necessary fixups.
/// This function is ad hoc and can be changed/removed when modifications/fixups are made obsolete.
fn fixupTree(gpa: Allocator, tree: *std.zig.Ast, fix_precedence: bool) Allocator.Error!std.zig.Ast.Render.Fixups {
    // Remove packed keyword errors because they will be fixed during rendering.
    // This block can be removed at the same time that the packed keyword is removed.
    packed_to_bitpack: {
        var indexes_to_remove: std.bit_set.Dynamic = try .initEmpty(gpa, tree.errors.len);
        defer indexes_to_remove.deinit(gpa);
        for (tree.errors, 0..) |err, i| {
            switch (err.tag) {
                .expected_token => if (tree.tokenTag(err.token) == .keyword_packed and err.extra.expected_tag == .keyword_bitpack) {
                    indexes_to_remove.set(i);
                },
                else => {},
            }
        }

        const count = indexes_to_remove.count();
        if (count == 0) break :packed_to_bitpack;

        var remaining_errors: std.ArrayList(std.zig.Ast.Error) = try .initCapacity(gpa, tree.errors.len - count);
        for (tree.errors, 0..) |err, i| {
            if (indexes_to_remove.isSet(i)) continue;
            remaining_errors.appendAssumeCapacity(err);
        }
        gpa.free(tree.errors);
        tree.errors = remaining_errors.toOwnedSliceAssert();
    }

    var fixups: std.zig.Ast.Render.Fixups = .{};
    errdefer fixups.deinit(gpa);

    fix: {
        if (!fix_precedence) break :fix;

        var operators_to_fix: std.AutoHashMapUnmanaged(std.zig.Ast.TokenIndex, void) = .empty;
        defer operators_to_fix.deinit(gpa);

        // Gather ambiguous operator precedence error tokens for quick lookup later
        var remaining_errors: usize = tree.errors.len;
        for (tree.errors) |err| {
            switch (err.tag) {
                .hint_operator_precedence_left => {
                    try operators_to_fix.put(gpa, err.token - @as(u32, @intCast(err.extra.offset)), {});
                    remaining_errors -= 1;
                },
                .hint_operator_precedence_right => {
                    try operators_to_fix.put(gpa, err.token, {});
                    remaining_errors -= 1;
                },
                .ambiguous_operator_precedence,
                .illegal_chained_operators,
                .previous_ambiguous_operator,
                => remaining_errors -= 1,
                else => continue,
            }
        }

        if (operators_to_fix.count() == 0) break :fix;

        // Build a new error list without the ambiguous operator precedence errors/notes
        var fixed_errors: std.ArrayList(std.zig.Ast.Error) = try .initCapacity(gpa, remaining_errors);
        for (tree.errors) |err| {
            switch (err.tag) {
                .ambiguous_operator_precedence,
                .illegal_chained_operators,
                .previous_ambiguous_operator,
                .hint_operator_precedence_left,
                .hint_operator_precedence_right,
                => continue,
                else => {
                    fixed_errors.appendAssumeCapacity(err);
                },
            }
        }
        gpa.free(tree.errors);
        tree.errors = fixed_errors.toOwnedSliceAssert();

        // Find the nodes we need to add parens to and add them to the list
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            switch (tag) {
                .merge_error_sets,
                .mul,
                .div,
                .mod,
                .mul_wrap,
                .mul_sat,
                .add,
                .sub,
                .cat,
                .add_wrap,
                .sub_wrap,
                .add_sat,
                .sub_sat,
                .shl,
                .shl_sat,
                .shr,
                .bit_and,
                .bit_xor,
                .bit_or,
                .@"orelse",
                .@"catch",
                .bool_and,
                .bool_or,
                => {
                    const main_tok = tree.nodes.get(i).main_token;
                    if (operators_to_fix.contains(main_tok)) {
                        try fixups.insert_parentheses.put(gpa, @fromBackingInt(@intCast(i)), {});
                    }
                },
                else => {},
            }
        }
    }

    return fixups;
}

const SortContext = struct {
    stats: []const u64,
    order: []usize,

    pub fn lessThan(this: @This(), a_index: usize, b_index: usize) bool {
        return this.stats[this.order[b_index]] < this.stats[this.order[a_index]];
    }

    pub fn swap(this: @This(), a_index: usize, b_index: usize) void {
        std.mem.swap(usize, &this.order[a_index], &this.order[b_index]);
    }
};

/// Provided for debugging/testing purposes; unused by the compiler.
pub fn main(init: process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    return run(init.gpa, init.arena.allocator(), init.io, args[1..]);
}
