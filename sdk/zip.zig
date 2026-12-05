const std = @import("std");
const Io = std.Io;
const zip = std.zip;

const Entry = struct {
    path: []const u8,
    directory: bool,

    fn lessThan(_: void, a: Entry, b: Entry) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    std.debug.assert(args.len == 5);
    const cwd = Io.Dir.cwd();
    const source = try cwd.openDir(io, args[1], .{ .iterate = true });
    defer source.close(io);
    var walker = try source.walk(gpa);
    defer walker.deinit();

    var entries: std.ArrayList(Entry) = .empty;
    try entries.append(gpa, .{ .path = "", .directory = true });
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file and entry.kind != .directory)
            return error.UnsupportedArchiveEntry;
        try entries.append(gpa, .{
            .path = try gpa.dupe(u8, entry.path),
            .directory = entry.kind == .directory,
        });
    }
    if (entries.items.len >= std.math.maxInt(u16)) return error.Zip64Required;
    const count: u16 = @intCast(entries.items.len);
    std.mem.sort(Entry, entries.items, {}, Entry.lessThan);

    const output = try cwd.createFile(io, args[4], .{});
    errdefer cwd.deleteFile(io, args[4]) catch {};
    defer output.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var out = output.writer(io, &buffer);
    var central: Io.Writer.Allocating = .init(gpa);
    for (entries.items) |entry| {
        const suffix = if (entry.directory and entry.path.len != 0) "/" else "";
        const name = try std.fmt.allocPrint(gpa, "{s}/{s}{s}", .{
            args[2], entry.path, suffix,
        });
        std.mem.replaceScalar(u8, name, std.fs.path.sep, '/');
        if (!std.unicode.utf8ValidateSlice(name) or
            std.mem.indexOfScalar(u8, name, '\\') != null)
            return error.InvalidZipPath;
        const executable = std.mem.eql(u8, name[args[2].len + 1 ..], args[3]);
        try writeEntry(&out, &central.writer, source, entry, name, executable);
    }
    const centralOffset = try zipSize(out.logicalPos());
    const directory = central.written();
    _ = try zipSize(out.logicalPos() + directory.len + @sizeOf(zip.EndRecord));
    try out.interface.writeAll(directory);
    try out.interface.writeStruct(@as(zip.EndRecord, .{
        .signature = zip.end_record_sig,
        .disk_number = 0,
        .central_directory_disk_number = 0,
        .record_count_disk = count,
        .record_count_total = count,
        .central_directory_size = try zipSize(directory.len),
        .central_directory_offset = centralOffset,
        .comment_len = 0,
    }), .little);
    try out.flush();
}

fn writeEntry(
    out: *Io.File.Writer,
    central: *Io.Writer,
    source: Io.Dir,
    entry: Entry,
    name: []const u8,
    executable: bool,
) !void {
    const nameLen = std.math.cast(u16, name.len) orelse return error.ZipPathTooLong;
    const offset = try zipSize(out.logicalPos());
    const header: zip.LocalFileHeader = .{
        .signature = zip.local_file_header_sig,
        .version_needed_to_extract = 20,
        .flags = @bitCast(@as(u16, 1 << 11)), // UTF-8 文件名。
        .compression_method = if (entry.directory) .store else .deflate,
        .last_modification_time = 0,
        .last_modification_date = (1 << 5) | 1, // 固定为 1980-01-01。
        .crc32 = 0,
        .compressed_size = 0,
        .uncompressed_size = 0,
        .filename_len = nameLen,
        .extra_len = 0,
    };
    try out.interface.writeStruct(header, .little);
    try out.interface.writeAll(name);
    const dataOffset = out.logicalPos();
    const data = if (entry.directory)
        FileData{ .mode = 0o40755, .size = 0, .crc = 0 }
    else
        try deflateFile(out, source, entry.path, executable);
    const compressedSize = try zipSize(out.logicalPos() - dataOffset);
    if (!entry.directory) {
        var fields: [12]u8 = undefined;
        std.mem.writeInt(u32, fields[0..4], data.crc, .little);
        std.mem.writeInt(u32, fields[4..8], compressedSize, .little);
        std.mem.writeInt(u32, fields[8..12], data.size, .little);
        try out.flush();
        const fieldOffset = @as(u64, offset) + @offsetOf(zip.LocalFileHeader, "crc32");
        try out.file.writePositionalAll(out.io, &fields, fieldOffset);
    }
    const directoryFlag: u32 = if (entry.directory) 0x10 else 0;
    try central.writeStruct(@as(zip.CentralDirectoryFileHeader, .{
        .signature = zip.central_file_header_sig,
        .version_made_by = (3 << 8) | 20, // Unix 文件属性。
        .version_needed_to_extract = header.version_needed_to_extract,
        .flags = header.flags,
        .compression_method = header.compression_method,
        .last_modification_time = header.last_modification_time,
        .last_modification_date = header.last_modification_date,
        .crc32 = data.crc,
        .compressed_size = compressedSize,
        .uncompressed_size = data.size,
        .filename_len = nameLen,
        .extra_len = 0,
        .comment_len = 0,
        .disk_number = 0,
        .internal_file_attributes = 0,
        .external_file_attributes = (@as(u32, data.mode) << 16) | directoryFlag,
        .local_file_header_offset = offset,
    }), .little);
    try central.writeAll(name);
}

const FileData = struct { mode: u16, size: u32, crc: u32 };

fn deflateFile(
    out: *Io.File.Writer,
    source: Io.Dir,
    path: []const u8,
    executable: bool,
) !FileData {
    const io = out.io;
    const file = try source.openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    const size = try zipSize(stat.size);
    const permissions: u16 = if (Io.File.Permissions.has_executable_bit)
        @intCast(stat.permissions.toMode() & 0o777)
    else
        0o644;
    const execBits: u16 = if (executable) 0o111 else 0;

    const flate = std.compress.flate;
    var window: [flate.max_window_len]u8 = undefined;
    var encoder: flate.Compress = try .init(&out.interface, &window, .raw, .default);
    var reader = file.reader(io, &.{});
    var crc = std.hash.Crc32.init();
    var scratch: [64 * 1024]u8 = undefined;
    var remaining = size;
    while (remaining != 0) {
        const bytes = scratch[0..@min(remaining, scratch.len)];
        try reader.interface.readSliceAll(bytes);
        crc.update(bytes);
        try encoder.writer.writeAll(bytes);
        remaining -= @intCast(bytes.len);
    }
    try encoder.finish();
    const mode = 0o100000 | permissions | execBits;
    return .{ .mode = mode, .size = size, .crc = crc.final() };
}

fn zipSize(size: u64) !u32 {
    if (size >= std.math.maxInt(u32)) return error.Zip64Required;
    return @intCast(size);
}
