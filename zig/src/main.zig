const std = @import("std");
const mem = std.mem;
const builtin = @import("builtin");
const Io = std.Io;
const model = @import("model.zig");
const config = @import("config.zig");
const extract = @import("extract.zig");
const analyze = @import("analyze.zig");
const report = @import("report.zig");
const zlint = @import("zlint.zig");
const check = @import("check.zig");
const diff = @import("diff.zig");
const graph = @import("graph.zig");

const Model = model.Model;

const usage =
    \\zigdepends — static dependency, call graph, and technical-debt report for Zig.
    \\
    \\usage: zigdepends [options] [path]
    \\
    \\  path                  directory or .zig file to analyze (default: .)
    \\  -o, --out <dir>       output directory (default: <tools>/zig/out/<project>)
    \\      --title <text>    report title (default: project name)
    \\      --min-debt <n>    hide functions below n debt minutes (default: 0)
    \\      --max-call-nodes <n>  maximum call-graph nodes (default: 80)
    \\      --no-graph        skip Graphviz rendering (HTML still generated)
    \\      --no-open         do not open the report in a browser
    \\      --config <file>   read zigdepends.json (default: <path>/zigdepends.json)
    \\      --exclude <glob>  exclude files or directories (repeatable)
    \\      --graph-exclude <glob>  hide files from the dependency graph (repeatable)
    \\      --include-generated  analyze generated files instead of metrics-boundary mode
    \\      --list-files      print source/generated/excluded file classification
    \\      --no-capabilities skip allocator/Io capability analysis
    \\      --no-fields       skip field read/write and ownership analysis
    \\      --debug-io        count std.debug.print/std.log as Io requirements
    \\      --check           print findings; exit nonzero on errors
    \\      --format <fmt>    check output: text or json (default: text)
    \\      --zlint-report <file>  read zlint JSONL findings
    \\      --diff <ref|dir>  compare call stacks & imports against a git ref or directory
    \\      --diff-depth <n>  import-graph focus depth for --diff (default: 2)
    \\      --diff-full       include full general report sections in --diff mode
    \\      --single-file     embed lazy source and graph chunks directly in report.html
    \\  -h, --help            print this help
    \\
    \\Output: report.html, imports.dot/svg, calls.dot/svg, fields.dot/svg.
    \\
