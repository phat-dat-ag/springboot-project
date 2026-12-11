package com.hospitalmanagement.gateway;

import java.io.BufferedReader;
import java.io.IOException;
import java.io.InputStreamReader;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.Set;
import java.util.regex.Pattern;
import java.util.stream.Collectors;

final class PublicRoutes {

    private final Map<String, URI> upstreams;
    private final List<Route> routes;

    PublicRoutes(String userUrl, String hospitalUrl) {
        upstreams = Map.of("user", origin(userUrl), "hospital", origin(hospitalUrl));

        try (
                var reader = new BufferedReader(new InputStreamReader(
                        Objects.requireNonNull(
                                PublicRoutes.class.getResourceAsStream("/public-routes.txt")
                        ),
                        StandardCharsets.UTF_8
                ))
        ) {
            routes = reader.lines()
                    .filter(line -> !line.isBlank() && !line.startsWith("#"))
                    .map(this::parseRoute)
                    .toList();
        } catch (IOException exception) {
            throw new IllegalStateException(
                    "Cannot read the Gateway public route policy",
                    exception
            );
        }
    }

    Route match(String method, String rawPath) {
        String operation = "HEAD".equals(method) ? "GET" : method;

        return routes.stream()
                .filter(route -> route.methods().contains(operation) && route.path().matcher(rawPath).matches())
                .findFirst().orElse(null);
    }

    URI destination(Route route, String rawPath, String rawQuery) {
        return URI.create(upstreams.get(route.upstream()) + rawPath + (rawQuery == null ? "" : "?" + rawQuery));
    }

    private Route parseRoute(String line) {
        String[] parts = line.split(" ");

        if (parts.length != 3 || !upstreams.containsKey(parts[0]) || !parts[2].startsWith("/")) {
            throw new IllegalArgumentException("Invalid entry in the Gateway public route policy");
        }

        // Match the original path, with one unescaped segment per identifier.
        String expression = Arrays.stream(parts[2].split("/", -1))
                .map(segment -> segment.matches("\\{[A-Za-z][A-Za-z0-9]*}") ? "[A-Za-z0-9_-]+" : Pattern.quote(segment))
                .collect(Collectors.joining("/"));

        return new Route(parts[0], Set.of(parts[1].split(",")), Pattern.compile(expression));
    }

    private static URI origin(String value) {
        URI url = URI.create(value);

        if (!("http".equals(url.getScheme()) || "https".equals(url.getScheme()))
                || url.getHost() == null || url.getUserInfo() != null
                || !("".equals(url.getPath()) || "/".equals(url.getPath()))
                || url.getRawQuery() != null || url.getRawFragment() != null
                || url.getPort() == 0 || url.getPort() > 65535) {
            throw new IllegalArgumentException("Gateway upstreams must be HTTP(S) origins");
        }

        return URI.create(url.getScheme() + "://" + url.getRawAuthority());
    }

    record Route(String upstream, Set<String> methods, Pattern path) {
    }
}
