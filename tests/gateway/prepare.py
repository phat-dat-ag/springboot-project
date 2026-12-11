"""Generate disposable signing keys and dotenv files for the local acceptance stack."""
from pathlib import Path
import secrets
import shutil
import subprocess

ROOT = Path(__file__).resolve().parents[2]
ARTIFACTS = ROOT / "data" / "gateway-acceptance"
KEYS = ARTIFACTS / "keys"
KEYS.mkdir(parents=True, exist_ok=True)
openssl = shutil.which("openssl") or "C:/Program Files/Git/mingw64/bin/openssl.exe"

for owner, versions in (("userservice", ("v1", "v2")), ("learningservice", ("v1",))):
    for version in versions:
        private = KEYS / f"{owner}-private-{version}.pem"
        public = KEYS / f"{owner}-public-{version}.pem"
        if not private.exists():
            subprocess.run([openssl, "genpkey", "-quiet", "-algorithm", "RSA", "-pkeyopt",
                            "rsa_keygen_bits:2048", "-out", private], check=True)
        subprocess.run([openssl, "pkey", "-in", private, "-pubout", "-out", public], check=True)

def write_env(name, values):
    path = ARTIFACTS / name
    if not path.exists():
        path.write_text("\n".join(f"{key}={value}" for key, value in values.items()) + "\n",
                        encoding="utf-8")

write_env("stack.env", dict(
    MYSQL_DATABASE="acceptance_user", MYSQL_USER="acceptance_user",
    MYSQL_PASSWORD=secrets.token_hex(18), MYSQL_ROOT_PASSWORD=secrets.token_hex(18),
    MYSQL_HOST_PORT=56336, POSTGRES_DB="acceptance_hospital", POSTGRES_USER="acceptance_hospital",
    POSTGRES_PASSWORD=secrets.token_hex(18), POSTGRES_HOST_PORT=56462,
    USER_API_HOST_PORT=19881, HOSPITAL_API_HOST_PORT=19882, JWKS_API_HOST_PORT=19883,
    GATEWAY_API_HOST_PORT=19880,
    USER_SIGNING_KEYS_DIR=KEYS.as_posix(), JWKS_KEYS_DIR=KEYS.as_posix(),
    HOSPITAL_SIGNING_KEYS_DIR=KEYS.as_posix(), JWT_ISSUER="outpatient-acceptance-user",
    JWT_ACCESS_TOKEN_TTL_SECONDS=3600, DEPLOYMENT_ENVIRONMENT="acceptance",
    GRAFANA_ADMIN_USER="unused_acceptance", GRAFANA_ADMIN_PASSWORD=secrets.token_hex(18),
))
write_env("user.env", dict(
    APP_SECURITY_SIGNING_KEYS_0_KID="user-rsa-v1",
    APP_SECURITY_SIGNING_KEYS_0_PRIVATEKEYPATH="/run/keys/jwt/userservice-private-v1.pem",
    APP_SECURITY_SIGNING_KEYS_0_ACTIVE="true",
))
for service in ("hospital", "jwks"):
    env_file = ARTIFACTS / f"{service}.env"
    if not env_file.exists():
        env_file.write_bytes((ROOT / f".env.{service}-api.example").read_bytes())

