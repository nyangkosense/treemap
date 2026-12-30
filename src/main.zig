const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const mem = std.mem;
const fmt = std.fmt;

const max_path = 4096;
const max_pie = 10;

const EntryList = std.ArrayList(Entry);

const Entry = struct {
    name: []const u8,
    size: u64,
    is_dir: bool,
    children: EntryList,
};

const Opts = struct {
    path: []const u8,
    html: bool,
};

const colors = [_][]const u8{
    "#e6194b", "#3cb44b", "#ffe119", "#4363d8", "#f58231",
    "#911eb4", "#42d4f4", "#f032e6", "#bfef45", "#fabed4",
    "#469990", "#dcbeff", "#9A6324", "#800000", "#aaffc3",
    "#808000", "#ffd8b1", "#000075", "#a9a9a9",
};

const usage =
    \\usage: treemap [--html] [--help] [path]
    \\
    \\recursively show directory tree with file sizes.
    \\
    \\options:
    \\  --html   generate treemap.html with pie chart
    \\  --help   show this help
    \\
;

fn die(io: Io, comptime msg: []const u8) noreturn {
    const stderr = Io.File.stderr();
    var buf: [1024]u8 = undefined;
    var writer = stderr.writer(io, &buf);
    writer.interface.writeAll(msg) catch {};
    writer.interface.flush() catch {};
    std.process.exit(1);
}

fn parse_args(io: Io, proc_args: std.process.Args) Opts {
    var args = proc_args.iterate();

    const stdout = Io.File.stdout();
    var buf: [1024]u8 = undefined;
    var writer = stdout.writer(io, &buf);

     _ = args.next();

    var opts = Opts{ .path = ".", .html = false };
    while (args.next()) |arg| {
        if (mem.eql(u8, arg, "--html")) {
            opts.html = true;
        } else if (mem.eql(u8, arg, "--help") or mem.eql(u8, arg, "-h")) {
            writer.interface.writeAll(usage) catch {};
            writer.interface.flush() catch {};
            std.process.exit(0);
        } else if (arg[0] == '-') {
            die(io, usage);
        } else {
            opts.path = arg;
        }
    }

    return opts;
}

fn format_size(buf: []u8, size: u64) ![]const u8 {
    const fsize = @as(f64, @floatFromInt(size));
    if (size >= 1024 * 1024 * 1024) {
        return fmt.bufPrint(buf, "{d:.2} GB", .{fsize / (1024.0 * 1024.0 * 1024.0)});
    }
    if (size >= 1024 * 1024) {
        return fmt.bufPrint(buf, "{d:.2} MB", .{fsize / (1024.0 * 1024.0)});
    }
    if (size >= 1024) {
        return fmt.bufPrint(buf, "{d:.2} KB", .{fsize / 1024.0});
    }
    return fmt.bufPrint(buf, "{d} B", .{size});
}

fn get_color(name: []const u8) []const u8 {
    var hash: u32 = 0;
    for (name) |c| {
        hash = hash *% 31 +% c;
    }
    return colors[hash % colors.len];
}

fn print_entry(writer: *Io.Writer, name: []const u8, size: u64, is_dir: bool, prefix: []const u8, is_last: bool) !void {
    var size_buf: [64]u8 = undefined;
    const size_str = try format_size(&size_buf, size);
    const connector: []const u8 = if (is_last) "└── " else "├── ";
    const suffix: []const u8 = if (is_dir) "/" else "";
    try writer.print("{s}{s}{s}{s} [{s}]\n", .{ prefix, connector, name, suffix, size_str });
}

fn print_tree(arena: mem.Allocator, writer: *Io.Writer, children: []const Entry, prefix: *std.ArrayList(u8)) !void {
    for (children, 1..) |child, i| {
        const is_last = i == children.len;
        try print_entry(writer, child.name, child.size, child.is_dir, prefix.items, is_last);

        const len = prefix.items.len;
        try prefix.appendSlice(arena, if (is_last) "    " else "│   ");
        try print_tree(arena, writer, child.children.items, prefix);
        prefix.shrinkRetainingCapacity(len);
    }
}

fn write_text(arena: mem.Allocator, io: Io, path: []const u8, root: Entry) !void {
    var buf: [4096]u8 = undefined;
    var writer = Io.File.stdout().writer(io, &buf);
    const w = &writer.interface;

    try w.print("{s}\n", .{path});
    var prefix: std.ArrayList(u8) = .empty;
    try print_tree(arena, w, root.children.items, &prefix);
    try w.flush();
}

fn sum_sizes(children: EntryList) u64 {
    var total: u64 = 0;
    for (children.items) |child| {
        total += child.size;
    }
    return total;
}

fn entry_greater(_: void, a: Entry, b: Entry) bool {
    return a.size > b.size;
}

