const std = @import("std");

const Index = @import("Index.zig");
const Change = @import("change.zig").Change;
const SearchResults = @import("common.zig").SearchResults;
const Scheduler = @import("utils/Scheduler.zig");

fn loadData(allocator: std.mem.Allocator, dir_path: []const u8) ![]Change {
    var changes = std.ArrayList(Change).init(allocator);

    var fs = try std.fs.cwd().openDir(dir_path, .{ .iterate = true });
    defer fs.close();

    var it = fs.iterate();
    var i: u32 = 0;

    while (try it.next()) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".bin")) continue;

        const file = try fs.openFile(entry.name, .{});
        defer file.close();

        const file_size = try file.getEndPos();
        if (file_size % @sizeOf(u32) != 0) return error.InvalidHashFile;

        const count = file_size / @sizeOf(u32);

        const buf = try allocator.alloc(u32, count);
        const bytes = @as([*]u8, @ptrCast(buf))[0..file_size];

        _ = try file.readAll(bytes);

        try changes.append(.{
            .insert = .{
                .id = i,
                .hashes = buf,
            },
        });

        i += 1;
    }

    return changes.toOwnedSlice();
}

pub fn main() !void {
    const gpa = std.heap.page_allocator;

    const args = try std.process.argsAlloc(gpa);
    defer std.process.argsFree(gpa, args);

    // if (args.len < 2) {
    //     std.debug.print("Uso: {s} <caminho_dos_binários>\n", .{args[0]});
    //     return;
    // }

    const input_dir = "/home/luiz/repositories/acoustid-index/hashes";

    var scheduler = Scheduler.init(gpa);
    defer scheduler.deinit();

    try scheduler.start(2);

    var tmp_dir = try std.fs.cwd().makeOpenPath("zig_index", .{});
    defer tmp_dir.close();

    var index = try Index.init(gpa, &scheduler, tmp_dir, "idx", .{});
    defer index.deinit();

    try index.open(true);

    const changes = try loadData(gpa, input_dir);
    std.debug.print("Carregados {} hashes\n", .{changes.len});
    defer {
        for (changes) |c| {
            gpa.free(c.insert.hashes);
        }
        gpa.free(changes);
    }

    try index.update(changes);

    // Escolhe um dos conjuntos de hashes para buscar
    if (changes.len > 0) {
        const query_path = "/home/luiz/repositories/acoustid-index/queries";
        const changes_query = try loadData(gpa, query_path);
        std.debug.print("Carregados {} hashes\n", .{changes.len});

        var collector = SearchResults.init(gpa, .{});
        defer collector.deinit();

        try index.search(@constCast(changes_query[0].insert.hashes), &collector, .{});

        const results = collector.getResults();
        for (results) |r| {
            std.debug.print("Encontrado id={} com score={}\n", .{ r.id, r.score });
        }
    }
}
