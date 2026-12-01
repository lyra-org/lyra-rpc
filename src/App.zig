// This Source Code Form is subject to the terms of the Lyra Public License,
// v1.0. If a copy of the Lyra Public License was not distributed with this
// file, You can obtain one here:
// www.meshiplaw.com/lyra.

//! Mirrors the active Lyra playback into Discord rich presence.
//!
//! Each `poll` connects to Discord if needed, fetches the current playback,
//! loads and caches the track, release and cover it refers to, and publishes
//! an activity only when something visible changed or the last publication
//! is due for a refresh. A failed publication leaves the last published
//! state untouched so the next poll retries it.

const App = @This();

const std = @import("std");
const Config = @import("Config.zig");
const discordpkg = @import("discord.zig");
const lyra = @import("lyra.zig");
const presence = @import("presence.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const assert = std.debug.assert;
const testing = std.testing;

const log = std.log.scoped(.app);

const litterbox_api_url = "https://litterbox.catbox.moe/resources/internals/api.php";
const imgur_api_url = "https://api.imgur.com/3/image";

// Limits apply to decoded bodies, including chunked or compressed responses.
const api_response_limit = 1024 * 1024;
const cover_response_limit = 20 * 1024 * 1024;
const upload_response_limit = 64 * 1024;

const fallback_image = "logo-dark";

/// A change in the computed activity start larger than this is treated
/// as a seek and pushes a new presence; smaller drift is clock jitter.
const seek_detection_threshold_ms = 2000;

/// An unchanged presence is republished this often. Discord only reports a
/// closed connection when written to, so this bounds how long a restarted
/// Discord goes without a presence.
const presence_refresh_ms = 60 * std.time.ms_per_s;

const multipart_boundary = "----lyra-rpc-zig-boundary";
const multipart_content_type = "multipart/form-data; boundary=" ++ multipart_boundary;

alloc: Allocator,
io: Io,
config: Config,

/// `config.base_url` without a trailing slash.
base_url: []const u8,

/// Precomputed `Authorization` header values. Empty means no header.
auth_header: []const u8 = "",
imgur_auth_header: []const u8 = "",

presence_inputs: presence.Inputs,

http_client: std.http.Client,

/// Owns release id keys and uploaded URL values.
cover_cache: std.StringHashMapUnmanaged([]u8) = .empty,

/// Owns release id keys.
missing_cover_cache: std.StringHashMapUnmanaged(void) = .empty,

last: LastPlayback = .{},

/// Requested id of the cached track, independent of the last successful
/// publication because fetching can succeed while publishing fails.
cached_track_id: []u8 = &.{},

/// Metadata for `cached_track_id`, retained across publication retries.
cached_track: ?std.json.Parsed(lyra.Track) = null,

release_details: ReleaseDetailsCache = .{},

/// Upload retry state for the cached track's cover.
cover_retry: CoverRetry = .{},

/// Borrows an uploaded URL from `cover_cache` or uses `fallback_image`.
cached_image: []const u8 = fallback_image,

/// Suppresses repeated playback fetch error logs.
playback_fetch_failed: bool = false,

/// Suppresses repeated Discord connection error logs.
discord_connect_failed: bool = false,

discord: discordpkg.Client,

const LastPlayback = struct {
    /// Owned copy of the track id, empty when nothing is pushed.
    track_id: []u8 = &.{},

    /// Null when no presence is currently shown.
    state: ?lyra.PlaybackState = null,
    duration_ms: ?u64 = null,
    activity_start_ms: ?u64 = null,
    published_ms: i64 = 0,

    /// Published image, with the same lifetime as `App.cached_image`.
    image: []const u8 = "",

    fn deinit(self: *LastPlayback, alloc: Allocator) void {
        alloc.free(self.track_id);
        self.* = undefined;
    }

    fn active(self: LastPlayback) bool {
        return self.state != null;
    }

    fn needsUpdate(
        self: LastPlayback,
        playback: lyra.CurrentPlayback,
        timestamps: ?discordpkg.Timestamps,
        image: []const u8,
        now: Io.Timestamp,
    ) bool {
        // A clock that moved backwards also forces a refresh.
        const age_ms = now.toMilliseconds() -| self.published_ms;
        if (age_ms < 0 or age_ms >= presence_refresh_ms) return true;
        if (!std.mem.eql(u8, playback.track_id, self.track_id)) return true;
        if (!std.mem.eql(u8, image, self.image)) return true;
        if (playback.state != self.state) return true;
        if (playback.duration_ms != self.duration_ms) return true;

        if (timestamps) |value| {
            const last_start = self.activity_start_ms orelse return true;
            const drift_ms = @max(value.start, last_start) - @min(value.start, last_start);
            if (drift_ms > seek_detection_threshold_ms) return true;
        }

        return false;
    }

    fn set(
        self: *LastPlayback,
        alloc: Allocator,
        playback: lyra.CurrentPlayback,
        timestamps: ?discordpkg.Timestamps,
        image: []const u8,
        now: Io.Timestamp,
    ) Allocator.Error!void {
        if (!std.mem.eql(u8, playback.track_id, self.track_id)) {
            const track_id = try alloc.dupe(u8, playback.track_id);
            alloc.free(self.track_id);
            self.track_id = track_id;
        }
        self.state = playback.state;
        self.duration_ms = playback.duration_ms;
        self.activity_start_ms = if (timestamps) |value| value.start else null;
        self.published_ms = now.toMilliseconds();
        self.image = image;
    }

    fn clear(self: *LastPlayback, alloc: Allocator) void {
        alloc.free(self.track_id);
        self.* = .{};
    }
};

/// Backs off between attempts and gives up after `max_retries`, so a rejected
/// client id or rate limit is not hit on every poll.
const CoverRetry = struct {
    failures: u8 = 0,

    /// Null when no retry is scheduled.
    next_attempt_ms: ?i64 = null,

    const max_retries = 5;
    const base_delay_ms: i64 = 30 * std.time.ms_per_s;

    comptime {
        // The longest delay must survive the shift in `recordFailure`.
        assert(base_delay_ms <= std.math.maxInt(i64) >> max_retries);
    }

    fn due(self: CoverRetry, now: Io.Timestamp) bool {
        const next_attempt_ms = self.next_attempt_ms orelse return false;
        return now.toMilliseconds() >= next_attempt_ms;
    }

    fn recordFailure(self: *CoverRetry, now: Io.Timestamp) void {
        if (self.failures >= max_retries) {
            self.next_attempt_ms = null;
            return;
        }
        const delay_ms = base_delay_ms << @intCast(self.failures);
        self.failures += 1;
        self.next_attempt_ms = now.toMilliseconds() +| delay_ms;
    }
};

/// Expands cached includes as needed; remembers failures for embedded-release fallback.
const ReleaseDetailsCache = struct {
    parsed: ?std.json.Parsed(lyra.Release) = null,
    includes: lyra.ReleaseLookupIncludes = .{},
    failed: bool = false,

    fn get(self: *ReleaseDetailsCache, includes: lyra.ReleaseLookupIncludes) ?lyra.Release {
        const parsed = self.parsed orelse return null;
        if (!self.includes.contains(includes)) return null;
        return parsed.value;
    }

    fn clear(self: *ReleaseDetailsCache) void {
        if (self.parsed) |parsed| parsed.deinit();
        self.* = .{};
    }
};

const HttpResponse = struct {
    status: std.http.Status,
    body: []u8,

    fn deinit(self: *HttpResponse, alloc: Allocator) void {
        alloc.free(self.body);
        self.* = undefined;
    }
};

/// Retains rejected responses so their bodies can be logged.
const PlaybackResult = union(enum) {
    active: ActivePlayback,
    rejected: HttpResponse,
};

const ActivePlayback = struct {
    /// Owns the strings in `playback`. Null when nothing is playing.
    parsed: ?std.json.Parsed(lyra.PlaybackPage) = null,
    playback: ?lyra.CurrentPlayback = null,

    fn deinit(self: *ActivePlayback) void {
        if (self.parsed) |parsed| parsed.deinit();
        self.* = undefined;
    }
};

const MultipartField = struct {
    name: []const u8,
    value: []const u8,
};

const ImgurResponse = struct {
    data: struct {
        link: []const u8 = "",
    } = .{},
};

pub const HttpError = std.http.Client.FetchError || Allocator.Error || error{ResponseTooLarge};

/// Stages writes in a small fixed buffer, which std's HTTP readers may fill
/// directly, and checks the limit before moving bytes into `body`.
const ResponseWriter = struct {
    writer: Io.Writer,
    body: Io.Writer.Allocating,
    limit: usize,
    too_large: bool = false,

    /// `buffer` must be non-empty and outlive the writer.
    fn init(alloc: Allocator, limit: usize, buffer: []u8) ResponseWriter {
        assert(buffer.len > 0);
        return .{
            .writer = .{ .vtable = &.{ .drain = drain }, .buffer = buffer },
            .body = .init(alloc),
            .limit = limit,
        };
    }

    fn deinit(self: *ResponseWriter) void {
        self.body.deinit();
        self.* = undefined;
    }

    fn drain(writer: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *ResponseWriter = @fieldParentPtr("writer", writer);
        const buffered = writer.buffered();
        try self.reserve(&.{buffered}, 1);
        try self.body.writer.writeAll(buffered);
        writer.end = 0;

        try self.reserve(data, splat);
        return self.body.writer.writeSplat(data, splat);
    }

    /// Fails when writing `data` with `splat` would exceed `limit`.
    fn reserve(self: *ResponseWriter, data: []const []const u8, splat: usize) Io.Writer.Error!void {
        assert(self.body.written().len <= self.limit);
        var remaining = self.limit - self.body.written().len;
        for (data, 0..) |part, i| {
            const repetitions = if (i == data.len - 1) splat else 1;
            if (part.len != 0 and repetitions > remaining / part.len) {
                self.too_large = true;
                return error.WriteFailed;
            }
            remaining -= part.len * repetitions;
        }
    }
};

pub const ApiError = HttpError ||
    std.json.ParseError(std.json.Scanner) ||
    error{ UnexpectedApiStatus, ReleaseNotFound };

pub const UploadError = ApiError || error{ImageUploadsDisabled};

pub const UpdateError = ApiError ||
    presence.RenderError ||
    discordpkg.Client.Error ||
    error{MissingCachedTrack};

pub fn init(
    alloc: Allocator,
    io: Io,
    environ_map: *std.process.Environ.Map,
    config: Config,
) Allocator.Error!App {
    const auth_header = if (config.auth_token.len > 0)
        try alloc.print("Bearer {s}", .{config.auth_token})
    else
        &.{};
    errdefer alloc.free(auth_header);

    const imgur_auth_header = if (config.images.uploader == .imgur) header: {
        assert(config.images.imgur_client_id.len > 0);
        break :header try alloc.print("Client-ID {s}", .{config.images.imgur_client_id});
    } else &.{};
    errdefer alloc.free(imgur_auth_header);

    return .{
        .alloc = alloc,
        .io = io,
        .config = config,
        .base_url = std.mem.trimEnd(u8, config.base_url, "/"),
        .auth_header = auth_header,
        .imgur_auth_header = imgur_auth_header,
        .presence_inputs = presence.inputs(config.presence),
        .http_client = .{ .allocator = alloc, .io = io },
        .discord = discordpkg.Client.init(alloc, io, environ_map),
    };
}

pub fn deinit(self: *App) void {
    self.discord.logout();
    self.clearCachedTrack();
    self.last.deinit(self.alloc);

    var cover_it = self.cover_cache.iterator();
    while (cover_it.next()) |entry| {
        self.alloc.free(entry.key_ptr.*);
        self.alloc.free(entry.value_ptr.*);
    }
    self.cover_cache.deinit(self.alloc);

    var missing_it = self.missing_cover_cache.keyIterator();
    while (missing_it.next()) |key| self.alloc.free(key.*);
    self.missing_cover_cache.deinit(self.alloc);

    self.http_client.deinit();
    self.alloc.free(self.auth_header);
    self.alloc.free(self.imgur_auth_header);
    self.* = undefined;
}

/// Logs errors and leaves polling active.
pub fn poll(self: *App) void {
    if (!self.connectDiscord()) return;

    var result = self.fetchActivePlayback() catch |err| {
        if (!self.playback_fetch_failed) {
            self.logRequestError("Error fetching playback", err);
            self.playback_fetch_failed = true;
        }
        return;
    };
    var active_playback = switch (result) {
        .active => |active| active,
        .rejected => |*resp| {
            defer resp.deinit(self.alloc);
            if (!self.playback_fetch_failed) {
                log.err("{f}", .{lyra.ApiStatusError{
                    .label = "Error fetching playback",
                    .status = resp.status,
                    .body = resp.body,
                }});
                self.playback_fetch_failed = true;
            }
            return;
        },
    };
    defer active_playback.deinit();

    self.playback_fetch_failed = false;
    const snapshot_now = Io.Timestamp.now(self.io, .real);

    const playback = active_playback.playback orelse {
        self.clearPresence();
        return;
    };

    switch (playback.state) {
        .playing, .paused => {},
        .unknown => {
            self.clearPresence();
            return;
        },
    }

    self.updatePresence(playback, snapshot_now) catch |err| {
        log.err("error setting activity err={}", .{err});
    };
}

/// Returns whether Discord is connected, connecting first if needed.
fn connectDiscord(self: *App) bool {
    if (self.discord.connected()) return true;
    self.discord.login(discordpkg.client_id) catch |err| {
        if (!self.discord_connect_failed) {
            log.warn("could not connect to Discord, retrying every poll err={}", .{err});
            self.discord_connect_failed = true;
        }
        return false;
    };
    self.discord_connect_failed = false;
    log.info("connected to Discord", .{});

    // A new connection starts without a presence, so publish from scratch.
    self.last.clear(self.alloc);
    return true;
}

fn lyraGet(self: *App, path: []const u8) HttpError!HttpResponse {
    const url = try self.alloc.print("{s}{s}", .{ self.base_url, path });
    defer self.alloc.free(url);
    return self.httpGet(url, true, api_response_limit);
}

/// Credentials are only sent for paths, never to an arbitrary host.
fn lyraGetUrlOrPath(self: *App, url_or_path: []const u8) HttpError!HttpResponse {
    if (std.mem.startsWith(u8, url_or_path, "http://") or
        std.mem.startsWith(u8, url_or_path, "https://"))
    {
        return self.httpGet(url_or_path, false, cover_response_limit);
    }
    const url = try self.alloc.print("{s}{s}", .{ self.base_url, url_or_path });
    defer self.alloc.free(url);
    return self.httpGet(url, true, cover_response_limit);
}

fn httpGet(self: *App, url: []const u8, include_auth: bool, limit: usize) HttpError!HttpResponse {
    var request_headers: std.http.Client.Request.Headers = .{};
    if (include_auth and self.auth_header.len > 0) {
        request_headers.authorization = .{ .override = self.auth_header };
    }

    return self.fetchBounded(.{
        .location = .{ .url = url },
        .method = .GET,
        .headers = request_headers,
    }, limit);
}

fn fetchBounded(self: *App, options: std.http.Client.FetchOptions, limit: usize) HttpError!HttpResponse {
    var buffer: [1024]u8 = undefined;
    var response_writer: ResponseWriter = .init(self.alloc, limit, &buffer);
    defer response_writer.deinit();
    var bounded_options = options;
    bounded_options.response_writer = &response_writer.writer;
    const result = self.http_client.fetch(bounded_options) catch |err| {
        if (response_writer.too_large) return error.ResponseTooLarge;
        return err;
    };
    // `fetch` does not flush the last buffered bytes. The body only fails
    // to grow when out of memory.
    response_writer.writer.flush() catch {
        return if (response_writer.too_large) error.ResponseTooLarge else error.OutOfMemory;
    };
    return .{ .status = result.status, .body = try response_writer.body.toOwnedSlice() };
}

fn fetchActivePlayback(self: *App) ApiError!PlaybackResult {
    var path = try lyra.activePlaybackPath(self.alloc, 0);
    defer self.alloc.free(path);

    while (true) {
        var resp = try self.lyraGet(path);
        if (resp.status != .ok) return .{ .rejected = resp };
        defer resp.deinit(self.alloc);

        const parsed = try std.json.parseFromSlice(
            lyra.PlaybackPage,
            self.alloc,
            resp.body,
            lyra.json_parse_options,
        );
        errdefer parsed.deinit();
        if (parsed.value.firstCurrent()) |playback| {
            return .{ .active = .{ .parsed = parsed, .playback = playback } };
        }
        const next_offset = parsed.value.nextOffset() orelse {
            parsed.deinit();
            return .{ .active = .{} };
        };
        const next_path = try lyra.activePlaybackPath(self.alloc, next_offset);
        parsed.deinit();
        self.alloc.free(path);
        path = next_path;
    }
}

fn fetchTrack(self: *App, id: []const u8) ApiError!std.json.Parsed(lyra.Track) {
    const path = try lyra.trackLookupPath(self.alloc, id);
    defer self.alloc.free(path);

    var resp = try self.lyraGet(path);
    defer resp.deinit(self.alloc);

    if (resp.status != .ok) return error.UnexpectedApiStatus;
    return std.json.parseFromSlice(lyra.Track, self.alloc, resp.body, lyra.json_parse_options);
}

fn fetchReleaseDetails(
    self: *App,
    id: []const u8,
    includes: lyra.ReleaseLookupIncludes,
) ApiError!std.json.Parsed(lyra.Release) {
    const path = try lyra.releaseLookupPath(self.alloc, id, includes);
    defer self.alloc.free(path);

    var resp = try self.lyraGet(path);
    defer resp.deinit(self.alloc);

    if (resp.status == .not_found) return error.ReleaseNotFound;
    if (resp.status != .ok) return error.UnexpectedApiStatus;
    return std.json.parseFromSlice(lyra.Release, self.alloc, resp.body, lyra.json_parse_options);
}

/// Caches by release id; returns an empty URL when no cover exists.
fn uploadCover(
    self: *App,
    release_id: []const u8,
    includes: lyra.ReleaseLookupIncludes,
) UploadError![]const u8 {
    if (self.config.images.uploader == .none) return error.ImageUploadsDisabled;
    if (self.cover_cache.get(release_id)) |url| return url;
    if (self.missing_cover_cache.contains(release_id)) return "";

    const release = try self.ensureReleaseDetails(release_id, includes.merge(.{ .covers = true }));

    const cover = release.cover orelse {
        try self.rememberMissingCover(release_id);
        return "";
    };

    var resp = try self.lyraGetUrlOrPath(cover.url);
    defer resp.deinit(self.alloc);

    if (resp.status == .not_found) {
        try self.rememberMissingCover(release_id);
        return "";
    }
    if (resp.status != .ok) return error.UnexpectedApiStatus;

    const uploaded_url = switch (self.config.images.uploader) {
        .imgur => try self.uploadToImgur(resp.body),
        .litterbox => try self.uploadToLitterbox(resp.body),
        .none => unreachable,
    };
    errdefer self.alloc.free(uploaded_url);

    const key = try self.alloc.dupe(u8, release_id);
    errdefer self.alloc.free(key);

    try self.cover_cache.put(self.alloc, key, uploaded_url);
    return uploaded_url;
}

fn rememberMissingCover(self: *App, release_id: []const u8) Allocator.Error!void {
    const key = try self.alloc.dupe(u8, release_id);
    errdefer self.alloc.free(key);
    try self.missing_cover_cache.put(self.alloc, key, {});
}

fn uploadToLitterbox(self: *App, image: []const u8) ApiError![]u8 {
    var resp = try self.postMultipart(litterbox_api_url, &.{
        .{ .name = "reqtype", .value = "fileupload" },
        .{ .name = "time", .value = "72h" },
    }, "fileToUpload", image, null);
    defer resp.deinit(self.alloc);

    if (resp.status != .ok) return error.UnexpectedApiStatus;
    return self.alloc.dupe(u8, std.mem.trim(u8, resp.body, &std.ascii.whitespace));
}

fn uploadToImgur(self: *App, image: []const u8) ApiError![]u8 {
    var resp = try self.postMultipart(imgur_api_url, &.{
        .{ .name = "type", .value = "file" },
    }, "image", image, self.imgur_auth_header);
    defer resp.deinit(self.alloc);

    if (resp.status != .ok) return error.UnexpectedApiStatus;

    var parsed = try std.json.parseFromSlice(ImgurResponse, self.alloc, resp.body, lyra.json_parse_options);
    defer parsed.deinit();

    return self.alloc.dupe(u8, parsed.value.data.link);
}

fn postMultipart(
    self: *App,
    url: []const u8,
    fields: []const MultipartField,
    file_field_name: []const u8,
    file_data: []const u8,
    authorization: ?[]const u8,
) HttpError!HttpResponse {
    var payload_writer: Io.Writer.Allocating = .init(self.alloc);
    defer payload_writer.deinit();

    for (fields) |field| {
        try payload_writer.writer.print(
            "--{s}\r\nContent-Disposition: form-data; name=\"{s}\"\r\n\r\n{s}\r\n",
            .{ multipart_boundary, field.name, field.value },
        );
    }
    try payload_writer.writer.print(
        "--{s}\r\n" ++
            "Content-Disposition: form-data; name=\"{s}\"; filename=\"cover.jpg\"\r\n" ++
            "Content-Type: image/jpeg\r\n\r\n",
        .{ multipart_boundary, file_field_name },
    );
    try payload_writer.writer.writeAll(file_data);
    try payload_writer.writer.print("\r\n--{s}--\r\n", .{multipart_boundary});

    var request_headers: std.http.Client.Request.Headers = .{
        .content_type = .{ .override = multipart_content_type },
    };
    if (authorization) |value| request_headers.authorization = .{ .override = value };

    return self.fetchBounded(.{
        .location = .{ .url = url },
        .method = .POST,
        .payload = payload_writer.written(),
        .headers = request_headers,
        // Uploads are too infrequent to reuse a connection before the host closes it.
        .keep_alive = false,
    }, upload_response_limit);
}

fn clearPresence(self: *App) void {
    if (self.last.active()) {
        self.discord.clearActivity() catch |err| {
            log.err("error clearing activity err={}", .{err});
            return;
        };
        log.info("no active playback, cleared presence", .{});
    }
    self.last.clear(self.alloc);
    self.clearCachedTrack();
}

fn updatePresence(
    self: *App,
    playback: lyra.CurrentPlayback,
    snapshot_now: Io.Timestamp,
) UpdateError!void {
    const timestamps = playbackTimestamps(playback, snapshot_now);
    if (self.cachedTrack(playback.track_id) != null and self.cover_retry.due(snapshot_now)) {
        self.loadCover(snapshot_now);
    }
    if (!self.last.needsUpdate(playback, timestamps, self.cached_image, snapshot_now)) return;

    const track_changed = !std.mem.eql(u8, playback.track_id, self.last.track_id);
    if (self.cachedTrack(playback.track_id) == null) try self.loadTrack(playback.track_id, snapshot_now);

    const track = self.cachedTrack(playback.track_id) orelse return error.MissingCachedTrack;
    if (track_changed or playback.state != self.last.state) {
        const line = try lyra.playbackLogLine(self.alloc, playback.state, track.*);
        defer self.alloc.free(line);
        log.info("{s}", .{line});
    }

    const inputs = self.presence_inputs;
    const release = try self.presenceRelease(track.*, inputs);

    const artists_text = if (inputs.track_artists)
        try self.joinArtistNames(lyra.trackArtists(track.*))
    else
        "";
    defer self.alloc.free(artists_text);

    const release_artists_text = if (inputs.release_artists and release != null)
        try self.joinArtistNames(lyra.releaseArtists(release.?))
    else
        "";
    defer self.alloc.free(release_artists_text);

    const release_genres_text = if (inputs.release_genres and release != null)
        try std.mem.join(self.alloc, self.config.presence.list_separator, lyra.releaseGenres(release.?))
    else
        "";
    defer self.alloc.free(release_genres_text);

    var text = try presence.render(self.alloc, self.config.presence, .{
        .track = track.*,
        .release = release,
        .artists = artists_text,
        .release_artists = release_artists_text,
        .release_genres = release_genres_text,
    });
    defer text.deinit(self.alloc);

    var activity: discordpkg.Activity = .{
        .details = text.title,
        .state = text.subtitle,
        .assets = .{
            .large_image = self.cached_image,
            .large_text = text.image_text,
        },
    };

    if (timestamps) |value| {
        activity.timestamps = value;
        activity.assets.small_image = discordpkg.playing_image;
        activity.assets.small_text = lyra.PlaybackState.playing.label();
    } else {
        activity.assets.small_image = discordpkg.paused_image;
        activity.assets.small_text = lyra.PlaybackState.paused.label();
    }

    // Prepare owned state before publishing so the commit cannot fail.
    var next: LastPlayback = .{};
    defer next.deinit(self.alloc);
    try next.set(self.alloc, playback, timestamps, self.cached_image, snapshot_now);
    try self.discord.setActivity(activity);
    std.mem.swap(LastPlayback, &self.last, &next);
}

fn loadTrack(self: *App, track_id: []const u8, now: Io.Timestamp) ApiError!void {
    const owned_id = try self.alloc.dupe(u8, track_id);
    errdefer self.alloc.free(owned_id);
    const track = try self.fetchTrack(track_id);
    self.clearCachedTrack();
    self.cached_track_id = owned_id;
    self.cached_track = track;
    self.loadCover(now);
}

/// A failed upload keeps the current image and schedules a retry unless the
/// failure is permanent.
fn loadCover(self: *App, now: Io.Timestamp) void {
    const track = self.cached_track orelse return;
    const releases = lyra.trackReleases(track.value);
    if (self.config.images.uploader == .none or releases.len == 0) return;

    const url = self.uploadCover(
        releases[0].id,
        self.presence_inputs.releaseLookupIncludes(),
    ) catch |err| {
        log.err("error uploading cover err={}", .{err});
        switch (err) {
            error.ReleaseNotFound, error.ResponseTooLarge => self.cover_retry = .{},
            else => self.cover_retry.recordFailure(now),
        }
        return;
    };
    self.cover_retry = .{};
    if (url.len != 0) self.cached_image = url;
}

/// Caller owns the joined names.
fn joinArtistNames(self: *App, artists: []const lyra.Artist) Allocator.Error![]u8 {
    const names = try lyra.displayArtistNames(self.alloc, artists);
    defer self.alloc.free(names);
    return std.mem.join(self.alloc, self.config.presence.list_separator, names);
}

fn cachedTrack(self: *App, track_id: []const u8) ?*lyra.Track {
    if (!std.mem.eql(u8, track_id, self.cached_track_id)) return null;
    if (self.cached_track) |*cached| return &cached.value;
    return null;
}

/// Falls back to the embedded release if fetching details fails.
fn presenceRelease(
    self: *App,
    track: lyra.Track,
    inputs: presence.Inputs,
) Allocator.Error!?lyra.Release {
    const releases = lyra.trackReleases(track);
    if (releases.len == 0) return null;
    if (!inputs.release) return null;

    const includes = inputs.releaseLookupIncludes();
    if (!includes.any()) return releases[0];
    if (self.release_details.failed) return releases[0];

    return self.ensureReleaseDetails(releases[0].id, includes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.err("error fetching release details err={}", .{err});
            self.release_details.failed = true;
            return releases[0];
        },
    };
}