fn sort_entries(children: *EntryList) void {
    mem.sort(Entry, children.items, {}, entry_greater);
}

/// Identifies the filesystem a directory lives on. std's Stat has no device field.
fn device_id(dir: Io.Dir) ?u64 {
    var stx: linux.Statx = undefined;
    const rc = linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, .{}, &stx);
    if (linux.errno(rc) != .SUCCESS) return null;
    return @as(u64, stx.dev_major) << 32 | stx.dev_minor;
}

/// Reads an open directory; the returned entry keeps `name`. Anything unreadable
/// counts as empty, so only running out of memory stops the walk.
fn walk_dir(arena: mem.Allocator, io: Io, dir: Io.Dir, name: []const u8, root_dev: ?u64) mem.Allocator.Error!Entry {
    var children: EntryList = .empty;

    var iter = dir.iterate();
    while (iter.next(io) catch null) |item| {
        const child = if (item.kind == .directory)
            try walk_subdir(arena, io, dir, item.name, root_dev)
        else
            try read_file(arena, io, dir, item.name);
        try children.append(arena, child);
    }

    sort_entries(&children);

    return .{
        .name = name,
        .size = sum_sizes(children),
        .is_dir = true,
        .children = children,
    };
}

/// Directories on another filesystem than the root are listed but not entered.
fn walk_subdir(arena: mem.Allocator, io: Io, parent: Io.Dir, name: []const u8, root_dev: ?u64) mem.Allocator.Error!Entry {
    const empty: Entry = .{ .name = try arena.dupe(u8, name), .size = 0, .is_dir = true, .children = .empty };

    const dir = parent.openDir(io, name, .{ .iterate = true }) catch return empty;
    defer dir.close(io);
    if (device_id(dir) != root_dev) return empty;

    return walk_dir(arena, io, dir, empty.name, root_dev);
}

fn read_file(arena: mem.Allocator, io: Io, dir: Io.Dir, name: []const u8) mem.Allocator.Error!Entry {
    const size = if (dir.statFile(io, name, .{ .follow_symlinks = false })) |stat| stat.size else |_| 0;
    return .{
        .name = try arena.dupe(u8, name),
        .size = size,
        .is_dir = false,
        .children = .empty,
    };
}

