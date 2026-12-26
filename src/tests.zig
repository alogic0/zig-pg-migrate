const std = @import("std");
const pg_migrate = @import("pg_migrate");

const RecordedMigration = struct {
    version: i32,
    description: []u8,
};

/// In-memory transactional mock Pool/Conn/Row matching `zg-clean-leads`'s postgres adapter
/// (`acquire() !*Conn`, `exec() !?i64`, `row() !?Row`, `Row.deinit() !void`).
const MockPool = struct {
    allocator: std.mem.Allocator,
    table_created: bool = false,
    expected_table: []const u8 = pg_migrate.default_table_name,
    advisory_locks_seen: std.ArrayList(i64) = .empty,
    table_locks_seen: usize = 0,
    committed_versions: std.ArrayList(RecordedMigration) = .empty,
    committed_statements: std.ArrayList([]u8) = .empty,
    tx_commits: usize = 0,
    tx_rollbacks: usize = 0,
    open_conns: usize = 0,
    fail_on_statement_contains: ?[]const u8 = null,
    fail_on_insert_version: ?i32 = null,

    fn init(allocator: std.mem.Allocator) MockPool {
        return .{ .allocator = allocator };
    }

    fn deinit(self: *MockPool) void {
        self.advisory_locks_seen.deinit(self.allocator);
        for (self.committed_versions.items) |item| self.allocator.free(item.description);
        self.committed_versions.deinit(self.allocator);
        for (self.committed_statements.items) |stmt| self.allocator.free(stmt);
        self.committed_statements.deinit(self.allocator);
    }

    pub fn acquire(self: *MockPool) !*MockConn {
        const conn = try self.allocator.create(MockConn);
        conn.* = .{ .pool = self };
        self.open_conns += 1;
        return conn;
    }

    pub fn exec(self: *MockPool, sql: []const u8, args: anytype) !?i64 {
        const conn = try self.acquire();
        defer conn.release();
        return conn.exec(sql, args);
    }

    pub fn row(self: *MockPool, sql: []const u8, args: anytype) !?MockRow {
        const conn = try self.acquire();
        defer conn.release();
        return conn.row(sql, args);
    }

    fn hasCommittedVersion(self: *const MockPool, version: i32) bool {
        for (self.committed_versions.items) |item| {
            if (item.version == version) return true;
        }
        return false;
    }

    fn maxCommittedVersion(self: *const MockPool) i32 {
        var highest: i32 = 0;
        for (self.committed_versions.items) |item| {
            if (item.version > highest) highest = item.version;
        }
        return highest;
    }
};