fn ensureReleaseDetails(
    self: *App,
    release_id: []const u8,
    includes: lyra.ReleaseLookupIncludes,
) ApiError!lyra.Release {
    if (self.release_details.get(includes)) |release| return release;

    const fetch_includes = self.release_details.includes.merge(includes);
    assert(fetch_includes.contains(includes));
    const parsed = try self.fetchReleaseDetails(release_id, fetch_includes);
    self.release_details.clear();
    self.release_details = .{ .parsed = parsed, .includes = fetch_includes };
    return parsed.value;
}

fn clearCachedTrack(self: *App) void {
    self.alloc.free(self.cached_track_id);
    self.cached_track_id = &.{};
    if (self.cached_track) |cached| cached.deinit();
    self.cached_track = null;
    self.cached_image = fallback_image;
    self.cover_retry = .{};
    self.release_details.clear();
}

/// Backdates the start by playback position; null while paused.
fn playbackTimestamps(
    playback: lyra.CurrentPlayback,
    snapshot_now: Io.Timestamp,
) ?discordpkg.Timestamps {
    if (playback.state != .playing) return null;

    var effective_ms = playback.effective_position_ms;
    if (effective_ms == 0) effective_ms = playback.position_ms;
    if (playback.duration_ms) |duration_ms| {
        if (effective_ms > duration_ms) effective_ms = duration_ms;
    }

    const now_ms = snapshot_now.toMilliseconds();
    const start_ms = now_ms -| std.math.lossyCast(i64, effective_ms);
    const end_ms = if (playback.duration_ms) |duration_ms|
        start_ms +| std.math.lossyCast(i64, duration_ms)
    else
        null;
    return .{
        .start = @intCast(@max(start_ms, 0)),
        .end = if (end_ms) |value| @intCast(@max(value, 0)) else null,
    };
}

