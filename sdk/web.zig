const std = @import("std");
const sokol = @import("sokol");

// 注册安装命令，与 Web 链接共用引擎实际使用的 Emscripten 依赖。
pub fn installEmsdk(b: *std.Build, dep: *std.Build.Dependency) void {
    const sokolModule = dep.module("zhu").import_table.get("sokol").?;
    const emsdk = sokolModule.owner.dependency("emsdk", .{});
    const install = sokol.emSdkInstallStep(b, emsdk, .{});
    b.step("install-emsdk", "Install Emscripten SDK").dependOn(install);
}

// 游戏提供模块和页面配置，目标与优化方式直接取自模块。
pub const WebOptions = struct {
    name: []const u8,
    root_module: *std.Build.Module,
    shell: ?std.Build.LazyPath = null, // 模板文件名用作入口名，默认为 index.html。
    assets: ?std.Build.LazyPath = null, // 安装到 Web 输出目录的 assets/。
    extra_args: []const []const u8 = &.{}, // 额外传给 Emscripten 的链接参数。
    hash: bool = true, // 为 JS、Wasm 和资源 URL 添加内容哈希。
};

// 构建游戏静态库，再链接并安装 HTML、JS 和 Wasm。
pub fn buildWeb(
    b: *std.Build,
    dep: *std.Build.Dependency,
    options: WebOptions,
) !*std.Build.Step {
    const mod = options.root_module;
    const target = mod.resolved_target.?;
    if (target.result.os.tag != .emscripten)
        return error.ExpectedEmscriptenTarget;
    // 使用引擎实际导入的 Sokol，保证编译和链接使用同一份 Emscripten。
    const sokolModule = dep.module("zhu").import_table.get("sokol").?;
    const emsdk = sokolModule.owner.dependency("emsdk", .{});
    const lib = b.addLibrary(.{
        .name = options.name,
        .linkage = .static,
        .root_module = mod,
    });
    const install = try sokol.emLinkStep(b, .{
        .target = target,
        .optimize = mod.optimize,
        .lib_main = lib,
        .emsdk = emsdk,
        .use_webgl2 = true,
        .use_emmalloc = true,
        // TODO: Zig 修复未使用的 std.Io 函数保留问题后，再关闭文件系统。
        // https://codeberg.org/ziglang/zig/issues/31421
        .use_filesystem = true,
        .shell_file_path = options.shell,
        .js_libraries = &.{dep.path("src/internal/web.js")},
        // 显式保留 Zig 导出给 JS 的回调，再合入应用的链接参数。
        .extra_args = try std.mem.concat(b.allocator, []const u8, &.{
            &.{
                "-Wl,--export=zhu_text_code",
                "-Wl,--export=zhu_fetch_done",
                "-Wl,--export=zhu_fetch_alloc",
            },
            options.extra_args,
        }),
    });
    if (options.assets) |dir| {
        const assets = b.addInstallDirectory(.{
            .source_dir = dir,
            .install_dir = .prefix,
            .install_subdir = "web/assets",
        });
        install.step.dependOn(&assets.step);
    }
    // 链接器按应用名生成 HTML，入口由宿主工具按模板文件名安装。
    const linkedHtmlName = b.fmt("{s}.html", .{options.name});
    const linkedHtml = install.options.source_dir.path(b, linkedHtmlName);
    install.options.exclude_extensions = &.{".html"};

    const config = b.addOptions();
    config.addOption([]const u8, "name", options.name);
    config.addOption(bool, "hash", options.hash);
    const tool = b.addExecutable(.{
        .name = "zhuyu-web-output",
        .root_module = b.createModule(.{
            .root_source_file = dep.path("sdk/web.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    tool.root_module.addOptions("options", config);
    const run = b.addRunArtifact(tool);
    run.setCwd(.{ .relative = .{ .base = .install_prefix } });
    run.addFileArg(linkedHtml);
    if (options.shell) |shell| run.addFileArg(shell) else run.addArg("");
    if (options.hash) {
        if (options.assets) |dir| run.addDirectoryArg(dir);
    }
    run.has_side_effects = true;
    run.step.dependOn(&install.step);
    return &run.step;
}

// 安装入口 HTML，按需为 JS、Wasm 和资源 URL 写入哈希。
pub fn main(init: std.process.Init) !void {
    const config = @import("options");
    const io = init.io;
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    std.debug.assert(args.len == 3 or (config.hash and args.len == 4));

    const name = config.name;
    const linkedHtml = args[1];
    const shell = args[2];
    const htmlName = if (shell.len == 0) "index.html" else std.fs.path.basename(shell);

    const cwd = std.Io.Dir.cwd();
    var dir = try cwd.openDir(io, "web", .{ .iterate = true });
    defer dir.close(io);
    if (!config.hash) {
        try cwd.copyFile(linkedHtml, dir, htmlName, io, .{});
        return;
    }

    const wasmName = try std.fmt.allocPrint(gpa, "{s}.wasm", .{name});
    const jsName = try std.fmt.allocPrint(gpa, "{s}.js", .{name});

    const wasmHash = try hashFile(io, dir, wasmName);
    const jsHash = try hashFile(io, dir, jsName);
    const hashedWasm = try std.fmt.allocPrint(gpa, "{s}.{x:0>16}.wasm", .{
        name,
        wasmHash,
    });
    const hashedJs = try std.fmt.allocPrint(gpa, "{s}.{x:0>16}.js", .{
        name,
        jsHash,
    });

    const html = try cwd.readFileAlloc(io, linkedHtml, gpa, .unlimited);
    const script = findScript(html, jsName) orelse return error.ScriptTagNotFound;
    const hashes = if (args.len == 4) try assetHashes(io, gpa, args[3]) else "[]";
    const hook = try std.fmt.allocPrint(
        gpa,
        "<script>Module=globalThis.Module||{{}};" ++
            "Module.locateFile=(p,d)=>(d||\"\")+" ++
            "(p===\"{s}\"?\"{s}\":p);" ++
            "Module[\"zhu_asset_hashes\"]=new Map({s});</script>\n    ",
        .{ wasmName, hashedWasm, hashes },
    );
    const nextHtml = try std.mem.concat(gpa, u8, &.{
        html[0..script.tag],
        hook,
        html[script.tag..script.src],
        hashedJs,
        html[script.src + jsName.len ..],
    });
    const prefix = try std.fmt.allocPrint(gpa, "{s}.", .{name});

    // 新引用生效前保留原文件，避免打包失败时 HTML 指向不存在的文件。
    try dir.copyFile(wasmName, dir, hashedWasm, io, .{});
    try dir.copyFile(jsName, dir, hashedJs, io, .{});
    var entryHtml = try dir.createFileAtomic(io, htmlName, .{ .replace = true });
    defer entryHtml.deinit(io);
    try entryHtml.file.writeStreamingAll(io, nextHtml);
    try entryHtml.replace(io);

    // 新页面生效后清理原文件和旧的哈希产物。
    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.startsWith(u8, entry.name, prefix)) continue;
        const isWasm = std.mem.endsWith(u8, entry.name, ".wasm");
        const isJs = std.mem.endsWith(u8, entry.name, ".js");
        if (!isWasm and !isJs) continue;
        if (std.mem.eql(u8, entry.name, hashedWasm) or
            std.mem.eql(u8, entry.name, hashedJs)) continue;
        try dir.deleteFile(io, entry.name);
    }
}

const Script = struct { tag: usize, src: usize };

fn findScript(html: []const u8, jsName: []const u8) ?Script {
    var pos: usize = 0;
    while (std.mem.findScalarPos(u8, html, pos, '<')) |tag| {
        pos = tag + 1;
        if (std.mem.startsWith(u8, html[pos..], "!--")) {
            const end = std.mem.findPos(u8, html, pos + 3, "-->") orelse return null;
            pos = end + 3;
            continue;
        }

        const attrs = pos + "script".len;
        if (attrs >= html.len or !std.ascii.eqlIgnoreCase(html[pos..attrs], "script"))
            continue;
        if (html[attrs] != '>' and !std.ascii.isWhitespace(html[attrs])) continue;
        pos = attrs;

        var src: ?usize = null;
        while (pos < html.len) {
            while (pos < html.len and std.ascii.isWhitespace(html[pos])) pos += 1;
            if (pos == html.len or html[pos] == '>') break;

            const start = pos;
            while (pos < html.len and html[pos] != '=' and html[pos] != '>' and
                !std.ascii.isWhitespace(html[pos])) pos += 1;
            const attr = html[start..pos];
            while (pos < html.len and std.ascii.isWhitespace(html[pos])) pos += 1;
            if (pos == html.len or html[pos] != '=') continue;
            pos += 1;
            while (pos < html.len and std.ascii.isWhitespace(html[pos])) pos += 1;
            if (pos == html.len) return null;

            const quote = html[pos];
            const quoted = quote == '"' or quote == '\'';
            if (quoted) pos += 1;
            const value = pos;
            if (quoted) {
                pos = std.mem.findScalarPos(u8, html, pos, quote) orelse return null;
            } else {
                while (pos < html.len and html[pos] != '>' and
                    !std.ascii.isWhitespace(html[pos])) pos += 1;
            }
            if (std.ascii.eqlIgnoreCase(attr, "src") and
                std.mem.eql(u8, html[value..pos], jsName)) src = value;
            if (quoted) pos += 1;
        }
        if (pos == html.len) return null;
        if (src) |value| return .{ .tag = tag, .src = value };

        // 内联脚本中的字符串不参与标签匹配。
        while (std.ascii.findIgnoreCasePos(html, pos, "</script")) |end| {
            pos = end + "</script".len;
            if (pos < html.len and (html[pos] == '>' or std.ascii.isWhitespace(html[pos])))
                break;
        } else return null;
    }
    return null;
}

fn assetHashes(io: std.Io, gpa: std.mem.Allocator, source: []const u8) ![]const u8 {
    var dir = try std.Io.Dir.cwd().openDir(io, source, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(gpa);
    defer walker.deinit();

    var paths: std.ArrayList([]u8) = .empty;
    while (try walker.next(io)) |entry| {
        if (entry.kind == .file) try paths.append(gpa, try gpa.dupe(u8, entry.path));
    }
    std.mem.sort([]u8, paths.items, {}, pathLessThan);

    var output: std.Io.Writer.Allocating = .init(gpa);
    var json: std.json.Stringify = .{ .writer = &output.writer };
    try json.beginArray();
    const sep = std.fs.path.sep;
    for (paths.items) |path| {
        const hash = try hashFile(io, dir, path);
        if (sep != '/') std.mem.replaceScalar(u8, path, sep, '/');
        var buf: [16]u8 = undefined;
        const hex = std.fmt.bufPrint(&buf, "{x:0>16}", .{hash}) catch unreachable;
        try json.write([2][]const u8{ path, hex });
    }
    try json.endArray();
    // 防止文件名中的 < 被 HTML 当成脚本标签的一部分。
    return std.mem.replaceOwned(u8, gpa, output.written(), "<", "\\u003c");
}

fn pathLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn hashFile(io: std.Io, dir: std.Io.Dir, path: []const u8) !u64 {
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    var buf: [64 * 1024]u8 = undefined;
    var input = file.reader(io, &buf);
    var hash: std.hash.Wyhash = .init(0);
    while (true) {
        const bytes = input.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return input.err.?,
        };
        hash.update(bytes);
        input.interface.toss(bytes.len);
    }
    return hash.final();
}

test "find the generated script with quoted or bare src" {
    const jsName = "demo.js";
    const prefix = "<!-- <script src=demo.js></script> -->" ++
        "<script>const tag = '<script src=demo.js>';</script >" ++
        "<script data-src=demo.js src=demo.js.map></script>";
    const tags = [_][]const u8{
        "<script async src=\"demo.js\"></script>",
        "<script async src = 'demo.js'></script>",
        "<script async src=demo.js></script>",
    };
    try std.testing.expect(findScript(prefix, jsName) == null);
    for (tags) |tag| {
        const html = try std.mem.concat(std.testing.allocator, u8, &.{ prefix, tag });
        defer std.testing.allocator.free(html);
        const script = findScript(html, jsName).?;
        try std.testing.expectEqual(prefix.len, script.tag);
        try std.testing.expectEqualStrings(jsName, html[script.src..][0..jsName.len]);
    }
}