const MockConn = struct {
    pool: *MockPool,
    in_tx: bool = false,
    pending_table_created: bool = false,
    pending_versions: std.ArrayList(RecordedMigration) = .empty,
    pending_statements: std.ArrayList([]u8) = .empty,

    pub fn release(self: *MockConn) void {
        self.clearPending();
        self.pending_versions.deinit(self.pool.allocator);
        self.pending_statements.deinit(self.pool.allocator);
        self.pool.open_conns -= 1;
        self.pool.allocator.destroy(self);
    }

    pub fn begin(self: *MockConn) !void {
        if (self.in_tx) return error.TransactionAlreadyOpen;
        self.in_tx = true;
    }

    pub fn commit(self: *MockConn) !void {
        if (!self.in_tx) return error.NoTransaction;
        if (self.pending_table_created) {
            self.pool.table_created = true;
            self.pending_table_created = false;
        }
        for (self.pending_versions.items) |item| {
            try self.pool.committed_versions.append(self.pool.allocator, item);
        }
        self.pending_versions.clearRetainingCapacity();
        for (self.pending_statements.items) |stmt| {
            try self.pool.committed_statements.append(self.pool.allocator, stmt);
        }
        self.pending_statements.clearRetainingCapacity();
        self.in_tx = false;
        self.pool.tx_commits += 1;
    }

    pub fn rollback(self: *MockConn) !void {
        if (!self.in_tx) return error.NoTransaction;
        self.clearPending();
        self.in_tx = false;
        self.pool.tx_rollbacks += 1;
    }

    pub fn exec(self: *MockConn, sql: []const u8, args: anytype) !?i64 {
        const pool = self.pool;

        if (std.mem.startsWith(u8, sql, "SELECT pg_advisory_xact_lock(")) {
            if (!self.in_tx) return error.LockRequiresTransaction;
            const args_info = @typeInfo(@TypeOf(args)).@"struct";
            if (comptime args_info.field_names.len == 1 and @FieldType(@TypeOf(args), "0") == i64) {
                const lock_id: i64 = @field(args, "0");
                try pool.advisory_locks_seen.append(pool.allocator, lock_id);
                return 1;
            }
            return error.UnexpectedArgTypes;
        }

        if (std.mem.startsWith(u8, sql, "CREATE TABLE IF NOT EXISTS ")) {
            if (std.mem.indexOf(u8, sql, pool.expected_table) == null) return error.UnexpectedTableName;
            if (self.in_tx) {
                self.pending_table_created = true;
            } else {
                pool.table_created = true;
            }
            return null;
        }

        if (std.mem.startsWith(u8, sql, "LOCK TABLE ")) {
            if (!self.in_tx) return error.LockRequiresTransaction;
            if (!pool.table_created and !self.pending_table_created) return error.UndefinedTable;
            if (std.mem.indexOf(u8, sql, pool.expected_table) == null) return error.UnexpectedTableName;
            pool.table_locks_seen += 1;
            return null;
        }

        if (std.mem.startsWith(u8, sql, "INSERT INTO ")) {
            if (std.mem.indexOf(u8, sql, pool.expected_table) != null) {
                const args_info = @typeInfo(@TypeOf(args)).@"struct";
                if (comptime args_info.field_names.len == 2 and @FieldType(@TypeOf(args), "0") == i32) {
                    const version: i32 = @field(args, "0");
                    const description: []const u8 = @field(args, "1");
                    if (pool.fail_on_insert_version) |target| {
                        if (target == version) return error.InjectedInsertFailure;
                    }
                    const dup_desc = try pool.allocator.dupe(u8, description);
                    if (self.in_tx) {
                        try self.pending_versions.append(pool.allocator, .{
                            .version = version,
                            .description = dup_desc,
                        });
                    } else {
                        try pool.committed_versions.append(pool.allocator, .{
                            .version = version,
                            .description = dup_desc,
                        });
                    }
                    return 1;
                }
                return error.UnexpectedArgTypes;
            }
        }

        if (pool.fail_on_statement_contains) |needle| {
            if (std.mem.indexOf(u8, sql, needle) != null) {
                return error.InjectedSqlFailure;
            }
        }

        const dup_stmt = try pool.allocator.dupe(u8, sql);
        if (self.in_tx) {
            try self.pending_statements.append(pool.allocator, dup_stmt);
        } else {
            try pool.committed_statements.append(pool.allocator, dup_stmt);
        }
        return 1;
    }

    pub fn row(self: *MockConn, sql: []const u8, args: anytype) !?MockRow {
        const pool = self.pool;
        if (!pool.table_created and !self.pending_table_created) return error.UndefinedTable;
        if (std.mem.indexOf(u8, sql, pool.expected_table) == null) return error.UnexpectedTableName;

        if (std.mem.startsWith(u8, sql, "SELECT COALESCE(MAX(version), 0)::integer FROM ")) {
            return .{ .int_val = pool.maxCommittedVersion() };
        }

        if (std.mem.startsWith(u8, sql, "SELECT version FROM ") or
            std.mem.startsWith(u8, sql, "SELECT 1 FROM "))
        {
            const args_info = @typeInfo(@TypeOf(args)).@"struct";
            if (comptime args_info.field_names.len == 1 and @FieldType(@TypeOf(args), "0") == i32) {
                const version: i32 = @field(args, "0");
                if (pool.hasCommittedVersion(version)) {
                    return .{ .int_val = version };
                }
                for (self.pending_versions.items) |item| {
                    if (item.version == version) return .{ .int_val = version };
                }
                return null;
            }
            return error.UnexpectedArgTypes;
        }

        return error.UnexpectedQuery;
    }

    fn clearPending(self: *MockConn) void {
        self.pending_table_created = false;
        for (self.pending_versions.items) |item| self.pool.allocator.free(item.description);
        self.pending_versions.clearRetainingCapacity();
        for (self.pending_statements.items) |stmt| self.pool.allocator.free(stmt);
        self.pending_statements.clearRetainingCapacity();
    }
};

