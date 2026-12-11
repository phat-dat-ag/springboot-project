# Gateway coding instructions

This guide applies to `springboot-gateway-api`. Start with the [Gateway Java style guide](docs/java-code-style.md) for production and test code, and use the [Gateway README](README.md) for the public HTTP and deployment contracts.

- Keep changes scoped to the Gateway responsibility. Spring Boot wires a servlet filter and an Apache HttpClient to forward requests to User and Hospital. Those services own authentication, authorization, and application behavior.
- For routing changes, read the [public route allowlist](src/main/resources/public-routes.txt), the downstream contract, and the [HTTP forwarding tests](src/test/java/com/hospitalmanagement/gateway/GatewayForwardingTest.java). Keep public exposure explicit by method and path. Preserve downstream statuses, bodies, and application error codes.
- Use Java 17 language features, as configured in the [module POM](pom.xml). The [Docker image](Dockerfile) builds and runs with Java 21. Follow the [root setup](../README.md#getting-started) for shared Compose and environment configuration.
- Keep credentials, tokens, and patient data out of logs. Use synthetic values in test fixtures and examples.
- Review the relevant HTTP behavior with the existing tests. Use the [isolated acceptance runbook](../tests/gateway/README.md) when verification needs real upstream services. Update the Gateway README when its public contract or runtime configuration changes.
