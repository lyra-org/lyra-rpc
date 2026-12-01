// This Source Code Form is subject to the terms of the Lyra Public License,
// v1.0. If a copy of the Lyra Public License was not distributed with this
// file, You can obtain one here:
// www.meshiplaw.com/lyra.

//! Entry point. Parses the command line, loads the config, then polls Lyra
//! and mirrors its playback into Discord until interrupted.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

const App = @import("App.zig");
const Config = @import("Config.zig");
const discord = @import("discord.zig");

const Io = std.Io;

const log = std.log.scoped(.main);

pub const std_options: std.Options = .{
    .log_level = switch (builtin.mode) {
        .debug => .debug,
        else => .info,
    },
};

const usage =
    \\Usage: lyra-rpc [options]
    \\
    \\Shows the track playing in Lyra as Discord rich presence.
    \\
    \\Options:
    \\  -c, --config <path>  Read the config from <path> instead of the default location
    \\  -h, --help           Print this help and exit
    \\  -V, --version        Print the version and exit
    \\
;

/// Set by the signal handler; the poll loop checks it between sleeps.
var shutdown_requested: std.atomic.Value(bool) = .init(false);

const shutdown_poll_interval: Io.Duration = .fromMilliseconds(100);

const Command = union(enum) {
    /// Holds the `--config` path, if any.
    run: ?[]const u8,
    help,
    version,
};

const ParseArgsError = error{ UnknownArgument, MissingConfigPath };

/// `args` excludes the program name. On error, `bad_arg` is the offending argument.
fn parseArgs(args: []const []const u8, bad_arg: *[]const u8) ParseArgsError!Command {
    var config_path: ?[]const u8 = null;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        bad_arg.* = arg;
        if (eql(arg, "-h") or eql(arg, "--help")) return .help;
        if (eql(arg, "-V") or eql(arg, "--version")) return .version;
        if (eql(arg, "-c") or eql(arg, "--config")) {
            index += 1;
            if (index == args.len or args[index].len == 0) return error.MissingConfigPath;
            config_path = args[index];
        } else if (std.mem.startsWith(u8, arg, "--config=")) {
            config_path = arg["--config=".len..];
            if (config_path.?.len == 0) return error.MissingConfigPath;
        } else {
            return error.UnknownArgument;
        }
    }
    return .{ .run = config_path };
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    if (build_options.windowless) redirectOutputToLogFile(init.io, arena, init.environ_map);

    const args = try init.minimal.args.toSlice(arena);
    var bad_arg: []const u8 = "";
    const command = parseArgs(if (args.len > 0) args[1..] else args, &bad_arg) catch |err| {
        switch (err) {
            error.UnknownArgument => log.err("unknown argument {s}, see --help", .{bad_arg}),
            error.MissingConfigPath => log.err("{s} requires a path", .{bad_arg}),
        }
        std.process.exit(2);
    };
    const explicit_config_path = switch (command) {
        .run => |path| path,
        .help => return writeStdout(init.io, usage),
        .version => return writeStdout(init.io, "lyra-rpc " ++ build_options.version ++ "\n"),
    };

    const config = try loadConfig(arena, init.io, init.environ_map, explicit_config_path);

    var app = try App.init(init.gpa, init.io, init.environ_map, config);
    defer app.deinit();

    installSignalHandlers();
    log.info("rich presence is running, press Ctrl+C to exit", .{});

    app.poll();
    while (!shutdown_requested.load(.seq_cst)) {
        sleepUntilNextPoll(init.io, config.poll_interval_sec);
        if (shutdown_requested.load(.seq_cst)) break;
        app.poll();
    }
    log.info("shutting down", .{});
}

/// Uses defaults when no file exists at the default path. An explicit path must exist.
fn loadConfig(
    arena: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    explicit_path: ?[]const u8,
) !Config {
    const path = explicit_path orelse Config.defaultPath(arena, environ_map) catch |err| {
        if (err == error.ConfigDirNotFound) {
            log.err("could not locate the user config directory, pass --config <path>", .{});
        }
        return err;
    };

    const loaded = Config.load(arena, io, path) catch |err| {
        switch (err) {
            error.MissingImgurClientId => log.err(
                "images.imgur_client_id is required when images.uploader is \"imgur\" path={s}",
                .{path},
            ),
            error.InvalidPresenceTemplate => log.err(
                "presence templates contain an unknown placeholder or an unclosed brace path={s}",
                .{path},
            ),
            else => log.err("failed to load config path={s} err={}", .{ path, err }),
        }
        return err;
    };

    if (loaded) |config| {
        log.info("loaded config path={s}", .{path});
        return config;
    }
    if (explicit_path != null) {
        log.err("config file not found path={s}", .{path});
        return error.FileNotFound;
    }
    log.info("no config file, using defaults path={s}", .{path});
    return .{};
}

