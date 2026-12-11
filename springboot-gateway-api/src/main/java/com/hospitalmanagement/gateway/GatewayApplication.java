package com.hospitalmanagement.gateway;

import java.time.Duration;

import org.apache.hc.client5.http.config.ConnectionConfig;
import org.apache.hc.client5.http.config.RequestConfig;
import org.apache.hc.client5.http.impl.classic.CloseableHttpClient;
import org.apache.hc.client5.http.impl.classic.HttpClients;
import org.apache.hc.client5.http.impl.io.PoolingHttpClientConnectionManagerBuilder;
import org.apache.hc.core5.util.Timeout;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.boot.web.servlet.FilterRegistrationBean;
import org.springframework.context.annotation.Bean;
import org.springframework.core.Ordered;

@SpringBootApplication
public class GatewayApplication {

    public static void main(String[] args) {
        SpringApplication.run(GatewayApplication.class, args);
    }

    @Bean
    public CloseableHttpClient upstreamClient(
            @Value("${gateway.connect-timeout}") Duration connect,
            @Value("${gateway.response-timeout}") Duration response
    ) {
        Timeout connectTimeout = timeout(connect);
        Timeout responseTimeout = timeout(response);

        var connections = PoolingHttpClientConnectionManagerBuilder.create()
                .setDefaultConnectionConfig(ConnectionConfig.custom()
                        .setConnectTimeout(connectTimeout)
                        .setSocketTimeout(responseTimeout)
                        .build())
                .setMaxConnTotal(64)
                .setMaxConnPerRoute(32)
                .build();

        return HttpClients.custom()
                .setConnectionManager(connections)
                .setDefaultRequestConfig(RequestConfig.custom()
                        .setConnectionRequestTimeout(connectTimeout)
                        .setResponseTimeout(responseTimeout)
                        .setAuthenticationEnabled(false)
                        .build())
                .disableAutomaticRetries()
                .disableRedirectHandling()
                .disableCookieManagement()
                .disableContentCompression()
                .build();
    }

    @Bean
    public FilterRegistrationBean<GatewayProxy> gatewayProxy(
            CloseableHttpClient upstreamClient,
            @Value("${gateway.user-base-url}") String userUrl,
            @Value("${gateway.hospital-base-url}") String hospitalUrl,
            @Value("${server.port}") int publicPort,
            @Value("${management.server.port}") int managementPort
    ) {
        if (publicPort == managementPort) {
            throw new IllegalArgumentException(
                    "Gateway public and management listeners must use different ports"
            );
        }

        var registration = new FilterRegistrationBean<>(
                new GatewayProxy(
                        upstreamClient,
                        new PublicRoutes(userUrl, hospitalUrl),
                        managementPort
                )
        );

        registration.setOrder(Ordered.HIGHEST_PRECEDENCE);

        return registration;
    }

    private static Timeout timeout(Duration duration) {
        if (
                duration.toMillis() < 1
                        || duration.compareTo(Duration.ofMinutes(2)) > 0
        ) {
            throw new IllegalArgumentException(
                    "Gateway timeouts must be between 1ms and 2m"
            );
        }

        return Timeout.ofMilliseconds(duration.toMillis());
    }
}
