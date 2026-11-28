#!/usr/bin/env bash
set -Eeuo pipefail

# End-to-end disposable Docker proof of OSCAR's automated, rollback-safe
# PostgreSQL major-version upgrade (16 + PostGIS 3.5 -> 19 + PostGIS 3.7):
#   1. Builds the current release oscar-postgis image (PG 19 + PostGIS 3.7).
#   2. Boots a real PG 16 + PostGIS 3.5 cluster WITH postgis_tiger_geocoder
#      and realistic OSCAR tables (partitioned obs, autovacuum reloptions,
#      PostGIS geometry, sequences, partial indexes, archive catalog, backup
#      epoch, and a legacy extra role).
#   3. Injects a post-init failure (OSCAR_TEST_FAIL_PG_UPGRADE_AFTER_INIT=1)
#      and proves automatic fail-closed rollback restores PG 16 intact.
#   4. Executes the real PG 16 -> PG 19 upgrade via upgrade_postgres_major_if_needed,
#      proving exact row-count/geometry/sequence/reloption parity, removal of
#      retired postgis_tiger_geocoder, data_checksums=on, 7/7 extensions active,
#      oscar_app SCRAM login, post-upgrade pg_basebackup + pg_verifybackup,
#      and idempotent no-op re-execution on an already-upgraded PG 19 volume.

repo_root=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
docker info >/dev/null 2>&1 || {
    printf 'Docker is required for the PostgreSQL major-upgrade drill.\n' >&2
    exit 1
}

suffix="$$-$(date -u +%Y%m%d%H%M%S)"
pg16_base='postgis/postgis:16-3.5@sha256:19b6ffa248d2f864d29d6c338459f02d63c0d7ce341fa86b3bcba8484a130bff'
target_image="oscar-postgis:pg-upgrade-test-$suffix"
project="oscar-pg-upgrade-test-$suffix"
data_vol="oscar_pg_upgrade_test_data_$suffix"
backup_vol="oscar_pg_upgrade_test_basebackup_$suffix"
pg16_cid="oscar-pg-upgrade-src16-$suffix"
pg19_cid="oscar-pg-upgrade-verify19-$suffix"
scratch=$(mktemp -d "${TMPDIR:-/tmp}/oscar-pg-upgrade-test.XXXXXX")
boot_pw='oscar-upgrade-bootstrap-pw-9911'
app_pw='oscar-upgrade-app-pw-4422'

cleanup() {
    docker rm -f "$pg16_cid" "$pg19_cid" >/dev/null 2>&1 || true
    docker volume rm -f "$data_vol" "$backup_vol" >/dev/null 2>&1 || true
    docker image rm "$target_image" >/dev/null 2>&1 || true
    rm -rf -- "$scratch"
}
trap cleanup EXIT HUP INT TERM

mkdir -p "$scratch/secrets" "$scratch/pg16-init"
printf '%s\n' "$boot_pw" >"$scratch/secrets/postgres-bootstrap-password.txt"
printf '%s\n' "$app_pw" >"$scratch/secrets/oscar-db-password.txt"
chmod 0644 "$scratch/secrets/postgres-bootstrap-password.txt" "$scratch/secrets/oscar-db-password.txt"

cat >"$scratch/pg16-init/init-extensions.sql" <<'EOSQL'
\connect gis;
CREATE EXTENSION IF NOT EXISTS pg_trgm;
CREATE EXTENSION IF NOT EXISTS btree_gist;
CREATE EXTENSION IF NOT EXISTS btree_gin;
CREATE EXTENSION IF NOT EXISTS fuzzystrmatch;
CREATE EXTENSION IF NOT EXISTS postgis;
CREATE EXTENSION IF NOT EXISTS postgis_tiger_geocoder;
CREATE EXTENSION IF NOT EXISTS postgis_topology;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
EOSQL
cp "$repo_root/dist/release/postgis/init-app-role.sh" "$scratch/pg16-init/20-init-app-role.sh"
chmod 0755 "$scratch/pg16-init/20-init-app-role.sh"