;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var root_arg: []const u8 = ".";
    var out_arg: ?[]const u8 = null;
    var title_arg: ?[]const u8 = null;
    var min_debt: u32 = 0;
    var max_call_nodes: usize = 80;
    var with_graphs = true;
    var open_report = true;
    var config_arg: ?[]const u8 = null;
    var include_generated = false;
    var list_files = false;
    var track_capabilities = true;
    var track_fields = true;
    var debug_io = false;
    var check_mode = false;
    var check_format: check.Format = .text;
    var zlint_report: ?[]const u8 = null;
    var diff_arg: ?[]const u8 = null;
    var diff_depth: u32 = 2;
    var diff_full = false;
    var single_file = false;
    var exclude_args: std.ArrayList([]const u8) = .empty;
    var graph_exclude_args: std.ArrayList([]const u8) = .empty;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (mem.eql(u8, arg, "-h") or mem.eql(u8, arg, "--help")) {
            std.debug.print("{s}", .{usage});
            return;
        } else if (mem.eql(u8, arg, "-o") or mem.eql(u8, arg, "--out")) {
            i += 1;
            if (i == args.len) {
                std.debug.print("zigdepends: {s} requires a value\n\n{s}", .{ arg, usage });
                std.process.exit(2);
            }
            out_arg = args[i];
        } else if (mem.eql(u8, arg, "--title")) {
            i += 1;
            if (i == args.len) {
                std.debug.print("zigdepends: --title requires a value\n", .{});
                std.process.exit(2);
            }
            title_arg = args[i];
        } else if (mem.eql(u8, arg, "--min-debt")) {
            i += 1;
            if (i == args.len) {
                std.debug.print("zigdepends: --min-debt requires a value\n", .{});
                std.process.exit(2);
            }
            min_debt = std.fmt.parseUnsigned(u32, args[i], 10) catch {
                std.debug.print("zigdepends: invalid --min-debt value '{s}'\n", .{args[i]});
                std.process.exit(2);
            };
        } else if (mem.eql(u8, arg, "--max-call-nodes")) {
            i += 1;
            if (i == args.len) {
                std.debug.print("zigdepends: --max-call-nodes requires a value\n", .{});
                std.process.exit(2);
            }
            max_call_nodes = std.fmt.parseUnsigned(usize, args[i], 10) catch {
                std.debug.print("zigdepends: invalid --max-call-nodes value '{s}'\n", .{args[i]});
                std.process.exit(2);
            };
        } else if (mem.eql(u8, arg, "--no-graph")) {
            with_graphs = false;
        } else if (mem.eql(u8, arg, "--no-open")) {
            open_report = false;
        } else if (mem.eql(u8, arg, "--config")) {
            i += 1;
            if (i == args.len) {
                std.debug.print("zigdepends: --config requires a value\n", .{});
                std.process.exit(2);
            }
            config_arg = args[i];
        } else if (mem.eql(u8, arg, "--exclude")) {
            i += 1;
            if (i == args.len) {
                std.debug.print("zigdepends: --exclude requires a value\n", .{});
                std.process.exit(2);
            }
            try exclude_args.append(arena, args[i]);
        } else if (mem.eql(u8, arg, "--graph-exclude")) {
            i += 1;
            if (i == args.len) {
                std.debug.print("zigdepends: --graph-exclude requires a value\n", .{});
                std.process.exit(2);
            }
            try graph_exclude_args.append(arena, args[i]);
        } else if (mem.eql(u8, arg, "--include-generated")) {
            include_generated = true;
        } else if (mem.eql(u8, arg, "--list-files")) {
            list_files = true;
        } else if (mem.eql(u8, arg, "--no-capabilities")) {
            track_capabilities = false;
        } else if (mem.eql(u8, arg, "--no-fields")) {
            track_fields = false;
        } else if (mem.eql(u8, arg, "--debug-io")) {
            debug_io = true;
        } else if (mem.eql(u8, arg, "--check")) {
            check_mode = true;
        } else if (mem.eql(u8, arg, "--format")) {
            i += 1;
            if (i == args.len) {
                std.debug.print("zigdepends: --format requires a value\n", .{});
                std.process.exit(2);
            }
            if (mem.eql(u8, args[i], "text")) {
                check_format = .text;
            } else if (mem.eql(u8, args[i], "json")) {
                check_format = .json;
            } else {
                std.debug.print("zigdepends: invalid --format value '{s}'\n", .{args[i]});
                std.process.exit(2);
            }
        } else if (mem.eql(u8, arg, "--zlint-report")) {
            i += 1;
            if (i == args.len) {
                std.debug.print("zigdepends: --zlint-report requires a value\n", .{});
                std.process.exit(2);
            }
            zlint_report = args[i];
        } else if (mem.eql(u8, arg, "--diff")) {
            i += 1;
            if (i == args.len) {
                std.debug.print("zigdepends: --diff requires a value\n", .{});
                std.process.exit(2);
            }
            diff_arg = args[i];
        } else if (mem.eql(u8, arg, "--diff-depth")) {
            i += 1;
            if (i == args.len) {
                std.debug.print("zigdepends: --diff-depth requires a value\n", .{});
                std.process.exit(2);
            }
            diff_depth = std.fmt.parseInt(u32, args[i], 10) catch {
                std.debug.print("zigdepends: invalid --diff-depth '{s}'\n", .{args[i]});
                std.process.exit(2);
            };
        } else if (mem.eql(u8, arg, "--diff-full")) {
            diff_full = true;
        } else if (mem.eql(u8, arg, "--single-file")) {
            single_file = true;
        } else if (mem.startsWith(u8, arg, "-")) {
            std.debug.print("zigdepends: unknown option '{s}'\n\n{s}", .{ arg, usage });
            std.process.exit(2);
        } else {
            root_arg = arg;
        }
    }

    const cwd = try std.process.currentPathAlloc(io, arena);
    const root = if (std.Io.Dir.path.isAbsolute(root_arg))
        try std.Io.Dir.path.resolveAlloc(arena, &.{root_arg})
    else
        try std.Io.Dir.path.resolveAlloc(arena, &.{ cwd, root_arg });

    var project = std.Io.Dir.path.basename(root);
    if (project.len == 0 or mem.eql(u8, project, "/") or mem.eql(u8, project, ".")) {
        project = "project";
    }

    const title = title_arg orelse project;
    const out_dir = out_arg orelse blk: {
        const home = init.environ_map.get("HOME") orelse ".";
        break :blk try std.Io.Dir.path.join(arena, &.{
            home,
            "Projects",
            "orchengine-tools",
            "zig",
            "out",
            project,
        });
    };

    var m = Model{
        .gpa = arena,
        .root = root,
        .title = title,
        .settings = .{
            .min_debt = min_debt,
            .max_call_nodes = max_call_nodes,
        },
        .list_files = list_files,
    };

    if (config_arg) |cfg_arg| {
        const cfg_path = if (std.Io.Dir.path.isAbsolute(cfg_arg))
            try std.Io.Dir.path.resolveAlloc(arena, &.{cfg_arg})
        else
            try std.Io.Dir.path.resolveAlloc(arena, &.{ cwd, cfg_arg });
        config.load(&m, io, cfg_path) catch |err| {
            std.debug.print("zigdepends: cannot load config {s}: {s}\n", .{ cfg_path, @errorName(err) });
            std.process.exit(2);
        };
    } else {
        const auto_path = try std.Io.Dir.path.join(arena, &.{ rootDir(io, root), "zigdepends.json" });
        if (Io.Dir.cwd().statFile(io, auto_path, .{})) |stat| {
            if (stat.kind == .file) {
                config.load(&m, io, auto_path) catch |err| {
                    std.debug.print("zigdepends: cannot load config {s}: {s}\n", .{
                        auto_path,
                        @errorName(err),
                    });
                    std.process.exit(2);
                };
            }
        } else |_| {}
    }

    for (exclude_args.items) |pattern| try m.config.exclude.append(arena, pattern);
    for (graph_exclude_args.items) |pattern| try m.config.graph_exclude.append(arena, pattern);
    if (include_generated) m.config.include_generated_metrics = true;
    if (!track_capabilities) m.config.track_capabilities = false;
    if (!track_fields) m.config.track_fields = false;
    if (debug_io) m.config.debug_io = true;
    m.settings.min_debt = min_debt;
    m.settings.max_call_nodes = max_call_nodes;

    std.debug.print("zigdepends: analyzing {s}\n", .{root});
    try extract.addPath(&m, io, root);

    if (zlint_report) |report_arg| {
        const report_path = if (std.Io.Dir.path.isAbsolute(report_arg))
            try std.Io.Dir.path.resolveAlloc(arena, &.{report_arg})
        else
            try std.Io.Dir.path.resolveAlloc(arena, &.{ cwd, report_arg });
        zlint.load(&m, io, report_path) catch |err| {
            std.debug.print("zigdepends: cannot read zlint report {s}: {s}\n", .{
                report_path,
                @errorName(err),
            });
            std.process.exit(2);
        };
    }

    try analyze.run(&m);

    if (check_mode) {
        const failed = check.print(&m, io, check_format) catch |err| {
            std.debug.print("zigdepends: cannot write findings: {s}\n", .{@errorName(err)});
            std.process.exit(2);
        };
        if (failed) std.process.exit(1);
        return;
    }

    var diff_report: ?diff.DiffReport = null;
    if (diff_arg) |base_spec| {
        diff_report = runDiff(
            arena,
            io,
            cwd,
            root,
            base_spec,
            &m,
            config_arg,
            exclude_args.items,
            graph_exclude_args.items,
            include_generated,
            track_capabilities,
            track_fields,
            debug_io,
            diff_depth,
            diff_full,
        ) catch |err| switch (err) {
            // runDiff has printed the reason and run its cleanup defers.
            error.DiffSetupFailed => std.process.exit(2),
            else => return err,
        };
    }

    const diff_ptr: ?*const diff.DiffReport = if (diff_report) |*d| d else null;
    const paths = try report.write(&m, io, out_dir, with_graphs, diff_ptr, .{ .single_file = single_file });

    if (diff_ptr != null and !diff_full) {
        const d = diff_ptr.?;
        std.debug.print(
            "diff vs {s}: +{d}/~{d}/-{d} fns, +{d}/-{d} calls, +{d}/-{d} stacks, +{d}/-{d} files, +{d}/-{d} imports, +{d}/-{d} mod-imports, {d} struct changes, {d} capability changes\n" ++
                "focus:  {d} files (depth {d})\n" ++
                "assets: {d} KB html · {d} source chunks ({d} KB raw) · graph: {d} KB\n" ++
                "report: {s}\n" ++
                "dot:    {s}\n",
            .{
                d.base_label,
                d.added_fns.items.len,
                d.modified_fns.items.len,
                d.removed_fns.items.len,
                d.added_calls.items.len,
                d.removed_calls.items.len,
                d.added_stacks.items.len,
                d.removed_stacks.items.len,
                d.added_files.items.len,
                d.removed_files.items.len,
                d.added_file_edges.items.len,
                d.removed_file_edges.items.len,
                d.added_module_edges.items.len,
                d.removed_module_edges.items.len,
                d.struct_changes.len,
                d.capability_changes.len,
                d.focus.count(),
                d.focus_depth,
                (paths.html_bytes + 512) / 1024,
                paths.chunk_count,
                (paths.chunk_bytes + 512) / 1024,
                (paths.graph_bytes + 512) / 1024,
                paths.html,
                paths.imports_dot,
            },
        );
    } else {
        var source_files: u32 = 0;
        var generated_files: u32 = 0;
        var direct_caps: u32 = 0;
        var inherited_caps: u32 = 0;
        var pure: u32 = 0;
        var hidden: u32 = 0;
        for (m.files.items) |file| {
            if (file.generated) generated_files += 1 else source_files += 1;
        }
        for (m.fns.items) |f| {
            if (!f.needs_allocator and !f.needs_io) pure += 1;
            if ((f.sig_allocator or f.direct_allocator) or (f.sig_io or f.direct_io)) direct_caps += 1;
            if (f.inherited_allocator or f.inherited_io) inherited_caps += 1;
            if ((f.needs_allocator and f.alloc_source == .inherited) or
                (f.needs_io and f.io_source == .inherited)) hidden += 1;
        }

        std.debug.print(
            "files: {d} source + {d} generated ({d} excluded)  functions: {d}\n" ++
                "calls: {d}  unresolved: {d}\n",
            .{
                source_files,
                generated_files,
                m.excluded_files.items.len,
                m.fns.items.len,
                m.calls.items.len,
                m.unresolved_calls,
            },
        );
        if (m.config.track_capabilities) {
            std.debug.print("capabilities: {d} direct, {d} inherited, {d} pure, {d} unattributed\n", .{
                direct_caps,
                inherited_caps,
                pure,
                hidden,
            });
        }
        if (m.config.track_fields) {
            std.debug.print("fields: {d} types, {d} fields, {d} accesses\n", .{
                m.types.items.len,
                m.fields.items.len,
                m.field_accesses.items.len,
            });
        }
        std.debug.print("findings: {d}  debt: {d} zlint + {d} project minutes\n", .{
            m.findings.items.len,
            m.zlint_debt,
            m.project_debt,
        });
        std.debug.print(
            "import cycles: {d}  module cycles: {d}  recursion: {d}  debt: {d} min (~{d:.1} h)\n" ++
                "report: {s}\n" ++
                "dot:    {s}\n",
            .{
                m.import_cycles.items.len,
                m.module_cycles.items.len,
                m.call_cycles.items.len,
                m.total_debt,
                @as(f64, @floatFromInt(m.total_debt)) / 60.0,
                paths.html,
                paths.imports_dot,
            },
        );
        if (paths.calls_dot) |cd| std.debug.print("dot:    {s}\n", .{cd});
        if (m.config.track_fields) {
            if (paths.fields_dot) |fd| std.debug.print("fields: {s}\n", .{fd});
        }
        if (diff_ptr) |d| {
            std.debug.print(
                "diff vs {s}: +{d}/-{d} fns, +{d}/-{d} calls, +{d}/-{d} stacks, +{d}/-{d} files, +{d}/-{d} imports, +{d}/-{d} mod-imports, {d} struct changes, {d} capability changes\n",
                .{
                    d.base_label,
                    d.added_fns.items.len,
                    d.removed_fns.items.len,
                    d.added_calls.items.len,
                    d.removed_calls.items.len,
                    d.added_stacks.items.len,
                    d.removed_stacks.items.len,
                    d.added_files.items.len,
                    d.removed_files.items.len,
                    d.added_file_edges.items.len,
                    d.removed_file_edges.items.len,
                    d.added_module_edges.items.len,
                    d.removed_module_edges.items.len,
                    d.struct_changes.len,
                    d.capability_changes.len,
                },
            );
        }
    }

    if (open_report) openReport(io, arena, cwd, paths.html);
}

