#!/bin/sh
# Idempotent provisioning of the dedicated `syrus` MySQL user and the
# four databases Syrus's config/database.yml expects (Rails 8 default
# multi-DB layout: primary + Solid Queue + Solid Cache + Action Cable
# each on its own DB).
#
# Runs as init container on the web pod before db:prepare. Reuses the
# RailsApp-managed mysql-password secret value for both the root login
# and the new syrus user — single password matches the rest of this
# repo's plaintext-in-base64 secret pattern; appropriate for a homelab.
#
# The `syrus_production%` GRANT pattern relies on MySQL's wildcard
# matching inside backticks (`\_` keeps the underscore literal so we
# don't grant on unrelated databases like `syrus.production`).
set -e

# Wait for mysqld. kubelet may sequence init containers before the
# mysql Service is reachable; retry until ping succeeds.
until mysqladmin ping -h "$DB_HOST" -uroot -p"$MYSQL_ROOT_PASSWORD" --silent >/dev/null 2>&1; do
  echo "[mysql-init] waiting for $DB_HOST..." >&2
  sleep 2
done

mysql -h "$DB_HOST" -uroot -p"$MYSQL_ROOT_PASSWORD" <<SQL
CREATE USER IF NOT EXISTS 'syrus'@'%' IDENTIFIED BY '$SYRUS_DB_PASSWORD';
ALTER USER 'syrus'@'%' IDENTIFIED BY '$SYRUS_DB_PASSWORD';
CREATE DATABASE IF NOT EXISTS syrus_production CHARACTER SET utf8mb4;
CREATE DATABASE IF NOT EXISTS syrus_production_cache CHARACTER SET utf8mb4;
CREATE DATABASE IF NOT EXISTS syrus_production_queue CHARACTER SET utf8mb4;
CREATE DATABASE IF NOT EXISTS syrus_production_cable CHARACTER SET utf8mb4;
GRANT ALL ON \`syrus\_production%\`.* TO 'syrus'@'%';
-- Read-only access to the slow-query log so the Admin UI can render
-- recent slow queries without needing a second DB connection or root.
-- Requires --log-output=TABLE / --slow-query-log=ON on mysqld (set in
-- apps/production/syrus.multiconf.py). Grant is idempotent.
GRANT SELECT ON mysql.slow_log TO 'syrus'@'%';
-- Read-only diagnostics for lock waits, DDL progress and the processlist
-- across connections (debugging contention and long migrations). PROCESS
-- only reveals what other sessions are running; SELECT on performance_schema
-- and sys reads instrumentation without changing it (sys views run as their
-- definer, so no EXECUTE is needed). Grants are idempotent.
GRANT PROCESS ON *.* TO 'syrus'@'%';
GRANT SELECT ON performance_schema.* TO 'syrus'@'%';
GRANT SELECT ON sys.* TO 'syrus'@'%';
FLUSH PRIVILEGES;
SQL

echo "[mysql-init] syrus user + four databases provisioned"
