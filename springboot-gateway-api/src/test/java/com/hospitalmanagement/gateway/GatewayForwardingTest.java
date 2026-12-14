package com.hospitalmanagement.gateway;

import static org.assertj.core.api.Assertions.assertThat;

import java.io.IOException;
import java.net.InetSocketAddress;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicReference;

import com.sun.net.httpserver.Headers;
import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.Test;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.web.server.LocalServerPort;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;

@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT, properties = {
        "management.server.port=-1", "gateway.connect-timeout=500ms", "gateway.response-timeout=1s"
})
class GatewayForwardingTest {

    private static final String OUTPATIENT = "/api/v1/hospital/outpatient";
    private static final String PATIENT_PORTAL = "/api/v1/hospital/patient-portal";
    private static final String CORRELATION = "X-Correlation-ID";
    private static final AtomicInteger USER_CALLS = new AtomicInteger();
    private static final AtomicInteger HOSPITAL_CALLS = new AtomicInteger();
    private static final AtomicReference<CapturedRequest> CAPTURED = new AtomicReference<>();
    private static final ExecutorService STUB_EXECUTOR = Executors.newCachedThreadPool();
    private static final HttpServer USER = startStub(USER_CALLS);
    private static final HttpServer HOSPITAL = startStub(HOSPITAL_CALLS);
    private static final HttpClient CLIENT = HttpClient.newHttpClient();

    @LocalServerPort
    private int port;

    @DynamicPropertySource
    static void upstreams(DynamicPropertyRegistry registry) {
        registry.add("gateway.user-base-url", () -> origin(USER));
        registry.add("gateway.hospital-base-url", () -> origin(HOSPITAL));
    }

    @AfterAll
    static void stopStubs() {
        USER.stop(0);
        HOSPITAL.stop(0);
        STUB_EXECUTOR.shutdownNow();
    }

    @Test
    void forwardsMethodRawTargetBodyAndContractHeadersWithoutRetryingBusinessErrors() throws Exception {
        int hospitalCalls = HOSPITAL_CALLS.get();
        int userCalls = USER_CALLS.get();
        String target = OUTPATIENT + "/cashier/visits/lookup?value=a%2Fb%20c&sort=x&sort=y";
        String body = "{\"medicalRecordNumber\":\"MRN-SYNTHETIC\"}";
        String trace = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01";
        var request = request(target)
                .header("Authorization", "Bearer synthetic")
                .header("Content-Type", "application/json")
                .header("Idempotency-Key", "example-write")
                .header(CORRELATION, "example-correlation")
                .header("traceparent", trace)
                .header("tracestate", "example=value")
                .header("Cookie", "frontend-session=synthetic")
                .header("X-Forwarded-For", "203.0.113.10")
                .POST(HttpRequest.BodyPublishers.ofString(body)).build();

        var response = send(request);

        assertThat(response.statusCode()).isEqualTo(503);
        assertThat(response.body()).isEqualTo("{\"code\":\"TEST_BUSINESS_ERROR\"}");
        assertThat(response.headers().firstValue("Retry-After")).hasValue("1");
        assertThat(response.headers().firstValue("WWW-Authenticate")).hasValue("Bearer");
        assertThat(response.headers().firstValue("Content-Type")).hasValue("application/json");
        assertThat(response.headers().firstValue(CORRELATION)).hasValue("example-correlation");
        assertThat(response.headers().firstValue("Set-Cookie")).isEmpty();
        assertThat(response.headers().firstValue("X-Hop-Only")).isEmpty();
        assertThat(HOSPITAL_CALLS.get() - hospitalCalls).isEqualTo(1);
        assertThat(USER_CALLS.get()).isEqualTo(userCalls);

        var forwarded = CAPTURED.get();
        assertThat(forwarded.method()).isEqualTo("POST");
        assertThat(forwarded.target()).isEqualTo(target);
        assertThat(forwarded.body()).isEqualTo(body);
        assertThat(forwarded.headers().getFirst("Authorization")).isEqualTo("Bearer synthetic");
        assertThat(forwarded.headers().getFirst("Idempotency-Key")).isEqualTo("example-write");
        assertThat(forwarded.headers().getFirst(CORRELATION)).isEqualTo("example-correlation");
        assertThat(forwarded.headers().getFirst("traceparent")).isEqualTo(trace);
        assertThat(forwarded.headers().getFirst("tracestate")).isEqualTo("example=value");
        assertThat(forwarded.headers().getFirst("Cookie")).isNull();
        assertThat(forwarded.headers().getFirst("X-Forwarded-For")).isNull();
    }

