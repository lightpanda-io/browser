// Copyright (C) 2023-2026  Lightpanda (Selecy SAS)
//
// Francis Bouvier <francis@lightpanda.io>
// Pierre Tachoire <pierre@lightpanda.io>
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as
// published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.

const std = @import("std");
const lp = @import("lightpanda");

const PoolMod = @import("../../storage/sqlite/Pool.zig");
const Sqlite = @import("../../storage/sqlite/Sqlite.zig");

const Http = @import("../http.zig");
const Cache = @import("Cache.zig");
const WriteQueue = @import("WriteQueue.zig");

const log = lp.log;
const Blob = Sqlite.Blob;
const Sha256 = std.crypto.hash.sha2.Sha256;
const CacheGetRequest = Cache.CacheGetRequest;
const RenewResponse = Cache.RenewResponse;
const CachePutRequest = Cache.CachePutRequest;
const CacheGetResult = Cache.CacheGetResult;
const CachedResponse = Cache.CachedResponse;
const Entry = WriteQueue.Entry;

pub const SqliteCache = @This();

// Heap-allocated: the writer thread holds on to it.
pool: *Pool,
writer: *Writer,
allocator: std.mem.Allocator,
privatecache: bool,

pub const Options = struct {
    entry_limit: u32 = 0,
    privatecache: bool = false,
    writes: Writes = .background,
    // The writer writes what is queued once the oldest write has waited
    // this long, or once `flush_bytes` are queued, whichever comes first.
    flush_interval: std.Io.Duration = .fromMilliseconds(500),
    flush_bytes: usize = 4 * 1024 * 1024,
    // A write that would take the queue past this is dropped.
    max_queued_bytes: usize = 64 * 1024 * 1024,

    pub const Writes = enum {
        // Queued for the writer thread.
        background,
        // Written before the call that made them returns, on the caller's
        // thread. For tests that read what they just wrote.
        immediate,
    };
};

// When the schema changes, change this value, and the DB will be deleted and
// re-created with the schema
const schema_version = 5;

// body stays last so that reading columns before it hopefully doesn't visit
// overflow pages.
const schema = [_][:0]const u8{
    \\ create table cache (
    \\      url               text not null primary key,
    \\      private           integer not null,
    \\      status            integer not null,
    \\      stored_at         integer not null,
    \\      age_at_store      integer not null,
    \\      max_age           integer not null,
    \\      must_revalidate   integer not null,
    \\      content_type      text not null,
    \\      etag              text,
    \\      last_modified     text,
    \\      vary_headers      blob not null,
    \\      headers           blob not null,
    \\      script_cache      blob,
    \\      script_cache_muted integer not null default 0,
    \\      body              blob not null
    \\ ) strict
    ,
    "create index cache_stored_at on cache(stored_at)",
    \\ create index cache_expiry on cache(stored_at + max_age - age_at_store)
    \\     where etag is null and last_modified is null
    ,
};

// Don't change this without also updating the cache_expiry index.
const purge_expired_sql =
    \\ delete from cache
    \\ where etag is null and last_modified is null
    \\     and stored_at + max_age - age_at_store <= $1
;

const evict_overflow_sql =
    \\ delete from cache
    \\ where rowid in (
    \\     select rowid from cache
    \\     order by stored_at desc
    \\     limit -1 offset $1
    \\ )
;

const select_sql =
    \\ select status, stored_at, age_at_store, max_age, must_revalidate,
    \\     content_type, etag, last_modified, vary_headers, headers,
    \\     script_cache, script_cache_muted, body
    \\ from cache where url = $1 and (private = 0 or $2)
;

const insert_sql =
    \\ insert or replace into cache
    \\     (url, private, status, stored_at, age_at_store, max_age, must_revalidate,
    \\     content_type, etag, last_modified, vary_headers, headers, body)
    \\ values ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13)
;

const put_script_cache_sql = "update cache set script_cache = $1, script_cache_muted = $2 where url = $3 and body = $4";
const delete_sql = "delete from cache where url = $1";
const keep_stored_headers_sql = "select headers from cache where url = $1 and (private = 0 or $2)";
const renew_update_sql =
    \\ update cache
    \\ set stored_at = $1,
    \\     age_at_store = $2,
    \\     max_age = coalesce($3, max_age),
    \\     must_revalidate = coalesce($4, must_revalidate),
    \\     content_type = coalesce($5, content_type),
    \\     etag = coalesce($6, etag),
    \\     last_modified = coalesce($7, last_modified),
    \\     vary_headers = $8,
    \\     headers = $9
    \\ where url = $10
;

// Each name below is resolved to a per-connection array index at comptime,
// so a prepared statement is reused without a hash lookup or an allocator.
const Pool = PoolMod.Pool(.{
    .purge_expired = purge_expired_sql,
    .evict_overflow = evict_overflow_sql,
    .select = select_sql,
    .insert = insert_sql,
    .put_script_cache = put_script_cache_sql,
    .delete = delete_sql,
    .keep_stored_headers = keep_stored_headers_sql,
    .renew_update = renew_update_sql,
});

const SqliteCachePath = union(enum) {
    path: []const u8,
    memory,

    pub fn format(
        self: SqliteCachePath,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        const name = switch (self) {
            .memory => "memory",
            .path => |p| p,
        };
        try writer.writeAll(name);
    }
};

const db_name = "cache.db";
const db_files = [_][]const u8{ db_name, db_name ++ "-wal", db_name ++ "-shm" };

pub fn init(allocator: std.mem.Allocator, path: SqliteCachePath, opts: Options) !SqliteCache {
    return open(allocator, path, opts) catch |err| {
        const cache_dir = switch (path) {
            .path => |p| p,
            .memory => return err,
        };
        switch (err) {
            error.NotADB, error.Corrupt, error.SchemaVersion => {},
            else => return err,
        }
        // It's only a cache: start over rather than fail to start.
        log.warn(.cache, "discarding cache", .{ .kind = "SqliteCache", .path = cache_dir, .err = err });
        var dir = try std.Io.Dir.cwd().openDir(lp.io, cache_dir, .{});
        defer dir.close(lp.io);
        for (db_files) |name| {
            dir.deleteFile(lp.io, name) catch |delete_err| switch (delete_err) {
                error.FileNotFound => {},
                else => return delete_err,
            };
        }
        return open(allocator, path, opts);
    };
}

fn open(allocator: std.mem.Allocator, path: SqliteCachePath, opts: Options) !SqliteCache {
    const pool = try allocator.create(Pool);
    errdefer allocator.destroy(pool);

    pool.* = switch (path) {
        .memory => try Pool.init(allocator, ":memory:"),
        .path => |cache_dir| blk: {
            std.Io.Dir.cwd().createDirPath(lp.io, cache_dir) catch |e| {
                log.err(
                    .cache,
                    "failed to make path",
                    .{ .kind = "SqliteCache", .path = cache_dir, .err = e },
                );
                return e;
            };

            const full_path = try allocator.printSentinel(
                "{s}/" ++ db_name,
                .{std.mem.trimEnd(u8, cache_dir, &.{'/'})},
                0,
            );
            defer allocator.free(full_path);
            break :blk try Pool.init(allocator, full_path);
        },
    };
    errdefer pool.deinit(allocator);

    {
        const conn = try pool.acquire();
        defer pool.release(conn);

        try conn.raw().exec("pragma journal_mode=wal", .{});
        try createSchema(conn.raw());
        runMaintenance(conn, lp.datetime.timestamp(.real), opts.entry_limit);
    }

    const writer = try Writer.create(allocator, pool, opts);

    log.info(.cache, "sqlite cache initialized", .{
        .path = path,
        .entry_limit = opts.entry_limit,
        .version = schema_version,
    });
    return .{
        .allocator = allocator,
        .pool = pool,
        .writer = writer,
        .privatecache = opts.privatecache,
    };
}

fn createSchema(conn: Sqlite.Conn) !void {
    // immediate: another process opening the same new file waits, then sees
    // the schema this one created.
    try conn.begin(.immediate);
    defer conn.rollback() catch {};

    const version = try conn.scalar(i64, "pragma user_version", .{}) orelse 0;
    if (version == schema_version) {
        return;
    }

    const objects = try conn.scalar(i64, "select count(*) from sqlite_schema", .{}) orelse 0;
    if (objects != 0) {
        // Another version's cache (user_version 0 = the old migrations schema).
        return error.SchemaVersion;
    }

    for (schema) |sql| {
        try conn.exec(sql, .{});
    }
    try conn.exec(std.fmt.comptimePrint("pragma user_version = {d}", .{schema_version}), .{});
    try conn.commit();
}