fn write_html_header(writer: *Io.Writer, title: []const u8) !void {
    try writer.writeAll(
        \\<!DOCTYPE html>
        \\<html>
        \\<head>
        \\<meta charset="utf-8">
        \\<title>
    );
    try writer.writeAll(title);
    try writer.writeAll(
        \\</title>
        \\<style>
        \\body { font-family: monospace; margin: 20px; background: #1a1a2e; color: #eee; }
        \\h1 { color: #e6194b; }
        \\h2 { color: #4363d8; margin-top: 30px; }
        \\.size { color: #888; }
        \\.dir { color: #4363d8; font-weight: bold; }
        \\.file { color: #ccc; }
        \\ul { list-style: none; padding-left: 20px; }
        \\li { margin: 2px 0; }
        \\.chart-wrap { display: flex; gap: 40px; align-items: flex-start; flex-wrap: wrap; }
        \\.legend { margin-top: 10px; }
        \\.legend-item { display: flex; align-items: center; gap: 8px; margin: 4px 0; }
        \\.dot { width: 12px; height: 12px; border-radius: 50%; display: inline-block; }
        \\svg { filter: drop-shadow(0 0 6px rgba(0,0,0,0.5)); }
        \\</style>
        \\</head>
        \\<body>
        \\
    );
}

fn write_html_footer(writer: *Io.Writer) !void {
    try writer.writeAll("</body>\n</html>\n");
}

fn write_slice(writer: *Io.Writer, name: []const u8, dash: f64, circ: f64, offset: f64) !void {
    try writer.print(
        \\<circle cx="50" cy="50" r="40" fill="none" stroke="{s}" stroke-width="20" stroke-dasharray="{d:.2} {d:.2}" stroke-dashoffset="{d:.2}" transform="rotate(-90 50 50)"/>
        \\
    , .{ get_color(name), dash, circ, -offset });
}

fn write_pie_chart(writer: *Io.Writer, entry: Entry) !void {
    if (entry.children.items.len == 0 or entry.size == 0) return;

    try writer.writeAll(
        \\<svg viewBox="0 0 100 100" width="300" height="300">
        \\
    );

    const circ = 2.0 * std.math.pi * 40.0;
    var offset: f64 = 0;

    const limit = @min(entry.children.items.len, max_pie);
    for (entry.children.items[0..limit]) |child| {
        const pct = @as(f64, @floatFromInt(child.size)) / @as(f64, @floatFromInt(entry.size));
        const dash = pct * circ;
        try write_slice(writer, child.name, dash, circ, offset);
        offset += dash;
    }

    if (entry.children.items.len > max_pie) {
        var other_size: u64 = 0;
        for (entry.children.items[max_pie..]) |child| {
            other_size += child.size;
        }
        const pct = @as(f64, @floatFromInt(other_size)) / @as(f64, @floatFromInt(entry.size));
        const dash = pct * circ;
        try write_slice(writer, "Other", dash, circ, offset);
    }

    try writer.writeAll("</svg>\n");
}

fn write_legend(writer: *Io.Writer, entry: Entry) !void {
    var size_buf: [64]u8 = undefined;

    try writer.writeAll("<div class=\"legend\">\n");

    const limit = @min(entry.children.items.len, max_pie);
    for (entry.children.items[0..limit]) |child| {
        const size_str = try format_size(&size_buf, child.size);
        const pct = if (entry.size > 0)
            @as(f64, @floatFromInt(child.size)) / @as(f64, @floatFromInt(entry.size)) * 100.0
        else
            0.0;
        try writer.print(
            \\<div class="legend-item"><span class="dot" style="background:{s}"></span> {s} <span class="size">[{s} ({d:.1}%)]</span></div>
            \\
        , .{ get_color(child.name), child.name, size_str, pct });
    }

    try writer.writeAll("</div>\n");
}

fn write_tree_html(writer: *Io.Writer, entry: Entry) !void {
    var size_buf: [64]u8 = undefined;
    const size_str = try format_size(&size_buf, entry.size);
    const cls: []const u8 = if (entry.is_dir) "dir" else "file";

    try writer.print("<li><span class=\"{s}\">{s}</span> <span class=\"size\">[{s}]</span>\n", .{
        cls,
        entry.name,
        size_str,
    });

    if (!entry.is_dir) return;

    try writer.writeAll("<ul>\n");
    for (entry.children.items) |child| {
        try write_tree_html(writer, child);
    }
    try writer.writeAll("</ul>\n</li>\n");
}

fn write_html(io: Io, entry: Entry) !void {
    const path = "treemap.html";
    const file = try Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);

    var buf: [4096]u8 = undefined;
    var writer = file.writer(io, &buf);
    const w = &writer.interface;
    try write_html_header(w, entry.name);
    try w.writeAll("<h1>treemap</h1>\n");
    var size_buf: [64]u8 = undefined;
    const size_str = try format_size(&size_buf, entry.size);
    try w.print("<p>{s} - total: {s}</p>\n", .{ entry.name, size_str });

    if (entry.children.items.len > 0) {
        try w.writeAll("<h2>size distribution</h2>\n<div class=\"chart-wrap\">\n<div>\n");
        try write_pie_chart(w, entry);
        try w.writeAll("</div>\n");
        try write_legend(w, entry);
        try w.writeAll("</div>\n");
    }

    try w.writeAll("<h2>tree</h2>\n<ul>\n");
    for (entry.children.items) |child| {
        try write_tree_html(w, child);
    }
    try w.writeAll("</ul>\n");
    try write_html_footer(w);
    try w.flush();

    var owbuf: [4096]u8 = undefined;
    var out_writer = Io.File.stdout().writer(io, &owbuf);
    try out_writer.interface.print("wrote {s}\n", .{path});
    try out_writer.interface.flush();
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    const opts = parse_args(io, init.minimal.args);

    const dir = try Io.Dir.cwd().openDir(io, opts.path, .{ .iterate = true });
    defer dir.close(io);

    var path_buf: [max_path]u8 = undefined;
    const path = path_buf[0..try dir.realPath(io, &path_buf)];

    const root = try walk_dir(arena, io, dir, Io.Dir.path.basename(path), device_id(dir));
    if (opts.html) {
        try write_html(io, root);
    } else {
        try write_text(arena, io, path, root);
    }
}

test "format_size bytes" {
    var buf: [64]u8 = undefined;
    const result = try format_size(&buf, 512);
    try std.testing.expectEqualStrings("512 B", result);
}

test "format_size kb" {
    var buf: [64]u8 = undefined;
    const result = try format_size(&buf, 1536);
    try std.testing.expectEqualStrings("1.50 KB", result);
}

test "format_size mb" {
    var buf: [64]u8 = undefined;
    const result = try format_size(&buf, 1024 * 1024);
    try std.testing.expectEqualStrings("1.00 MB", result);
}

test "format_size gb" {
    var buf: [64]u8 = undefined;
    const result = try format_size(&buf, 1024 * 1024 * 1024);
    try std.testing.expectEqualStrings("1.00 GB", result);
}

test "get_color deterministic" {
    const c1 = get_color("test");
    const c2 = get_color("test");
    try std.testing.expectEqualStrings(c1, c2);
}
