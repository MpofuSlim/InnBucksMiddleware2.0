package zw.co.innbucks.middleware.ratelimit;

import org.springframework.jdbc.core.JdbcTemplate;
import zw.co.innbucks.middleware.ratelimit.RateLimitProperties.Limit;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.time.Duration;
import java.util.HexFormat;

/**
 * Token buckets in the cell's database, one row per key, shared by every copy
 * of the middleware. Each decision is ONE upsert: the row is created full (less
 * the token taken), or refilled for the time since it was last touched (at
 * capacity / refill period, capped at capacity) and a token taken only if one
 * is there. The row lock the upsert takes serialises two copies spending the
 * same key, so a limit holds exactly across copies. Times are the database's,
 * so the copies' clocks never have to agree.
 *
 * <p>Inside a caller's transaction (an OTP request) the spend commits or rolls
 * back with it: a code that failed to send costs no allowance, and two
 * requests for the same number wait on each other until the first is done. A
 * database error is the caller's error, as for any of its other statements; it
 * is never read as "allowed".
 *
 * <p>A row is kept until its bucket would be full again (its refill period
 * after the last call, at least a minute) and then pruned by
 * {@code ScheduledJobs}; a key used again after that starts full, which is what
 * it would hold anyway.
 */
public class PostgresRateLimitStore implements RateLimitStore {

    private static final String REFILLED = "LEAST(?::float8, b.tokens + GREATEST(0, EXTRACT(EPOCH FROM now() - b.refilled_at)::float8) * ?::float8)";

    static final String CONSUME = "INSERT INTO rate_limit_bucket AS b (bucket_key, tokens, refilled_at, idle_until, consumed) "
            + "VALUES (?, ?::float8 - 1, now(), now() + ? * INTERVAL '1 millisecond', true) "
            + "ON CONFLICT (bucket_key) DO UPDATE SET "
            + "tokens = CASE WHEN " + REFILLED + " >= 1 THEN " + REFILLED + " - 1 ELSE " + REFILLED + " END, "
            + "consumed = " + REFILLED + " >= 1, "
            + "refilled_at = GREATEST(b.refilled_at, now()), "
            + "idle_until = now() + ? * INTERVAL '1 millisecond' "
            + "RETURNING consumed, tokens";

    static final String PRUNE = "DELETE FROM rate_limit_bucket WHERE idle_until < now()";

    /** The longest key stored as is; a longer one is stored as its SHA-256. */
    static final int MAX_KEY = 255;

    private final JdbcTemplate jdbcTemplate;

    public PostgresRateLimitStore(JdbcTemplate jdbcTemplate) {
        this.jdbcTemplate = jdbcTemplate;
    }

    @Override
    public RateLimitDecision tryConsume(String key, Limit limit) {
        double capacity = limit.capacity();
        double perSecond = perSecond(limit);
        long idleMillis = idle(limit).toMillis();
        return jdbcTemplate.queryForObject(CONSUME, (rs, row) -> {
            if (rs.getBoolean("consumed")) {
                return RateLimitDecision.allow();
            }
            return RateLimitDecision.deny(retryAfterSeconds(rs.getDouble("tokens"), perSecond));
        }, storedKey(key), capacity, idleMillis,
                capacity, perSecond, capacity, perSecond, capacity, perSecond,
                capacity, perSecond,
                idleMillis);
    }

    @Override
    public void prune() {
        jdbcTemplate.update(PRUNE);
    }

    static double perSecond(Limit limit) {
        double seconds = Math.max(0.001, limit.refillPeriod().toMillis() / 1000.0);
        return limit.capacity() / seconds;
    }

    /** Whole seconds until a token is there again, at least one. */
    static long retryAfterSeconds(double tokens, double perSecond) {
        double missing = Math.max(0.0, 1.0 - tokens);
        return Math.max(1L, (long) Math.ceil(missing / perSecond));
    }

    static Duration idle(Limit limit) {
        Duration period = limit.refillPeriod();
        return period.compareTo(Duration.ofMinutes(1)) < 0 ? Duration.ofMinutes(1) : period;
    }

    static String storedKey(String key) {
        if (key.length() <= MAX_KEY) {
            return key;
        }
        try {
            return "sha256:" + HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(key.getBytes(StandardCharsets.UTF_8)));
        } catch (NoSuchAlgorithmException impossible) {
            throw new IllegalStateException("SHA-256 unavailable", impossible);
        }
    }
}