/// Writes what is still queued before closing.
pub fn deinit(self: *SqliteCache) void {
    self.writer.destroy();
    self.pool.deinit(self.allocator);
    self.allocator.destroy(self.pool);
}

/// Waits until everything queued so far is written.
pub fn flush(self: *SqliteCache) void {
    self.writer.flush();
}

/// Queues the removal of expired entries and of the entries over the limit.
pub fn maintenance(self: *SqliteCache, now: u64) void {
    self.writer.pushMaintenance(now);
}

fn runMaintenance(conn: Pool.Conn, now: u64, entry_limit: u32) void {
    conn.exec(.purge_expired, .{@as(i64, @intCast(now))}) catch |err| {
        log.err(.cache, "purge expired", .{ .err = err });
    };
    const purged = conn.changes();

    if (entry_limit == 0) {
        return;
    }

    conn.exec(.evict_overflow, .{@as(i64, @intCast(entry_limit))}) catch |err| {
        log.err(.cache, "evict overflow", .{ .err = err });
    };

    log.debug(.cache, "maintenance", .{ .purged = purged, .evicted = conn.changes() });
}

/// Doesn't see writes still queued.
pub fn get(self: *SqliteCache, arena: std.mem.Allocator, body_allocator: std.mem.Allocator, req: CacheGetRequest) !CacheGetResult {
    const result = blk: {
        var conn = try self.pool.acquire();
        defer self.pool.release(conn);
        break :blk readEntry(&conn, arena, body_allocator, req, self.privatecache);
    };
    // The connection is released first: an immediate writer needs it, and
    // an in-memory pool has only one.
    return result catch |err| switch (err) {
        error.CorruptEntry => {
            log.warn(.cache, "discarding corrupt entry", .{ .url = req.url });
            self.evict(req.url);
            return .miss;
        },
        else => return err,
    };
}

fn readEntry(
    conn: *Pool.Conn,
    arena: std.mem.Allocator,
    body_allocator: std.mem.Allocator,
    req: CacheGetRequest,
    privatecache: bool,
) !CacheGetResult {
    const entry = try conn.row(.select, .{ req.url, privatecache }) orelse {
        log.debug(.cache, "miss", .{ .url = req.url, .reason = "missing" });
        return .miss;
    };
    defer entry.deinit();

    const status = std.math.cast(u16, entry.get(i64, 0)) orelse return error.CorruptEntry;
    const stored_at = std.math.cast(u64, entry.get(i64, 1)) orelse return error.CorruptEntry;
    const age_at_store = std.math.cast(u64, entry.get(i64, 2)) orelse return error.CorruptEntry;
    const max_age = std.math.cast(u64, entry.get(i64, 3)) orelse return error.CorruptEntry;
    const must_revalidate = entry.get(bool, 4);
    const raw_content_type = entry.get([]const u8, 5);
    const raw_etag = entry.get(?[]const u8, 6);
    const raw_last_modified = entry.get(?[]const u8, 7);

    const expired = must_revalidate or blk: {
        // Saturates if the clock went back since the entry was stored.
        const age = (req.timestamp -| stored_at) +| age_at_store;
        break :blk age >= max_age;
    };
    const has_validators = raw_etag != null or raw_last_modified != null;

    // If it is expired without validators,
    // we are going to have to make a network request for this resource.
    if (expired and !has_validators) {
        log.debug(.cache, "miss", .{ .url = req.url, .reason = "expired with no validators" });
        return .stale;
    }

    const headers = try decodeHeaders(arena, try arena.dupe(u8, entry.get(Blob, 9).data));

    const vary_digest = entry.get(Blob, 8).data;
    if (vary_digest.len != Sha256.digest_length) {
        return error.CorruptEntry;
    }
    if (!std.mem.eql(u8, vary_digest, &varyDigest(headers, req.request_headers))) {
        log.debug(.cache, "miss", .{ .url = req.url, .reason = "vary mismatch" });
        return .miss;
    }

    log.debug(.cache, "hit", .{ .url = req.url, .expired = expired });

    const resp: CachedResponse = .{
        .status = status,
        .headers = headers,
        .content_type = try arena.dupe(u8, raw_content_type),
        .etag = if (raw_etag) |v| try arena.dupe(u8, v) else null,
        .last_modified = if (raw_last_modified) |v| try arena.dupe(u8, v) else null,
        .script_cache = if (entry.get(?Blob, 10)) |b| try arena.dupe(u8, b.data) else null,
        .script_cache_muted = entry.get(bool, 11),
        // Last, so nothing after it can fail and leak it.
        .data = .{ .buffer = try body_allocator.dupe(u8, entry.get(Blob, 12).data) },
    };
    return if (expired) .{ .revalidate = resp } else .{ .hit = resp };
}

/// Queues the response; returns false if it was dropped.
pub fn put(self: *SqliteCache, req: CachePutRequest, body: []const u8) bool {
    assertLowercaseNames(req.headers);
    const entry = putEntry(self.allocator, req, body) catch |err| {
        log.warn(.cache, "put dropped", .{ .url = req.url, .err = err });
        return false;
    };
    return self.writer.push(entry);
}

fn putEntry(allocator: std.mem.Allocator, req: CachePutRequest, body: []const u8) !*Entry {
    const entry = try Entry.create(allocator, req.url);
    errdefer entry.destroy();
    const a = entry.arena.allocator();

    // * 50 is just a guess
    var encoded: std.Io.Writer.Allocating = try .initCapacity(a, req.headers.len * 50);
    try HeaderEncoder.all(&encoded.writer, req.headers);

    entry.op = .{ .put = .{
        .private = req.private,
        .status = req.status,
        .stored_at = req.stored_at,
        .age_at_store = req.age_at_store,
        .max_age = req.cache_control.max_age,
        .must_revalidate = req.cache_control.must_revalidate,
        .content_type = try a.dupe(u8, req.content_type),
        .etag = try dupeOptional(a, req.etag),
        .last_modified = try dupeOptional(a, req.last_modified),
        .vary_digest = varyDigest(req.headers, req.request_headers),
        .headers = encoded.written(),
        .body = try a.dupe(u8, body),
    } };
    entry.seal();
    return entry;
}

fn writePut(conn: *Pool.Conn, url: [:0]const u8, put_op: Entry.Put) !void {
    try conn.exec(.insert, .{
        url,
        put_op.private,
        @as(i64, @intCast(put_op.status)),
        put_op.stored_at,
        @as(i64, @intCast(put_op.age_at_store)),
        @as(i64, @intCast(put_op.max_age)),
        put_op.must_revalidate,
        put_op.content_type,
        put_op.etag,
        put_op.last_modified,
        Blob{ .data = &put_op.vary_digest },
        Blob{ .data = put_op.headers },
        Blob{ .data = put_op.body },
    });

    log.debug(.cache, "put", .{ .url = url, .body_len = put_op.body.len });
}

/// Queues the compiled script for the entry, if its body is still `body`.
pub fn putScriptCache(self: *SqliteCache, url: []const u8, body: []const u8, bytes: []const u8, muted: bool) void {
    const entry = scriptCacheEntry(self.allocator, url, body, bytes, muted) catch |err| {
        log.warn(.cache, "put script cache dropped", .{ .url = url, .err = err });
        return;
    };
    _ = self.writer.push(entry);
}

fn scriptCacheEntry(allocator: std.mem.Allocator, url: []const u8, body: []const u8, bytes: []const u8, muted: bool) !*Entry {
    const entry = try Entry.create(allocator, url);
    errdefer entry.destroy();
    const a = entry.arena.allocator();
    entry.op = .{ .script_cache = .{
        .body = try a.dupe(u8, body),
        .bytes = try a.dupe(u8, bytes),
        .muted = muted,
    } };
    entry.seal();
    return entry;
}

