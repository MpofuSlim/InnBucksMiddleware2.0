package zw.co.innbucks.middleware.ratelimit;

import zw.co.innbucks.middleware.ratelimit.RateLimitProperties.Limit;

/**
 * Where the token buckets live. {@link PostgresRateLimitStore} (the default)
 * keeps them in the cell's database, so every copy of the middleware spends
 * from one bucket per key and a restart refills nothing;
 * {@link MemoryRateLimitStore} keeps them in this container, correct only while
 * the cell runs one copy. Chosen by {@code innbucks.cluster.shared-state}.
 */
public interface RateLimitStore {

    /** Take one token from {@code key}'s bucket, created full on first use. */
    RateLimitDecision tryConsume(String key, Limit limit);

    /** Forget buckets idle long enough to be full again. */
    void prune();
}
