//! Zero-dependency, comptime-generic PostgreSQL SQL migration runner.
const std = @import("std");
const sql_mod = @import("sql.zig");

pub const default_table_name = sql_mod.default_table_name;
pub const default_separator = sql_mod.default_separator;
pub const default_max_sql_bytes = sql_mod.default_max_sql_bytes;

pub const Migration = sql_mod.Migration;
pub const Options = sql_mod.Options;
pub const Result = sql_mod.Result;
pub const StatementIterator = sql_mod.StatementIterator;
pub const ParsedFilename = sql_mod.ParsedFilename;
pub const OwnedMigrations = sql_mod.OwnedMigrations;

pub const splitStatements = sql_mod.splitStatements;
pub const parseFilename = sql_mod.parseFilename;
pub const loadFromDir = sql_mod.loadFromDir;
pub const validateTableName = sql_mod.validateTableName;
pub const validateOptions = sql_mod.validateOptions;
pub const validateMigrations = sql_mod.validateMigrations;

/// Generic PostgreSQL migration runner parameterized over any duck-typed Pool.
///
/// Expected Pool methods:
///   - `acquire(*Pool) !ConnHandle` (returning `*Conn` or `Conn`)
///   - `exec(*Pool, []const u8, anytype) !...`
///   - `row(*Pool, []const u8, anytype) !?Row`
///
/// Expected Conn methods:
///   - `begin`, `commit`, `rollback`, `exec`, `row`, `release`
///
/// Expected Row methods:
///   - `get(self, comptime T: type, index: usize) !T` (or `T`)
///   - `deinit(*Row) !void` (or `void`)
pub fn Runner(comptime Pool: type) type {
    comptime assertPoolInterface(Pool);

    return struct {
        const Self = @This();

        pool: *Pool,
        options: Options = .{},

        pub fn init(pool: *Pool, options: Options) Self {
            return .{ .pool = pool, .options = options };
        }

        /// Ensures the migration history table exists.
        pub fn ensureTable(self: Self) !void {
            try validateOptions(self.options);
            var create_buf: sql_mod.SqlBuf = undefined;
            const create_sql = sql_mod.formatCreateTable(&create_buf, self.options.table_name);

            if (self.options.advisory_lock_id) |lock_id| {
                var conn = try self.pool.acquire();
                defer conn.release();
                try conn.begin();
                var committed = false;
                defer if (!committed) rollbackQuietly(&conn);

                _ = try conn.exec(sql_mod.advisory_xact_lock_sql, .{lock_id});
                _ = try conn.exec(create_sql, .{});
                try conn.commit();
                committed = true;
            } else {
                _ = try self.pool.exec(create_sql, .{});
            }
        }

        /// Returns the highest applied migration version, or `0` if none are recorded.
        pub fn currentVersion(self: Self) !i32 {
            try validateOptions(self.options);
            var buf: sql_mod.SqlBuf = undefined;
            const query = sql_mod.formatCurrentVersion(&buf, self.options.table_name);
            var existing = (try self.pool.row(query, .{})) orelse return 0;
            defer deinitRow(&existing);
            return try readColumn(&existing, i32, 0);
        }

        /// Returns whether `version` is recorded in the migration history table.
        pub fn hasVersion(self: Self, version: i32) !bool {
            try validateOptions(self.options);
            if (version <= 0) return error.InvalidMigrationVersion;
            var buf: sql_mod.SqlBuf = undefined;
            const query = sql_mod.formatHasVersion(&buf, self.options.table_name);
            var existing = (try self.pool.row(query, .{version})) orelse return false;
            defer deinitRow(&existing);
            return true;
        }

        /// Idempotently applies `migrations`, resolving any file-backed `path` relative to CWD.
        pub fn apply(
            self: Self,
            allocator: std.mem.Allocator,
            io: std.Io,
            migrations: []const Migration,
        ) !Result {
            return self.applyWithBaseDir(allocator, io, std.Io.Dir.cwd(), migrations);
        }

        /// Idempotently applies `migrations`, resolving any file-backed `path` relative to `base_dir`.
        pub fn applyWithBaseDir(
            self: Self,
            allocator: std.mem.Allocator,
            io: std.Io,
            base_dir: std.Io.Dir,
            migrations: []const Migration,
        ) !Result {
            try validateOptions(self.options);
            try validateMigrations(migrations);
            try self.ensureTable();

            var applied: usize = 0;
            for (migrations) |migration| {
                if (try self.applyOne(allocator, io, base_dir, migration)) {
                    applied += 1;
                }
            }
            const current = if (migrations.len > 0)
                migrations[migrations.len - 1].version
            else
                try self.currentVersion();
            return .{ .applied = applied, .current = current };
        }

        /// Idempotently applies migrations whose SQL is embedded in `Migration.sql` without filesystem I/O.
        pub fn applyEmbedded(
            self: Self,
            migrations: []const Migration,
        ) !Result {
            try validateOptions(self.options);
            try validateMigrations(migrations);
            for (migrations) |migration| {
                if (migration.sql == null) return error.MissingEmbeddedSql;
            }
            try self.ensureTable();

            var applied: usize = 0;
            for (migrations) |migration| {
                if (try self.applyOne(null, null, null, migration)) {
                    applied += 1;
                }
            }
            const current = if (migrations.len > 0)
                migrations[migrations.len - 1].version
            else
                try self.currentVersion();
            return .{ .applied = applied, .current = current };
        }

        /// Discovers `*.sql` migrations in `dir`, sorts by numeric version, and applies them idempotently.
        pub fn applyFromDir(
            self: Self,
            allocator: std.mem.Allocator,
            io: std.Io,
            dir: std.Io.Dir,
        ) !Result {
            var discovered = try loadFromDir(allocator, io, dir);
            defer discovered.deinit();
            return self.applyWithBaseDir(allocator, io, dir, discovered.items);
        }

        /// Opens `dir_path` (relative to CWD or absolute) and runs `applyFromDir`.
        pub fn applyFromDirPath(
            self: Self,
            allocator: std.mem.Allocator,
            io: std.Io,
            dir_path: []const u8,
        ) !Result {
            var dir = if (std.fs.path.isAbsolute(dir_path))
                try std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true })
            else
                try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
            defer dir.close(io);
            return self.applyFromDir(allocator, io, dir);
        }

        fn applyOne(
            self: Self,
            allocator: ?std.mem.Allocator,
            io: ?std.Io,
            base_dir: ?std.Io.Dir,
            migration: Migration,
        ) !bool {
            var conn = try self.pool.acquire();
            defer conn.release();
            try conn.begin();
            var committed = false;
            defer if (!committed) rollbackQuietly(&conn);

            if (self.options.advisory_lock_id) |lock_id| {
                _ = try conn.exec(sql_mod.advisory_xact_lock_sql, .{lock_id});
            }

            // Serialize migration checks and inserts across concurrently starting instances.
            var lock_buf: sql_mod.SqlBuf = undefined;
            _ = try conn.exec(sql_mod.formatLockTable(&lock_buf, self.options.table_name), .{});

            var already_applied = false;
            {
                var select_buf: sql_mod.SqlBuf = undefined;
                var existing = try conn.row(
                    sql_mod.formatSelectVersion(&select_buf, self.options.table_name),
                    .{migration.version},
                );
                if (existing) |*row| {
                    defer deinitRow(row);
                    already_applied = true;
                }
            }
            if (already_applied) {
                try conn.commit();
                committed = true;
                return false;
            }

            var owned_sql: ?[]u8 = null;
            defer if (owned_sql) |buf| allocator.?.free(buf);

            const contents: []const u8 = if (migration.sql) |inline_sql| blk: {
                if (inline_sql.len > self.options.max_sql_bytes) return error.SqlTooLarge;
                break :blk inline_sql;
            } else blk: {
                const gpa = allocator orelse return error.MissingEmbeddedSql;
                const runtime_io = io orelse return error.MissingEmbeddedSql;
                const dir = base_dir orelse std.Io.Dir.cwd();
                const loaded = try dir.readFileAlloc(
                    runtime_io,
                    migration.path,
                    gpa,
                    .limited(self.options.max_sql_bytes),
                );
                owned_sql = loaded;
                break :blk loaded;
            };

            var statements = splitStatements(contents, self.options.separator);
            while (statements.next()) |statement| {
                _ = try conn.exec(statement, .{});
            }

            var insert_buf: sql_mod.SqlBuf = undefined;
            _ = try conn.exec(
                sql_mod.formatInsertVersion(&insert_buf, self.options.table_name),
                .{ migration.version, migration.description },
            );
            try conn.commit();
            committed = true;
            return true;
        }
    };
}