fn writeScriptCache(conn: *Pool.Conn, url: []const u8, sc: Entry.ScriptCache) !void {
    // We match on the body to make sure we're setting the script_cache for
    // the right body. It is possible, though unlikely, that this row has been
    // updated since we read it with a new body. If so, our cached script would
    // no longer be valid.
    try conn.exec(.put_script_cache, .{ Blob{ .data = sc.bytes }, sc.muted, url, Blob{ .data = sc.body } });
}

/// Removes every entry, the queued writes included, and waits until it's
/// done.
pub fn clear(self: *SqliteCache) void {
    self.writer.pushClear();
    self.writer.flush();
}

pub fn evict(self: *SqliteCache, url: []const u8) void {
    const entry = Entry.create(self.allocator, url) catch |err| {
        log.warn(.cache, "evict dropped", .{ .url = url, .err = err });
        return;
    };
    entry.op = .evict;
    entry.seal();
    _ = self.writer.push(entry);
}

fn deleteEntry(conn: *Pool.Conn, url: []const u8) void {
    conn.exec(.delete, .{url}) catch |err| {
        log.err(.cache, "delete from cache", .{ .url = url, .err = err });
    };
    log.debug(.cache, "evict", .{ .url = url });
}

fn discardCorrupt(conn: *Pool.Conn, url: []const u8) void {
    log.warn(.cache, "discarding corrupt entry", .{ .url = url });
    deleteEntry(conn, url);
}

pub fn renew(self: *SqliteCache, req: RenewResponse) void {
    assertLowercaseNames(req.headers);
    const entry = renewEntry(self.allocator, req) catch |err| {
        log.warn(.cache, "renew dropped", .{ .url = req.url, .err = err });
        return;
    };
    _ = self.writer.push(entry);
}

fn renewEntry(allocator: std.mem.Allocator, req: RenewResponse) !*Entry {
    const entry = try Entry.create(allocator, req.url);
    errdefer entry.destroy();
    const a = entry.arena.allocator();

    var headers: std.Io.Writer.Allocating = .init(a);
    try HeaderEncoder.all(&headers.writer, req.headers);
    var request_headers: std.Io.Writer.Allocating = .init(a);
    try HeaderEncoder.all(&request_headers.writer, req.request_headers);

    const directive = req.directive();
    entry.op = .{ .renew = .{
        .timestamp = directive.timestamp,
        .age_at_store = directive.age_at_store,
        .max_age = directive.max_age,
        .must_revalidate = directive.must_revalidate,
        .content_type = try dupeOptional(a, directive.content_type),
        .etag = try dupeOptional(a, directive.etag),
        .last_modified = try dupeOptional(a, directive.last_modified),
        .headers = headers.written(),
        .request_headers = request_headers.written(),
    } };
    entry.seal();
    return entry;
}

fn writeRenew(conn: *Pool.Conn, arena: std.mem.Allocator, url: []const u8, r: Entry.Renew, privatecache: bool) !void {
    const headers = try decodeHeaders(arena, r.headers);

    // The 304's headers replace stored ones with the same name, except
    // content-length, which describes the 304 itself.
    var encoded: std.Io.Writer.Allocating = .init(arena);
    var encoder: HeaderEncoder = .{ .writer = &encoded.writer };
    keepStoredHeaders(conn, &encoder, url, headers, privatecache) catch |err| switch (err) {
        error.CorruptEntry => {
            discardCorrupt(conn, url);
            return;
        },
        error.CacheEntryNotFound => return,
        else => return err,
    };
    for (headers) |h| {
        if (isContentLength(h.name) == false) {
            try encoder.add(h);
        }
    }
    try encoder.finish();

    // The 304 vouches for the stored body for this request, under the merged
    // headers' Vary, so the digest follows both.
    const request_headers = try decodeHeaders(arena, r.request_headers);
    const vary_digest = varyDigest(try decodeHeaders(arena, encoded.written()), request_headers);

    try conn.exec(.renew_update, .{
        r.timestamp,
        r.age_at_store,
        r.max_age,
        r.must_revalidate,
        r.content_type,
        r.etag,
        r.last_modified,
        Blob{ .data = &vary_digest },
        Blob{ .data = encoded.written() },
        url,
    });

    log.debug(.cache, "renewed", .{
        .url = url,
        .timestamp = r.timestamp,
    });
}

fn dupeOptional(allocator: std.mem.Allocator, value: ?[]const u8) !?[]const u8 {
    return if (value) |v| try allocator.dupe(u8, v) else null;
}

// Owns the write queue and, for background writes, the thread that writes
// it: a write never waits on SQLite (or on another process holding the
// database), it is queued or dropped.
const Writer = struct {
    allocator: std.mem.Allocator,
    pool: *Pool,
    opts: Options,

    mutex: std.Io.Mutex = .init,
    // Signaled when there is a reason to write before the interval is up.
    wake: std.Io.Condition = .init,
    // Broadcast after each batch is written.
    written: std.Io.Condition = .init,
    queue: WriteQueue,
    // A batch was taken from the queue and isn't written yet.
    writing: bool = false,
    flush_waiters: u32 = 0,
    shutdown: bool = false,
    thread: ?std.Thread = null,

    fn create(allocator: std.mem.Allocator, pool: *Pool, opts: Options) !*Writer {
        const self = try allocator.create(Writer);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .pool = pool,
            .opts = opts,
            .queue = .init(allocator, opts.max_queued_bytes),
        };
        if (opts.writes == .background) {
            self.thread = try std.Thread.spawn(.{}, run, .{self});
        }
        return self;
    }

    // Writes what is queued, then stops the thread.
    fn destroy(self: *Writer) void {
        if (self.thread) |thread| {
            {
                self.mutex.lockUncancelable(lp.io);
                defer self.mutex.unlock(lp.io);
                self.shutdown = true;
            }
            self.wake.signal(lp.io);
            thread.join();
        }
        self.queue.deinit();
        self.allocator.destroy(self);
    }

    fn push(self: *Writer, entry: *Entry) bool {
        // `entry` is freed if dropped.
        const tag = std.meta.activeTag(entry.op);

        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);

        const was_empty = self.queue.isEmpty();
        if (self.queue.push(entry, now()) == false) {
            log.debug(.cache, "write dropped", .{ .op = tag, .queued_bytes = self.queue.bytes });
            return false;
        }
        self.queued(was_empty);
        return true;
    }

    fn pushClear(self: *Writer) void {
        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);
        const was_empty = self.queue.isEmpty();
        self.queue.pushClear(now());
        self.queued(was_empty);
    }

    fn pushMaintenance(self: *Writer, timestamp: u64) void {
        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);
        const was_empty = self.queue.isEmpty();
        self.queue.pushMaintenance(timestamp, now());
        self.queued(was_empty);
    }

    // Called with the mutex held, after something was queued.
    fn queued(self: *Writer, was_empty: bool) void {
        switch (self.opts.writes) {
            .immediate => {
                // Under the mutex, so that the batches are written in order.
                var batch = self.queue.take();
                defer batch.deinit(self.allocator);
                self.write(&batch);
            },
            // An idle writer waits without a timeout: the first write
            // starts the interval.
            .background => if (was_empty or self.queue.bytes >= self.opts.flush_bytes) {
                self.wake.signal(lp.io);
            },
        }
    }

    fn flush(self: *Writer) void {
        if (self.opts.writes == .immediate) {
            return;
        }

        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);

        self.flush_waiters += 1;
        defer self.flush_waiters -= 1;
        self.wake.signal(lp.io);
        while (self.queue.isEmpty() == false or self.writing) {
            self.written.waitUncancelable(lp.io, &self.mutex);
        }
    }

    fn run(self: *Writer) void {
        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);

        const interval_ms: u64 = @intCast(@max(0, self.opts.flush_interval.toMilliseconds()));
        while (true) {
            if (self.queue.isEmpty()) {
                if (self.shutdown) {
                    return;
                }
                self.wake.waitUncancelable(lp.io, &self.mutex);
                continue;
            }

            const due = self.shutdown or
                self.flush_waiters > 0 or
                self.queue.bytes >= self.opts.flush_bytes;
            if (due == false) {
                const waited = now() -| self.queue.since;
                if (waited < interval_ms) {
                    self.wake.waitTimeout(lp.io, &self.mutex, .{ .duration = .{
                        .raw = .fromMilliseconds(@intCast(interval_ms - waited)),
                        .clock = .awake,
                    } }) catch {};
                    continue;
                }
            }

            var batch = self.queue.take();
            self.writing = true;
            {
                self.mutex.unlock(lp.io);
                defer self.mutex.lockUncancelable(lp.io);
                self.write(&batch);
                batch.deinit(self.allocator);
            }
            self.writing = false;
            self.written.broadcast(lp.io);
        }
    }

    // One transaction for the whole batch. A write that fails is logged and
    // skipped: it's only a cache.
    fn write(self: *Writer, batch: *WriteQueue.Batch) void {
        var conn = self.pool.acquire() catch |err| {
            log.err(.cache, "sqlite acquire", .{ .err = err });
            return;
        };
        defer self.pool.release(conn);

        conn.raw().begin(.immediate) catch |err| {
            log.err(.cache, "begin write", .{ .err = err });
            return;
        };

        if (batch.clear) {
            conn.raw().exec("delete from cache", .{}) catch |err| {
                log.err(.cache, "clear", .{ .err = err });
            };
            log.debug(.cache, "clear", .{});
        }

        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();

        for (batch.entries.items) |maybe| {
            const entry = maybe orelse continue;
            defer _ = arena.reset(.retain_capacity);
            const result: anyerror!void = switch (entry.op) {
                .put => |p| writePut(&conn, entry.url, p),
                .script_cache => |sc| writeScriptCache(&conn, entry.url, sc),
                .renew => |r| writeRenew(&conn, arena.allocator(), entry.url, r, self.opts.privatecache),
                .evict => deleteEntry(&conn, entry.url),
            };
            result catch |err| {
                log.warn(.cache, "write failed", .{ .op = std.meta.activeTag(entry.op), .url = entry.url, .err = err });
            };
        }

        if (batch.maintenance) |timestamp| {
            runMaintenance(conn, timestamp, self.opts.entry_limit);
        }

        conn.raw().commit() catch |err| {
            log.err(.cache, "commit write", .{ .err = err });
            conn.raw().rollback() catch {};
        };
    }

    fn now() u64 {
        return lp.datetime.milliTimestamp(.awake);
    }
};