/// Directory that holds the analysed root: the root itself, or its parent
/// when the root is a single .zig file (which may not exist, e.g. in a base ref).
fn rootDir(io: Io, root: []const u8) []const u8 {
    if (Io.Dir.cwd().statFile(io, root, .{})) |stat| {
        if (stat.kind != .directory) return std.Io.Dir.path.dirname(root) orelse ".";
        return root;
    } else |_| {}
    if (mem.endsWith(u8, root, ".zig")) return std.Io.Dir.path.dirname(root) orelse ".";
    return root;
}

/// Path of `head_root` below `repo_root` without leading or trailing slashes,
/// or "" when it is the repository root (or not inside it). Both paths must be
/// resolved the same way, so symlinks cannot defeat the prefix check.
fn relativeSub(repo_root: []const u8, head_root: []const u8) []const u8 {
    const repo = mem.trimEnd(u8, repo_root, "/");
    if (!mem.startsWith(u8, head_root, repo)) return "";
    const rest = head_root[repo.len..];
    if (rest.len != 0 and rest[0] != '/') return "";
    return mem.trim(u8, rest, "/");
}

fn runDiff(
    arena: model.Gpa,
    io: Io,
    cwd: []const u8,
    head_root: []const u8,
    base_spec: []const u8,
    head_model: *const Model,
    config_arg: ?[]const u8,
    exclude_args: []const []const u8,
    graph_exclude_args: []const []const u8,
    include_generated: bool,
    track_capabilities: bool,
    track_fields: bool,
    debug_io: bool,
    diff_depth: u32,
    diff_full: bool,
) !diff.DiffReport {
    var tmp_dir_to_clean: ?[]const u8 = null;
    defer if (tmp_dir_to_clean) |tmp| {
        _ = std.process.run(arena, io, .{ .argv = &.{ "rm", "-rf", tmp } }) catch {};
    };

    var extra_changed: std.ArrayList([]const u8) = .empty;
    const resolved_dir = if (std.Io.Dir.path.isAbsolute(base_spec))
        try std.Io.Dir.path.resolveAlloc(arena, &.{base_spec})
    else
        try std.Io.Dir.path.resolveAlloc(arena, &.{ cwd, base_spec });

    // A single-file head compares against the same-named file in the base.
    const head_dir = rootDir(io, head_root);
    const head_file: ?[]const u8 = if (mem.eql(u8, head_dir, head_root))
        null
    else
        std.Io.Dir.path.basename(head_root);

    const base_root = blk: {
        if (Io.Dir.cwd().statFile(io, resolved_dir, .{})) |stat| {
            if (stat.kind == .directory) {
                break :blk if (head_file) |f|
                    try std.Io.Dir.path.join(arena, &.{ resolved_dir, f })
                else
                    resolved_dir;
            }
        } else |_| {}

        const rev_res = try std.process.run(arena, io, .{
            .argv = &.{ "git", "-C", head_dir, "rev-parse", "--show-toplevel" },
        });
        if (!rev_res.term.success()) {
            std.debug.print("zigdepends: --diff '{s}' is not a directory and '{s}' is not in a git repo\n", .{ base_spec, head_dir });
            return error.DiffSetupFailed;
        }
        // git prints a resolved path; resolve ours the same way before comparing.
        const repo_root = mem.trimEnd(u8, rev_res.stdout, "\r\n ");
        const head_real = Io.Dir.cwd().realPathFileAlloc(io, head_dir, arena) catch head_dir;
        const rel_sub = relativeSub(repo_root, head_real);

        const mk_res = try std.process.run(arena, io, .{
            .argv = &.{ "mktemp", "-d", "/tmp/zigdepends-diff.XXXXXX" },
        });
        if (!mk_res.term.success()) {
            std.debug.print("zigdepends: cannot create temp directory for --diff\n", .{});
            return error.DiffSetupFailed;
        }
        const tmp_dir = mem.trimEnd(u8, mk_res.stdout, "\r\n ");
        tmp_dir_to_clean = tmp_dir;

        const archive_res = try std.process.run(arena, io, .{
            .argv = &.{
                "sh",
                "-c",
                "git -C \"$1\" archive \"$2\" | tar -x -C \"$3\"",
                "_",
                repo_root,
                base_spec,
                tmp_dir,
            },
        });
        if (!archive_res.term.success()) {
            std.debug.print("zigdepends: cannot archive git ref '{s}': {s}\n", .{ base_spec, archive_res.stderr });
            return error.DiffSetupFailed;
        }

        const gd_res = std.process.run(arena, io, .{
            .argv = &.{ "git", "-C", repo_root, "diff", "--name-only", base_spec, "--", "*.zig" },
        }) catch null;
        if (gd_res) |res| {
            if (res.term.success()) {
                const file_rel = if (head_file) |f|
                    if (rel_sub.len == 0) f else try std.Io.Dir.path.join(arena, &.{ rel_sub, f })
                else
                    null;
                var lines = mem.splitScalar(u8, res.stdout, '\n');
                while (lines.next()) |raw_line| {
                    const line = mem.trimEnd(u8, raw_line, "\r ");
                    if (line.len == 0) continue;
                    if (file_rel) |fr| {
                        if (mem.eql(u8, line, fr)) try extra_changed.append(arena, head_file.?);
                    } else if (rel_sub.len == 0) {
                        try extra_changed.append(arena, line);
                    } else if (mem.startsWith(u8, line, rel_sub) and line.len > rel_sub.len and line[rel_sub.len] == '/') {
                        try extra_changed.append(arena, line[rel_sub.len + 1 ..]);
                    }
                }
            }
        }

        const base_dir = if (rel_sub.len == 0)
            tmp_dir
        else
            try std.Io.Dir.path.join(arena, &.{ tmp_dir, rel_sub });
        break :blk if (head_file) |f|
            try std.Io.Dir.path.join(arena, &.{ base_dir, f })
        else
            base_dir;
    };

    var base_model = Model{
        .gpa = arena,
        .root = base_root,
        .title = head_model.title,
        .settings = head_model.settings,
        .list_files = false,
    };

    if (config_arg) |cfg_arg| {
        const cfg_path = if (std.Io.Dir.path.isAbsolute(cfg_arg))
            try std.Io.Dir.path.resolveAlloc(arena, &.{cfg_arg})
        else
            try std.Io.Dir.path.resolveAlloc(arena, &.{ cwd, cfg_arg });
        config.load(&base_model, io, cfg_path) catch {};
    } else {
        const auto_path = try std.Io.Dir.path.join(arena, &.{ rootDir(io, base_root), "zigdepends.json" });
        if (Io.Dir.cwd().statFile(io, auto_path, .{})) |stat| {
            if (stat.kind == .file) config.load(&base_model, io, auto_path) catch {};
        } else |_| {}
    }
    for (exclude_args) |pattern| try base_model.config.exclude.append(arena, pattern);
    for (graph_exclude_args) |pattern| try base_model.config.graph_exclude.append(arena, pattern);
    if (include_generated) base_model.config.include_generated_metrics = true;
    if (!track_capabilities) base_model.config.track_capabilities = false;
    if (!track_fields) base_model.config.track_fields = false;
    if (debug_io) base_model.config.debug_io = true;

    std.debug.print("zigdepends: analyzing diff base {s}\n", .{base_spec});
    try extract.addPath(&base_model, io, base_root);
    try analyze.run(&base_model);

    const base_h = try graph.build(&base_model);
    const head_h = try graph.build(head_model);
    return diff.compute(arena, &base_model, &base_h, head_model, &head_h, base_spec, .{
        .focus_depth = diff_depth,
        .full_report = diff_full,
        .extra_changed_files = extra_changed.items,
    });
}