pub fn runner(pool: anytype, options: Options) Runner(PoolChild(@TypeOf(pool))) {
    return Runner(PoolChild(@TypeOf(pool))).init(pool, options);
}

pub fn ensureTable(pool: anytype, options: Options) !void {
    return runner(pool, options).ensureTable();
}

pub fn currentVersion(pool: anytype, options: Options) !i32 {
    return runner(pool, options).currentVersion();
}

pub fn hasVersion(pool: anytype, version: i32, options: Options) !bool {
    return runner(pool, options).hasVersion(version);
}

pub fn apply(
    allocator: std.mem.Allocator,
    io: std.Io,
    pool: anytype,
    migrations: []const Migration,
    options: Options,
) !Result {
    return runner(pool, options).apply(allocator, io, migrations);
}

pub fn applyWithBaseDir(
    allocator: std.mem.Allocator,
    io: std.Io,
    pool: anytype,
    base_dir: std.Io.Dir,
    migrations: []const Migration,
    options: Options,
) !Result {
    return runner(pool, options).applyWithBaseDir(allocator, io, base_dir, migrations);
}

pub fn applyEmbedded(
    pool: anytype,
    migrations: []const Migration,
    options: Options,
) !Result {
    return runner(pool, options).applyEmbedded(migrations);
}