// Encodes the stored headers the 304 doesn't replace.
fn keepStoredHeaders(conn: *Pool.Conn, encoder: *HeaderEncoder, url: []const u8, headers: []const Http.Header, privatecache: bool) !void {
    const current = try conn.row(.keep_stored_headers, .{ url, privatecache }) orelse {
        log.debug(.cache, "renew", .{ .url = url, .reason = "missing" });
        return error.CacheEntryNotFound;
    };
    defer current.deinit();

    var it: HeaderIterator = try .init(current.get(Blob, 0).data);
    while (try it.next()) |stored| {
        const replaced = for (headers) |h| {
            if (std.mem.eql(u8, h.name, stored.name) and isContentLength(h.name) == false) {
                break true;
            }
        } else false;
        if (replaced == false) {
            try encoder.add(stored);
        }
    }
}

// The headers are borrowed from blob.
fn decodeHeaders(arena: std.mem.Allocator, blob: []const u8) ![]Http.Header {
    var it: HeaderIterator = try .init(blob);
    const headers = try arena.alloc(Http.Header, it.remaining);
    for (headers) |*h| {
        h.* = try it.pair();
    }
    try it.end();
    return headers;
}

// One digest of the request's values for the names the response's Vary lists,
// as Chrome's HttpVaryData: an absent header counts as empty, and a newline
// ends each value so that two values can't read as one.
fn varyDigest(headers: []const Http.Header, request_headers: []const Http.Header) [Sha256.digest_length]u8 {
    var sha: Sha256 = .init(.{});
    for (headers) |h| {
        if (!std.mem.eql(u8, h.name, "vary")) {
            continue;
        }
        var it = std.mem.splitScalar(u8, h.value, ',');
        while (it.next()) |part| {
            const name = std.mem.trim(u8, part, &std.ascii.whitespace);
            for (request_headers) |rh| {
                if (std.ascii.eqlIgnoreCase(rh.name, name)) {
                    sha.update(rh.value);
                    break;
                }
            }
            sha.update("\n");
        }
    }
    return sha.finalResult();
}

fn isContentLength(name: []const u8) bool {
    return std.mem.eql(u8, name, "content-length");
}

// We depend on the response header names being lowercase. HttpClient does this.
// Assert it in debug mode.
fn assertLowercaseNames(headers: []const Http.Header) void {
    if (comptime lp.IS_DEBUG) {
        for (headers) |h| {
            for (h.name) |b| {
                std.debug.assert(std.ascii.isUpper(b) == false);
            }
        }
    }
}

// We encode headers using length-prefixed name, length-prefixed value
// and end with a count of the total # of headers. Putting the count at the
// end is a bit unorthodox, but it makes writing simpler AND, we aren't
// streaming: we have the full header blob in memory, reading the last 2 bytes
// is as easy as reading the first two.
const HeaderEncoder = struct {
    count: u16 = 0,
    writer: *std.Io.Writer,

    fn all(writer: *std.Io.Writer, headers: []const Http.Header) !void {
        var encoder: HeaderEncoder = .{ .writer = writer };
        for (headers) |h| {
            try encoder.add(h);
        }
        try encoder.finish();
    }

    fn add(self: *HeaderEncoder, h: Http.Header) !void {
        if (self.count == std.math.maxInt(u16)) {
            return error.TooManyHeaders;
        }
        if (h.name.len > std.math.maxInt(u16)) {
            return error.InvalidHeaderName;
        }
        if (h.value.len > std.math.maxInt(u16)) {
            return error.InvalidHeaderValue;
        }
        try self.writer.writeInt(u16, @intCast(h.name.len), .little);
        try self.writer.writeAll(h.name);
        try self.writer.writeInt(u16, @intCast(h.value.len), .little);
        try self.writer.writeAll(h.value);
        self.count += 1;
    }

    fn finish(self: *HeaderEncoder) !void {
        try self.writer.writeInt(u16, self.count, .little);
    }
};

const HeaderIterator = struct {
    data: []const u8,
    remaining: u16,

    fn init(blob: []const u8) !HeaderIterator {
        if (blob.len < 2) {
            return error.CorruptEntry;
        }
        const pairs_len = blob.len - 2;
        const count = std.mem.readInt(u16, blob[pairs_len..][0..2], .little);
        if (@as(usize, count) * 4 > pairs_len) {
            // every name=>value pair is at least 4 bytes (the two u16 lengths)
            return error.CorruptEntry;
        }
        return .{
            .remaining = count,
            .data = blob[0..pairs_len],
        };
    }

    fn next(self: *HeaderIterator) !?Http.Header {
        if (self.remaining == 0) {
            try self.end();
            return null;
        }
        return try self.pair();
    }

    fn pair(self: *HeaderIterator) !Http.Header {
        if (self.remaining == 0) {
            return error.CorruptEntry;
        }
        self.remaining -= 1;
        const name = try self.take();
        return .{ .name = name, .value = try self.take() };
    }

    // The count and the pairs must agree.
    fn end(self: *const HeaderIterator) !void {
        if (self.remaining != 0 or self.data.len != 0) {
            return error.CorruptEntry;
        }
    }

    fn take(self: *HeaderIterator) ![]const u8 {
        if (self.data.len < 2) {
            return error.CorruptEntry;
        }
        const len = std.mem.readInt(u16, self.data[0..2], .little);
        const rest = self.data[2..];
        if (rest.len < len) {
            return error.CorruptEntry;
        }
        self.data = rest[len..];
        return rest[0..len];
    }
};

const testing = @import("../../testing.zig");

// Writes are immediate: these tests are about what is written. The
// "SqliteCache: background" tests are about when.
fn setupCache(allocator: std.mem.Allocator) !SqliteCache {
    return .init(allocator, .memory, .{ .writes = .immediate });
}

