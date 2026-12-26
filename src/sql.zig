//! Pure SQL helpers, identifier validation, statement splitting, and directory discovery.
const std = @import("std");

pub const default_table_name = "schema_migrations";
pub const default_separator = "-- migrate:split";
pub const default_max_sql_bytes: usize = 1024 * 1024;
pub const max_identifier_part_len: usize = 63;

pub const Migration = struct {
    version: i32,
    path: []const u8 = "",
    description: []const u8 = "",
    sql: ?[]const u8 = null,
};

pub const Options = struct {
    table_name: []const u8 = default_table_name,
    separator: []const u8 = default_separator,
    advisory_lock_id: ?i64 = null,
    max_sql_bytes: usize = default_max_sql_bytes,
};

pub const Result = struct {
    applied: usize,
    current: i32,
};

pub const StatementIterator = struct {
    rest: []const u8,
    separator: []const u8,
    done: bool = false,

    pub fn next(self: *StatementIterator) ?[]const u8 {
        while (!self.done) {
            if (self.separator.len == 0) {
                self.done = true;
                const trimmed = std.mem.trim(u8, self.rest, " \t\r\n");
                return if (trimmed.len > 0) trimmed else null;
            }
            const chunk = if (std.mem.indexOf(u8, self.rest, self.separator)) |idx| blk: {
                const part = self.rest[0..idx];
                self.rest = self.rest[idx + self.separator.len ..];
                break :blk part;
            } else blk: {
                self.done = true;
                const part = self.rest;
                self.rest = "";
                break :blk part;
            };
            const trimmed = std.mem.trim(u8, chunk, " \t\r\n");
            if (trimmed.len > 0) return trimmed;
        }
        return null;
    }
};

/// Returns an iterator yielding trimmed, non-empty SQL statements split on `separator`.
pub fn splitStatements(sql: []const u8, separator: []const u8) StatementIterator {
    return .{
        .rest = sql,
        .separator = separator,
    };
}

/// Validates an unquoted PostgreSQL table name (`table` or `schema.table`).
pub fn validateTableName(name: []const u8) error{InvalidTableName}!void {
    if (name.len == 0) return error.InvalidTableName;
    var parts = std.mem.splitScalar(u8, name, '.');
    var count: usize = 0;
    while (parts.next()) |part| {
        count += 1;
        if (count > 2) return error.InvalidTableName;
        if (part.len == 0 or part.len > max_identifier_part_len) return error.InvalidTableName;
        const first = part[0];
        if (!std.ascii.isAlphabetic(first) and first != '_') return error.InvalidTableName;
        for (part[1..]) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '_') return error.InvalidTableName;
        }
    }
}

pub fn validateOptions(options: Options) error{ InvalidTableName, InvalidSeparator, InvalidMaxSqlBytes }!void {
    try validateTableName(options.table_name);
    if (options.separator.len == 0) return error.InvalidSeparator;
    if (options.max_sql_bytes == 0) return error.InvalidMaxSqlBytes;
}

pub fn validateMigrations(
    migrations: []const Migration,
) error{ InvalidMigrationVersion, DuplicateMigrationVersion, UnsortedMigrations, MissingMigrationSource }!void {
    var prev_version: i32 = 0;
    for (migrations) |migration| {
        if (migration.version <= 0) return error.InvalidMigrationVersion;
        if (migration.version == prev_version) return error.DuplicateMigrationVersion;
        if (migration.version < prev_version) return error.UnsortedMigrations;
        if (migration.sql == null and migration.path.len == 0) return error.MissingMigrationSource;
        prev_version = migration.version;
    }
}

pub const ParsedFilename = struct {
    version: i32,
    description_raw: []const u8,
};