fn logRequestError(self: *App, comptime label: []const u8, err: ApiError) void {
    switch (err) {
        error.ConnectionRefused => log.err(
            label ++ ": could not connect to Lyra at {s} (connection refused). " ++
                "Start Lyra, or update base_url in config.json.",
            .{self.base_url},
        ),
        else => log.err(label ++ " err={}", .{err}),
    }
}

test "LastPlayback.needsUpdate: skips normal playing progress" {
    var track_id = "track".*;
    const last: LastPlayback = .{
        .track_id = &track_id,
        .state = .playing,
        .duration_ms = 300_000,
        .activity_start_ms = 10_000,
        .image = "cover",
    };
    const now: Io.Timestamp = .{ .nanoseconds = 0 };

    try testing.expect(!last.needsUpdate(.{
        .track_id = "track",
        .state = .playing,
        .duration_ms = 300_000,
    }, .{ .start = 11_500 }, "cover", now));

    try testing.expect(last.needsUpdate(.{
        .track_id = "track",
        .state = .playing,
        .duration_ms = 300_000,
    }, .{ .start = 12_001 }, "cover", now));

    try testing.expect(last.needsUpdate(.{
        .track_id = "track",
        .state = .playing,
        .duration_ms = 301_000,
    }, .{ .start = 10_000 }, "cover", now));

    try testing.expect(last.needsUpdate(.{
        .track_id = "track",
        .state = .paused,
        .duration_ms = 300_000,
    }, null, "cover", now));

    try testing.expect(last.needsUpdate(.{
        .track_id = "other",
        .state = .playing,
        .duration_ms = 300_000,
    }, .{ .start = 10_000 }, "cover", now));
}

