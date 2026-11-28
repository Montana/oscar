FROM postgis/postgis:19-3.7@sha256:fb3b0686833282d392a6af200c6c5234ed2d671ef372fa245106ec39b5c95945

ENV PGDATA=/var/lib/postgresql/19/docker
RUN install -d -o postgres -g postgres -m 0700 /var/lib/postgresql/19 /var/lib/postgresql/19/docker

COPY init-extensions.sql /docker-entrypoint-initdb.d/init-extensions.sql

ENV POSTGRES_INITDB_ARGS="--auth-local=trust --auth-host=scram-sha-256 -c max_parallel_workers_per_gather=0 -c max_parallel_workers=0"
