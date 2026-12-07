#!/bin/bash
set -euo pipefail

CONF="/etc/zabbix/zabbix_proxy.conf"

if [[ ! -r "$CONF" ]]; then
    echo "Error: Cannot read config file $CONF" >&2
    exit 1
fi

DB=$(grep "^[[:space:]]*DBName=" "$CONF" | tail -n 1 | cut -d'=' -f2- | sed 's/[[:space:]]*$//')


if [[ -z "$DB" ]]; then
    echo "Error: DBName not set in $CONF" >&2
    exit 1
fi

check_sqlite3(){
    echo "=== Zabbix Proxy SQLite database ==="
    echo "DB: $DB"
    echo

    sudo -u zabbix sqlite3 -header -column "$DB" "
    SELECT
        printf('%.2f GB', page_count*page_size/1024.0/1024/1024) AS 'File size',
        printf('%.2f GB', freelist_count*page_size/1024.0/1024/1024) AS 'Free inside',
        printf('%.2f GB', (page_count-freelist_count)*page_size/1024.0/1024/1024) AS 'Used'
    FROM pragma_page_count(), pragma_page_size(), pragma_freelist_count();
    "
}

check_mysql(){
    echo "=== Zabbix Proxy MySQL/MariaDB database ==="
    echo "DB: $DB"
    echo

    mysql -D "$DB" -t -e "
    SELECT
        CONCAT(ROUND(SUM(data_length + index_length + data_free) / 1024 / 1024 / 1024, 2), ' GB') AS 'File size',
        CONCAT(ROUND(SUM(data_free) / 1024 / 1024 / 1024, 2), ' GB') AS 'Free inside',
        CONCAT(ROUND(SUM(data_length + index_length) / 1024 / 1024 / 1024, 2), ' GB') AS 'Used'
    FROM information_schema.TABLES
    WHERE table_schema = '$DB';
    "
}

check_postgresql(){
    echo "=== Zabbix Proxy PostgreSQL buffer (proxy_history) ==="
    echo "DB: $DB"
    echo

    sudo -u postgres psql -d "$DB" -c "
    CREATE EXTENSION IF NOT EXISTS pgstattuple;

    WITH stats AS (
    SELECT
        pg_total_relation_size('proxy_history') AS total_bytes,
        (pgstattuple('proxy_history')).free_space + (pgstattuple('proxy_history')).dead_tuple_len AS free_bytes
    )
    SELECT
        ROUND(total_bytes / 1024.0 / 1024 / 1024, 2) || ' GB' AS \"File size\",
        ROUND(free_bytes / 1024.0 / 1024 / 1024, 2) || ' GB' AS \"Free inside\",
        ROUND((total_bytes - free_bytes) / 1024.0 / 1024 / 1024, 2) || ' GB' AS \"Used\"
    FROM stats;
    "
}

DB_ENGINE=$(zabbix_proxy -V 2>/dev/null | grep -iE 'SQLite3|MySQL|PostgreSQL' | head -n 1 || true)

if echo "$DB_ENGINE" | grep -qi "SQLite3" || [[ -f "$DB" ]]; then
    check_sqlite3
elif echo "$DB_ENGINE" | grep -qi "MySQL"; then
    check_mysql
elif echo "$DB_ENGINE" | grep -qi "PostgreSQL"; then
    check_postgresql
else
    echo "Error: Could not detect database engine (zabbix_proxy -V output: '$DB_ENGINE')" >&2
    exit 1
fi
