package zw.co.innbucks.middleware.ratelimit;

import com.github.benmanes.caffeine.cache.Cache;
import com.github.benmanes.caffeine.cache.Caffeine;
import com.github.benmanes.caffeine.cache.Expiry;
import com.github.benmanes.caffeine.cache.Ticker;
import io.github.bucket4j.Bandwidth;
import io.github.bucket4j.Bucket;
import io.github.bucket4j.ConsumptionProbe;
import zw.co.innbucks.middleware.ratelimit.RateLimitProperties.Limit;

import java.time.Duration;
import java.util.concurrent.TimeUnit;

/**
 * In-memory token buckets: one Bucket4j bucket per key, held in a Caffeine
 * cache that evicts idle keys and is capped in size, so the otherwise-unbounded
 * cardinality of client IPs + MSISDNs cannot grow the heap without limit.
 * Per container: with more than one copy in a cell every limit multiplies, and
 * every restart refills every bucket ({@link PostgresRateLimitStore} has
 * neither problem).
 *
 * <p>A bucket evicted while idle recreates FULL on next use. That is harmless
 * only once it would have refilled anyway, i.e. after an idle stretch at least
 * as long as its refill period. So each key is kept idle for its own window
 * or an hour, whichever is LONGER. A flat one-hour eviction silently turned
 * the KYC create budget (5 a day) into 5 per quiet hour, and would do the
 * same to any window an operator raises past an hour through the env.
 *
 * <p>That promise is bounded by the ONE shared size cap (100,000 keys, about
 * 45 MB at the ~475 bytes a key measured). Past it, Caffeine evicts by
 * frequency, and a day-long bucket touched a handful of times is exactly the
 * kind of key it drops — it comes back full.
 */
public class MemoryRateLimitStore implements RateLimitStore {

    /** The shortest idle time before a key may be evicted. */
    static final Duration MIN_IDLE = Duration.ofHours(1);

    /** Keeps {@link Duration#toNanos()} in range for an absurd configured window. */
    private static final Duration MAX_IDLE = Duration.ofDays(366);

    private final Cache<String, Held> buckets;

    /** A bucket and how long it may sit idle before eviction loses nothing. */
    private record Held(Bucket bucket, long idleNanos) {
    }

    public MemoryRateLimitStore() {
        this(Ticker.systemTicker());
    }

    MemoryRateLimitStore(Ticker ticker) {
        this.buckets = Caffeine.newBuilder()
                .expireAfter(new Expiry<String, Held>() {
                    @Override
                    public long expireAfterCreate(String key, Held held, long currentTime) {
                        return held.idleNanos();
                    }

                    @Override
                    public long expireAfterUpdate(String key, Held held, long currentTime, long currentDuration) {
                        return held.idleNanos();
                    }

                    @Override
                    public long expireAfterRead(String key, Held held, long currentTime, long currentDuration) {
                        return held.idleNanos();
                    }
                })
                .maximumSize(100_000)
                .ticker(ticker)
                .build();
    }

    @Override
    public RateLimitDecision tryConsume(String key, Limit limit) {
        Bucket bucket = buckets.get(key, k -> new Held(newBucket(limit), idleNanos(limit))).bucket();
        ConsumptionProbe probe = bucket.tryConsumeAndReturnRemaining(1);
        if (probe.isConsumed()) {
            return RateLimitDecision.allow();
        }
        long retryAfter = Math.max(1L, TimeUnit.NANOSECONDS.toSeconds(probe.getNanosToWaitForRefill()));
        return RateLimitDecision.deny(retryAfter);
    }

    @Override
    public void prune() {
        buckets.cleanUp();
    }

    private static long idleNanos(Limit limit) {
        Duration window = limit.refillPeriod();
        Duration idle = window.compareTo(MIN_IDLE) > 0 ? window : MIN_IDLE;
        return (idle.compareTo(MAX_IDLE) > 0 ? MAX_IDLE : idle).toNanos();
    }

    private static Bucket newBucket(Limit limit) {
        Bandwidth bandwidth = Bandwidth.builder()
                .capacity(limit.capacity())
                .refillGreedy(limit.capacity(), limit.refillPeriod())
                .build();
        return Bucket.builder().addLimit(bandwidth).build();
    }
}