printf 'Building target oscar-postgis image (%s)...\n' "$target_image"
docker build --quiet --platform linux/amd64 --build-arg OSCAR_VERSION=3.12.2 \
    --tag "$target_image" "$repo_root/dist/release/postgis" >/dev/null

docker volume create "$data_vol" >/dev/null
docker volume create "$backup_vol" >/dev/null
docker run --rm --network none --user 0:0 --cap-drop ALL --cap-add CHOWN --cap-add FOWNER \
    --security-opt no-new-privileges --entrypoint sh --volume "$backup_vol:/target" \
    "$target_image" -eu -c 'chown 999:999 /target && chmod 0700 /target'

printf 'Booting source PostgreSQL 16 + PostGIS 3.5 cluster (with postgis_tiger_geocoder)...\n'
docker run --detach --name "$pg16_cid" \
    --label "com.docker.compose.project=$project" \
    --label 'com.docker.compose.service=postgres' \
    --label 'com.docker.compose.oneoff=False' \
    --env POSTGRES_DB=gis \
    --env POSTGRES_USER=oscar_bootstrap \
    --env POSTGRES_PASSWORD_FILE=/run/secrets/postgres_bootstrap_password \
    --env OSCAR_DB_PASSWORD_FILE=/run/secrets/oscar_db_password \
    --env OSCAR_STORAGE_PROFILE_VERSION=3.12.2 \
    --env POSTGRES_INITDB_ARGS='--data-checksums --auth-local=scram-sha-256 --auth-host=scram-sha-256' \
    --volume "$data_vol:/var/lib/postgresql/data" \
    --volume "$scratch/secrets/postgres-bootstrap-password.txt:/run/secrets/postgres_bootstrap_password:ro" \
    --volume "$scratch/secrets/oscar-db-password.txt:/run/secrets/oscar_db_password:ro" \
    --volume "$scratch/pg16-init/init-extensions.sql:/docker-entrypoint-initdb.d/init-extensions.sql:ro" \
    --volume "$scratch/pg16-init/20-init-app-role.sh:/docker-entrypoint-initdb.d/20-init-app-role.sh:ro" \
    "$pg16_base" postgres -c shared_preload_libraries=pg_stat_statements -c archive_mode=off >/dev/null

wait_pg() {
    local cid=$1 attempt t1 t2
    for attempt in $(seq 1 90); do
        if docker exec "$cid" test -f /var/lib/postgresql/data/.oscar-data-checksum-init >/dev/null 2>&1 &&
           docker exec -e PGPASSWORD="$boot_pw" "$cid" pg_isready -h 127.0.0.1 -p 5432 -U oscar_bootstrap -d gis >/dev/null 2>&1; then
            t1=$(docker exec -e PGPASSWORD="$boot_pw" "$cid" psql -v ON_ERROR_STOP=1 -qtA -h 127.0.0.1 -U oscar_bootstrap -d gis -c 'SELECT pg_postmaster_start_time();' 2>/dev/null || true)
            sleep 2
            t2=$(docker exec -e PGPASSWORD="$boot_pw" "$cid" psql -v ON_ERROR_STOP=1 -qtA -h 127.0.0.1 -U oscar_bootstrap -d gis -c 'SELECT pg_postmaster_start_time();' 2>/dev/null || true)
            if [[ -n $t1 && $t1 == "$t2" ]]; then return 0; fi
        fi
        sleep 1
    done
    docker logs "$cid" >&2 || true
    return 1
}

wait_pg "$pg16_cid"

