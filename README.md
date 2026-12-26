# zig-pg-migrate

Zero-dependency, comptime-generic PostgreSQL SQL migration runner for Zig 0.17.1.

`zig-pg-migrate` uses only the Zig standard library and parameterizes over any
PostgreSQL pool/connection type at comptime, so it works with `zig-postgres`
adapters and application database wrappers without introducing driver dependency
conflicts.

## Pool and connection contract

`Runner(Pool)` expects `Pool` to provide:

- `acquire(*Pool) !ConnHandle` (where `ConnHandle` is `*Conn` or `Conn`)
- `exec(*Pool, sql: []const u8, args: anytype) !...`
- `row(*Pool, sql: []const u8, args: anytype) !?Row`

and `Conn` to provide:

- `begin`, `commit`, `rollback`, `exec`, `row`, `release`

and `Row` to provide:

- `get(self, comptime T: type, index: usize) !T` (or `T`)
- `deinit(*Row) !void` (or `void`)

## Usage

```zig
const pg_migrate = @import("pg_migrate");

const migrations = [_]pg_migrate.Migration{
    .{
        .version = 1,
        .path = "migrations/0001_init.sql",
        .description = "initial schema",
    },
    .{
        .version = 2,
        .description = "embedded step",
        .sql = "ALTER TABLE items ADD COLUMN active boolean NOT NULL DEFAULT true;",
    },
};

const result = try pg_migrate.apply(allocator, io, pool, &migrations, .{
    .table_name = "schema_migrations",
    .separator = "-- migrate:split",
    .advisory_lock_id = 42,
});
```

Or discover and apply `<version>_<description>.sql` files directly from a directory:

```zig
const result = try pg_migrate.applyFromDirPath(allocator, io, pool, "migrations", .{});
const current = try pg_migrate.currentVersion(pool, .{});
const ready = try pg_migrate.hasVersion(pool, result.current, .{});
```

## Features

- Explicit multi-statement splitting (`splitStatements` on `-- migrate:split` by default).
- One PostgreSQL transaction per migration with table lock (`LOCK TABLE ... IN EXCLUSIVE MODE`) and optional transaction-scoped advisory lock (`pg_advisory_xact_lock`).
- Idempotent re-runs that skip already-recorded versions before reading SQL files.
- Strict identifier validation for `Options.table_name` (`table` or `schema.table`).
- Supports embedded SQL (`Migration.sql`), file-backed paths (`Migration.path`), or automatic directory discovery (`loadFromDir`, `applyFromDir`, `applyFromDirPath`).

## Validation

```sh
zig fmt --check build.zig build.zig.zon src
zig build test -j2
zig build test -Doptimize=ReleaseSafe -j2
```

License: MIT.