const MockRow = struct {
    int_val: i32,
    deinited: bool = false,

    pub fn get(self: MockRow, comptime T: type, index: usize) !T {
        if (index != 0) return error.ColumnOutOfBounds;
        if (T == i32) return self.int_val;
        @compileError("unsupported column type in MockRow");
    }

    pub fn deinit(self: *MockRow) !void {
        self.deinited = true;
    }
};

/// Value-handle Conn + non-error-union Row.deinit()/Conn.rollback() adapter to verify duck typing.
const ValueConnPool = struct {
    highest: i32 = 0,
    commits: usize = 0,

    pub const ValueRow = struct {
        value: i32,
        pub fn get(self: ValueRow, comptime T: type, index: usize) T {
            std.debug.assert(index == 0 and T == i32);
            return self.value;
        }
        pub fn deinit(self: *ValueRow) void {
            self.* = undefined;
        }
    };

    pub const ValueConn = struct {
        pool: *ValueConnPool,
        pub fn begin(_: *ValueConn) !void {}
        pub fn commit(self: *ValueConn) !void {
            self.pool.commits += 1;
        }
        pub fn rollback(_: *ValueConn) void {}
        pub fn release(_: *ValueConn) void {}
        pub fn exec(self: *ValueConn, sql: []const u8, args: anytype) !void {
            if (std.mem.startsWith(u8, sql, "INSERT INTO ")) {
                const args_info = @typeInfo(@TypeOf(args)).@"struct";
                if (comptime args_info.field_names.len == 2 and @FieldType(@TypeOf(args), "0") == i32) {
                    const version: i32 = @field(args, "0");
                    if (version > self.pool.highest) self.pool.highest = version;
                }
            }
        }
        pub fn row(self: *ValueConn, sql: []const u8, args: anytype) !?ValueRow {
            if (std.mem.startsWith(u8, sql, "SELECT COALESCE(MAX(version), 0)")) {
                return .{ .value = self.pool.highest };
            }
            const args_info = @typeInfo(@TypeOf(args)).@"struct";
            if (comptime args_info.field_names.len == 1 and @FieldType(@TypeOf(args), "0") == i32) {
                const version: i32 = @field(args, "0");
                return if (version <= self.pool.highest) .{ .value = version } else null;
            }
            return null;
        }
    };

    pub fn acquire(self: *ValueConnPool) !ValueConn {
        return .{ .pool = self };
    }

    pub fn exec(self: *ValueConnPool, sql: []const u8, args: anytype) !void {
        var conn = try self.acquire();
        defer conn.release();
        return conn.exec(sql, args);
    }

    pub fn row(self: *ValueConnPool, sql: []const u8, args: anytype) !?ValueRow {
        var conn = try self.acquire();
        defer conn.release();
        return conn.row(sql, args);
    }
};

test "splitStatements splits, trims, and omits empty chunks" {
    const sql =
        \\
        \\  CREATE TABLE a (id int);  
        \\-- migrate:split
        \\   
        \\-- migrate:split
        \\ALTER TABLE a ADD COLUMN name text;
        \\-- migrate:split
        \\
    ;
    var it = pg_migrate.splitStatements(sql, pg_migrate.default_separator);
    try std.testing.expectEqualStrings("CREATE TABLE a (id int);", it.next().?);
    try std.testing.expectEqualStrings("ALTER TABLE a ADD COLUMN name text;", it.next().?);
    try std.testing.expectEqual(@as(?[]const u8, null), it.next());

    var custom = pg_migrate.splitStatements("SELECT 1; --GO-- SELECT 2;", "--GO--");
    try std.testing.expectEqualStrings("SELECT 1;", custom.next().?);
    try std.testing.expectEqualStrings("SELECT 2;", custom.next().?);
    try std.testing.expectEqual(@as(?[]const u8, null), custom.next());

    var empty = pg_migrate.splitStatements("  \n\t\r\n  ", pg_migrate.default_separator);
    try std.testing.expectEqual(@as(?[]const u8, null), empty.next());

    var single = pg_migrate.splitStatements("  SELECT 42; ", "");
    try std.testing.expectEqualStrings("SELECT 42;", single.next().?);
    try std.testing.expectEqual(@as(?[]const u8, null), single.next());
}

