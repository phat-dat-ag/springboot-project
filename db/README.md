# Database migrations

The integration root owns the versioned SQL for both application databases.

| Application | Database | Migration source | Compose runner | Path override |
| --- | --- | --- | --- | --- |
| `hospital-user-api` | MySQL | [`db/migration/user`](migration/user), V1–V2 | `flyway-mysql` | `USER_API_MIGRATION_PATH` |
| `hospital-api` | PostgreSQL `clinical_db` | [`db/migration/hospital`](migration/hospital), V1–V11 | `flyway-postgres` | `HOSPITAL_API_MIGRATION_PATH` |

Compose mounts the migration directories read-only and starts each application after its runner succeeds. Hospital also packages the same root SQL as `classpath:db/migration` for Spring Flyway. Hibernate validates Hospital's mapped entities. User uses the MySQL runner for schema setup. JWKS has no database.

The PostgreSQL `clinical-database-init` job creates the selected database if missing, including on an existing volume. The configured role needs `CREATEDB` when creation is necessary. Existing databases are preserved. Changing env settings does not update users or passwords already initialized in a persistent volume.

Hospital migrations define 29 application tables plus Flyway history. V10 adds `encounter_registration_keys`. V11 adds `medical_encounters.clinical_conclusion`. See the [Hospital data model](../springboot-hospital-api/docs/DATABASE.md). These migrations supply schema only.

Use the [root setup guide](../README.md#getting-started) to start the stack. Keep applied filenames and SQL intact. Add a new `V<version>__<description>.sql` migration for subsequent schema changes. Hospital's Flyway baseline-on-migrate and clean are disabled.