test "LastPlayback.needsUpdate: republishes a changed image" {
    var track_id = "track".*;
    const last: LastPlayback = .{ .track_id = &track_id, .state = .paused, .image = "fallback" };
    const playback: lyra.CurrentPlayback = .{ .track_id = "track", .state = .paused };

    const now: Io.Timestamp = .{ .nanoseconds = 0 };

    try testing.expect(!last.needsUpdate(playback, null, "fallback", now));
    try testing.expect(last.needsUpdate(playback, null, "cover", now));
}

test "LastPlayback.needsUpdate: refreshes an unchanged presence" {
    var track_id = "track".*;
    const last: LastPlayback = .{
        .track_id = &track_id,
        .state = .paused,
        .published_ms = 10_000,
        .image = "cover",
    };
    const playback: lyra.CurrentPlayback = .{ .track_id = "track", .state = .paused };

    const due_ms = 10_000 + presence_refresh_ms;
    try testing.expect(!last.needsUpdate(playback, null, "cover", .{ .nanoseconds = (due_ms - 1) * std.time.ns_per_ms }));
    try testing.expect(last.needsUpdate(playback, null, "cover", .{ .nanoseconds = due_ms * std.time.ns_per_ms }));
    try testing.expect(last.needsUpdate(playback, null, "cover", .{ .nanoseconds = 9_999 * std.time.ns_per_ms }));
}

