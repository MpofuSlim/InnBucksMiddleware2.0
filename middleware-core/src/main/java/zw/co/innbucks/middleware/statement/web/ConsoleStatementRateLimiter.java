package zw.co.innbucks.middleware.statement.web;

import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.stereotype.Component;
import zw.co.innbucks.middleware.ratelimit.MemoryRateLimitStore;
import zw.co.innbucks.middleware.ratelimit.RateLimitProperties.Limit;
import zw.co.innbucks.middleware.ratelimit.RateLimitStore;
import zw.co.innbucks.middleware.statement.StatementProperties;

import java.time.Duration;

/**
 * Per-source throttle for the console statement endpoint — which forwards
 * whatever Basic credential it is handed to Fineract for verification, and
 * would otherwise be a convenient operator-password oracle: an attacker could
 * spray credentials through us at whatever rate we accept. The default 30/min
 * per source is generous for humans printing statements and useless for a
 * spray; a busy branch behind one NAT can raise it per cell
 * ({@code innbucks.statement.console-requests-per-minute}) — the keying stays
 * per-ADDRESS regardless, because a per-operator budget would let a spray
 * widen itself by rotating usernames.
 *
 * <p>Its buckets live in the same {@link RateLimitStore} as every other limit
 * (the cell's database by default, shared by every copy of the middleware),
 * under keys of their own. Deliberately NOT wired into
 * {@code RateLimitProperties}' fixed bucket set or its master switch — this
 * endpoint is not an auth endpoint and its budget has no reason to move with
 * theirs.
 */
@Component
public class ConsoleStatementRateLimiter {

    private final RateLimitStore store;
    private final Limit limit;

    @Autowired
    public ConsoleStatementRateLimiter(StatementProperties properties, RateLimitStore store) {
        this.store = store;
        this.limit = new Limit(properties.consoleRequestsPerMinute(), Duration.ofMinutes(1));
    }

    /** In-memory buckets, for tests that build the controller by hand. */
    public ConsoleStatementRateLimiter(StatementProperties properties) {
        this(properties, new MemoryRateLimitStore());
    }

    /** True if this source may proceed; false = answer 429. */
    public boolean tryConsume(String source) {
        return store.tryConsume("console-statement:" + source, limit).allowed();
    }
}
