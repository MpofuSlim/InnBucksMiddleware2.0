package zw.co.innbucks.middleware.ratelimit;

import com.github.benmanes.caffeine.cache.Ticker;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.stereotype.Service;
import zw.co.innbucks.middleware.ratelimit.RateLimitProperties.Limit;

import java.util.UUID;

/**
 * The token-bucket limiter every limited endpoint goes through. The buckets
 * live in a {@link RateLimitStore}: the cell's database by default, so every
 * copy of the middleware enforces one limit and a restart refills nothing, or
 * this container's memory ({@code innbucks.cluster.shared-state=memory}).
 * {@code innbucks.rate-limit.enabled} stays the master switch.
 */
@Service
public class RateLimiterService {

    private final RateLimitProperties properties;
    private final RateLimitStore store;

    @Autowired
    public RateLimiterService(RateLimitProperties properties, RateLimitStore store) {
        this.properties = properties;
        this.store = store;
    }

    /** In-memory buckets, for tests and tools that build the limiter by hand. */
    public RateLimiterService(RateLimitProperties properties) {
        this(properties, new MemoryRateLimitStore());
    }

    RateLimiterService(RateLimitProperties properties, Ticker ticker) {
        this(properties, new MemoryRateLimitStore(ticker));
    }

    /**
     * Consume one token for {@code key} against {@code limit}. When the feature
     * is disabled this is a no-op that always allows, so callers may pass a
     * {@code null} limit (e.g. the test profile leaves limits unset).
     */
    public RateLimitDecision tryConsume(String key, Limit limit) {
        if (!properties.enabled()) {
            return RateLimitDecision.allow();
        }
        return store.tryConsume(key, limit);
    }

    /**
     * Per-MSISDN guard for OTP requests (SMS-flood control). Throws so the
     * caller aborts before any DB write or SMS dispatch. Key on the already
     * normalized MSISDN so {@code 07..}, {@code +254..} and {@code 254..}
     * variants of the same number share one bucket.
     */
    public void enforceMsisdnOtpRequest(String normalizedMsisdn) {
        RateLimitDecision decision = tryConsume("msisdn:otp-request:" + normalizedMsisdn,
                properties.msisdnOtpRequest());
        if (!decision.allowed()) {
            throw new RateLimitExceededException(decision.retryAfterSeconds());
        }
    }

    /**
     * Per-CUSTOMER guard for step-up approval SMS. Keyed on the authenticated
     * customer, NOT the number: the per-number OTP bucket is spendable by
     * strangers through the public PIN-reset request, and a stranger must not
     * be able to block the owner's high-value payments.
     */
    public void enforceCustomerStepUpRequest(UUID customerId) {
        enforce("customer:stepup-otp:" + customerId, properties.customerStepUpRequest());
    }

    /** Per-CUSTOMER request budget on the money-movement endpoints. */
    public void enforceCustomerPayment(UUID customerId) {
        enforce("customer:payment:" + customerId, properties.customerPayment());
    }

    /**
     * Throwing form of {@link #tryConsume}. A {@code null} limit (the key
     * missing from configuration) allows rather than failing every request
     * with a NullPointerException — the shipped application.yaml always sets
     * one.
     */
    private void enforce(String key, Limit limit) {
        if (!properties.enabled() || limit == null) {
            return;
        }
        RateLimitDecision decision = tryConsume(key, limit);
        if (!decision.allowed()) {
            throw new RateLimitExceededException(decision.retryAfterSeconds());
        }
    }
}