test "LastPlayback.set: copies the track id and tracks activity" {
    const alloc = testing.allocator;
    var last: LastPlayback = .{};
    defer last.deinit(alloc);
    try testing.expect(!last.active());

    try last.set(alloc, .{
        .track_id = "track",
        .state = .playing,
        .duration_ms = 1000,
    }, .{ .start = 5 }, "image", .{ .nanoseconds = 42 * std.time.ns_per_ms });
    try testing.expect(last.active());
    try testing.expectEqual(42, last.published_ms);
    try testing.expectEqualStrings("track", last.track_id);
    try testing.expectEqual(5, last.activity_start_ms.?);
    try testing.expectEqualStrings("image", last.image);

    last.clear(alloc);
    try testing.expect(!last.active());
    try testing.expectEqual(0, last.track_id.len);
}

test "playbackTimestamps: playing derives start from position" {
    const now: Io.Timestamp = .{ .nanoseconds = 100_000 * std.time.ns_per_ms };
    const timestamps = playbackTimestamps(.{
        .state = .playing,
        .position_ms = 30_000,
        .duration_ms = 200_000,
    }, now).?;
    try testing.expectEqual(70_000, timestamps.start);
    try testing.expectEqual(270_000, timestamps.end.?);

    try testing.expect(playbackTimestamps(.{ .state = .paused }, now) == null);
}