fn openReport(io: Io, arena: model.Gpa, cwd: []const u8, html_path: []const u8) void {
    const abs = std.Io.Dir.path.resolveAlloc(arena, &.{ cwd, html_path }) catch html_path;
    switch (builtin.os.tag) {
        .macos => runOpener(io, &.{ "open", abs }),
        .windows => runOpener(io, &.{ "cmd", "/c", "start", "", abs }),
        else => runOpener(io, &.{ "xdg-open", abs }),
    }
}

fn runOpener(io: Io, argv: []const []const u8) void {
    // Do not wait: xdg-open may hand the process off to a terminal browser or
    // a desktop launcher and keep running until the browser closes.
    _ = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch |err| {
        std.debug.print("zigdepends: could not open report: {s}\n", .{@errorName(err)});
    };
}

test "relativeSub keeps only whole path components below the repo root" {
    try std.testing.expectEqualStrings("", relativeSub("/repo", "/repo"));
    try std.testing.expectEqualStrings("", relativeSub("/repo/", "/repo"));
    try std.testing.expectEqualStrings("sub/dir", relativeSub("/repo", "/repo/sub/dir"));
    try std.testing.expectEqualStrings("sub", relativeSub("/repo", "/repo/sub/"));
    // Not inside the repo: a sibling sharing a name prefix, or an unresolved symlink path.
    try std.testing.expectEqualStrings("", relativeSub("/repo", "/repo-other/sub"));
    try std.testing.expectEqualStrings("", relativeSub("/repo", "/link/sub"));
}