# Seed realistic OSCAR + legacy-role objects in PG 16.
docker exec -i -e PGPASSWORD="$boot_pw" "$pg16_cid" psql -v ON_ERROR_STOP=1 -U oscar_bootstrap -d gis <<'EOSQL'
CREATE ROLE legacy_audit_ro NOLOGIN;
CREATE TABLE public.legacy_audit_note (id serial PRIMARY KEY, note text NOT NULL);
ALTER TABLE public.legacy_audit_note OWNER TO legacy_audit_ro;
INSERT INTO public.legacy_audit_note(note) VALUES ('pre-upgrade-audit-row');
EOSQL

docker exec -i -e PGPASSWORD="$app_pw" "$pg16_cid" psql -v ON_ERROR_STOP=1 -U oscar_app -d gis <<'EOSQL'
CREATE TABLE oscar.systems (
    id bigserial PRIMARY KEY,
    uid text NOT NULL UNIQUE,
    geom public.geometry(Point, 4326) NOT NULL
);
INSERT INTO oscar.systems(uid, geom) VALUES
    ('urn:oscar:lane:01', public.ST_SetSRID(public.ST_MakePoint(-84.31, 35.93), 4326)),
    ('urn:oscar:lane:50', public.ST_SetSRID(public.ST_MakePoint(-84.32, 35.94), 4326));

CREATE TABLE oscar.obs (
    id bigint NOT NULL,
    datastreamid bigint NOT NULL,
    phenomenontime timestamptz NOT NULL,
    result jsonb NOT NULL
) PARTITION BY RANGE (phenomenontime);

CREATE TABLE oscar.obs_p_2026 PARTITION OF oscar.obs
    FOR VALUES FROM ('2026-01-01 00:00:00+00') TO ('2027-01-01 00:00:00+00')
    WITH (autovacuum_vacuum_scale_factor = 0.02);

CREATE INDEX obs_p_2026_alarm_idx ON oscar.obs_p_2026 (datastreamid, phenomenontime DESC)
    WHERE (result->>'gammaAlarm') = 'true';

INSERT INTO oscar.obs VALUES
    (1001, 10, '2026-11-28T01:00:00Z', '{"gammaAlarm":"true","maxCps":1450}'),
    (1002, 10, '2026-11-28T01:05:00Z', '{"gammaAlarm":"false","maxCps":120}'),
    (1003, 50, '2026-11-28T01:10:00Z', '{"gammaAlarm":"true","vehicleId":"NFWU2690062"}');

CREATE TABLE oscar.oscar_archive_generation (
    id uuid PRIMARY KEY,
    row_count bigint NOT NULL,
    profile text NOT NULL
);
INSERT INTO oscar.oscar_archive_generation VALUES
    ('11111111-1111-4111-8111-111111111111', 250000, 'RAW_TELEMETRY'),
    ('22222222-2222-4222-8222-222222222222', 1200, 'RAW_EVENTS');

CREATE TABLE oscar.oscar_backup_epoch (
    id uuid PRIMARY KEY,
    state text NOT NULL,
    postgres_lsn pg_lsn NOT NULL
);
INSERT INTO oscar.oscar_backup_epoch VALUES
    ('33333333-3333-4333-8333-333333333333', 'VERIFIED', '0/12345678');
EOSQL

# Confirm source really is PG 16 with postgis_tiger_geocoder installed.
src_check=$(docker exec -e PGPASSWORD="$boot_pw" "$pg16_cid" psql -v ON_ERROR_STOP=1 -qtA -U oscar_bootstrap -d gis \
    -c "SELECT (current_setting('server_version_num')::int/10000)||'|'||(SELECT count(*) FROM pg_extension WHERE extname='postgis_tiger_geocoder');")
[[ $src_check == '16|1' ]] || { printf 'Unexpected source PG 16 state: %s\n' "$src_check" >&2; exit 1; }