    @Test
    void forwardsWorkspaceDiscoveryAndRejectsPost() throws Exception {
        String target = OUTPATIENT + "/workspace-grants";
        int calls = HOSPITAL_CALLS.get();

        var response = send(request(target).header("Authorization", "Bearer synthetic")
                .GET().build());

        assertThat(response.statusCode()).isEqualTo(503);
        assertThat(CAPTURED.get().target()).isEqualTo(target);
        assertThat(CAPTURED.get().headers().getFirst("Authorization"))
                .isEqualTo("Bearer synthetic");
        assertThat(send(request(target).POST(HttpRequest.BodyPublishers.noBody()).build())
                .statusCode()).isEqualTo(404);
        assertThat(HOSPITAL_CALLS.get() - calls).isEqualTo(1);
    }

    @Test
    void forwardsOnlyTheListedPatientPortalReads() throws Exception {
        int hospitalCalls = HOSPITAL_CALLS.get();
        int userCalls = USER_CALLS.get();
        String visits = PATIENT_PORTAL + "/visits";
        String detail = visits + "/11111111-1111-4111-8111-111111111111";

        for (String target : new String[]{
                PATIENT_PORTAL + "/profile", visits + "?page=1&size=2", detail
        }) {
            var response = send(request(target)
                    .header("Authorization", "Bearer synthetic")
                    .GET()
                    .build());

            assertThat(response.statusCode()).isEqualTo(503);
            assertThat(CAPTURED.get().target()).isEqualTo(target);
            assertThat(CAPTURED.get().headers().getFirst("Authorization"))
                    .isEqualTo("Bearer synthetic");
        }

        assertThat(send(request(visits).POST(HttpRequest.BodyPublishers.noBody()).build())
                .statusCode()).isEqualTo(404);
        assertThat(send(request(detail + "/notes").GET().build()).statusCode()).isEqualTo(404);
        assertThat(HOSPITAL_CALLS.get() - hospitalCalls).isEqualTo(3);
        assertThat(USER_CALLS.get()).isEqualTo(userCalls);
    }

    @Test
    void selectsUserAndPreservesEmptyResponse() throws Exception {
        int userCalls = USER_CALLS.get();
        var response = send(request("/auth/logout").POST(HttpRequest.BodyPublishers.noBody()).build());

        assertThat(response.statusCode()).isEqualTo(204);
        assertThat(response.body()).isEmpty();
        assertThat(USER_CALLS.get() - userCalls).isEqualTo(1);
        assertThat(CAPTURED.get().headers().getFirst(CORRELATION))
                .isEqualTo(response.headers().firstValue(CORRELATION).orElseThrow());
    }

    @Test
    void forwardsOnlyListedAdministrationMethodsToTheirOwners() throws Exception {
        int userCalls = USER_CALLS.get();
        int hospitalCalls = HOSPITAL_CALLS.get();
        String role = "/admin/users/account-1/role";
        String assignment = "/api/v1/hospital/admin/accounts/account-1/assignments/grant-1";
        String body = "{\"role\":3,\"expectedRole\":1}";

        var user = send(request(role)
                .header("Authorization", "Bearer synthetic")
                .method("PATCH", HttpRequest.BodyPublishers.ofString(body))
                .build());

        assertThat(user.statusCode()).isEqualTo(503);
        assertThat(CAPTURED.get().body()).isEqualTo(body);
        assertThat(CAPTURED.get().target()).isEqualTo(role);
        assertThat(CAPTURED.get().headers().getFirst("Authorization")).isEqualTo("Bearer synthetic");

        assertThat(send(request(assignment).DELETE().build()).statusCode()).isEqualTo(503);
        assertThat(send(request(assignment).GET().build()).statusCode()).isEqualTo(404);
        assertThat(USER_CALLS.get() - userCalls).isEqualTo(1);
        assertThat(HOSPITAL_CALLS.get() - hospitalCalls).isEqualTo(1);
    }

