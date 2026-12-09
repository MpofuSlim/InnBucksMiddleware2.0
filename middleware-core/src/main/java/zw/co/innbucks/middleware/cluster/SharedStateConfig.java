package zw.co.innbucks.middleware.cluster;

import lombok.extern.slf4j.Slf4j;
import org.springframework.boot.context.properties.EnableConfigurationProperties;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;
import zw.co.innbucks.middleware.anomaly.AuthAnomalyProperties;
import zw.co.innbucks.middleware.anomaly.MemorySprayStore;
import zw.co.innbucks.middleware.anomaly.PostgresSprayStore;
import zw.co.innbucks.middleware.anomaly.SprayStore;
import zw.co.innbucks.middleware.ratelimit.MemoryRateLimitStore;
import zw.co.innbucks.middleware.ratelimit.PostgresRateLimitStore;
import zw.co.innbucks.middleware.ratelimit.RateLimitStore;

/**
 * Picks where the rate-limit buckets and the spray detector's state live, from
 * {@code innbucks.cluster.shared-state}: the cell's database (the default, so
 * the cell can run more than one copy) or this container's memory.
 */
@Slf4j
@Configuration
@EnableConfigurationProperties({ClusterProperties.class, AuthAnomalyProperties.class})
public class SharedStateConfig {

    @Bean
    RateLimitStore rateLimitStore(ClusterProperties cluster, JdbcTemplate jdbcTemplate) {
        if (cluster.shared()) {
            log.info("Rate limits are kept in the database: one limit across every copy of the middleware (node {})",
                    cluster.nodeName());
            return new PostgresRateLimitStore(jdbcTemplate);
        }
        log.warn("Rate limits are kept in this container's memory (innbucks.cluster.shared-state=memory): correct only while "
                + "the cell runs ONE copy of the middleware, and every restart refills every bucket.");
        return new MemoryRateLimitStore();
    }

    @Bean
    SprayStore sprayStore(ClusterProperties cluster, AuthAnomalyProperties anomaly, JdbcTemplate jdbcTemplate,
                          PlatformTransactionManager transactionManager) {
        if (cluster.shared()) {
            return new PostgresSprayStore(anomaly, jdbcTemplate, new TransactionTemplate(transactionManager));
        }
        return new MemorySprayStore(anomaly);
    }
}