test "SqliteCache: basic put and get" {
    var cache = try setupCache(testing.allocator);
    defer cache.deinit();

    const now: u64 = @intCast(std.Io.Timestamp.now(testing.io, .boot).toSeconds());
    const req = CachePutRequest{
        .url = "https://example.com",
        .content_type = "text/html",
        .private = false,
        .status = 200,
        .stored_at = now,
        .age_at_store = 0,
        .cache_control = .{ .max_age = 600, .must_revalidate = false },
        .headers = &.{.{ .name = "content-type", .value = "text/html" }},
        .request_headers = &.{},
    };

    _ = cache.put(req, "hello world");

    const result = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com",
        .timestamp = now,
        .request_headers = &.{},
    });

    try testing.expect(result == .hit);
    try testing.expectEqual("hello world", result.hit.data.buffer);
    try testing.expectEqual(@as(u16, 200), result.hit.status);
    try testing.expectEqual("text/html", result.hit.content_type);
}

test "SqliteCache: get expiration" {
    var cache = try setupCache(testing.allocator);
    defer cache.deinit();

    const now = 5000;
    const max_age = 1000;

    const req = CachePutRequest{
        .url = "https://example.com",
        .content_type = "text/html",
        .private = false,
        .status = 200,
        .stored_at = now,
        .age_at_store = 900,
        .cache_control = .{ .max_age = max_age },
        .etag = "ABC",
        .headers = &.{},
        .request_headers = &.{},
    };

    _ = cache.put(req, "hello world");

    // age = 50 + 900 = 950 < 1000: fresh
    const fresh = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com",
        .timestamp = now + 50,
        .request_headers = &.{},
    });
    try testing.expect(fresh == .hit);

    const stale = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com",
        .timestamp = now + 200,
        .request_headers = &.{},
    });
    try testing.expect(stale == .revalidate);
    try testing.expectEqual("hello world", stale.revalidate.data.buffer);
}

test "SqliteCache: get expiration (without validators)" {
    var cache = try setupCache(testing.allocator);
    defer cache.deinit();

    const now = 5000;
    const max_age = 1000;

    const req = CachePutRequest{
        .url = "https://example.com",
        .content_type = "text/html",
        .private = false,
        .status = 200,
        .stored_at = now,
        .age_at_store = 900,
        .cache_control = .{ .max_age = max_age },
        .headers = &.{},
        .request_headers = &.{},
    };

    _ = cache.put(req, "hello world");

    // age = 50 + 900 = 950 < 1000: fresh
    const fresh = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com",
        .timestamp = now + 50,
        .request_headers = &.{},
    });
    try testing.expect(fresh == .hit);

    const stale = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com",
        .timestamp = now + 200,
        .request_headers = &.{},
    });
    try testing.expect(stale == .stale);
}

test "SqliteCache: put override" {
    var cache = try setupCache(testing.allocator);
    defer cache.deinit();

    {
        const req = CachePutRequest{
            .url = "https://example.com",
            .content_type = "text/html",
            .private = false,
            .status = 200,
            .stored_at = 5000,
            .age_at_store = 0,
            .cache_control = .{ .max_age = 1000 },
            .headers = &.{},
            .request_headers = &.{},
        };
        _ = cache.put(req, "hello world");

        const result = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
            .url = "https://example.com",
            .timestamp = 5000,
            .request_headers = &.{},
        });
        try testing.expect(result == .hit);
        try testing.expectEqual("hello world", result.hit.data.buffer);
    }

    {
        const req = CachePutRequest{
            .url = "https://example.com",
            .content_type = "text/html",
            .private = false,
            .status = 200,
            .stored_at = 10000,
            .age_at_store = 0,
            .cache_control = .{ .max_age = 2000 },
            .headers = &.{},
            .request_headers = &.{},
        };
        _ = cache.put(req, "goodbye world");

        const result = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
            .url = "https://example.com",
            .timestamp = 10000,
            .request_headers = &.{},
        });
        try testing.expect(result == .hit);
        try testing.expectEqual("goodbye world", result.hit.data.buffer);
    }
}

// Stores a response that varies on `vary` to a request with `request_headers`.
fn putVary(cache: *SqliteCache, now: u64, vary: []const u8, request_headers: []const Http.Header) void {
    _ = cache.put(.{
        .url = "https://example.com",
        .content_type = "text/html",
        .private = false,
        .status = 200,
        .stored_at = now,
        .age_at_store = 0,
        .cache_control = .{ .max_age = 600 },
        .headers = &.{
            .{ .name = "cache-control", .value = "max-age=600" },
            .{ .name = "vary", .value = vary },
        },
        .request_headers = request_headers,
    }, "hello world");
}

test "SqliteCache: vary hit and miss" {
    var cache = try setupCache(testing.allocator);
    defer cache.deinit();

    const now: u64 = @intCast(std.Io.Timestamp.now(testing.io, .boot).toSeconds());
    putVary(&cache, now, "accept-encoding", &.{.{ .name = "Accept-Encoding", .value = "gzip" }});

    const hit = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com",
        .timestamp = now,
        .request_headers = &.{.{ .name = "Accept-Encoding", .value = "gzip" }},
    });
    try testing.expect(hit == .hit);
    try testing.expectEqual("hello world", hit.hit.data.buffer);

    const mismatch = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com",
        .timestamp = now,
        .request_headers = &.{.{ .name = "Accept-Encoding", .value = "br" }},
    });
    try testing.expect(mismatch == .miss);

    const other_case = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com",
        .timestamp = now,
        .request_headers = &.{.{ .name = "Accept-Encoding", .value = "GZIP" }},
    });
    try testing.expect(other_case == .miss);

    const missing_header = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com",
        .timestamp = now,
        .request_headers = &.{},
    });
    try testing.expect(missing_header == .miss);
}

test "SqliteCache: vary multiple headers" {
    var cache = try setupCache(testing.allocator);
    defer cache.deinit();

    // The stored request lacked Accept-Language.
    const now: u64 = @intCast(std.Io.Timestamp.now(testing.io, .boot).toSeconds());
    putVary(&cache, now, "accept-encoding, accept-language", &.{.{ .name = "Accept-Encoding", .value = "gzip" }});

    const hit = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com",
        .timestamp = now,
        .request_headers = &.{
            .{ .name = "Accept-Encoding", .value = "gzip" },
            .{ .name = "Accept-Language", .value = "" },
        },
    });
    try testing.expect(hit == .hit);
    try testing.expectEqual("hello world", hit.hit.data.buffer);

    const mismatch = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com",
        .timestamp = now,
        .request_headers = &.{
            .{ .name = "Accept-Encoding", .value = "gzip" },
            .{ .name = "Accept-Language", .value = "fr" },
        },
    });
    try testing.expect(mismatch == .miss);
}

test "SqliteCache: vary stores one digest of the request's values" {
    var cache = try setupCache(testing.allocator);
    defer cache.deinit();

    putVary(&cache, 5000, "authorization, cookie, x-foo", &.{
        .{ .name = "Authorization", .value = "Bearer t" },
        .{ .name = "cookie", .value = "who=a" },
    });

    const conn = try cache.pool.acquire();
    defer cache.pool.release(conn);
    var row = (try conn.raw().row("select vary_headers from cache", .{})).?;
    defer row.deinit();

    var expected: [Sha256.digest_length]u8 = undefined;
    Sha256.hash("Bearer t\nwho=a\n\n", &expected, .{});
    try testing.expectEqual(&expected, row.get(Blob, 0).data);
}

test "SqliteCache: clear removes all entries" {
    var cache = try setupCache(testing.allocator);
    defer cache.deinit();

    const now: u64 = @intCast(std.Io.Timestamp.now(testing.io, .boot).toSeconds());
    _ = cache.put(.{
        .url = "https://example.com/a",
        .content_type = "text/html",
        .private = false,
        .status = 200,
        .stored_at = now,
        .age_at_store = 0,
        .cache_control = .{ .max_age = 600 },
        .headers = &.{},
        .request_headers = &.{},
    }, "body a");

    _ = cache.put(.{
        .url = "https://example.com/b",
        .content_type = "text/html",
        .private = false,
        .status = 200,
        .stored_at = now,
        .age_at_store = 0,
        .cache_control = .{ .max_age = 600 },
        .headers = &.{},
        .request_headers = &.{},
    }, "body b");

    try testing.expect((try cache.get(
        testing.arena_allocator,
        testing.arena_allocator,
        .{
            .url = "https://example.com/a",
            .timestamp = now,
            .request_headers = &.{},
        },
    )) == .hit);
    try testing.expect((try cache.get(
        testing.arena_allocator,
        testing.arena_allocator,
        .{
            .url = "https://example.com/b",
            .timestamp = now,
            .request_headers = &.{},
        },
    )) == .hit);

    cache.clear();

    try testing.expect((try cache.get(
        testing.arena_allocator,
        testing.arena_allocator,
        .{
            .url = "https://example.com/a",
            .timestamp = now,
            .request_headers = &.{},
        },
    )) == .miss);
    try testing.expect((try cache.get(
        testing.arena_allocator,
        testing.arena_allocator,
        .{
            .url = "https://example.com/b",
            .timestamp = now,
            .request_headers = &.{},
        },
    )) == .miss);
}

