# JWT trust in the Hospital stack

The [root setup guide](README.md#getting-started) owns shared deployment instructions and environment-file setup. This page maps the verification boundaries in that deployment. The service guides own the detailed token and key configuration.

| Consumer | Trusted source in Hospital Compose | Configuration guide |
| --- | --- | --- |
| User external and Hospital inbound JWT decoders | `http://hospital-jwks-api:8080/api/v1/jwks/user` | [User signing and roles](springboot-user-api/JWT.md), [Hospital caller and dependency behavior](springboot-hospital-api/docs/DEVELOPMENT.md#authentication-and-user-lookup-failures) |
| User's internal JWT decoder | `http://hospital-jwks-api:8080/api/v1/jwks/learning` | [User's internal verifier](springboot-user-api/JWT.md#isolated-internal-authentication), [Hospital's service signer](springboot-hospital-api/INTERNAL-JWT.md) |
| Hospital technical JWKS client | `http://hospital-jwks-api:8080/api/v1/jwks/user` | [JWKS owner routes and public key contract](springboot-jwks-api/README.md#public-contract) |

The user-token issuer must match both external decoders. Hospital's service-token issuer also serves as its subject and must agree with User's internal verifier independently. The internal audience and lifetime limits must agree. Keep separate key material for User and Hospital. Only their public halves belong in JWKS. Use the legacy `learning` owner for Hospital-to-User in this configuration.

Use `USER_JWT_JWK_SET_URI` and `HOSPITAL_JWT_JWK_SET_URI` for the user-token paths and `INTERNAL_JWT_JWK_SET_URI` for User's internal verifier in the root template. For standalone application configuration, the external decoders use `JWT_JWK_SET_URI`. Key-set URLs are trusted configuration. Bearer claims never select the decoder's key-set URL.

For key files, binding, and rotation, see [JWKS setup](springboot-jwks-api/docs/INTEGRATION.md), [User signer settings](springboot-user-api/JWT.md#signing), and [Hospital signer settings](springboot-hospital-api/INTERNAL-JWT.md#configuration).

## Shared repository compatibility audit

The [2026-11-16 compatibility audit](SHARED-JWKS-COMPATIBILITY-AUDIT.md) records revision comparisons, earlier Japanese Learning consumers, and the evidence and limits of cross-repository runtime verification. The [security integration report](SECURITY-INTEGRATION-REPORT.md) preserves earlier rollout checks and delivery history. Neither report defines the current Hospital deployment commands.