/// Parses a `<version>[_<desc>|-<desc>].sql` filename into its positive version and raw description slice.
pub fn parseFilename(filename: []const u8) ?ParsedFilename {
    if (!std.mem.endsWith(u8, filename, ".sql")) return null;
    const stem = filename[0 .. filename.len - 4];
    if (stem.len == 0) return null;

    var digit_end: usize = 0;
    while (digit_end < stem.len and std.ascii.isDigit(stem[digit_end])) : (digit_end += 1) {}
    if (digit_end == 0) return null;

    const version = std.fmt.parseInt(i32, stem[0..digit_end], 10) catch return null;
    if (version <= 0) return null;

    if (digit_end == stem.len) {
        return .{ .version = version, .description_raw = stem };
    }
    const sep = stem[digit_end];
    if (sep != '_' and sep != '-') return null;
    const desc = stem[digit_end + 1 ..];
    if (desc.len == 0) return null;
    return .{ .version = version, .description_raw = desc };
}

pub const OwnedMigrations = struct {
    allocator: std.mem.Allocator,
    items: []Migration,

    pub fn deinit(self: *OwnedMigrations) void {
        for (self.items) |item| {
            self.allocator.free(item.path);
            self.allocator.free(item.description);
        }
        self.allocator.free(self.items);
        self.* = undefined;
    }
};

/// Discovers and sorts `*.sql` migration files in `dir` by ascending numeric version.
/// Non-`.sql` entries and non-file entries are ignored; `.sql` files with invalid names fail.
pub fn loadFromDir(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
) !OwnedMigrations {
    var list: std.ArrayList(Migration) = .empty;
    errdefer {
        for (list.items) |item| {
            allocator.free(item.path);
            allocator.free(item.description);
        }
        list.deinit(allocator);
    }

    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".sql")) continue;

        const parsed = parseFilename(entry.name) orelse return error.InvalidMigrationFilename;
        const path = try allocator.dupe(u8, entry.name);
        errdefer allocator.free(path);

        const desc = try allocator.dupe(u8, parsed.description_raw);
        errdefer allocator.free(desc);
        for (desc) |*ch| {
            if (ch.* == '_' or ch.* == '-') ch.* = ' ';
        }

        try list.append(allocator, .{
            .version = parsed.version,
            .path = path,
            .description = desc,
            .sql = null,
        });
    }

    std.mem.sort(Migration, list.items, {}, struct {
        fn lessThan(_: void, a: Migration, b: Migration) bool {
            return a.version < b.version;
        }
    }.lessThan);

    try validateMigrations(list.items);
    return .{
        .allocator = allocator,
        .items = try list.toOwnedSlice(allocator),
    };
}

pub const SqlBuf = [512]u8;

pub fn formatCreateTable(buf: *SqlBuf, table_name: []const u8) []const u8 {
    return std.fmt.bufPrint(
        buf,
        \\CREATE TABLE IF NOT EXISTS {s} (
        \\    version integer PRIMARY KEY,
        \\    description text NOT NULL,
        \\    applied_at timestamptz NOT NULL DEFAULT clock_timestamp()
        \\)
    ,
        .{table_name},
    ) catch unreachable;
}

pub fn formatLockTable(buf: *SqlBuf, table_name: []const u8) []const u8 {
    return std.fmt.bufPrint(
        buf,
        "LOCK TABLE {s} IN EXCLUSIVE MODE",
        .{table_name},
    ) catch unreachable;
}

pub fn formatSelectVersion(buf: *SqlBuf, table_name: []const u8) []const u8 {
    return std.fmt.bufPrint(
        buf,
        "SELECT version FROM {s} WHERE version = $1",
        .{table_name},
    ) catch unreachable;
}

pub fn formatInsertVersion(buf: *SqlBuf, table_name: []const u8) []const u8 {
    return std.fmt.bufPrint(
        buf,
        \\INSERT INTO {s} (version, description)
        \\VALUES ($1, $2)
    ,
        .{table_name},
    ) catch unreachable;
}

pub fn formatCurrentVersion(buf: *SqlBuf, table_name: []const u8) []const u8 {
    return std.fmt.bufPrint(
        buf,
        "SELECT COALESCE(MAX(version), 0)::integer FROM {s}",
        .{table_name},
    ) catch unreachable;
}

pub fn formatHasVersion(buf: *SqlBuf, table_name: []const u8) []const u8 {
    return std.fmt.bufPrint(
        buf,
        "SELECT 1 FROM {s} WHERE version = $1",
        .{table_name},
    ) catch unreachable;
}

pub const advisory_xact_lock_sql = "SELECT pg_advisory_xact_lock($1::bigint)";
