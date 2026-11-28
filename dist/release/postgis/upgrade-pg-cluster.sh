#!/bin/sh
set -eu
umask 077

# Automated, rollback-safe PostgreSQL major-version logical migration helper.
# Invoked inside the target oscar-postgis container from both oscar-storage.sh
# (Linux) and oscar-storage.ps1 (Windows) so both platforms share identical
# dump, TOC-filtering, restore, VACUUM ANALYZE, and exact row-count parity logic.

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

read_secret() {
    secret_path=$1
    [ -s "$secret_path" ] || fail "Required database secret is missing or empty: $secret_path"
    value=$(head -n 1 "$secret_path" | tr -d '\r\n')
    [ -n "$value" ] || fail "Required database secret is empty: $secret_path"
    printf '%s' "$value"
}

write_table_counts() {
    output_file=$1
    psql --set=ON_ERROR_STOP=1 --quiet --tuples-only --no-align \
        --host=127.0.0.1 --port=5432 --username=oscar_bootstrap --dbname=gis <<'EOSQL' >"$output_file"
CREATE TEMP TABLE _oscar_upgrade_counts (
    table_name text PRIMARY KEY,
    row_count bigint NOT NULL
);
DO $$
DECLARE
    rec record;
    cnt bigint;
BEGIN
    FOR rec IN
        SELECT n.nspname AS sch, c.relname AS rel
        FROM pg_catalog.pg_class c
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        WHERE c.relkind IN ('r', 'm')
          AND n.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast', 'tiger', 'tiger_data', 'topology')
          AND n.nspname NOT LIKE 'pg_temp_%'
          AND n.nspname NOT LIKE 'pg_toast_temp_%'
          AND NOT (n.nspname = 'public' AND c.relname = 'spatial_ref_sys')
        ORDER BY n.nspname, c.relname
    LOOP
        EXECUTE format('SELECT count(*) FROM %I.%I', rec.sch, rec.rel) INTO cnt;
        INSERT INTO _oscar_upgrade_counts(table_name, row_count)
        VALUES (rec.sch || '.' || rec.rel, cnt);
    END LOOP;
END $$;
SELECT table_name || E'\t' || row_count
FROM _oscar_upgrade_counts
ORDER BY table_name;
EOSQL
}

