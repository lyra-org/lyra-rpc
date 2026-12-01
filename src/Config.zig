// This Source Code Form is subject to the terms of the Lyra Public License,
// v1.0. If a copy of the Lyra Public License was not distributed with this
// file, You can obtain one here:
// www.meshiplaw.com/lyra.

//! User configuration, read from a JSON file. Every field has a default,
//! so a missing file or a partial one is valid.

const Config = @This();

const std = @import("std");
const builtin = @import("builtin");
const presencepkg = @import("presence.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const max_config_bytes = 1024 * 1024;

/// Directory name under the platform's per-user config and data folders.
pub const dir_name = "lyra-rpc";

/// A trailing slash is tolerated.
base_url: []const u8 = "http://localhost:4746",

/// Empty disables the Authorization header.
auth_token: []const u8 = "",

poll_interval_sec: u32 = 5,

images: Images = .{},

presence: Presence = .{},

pub const Uploader = enum {
    none,
    litterbox,
    imgur,
};

pub const Images = struct {
    uploader: Uploader = .none,

    /// Required when `uploader` is `.imgur`.
    imgur_client_id: []const u8 = "",
};

pub const Presence = struct {
    title: []const u8 = "{track.title}",

    subtitle: []const u8 = "{release.title} ({release.year})",

    /// Third line and large image hover text.
    image_text: []const u8 = "{artists}",

    list_separator: []const u8 = ", ",
};

pub const ValidateError = error{MissingImgurClientId} || presencepkg.TemplateError;

pub const LoadError = Io.Dir.ReadFileAllocError ||
    std.json.ParseError(std.json.Scanner) ||
    ValidateError;

pub const PathError = Allocator.Error || error{ConfigDirNotFound};

/// The per-user config file:
/// - Linux and BSDs: `$XDG_CONFIG_HOME/lyra-rpc/config.json`, falling back to
///   `$HOME/.config/lyra-rpc/config.json`
/// - macOS: `$HOME/Library/Application Support/lyra-rpc/config.json`
/// - Windows: `%APPDATA%\lyra-rpc\config.json`
pub fn defaultPath(alloc: Allocator, environ_map: *const std.process.Environ.Map) PathError![]u8 {
    const file_name = "config.json";
    switch (builtin.target.os.tag) {
        .windows => {
            const base = nonEmpty(environ_map.get("APPDATA")) orelse return error.ConfigDirNotFound;
            return Io.Dir.path.join(alloc, &.{ base, dir_name, file_name });
        },
        .macos => {
            const home = nonEmpty(environ_map.get("HOME")) orelse return error.ConfigDirNotFound;
            return Io.Dir.path.join(alloc, &.{ home, "Library/Application Support", dir_name, file_name });
        },
        else => {
            if (nonEmpty(environ_map.get("XDG_CONFIG_HOME"))) |base| {
                return Io.Dir.path.join(alloc, &.{ base, dir_name, file_name });
            }
            const home = nonEmpty(environ_map.get("HOME")) orelse return error.ConfigDirNotFound;
            return Io.Dir.path.join(alloc, &.{ home, ".config", dir_name, file_name });
        },
    }
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const string = value orelse return null;
    return if (string.len == 0) null else string;
}

/// Returns null when `path` does not exist.
/// `arena_alloc` must be an arena: input and parsed allocations are retained
/// on success and failure. It must outlive the config and Apps borrowing it.
pub fn load(arena_alloc: Allocator, io: Io, path: []const u8) LoadError!?Config {
    const data = Io.Dir.cwd().readFileAlloc(
        io,
        path,
        arena_alloc,
        .limited(max_config_bytes),
    ) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };

    var config = try std.json.parseFromSliceLeaky(Config, arena_alloc, data, .{
        .ignore_unknown_fields = true,
    });

    const defaults: Config = .{};
    if (config.base_url.len == 0) config.base_url = defaults.base_url;
    if (config.poll_interval_sec == 0) config.poll_interval_sec = defaults.poll_interval_sec;

    try config.validate();
    return config;
}

pub fn validate(self: Config) ValidateError!void {
    if (self.images.uploader == .imgur and self.images.imgur_client_id.len == 0) {
        return error.MissingImgurClientId;
    }
    try presencepkg.validate(self.presence);
}

test "partial presence config keeps the other defaults" {
    var parsed = try std.json.parseFromSlice(Config, testing.allocator,
        \\{"presence":{"image_text":"Lyra"}}
    , .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    try testing.expectEqualStrings("{track.title}", parsed.value.presence.title);
    try testing.expectEqualStrings("{release.title} ({release.year})", parsed.value.presence.subtitle);
    try testing.expectEqualStrings("Lyra", parsed.value.presence.image_text);
    try testing.expectEqualStrings(", ", parsed.value.presence.list_separator);
}

test "validate requires an imgur client id" {
    const config: Config = .{ .images = .{ .uploader = .imgur } };
    try testing.expectError(error.MissingImgurClientId, config.validate());

    const ok: Config = .{ .images = .{ .uploader = .imgur, .imgur_client_id = "id" } };
    try ok.validate();
}

test "defaultPath prefers XDG_CONFIG_HOME, then HOME" {
    switch (builtin.target.os.tag) {
        .windows, .macos => return error.SkipZigTest,
        else => {},
    }
    const alloc = testing.allocator;
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();

    try testing.expectError(error.ConfigDirNotFound, defaultPath(alloc, &environ));

    try environ.put("HOME", "/home/user");
    try environ.put("XDG_CONFIG_HOME", "");
    const home_path = try defaultPath(alloc, &environ);
    defer alloc.free(home_path);
    try testing.expectEqualStrings("/home/user/.config/lyra-rpc/config.json", home_path);

    try environ.put("XDG_CONFIG_HOME", "/xdg");
    const xdg_path = try defaultPath(alloc, &environ);
    defer alloc.free(xdg_path);
    try testing.expectEqualStrings("/xdg/lyra-rpc/config.json", xdg_path);
}

test "validate rejects unknown placeholders" {
    const config: Config = .{ .presence = .{ .title = "{bad.placeholder}" } };
    try testing.expectError(error.InvalidPresenceTemplate, config.validate());
}
