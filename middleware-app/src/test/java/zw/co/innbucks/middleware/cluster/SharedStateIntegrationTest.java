package zw.co.innbucks.middleware.cluster;

import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.context.annotation.Import;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;
import zw.co.innbucks.middleware.anomaly.AuthAnomalyProperties;
import zw.co.innbucks.middleware.anomaly.PostgresSprayStore;
import zw.co.innbucks.middleware.anomaly.SprayStore;
import zw.co.innbucks.middleware.ratelimit.PostgresRateLimitStore;
import zw.co.innbucks.middleware.ratelimit.RateLimitDecision;
import zw.co.innbucks.middleware.ratelimit.RateLimitProperties.Limit;
import zw.co.innbucks.middleware.support.PostgresTestContainer;

import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.Callable;
import java.util.concurrent.CyclicBarrier;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.atomic.AtomicBoolean;

import static org.assertj.core.api.Assertions.assertThat;

/**
 * The state two copies of the middleware share, against real Postgres: each
 * "copy" here is its own store or lock object over the one database, which is
 * all a second container is to these tables.
 */
@SpringBootTest
@Import(PostgresTestContainer.class)
class SharedStateIntegrationTest {

    @Autowired
    JdbcTemplate jdbcTemplate;

    @Autowired
    PlatformTransactionManager transactionManager;

    @Autowired
    ClusterProperties cluster;

    @BeforeEach
    void setUp() {
        jdbcTemplate.update("TRUNCATE job_lock, rate_limit_bucket, auth_spray_window, auth_spray_subject, auth_spray_block");
    }

    // ---- job lock ------------------------------------------------------------------------------------------------

    private JobLock copy(String node) {
        return new JobLock(jdbcTemplate, new ClusterProperties(ClusterProperties.SharedState.POSTGRES, node));
    }

    @Test
    void aJobRunsOnOneCopyAtATime() {
        JobLock a = copy("a");
        JobLock b = copy("b");
        AtomicBoolean secondRan = new AtomicBoolean();

        boolean ran = a.run("job", Duration.ofMinutes(5), Duration.ZERO,
                () -> secondRan.set(b.run("job", Duration.ofMinutes(5), Duration.ZERO, () -> { })));

        assertThat(ran).isTrue();
        assertThat(secondRan).isFalse();
        assertThat(b.run("job", Duration.ofMinutes(5), Duration.ZERO, () -> { }))
                .as("released at once when it is held for no minimum").isTrue();
    }

    @Test
    void aShortNightlyRunStaysHeldSoALateCopyDoesNotRunItAgain() {
        assertThat(copy("a").run("nightly", Duration.ofHours(1), Duration.ofMinutes(5), () -> { })).isTrue();
        assertThat(copy("b").run("nightly", Duration.ofHours(1), Duration.ofMinutes(5), () -> { })).isFalse();
        assertThat(jdbcTemplate.queryForObject("SELECT lock_until > now() + INTERVAL '4 minutes' FROM job_lock WHERE name = 'nightly'",
                Boolean.class)).isTrue();
    }

    @Test
    void aCopyThatDiedFreesTheJobWhenItsLockRunsOut() {
        jdbcTemplate.update("INSERT INTO job_lock (name, lock_until, locked_at, locked_by) VALUES ('job', now() - INTERVAL '1 second', "
                + "now() - INTERVAL '10 minutes', 'dead/1')");

        assertThat(copy("b").run("job", Duration.ofMinutes(5), Duration.ZERO, () -> { })).isTrue();
    }

    @Test
    void aJobThatFailsStillReleasesItsLock() {
        JobLock a = copy("a");
        try {
            a.run("job", Duration.ofMinutes(5), Duration.ZERO, () -> {
                throw new IllegalStateException("boom");
            });
        } catch (IllegalStateException expected) {
            // the job's own failure reaches the scheduler, as before
        }
        assertThat(copy("b").run("job", Duration.ofMinutes(5), Duration.ZERO, () -> { })).isTrue();
    }

    @Test
    void theCellRunsTheSharedStoresByDefault() {
        assertThat(cluster.shared()).isTrue();
        assertThat(cluster.nodeName()).isNotBlank();
    }

    // ---- rate limits ---------------------------------------------------------------------------------------------

    @Test
    void twoCopiesSpendFromOneBucket() {
        Limit threeAnHour = new Limit(3, Duration.ofHours(1));
        PostgresRateLimitStore a = new PostgresRateLimitStore(jdbcTemplate);
        PostgresRateLimitStore b = new PostgresRateLimitStore(jdbcTemplate);

        assertThat(a.tryConsume("k", threeAnHour).allowed()).isTrue();
        assertThat(b.tryConsume("k", threeAnHour).allowed()).isTrue();
        assertThat(a.tryConsume("k", threeAnHour).allowed()).isTrue();
        RateLimitDecision fourth = b.tryConsume("k", threeAnHour);

        assertThat(fourth.allowed()).isFalse();
        assertThat(fourth.retryAfterSeconds()).isBetween(1100L, 1200L);
        assertThat(a.tryConsume("other", threeAnHour).allowed()).as("another key has its own bucket").isTrue();
    }

    @Test
    void aBucketRefillsWithTime() {
        Limit twoAMinute = new Limit(2, Duration.ofMinutes(1));
        PostgresRateLimitStore store = new PostgresRateLimitStore(jdbcTemplate);
        store.tryConsume("k", twoAMinute);
        store.tryConsume("k", twoAMinute);
        assertThat(store.tryConsume("k", twoAMinute).allowed()).isFalse();

        jdbcTemplate.update("UPDATE rate_limit_bucket SET refilled_at = refilled_at - INTERVAL '31 seconds'");

        assertThat(store.tryConsume("k", twoAMinute).allowed()).as("half a minute refills one of two").isTrue();
        assertThat(store.tryConsume("k", twoAMinute).allowed()).isFalse();
    }

