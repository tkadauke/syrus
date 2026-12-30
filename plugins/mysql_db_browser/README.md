# DB Browser

DB Browser lets admins register external MySQL and PostgreSQL connections, inspect schemas, browse table contents, and run controlled queries from the Syrus admin UI. Credentials are stored encrypted and connections are explicit per database target.

This plugin is separate from Admin MySQL: Admin MySQL inspects Syrus' own runtime database, while DB Browser is for operator-managed external databases that Syrus may need to inspect.

Agentic DB Browser tools include `mysql_db_browser_list_connections`, which
returns safe metadata only for agentic-enabled MySQL connections in the caller's
credential scope (`id`, `label`, `engine`, `default_database`,
`agentic_access_enabled`, `allow_writes`, and timestamps). Agents should call
it before schema browsing or query execution so they do not have to guess a
`mysql_connection_id`. Query execution remains read-only by default, but safe
diagnostic statements such as `SHOW`, `DESCRIBE`, and `EXPLAIN SELECT ...` are
accepted without enabling writes.

## What It Adds

- Admin UI and API endpoints for MySQL and PostgreSQL connection management.
- Connection URL paste support for `mysql://`, `mysql2://`, `postgres://` and `postgresql://` URLs.
- Schema browsing for databases, tables, and columns.
- Controlled query execution against configured external connections.

## When To Enable

Enable this plugin when Syrus operators need a lightweight database browser for external MySQL and PostgreSQL systems. Keep it disabled when all database access should remain outside Syrus.

## Operational Notes

Treat configured credentials as sensitive production access. New and rotated
secrets are stored through the Credential Store plugin and default to the
creator's user scope. Admins can select repository, team, or instance scope.
Existing credential-backed connections retain instance scope until narrowed;
legacy encrypted connection payloads are admin-only until an admin re-enters
the password in Edit to migrate and scope them.
Use narrowly scoped database users for each connection whenever possible.

## PostgreSQL and server tests

Open saved PostgreSQL profiles in DB Browser for read-only schema browsing
and queries. See [PostgreSQL access](docs/syrus_docs/mysql_db_browser.md#postgresql)
for credential grants and supported operations.

Run `plugins/mysql_db_browser/spec/native-smoke` as an unprivileged user
from the repository root with a prepared Rails test database, MySQL 8,
PostgreSQL server tools and OpenSSL. Set `PG_BIN` to the PostgreSQL binary
directory and `MYSQL_BASE` to the MySQL installation prefix if needed.
The CI script starts disposable loopback servers on ports 33316 and 55439,
creates a temporary certificate, exercises the upgrade and both engines,
and removes its data on exit. Use an isolated test runner because the
disposable MySQL root account has no password.