test "CoverRetry: backs off exponentially, then stops" {
    var retry: CoverRetry = .{};
    const now: Io.Timestamp = .{ .nanoseconds = 1000 * std.time.ns_per_ms };
    try testing.expect(!retry.due(now));

    for ([_]i64{ 30, 60, 120, 240, 480 }) |seconds| {
        retry.recordFailure(now);
        try testing.expect(!retry.due(now));
        try testing.expectEqual(1000 + seconds * std.time.ms_per_s, retry.next_attempt_ms.?);
    }

    retry.recordFailure(now);
    try testing.expectEqual(null, retry.next_attempt_ms);
}

/// Streams `body` into `output` the way `std.http.Client.fetch` does, then
/// flushes as `fetchBounded` does.
fn streamResponseBody(body: *Io.Reader, output: *ResponseWriter) !void {
    _ = try body.streamRemaining(&output.writer);
    try output.writer.flush();
}

test "ResponseWriter bounds chunked HTTP bodies across writes" {
    for ([_]usize{ 7, 8 }) |limit| {
        var input: Io.Reader = .fixed(
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" ++
                "4\r\nabcd\r\n4\r\nefgh\r\n0\r\n\r\n",
        );
        var http_reader: std.http.Reader = .{
            .in = &input,
            .interface = undefined,
            .state = .ready,
            .max_head_len = 1024,
            .side = .response,
        };
        _ = try http_reader.receiveHead();
        var transfer_buffer: [3]u8 = undefined;
        const body = http_reader.bodyReader(&transfer_buffer, .chunked, null);
        var output_buffer: [3]u8 = undefined;
        var output: ResponseWriter = .init(testing.allocator, limit, &output_buffer);
        defer output.deinit();
        if (limit == 8) {
            try streamResponseBody(body, &output);
            try testing.expectEqualStrings("abcdefgh", output.body.written());
            try testing.expect(!output.too_large);
        } else {
            try testing.expectError(error.WriteFailed, streamResponseBody(body, &output));
            try testing.expect(output.too_large);
            try testing.expect(output.body.written().len <= limit);
        }
    }
}