test "SqliteCache: put after clear works" {
    var cache = try setupCache(testing.allocator);
    defer cache.deinit();

    const now: u64 = @intCast(std.Io.Timestamp.now(testing.io, .boot).toSeconds());
    const req = CachePutRequest{
        .url = "https://example.com",
        .content_type = "text/html",
        .private = false,
        .status = 200,
        .stored_at = now,
        .age_at_store = 0,
        .cache_control = .{ .max_age = 600 },
        .headers = &.{},
        .request_headers = &.{},
    };

    _ = cache.put(req, "before clear");
    cache.clear();

    try testing.expect((try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com",
        .timestamp = now,
        .request_headers = &.{},
    })) == .miss);

    _ = cache.put(req, "after clear");
    const result = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com",
        .timestamp = now,
        .request_headers = &.{},
    });
    try testing.expect(result == .hit);
    try testing.expectEqual("after clear", result.hit.data.buffer);
}

test "SqliteCache: evict removes entry" {
    var cache = try setupCache(testing.allocator);
    defer cache.deinit();

    const now: u64 = @intCast(std.Io.Timestamp.now(testing.io, .boot).toSeconds());
    const req = CachePutRequest{
        .url = "https://example.com",
        .content_type = "text/html",
        .private = false,
        .status = 200,
        .stored_at = now,
        .age_at_store = 0,
        .cache_control = .{ .max_age = 600 },
        .headers = &.{},
        .request_headers = &.{},
    };

    _ = cache.put(req, "hello world");

    const before = try cache.get(testing.arena_allocator, testing.arena_allocator, .{ .url = "https://example.com", .timestamp = now, .request_headers = &.{} });
    try testing.expect(before == .hit);

    cache.evict("https://example.com");

    try testing.expect((try cache.get(
        testing.arena_allocator,
        testing.arena_allocator,
        .{
            .url = "https://example.com",
            .timestamp = now,
            .request_headers = &.{},
        },
    )) == .miss);
}

test "SqliteCache: renew refreshes expiry" {
    var cache = try setupCache(testing.allocator);
    defer cache.deinit();

    const now: i64 = 5000;
    _ = cache.put(.{
        .url = "https://example.com",
        .content_type = "text/html",
        .private = false,
        .status = 200,
        .stored_at = now,
        .age_at_store = 0,
        .cache_control = .{ .max_age = 1000 },
        .etag = "ABC",
        .headers = &.{},
        .request_headers = &.{},
    }, "hello world");

    cache.renew(.{
        .url = "https://example.com",
        .timestamp = now + 500,
        .headers = &.{},
        .request_headers = &.{},
    });

    // Clock reset to now+500, so still fresh at now+1200
    const fresh = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com",
        .timestamp = now + 1200,
        .request_headers = &.{},
    });
    try testing.expect(fresh == .hit);

    const stale = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com",
        .timestamp = now + 1500,
        .request_headers = &.{},
    });
    try testing.expect(stale == .revalidate);
}

test "SqliteCache: renew preserves body" {
    var cache = try setupCache(testing.allocator);
    defer cache.deinit();

    const now: u64 = @intCast(std.Io.Timestamp.now(testing.io, .boot).toSeconds());
    _ = cache.put(.{
        .url = "https://example.com",
        .content_type = "text/html",
        .private = false,
        .status = 200,
        .stored_at = now,
        .age_at_store = 0,
        .cache_control = .{ .max_age = 600 },
        .headers = &.{},
        .request_headers = &.{},
    }, "original body");

    cache.renew(.{
        .url = "https://example.com",
        .timestamp = now + 100,
        .headers = &.{},
        .request_headers = &.{},
    });

    const result = try cache.get(
        testing.arena_allocator,
        testing.arena_allocator,
        .{
            .url = "https://example.com",
            .timestamp = now + 100,
            .request_headers = &.{},
        },
    );
    try testing.expect(result == .hit);
    try testing.expectEqual("original body", result.hit.data.buffer);
}

test "SqliteCache: script cache is kept by renew and cleared by put" {
    var cache = try setupCache(testing.allocator);
    defer cache.deinit();

    const now: u64 = @intCast(std.Io.Timestamp.now(testing.io, .boot).toSeconds());
    const req: CachePutRequest = .{
        .url = "https://example.com/a.js",
        .content_type = "text/javascript",
        .private = false,
        .status = 200,
        .stored_at = now,
        .age_at_store = 0,
        .cache_control = .{ .max_age = 600 },
        .headers = &.{},
        .request_headers = &.{},
    };
    _ = cache.put(req, "var a = 1;");
    try testing.expectEqual(null, try getScriptCache(&cache, now));

    // Not written when the stored body isn't the one the bytes came from.
    cache.putScriptCache(req.url, "var a = 2;", "stale", false);
    try testing.expectEqual(null, try getScriptCache(&cache, now));

    cache.putScriptCache(req.url, "var a = 1;", "compiled", true);
    try testing.expectEqual("compiled", (try getScriptCache(&cache, now)).?);
    try testing.expectEqual(true, try getScriptCacheMuted(&cache, now));

    cache.renew(.{ .url = req.url, .timestamp = now + 100, .headers = &.{}, .request_headers = &.{} });
    try testing.expectEqual("compiled", (try getScriptCache(&cache, now + 100)).?);
    try testing.expectEqual(true, try getScriptCacheMuted(&cache, now + 100));

    cache.putScriptCache(req.url, "var a = 1;", "unmuted", false);
    try testing.expectEqual("unmuted", (try getScriptCache(&cache, now)).?);
    try testing.expectEqual(false, try getScriptCacheMuted(&cache, now));

    cache.putScriptCache(req.url, "var a = 1;", "compiled", true);
    _ = cache.put(req, "var a = 1;");
    try testing.expectEqual(null, try getScriptCache(&cache, now));
    try testing.expectEqual(false, try getScriptCacheMuted(&cache, now));
}

fn getScriptCacheHit(cache: *SqliteCache, now: u64) !CachedResponse {
    const result = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com/a.js",
        .timestamp = now,
        .request_headers = &.{},
    });
    return result.hit;
}

fn getScriptCache(cache: *SqliteCache, now: u64) !?[]const u8 {
    return (try getScriptCacheHit(cache, now)).script_cache;
}

fn getScriptCacheMuted(cache: *SqliteCache, now: u64) !bool {
    return (try getScriptCacheHit(cache, now)).script_cache_muted;
}

test "SqliteCache: renew merges the 304's headers into the stored ones" {
    var cache = try setupCache(testing.allocator);
    defer cache.deinit();

    const now: u64 = @intCast(std.Io.Timestamp.now(testing.io, .boot).toSeconds());
    _ = cache.put(.{
        .url = "https://example.com",
        .content_type = "application/json",
        .private = false,
        .status = 200,
        .stored_at = now,
        .age_at_store = 0,
        .cache_control = .{ .max_age = 0 },
        .etag = "\"v1\"",
        .headers = &.{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "content-length", .value = "11" },
            .{ .name = "etag", .value = "\"v1\"" },
            .{ .name = "link", .value = "</old>" },
        },
        .request_headers = &.{.{ .name = "Accept-Encoding", .value = "gzip" }},
    }, "hello world");

    cache.renew(.{
        .url = "https://example.com",
        .timestamp = now + 100,
        .headers = &.{
            .{ .name = "etag", .value = "\"v2\"" },
            .{ .name = "cache-control", .value = "max-age=600" },
            .{ .name = "content-length", .value = "0" },
            .{ .name = "link", .value = "</a>" },
            .{ .name = "link", .value = "</b>" },
        },
        .request_headers = &.{.{ .name = "Accept-Encoding", .value = "gzip" }},
    });

    const result = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com",
        .timestamp = now + 100,
        .request_headers = &.{.{ .name = "Accept-Encoding", .value = "gzip" }},
    });
    try testing.expect(result == .hit);

    const expected = [_]Http.Header{
        .{ .name = "content-type", .value = "application/json" },
        .{ .name = "content-length", .value = "11" },
        .{ .name = "etag", .value = "\"v2\"" },
        .{ .name = "cache-control", .value = "max-age=600" },
        .{ .name = "link", .value = "</a>" },
        .{ .name = "link", .value = "</b>" },
    };
    const headers = result.hit.headers;
    try testing.expectEqual(expected.len, headers.len);
    for (expected, headers) |e, h| {
        try testing.expectEqual(e.name, h.name);
        try testing.expectEqual(e.value, h.value);
    }
}