test "table name, options, migration catalog, and filename validation" {
    try pg_migrate.validateTableName("schema_migrations");
    try pg_migrate.validateTableName("queue_schema_migrations");
    try pg_migrate.validateTableName("public.schema_migrations");
    try pg_migrate.validateTableName("_internal.m_01");

    try std.testing.expectError(error.InvalidTableName, pg_migrate.validateTableName(""));
    try std.testing.expectError(error.InvalidTableName, pg_migrate.validateTableName("1bad"));
    try std.testing.expectError(error.InvalidTableName, pg_migrate.validateTableName("a; DROP TABLE x"));
    try std.testing.expectError(error.InvalidTableName, pg_migrate.validateTableName("a.b.c"));
    try std.testing.expectError(error.InvalidTableName, pg_migrate.validateTableName(".leading"));
    try std.testing.expectError(error.InvalidTableName, pg_migrate.validateTableName("trailing."));
    try std.testing.expectError(error.InvalidTableName, pg_migrate.validateTableName("a\"b"));
    const too_long_ident: [64]u8 = @splat('a');
    try std.testing.expectError(error.InvalidTableName, pg_migrate.validateTableName(&too_long_ident));

    try std.testing.expectError(error.InvalidSeparator, pg_migrate.validateOptions(.{ .separator = "" }));
    try std.testing.expectError(error.InvalidMaxSqlBytes, pg_migrate.validateOptions(.{ .max_sql_bytes = 0 }));

    try std.testing.expectError(
        error.InvalidMigrationVersion,
        pg_migrate.validateMigrations(&.{.{ .version = 0, .sql = "SELECT 1" }}),
    );
    try std.testing.expectError(
        error.DuplicateMigrationVersion,
        pg_migrate.validateMigrations(&.{
            .{ .version = 1, .sql = "SELECT 1" },
            .{ .version = 1, .sql = "SELECT 2" },
        }),
    );
    try std.testing.expectError(
        error.UnsortedMigrations,
        pg_migrate.validateMigrations(&.{
            .{ .version = 2, .sql = "SELECT 2" },
            .{ .version = 1, .sql = "SELECT 1" },
        }),
    );
    try std.testing.expectError(
        error.MissingMigrationSource,
        pg_migrate.validateMigrations(&.{.{ .version = 1, .description = "missing" }}),
    );

    const parsed1 = pg_migrate.parseFilename("0001_durable_work_queue.sql").?;
    try std.testing.expectEqual(@as(i32, 1), parsed1.version);
    try std.testing.expectEqualStrings("durable_work_queue", parsed1.description_raw);

    const parsed2 = pg_migrate.parseFilename("12-add-users.sql").?;
    try std.testing.expectEqual(@as(i32, 12), parsed2.version);
    try std.testing.expectEqualStrings("add-users", parsed2.description_raw);

    const parsed3 = pg_migrate.parseFilename("0003.sql").?;
    try std.testing.expectEqual(@as(i32, 3), parsed3.version);
    try std.testing.expectEqualStrings("0003", parsed3.description_raw);

    try std.testing.expectEqual(@as(?pg_migrate.ParsedFilename, null), pg_migrate.parseFilename("0000_zero.sql"));
    try std.testing.expectEqual(@as(?pg_migrate.ParsedFilename, null), pg_migrate.parseFilename("README.md"));
    try std.testing.expectEqual(@as(?pg_migrate.ParsedFilename, null), pg_migrate.parseFilename("bad_name.sql"));
    try std.testing.expectEqual(@as(?pg_migrate.ParsedFilename, null), pg_migrate.parseFilename("0001_.sql"));
}