fn writeStdout(io: Io, bytes: []const u8) void {
    var writer = Io.File.stdout().writerStreaming(io, &.{});
    writer.interface.writeAll(bytes) catch {};
}

/// The windowless build has no console, so stdout and stderr, which carry
/// logs, panics and error traces, go to `%LOCALAPPDATA%\lyra-rpc\lyra-rpc.log`.
/// The file is truncated on each start.
fn redirectOutputToLogFile(io: Io, arena: std.mem.Allocator, environ_map: *const std.process.Environ.Map) void {
    comptime std.debug.assert(builtin.target.os.tag == .windows);
    const base = environ_map.get("LOCALAPPDATA") orelse return;
    const dir_path = Io.Dir.path.join(arena, &.{ base, Config.dir_name }) catch return;
    Io.Dir.cwd().createDirPath(io, dir_path) catch return;
    const log_path = Io.Dir.path.join(arena, &.{ dir_path, "lyra-rpc.log" }) catch return;
    const file = Io.Dir.cwd().createFile(io, log_path, .{}) catch return;

    // Equivalent to SetStdHandle, which std does not bind. This must run
    // before the first write, since std caches the stderr handle on first use.
    const params = std.os.windows.peb().ProcessParameters;
    params.hStdOutput = file.handle;
    params.hStdError = file.handle;
}

/// Short sleeps keep shutdown responsive.
fn sleepUntilNextPoll(io: Io, seconds: u32) void {
    var remaining: Io.Duration = .fromSeconds(seconds);
    while (remaining.nanoseconds > 0 and !shutdown_requested.load(.seq_cst)) {
        const step: Io.Duration = .{ .nanoseconds = @min(remaining.nanoseconds, shutdown_poll_interval.nanoseconds) };
        Io.sleep(io, step, .awake) catch return;
        remaining.nanoseconds -= step.nanoseconds;
    }
}

fn installSignalHandlers() void {
    switch (builtin.target.os.tag) {
        .windows => return,
        else => {
            const act: std.posix.Sigaction = .{
                .handler = .{ .handler = shutdownSignalHandler },
                .mask = std.posix.sigemptyset(),
                .flags = 0,
            };
            std.posix.sigaction(.INT, &act, null);
            std.posix.sigaction(.TERM, &act, null);
        },
    }
}

fn shutdownSignalHandler(_: std.posix.SIG) callconv(.c) void {
    shutdown_requested.store(true, .seq_cst);
}

test parseArgs {
    var bad_arg: []const u8 = "";

    try std.testing.expectEqual(Command{ .run = null }, try parseArgs(&.{}, &bad_arg));
    try std.testing.expectEqual(Command.help, try parseArgs(&.{"--help"}, &bad_arg));
    try std.testing.expectEqual(Command.version, try parseArgs(&.{"-V"}, &bad_arg));

    const short = try parseArgs(&.{ "-c", "a.json" }, &bad_arg);
    try std.testing.expectEqualStrings("a.json", short.run.?);
    const equals = try parseArgs(&.{"--config=b.json"}, &bad_arg);
    try std.testing.expectEqualStrings("b.json", equals.run.?);

    try std.testing.expectError(error.MissingConfigPath, parseArgs(&.{"--config"}, &bad_arg));
    try std.testing.expectEqualStrings("--config", bad_arg);
    try std.testing.expectError(error.MissingConfigPath, parseArgs(&.{"--config="}, &bad_arg));
    try std.testing.expectError(error.UnknownArgument, parseArgs(&.{ "-c", "a.json", "--verbose" }, &bad_arg));
    try std.testing.expectEqualStrings("--verbose", bad_arg);
}

test {
    // `zig build test` reports any stderr output as a failed command,
    // so keep log output down to errors while testing.
    std.testing.log_level = .err;
    _ = App;
    _ = Config;
    _ = discord;
    _ = @import("lyra.zig");
    _ = @import("presence.zig");
}
