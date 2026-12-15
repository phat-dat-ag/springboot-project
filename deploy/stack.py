"""Run a verified image set through staging or an operator-approved deployment."""
import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import subprocess
from urllib.parse import urlsplit
from urllib.request import Request, urlopen

from release import CONTEXTS, DIGEST, ROOT, migrations, output, provenance, run, write

CORE = {*CONTEXTS, "postgres", "mysql", "clinical-database-init", "flyway-postgres", "flyway-mysql"}
APPS = tuple(CONTEXTS)
JOBS = ("clinical-database-init", "flyway-postgres", "flyway-mysql")
PRODUCTION_PROJECT = "hospital-production"


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def staging_env(folder):
    folder.mkdir(parents=True, exist_ok=True)
    env_file = folder / "stack.env"
    if env_file.exists():
        return env_file
    keys = folder / "keys"
    keys.mkdir(mode=0o700, exist_ok=True)
    openssl = shutil.which("openssl") or "C:/Program Files/Git/mingw64/bin/openssl.exe"
    for owner, versions in (("userservice", ("v1", "v2")), ("learningservice", ("v1",))):
        for version in versions:
            private = keys / f"{owner}-private-{version}.pem"
            public = keys / f"{owner}-public-{version}.pem"
            run(openssl, "genpkey", "-quiet", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", str(private))
            run(openssl, "pkey", "-in", str(private), "-pubout", "-out", str(public))
            # Hospital runs as UID 10001. The synthetic keys are protected by the
            # enclosing directory on the host and individually mounted in Docker.
            private.chmod(0o644)
    (folder / "user.env").write_text(
        "APP_SECURITY_SIGNING_KEYS_0_KID=user-rsa-v1\n"
        "APP_SECURITY_SIGNING_KEYS_0_PRIVATEKEYPATH=/run/keys/jwt/userservice-private-v1.pem\n"
        "APP_SECURITY_SIGNING_KEYS_0_ACTIVE=true\n", encoding="utf-8",
    )
    for name in ("hospital", "jwks"):
        shutil.copyfile(ROOT / f".env.{name}-api.example", folder / f"{name}.env")
    values = {
        "MYSQL_DATABASE": "acceptance_user", "MYSQL_USER": "acceptance_user",
        "MYSQL_PASSWORD": secrets.token_hex(24), "MYSQL_ROOT_PASSWORD": secrets.token_hex(24),
        "POSTGRES_DB": "acceptance_hospital", "POSTGRES_USER": "acceptance_hospital",
        "POSTGRES_PASSWORD": secrets.token_hex(24), "JWT_ISSUER": "hospital-release-staging",
        "JWT_ACCESS_TOKEN_TTL_SECONDS": "3600", "DEPLOYMENT_ENVIRONMENT": "staging",
        "GRAFANA_ADMIN_USER": "unused", "GRAFANA_ADMIN_PASSWORD": secrets.token_hex(24),
        "USER_SIGNING_KEYS_DIR": keys.as_posix(), "JWKS_KEYS_DIR": keys.as_posix(),
        "HOSPITAL_SIGNING_KEYS_DIR": keys.as_posix(), "RELEASE_WEB_PORT": "13737",
        "WEB_ORIGIN": "http://127.0.0.1:13737",
    }
    for name in ("user", "hospital", "jwks"):
        values[f"{name.upper()}_API_ENV_FILE"] = (folder / f"{name}.env").as_posix()
    with env_file.open("x", encoding="utf-8") as stream:
        stream.write("".join(f"{key}='{value}'\n" for key, value in values.items()))
    env_file.chmod(0o600)
    return env_file


def compose_config(command, env):
    return json.loads(subprocess.check_output(command + ["config", "--format", "json"], env=env, cwd=ROOT))


def validate(config, meta, prod, registry=False):
    services = config["services"]
    if not CORE.issubset(services):
        raise SystemExit("Compose is missing a required service")
    for name, svc in services.items():
        if name not in CORE:
            if prod and "development-observability" not in svc.get("profiles", []):
                raise SystemExit(f"Unexpected production service: {name}")
            if not prod:
                continue
        ports = svc.get("ports", [])
        if prod and name != "hospital-web" and ports:
            raise SystemExit(f"Unexpected published port: {name}")
        if name == "hospital-web" and (
            len(ports) != 1 or ports[0].get("host_ip") != "127.0.0.1" or ports[0]["target"] != 3000
        ):
            raise SystemExit("Web must have exactly one loopback ingress")
        if name not in CORE:
            continue
        allowed = {
            "mysql": {"/var/lib/mysql"},
            "postgres": {"/var/lib/postgresql/data"},
            "clinical-database-init": {"/init/ensure_clinical_database.sql"},
            "flyway-mysql": {"/flyway/sql"}, "flyway-postgres": {"/flyway/sql"},
            "hospital-user-api": {"/app/data/logs", "/run/keys/jwt/userservice-private-v1.pem",
                                  "/run/keys/jwt/userservice-private-v2.pem"},
            "hospital-api": {"/app/data/logs", "/run/keys/learning/learningservice-private-v1.pem"},
            "hospital-jwks-api": {"/app/data/logs", "/run/keys/jwt/userservice-public-v1.pem",
                                  "/run/keys/jwt/userservice-public-v2.pem",
                                  "/run/keys/learning/learningservice-public-v1.pem"},
        }.get(name, set())
        volumes = svc.get("volumes", [])
        if {volume["target"] for volume in volumes} != allowed or any(
            volume["type"] == "bind" and not volume.get("read_only") for volume in volumes
        ):
            raise SystemExit(f"Unexpected volume configuration: {name}")
        if name not in APPS and not re.fullmatch(r"[^\s@]+@" + DIGEST, svc["image"]):
            raise SystemExit(f"Runtime image requires a digest: {name}")
        if name in APPS and (svc.get("build") or svc["image"] != meta["images"][name][
            "registryImage" if registry else "localImage"
        ]):
            raise SystemExit(f"Unexpected build or image for {name}")
    web = services["hospital-web"]["environment"]
    origin = urlsplit(web["WEB_ORIGIN"])
    if prod and (origin.scheme != "https" or not origin.hostname or origin.username or origin.password
                 or origin.query or origin.fragment or origin.path not in ("", "/")):
        raise SystemExit("Production WEB_ORIGIN must be the public HTTPS origin")
    internal = {
        "hospital-web": {"USER_JWKS_URL": "http://hospital-jwks-api:8080/api/v1/jwks/user"},
        "hospital-gateway-api": {
            "GATEWAY_USER_BASE_URL": "http://hospital-user-api:8080",
            "GATEWAY_HOSPITAL_BASE_URL": "http://hospital-api:8080",
        },
        "hospital-api": {"USER_SERVICE_BASE_URL": "http://hospital-user-api:8080"},
    }
    if prod:
        internal["hospital-web"]["GATEWAY_BASE_URL"] = "http://hospital-gateway-api:8080"
    for service, expected in internal.items():
        if any(services[service]["environment"].get(k) != v for k, v in expected.items()):
            raise SystemExit(f"Unexpected private routing for {service}")
    if prod:
        for name in ("mysql_data", "postgres_data"):
            if not config["volumes"][name].get("external"):
                raise SystemExit(f"Production requires an existing external volume: {name}")


def deploy_config(folder, meta, env_file, prod=False):
    project = PRODUCTION_PROJECT if prod else f"hospital-stage-{folder.name}"
    compose = ["docker", "compose", "-p", project, "--env-file", str(env_file),
               "-f", "docker-compose.yml", "-f", "deploy/compose.release.yml"]
    compose += ["-f", "deploy/compose.storage.yml" if prod else "deploy/compose.staging.yml"]
    registry = all("registryImage" in meta["images"][name] for name in APPS)
    if prod and not registry:
        raise SystemExit("Production requires registry manifest digests")
    refs = {}
    for app in APPS:
        entry = meta["images"][app]
        ref = entry["registryImage" if registry else "localImage"]
        if not re.fullmatch(DIGEST, entry["imageId"]):
            raise SystemExit(f"Invalid image ID for {app}")
        if registry and not re.fullmatch(r"[^\s@]+@" + DIGEST, ref):
            raise SystemExit(f"Invalid registry digest for {app}")
        refs[app] = {"image": ref, "platform": meta["platform"]}
    override = folder / ("production-images.json" if prod else "staging-images.json")
    write(override, {"services": refs})
    compose += ["-f", str(override)]
    env = os.environ.copy()
    # Compose interpolation normally gives the shell precedence over --env-file.
    # Read the intended file in isolation from stale shell overrides.
    for file in ("docker-compose.yml", "deploy/compose.release.yml", "deploy/compose.storage.yml"):
        for name in re.findall(r"(?<!\$)\$\{([A-Z_][A-Z0-9_]*)", (ROOT / file).read_text(encoding="utf-8")):
            env.pop(name, None)
    env["COMPOSE_PROFILES"] = ""
    env.pop("COMPOSE_ENV_FILES", None)
    if not prod:
        env["STAGING_WEB_IMAGE"] = refs["hospital-web"]["image"]
    # SQL is read from the manifest's source revision. Production uses that
    # revision's checkout. Local staging can use the exported snapshot.
    tree = ROOT if prod else folder / "source"
    if migrations(tree) != meta["migrations"]:
        raise SystemExit("Migration files do not match the release manifest")
    for service, name in (("hospital", "HOSPITAL"), ("user", "USER")):
        env[f"{name}_API_MIGRATION_PATH"] = (tree / "db" / "migration" / service).as_posix()
    config = compose_config(compose, env)
    validate(config, meta, prod, registry)
    return compose, env, registry, config


def image_checks(meta, registry):
    for app, entry in meta["images"].items():
        ref = entry["registryImage" if registry else "localImage"]
        if registry:
            run("docker", "pull", "--platform", meta["platform"], ref)
        if output("docker", "image", "inspect", "--format", "{{.Id}}", ref) != entry["imageId"]:
            raise SystemExit(f"Image identity changed: {app}")


def readiness(compose, env):
    run(*compose, "up", "-d", "--no-build", "--wait", "--wait-timeout", "300", "hospital-web", env=env)
    run(*compose, "exec", "-T", "hospital-gateway-api", "curl", "-fsS",
        "http://127.0.0.1:8081/actuator/health/readiness", env=env)


def gateway_smoke(compose, env):
    for route, expected in (
        ("/api/v1/hospital/outpatient/rooms", "401"),
        ("/internal/users/00000000-0000-0000-0000-000000000000", "404"),
    ):
        response = subprocess.check_output(
            compose + ["exec", "-T", "hospital-gateway-api", "curl", "-sS", "-o", "/dev/null",
                       "-w", "%{http_code}", "http://127.0.0.1:8080" + route],
            env=env, cwd=ROOT, text=True,
        )
        if response.strip() != expected:
            raise SystemExit(f"Unexpected Gateway status on {route}: {response.strip()}")
    print("PASS private Gateway GET checks")


def public_smoke(origin):
    for path, statuses in (("/health", {200}), ("/login", {200}), ("/workspaces/patient", {200, 302, 303, 307, 308})):
        request = Request(origin.rstrip("/") + path)
        with urlopen(request, timeout=15) as response:
            if response.status not in statuses or urlsplit(response.url).netloc != urlsplit(origin).netloc:
                raise SystemExit(f"Public smoke failed: {path}")
            if path == "/health" and json.load(response).get("status") != "UP":
                raise SystemExit("Web health response was not UP")
            if path.startswith("/workspaces/") and urlsplit(response.url).path != "/login":
                # Next can emit a redirect in the streamed response after sending 200.
                if b'http-equiv="refresh" content="1;url=/login"' not in response.read():
                    raise SystemExit("Unauthenticated workspace did not redirect to login")
    print("PASS public GET smoke")


@contextmanager
def production_lock():
    # A single host and fixed path also serialize operator-run deployments.
    path = Path("/var/lock/hospital-production-deploy")
    try:
        path.mkdir()
    except FileExistsError:
        raise SystemExit(f"Production is locked: {path}")
    try:
        yield
    finally:
        path.rmdir()


def counts(report):
    with report.open(encoding="utf-8") as stream:
        payload = json.load(stream)
    return {name: result["status"] for name, result in payload["scenarios"].items()}


def restart_apps(compose, env, prod):
    for services in (("hospital-jwks-api", "hospital-user-api", "hospital-api"),
                     ("hospital-gateway-api",),
                     *(() if prod else (("fe7-fault-proxy",),)),
                     ("hospital-web",)):
        run(*compose, "up", "-d", "--no-deps", "--no-build", "--wait", "--wait-timeout", "300",
            *services, env=env)
    run(*compose, "exec", "-T", "hospital-gateway-api", "curl", "-fsS",
        "http://127.0.0.1:8081/actuator/health/readiness", env=env)


def rehearsal(args, previous):
    from recovery import schema_versions
    if not args.current:
        raise SystemExit("Provide the currently staged manifest as --current")
    current = json.loads(args.current.read_text(encoding="utf-8"))
    if previous["migrations"] != current["migrations"]:
        raise SystemExit("Application rollback requires identical migration signatures")
    folder = args.current.resolve().parent
    compose, env, registry, config = deploy_config(folder, previous, staging_env(folder))
    expected = {engine: detail["latest"] for engine, detail in previous["migrations"].items()}
    if schema_versions(compose, env) != expected:
        raise SystemExit("Current staging schema differs from the prior release")
    image_checks(previous, registry)
    restart_apps(compose, env, prod=False)
    gateway_smoke(compose, env)
    public_smoke(config["services"]["hospital-web"]["environment"]["WEB_ORIGIN"])
    if schema_versions(compose, env) != expected:
        raise SystemExit("Schema changed during rollback rehearsal")
    write(folder / "rollback.json", {
        "previousManifestSha256": sha(args.manifest), "currentManifestSha256": sha(args.current),
        "migrations": expected, "status": "PASS",
    })


def stage(args, meta):
    folder = args.manifest.resolve().parent
    env_file = staging_env(folder)
    compose, env, registry, config = deploy_config(folder, meta, env_file)
    if args.action == "stop":
        run(*compose, "stop", env=env)
        return
    if args.action in ("backup", "restore-rehearsal"):
        from recovery import backup, rehearse
        if not args.backup:
            raise SystemExit("Supply --backup with a new absolute backup directory")
        if args.action == "restore-rehearsal":
            rehearse(compose, env, args.backup.resolve(), meta)
            write(folder / "restore.json", {
                "manifestSha256": sha(args.manifest), "status": "PASS",
            })
        else:
            backup(compose, env, args.backup.resolve())
        return
    if args.action == "validate":
        # Exercise the effective release configuration without the test ports.
        effective = compose[:-4] + ["-f", "deploy/compose.storage.yml"] + compose[-2:]
        sample = folder / "validation.env"
        sample.write_text(
            env_file.read_text(encoding="utf-8").replace("http://127.0.0.1:13737", "https://hospital.example.invalid")
            + "PROD_MYSQL_VOLUME=validation_mysql\nPROD_POSTGRES_VOLUME=validation_postgres\n",
            encoding="utf-8",
        )
        sample.chmod(0o600)
        effective[5] = str(sample)
        validate(compose_config(effective, env), meta, True, registry)
        print("PASS staging and production Compose validation")
        return
    for name in ("browser.json", "gateway.json", "staging.json"):
        (folder / name).unlink(missing_ok=True)
    image_checks(meta, registry)
    readiness(compose, env)
    gateway_smoke(compose, env)
    public_smoke(config["services"]["hospital-web"]["environment"]["WEB_ORIGIN"])
    env["STAGING_COMPOSE"] = json.dumps(compose)
    env["STAGING_MIGRATIONS"] = json.dumps(meta["migrations"])
    env["STAGING_BROWSER_REPORT"] = str(folder / "browser.json")
    env["STAGING_WEB_ORIGIN"] = config["services"]["hospital-web"]["environment"]["WEB_ORIGIN"]
    env["STAGING_GATEWAY_REPORT"] = str(folder / "gateway.json")
    env["STAGING_ROUTE_POLICY"] = str(folder / "source/springboot-gateway-api/src/main/resources/public-routes.txt")
    results = {}
    for name, command in (
        ("gateway", [os.sys.executable, "tests/gateway/acceptance.py"]),
        ("browser", ["node", "tests/stack/browser.mjs"]),
    ):
        results[name] = subprocess.run(command, cwd=ROOT, env=env).returncode
    report = {"manifestSha256": sha(args.manifest), "exitCodes": results}
    browser = folder / "browser.json"
    if browser.is_file():
        report["browser"] = counts(browser)
    gateway = folder / "gateway.json"
    if gateway.is_file():
        payload = json.loads(gateway.read_text(encoding="utf-8"))
        report["gateway"] = {name: item["status"] for name, item in payload["checks"].items()}
        report["requests"] = len(payload["requests"])
        report["migrations"] = {key: payload["evidence"].get(key) for key in ("hospitalMigration", "userMigration")}
    write(folder / "staging.json", report)
    if any(results.values()):
        raise SystemExit("Staging acceptance failed")


def promote(args, meta):
    folder = args.manifest.resolve().parent
    if args.approve != sha(args.manifest) or not args.env_file:
        raise SystemExit("Supply the reviewed manifest SHA-256 and production env file")
    if meta.get("jwksCandidate"):
        raise SystemExit("The JWKS test candidate has no approved root pin")
    if output("git", "rev-parse", "HEAD") != meta["root"] or output(
        "git", "status", "--porcelain", "--untracked-files=no", "--ignore-submodules=all"
    ):
        raise SystemExit("Run from the clean release revision")
    if provenance(meta["root"])["submodules"] != meta["submodules"]:
        raise SystemExit("Manifest gitlinks differ from release revision")
    evidence = json.loads((folder / "staging.json").read_text(encoding="utf-8"))
    if evidence["manifestSha256"] != args.approve or evidence["exitCodes"] != {"gateway": 0, "browser": 0}:
        raise SystemExit("Staging evidence does not approve this manifest")
    if args.backup and args.backup.resolve().is_relative_to(ROOT):
        raise SystemExit("Production backups require protected storage outside the repository")
    if args.env_file.resolve().is_relative_to(ROOT):
        raise SystemExit("Production env file must be outside the repository")
    if args.action == "promote":
        if not args.backup:
            raise SystemExit("Supply --backup for the pre-migration snapshot")
        previous = json.loads(args.current.read_text(encoding="utf-8")) if args.current else {}
        if previous.get("migrations") != meta["migrations"]:
            restore = json.loads((folder / "restore.json").read_text(encoding="utf-8"))
            if restore != {"manifestSha256": args.approve, "status": "PASS"}:
                raise SystemExit("Schema changes require verified staged restore evidence")
    endpoint = os.environ.get("DOCKER_HOST") or output(
        "docker", "context", "inspect", "--format", "{{.Endpoints.docker.Host}}"
    )
    if not endpoint.startswith("unix://"):
        raise SystemExit("Production deploys must use a Docker socket on this host")
    with production_lock():
        compose, env, registry, config = deploy_config(folder, meta, args.env_file.resolve(), prod=True)
        image_checks(meta, registry)
        from recovery import backup, schema_versions
        run(*compose, "up", "-d", "--no-recreate", "--no-build", "--wait", "--wait-timeout", "300",
            "mysql", "postgres", env=env)
        if args.action == "backup-production":
            if not args.backup:
                raise SystemExit("Supply --backup with a new protected directory")
            backup(compose, env, args.backup.resolve())
            return
        if args.action == "rollback":
            if not args.current:
                raise SystemExit("Supply the current release manifest for schema comparison")
            current = json.loads(args.current.read_text(encoding="utf-8"))
            if current["migrations"] != meta["migrations"] or schema_versions(compose, env) != {
                engine: detail["latest"] for engine, detail in meta["migrations"].items()
            }:
                raise SystemExit("Schema differs. Use the separately reviewed database recovery procedure.")
            for engine in ("postgres", "mysql"):
                run(*compose, "run", "--rm", "--no-deps", "flyway-" + engine, "validate", env=env)
            run(*compose, "stop", *APPS, env=env)
        else:
            # Stop writers before taking the paired backups. A failure leaves Web
            # stopped until an operator reviews the migration or restores.
            run(*compose, "stop", *APPS, env=env)
            backup(compose, env, args.backup.resolve())
            for job in JOBS:
                run(*compose, "run", "--rm", "--no-deps", job, env=env)
            for engine in ("postgres", "mysql"):
                run(*compose, "run", "--rm", "--no-deps", "flyway-" + engine, "validate", env=env)
            if schema_versions(compose, env) != {
                engine: detail["latest"] for engine, detail in meta["migrations"].items()
            }:
                raise SystemExit("Live Flyway versions do not match the manifest")
        restart_apps(compose, env, prod=True)
        gateway_smoke(compose, env)
        public_smoke(config["services"]["hospital-web"]["environment"]["WEB_ORIGIN"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("validate", "stage", "stop", "promote", "rollback", "backup", "restore-rehearsal", "rollback-rehearsal", "backup-production"))
    parser.add_argument("manifest", type=Path)
    parser.add_argument("--env-file", type=Path)
    parser.add_argument("--approve")
    parser.add_argument("--backup", type=Path)
    parser.add_argument("--current", type=Path)
    args = parser.parse_args()
    production = args.action in ("promote", "rollback", "backup-production")
    if production and os.name != "posix":
        raise SystemExit("Production command requires the authorized Linux Docker host")
    meta = json.loads(args.manifest.read_text(encoding="utf-8"))
    if meta.get("format") != 1 or set(meta["images"]) != set(APPS):
        raise SystemExit("Unsupported release manifest")
    if production:
        promote(args, meta)
    elif args.action == "rollback-rehearsal":
        rehearsal(args, meta)
    else:
        stage(args, meta)


if __name__ == "__main__":
    main()
