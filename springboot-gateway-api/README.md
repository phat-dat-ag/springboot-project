# Gateway and Next.js handoff

For module development, see the [Gateway coding instructions](AGENTS.md).

`hospital-gateway-api` uses Spring Boot 4.1.2 and Java 17 source compatibility, matching Hospital and the root Maven reactor. Apache HttpClient forwards exact request targets, streams bodies, and relays downstream statuses and headers. It handles HTTP framing and the Gateway removes connection-specific headers. Apache retries, redirects, cookie state and content decoding are disabled. [HTTP semantics](https://www.rfc-editor.org/rfc/rfc9110.html#section-7.6.1) · [Apache HttpClient configuration](https://hc.apache.org/httpcomponents-client-5.6.x/current/httpclient5/apidocs/org/apache/hc/client5/http/impl/classic/HttpClientBuilder.html)

## Start locally

Follow the [root setup](../README.md#getting-started) for the existing service environment files, databases and signing keys. Run these commands from the repository root.

```powershell
docker compose config --quiet
docker compose up -d --build --wait hospital-gateway-api
docker compose ps
docker compose exec hospital-gateway-api curl -fsS http://127.0.0.1:8081/actuator/health/readiness
```

Use `http://127.0.0.1:8088` as the Gateway base URL. The application listener is port 8080 in Compose. Its health and readiness probes run on an unpublished, container-loopback listener on port 8081. Readiness reports the Gateway process state. An upstream outage is signaled on the affected route.

| Setting | Meaning and Compose default |
| --- | --- |
| `GATEWAY_API_HOST_PORT` | Loopback host port, `8088` |
| `GATEWAY_USER_BASE_URL` | User origin, `http://hospital-user-api:8080` |
| `GATEWAY_HOSPITAL_BASE_URL` | Hospital origin, `http://hospital-api:8080` |
| `GATEWAY_CONNECT_TIMEOUT` | Connection and connection-pool lease timeout, `3s` |
| `GATEWAY_RESPONSE_TIMEOUT` | Upstream response and socket inactivity timeout, `15s` |
| `GATEWAY_BASE_URL` | Future Next.js server environment only. Use `http://127.0.0.1:8088` on the host or `http://hospital-gateway-api:8080` from the same Compose network. |

For standalone Maven runs set both upstream URL variables to the actual host origins. These variables accept an HTTP(S) origin with an optional trailing slash. `SERVER_ADDRESS` and `SERVER_PORT` default to `127.0.0.1` and `8088` in a standalone process. Choose a free loopback `MANAGEMENT_SERVER_PORT` distinct from the listener and any backend host ports.

```powershell
$env:GATEWAY_USER_BASE_URL = 'http://127.0.0.1:8080'
$env:GATEWAY_HOSPITAL_BASE_URL = 'http://127.0.0.1:8081'
$env:MANAGEMENT_SERVER_PORT = '9088'
mvn -pl springboot-gateway-api spring-boot:run
```

## Public routes and session contract

The [route policy](src/main/resources/public-routes.txt) is the complete method and path inventory. Gateway passes the original path and query to the selected service. `HEAD` is allowed on listed `GET` paths. Path parameters use plain identifier segments. Send UUIDs in their returned form and URL-encode query values.

| Method and path | Web contract |
| --- | --- |
| `POST /auth/register` | JSON `username`, `email`, `password` and optional `staffApplication`. User controls activation and the initial role. |
| `POST /auth/login` | JSON `usernameOrEmail`, `password`. Read `data.accessToken`, `data.refreshToken`, `data.tokenType` and `data.expiresIn` in seconds. |
| `POST /auth/refresh` | JSON `refreshToken`. Replace both tokens with the newly issued pair. Serialize refreshes for the same session because User revokes the previous refresh token. |
| `POST /auth/logout` | Send `Authorization: Bearer <accessToken>` and JSON `refreshToken`. Success is HTTP 200 with a success envelope. User revokes the refresh token. Discard the local token pair. Issued access tokens expire on their existing schedule. |
| `GET /admin/users`, `GET /admin/users/{id}`, `PATCH /admin/users/{id}/activation`, `PATCH /admin/users/{id}/role` | User enforces the active administrator account and owns account review, activation and role changes. |
| `/api/v1/hospital/admin/…` | The explicitly listed Hospital assignment and doctor profile endpoints require an active administrator. |
| `/api/v1/hospital/outpatient/…` | Managed outpatient reception, rooms, ancillary services, prescriptions, finalization, settlement, pharmacy and scheduling. |
| `GET /api/v1/hospital/patient-portal/profile`, `GET /api/v1/hospital/patient-portal/visits`, `GET /api/v1/hospital/patient-portal/visits/{visitId}` | Hospital checks the current PATIENT account and scopes all reads to its linked chart. See the [Patient Portal API](../springboot-hospital-api/docs/API18-PATIENT-PORTAL.md). |
| `/patients…`, `/encounters…`, `/doctors`, `/diagnosis-codes`, `/conclusion-templates` under `/api/v1/hospital` | Patient identity and history, encounter charting, supporting catalogs and legacy one-room compatibility. |

The current User service has no current-user or session-inspection endpoint. The API session uses JSON tokens and an explicit bearer header. Next.js owns its frontend session and may keep the token pair server-side behind an HttpOnly session cookie. Gateway does not forward cookies in either direction.

| Operator | Starting route under `/api/v1/hospital/outpatient` |
| --- | --- |
| Reception | `GET /reception/tickets?queue=NON_BHYT`, then ticket and patient intake routes |
| Cashier | `POST /cashier/visits/lookup` with JSON `medicalRecordNumber`, then examination, ancillary finance or settlement review for the returned visit |
| Room operator | `GET /rooms`, then `GET /rooms/{roomId}/tickets` |
| Doctor | `GET /room-encounters/assigned`, then use the encounter and visit context returned |
| Ancillary performer or verifier | `GET /ancillary/service-grants`, then the worklist for a returned service |
| Pharmacy | `POST /pharmacy/visits/lookup` with JSON `medicalRecordNumber`, then list signed prescriptions for the returned settled visit |

Send each operator's own bearer. User and Hospital perform their existing JWT, role and resource authorization. For workflow order, request bodies and assignment rules, use the [Hospital outpatient screen handoff](../springboot-hospital-api/docs/API-INDEX.md#outpatient-screen-entry-points).

For staff navigation, Gateway forwards `GET /api/v1/hospital/outpatient/workspace-grants`
to Hospital with the caller's bearer. The response contains only the current
user's room coordination, cashier and pharmacy eligibility flags.

User's direct `/internal/users/{id}`, the User and legacy `learning` JWKS sets, Hospital's `/technical/*` adapters, Actuator, Swagger and OpenAPI stay on the service networks or local diagnostic ports. Hospital and User continue to use JWKS directly. Hospital calls User directly with its existing internal JWT.

## Same-origin browser deployment

| Environment | Browser origin and server-to-Gateway mapping |
| --- | --- |
| Local | Browser uses the Next.js origin, for example `http://localhost:3000`. Next.js route handlers and server code call `GATEWAY_BASE_URL=http://127.0.0.1:8088`. |
| Deployment | Browser uses the site's single HTTPS origin. Its Next.js server calls the Gateway over the private service network. Expose the Next.js listener at the edge and keep Gateway, User, Hospital, JWKS and management listeners private. |

Next.js can serve browser requests at the same relative `/auth/…` and `/api/v1/hospital/…` paths using its route handlers. When Next.js manages the session it should use the corresponding server-held bearer, apply its session and CSRF controls, and send only the headers needed for the Gateway request. Gateway publishes no CORS permissions. This mapping uses ordinary same-origin browser requests.

These Next.js server-side calls use the incoming login form values and a User-issued bearer.

```ts
const gateway = process.env.GATEWAY_BASE_URL!

const login = await fetch(`${gateway}/auth/login`, {
  method: 'POST',
  headers: { 'Content-Type': 'application/json' },
  body: JSON.stringify({ usernameOrEmail, password }),
  cache: 'no-store',
})
if (!login.ok) throw new Error(`Login returned ${login.status}`)
const { data: tokens } = await login.json()
// Store tokens in the server session and use its current access token on later calls.

const assignment = await fetch(
  `${gateway}/api/v1/hospital/outpatient/room-encounters/assigned`,
  {
    headers: {
      Authorization: `Bearer ${tokens.accessToken}`,
      'X-Correlation-ID': crypto.randomUUID(),
    },
    cache: 'no-store',
  },
)
```

For cashier or pharmacy lookup use `POST` with `Content-Type: application/json` and `JSON.stringify({ medicalRecordNumber })`. Keep that value in the body. Check HTTP status before parsing a response. Some downstream denials and `204` responses have empty bodies. Preserve backend `Cache-Control` and use `cache: 'no-store'` for session and clinical data.

## Failures, replay and diagnostics

- Gateway preserves downstream error statuses and application codes. A Gateway-generated error uses a `GATEWAY_` code. `404 GATEWAY_ROUTE_NOT_FOUND` means the method/path is outside the policy. `502 GATEWAY_UPSTREAM_UNAVAILABLE` means an upstream exchange failed. `504 GATEWAY_UPSTREAM_TIMEOUT` indicates a timeout before the response was committed. A failed stream after headers and bytes have been sent is interrupted.
- Gateway forwards `Idempotency-Key` and the original write body. For a supported replay use the same key or same body `requestId` and review token as specified by the Hospital operation. Network failure can occur after a write committed. Follow the workflow's readback or replay contract before submitting any new write.
- Gateway preserves valid `X-Correlation-ID` values, generates one when missing or invalid, and returns it to callers. It relays W3C `traceparent` and `tracestate` so downstream services continue the trace. Put a random diagnostic identifier in the correlation header. Gateway emits upstream failure warnings to bounded Compose stdout/stderr and omits request targets, bodies and headers. Downstream services retain their existing spans and logging.

For the isolated verification commands and scenario coverage, see the [live acceptance runbook](../tests/gateway/README.md).