    @Test
    void rejectsPrivateUnlistedAndNonCanonicalRoutesBeforeForwarding() throws Exception {
        int calls = USER_CALLS.get() + HOSPITAL_CALLS.get();
        for (String target : new String[] {"/internal/users", "/admin/users/id/role", "/actuator/health", "/v3/api-docs",
                "/api/v1/jwks/user", "/api/v1/hospital/technical/jwks", OUTPATIENT + "/future",
                OUTPATIENT + "/rooms/../rooms", OUTPATIENT + "/%72ooms", OUTPATIENT + "/rooms/"}) {
            assertThat(send(request(target).GET().build()).statusCode()).isEqualTo(404);
        }
        assertThat(send(request("/auth/login").GET().build()).statusCode()).isEqualTo(404);

        var preflight = send(request(OUTPATIENT + "/rooms")
                .header("Origin", "https://unrelated.example")
                .header("Access-Control-Request-Method", "GET")
                .method("OPTIONS", HttpRequest.BodyPublishers.noBody()).build());
        assertThat(preflight.statusCode()).isEqualTo(404);
        assertThat(preflight.headers().firstValue("Access-Control-Allow-Origin")).isEmpty();
        assertThat(preflight.headers().firstValue("Access-Control-Allow-Credentials")).isEmpty();
        assertThat(USER_CALLS.get() + HOSPITAL_CALLS.get()).isEqualTo(calls);
    }

    @Test
    void returnsGatewayTimeoutWithoutReplayingTheWrite() throws Exception {
        int calls = HOSPITAL_CALLS.get();
        var response = send(request(OUTPATIENT + "/cashier/visits/lookup?slow")
                .POST(HttpRequest.BodyPublishers.ofString("{}")).build());

        assertThat(response.statusCode()).isEqualTo(504);
        assertThat(response.body()).contains("GATEWAY_UPSTREAM_TIMEOUT");
        assertThat(HOSPITAL_CALLS.get() - calls).isEqualTo(1);
    }

    @Test
    void returnsGatewayUnavailableWhenUpstreamClosesWithoutAResponse() throws Exception {
        int calls = HOSPITAL_CALLS.get();
        var response = send(request(OUTPATIENT + "/cashier/visits/lookup?close")
                .POST(HttpRequest.BodyPublishers.ofString("{}")).build());

        assertThat(response.statusCode()).isEqualTo(502);
        assertThat(response.body()).contains("GATEWAY_UPSTREAM_UNAVAILABLE");
        assertThat(HOSPITAL_CALLS.get() - calls).isEqualTo(1);
    }

    private HttpRequest.Builder request(String path) {
        return HttpRequest.newBuilder(URI.create("http://127.0.0.1:" + port + path))
                .timeout(Duration.ofSeconds(10));
    }

    private static HttpResponse<String> send(HttpRequest request) throws Exception {
        return CLIENT.send(request, HttpResponse.BodyHandlers.ofString());
    }

    private static String origin(HttpServer server) {
        return "http://127.0.0.1:" + server.getAddress().getPort();
    }

    private static HttpServer startStub(AtomicInteger calls) {
        try {
            var server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
            server.setExecutor(STUB_EXECUTOR);
            server.createContext("/", exchange -> {
                calls.incrementAndGet();
                try (exchange) {
                    serve(exchange);
                }
            });
            server.start();
            return server;
        } catch (IOException exception) {
            throw new IllegalStateException(exception);
        }
    }

    private static void serve(HttpExchange exchange) throws IOException {
        String body = new String(exchange.getRequestBody().readAllBytes(), StandardCharsets.UTF_8);
        CAPTURED.set(new CapturedRequest(exchange.getRequestMethod(), exchange.getRequestURI().toString(),
                exchange.getRequestHeaders(), body));
        String query = exchange.getRequestURI().getRawQuery();
        if ("slow".equals(query)) {
            try {
                Thread.sleep(1_500);
            } catch (InterruptedException exception) {
                Thread.currentThread().interrupt();
            }
            return;
        }
        if ("close".equals(query)) {
            return;
        }
        if (exchange.getRequestURI().getPath().equals("/auth/logout")) {
            exchange.sendResponseHeaders(204, -1);
            return;
        }

        Headers response = exchange.getResponseHeaders();
        response.set("Content-Type", "application/json");
        response.set("WWW-Authenticate", "Bearer");
        response.set("Retry-After", "1");
        response.set("Connection", "X-Hop-Only");
        response.set("X-Hop-Only", "remove");
        response.set("Set-Cookie", "backend-session=synthetic");
        byte[] bytes = "{\"code\":\"TEST_BUSINESS_ERROR\"}".getBytes(StandardCharsets.UTF_8);
        exchange.sendResponseHeaders(503, bytes.length);
        exchange.getResponseBody().write(bytes);
    }

    private record CapturedRequest(String method, String target, Headers headers, String body) {
    }
}
