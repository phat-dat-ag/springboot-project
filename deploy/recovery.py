"""Create paired logical database backups and verify restores in staging."""
import os
import subprocess
from uuid import uuid4

from release import ROOT, write

PG_QUERY = 'exec psql -XqAt -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "${1:-$POSTGRES_DB}" -c "$2"'
MY_QUERY = 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysql -N -B -u root "${1:-$MYSQL_DATABASE}" -e "$2"'
HISTORY = "SELECT version FROM flyway_schema_history WHERE success ORDER BY installed_rank DESC LIMIT 1"


def execute(compose, env, service, command, *args, **kwargs):
    return subprocess.run(
        [*compose, "exec", "-T", service, "sh", "-ec", command, "sh", *args],
        check=True, cwd=ROOT, env=env, **kwargs,
    )


def query(compose, env, engine, db, sql):
    command = PG_QUERY if engine == "postgres" else MY_QUERY
    return execute(compose, env, engine, command, db, sql, stdout=subprocess.PIPE, text=True).stdout.strip()


def schema_versions(compose, env):
    return {engine: query(compose, env, engine, "", HISTORY) for engine in ("postgres", "mysql")}


def backup(compose, env, destination):
    destination.mkdir(mode=0o700, parents=True)
    commands = {
        "postgres.dump": ("postgres", 'exec pg_dump -Fc -U "$POSTGRES_USER" -d "$POSTGRES_DB"'),
        "mysql.sql": ("mysql", 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysqldump -u root --single-transaction '
                      '--no-tablespaces --set-gtid-purged=OFF --column-statistics=0 "$MYSQL_DATABASE"'),
    }
    for name, (engine, command) in commands.items():
        fd = os.open(destination / name, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        with os.fdopen(fd, "wb") as stream:
            execute(compose, env, engine, command, stdout=stream)
        if (destination / name).stat().st_size == 0:
            raise SystemExit(f"Empty backup: {name}")
    print("PASS paired logical backups")


def rehearse(compose, env, destination, meta):
    backup(compose, env, destination)
    target = "restore_" + uuid4().hex[:12]
    execute(compose, env, "postgres", 'exec createdb -U "$POSTGRES_USER" "$1"', target)
    query(compose, env, "mysql", "", "CREATE DATABASE " + target)
    with (destination / "postgres.dump").open("rb") as stream:
        execute(compose, env, "postgres",
                'exec pg_restore --exit-on-error -U "$POSTGRES_USER" -d "$1"', target, stdin=stream)
    with (destination / "mysql.sql").open("rb") as stream:
        execute(compose, env, "mysql", 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysql -u root "$1"',
                target, stdin=stream)
    tables = {"postgres": ("patients", "outpatient_visits"), "mysql": ("users", "refresh_tokens")}
    result = {}
    for engine, engine_tables in tables.items():
        restored = query(compose, env, engine, target, HISTORY)
        if restored != meta["migrations"][engine]["latest"]:
            raise SystemExit(f"Restored Flyway version differs: {engine}")
        for table in engine_tables:
            sql = f"SELECT COUNT(*) FROM {table}"
            if query(compose, env, engine, target, sql) != query(compose, env, engine, "", sql):
                raise SystemExit(f"Restored row count differs: {table}")
        result[engine] = {"migration": restored, "rowCountsMatch": list(engine_tables)}
    write(destination / "restore-result.json", result)
    print("PASS restored migration history and fixture counts in two new staging databases")
