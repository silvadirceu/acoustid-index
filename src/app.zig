const std = @import("std");

const Index = @import("Index.zig");
const Change = @import("change.zig").Change;
const SearchResults = @import("common.zig").SearchResults;
const Scheduler = @import("utils/Scheduler.zig");

// fn loadData(allocator: std.mem.Allocator, dir_path: []const u8) ![]Change {
//     var changes = std.ArrayList(Change).init(allocator);

//     var fs = try std.fs.cwd().openDir(dir_path, .{ .iterate = true });
//     defer fs.close();

//     var it = fs.iterate();
//     var i: u32 = 0;

//     while (try it.next()) |entry| {
//         if (!std.mem.endsWith(u8, entry.name, ".bin")) continue;

//         const file = try fs.openFile(entry.name, .{});
//         defer file.close();

//         const file_size = try file.getEndPos();
//         if (file_size % @sizeOf(u32) != 0) return error.InvalidHashFile;

//         const count = file_size / @sizeOf(u32);

//         const buf = try allocator.alloc(u32, count);
//         const bytes = @as([*]u8, @ptrCast(buf))[0..file_size];

//         _ = try file.readAll(bytes);

//         try changes.append(.{
//             .insert = .{
//                 .id = i,
//                 .hashes = buf,
//             },
//         });

//         i += 1;
//     }

//     return changes.toOwnedSlice();
// }

fn loadData(allocator: std.mem.Allocator, dir_path: []const u8) ![]Change {
    const fs = std.fs;
    var cwd = fs.cwd();
    var dir = try cwd.openDir(dir_path, .{ .iterate = true });
    defer dir.close();

    var changes = std.ArrayList(Change).init(allocator);

    var it = dir.iterate();
    while (try it.next()) |entry| {
        if (entry.kind != .file) continue;

        const file_path = try std.fs.path.join(allocator, &.{ dir_path, entry.name });
        defer allocator.free(file_path);

        var file = try cwd.openFile(file_path, .{});
        defer file.close();

        const file_size = try file.getEndPos();
        if (file_size % @sizeOf(u32) != 0) {
            std.debug.print("Arquivo {s} não é múltiplo de 4 bytes, ignorado.\n", .{entry.name});
            continue;
        }

        const num_hashes = file_size / @sizeOf(u32);
        const hashes = try allocator.alloc(u32, num_hashes);

        const read_bytes = try file.readAll(std.mem.sliceAsBytes(hashes));
        if (read_bytes != file_size) {
            return error.FileReadError;
        }
        const id_value = try std.fmt.parseInt(u32, entry.name, 10);

        try changes.append(.{
            .insert = .{
                .id = id_value,
                .hashes = hashes,
            },
        });
    }

    return changes.toOwnedSlice();
}

pub fn main() !void {
    const gpa = std.heap.page_allocator;

    const input_dir = "/home/luiz/repositories/acoustid-index/hashes";
    const query_dir = "/home/luiz/repositories/acoustid-index/queries";
    const output_path = "results.txt";

    var scheduler = Scheduler.init(gpa);
    defer scheduler.deinit();
    try scheduler.start(2);

    var tmp_dir = try std.fs.cwd().makeOpenPath("zig_index", .{});
    defer tmp_dir.close();

    var index = try Index.init(gpa, &scheduler, tmp_dir, "idx", .{});
    defer index.deinit();
    try index.open(true);

    const changes = try loadData(gpa, input_dir);
    std.debug.print("Carregados {} hashes (referência)\n", .{changes.len});
    defer {
        for (changes) |c| gpa.free(c.insert.hashes);
        gpa.free(changes);
    }
    try index.update(changes);

    const queries = try loadData(gpa, query_dir);
    std.debug.print("Carregados {} hashes (queries)\n", .{queries.len});
    defer {
        for (queries) |q| gpa.free(q.insert.hashes);
        gpa.free(queries);
    }

    var output_file = try std.fs.cwd().createFile(output_path, .{ .truncate = true });
    defer output_file.close();

    var writer = output_file.writer();

    for (queries) |query| {
        var collector = SearchResults.init(gpa, .{});
        defer collector.deinit();

        try index.search(@constCast(query.insert.hashes), &collector, .{});
        const results = collector.getResults();

        // Escreve: query_XXXX: [(...), (...)]
        try writer.print("query_{any}: [", .{query.insert.id});

        var first = true;
        for (results) |r| {
            if (!first) {
                try writer.writeAll(", ");
            } else {
                first = false;
            }
            try writer.print("('ref_{any}', {d})", .{ r.id, r.score });
        }

        try writer.writeAll("]\n");
    }

    std.debug.print("Resultados salvos em {s}\n", .{output_path});
}