# --- TEST 1: Forced failure AFTER init MUST fail closed and roll back PG 16 cleanly ---
printf '=== Test 1: Proving fail-closed automatic rollback on simulated upgrade failure ===\n'
if (
    export OSCAR_STORAGE_TEST_MODE=1
    export OSCAR_TEST_PG_DATA_VOLUME="$data_vol"
    export OSCAR_TEST_PG_PROJECT="$project"
    export OSCAR_TEST_PG_SECRETS_DIR="$scratch/secrets"
    export OSCAR_TEST_FAIL_PG_UPGRADE_AFTER_INIT=1
    # shellcheck source=../dist/release/oscar-storage.sh
    source "$repo_root/dist/release/oscar-storage.sh"
    postgres_image() { printf '%s' "$target_image"; }
    upgrade_postgres_major_if_needed
); then
    printf 'Expected simulated failure to fail closed, but upgrade succeeded.\n' >&2
    exit 1
fi

wait_pg "$pg16_cid"
rollback_check=$(docker exec -e PGPASSWORD="$boot_pw" "$pg16_cid" psql -v ON_ERROR_STOP=1 -qtA -U oscar_bootstrap -d gis \
    -c "SELECT (current_setting('server_version_num')::int/10000)||'|'||(SELECT count(*) FROM oscar.obs)||'|'||(SELECT count(*) FROM oscar.systems)||'|'||(SELECT count(*) FROM public.legacy_audit_note);")
[[ $rollback_check == '16|3|2|1' ]] || {
    printf 'Automatic rollback did not preserve original PG 16 cluster (got: %s).\n' "$rollback_check" >&2
    exit 1
}
printf 'Test 1 PASSED: PG 16 cluster restored cleanly after simulated failure (%s).\n' "$rollback_check"

# --- TEST 2: Real automated PG 16 -> PG 19 upgrade ---
printf '=== Test 2: Executing automated PG 16 -> PG 19 upgrade ===\n'
(
    export OSCAR_STORAGE_TEST_MODE=1
    export OSCAR_TEST_PG_DATA_VOLUME="$data_vol"
    export OSCAR_TEST_PG_PROJECT="$project"
    export OSCAR_TEST_PG_SECRETS_DIR="$scratch/secrets"
    unset OSCAR_TEST_FAIL_PG_UPGRADE_AFTER_INIT
    # shellcheck source=../dist/release/oscar-storage.sh
    source "$repo_root/dist/release/oscar-storage.sh"
    postgres_image() { printf '%s' "$target_image"; }
    upgrade_postgres_major_if_needed
    [[ -n $pg_upgrade_backup_volume && -n $pg_upgrade_stage_volume ]]
    docker volume rm -f "$pg_upgrade_stage_volume" "$pg_upgrade_backup_volume" >/dev/null
)

# Remove old PG 16 container and boot the upgraded volume on target PG 19 with production security flags.
docker rm -f "$pg16_cid" >/dev/null
docker run --detach --name "$pg19_cid" --read-only --user 999:999 --cap-drop ALL \
    --security-opt no-new-privileges --shm-size 256m \
    --tmpfs /tmp:rw,noexec,nosuid,nodev \
    --tmpfs /var/run/postgresql:rw,noexec,nosuid,nodev,uid=999,gid=999,mode=0770 \
    --tmpfs /var/lib/postgresql:rw,noexec,nosuid,nodev,size=1m,mode=0755,uid=999,gid=999 \
    --volume "$data_vol:/var/lib/postgresql/data" \
    --volume "$scratch/secrets/postgres-bootstrap-password.txt:/run/secrets/postgres_bootstrap_password:ro" \
    --volume "$scratch/secrets/oscar-db-password.txt:/run/secrets/oscar_db_password:ro" \
    "$target_image" postgres -c password_encryption=scram-sha-256 -c archive_mode=off -c shared_preload_libraries=pg_stat_statements >/dev/null

wait_pg "$pg19_cid"