test "ordered embedded apply, idempotent re-run, and version checks" {
    var pool = MockPool.init(std.testing.allocator);
    defer pool.deinit();

    const migrations = [_]pg_migrate.Migration{
        .{
            .version = 1,
            .description = "create jobs",
            .sql = "CREATE TABLE jobs (id int);\n-- migrate:split\nCREATE INDEX jobs_idx ON jobs (id);",
        },
        .{
            .version = 2,
            .description = "add status",
            .sql = "ALTER TABLE jobs ADD COLUMN status text;",
        },
    };

    const first = try pg_migrate.applyEmbedded(&pool, &migrations, .{});
    try std.testing.expectEqual(@as(usize, 2), first.applied);
    try std.testing.expectEqual(@as(i32, 2), first.current);
    try std.testing.expect(pool.table_created);
    try std.testing.expectEqual(@as(usize, 0), pool.open_conns);
    try std.testing.expectEqual(@as(usize, 2), pool.table_locks_seen);
    try std.testing.expectEqual(@as(usize, 2), pool.tx_commits);
    try std.testing.expectEqual(@as(usize, 0), pool.tx_rollbacks);
    try std.testing.expectEqual(@as(usize, 3), pool.committed_statements.items.len);
    try std.testing.expectEqualStrings("CREATE TABLE jobs (id int);", pool.committed_statements.items[0]);
    try std.testing.expectEqualStrings("CREATE INDEX jobs_idx ON jobs (id);", pool.committed_statements.items[1]);
    try std.testing.expectEqualStrings("ALTER TABLE jobs ADD COLUMN status text;", pool.committed_statements.items[2]);

    try std.testing.expectEqual(@as(i32, 2), try pg_migrate.currentVersion(&pool, .{}));
    try std.testing.expect(try pg_migrate.hasVersion(&pool, 1, .{}));
    try std.testing.expect(try pg_migrate.hasVersion(&pool, 2, .{}));
    try std.testing.expect(!try pg_migrate.hasVersion(&pool, 3, .{}));

    // Re-running is idempotent and skips already-applied versions.
    const second = try pg_migrate.applyEmbedded(&pool, &migrations, .{});
    try std.testing.expectEqual(@as(usize, 0), second.applied);
    try std.testing.expectEqual(@as(i32, 2), second.current);
    try std.testing.expectEqual(@as(usize, 3), pool.committed_statements.items.len);

    // Extending the catalog applies only new versions.
    const extended = [_]pg_migrate.Migration{
        migrations[0],
        migrations[1],
        .{
            .version = 3,
            .description = "add timestamps",
            .sql = "ALTER TABLE jobs ADD COLUMN created_at timestamptz;",
        },
    };
    const third = try pg_migrate.applyEmbedded(&pool, &extended, .{});
    try std.testing.expectEqual(@as(usize, 1), third.applied);
    try std.testing.expectEqual(@as(i32, 3), third.current);
    try std.testing.expectEqual(@as(i32, 3), try pg_migrate.currentVersion(&pool, .{}));
    try std.testing.expectEqual(@as(usize, 4), pool.committed_statements.items.len);
}

