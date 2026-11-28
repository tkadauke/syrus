#!/bin/bash
# Nightly rotation of mysql.slow_log to bound its growth.
#
# The mysql.slow_log CSV table has no automatic retention — every row
# a mysqld with `slow_query_log=ON` writes just appends. At Syrus's
# rate of ~10k slow queries per day (measured 2026-08-20 first hours
# after enabling logging), the table doubles every ~10 days if left
# alone.
#
# MySQL 8 disallows INSERT/UPDATE/DELETE on log tables, so a plain
# `DELETE FROM mysql.slow_log WHERE start_time < …` won't work. The
# canonical documented rotation is: turn slow_query_log OFF, TRUNCATE,
# turn it back ON. That's what this script does. Retention is roughly
# "since the last time this ran" — i.e. ~24h with the daily cron.
# Syrus's Admin UI only ever renders the most-recent rows, so a rolling
# 24h window is enough. If we later want multi-day history a small
# rename-based buffer can be layered on top; keeping it simple for now.
#
# Guarded by a threshold so we don't churn the table on days when it's
# barely grown (e.g. a period where nothing crossed long_query_time).
#
# Required env: MYSQL_HOST, MYSQL_ROOT_PASSWORD, ROTATE_THRESHOLD_ROWS.
set -euo pipefail

MYSQL() {
    mysql -h "$MYSQL_HOST" -uroot -p"$MYSQL_ROOT_PASSWORD" -N "$@"
}

COUNT=$(MYSQL -e "SELECT COUNT(*) FROM mysql.slow_log")
echo "mysql.slow_log currently holds $COUNT rows"

if [ "$COUNT" -lt "$ROTATE_THRESHOLD_ROWS" ]; then
    echo "Below rotate threshold ($ROTATE_THRESHOLD_ROWS); skipping."
    exit 0
fi

echo "Rotating (disable logging, TRUNCATE, re-enable)..."
MYSQL <<SQL
SET GLOBAL slow_query_log = 'OFF';
TRUNCATE mysql.slow_log;
SET GLOBAL slow_query_log = 'ON';
SQL

AFTER=$(MYSQL -e "SELECT COUNT(*) FROM mysql.slow_log")
STATE=$(MYSQL -e "SELECT @@global.slow_query_log")
echo "Rotation complete: rows=$AFTER, slow_query_log=$STATE"

if [ "$STATE" != "1" ]; then
    echo "ERROR: slow_query_log did not come back ON after rotation" >&2
    exit 1
fi