test "SqliteCache: renew recomputes the vary digest" {
    var cache = try setupCache(testing.allocator);
    defer cache.deinit();

    const now: u64 = @intCast(std.Io.Timestamp.now(testing.io, .boot).toSeconds());
    _ = cache.put(.{
        .url = "https://example.com",
        .content_type = "text/html",
        .private = false,
        .status = 200,
        .stored_at = now,
        .age_at_store = 0,
        .cache_control = .{ .max_age = 0 },
        .etag = "\"v1\"",
        .headers = &.{
            .{ .name = "vary", .value = "accept-encoding" },
            .{ .name = "vary", .value = "origin" },
        },
        .request_headers = &.{
            .{ .name = "Accept-Encoding", .value = "gzip" },
            .{ .name = "Origin", .value = "https://a.com" },
        },
    }, "hello world");

    // The revalidating request differs from the stored one, and the 304's
    // Vary replaces both stored lines.
    cache.renew(.{
        .url = "https://example.com",
        .timestamp = now + 100,
        .headers = &.{
            .{ .name = "cache-control", .value = "max-age=600" },
            .{ .name = "vary", .value = "accept-encoding" },
        },
        .request_headers = &.{.{ .name = "Accept-Encoding", .value = "br" }},
    });

    const hit = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com",
        .timestamp = now + 100,
        .request_headers = &.{.{ .name = "Accept-Encoding", .value = "br" }},
    });
    try testing.expect(hit == .hit);

    const miss = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com",
        .timestamp = now + 100,
        .request_headers = &.{.{ .name = "Accept-Encoding", .value = "gzip" }},
    });
    try testing.expect(miss == .miss);
}

test "SqliteCache: maintenance purges expired entries without validators" {
    var cache = try setupCache(testing.allocator);
    defer cache.deinit();

    // Expires at 6000, no validators: purged.
    _ = cache.put(.{
        .url = "https://example.com/expired",
        .content_type = "text/html",
        .private = false,
        .status = 200,
        .stored_at = 5000,
        .age_at_store = 0,
        .cache_control = .{ .max_age = 1000 },
        .headers = &.{},
        .request_headers = &.{},
    }, "expired");

    // Expires at 6000 but has an etag: kept for revalidation.
    _ = cache.put(.{
        .url = "https://example.com/revalidate",
        .content_type = "text/html",
        .private = false,
        .status = 200,
        .stored_at = 5000,
        .age_at_store = 0,
        .cache_control = .{ .max_age = 1000 },
        .etag = "ABC",
        .headers = &.{},
        .request_headers = &.{},
    }, "revalidate");

    // Expires at 7900: kept.
    _ = cache.put(.{
        .url = "https://example.com/fresh",
        .content_type = "text/html",
        .private = false,
        .status = 200,
        .stored_at = 6900,
        .age_at_store = 0,
        .cache_control = .{ .max_age = 1000 },
        .headers = &.{},
        .request_headers = &.{},
    }, "fresh");

    cache.maintenance(7000);

    try testing.expect((try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com/expired",
        .timestamp = 7000,
        .request_headers = &.{},
    })) == .miss);
    try testing.expect((try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com/revalidate",
        .timestamp = 7000,
        .request_headers = &.{},
    })) == .revalidate);
    try testing.expect((try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com/fresh",
        .timestamp = 7000,
        .request_headers = &.{},
    })) == .hit);
}

test "SqliteCache: expired purge uses the cache_expiry index" {
    var cache = try setupCache(testing.allocator);
    defer cache.deinit();

    const conn = try cache.pool.acquire();
    defer cache.pool.release(conn);

    var plan = (try conn.raw().row(
        "explain query plan " ++ purge_expired_sql,
        .{@as(i64, 0)},
    )) orelse return error.NoQueryPlan;
    defer plan.deinit();

    const detail = plan.get([]const u8, 3);
    if (std.mem.find(u8, detail, "cache_expiry") == null) {
        std.debug.print("query plan: {s}\n", .{detail});
        return error.FullTableScan;
    }
}

test "SqliteCache: evicts oldest entries over the limit" {
    var cache = try SqliteCache.init(testing.allocator, .memory, .{ .entry_limit = 3, .writes = .immediate });
    defer cache.deinit();

    const now: u64 = @intCast(std.Io.Timestamp.now(testing.io, .boot).toSeconds());

    const urls = [_][:0]const u8{
        "https://example.com/a",
        "https://example.com/b",
        "https://example.com/c",
        "https://example.com/d",
    };

    for (urls, 0..) |url, i| {
        _ = cache.put(.{
            .url = url,
            .content_type = "text/html",
            .private = false,
            .status = 200,
            .stored_at = now + i,
            .age_at_store = 0,
            .cache_control = .{ .max_age = 600 },
            .headers = &.{},
            .request_headers = &.{},
        }, url);
    }

    cache.maintenance(now + urls.len);

    const evicted = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com/a",
        .timestamp = now,
        .request_headers = &.{},
    });
    try testing.expect(evicted == .miss);

    for (urls[1..]) |url| {
        const hit = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
            .url = url,
            .timestamp = now + urls.len,
            .request_headers = &.{},
        });
        try testing.expect(hit == .hit);
        try testing.expectEqual(url, hit.hit.data.buffer);
    }
}

test "SqliteCache: starts over from an unreadable database" {
    testing.expectLog(&.{.cache});
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "cache.db", .data = "This is not an SQLite database, only a page of text where its header would be." });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "cache.db-wal", .data = "stale" });

    const cache_dir = try std.Io.Dir.path.join(testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer testing.allocator.free(cache_dir);

    var cache = try SqliteCache.init(testing.allocator, .{ .path = cache_dir }, .{ .writes = .immediate });
    defer cache.deinit();

    const now: u64 = @intCast(std.Io.Timestamp.now(testing.io, .boot).toSeconds());
    _ = cache.put(.{
        .url = "https://example.com",
        .content_type = "text/html",
        .private = false,
        .status = 200,
        .stored_at = now,
        .age_at_store = 0,
        .cache_control = .{ .max_age = 600 },
        .headers = &.{},
        .request_headers = &.{},
    }, "hello world");

    const result = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com",
        .timestamp = now,
        .request_headers = &.{},
    });
    try testing.expect(result == .hit);
    try testing.expectEqual("hello world", result.hit.data.buffer);
}

test "SqliteCache: starts over from another schema version" {
    testing.expectLog(&.{.cache});
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cache_dir = try std.Io.Dir.path.join(testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer testing.allocator.free(cache_dir);

    {
        // The schema from before user_version was used.
        const db_path = try testing.allocator.printSentinel("{s}/" ++ db_name, .{cache_dir}, 0);
        defer testing.allocator.free(db_path);
        const conn = try Sqlite.Conn.open(db_path);
        defer conn.close();
        try conn.exec("create table migrations (id integer primary key, applied_at integer not null) strict", .{});
        try conn.exec("create table cache (url text not null primary key, body blob not null) strict", .{});
    }

    var cache = try SqliteCache.init(testing.allocator, .{ .path = cache_dir }, .{ .writes = .immediate });
    defer cache.deinit();

    {
        const conn = try cache.pool.acquire();
        defer cache.pool.release(conn);
        try testing.expectEqual(schema_version, (try conn.raw().scalar(i64, "pragma user_version", .{})).?);
        try testing.expectEqual(0, (try conn.raw().scalar(i64, "select count(*) from sqlite_schema where name = 'migrations'", .{})).?);
    }

    const now: u64 = @intCast(std.Io.Timestamp.now(testing.io, .boot).toSeconds());
    _ = cache.put(.{
        .url = "https://example.com",
        .content_type = "text/html",
        .private = false,
        .status = 200,
        .stored_at = now,
        .age_at_store = 0,
        .cache_control = .{ .max_age = 600 },
        .headers = &.{.{ .name = "x-test", .value = "1" }},
        .request_headers = &.{},
    }, "hello world");

    const result = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com",
        .timestamp = now,
        .request_headers = &.{},
    });
    try testing.expect(result == .hit);
    try testing.expectEqual("hello world", result.hit.data.buffer);
    try testing.expectEqual(1, result.hit.headers.len);
    try testing.expectEqual("x-test", result.hit.headers[0].name);
}

