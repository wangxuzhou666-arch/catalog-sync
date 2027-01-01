#!/usr/bin/env bash
# Only fresh, network-isolated containers. Never accept a DSN, data directory or container ID.
set -euo pipefail
[[ ${PG16_IMAGE:-} =~ ^postgres:16@sha256:[0-9a-f]{64}$ ]] || { echo "Invalid Postgres 16 pin" >&2; exit 2; }
[[ ${PG19_IMAGE:-} =~ ^postgres:19@sha256:[0-9a-f]{64}$ ]] || { echo "Invalid Postgres 19 pin" >&2; exit 2; }

old=
new=
cleanup() {
    if [[ -n $new ]]; then docker stop "$new" >/dev/null; fi
    if [[ -n $old ]]; then docker stop "$old" >/dev/null; fi
}
trap cleanup EXIT

start() {
    docker run --rm -d --network none --env POSTGRES_HOST_AUTH_METHOD=trust \
        --env POSTGRES_DB=catalog --env PGDATA=/var/lib/postgresql/data "$1"
}

query() {
    docker exec -i "$1" psql -XqAt -v ON_ERROR_STOP=1 -U "$2" -d "${3:-catalog}"
}

prepare() {
    local id=$1 version=$2
    for _ in {1..60}; do
        if docker exec "$id" pg_isready -q -h 127.0.0.1 -U postgres -d catalog; then break; fi
        sleep 1
    done
    local actual
    actual=$(query "$id" postgres <<<"SELECT current_setting('server_version_num')::int / 10000")
    [[ $actual == "$version" ]] || { echo "Unexpected database version" >&2; exit 1; }
    query "$id" postgres <<<"CREATE ROLE catalog_sync LOGIN"
}

# Compare every synthetic value, including NULLs and the composite key, in a stable order.
rows() {
    query "$1" catalog_sync <<'SQL'
SET TIME ZONE 'UTC';
COPY (SELECT * FROM catalog.materials ORDER BY source, source_id) TO STDOUT WITH CSV;
SQL
}

freeze() {
    query "$1" postgres postgres <<<"ALTER DATABASE catalog SET default_transaction_read_only = on"
    local mode
    mode=$(query "$1" catalog_sync <<<"SHOW transaction_read_only")
    [[ $mode == on ]] || { echo "Writes are still enabled" >&2; exit 1; }
}

write_change() {
    query "$1" catalog_sync <<'SQL'
INSERT INTO catalog.materials (source, source_id, weight_gsm)
VALUES ('demo', '1', 999), ('demo', '4', 150)
ON CONFLICT (source, source_id) DO UPDATE SET weight_gsm = excluded.weight_gsm;
SQL
}

old=$(start "$PG16_IMAGE")
new=$(start "$PG19_IMAGE")
prepare "$old" 16
prepare "$new" 19
query "$old" postgres <<<"CREATE SCHEMA catalog AUTHORIZATION catalog_sync"
query "$old" catalog_sync <<'SQL'
CREATE TABLE catalog.materials (
    source text, source_id text, weight_gsm bigint, attributes jsonb,
    observed_at timestamptz, PRIMARY KEY (source, source_id)
);
INSERT INTO catalog.materials VALUES
    ('demo', '1', 120, '{"tags":["blue","bleu"]}', '2020-01-02 03:04:05+02'),
    ('demo', '2', NULL, '[]', NULL),
    ('other', '1', 250, NULL, '2020-01-01 00:00:00Z');
SQL
freeze "$old"
baseline=$(rows "$old")
[[ $(wc -l <<<"$baseline") == 3 ]] || { echo "Missing fixture rows" >&2; exit 1; }
docker exec "$old" pg_dump -U postgres -d catalog --schema=catalog --format=custom |
    docker exec -i "$new" pg_restore -U postgres -d catalog --exit-on-error --single-transaction
restored=$(rows "$new")
[[ $baseline == "$restored" ]] || { echo "Restored data differs" >&2; exit 1; }
echo "16 -> 19: all three rows match as the application role"

# A blind switch back would lose accepted changes. Only the known synthetic input is replayed.
write_change "$new"
freeze "$new"
target=$(rows "$new")
original=$(rows "$old")
[[ $original == "$baseline" && $original != "$target" ]] || { echo "Expected stale rollback to be rejected" >&2; exit 1; }
[[ $(wc -l <<<"$target") == 4 && $target == *"demo,1,999,"* ]] || { echo "Change did not persist" >&2; exit 1; }
echo "Rejected stale rollback after an update and an insert"
query "$old" postgres postgres <<<"ALTER DATABASE catalog RESET default_transaction_read_only"
write_change "$old"
recovered=$(rows "$old")
[[ $recovered == "$target" ]] || { echo "Rollback mismatch" >&2; exit 1; }
write_change "$old"
retried=$(rows "$old")
[[ $retried == "$target" ]] || { echo "Retry mismatch" >&2; exit 1; }
echo "Rollback to 16: replay and retry match all four rows on 19"
