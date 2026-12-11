# Gateway Java code style

Apply this guidance to the Java production and test code you touch. Use Java 17 language features and preserve existing HTTP contracts while making style changes. The conventions below are adapted from the [Hospital engineering instructions](../../springboot-hospital-api/AGENTS.md), [Java style guide](../../springboot-hospital-api/docs/java-code-style.md), and [development guide](../../springboot-hospital-api/docs/DEVELOPMENT.md).

## Naming and formatting

- Use PascalCase for types, lowerCamelCase for fields, variables, and methods, and UPPER_SNAKE_CASE for constants. Prefer names tied to the HTTP behavior, such as `correlationId`, `copyRequestHeaders`, and `returnsGatewayTimeoutWithoutReplayingTheWrite`.
- Use four spaces for indentation, one statement per line, separate declaration annotations, and braces for control-flow bodies. Use blank lines between logical steps and keep related statements together.
- Use explicit imports, including static imports. Follow the existing Gateway import grouping and order. Keep fully qualified names for cases that require disambiguation.
- Aim for 80 characters on ordinary lines and wrap most code within 100. Favor meaningful names and readable wrapping for long literals, signatures, and assertions. Put multiline parameters and arguments on separate lines, significant fluent operations on continuation lines with a leading dot, and continued boolean operators at the start of the line.
- Put record components on separate lines with one blank line between component blocks. Keep any annotations directly above their component.
- Choose visibility deliberately. Keep fields and class-only helpers private. `GatewayProxy`, `PublicRoutes`, and their package-access collaborators belong to the internal Gateway package boundary. Preserve framework conventions such as the filter override and package-private JUnit methods and lifecycle callbacks.

## Package responsibilities and configuration

Production classes live under `src/main/java/com/hospitalmanagement/gateway`. Keep related code together, favor cohesive methods and guard clauses, and reuse the existing components.

| File | Responsibility |
| --- | --- |
| [GatewayApplication.java](../src/main/java/com/hospitalmanagement/gateway/GatewayApplication.java) | Registers the servlet filter, creates its HTTP client, and configures listener separation and client timeouts. |
| [PublicRoutes.java](../src/main/java/com/hospitalmanagement/gateway/PublicRoutes.java) | Loads and matches the public policy and constructs destinations from configured User and Hospital origins. |
| [GatewayProxy.java](../src/main/java/com/hospitalmanagement/gateway/GatewayProxy.java) | Applies routing, header filtering, correlation, streaming, and Gateway error handling. |
| [public-routes.txt](../src/main/resources/public-routes.txt) | Lists the public operations by upstream, method, and downstream path template. |
| [application.properties](../src/main/resources/application.properties) | Defines listener, management, logging, and timeout defaults. |

Pass required collaborators through constructors and keep their fields final. Use handler or collaborator names that identify their responsibility in context, such as `routes` and `upstreamClient`. Prefer the existing Spring wiring when changing client behavior.

Keep deployment settings in the existing property and environment mappings. For changes to origins, ports, or timeouts, check the [root environment example](../../.env.example), [Compose service definition](../../docker-compose.yml), and [Gateway setup](../README.md#start-locally) for consistency. Use HTTP(S) origins configured for User and Hospital, keep timeouts finite, and preserve the separate loopback management listener. Keep credentials and signing material outside committed configuration.

## HTTP forwarding

- Add public operations to the allowlist using the actual upstream method and full path template. Listed `GET` paths also permit `HEAD`, and placeholders match a single plain identifier segment. Preserve the raw path and encoded query when constructing the upstream request. Include only the documented account and assignment administration methods. Keep internal routes, Hospital technical adapters, JWKS, and management endpoints outside the public Gateway policy.
- Forward the explicit request header allowlist, including `Authorization` and `Idempotency-Key`. User and Hospital validate credentials and enforce access. Next.js owns its frontend session. Keep `Cookie`, `Set-Cookie`, and caller-supplied forwarding headers outside the relay. Preserve the same-origin deployment contract and strip hop-by-hop headers, including headers named by `Connection`.
- Preserve a valid `X-Correlation-ID` or generate a UUID when the supplied value is missing, invalid, or marked hop-by-hop. Send the selected ID upstream on forwarded requests and return it in the response. Relay `traceparent` and `tracestate` through the header allowlist. Correlation is diagnostic metadata.
- Stream request and response bodies and preserve downstream statuses, application error codes, and applicable end-to-end headers, including authentication challenges. Use the existing `GATEWAY_*` responses for Gateway failures. Handle upstream timeouts and exchange failures through the existing paths, and preserve interruption behavior after the response has been committed. Keep automatic retries and redirects disabled so the Gateway cannot replay writes or follow a destination outside the configured routing decision.
- Keep failure logs concise and use the configured upstream alias as context. Keep request paths and queries, headers, bodies, raw exception details, credentials, and patient identifiers out of logs. Use synthetic values in examples and diagnostics.

See the [Gateway README](../README.md#public-routes-and-session-contract) for the public session and routing contracts.

## HTTP tests

[GatewayForwardingTest](../src/test/java/com/hospitalmanagement/gateway/GatewayForwardingTest.java) starts a real Gateway on a random port with `@SpringBootTest`. It supplies local JDK `HttpServer` upstreams through `@DynamicPropertySource`, sends requests with JDK `HttpClient`, and asserts outcomes with JUnit Jupiter and AssertJ. Keep tests focused on observable HTTP behavior and use synthetic values.

For example, the User-route test checks the stub response and the number of calls delivered to User.

```java
int userCalls = USER_CALLS.get();
var request = request("/auth/logout")
        .POST(HttpRequest.BodyPublishers.noBody())
        .build();

var response = send(request);

assertThat(response.statusCode()).isEqualTo(204);
assertThat(response.body()).isEmpty();
assertThat(USER_CALLS.get() - userCalls).isEqualTo(1);
```

For routing and forwarding changes, cover the relevant method, raw target, body, headers, and status. Use the existing request counters to verify that denied routes reach neither upstream and that transport failures do not replay writes. The existing focused command runs from the repository root.

```text
mvn -B -ntp -pl springboot-gateway-api -am test
```

Use the [isolated acceptance runbook](../../tests/gateway/README.md) to verify behavior that depends on real upstream services.
