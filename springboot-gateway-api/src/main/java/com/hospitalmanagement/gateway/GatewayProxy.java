package com.hospitalmanagement.gateway;

import java.io.IOException;
import java.net.SocketTimeoutException;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.Collections;
import java.util.Locale;
import java.util.Set;
import java.util.UUID;
import java.util.regex.Pattern;
import java.util.stream.Collectors;
import java.util.stream.Stream;

import jakarta.servlet.FilterChain;
import jakarta.servlet.ServletException;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import org.apache.hc.client5.http.classic.methods.HttpUriRequestBase;
import org.apache.hc.client5.http.impl.classic.CloseableHttpClient;
import org.apache.hc.core5.http.ConnectionRequestTimeoutException;
import org.apache.hc.core5.http.Header;
import org.apache.hc.core5.http.io.entity.InputStreamEntity;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.web.filter.OncePerRequestFilter;

final class GatewayProxy extends OncePerRequestFilter {

    private static final Logger LOG = LoggerFactory.getLogger(GatewayProxy.class);
    private static final String CORRELATION_HEADER = "X-Correlation-ID";
    private static final Pattern CORRELATION_ID = Pattern.compile("[A-Za-z0-9][A-Za-z0-9._-]{0,63}");
    private static final Set<String> REQUEST_HEADERS = Set.of(
            "accept", "accept-encoding", "accept-language", "authorization", "content-type",
            "content-encoding", "idempotency-key", "traceparent", "tracestate");
    private static final Set<String> BLOCKED_RESPONSE_HEADERS = Set.of(
            "connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "proxy-connection",
            "te", "trailer", "transfer-encoding", "upgrade", "set-cookie", "set-cookie2",
            "x-correlation-id");

    private final CloseableHttpClient client;
    private final PublicRoutes routes;
    private final int managementPort;

    GatewayProxy(CloseableHttpClient client, PublicRoutes routes, int managementPort) {
        this.client = client;
        this.routes = routes;
        this.managementPort = managementPort;
    }

    @Override
    protected void doFilterInternal(
            HttpServletRequest request,
            HttpServletResponse response,
            FilterChain chain
    ) throws IOException, ServletException {
        if (request.getLocalPort() == managementPort) {
            chain.doFilter(request, response);
            return;
        }

        Set<String> connectionOptions = connectionOptions(
                Collections.list(request.getHeaders("Connection")).stream()
        );
        String suppliedId = request.getHeader(CORRELATION_HEADER);
        String correlationId = suppliedId != null
                && CORRELATION_ID.matcher(suppliedId).matches()
                && !connectionOptions.contains("x-correlation-id")
                ? suppliedId
                : UUID.randomUUID().toString();

        response.setHeader(CORRELATION_HEADER, correlationId);

        String path = request.getRequestURI();

        PublicRoutes.Route route = routes.match(request.getMethod(), path);

        if (route == null) {
            gatewayError(
                    request,
                    response,
                    404,
                    "GATEWAY_ROUTE_NOT_FOUND"
            );

            return;
        }

        URI destination;

        try {
            destination = routes.destination(route, path, request.getQueryString());

            if (destination.getRawFragment() != null) {
                throw new IllegalArgumentException("Unexpected HTTP fragment");
            }
        } catch (IllegalArgumentException exception) {
            gatewayError(
                    request,
                    response,
                    400,
                    "GATEWAY_INVALID_REQUEST_TARGET"
            );

            return;
        }

        var outgoing = new HttpUriRequestBase(request.getMethod(), destination);

        copyRequestHeaders(request, outgoing, connectionOptions);
        outgoing.setHeader(CORRELATION_HEADER, correlationId);
        outgoing.setHeader("Via", "1.1 hospital-gateway-api");

        if (
                request.getContentLengthLong() > 0
                        || request.getHeader("Transfer-Encoding") != null
        ) {
            outgoing.setEntity(new InputStreamEntity(
                            request.getInputStream(),
                            request.getContentLengthLong(),
                            null
                    )
            );
        }

        try {
            client.execute(outgoing, received -> {
                response.setStatus(received.getCode());
                copyResponseHeaders(received.getHeaders(), response);
                response.addHeader("Via", "1.1 hospital-gateway-api");

                var entity = received.getEntity();

                if (entity != null) {
                    entity.getContent().transferTo(response.getOutputStream());
                }

                return null;
            });
        } catch (SocketTimeoutException | ConnectionRequestTimeoutException exception) {
            LOG.warn("Gateway upstream timeout service={}", route.upstream());

            exchangeError(
                    request,
                    response,
                    correlationId,
                    504,
                    "GATEWAY_UPSTREAM_TIMEOUT"
            );
        } catch (IOException exception) {
            LOG.warn("Gateway upstream exchange failed service={}", route.upstream());

            exchangeError(
                    request,
                    response,
                    correlationId,
                    502,
                    "GATEWAY_UPSTREAM_UNAVAILABLE"
            );
        }
    }

    private static void copyRequestHeaders(
            HttpServletRequest request,
            HttpUriRequestBase outgoing,
            Set<String> connectionOptions
    ) {
        for (String name : Collections.list(request.getHeaderNames())) {
            String lowerName = name.toLowerCase(Locale.ROOT);

            if (REQUEST_HEADERS.contains(lowerName) && !connectionOptions.contains(lowerName)) {
                for (String value : Collections.list(request.getHeaders(name))) {
                    outgoing.addHeader(name, value);
                }
            }
        }
    }

    private static void copyResponseHeaders(
            Header[] headers,
            HttpServletResponse response
    ) {
        Set<String> connectionOptions = connectionOptions(Arrays.stream(headers)
                .filter(header -> "Connection".equalsIgnoreCase(header.getName()))
                .map(Header::getValue));

        for (Header header : headers) {
            String name = header.getName().toLowerCase(Locale.ROOT);

            if (!BLOCKED_RESPONSE_HEADERS.contains(name)
                    && !connectionOptions.contains(name)
                    && !name.startsWith("access-control-")
            ) {
                response.addHeader(header.getName(), header.getValue());
            }
        }
    }

    private static Set<String> connectionOptions(Stream<String> values) {
        return values.flatMap(value -> Stream.of(value.split(",")))
                .map(value -> value.trim().toLowerCase(Locale.ROOT))
                .collect(Collectors.toSet());
    }

    private static void gatewayError(
            HttpServletRequest request,
            HttpServletResponse response,
            int status,
            String code
    ) throws IOException {
        response.setStatus(status);
        response.setHeader("Cache-Control", "no-store");
        response.setContentType("application/json");

        if (!"HEAD".equals(request.getMethod())) {
            String body = "{\"success\":false,\"code\":\"" + code + "\"}";

            response.getOutputStream().write(body.getBytes(StandardCharsets.UTF_8));
        }
    }

    private static void exchangeError(
            HttpServletRequest request,
            HttpServletResponse response,
            String correlationId,
            int status,
            String code
    ) throws IOException {
        if (response.isCommitted()) {
            throw new IOException("Gateway HTTP exchange interrupted");
        }

        response.reset();
        response.setHeader(CORRELATION_HEADER, correlationId);
        gatewayError(request, response, status, code);
    }
}