fn putCorruptible(cache: *SqliteCache, now: u64) void {
    _ = cache.put(.{
        .url = "https://example.com",
        .content_type = "text/html",
        .private = false,
        .status = 200,
        .stored_at = now,
        .age_at_store = 0,
        .cache_control = .{ .max_age = 600 },
        .etag = "ABC",
        .headers = &.{.{ .name = "x-test", .value = "1" }},
        .request_headers = &.{},
    }, "hello world");
}

fn corrupt(cache: *SqliteCache, sql: [:0]const u8) !void {
    const conn = try cache.pool.acquire();
    defer cache.pool.release(conn);
    try conn.raw().exec(sql, .{});
}

fn entryCount(cache: *SqliteCache) !i64 {
    const conn = try cache.pool.acquire();
    defer cache.pool.release(conn);
    return (try conn.raw().scalar(i64, "select count(*) from cache", .{})).?;
}

test "SqliteCache: get discards a corrupt entry" {
    const corruptions = [_][:0]const u8{
        // count says 2, one pair (aaa: b) present
        "update cache set headers = x'03006161610100620200'",
        // count says 0, a pair present
        "update cache set headers = x'0100610100620000'",
        // value length past the end
        "update cache set headers = x'010061ff00620100'",
        // count far larger than the pairs could hold
        "update cache set headers = x'ffff'",
        // not a SHA-256 digest
        "update cache set vary_headers = x'00'",
        "update cache set status = -1",
        "update cache set status = 70000",
        "update cache set max_age = -5",
    };

    const now: u64 = 5000;
    for (corruptions) |sql| {
        testing.expectLog(&.{.cache});
        var cache = try setupCache(testing.allocator);
        defer cache.deinit();

        putCorruptible(&cache, now);
        try corrupt(&cache, sql);

        const result = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
            .url = "https://example.com",
            .timestamp = now,
            .request_headers = &.{},
        });
        try testing.expect(result == .miss);
        try testing.expectEqual(0, try entryCount(&cache));
    }
}

test "SqliteCache: renew discards a corrupt entry" {
    testing.expectLog(&.{.cache});

    var cache = try setupCache(testing.allocator);
    defer cache.deinit();

    putCorruptible(&cache, 5000);
    try corrupt(&cache, "update cache set headers = x'01'");

    cache.renew(.{ .url = "https://example.com", .timestamp = 5100, .headers = &.{}, .request_headers = &.{} });
    try testing.expectEqual(0, try entryCount(&cache));
}

test "SqliteCache: clock gone backwards" {
    var cache = try setupCache(testing.allocator);
    defer cache.deinit();

    putCorruptible(&cache, 5000);
    const result = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com",
        .timestamp = 4000,
        .request_headers = &.{},
    });
    try testing.expect(result == .hit);
    try testing.expectEqual(1, result.hit.headers.len);
}

fn backgroundCache(opts: Options) !SqliteCache {
    var o = opts;
    o.writes = .background;
    return .init(testing.allocator, .memory, o);
}

fn testPut(url: [:0]const u8, now: u64) CachePutRequest {
    return .{
        .url = url,
        .content_type = "text/html",
        .private = false,
        .status = 200,
        .stored_at = now,
        .age_at_store = 0,
        .cache_control = .{ .max_age = 600 },
        .headers = &.{},
        .request_headers = &.{},
    };
}

fn waitForEntries(cache: *SqliteCache, expected: i64) !void {
    var tries: usize = 0;
    while (try entryCount(cache) != expected) : (tries += 1) {
        if (tries == 400) {
            return error.Timeout;
        }
        lp.io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
}

test "SqliteCache: background writes wait for a flush" {
    var cache = try backgroundCache(.{ .flush_interval = .fromSeconds(3600) });
    defer cache.deinit();

    try testing.expect(cache.put(testPut("https://example.com", 5000), "hello world"));
    try testing.expectEqual(0, try entryCount(&cache));

    cache.flush();
    const result = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com",
        .timestamp = 5000,
        .request_headers = &.{},
    });
    try testing.expect(result == .hit);
    try testing.expectEqual("hello world", result.hit.data.buffer);
}

test "SqliteCache: background writes are flushed after the interval" {
    var cache = try backgroundCache(.{ .flush_interval = .fromMilliseconds(10) });
    defer cache.deinit();

    try testing.expect(cache.put(testPut("https://example.com", 5000), "hello world"));
    try waitForEntries(&cache, 1);
}

test "SqliteCache: background writes are flushed once enough is queued" {
    var cache = try backgroundCache(.{ .flush_interval = .fromSeconds(3600), .flush_bytes = 1 });
    defer cache.deinit();

    try testing.expect(cache.put(testPut("https://example.com", 5000), "hello world"));
    try waitForEntries(&cache, 1);
}

test "SqliteCache: background writes keep their order in a batch" {
    var cache = try backgroundCache(.{ .flush_interval = .fromSeconds(3600) });
    defer cache.deinit();

    const req = testPut("https://example.com/a.js", 5000);
    try testing.expect(cache.put(req, "var a = 1;"));
    cache.putScriptCache(req.url, "var a = 1;", "compiled", true);
    cache.renew(.{ .url = req.url, .timestamp = 5100, .headers = &.{}, .request_headers = &.{} });
    cache.flush();

    try testing.expectEqual("compiled", (try getScriptCache(&cache, 5100)).?);
    try testing.expectEqual(true, try getScriptCacheMuted(&cache, 5100));
}

test "SqliteCache: background writes over the budget are dropped" {
    var cache = try backgroundCache(.{ .flush_interval = .fromSeconds(3600), .max_queued_bytes = 1 });
    defer cache.deinit();

    try testing.expect(cache.put(testPut("https://example.com", 5000), "hello world") == false);
    cache.flush();
    try testing.expectEqual(0, try entryCount(&cache));
}

test "SqliteCache: clear drops the queued writes" {
    var cache = try backgroundCache(.{ .flush_interval = .fromSeconds(3600) });
    defer cache.deinit();

    try testing.expect(cache.put(testPut("https://example.com/a", 5000), "a"));
    cache.flush();
    try testing.expect(cache.put(testPut("https://example.com/b", 5000), "b"));
    cache.clear();
    try testing.expectEqual(0, try entryCount(&cache));

    try testing.expect(cache.put(testPut("https://example.com/c", 5000), "c"));
    cache.flush();
    try testing.expectEqual(1, try entryCount(&cache));
}

test "SqliteCache: deinit writes what is queued" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache_dir = try std.Io.Dir.path.join(testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer testing.allocator.free(cache_dir);

    // init's maintenance purges by the real clock.
    const now = lp.datetime.timestamp(.real);
    {
        var cache: SqliteCache = try .init(testing.allocator, .{ .path = cache_dir }, .{ .flush_interval = .fromSeconds(3600) });
        defer cache.deinit();
        try testing.expect(cache.put(testPut("https://example.com", now), "hello world"));
    }

    var cache: SqliteCache = try .init(testing.allocator, .{ .path = cache_dir }, .{ .writes = .immediate });
    defer cache.deinit();
    const result = try cache.get(testing.arena_allocator, testing.arena_allocator, .{
        .url = "https://example.com",
        .timestamp = now,
        .request_headers = &.{},
    });
    try testing.expect(result == .hit);
    try testing.expectEqual("hello world", result.hit.data.buffer);
}