test "statement failure rolls back failing migration while keeping prior commits" {
    var pool = MockPool.init(std.testing.allocator);
    defer pool.deinit();
    pool.fail_on_statement_contains = "BROKEN_DDL";

    const migrations = [_]pg_migrate.Migration{
        .{
            .version = 1,
            .description = "ok migration",
            .sql = "CREATE TABLE ok_table (id int);",
        },
        .{
            .version = 2,
            .description = "failing migration",
            .sql = "CREATE TABLE partial_table (id int);\n-- migrate:split\nBROKEN_DDL;",
        },
    };

    try std.testing.expectError(
        error.InjectedSqlFailure,
        pg_migrate.applyEmbedded(&pool, &migrations, .{}),
    );
    try std.testing.expectEqual(@as(usize, 0), pool.open_conns);
    try std.testing.expectEqual(@as(usize, 1), pool.tx_commits);
    try std.testing.expectEqual(@as(usize, 1), pool.tx_rollbacks);
    try std.testing.expectEqual(@as(i32, 1), try pg_migrate.currentVersion(&pool, .{}));
    try std.testing.expect(try pg_migrate.hasVersion(&pool, 1, .{}));
    try std.testing.expect(!try pg_migrate.hasVersion(&pool, 2, .{}));
    // First statement of migration 2 must have been rolled back.
    try std.testing.expectEqual(@as(usize, 1), pool.committed_statements.items.len);
    try std.testing.expectEqualStrings("CREATE TABLE ok_table (id int);", pool.committed_statements.items[0]);

    // Clearing the fault and re-running applies only migration 2.
    pool.fail_on_statement_contains = null;
    const recovered = try pg_migrate.applyEmbedded(&pool, &migrations, .{});
    try std.testing.expectEqual(@as(usize, 1), recovered.applied);
    try std.testing.expectEqual(@as(i32, 2), recovered.current);
    try std.testing.expectEqual(@as(usize, 3), pool.committed_statements.items.len);
}

test "advisory lock and custom schema-qualified table name" {
    var pool = MockPool.init(std.testing.allocator);
    defer pool.deinit();
    pool.expected_table = "app.queue_schema_migrations";

    const opts: pg_migrate.Options = .{
        .table_name = "app.queue_schema_migrations",
        .advisory_lock_id = 918_273_645,
    };
    const runner = pg_migrate.Runner(MockPool).init(&pool, opts);

    const empty = try runner.applyEmbedded(&.{});
    try std.testing.expectEqual(@as(usize, 0), empty.applied);
    try std.testing.expectEqual(@as(i32, 0), empty.current);
    // One advisory lock from ensureTable.
    try std.testing.expectEqual(@as(usize, 1), pool.advisory_locks_seen.items.len);
    try std.testing.expectEqual(@as(i64, 918_273_645), pool.advisory_locks_seen.items[0]);

    const res = try runner.applyEmbedded(&.{
        .{ .version = 1, .description = "init", .sql = "SELECT 1;" },
    });
    try std.testing.expectEqual(@as(usize, 1), res.applied);
    try std.testing.expectEqual(@as(i32, 1), res.current);
    // One more from ensureTable + one from applyOne.
    try std.testing.expectEqual(@as(usize, 3), pool.advisory_locks_seen.items.len);
    try std.testing.expectEqual(@as(i32, 1), try runner.currentVersion());
}

test "applyFromDir discovers, sorts numerically, ignores non-sql, and enforces limits" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "0010_add_index.sql",
        .data = "CREATE INDEX idx ON items (id);",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "0002_create_items.sql",
        .data = "CREATE TABLE items (id int);\n-- migrate:split\nALTER TABLE items ADD COLUMN body text;",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "README.md",
        .data = "ignored non-sql file",
    });

    var pool = MockPool.init(std.testing.allocator);
    defer pool.deinit();

    const result = try pg_migrate.applyFromDir(std.testing.allocator, io, &pool, tmp.dir, .{});
    try std.testing.expectEqual(@as(usize, 2), result.applied);
    try std.testing.expectEqual(@as(i32, 10), result.current);
    try std.testing.expectEqual(@as(usize, 3), pool.committed_statements.items.len);
    try std.testing.expectEqualStrings("CREATE TABLE items (id int);", pool.committed_statements.items[0]);
    try std.testing.expectEqualStrings("ALTER TABLE items ADD COLUMN body text;", pool.committed_statements.items[1]);
    try std.testing.expectEqualStrings("CREATE INDEX idx ON items (id);", pool.committed_statements.items[2]);
    try std.testing.expectEqualStrings("create items", pool.committed_versions.items[0].description);
    try std.testing.expectEqualStrings("add index", pool.committed_versions.items[1].description);

    // Second run skips files completely without error even if max_sql_bytes is tiny.
    const rerun = try pg_migrate.applyFromDir(std.testing.allocator, io, &pool, tmp.dir, .{
        .max_sql_bytes = 4,
    });
    try std.testing.expectEqual(@as(usize, 0), rerun.applied);
    try std.testing.expectEqual(@as(i32, 10), rerun.current);

    // New migration exceeding max_sql_bytes fails and rolls back.
    try tmp.dir.writeFile(io, .{
        .sub_path = "0011_too_big.sql",
        .data = "SELECT 'this statement is longer than ten bytes';",
    });
    try std.testing.expectError(
        error.StreamTooLong,
        pg_migrate.applyFromDir(std.testing.allocator, io, &pool, tmp.dir, .{
            .max_sql_bytes = 10,
        }),
    );
    try std.testing.expectEqual(@as(i32, 10), try pg_migrate.currentVersion(&pool, .{}));
    try std.testing.expectEqual(@as(usize, 0), pool.open_conns);
}