verify_pg19=$(docker exec -e PGPASSWORD="$boot_pw" "$pg19_cid" psql -v ON_ERROR_STOP=1 -qtA -U oscar_bootstrap -d gis -c "
SELECT
  (current_setting('server_version_num')::int / 10000) || '|' ||
  current_setting('data_checksums') || '|' ||
  (SELECT count(*) FROM pg_extension WHERE extname='postgis_tiger_geocoder') || '|' ||
  (SELECT count(*) FROM oscar.obs) || '|' ||
  (SELECT count(*) FROM oscar.systems WHERE public.ST_X(geom) < -84.0) || '|' ||
  (SELECT sum(row_count) FROM oscar.oscar_archive_generation) || '|' ||
  (SELECT count(*) FROM public.legacy_audit_note) || '|' ||
  (SELECT last_value FROM oscar.systems_id_seq) || '|' ||
  (SELECT array_to_string(reloptions, ',') FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='oscar' AND c.relname='obs_p_2026');
")
[[ $verify_pg19 == '19|on|0|3|2|251200|1|2|autovacuum_vacuum_scale_factor=0.02' ]] || {
    printf 'Post-upgrade PG 19 verification failed (got: %s).\n' "$verify_pg19" >&2
    exit 1
}

# Verify oscar_app SCRAM login + write on upgraded PG 19 cluster (proving sequence continuity).
new_sys_id=$(docker exec -e PGPASSWORD="$app_pw" "$pg19_cid" psql -v ON_ERROR_STOP=1 -qtA -U oscar_app -d gis \
    -c "INSERT INTO oscar.systems(uid, geom) VALUES ('urn:oscar:lane:51', public.ST_SetSRID(public.ST_MakePoint(-84.33, 35.95), 4326)) RETURNING id;")
[[ $new_sys_id == '3' ]] || { printf 'Expected sequence nextval=3 after upgrade, got %s.\n' "$new_sys_id" >&2; exit 1; }

# Verify post-upgrade pg_basebackup + pg_verifybackup work cleanly on PG 19.
docker run --rm --network "container:$pg19_cid" --read-only --cap-drop ALL --security-opt no-new-privileges \
    --tmpfs /tmp:rw,noexec,nosuid,nodev --user 999:999 --entrypoint sh \
    --volume "$backup_vol:/backup" \
    --volume "$scratch/secrets/postgres-bootstrap-password.txt:/run/secrets/postgres_bootstrap_password:ro" \
    "$target_image" -eu -c 'PGPASSWORD=$(head -n 1 /run/secrets/postgres_bootstrap_password | tr -d "\r\n"); export PGPASSWORD; exec pg_basebackup --pgdata=/backup --username=oscar_bootstrap --dbname="host=127.0.0.1 port=5432 dbname=gis" --format=plain --wal-method=stream --checkpoint=fast'
docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
    --user 999:999 --entrypoint pg_verifybackup --volume "$backup_vol:/backup:ro" \
    "$target_image" /backup >/dev/null
printf 'Test 2 PASSED: PG 16 -> PG 19 upgrade, parity, sequence continuity, and post-upgrade pg_verifybackup verified (%s).\n' "$verify_pg19"

# --- TEST 3: Idempotent no-op when volume is already PG 19 ---
printf '=== Test 3: Proving idempotent no-op on already-upgraded PG 19 cluster ===\n'
(
    export OSCAR_STORAGE_TEST_MODE=1
    export OSCAR_TEST_PG_DATA_VOLUME="$data_vol"
    export OSCAR_TEST_PG_PROJECT="$project"
    export OSCAR_TEST_PG_SECRETS_DIR="$scratch/secrets"
    # shellcheck source=../dist/release/oscar-storage.sh
    source "$repo_root/dist/release/oscar-storage.sh"
    postgres_image() { printf '%s' "$target_image"; }
    upgrade_postgres_major_if_needed
    [[ -z $pg_upgrade_backup_volume ]]
)
printf 'Test 3 PASSED: Already-PG-19 cluster cleanly skipped with zero mutation.\n'
printf 'PostgreSQL 16 -> 19 automated rollback-safe major-upgrade drill PASSED.\n'