cmd_dump() {
    expected_source_major=${1:?expected source major version is required}
    stage_dir=${2:-/stage}
    target_major=${PG_MAJOR:?PG_MAJOR is required}

    case "$expected_source_major" in ''|*[!0-9]*) fail "Invalid source major version: $expected_source_major" ;; esac
    case "$target_major" in ''|*[!0-9]*) fail "Invalid target major version: $target_major" ;; esac
    [ "$expected_source_major" -lt "$target_major" ] ||
        fail "Source PostgreSQL major ($expected_source_major) must be older than target major ($target_major)."
    [ -d "$stage_dir" ] && [ -w "$stage_dir" ] || fail "Staging directory is not writable: $stage_dir"

    PGPASSWORD=$(read_secret "${POSTGRES_BOOTSTRAP_PASSWORD_FILE:-/run/secrets/postgres_bootstrap_password}")
    export PGPASSWORD

    live_major=$(psql --set=ON_ERROR_STOP=1 --quiet --tuples-only --no-align \
        --host=127.0.0.1 --port=5432 --username=oscar_bootstrap --dbname=gis \
        --command "SELECT (current_setting('server_version_num')::int / 10000);")
    [ "$live_major" = "$expected_source_major" ] ||
        fail "Running source PostgreSQL is major $live_major, expected $expected_source_major."

    printf 'Capturing exact pre-migration table row counts from PostgreSQL %s...\n' "$live_major"
    write_table_counts "$stage_dir/pre-counts.tsv"
    table_count=$(wc -l <"$stage_dir/pre-counts.tsv" | tr -d '[:space:]')
    total_rows=$(awk -F '\t' '{ sum += $2 } END { printf "%.0f", sum + 0 }' "$stage_dir/pre-counts.tsv")

    psql --set=ON_ERROR_STOP=1 --quiet --tuples-only --no-align \
        --host=127.0.0.1 --port=5432 --username=oscar_bootstrap --dbname=gis \
        --command "SELECT rolname FROM pg_catalog.pg_roles WHERE rolname NOT LIKE 'pg_%' AND rolname NOT IN ('oscar_bootstrap', 'oscar_owner', 'oscar_app') ORDER BY rolname;" \
        >"$stage_dir/extra-roles.list"

    printf 'Dumping cluster globals and gis database using PostgreSQL %s pg_dump...\n' "$target_major"
    pg_dumpall --host=127.0.0.1 --port=5432 --username=oscar_bootstrap \
        --globals-only --file="$stage_dir/globals.sql"

    pg_dump --host=127.0.0.1 --port=5432 --username=oscar_bootstrap --dbname=gis \
        --format=custom --compress=1 \
        --exclude-schema=tiger \
        --exclude-schema=tiger_data \
        --exclude-schema=topology \
        --file="$stage_dir/gis.dump"

    [ -s "$stage_dir/gis.dump" ] || fail 'pg_dump produced an empty archive.'

    pg_restore --list "$stage_dir/gis.dump" >"$stage_dir/raw.toc"

    # Strip retired PostGIS 3.7 extensions (postgis_tiger_geocoder, address_standardizer*)
    # and the 7 OSCAR extensions that the target image's init-extensions.sql installs
    # cleanly at the target major version, plus excluded extension schemas.
    awk '
        /^[[:space:]]*;/ { print; next }
        /^[0-9]+;[[:space:]]+[0-9]+[[:space:]]+[0-9]+[[:space:]]+EXTENSION[[:space:]]+-[[:space:]]+(postgis_tiger_geocoder|address_standardizer|address_standardizer_data_us|pg_trgm|btree_gist|btree_gin|fuzzystrmatch|postgis|postgis_topology|pg_stat_statements)([[:space:]]|$)/ { next }
        /^[0-9]+;[[:space:]]+[0-9]+[[:space:]]+[0-9]+[[:space:]]+COMMENT[[:space:]]+-[[:space:]]+EXTENSION[[:space:]]+(postgis_tiger_geocoder|address_standardizer|address_standardizer_data_us|pg_trgm|btree_gist|btree_gin|fuzzystrmatch|postgis|postgis_topology|pg_stat_statements)([[:space:]]|$)/ { next }
        /^[0-9]+;[[:space:]]+[0-9]+[[:space:]]+[0-9]+[[:space:]]+SCHEMA[[:space:]]+-[[:space:]]+(tiger|tiger_data|topology|public)([[:space:]]|$)/ { next }
        { print }
    ' "$stage_dir/raw.toc" >"$stage_dir/filtered.toc"

    has_oscar_schema=0
    if grep -Eq '^[0-9]+;[[:space:]]+[0-9]+[[:space:]]+[0-9]+[[:space:]]+SCHEMA[[:space:]]+-[[:space:]]+oscar([[:space:]]|$)' "$stage_dir/filtered.toc"; then
        has_oscar_schema=1
    fi

    dump_bytes=$(wc -c <"$stage_dir/gis.dump" | tr -d '[:space:]')
    {
        printf 'source_major=%s\n' "$live_major"
        printf 'target_major=%s\n' "$target_major"
        printf 'table_count=%s\n' "$table_count"
        printf 'total_rows=%s\n' "$total_rows"
        printf 'dump_bytes=%s\n' "$dump_bytes"
        printf 'has_oscar_schema=%s\n' "$has_oscar_schema"
        printf 'dumped_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    } >"$stage_dir/dump.meta"

    printf 'Pre-migration dump complete: %s table(s), %s row(s), %s bytes.\n' \
        "$table_count" "$total_rows" "$dump_bytes"
}

