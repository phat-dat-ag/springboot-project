# Isolated Gateway acceptance

The Gateway runner adapts the direct-service outpatient discovery acceptance against root `4572a41546145da1ffbfb24e2928e6cc18641b5c`. The committed submodule revisions are Hospital `68142b731afd1c002506250acd76c71c38b1fc06`, User `abf8651c3ea1e9058b868588983c28998ab672b3`, and JWKS `ce012c84f1a1acc8f9b3a0a3039906b37be3332c`. Hospital uses the root Flyway migrations through V29.

## Reproduce

Run from the root in PowerShell with Docker Compose v2, Python, Maven and OpenSSL. The override uses its own project, network, volumes, and loopback host ports. Generated keys, local environment files, and per-run evidence stay under the ignored `data/gateway-acceptance/` directory.

```powershell
mvn -o -B -ntp validate
mvn -o -B -ntp -pl springboot-gateway-api -am test
mvn -o -B -ntp -pl springboot-hospital-api '-Dtest=OpenApiDocumentationTest' test
python tests/gateway/prepare.py
$acceptanceCompose = @('compose', '-p', 'outpatient-gateway-acceptance', '--env-file', 'data/gateway-acceptance/stack.env', '-f', 'docker-compose.yml', '-f', 'tests/gateway/compose.yml')
docker @acceptanceCompose config --quiet
docker @acceptanceCompose up -d --build --wait --wait-timeout 240 hospital-gateway-api
python tests/gateway/acceptance.py
docker @acceptanceCompose exec -T hospital-gateway-api curl -fsS http://127.0.0.1:8081/actuator/health/readiness
curl.exe -sS -o NUL -D - -X OPTIONS -H 'Origin: https://unrelated.example' -H 'Access-Control-Request-Method: POST' -H 'Access-Control-Request-Headers: authorization,content-type,idempotency-key' http://127.0.0.1:19880/auth/login
git diff --check
```

Maven's `-o` assumes a populated local cache. The Gateway base URL in this stack is `http://127.0.0.1:19880`. User, Hospital, and JWKS diagnostic ports are 19881, 19882, and 19883. PostgreSQL and MySQL use dedicated test volumes and uniquely mapped loopback ports. The outage scenario stops and restarts only the isolated Hospital container. To stop the complete acceptance stack, run `docker @acceptanceCompose down`. The named test volumes retain synthetic fixtures for inspection.

## Coverage

User registration, login, refresh and logout and the Hospital workflow calls use Gateway. The baseline's service-health, JWKS and OpenAPI checks and fixture-only User activation use the private backend endpoints. The script writes synthetic role and assignment fixtures and reconciles settlement, money movements, purchase and stock against read-only PostgreSQL queries. Results record route, status, correlation ID and synthetic ledger summaries.

- The four independent operator paths start with cashier MRN lookup, doctor worklist, ancillary grants and pharmacy MRN lookup.
- The A → B → A journey includes pause and resume, ancillary work and verification, prescriptions, signature, settlement and purchase. Settlement and purchase replay checks compare the full relevant ledger before and after replay.
- The baseline also covers skipping the last room, skipping all rooms, departure after care began, insufficient pharmacy stock, and role and scoped access denials.
- Gateway checks cover the live OpenAPI method/path inventory, private route exclusion, User refresh rotation and logout, Hospital correlation and W3C trace propagation, and recovery after an upstream outage.
- Focused HTTP tests cover exact paths, methods, query encoding, body and header forwarding, hop-by-hop header removal, unsupported methods and private paths, unchanged downstream errors, and upstream failures without replay. The same-origin deployment does not require preflight. A synthetic cross-origin preflight check verifies the absence of CORS permission headers.

## Recorded results

The final run, `data/gateway-acceptance/results-a8a97f59.json`, passed all 13 scenarios. It recorded 315 HTTP responses, including 304 through Gateway. All ten baseline scenarios were exercised. Real User and Hospital reported migrations V2 and V29, respectively, and the live Hospital OpenAPI contract matched the allowlist after excluding the two technical adapters.

The main journey posted one settlement, one balancing refund, one pharmacy sale, and one stock movement for two units. The settlement and purchase replays left the ledger and stock unchanged. The outage check returned a Gateway 502 while User remained reachable and verified successful Hospital access after restart. The management probe returned `UP` on the private listener, and the public preflight check returned 404 without CORS permission headers.

The five Gateway HTTP tests and fifteen Hospital OpenAPI tests passed. Root Maven reactor validation and Compose configuration validation passed. The isolated containers were stopped after verification, with their volumes and local evidence retained.