test "applyFromDir rejects duplicate numeric versions" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "0001_first.sql", .data = "SELECT 1;" });
    try tmp.dir.writeFile(io, .{ .sub_path = "1_duplicate.sql", .data = "SELECT 2;" });

    var pool = MockPool.init(std.testing.allocator);
    defer pool.deinit();

    try std.testing.expectError(
        error.DuplicateMigrationVersion,
        pg_migrate.applyFromDir(std.testing.allocator, io, &pool, tmp.dir, .{}),
    );
}

test "applyWithBaseDir, applyFromDirPath, and embedded size/source guards" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "0001_from_file.sql",
        .data = "CREATE TABLE from_file (id int);",
    });

    var pool = MockPool.init(std.testing.allocator);
    defer pool.deinit();

    // applyEmbedded rejects migrations without inline SQL.
    try std.testing.expectError(
        error.MissingEmbeddedSql,
        pg_migrate.applyEmbedded(&pool, &.{
            .{ .version = 1, .path = "0001_from_file.sql", .description = "file only" },
        }, .{}),
    );
    // Inline SQL exceeding max_sql_bytes fails before execution and rolls back.
    try std.testing.expectError(
        error.SqlTooLarge,
        pg_migrate.applyEmbedded(&pool, &.{
            .{ .version = 1, .description = "too big", .sql = "SELECT '0123456789abcdef';" },
        }, .{ .max_sql_bytes = 8 }),
    );
    try std.testing.expectEqual(@as(usize, 0), pool.open_conns);

    // applyWithBaseDir mixes file-backed and inline migrations.
    const mixed = [_]pg_migrate.Migration{
        .{ .version = 1, .path = "0001_from_file.sql", .description = "from file" },
        .{ .version = 2, .description = "inline", .sql = "ALTER TABLE from_file ADD COLUMN tag text;" },
    };
    const res = try pg_migrate.applyWithBaseDir(std.testing.allocator, io, &pool, tmp.dir, &mixed, .{});
    try std.testing.expectEqual(@as(usize, 2), res.applied);
    try std.testing.expectEqual(@as(i32, 2), res.current);

    // applyFromDirPath opens a relative path under .zig-cache/tmp/<sub_path>.
    var rel_buf: [128]u8 = undefined;
    const rel_path = try std.fmt.bufPrint(&rel_buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    var pool2 = MockPool.init(std.testing.allocator);
    defer pool2.deinit();
    const res2 = try pg_migrate.applyFromDirPath(std.testing.allocator, io, &pool2, rel_path, .{});
    try std.testing.expectEqual(@as(usize, 1), res2.applied);
    try std.testing.expectEqual(@as(i32, 1), res2.current);
}

test "duck typing works with value Conn and non-error Row.deinit adapters" {
    var pool: ValueConnPool = .{};
    const res = try pg_migrate.applyEmbedded(&pool, &.{
        .{ .version = 1, .description = "one", .sql = "SELECT 1;" },
        .{ .version = 2, .description = "two", .sql = "SELECT 2;" },
    }, .{});
    try std.testing.expectEqual(@as(usize, 2), res.applied);
    try std.testing.expectEqual(@as(i32, 2), res.current);
    try std.testing.expectEqual(@as(i32, 2), try pg_migrate.currentVersion(&pool, .{}));
    try std.testing.expect(try pg_migrate.hasVersion(&pool, 2, .{}));
}