    @Test
    void racingCopiesNeverSpendMoreThanTheBucketHolds() throws Exception {
        Limit five = new Limit(5, Duration.ofHours(1));
        int callers = 24;
        CyclicBarrier start = new CyclicBarrier(callers);
        ExecutorService pool = Executors.newFixedThreadPool(callers);
        try {
            List<Future<Boolean>> results = new ArrayList<>();
            for (int i = 0; i < callers; i++) {
                PostgresRateLimitStore copy = new PostgresRateLimitStore(jdbcTemplate);
                Callable<Boolean> call = () -> {
                    start.await();
                    return copy.tryConsume("race", five).allowed();
                };
                results.add(pool.submit(call));
            }
            int allowed = 0;
            for (Future<Boolean> result : results) {
                allowed += result.get() ? 1 : 0;
            }
            assertThat(allowed).isEqualTo(5);
        } finally {
            pool.shutdownNow();
        }
    }

    @Test
    void idleBucketsArePrunedAndALongKeyIsStoredAsItsHash() {
        PostgresRateLimitStore store = new PostgresRateLimitStore(jdbcTemplate);
        store.tryConsume("x".repeat(400), new Limit(1, Duration.ofMinutes(1)));
        assertThat(jdbcTemplate.queryForObject("SELECT bucket_key FROM rate_limit_bucket", String.class)).startsWith("sha256:");

        jdbcTemplate.update("UPDATE rate_limit_bucket SET idle_until = now() - INTERVAL '1 second'");
        store.prune();

        assertThat(jdbcTemplate.queryForObject("SELECT count(*) FROM rate_limit_bucket", Integer.class)).isZero();
    }

    // ---- credential spray ----------------------------------------------------------------------------------------

    private PostgresSprayStore sprayCopy() {
        AuthAnomalyProperties properties = new AuthAnomalyProperties(true, Duration.ofMinutes(15), 3, 5, Duration.ofMinutes(15), true,
                0, 0);
        return new PostgresSprayStore(properties, jdbcTemplate, new TransactionTemplate(transactionManager));
    }

    @Test
    void twoCopiesCountOneSourcesAccountsTogetherAndEachAlarmFiresOnce() {
        SprayStore a = sprayCopy();
        SprayStore b = sprayCopy();
        Instant now = Instant.now();

        assertThat(a.track("203.0.113.7", "s1", now).distinct()).isEqualTo(1);
        assertThat(b.track("203.0.113.7", "s1", now).distinct()).as("the same account counts once").isEqualTo(1);
        assertThat(b.track("203.0.113.7", "s2", now).crossedAlert()).isFalse();
        SprayStore.Tracked third = a.track("203.0.113.7", "s3", now);
        assertThat(third.crossedAlert()).isTrue();
        assertThat(b.track("203.0.113.7", "s4", now).crossedAlert()).as("alerted once per window").isFalse();
        SprayStore.Tracked fifth = b.track("203.0.113.7", "s5", now);
        assertThat(fifth.crossedBlock()).isTrue();
        assertThat(a.track("203.0.113.7", "s6", now).crossedBlock()).isFalse();

        assertThat(a.remainingBlockSeconds("203.0.113.7", now)).isBetween(800L, 900L);
        assertThat(b.remainingBlockSeconds("203.0.113.7", now)).as("blocked on every copy").isPositive();
        assertThat(a.remainingBlockSeconds("198.51.100.1", now)).isZero();
        assertThat(a.blockedSources(now)).isEqualTo(1);
    }

    @Test
    void aNewWindowStartsCountingAgain() {
        SprayStore store = sprayCopy();
        Instant now = Instant.now();
        store.track("203.0.113.8", "s1", now);
        store.track("203.0.113.8", "s2", now);
        jdbcTemplate.update("UPDATE auth_spray_window SET window_start = window_start - INTERVAL '16 minutes'");

        SprayStore.Tracked next = store.track("203.0.113.8", "s3", now);

        assertThat(next.distinct()).isEqualTo(1);
        store.prune();
        assertThat(jdbcTemplate.queryForObject("SELECT count(*) FROM auth_spray_subject", Integer.class))
                .as("the old window's accounts are kept until two windows have passed").isEqualTo(3);
    }

    @Test
    void racingCopiesBlockASourceExactlyOnce() throws Exception {
        int callers = 12;
        CyclicBarrier start = new CyclicBarrier(callers);
        ExecutorService pool = Executors.newFixedThreadPool(callers);
        try {
            List<Future<SprayStore.Tracked>> results = new ArrayList<>();
            for (int i = 0; i < callers; i++) {
                SprayStore copy = sprayCopy();
                String subject = "s" + i;
                results.add(pool.submit(() -> {
                    start.await();
                    return copy.track("203.0.113.9", subject, Instant.now());
                }));
            }
            int alerts = 0;
            int blocks = 0;
            for (Future<SprayStore.Tracked> result : results) {
                alerts += result.get().crossedAlert() ? 1 : 0;
                blocks += result.get().crossedBlock() ? 1 : 0;
            }
            assertThat(alerts).isEqualTo(1);
            assertThat(blocks).isEqualTo(1);
            assertThat(jdbcTemplate.queryForObject("SELECT count(*) FROM auth_spray_subject WHERE source = '203.0.113.9'",
                    Integer.class)).isEqualTo(callers);
        } finally {
            pool.shutdownNow();
        }
    }
}