test "ResponseWriter bounds bodies that readers write into its buffer" {
    const body_text: [200]u8 = @splat('a');
    for ([_]usize{ body_text.len - 1, body_text.len }) |limit| {
        var input: Io.Reader = .fixed(
            "HTTP/1.1 200 OK\r\nContent-Length: 200\r\n\r\n" ++ body_text,
        );
        // Like a network stream, `Hashed` writes into the destination's
        // buffer instead of calling its `drain`.
        var in_buffer: [64]u8 = undefined;
        var direct = input.hashed(std.hash.Crc32.init(), &in_buffer);
        var http_reader: std.http.Reader = .{
            .in = &direct.reader,
            .interface = undefined,
            .state = .ready,
            .max_head_len = 1024,
            .side = .response,
        };
        _ = try http_reader.receiveHead();
        const body = http_reader.bodyReader(&.{}, .none, body_text.len);
        var output_buffer: [16]u8 = undefined;
        var output: ResponseWriter = .init(testing.allocator, limit, &output_buffer);
        defer output.deinit();
        if (limit == body_text.len) {
            try streamResponseBody(body, &output);
            try testing.expectEqualStrings(&body_text, output.body.written());
        } else {
            try testing.expectError(error.WriteFailed, streamResponseBody(body, &output));
            try testing.expect(output.too_large);
            try testing.expect(output.body.written().len <= limit);
        }
    }
}