pub fn applyFromDir(
    allocator: std.mem.Allocator,
    io: std.Io,
    pool: anytype,
    dir: std.Io.Dir,
    options: Options,
) !Result {
    return runner(pool, options).applyFromDir(allocator, io, dir);
}

pub fn applyFromDirPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    pool: anytype,
    dir_path: []const u8,
    options: Options,
) !Result {
    return runner(pool, options).applyFromDirPath(allocator, io, dir_path);
}

fn PoolChild(comptime Ptr: type) type {
    return switch (@typeInfo(Ptr)) {
        .pointer => |info| if (info.size == .one) info.child else @compileError("expected *Pool pointer"),
        else => @compileError("expected *Pool pointer, found " ++ @typeName(Ptr)),
    };
}

fn assertPoolInterface(comptime Pool: type) void {
    switch (@typeInfo(Pool)) {
        .pointer => @compileError("Runner expects Pool type, not pointer; pass Pool instead of " ++ @typeName(Pool)),
        .@"struct", .@"union", .@"enum", .@"opaque" => {},
        else => @compileError("Runner expects a container Pool type, found " ++ @typeName(Pool)),
    }
    if (!@hasDecl(Pool, "acquire")) @compileError(@typeName(Pool) ++ " must declare pub fn acquire");
    if (!@hasDecl(Pool, "exec")) @compileError(@typeName(Pool) ++ " must declare pub fn exec");
    if (!@hasDecl(Pool, "row")) @compileError(@typeName(Pool) ++ " must declare pub fn row");

    const acquire_info = @typeInfo(@TypeOf(Pool.acquire)).@"fn";
    if (acquire_info.return_type) |ret_type| {
        const payload = switch (@typeInfo(ret_type)) {
            .error_union => |eu| eu.payload,
            else => ret_type,
        };
        const Conn = switch (@typeInfo(payload)) {
            .pointer => |ptr| ptr.child,
            else => payload,
        };
        if (!@hasDecl(Conn, "begin")) @compileError(@typeName(Conn) ++ " must declare pub fn begin");
        if (!@hasDecl(Conn, "commit")) @compileError(@typeName(Conn) ++ " must declare pub fn commit");
        if (!@hasDecl(Conn, "rollback")) @compileError(@typeName(Conn) ++ " must declare pub fn rollback");
        if (!@hasDecl(Conn, "exec")) @compileError(@typeName(Conn) ++ " must declare pub fn exec");
        if (!@hasDecl(Conn, "row")) @compileError(@typeName(Conn) ++ " must declare pub fn row");
        if (!@hasDecl(Conn, "release")) @compileError(@typeName(Conn) ++ " must declare pub fn release");
    }
}

fn deinitRow(row: anytype) void {
    const RowType = switch (@typeInfo(@TypeOf(row))) {
        .pointer => |ptr| ptr.child,
        else => @TypeOf(row),
    };
    const ret = @typeInfo(@TypeOf(RowType.deinit)).@"fn".return_type.?;
    if (comptime @typeInfo(ret) == .error_union) {
        row.deinit() catch {};
    } else {
        row.deinit();
    }
}

fn rollbackQuietly(conn_ptr: anytype) void {
    const HandleType = @TypeOf(conn_ptr.*);
    const ConnType = switch (@typeInfo(HandleType)) {
        .pointer => |ptr| ptr.child,
        else => HandleType,
    };
    const ret = @typeInfo(@TypeOf(ConnType.rollback)).@"fn".return_type.?;
    if (comptime @typeInfo(ret) == .error_union) {
        conn_ptr.*.rollback() catch {};
    } else {
        conn_ptr.*.rollback();
    }
}

fn readColumn(row: anytype, comptime T: type, index: usize) !T {
    const val = row.get(T, index);
    if (comptime @typeInfo(@TypeOf(val)) == .error_union) {
        return try val;
    } else {
        return val;
    }
}

test {
    std.testing.refAllDecls(@This());
}