cmd_restore() {
    stage_dir=${1:-/stage}
    target_major=${PG_MAJOR:?PG_MAJOR is required}

    for required in gis.dump filtered.toc pre-counts.tsv globals.sql extra-roles.list dump.meta; do
        [ -f "$stage_dir/$required" ] || fail "Missing migration staging file: $stage_dir/$required"
    done
    [ -s "$stage_dir/gis.dump" ] || fail "Staging dump archive is empty: $stage_dir/gis.dump"

    PGPASSWORD=$(read_secret "${POSTGRES_BOOTSTRAP_PASSWORD_FILE:-/run/secrets/postgres_bootstrap_password}")
    export PGPASSWORD

    live_major=$(psql --set=ON_ERROR_STOP=1 --quiet --tuples-only --no-align \
        --host=127.0.0.1 --port=5432 --username=oscar_bootstrap --dbname=gis \
        --command "SELECT (current_setting('server_version_num')::int / 10000);")
    [ "$live_major" = "$target_major" ] ||
        fail "Target PostgreSQL is major $live_major, expected $target_major."

    checksums=$(psql --set=ON_ERROR_STOP=1 --quiet --tuples-only --no-align \
        --host=127.0.0.1 --port=5432 --username=oscar_bootstrap --dbname=gis \
        --command "SHOW data_checksums;")
    [ "$checksums" = "on" ] ||
        fail "Target PostgreSQL cluster does not have data_checksums enabled (got: $checksums)."

    # Restore any extra non-standard roles (e.g., legacy 'postgres' role) without
    # modifying oscar_bootstrap, oscar_owner, or oscar_app credentials.
    if [ -s "$stage_dir/extra-roles.list" ]; then
        while IFS= read -r role_name; do
            [ -n "$role_name" ] || continue
            exists=$(psql --set=ON_ERROR_STOP=1 --quiet --tuples-only --no-align \
                --host=127.0.0.1 --port=5432 --username=oscar_bootstrap --dbname=gis \
                --set=r="$role_name" <<'EOSQL'
SELECT count(*) FROM pg_catalog.pg_roles WHERE rolname = :'r';
EOSQL
            )
            if [ "$exists" = "0" ]; then
                awk -v r="$role_name" '
                    $0 ~ "^CREATE ROLE (\"" r "\"|" r ")([[:space:]]|;|$)" { print; next }
                    $0 ~ "^ALTER ROLE (\"" r "\"|" r ")([[:space:]]|;|$)" { print; next }
                ' "$stage_dir/globals.sql" | psql --set=ON_ERROR_STOP=1 --quiet \
                    --host=127.0.0.1 --port=5432 --username=oscar_bootstrap --dbname=postgres
            fi
        done <"$stage_dir/extra-roles.list"
    fi

    has_oscar_schema=$(awk -F= '$1 == "has_oscar_schema" { print $2; exit }' "$stage_dir/dump.meta")
    if [ "$has_oscar_schema" = "1" ]; then
        psql --set=ON_ERROR_STOP=1 --quiet \
            --host=127.0.0.1 --port=5432 --username=oscar_bootstrap --dbname=gis \
            --command 'DROP SCHEMA IF EXISTS oscar;'
    fi

    printf 'Restoring filtered logical dump into PostgreSQL %s...\n' "$target_major"
    pg_restore --host=127.0.0.1 --port=5432 --username=oscar_bootstrap --dbname=gis \
        --use-list="$stage_dir/filtered.toc" --exit-on-error "$stage_dir/gis.dump"

    # Ensure OSCAR's canonical schema permissions and oscar_app search_path remain intact.
    psql --set=ON_ERROR_STOP=1 --quiet \
        --host=127.0.0.1 --port=5432 --username=oscar_bootstrap --dbname=gis <<'EOSQL'
CREATE SCHEMA IF NOT EXISTS oscar AUTHORIZATION oscar_owner;
GRANT USAGE, CREATE ON SCHEMA oscar TO oscar_app;
REVOKE CONNECT, TEMPORARY ON DATABASE gis FROM PUBLIC;
GRANT CONNECT, TEMPORARY ON DATABASE gis TO oscar_app;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
ALTER ROLE oscar_app IN DATABASE gis SET search_path = oscar, public;
EOSQL

    # Refresh planner statistics with PARALLEL 0 to honor OSCAR's /dev/shm safety invariant.
    printf 'Refreshing planner statistics (VACUUM ANALYZE, PARALLEL 0)...\n'
    psql --set=ON_ERROR_STOP=1 --quiet \
        --host=127.0.0.1 --port=5432 --username=oscar_bootstrap --dbname=gis \
        --command 'VACUUM (ANALYZE, PARALLEL 0);'

    # Verify all 7 required extensions are active and retired postgis_tiger_geocoder is absent.
    for ext in pg_trgm btree_gist btree_gin fuzzystrmatch postgis postgis_topology pg_stat_statements; do
        present=$(psql --set=ON_ERROR_STOP=1 --quiet --tuples-only --no-align \
            --host=127.0.0.1 --port=5432 --username=oscar_bootstrap --dbname=gis \
            --set=e="$ext" <<'EOSQL'
SELECT count(*) FROM pg_catalog.pg_extension WHERE extname = :'e';
EOSQL
        )
        [ "$present" = "1" ] || fail "Required extension missing after PostgreSQL upgrade: $ext"
    done
    tiger_present=$(psql --set=ON_ERROR_STOP=1 --quiet --tuples-only --no-align \
        --host=127.0.0.1 --port=5432 --username=oscar_bootstrap --dbname=gis \
        --command "SELECT count(*) FROM pg_catalog.pg_extension WHERE extname = 'postgis_tiger_geocoder';")
    [ "$tiger_present" = "0" ] || fail 'Retired postgis_tiger_geocoder extension unexpectedly present after upgrade.'

    # Verify 100% exact per-table row-count parity across every migrated table & partition.
    printf 'Verifying exact per-table row-count parity...\n'
    write_table_counts "$stage_dir/post-counts.tsv"
    if ! diff -u "$stage_dir/pre-counts.tsv" "$stage_dir/post-counts.tsv"; then
        fail 'Post-upgrade table/row-count parity verification failed; triggering automatic rollback.'
    fi

    # Verify oscar_app can authenticate with the live deployment secret and resolve search_path.
    app_pw=$(read_secret "${OSCAR_DB_PASSWORD_FILE:-/run/secrets/oscar_db_password}")
    app_check=$(PGPASSWORD="$app_pw" psql --set=ON_ERROR_STOP=1 --quiet --tuples-only --no-align \
        --host=127.0.0.1 --port=5432 --username=oscar_app --dbname=gis \
        --command "SELECT current_user || '|' || current_setting('search_path');")
    case "$app_check" in
        'oscar_app|oscar, public'|'oscar_app|oscar,public') ;;
        *) fail "oscar_app authentication/search_path check failed after upgrade (got: $app_check)." ;;
    esac

    # Flush all restored pages cleanly to disk before the target container stops.
    psql --set=ON_ERROR_STOP=1 --quiet \
        --host=127.0.0.1 --port=5432 --username=oscar_bootstrap --dbname=gis \
        --command 'CHECKPOINT;'

    table_count=$(wc -l <"$stage_dir/post-counts.tsv" | tr -d '[:space:]')
    total_rows=$(awk -F '\t' '{ sum += $2 } END { printf "%.0f", sum + 0 }' "$stage_dir/post-counts.tsv")
    printf 'Verified PostgreSQL %s upgrade parity: %s table(s), %s row(s), data_checksums=on, 7/7 extensions active.\n' \
        "$target_major" "$table_count" "$total_rows"
}

action=${1:-}
[ -n "$action" ] || fail 'Usage: oscar-upgrade-pg-cluster <dump|restore> [args...]'
shift
case "$action" in
    dump) cmd_dump "$@" ;;
    restore) cmd_restore "$@" ;;
    *) fail "Unknown oscar-upgrade-pg-cluster subcommand: $action" ;;
esac