test "ResponseWriter bounds repeated writes without allocating excess data" {
    var output_buffer: [1]u8 = undefined;
    var output: ResponseWriter = .init(testing.allocator, 8, &output_buffer);
    defer output.deinit();
    try output.writer.writeAll("abcd");
    try testing.expectError(error.WriteFailed, output.writer.splatByteAll('x', 5));
    try testing.expect(output.too_large);
    try testing.expectEqualStrings("abcd", output.body.written());
}

test "failed publication preserves last playback and keeps cache identity separate" {
    try testing.checkAllAllocationFailures(testing.allocator, testFailedPublication, .{});
}

fn testFailedPublication(alloc: Allocator) !void {
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    var app = try App.init(alloc, testing.io, &environ, .{});
    defer app.deinit();

    try app.last.set(alloc, .{ .track_id = "A", .state = .playing }, .{ .start = 1000 }, fallback_image, .{ .nanoseconds = 0 });
    app.cached_track = try std.json.parseFromSlice(lyra.Track, alloc,
        \\{"id":"B","title":"Track B"}
    , lyra.json_parse_options);
    app.cached_track_id = try alloc.dupe(u8, "B");

    // B was fetched, but Discord is disconnected. Reuse B without another
    // HTTP fetch and leave the successfully published A unchanged.
    const publication = app.updatePresence(
        .{ .track_id = "B", .state = .paused },
        .{ .nanoseconds = 0 },
    );
    if (publication) |_| {
        return error.TestExpectedError;
    } else |err| {
        try testing.expectEqualStrings("A", app.last.track_id);
        try testing.expectEqual(.playing, app.last.state.?);
        if (err == error.OutOfMemory or err == error.WriteFailed) return error.OutOfMemory;
        try testing.expectEqual(error.NotConnected, err);
    }
    try testing.expectEqualStrings("A", app.last.track_id);
    try testing.expectEqual(.playing, app.last.state.?);
    try testing.expectEqual(1000, app.last.activity_start_ms.?);
    try testing.expectEqualStrings("Track B", app.cachedTrack("B").?.title);

    // Returning to A and pausing must fetch A, never render B under A's id.
    try testing.expect(app.last.needsUpdate(.{ .track_id = "A", .state = .paused }, null, app.cached_image, .{ .nanoseconds = 0 }));
    try testing.expect(app.cachedTrack("A") == null);
}

test "due cover retry changes the image and stays pending until published" {
    const alloc = testing.allocator;
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    var app = try App.init(alloc, testing.io, &environ, .{
        .images = .{ .uploader = .imgur, .imgur_client_id = "id" },
    });
    defer app.deinit();

    app.cached_track = try std.json.parseFromSlice(lyra.Track, alloc,
        \\{"id":"T","title":"Track","releases":[{"id":"R"}]}
    , lyra.json_parse_options);
    app.cached_track_id = try alloc.dupe(u8, "T");
    const key = try alloc.dupe(u8, "R");
    const url = try alloc.dupe(u8, "https://example.test/cover");
    try app.cover_cache.put(alloc, key, url);

    const playback: lyra.CurrentPlayback = .{ .track_id = "T", .state = .paused };
    try app.last.set(alloc, playback, null, fallback_image, .{ .nanoseconds = 0 });
    app.cover_retry = .{ .failures = 1, .next_attempt_ms = 1000 };

    try app.updatePresence(playback, .{ .nanoseconds = 999 * std.time.ns_per_ms });
    try testing.expectEqualStrings(fallback_image, app.cached_image);

    try testing.expectError(
        error.NotConnected,
        app.updatePresence(playback, .{ .nanoseconds = 1000 * std.time.ns_per_ms }),
    );
    try testing.expectEqualStrings(url, app.cached_image);
    try testing.expectEqual(null, app.cover_retry.next_attempt_ms);
    try testing.expect(app.last.needsUpdate(playback, null, app.cached_image, .{ .nanoseconds = 1000 * std.time.ns_per_ms }));
}
