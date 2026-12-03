# Hospital Management System

This repository assembles three Spring Boot backends, their databases, and the local observability stack. Hospital owns the outpatient workflow. The planned Next.js frontend and multi-clinic workflow are described in the [Hospital guide](springboot-hospital-api/docs/OUTPATIENT-WORKFLOW.md#planned-nextjs-and-multi-clinic-workflow).

| Compose service | Responsibility | Service guide |
| --- | --- | --- |
| `hospital-api` | Patient charts, doctor profiles, encounters, and clinical documentation in PostgreSQL | [Hospital API](springboot-hospital-api/README.md) |
| `hospital-user-api` | Accounts, authentication, activation, refresh sessions, and internal account lookup in MySQL | [User API](springboot-user-api/README.md) |
| `hospital-jwks-api` | Shared publication of RSA public verification keys by owner | [JWKS API](springboot-jwks-api/README.md) |

User signs user access tokens. Hospital verifies them with JWKS and uses its own service token to look up doctor accounts in User. User verifies that token against the legacy `learning` JWKS owner. Hospital owns the local doctor profile and encounter assignment. See [shared JWKS compatibility history](SHARED-JWKS-COMPATIBILITY-AUDIT.md).

## Getting started

1. From a fresh root checkout initialize the pinned submodules with `git submodule update --init --recursive`. To inspect an existing workspace first, use `git submodule status --recursive` and check each submodule for local work. A different Hospital checkout can have different routes or docs. The Hospital directory still uses the legacy Learning remote in [`.gitmodules`](.gitmodules).
2. Copy [`.env.example`](.env.example) to `.env`, [`.env.user-api.example`](.env.user-api.example) to `.env.user-api`, [`.env.hospital-api.example`](.env.hospital-api.example) to `.env.hospital-api`, and [`.env.jwks-api.example`](.env.jwks-api.example) to `.env.jwks-api`. Supply local database settings and existing key-file locations. Keep populated env files and key material out of Git.
3. From the root, validate and start the backends with Docker Compose v2:

   ```powershell
   docker compose config --quiet
   docker compose up -d --build hospital-jwks-api hospital-user-api hospital-api
   docker compose ps
   ```

   The root template selects the `hospital_dev` project. Use `docker compose up -d --build` when you also need the observability stack. Check `/actuator/health/readiness` on each configured API host port. A ready process still needs reachable dependencies and matching key configuration to complete authenticated requests.

### Environment configuration

- The root `.env` and shell supply Compose interpolation. Per-service `.env.*-api` files are loaded into containers through `env_file`. Explicit Compose `environment` entries override those files. For IDE or Maven runs, inject the variables into the process and use filesystem paths and service URLs reachable from the host. Spring Boot does not automatically load these dotenv files.
- Set the MySQL and PostgreSQL variables from the root template. Host API ports use `USER_API_HOST_PORT`, `HOSPITAL_API_HOST_PORT`, and `JWKS_API_HOST_PORT`. Containers use the service names on `hospital-network`; the API listener is port 8080 in Compose.
- Keep the User and Hospital user-token issuer and their `/api/v1/jwks/user` verification settings aligned. Keep Hospital’s service issuer and audience aligned with User’s internal validator. The issuer also becomes the internal subject. Follow the [User JWT guide](springboot-user-api/JWT.md#isolated-internal-authentication), [Hospital signer guide](springboot-hospital-api/INTERNAL-JWT.md), and [JWKS key setup](springboot-jwks-api/docs/INTEGRATION.md). Compose binds existing key files read-only. JWKS receives public files only.

### Database startup

The root [database guide](db/README.md) owns Flyway setup and migration paths. User waits for healthy MySQL and successful `flyway-mysql`. Hospital waits for healthy PostgreSQL and successful `flyway-postgres`, which follows `clinical-database-init`. There is no Compose startup dependency from Hospital to User or JWKS, or from User to JWKS. Start all three for authenticated workflows. Investigate database startup with `docker compose logs flyway-mysql clinical-database-init flyway-postgres`.

## Development and reference

- [Debugging with the Compose override](DEBUGGING.md) and [observability](observability/README.md).
- [Hospital outpatient walkthrough](springboot-hospital-api/docs/OUTPATIENT-WORKFLOW.md), [database reference](springboot-hospital-api/docs/DATABASE.md), and [development and tests](springboot-hospital-api/docs/DEVELOPMENT.md).
- The root Maven reactor covers User and Hospital. From the root, `mvn validate` and `mvn test` use that reactor. The service guides document separate wrapper commands and database test gates. JWKS builds and tests separately. User and Hospital containers use Java 21 images, JWKS uses Java 17, and the Maven source targets are Java 17.
- [JWT integration history](JWT-AUTHENTICATION.md), [internal HTTP review](INTERNAL-HTTP-REVIEW.md), and [Hospital migration history](HOSPITAL-MIGRATION-REPORT.md) preserve earlier integration decisions. Use the service guides for current contracts.
