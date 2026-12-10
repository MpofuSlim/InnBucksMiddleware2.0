package zw.co.innbucks.middleware.anomaly;

import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.Gauge;
import io.micrometer.core.instrument.MeterRegistry;
import jakarta.annotation.PostConstruct;
import jakarta.annotation.PreDestroy;
import jakarta.servlet.http.HttpServletRequest;
import lombok.extern.slf4j.Slf4j;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.context.properties.EnableConfigurationProperties;
import org.springframework.stereotype.Component;
import org.springframework.transaction.support.TransactionSynchronizationManager;
import org.springframework.web.context.request.RequestContextHolder;
import org.springframework.web.context.request.ServletRequestAttributes;
import zw.co.innbucks.middleware.audit.AuditAction;
import zw.co.innbucks.middleware.audit.AuditOutcome;
import zw.co.innbucks.middleware.audit.AuditService;
import zw.co.innbucks.middleware.ratelimit.ClientIpResolver;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.time.Clock;
import java.util.HexFormat;
import java.util.Map;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;

/**
 * Catches the brute-force shape that every other control in this service is
 * blind to: <b>one source trying a few PINs against very many different
 * accounts</b>.
 *
 * <p>The existing defences are all scoped to a single victim or a single
 * address, and a spray defeats both by construction. Per-account lockout fires
 * at seven failures — so an attacker simply stops at five and moves to the next
 * number, and no account ever locks. The per-IP bucket allows fifteen logins a
 * minute — which is 21,600 attempts a day from one address, every one of them
 * "under the limit". Five attempts each against ten thousand MSISDNs is,
 * today, completely invisible: no lock, no 429, nothing but a scattering of
 * ordinary-looking failures. This class is what sees it.
 *
 * <p><b>The signal is distinct accounts per source, never attempt count</b> —
 * see {@link AuthAnomalyProperties} for why that distinction is what makes
 * automatic blocking safe behind NAT.
 *
 * <p><b>Nothing here may break authentication.</b> Every entry point is
 * wrapped: a detector that throws would turn a monitoring bug into a total
 * sign-in outage, which is a far worse failure than the attack it watches for.
 * It fails open, loudly.
 *
 * <p>Accounts are held as hashes rather than MSISDNs. The value is ephemeral
 * and never persisted, so this is not the keyed-HMAC case the storage rules
 * cover — it simply keeps a heap dump from yielding a tidy list of which
 * customers an attacker was working through.
 *
 * <p>Its state lives in a {@link SprayStore}: the cell's database by default,
 * so every copy of the middleware counts ALL the traffic and a block holds on
 * every copy. A failure is recorded inline, so the block is in place before
 * the source's next request; but one reported from inside a transaction (an
 * OTP check) is recorded off the request thread instead (bounded queue,
 * dropped and counted when full), so recording never joins, slows or breaks
 * the caller's transaction. With {@code innbucks.cluster.shared-state=memory}
 * it is per copy and always inline, as before.
 *
 * <p>Watch {@code innbucks.auth.failures} for the rate (Prometheus alerts on
 * the spike; see {@code deploy/prometheus/auth-anomaly-alerts.yml}) and
 * {@code innbucks.auth.spray.detected} for confirmed sprays.
 */
@Slf4j
@Component
@EnableConfigurationProperties(AuthAnomalyProperties.class)
public class AuthAnomalyDetector {

    private final AuthAnomalyProperties properties;
    private final ClientIpResolver clientIpResolver;
    private final AuditService auditService;
    private final MeterRegistry meterRegistry;
    private final Clock clock;

    private final SprayStore store;

    /** Records failures reported inside a transaction when the store is the database; null when it is memory. */
    private final ThreadPoolExecutor recorder;
    private final Counter recordsDropped;

    /** State in this container's memory, recorded inline: for tests that build the detector by hand. */
    public AuthAnomalyDetector(AuthAnomalyProperties properties,
                               ClientIpResolver clientIpResolver,
                               AuditService auditService,
                               MeterRegistry meterRegistry,
                               Clock clock) {
        this(properties, clientIpResolver, auditService, meterRegistry, clock, new MemorySprayStore(properties));
    }

    @Autowired
    public AuthAnomalyDetector(AuthAnomalyProperties properties,
                               ClientIpResolver clientIpResolver,
                               AuditService auditService,
                               MeterRegistry meterRegistry,
                               Clock clock,
                               SprayStore store) {
        this.properties = properties;
        this.clientIpResolver = clientIpResolver;
        this.auditService = auditService;
        this.meterRegistry = meterRegistry;
        this.clock = clock;
        this.store = store;
        this.recorder = store.recordsOffThread() ? recorder() : null;
        this.recordsDropped = Counter.builder("innbucks.auth.spray.records_dropped")
                .description("Failed sign-ins the spray detector could not record because its queue was full")
                .register(meterRegistry);
        Gauge.builder("innbucks.auth.spray.blocked_sources", this, AuthAnomalyDetector::blockedSources)
                .description("Source addresses currently blocked from the auth endpoints for credential spraying")
                .register(meterRegistry);
    }

    private static ThreadPoolExecutor recorder() {
        return new ThreadPoolExecutor(2, 2, 0L, TimeUnit.MILLISECONDS, new ArrayBlockingQueue<>(10_000),
                runnable -> {
                    Thread thread = new Thread(runnable, "spray-recorder");
                    thread.setDaemon(true);
                    return thread;
                }, new ThreadPoolExecutor.AbortPolicy());
    }

    @PreDestroy
    void stop() {
        if (recorder != null) {
            recorder.shutdown();
        }
    }

    private double blockedSources() {
        try {
            return store.blockedSources(clock.instant());
        } catch (RuntimeException ex) {
            return Double.NaN;
        }
    }

    @PostConstruct
    void announce() {
        if (!properties.enabled()) {
            log.warn("Credential-spray detection is DISABLED — a source trying a few PINs across many "
                    + "accounts will not be detected or blocked.");
            return;
        }
        log.info("Credential-spray detection active: alert at {} distinct accounts per source per {}, "
                        + "{} at {} (block {}).",
                properties.distinctSubjectsAlert(), properties.window(),
                properties.blockEnabled() ? "block" : "observe-only (blocking off)",
                properties.distinctSubjectsBlock(), properties.blockDuration());
    }

    /**
     * Report one failed authentication. {@code subject} is the account the
     * attempt targeted — the normalised MSISDN — regardless of whether that
     * account exists, because attempts against numbers that are NOT registered
     * are exactly the enumeration half of the attack.
     *
     * <p>Never throws.
     */
    public void recordFailure(AuthFailureKind kind, String subject) {
        // The counter is emitted even when tracking is off: it is the raw signal
        // Prometheus alerts on, and it costs nothing.
        failureCounter(kind).increment();
        if (!properties.enabled() || subject == null || subject.isBlank()) {
            return;
        }
        try {
            HttpServletRequest request = currentRequest();
            if (request == null) {
                return;
            }
            String source = clientIpResolver.resolve(request);
            String subjectHash = hash(subject);
            if (recorder != null && TransactionSynchronizationManager.isActualTransactionActive()) {
                recordOffThread(source, kind, subjectHash);
            } else {
                track(source, kind, subjectHash);
            }
        } catch (RuntimeException ex) {
            // Fail open: watching sign-ins must never be able to stop them.
            log.warn("Credential-spray detection skipped for a {} failure: {}", kind, ex.toString());
        }
    }

    /** True while this source is serving out a spray block. Never throws. */
    public boolean isBlocked(String clientIp) {
        if (!properties.enabled() || !properties.blockEnabled() || clientIp == null) {
            return false;
        }
        try {
            return remainingBlockSeconds(clientIp) > 0;
        } catch (RuntimeException ex) {
            log.warn("Spray-block lookup failed, allowing the request: {}", ex.toString());
            return false;
        }
    }

    /** Seconds until the block lifts, or 0 when the source is not blocked. */
    public long remainingBlockSeconds(String clientIp) {
        return store.remainingBlockSeconds(clientIp, clock.instant());
    }

    private void recordOffThread(String source, AuthFailureKind kind, String subjectHash) {
        try {
            recorder.execute(() -> {
                try {
                    track(source, kind, subjectHash);
                } catch (RuntimeException ex) {
                    log.warn("Credential-spray detection skipped for a {} failure: {}", kind, ex.toString());
                }
            });
        } catch (RejectedExecutionException full) {
            recordsDropped.increment();
        }
    }

    private void track(String source, AuthFailureKind kind, String subjectHash) {
        SprayStore.Tracked tracked = store.track(source, subjectHash, clock.instant());
        // Fire ONCE per source per window. Auditing every failure would
        // serialise the whole attack on audit_chain_head's row lock — and take
        // legitimate money movements down with it.
        if (tracked.crossedAlert()) {
            onDetected(source, kind, tracked.distinct(), false);
        }
        if (tracked.crossedBlock()) {
            onDetected(source, kind, tracked.distinct(), true);
        }
    }

    private void onDetected(String source, AuthFailureKind kind, int distinct, boolean blockedNow) {
        Counter.builder("innbucks.auth.spray.detected")
                .description("Credential-spray detections, by failure kind and whether the source was blocked")
                .tag("kind", kind.tag())
                .tag("action", blockedNow ? "blocked" : "observed")
                .register(meterRegistry)
                .increment();

        if (blockedNow) {
            log.error("CREDENTIAL SPRAY: source {} failed {} against {} distinct accounts within {} — "
                            + "blocked from the auth endpoints for {}",
                    source, kind, distinct, properties.window(), properties.blockDuration());
        } else {
            log.warn("Possible credential spray: source {} failed {} against {} distinct accounts within {}",
                    source, kind, distinct, properties.window());
        }

        // One tamper-evident row per detection. No customerId: the event is
        // about a SOURCE, not a customer — and naming one victim of a spray
        // would misrepresent it.
        try {
            auditService.record(AuditAction.CREDENTIAL_SPRAY_DETECTED, AuditOutcome.FAILURE, null, null,
                    Map.of("source", source,
                            "kind", kind.name(),
                            "distinctAccounts", distinct,
                            "blocked", blockedNow));
        } catch (RuntimeException ex) {
            log.warn("Could not audit the spray detection for source {}: {}", source, ex.toString());
        }
    }

    private Counter failureCounter(AuthFailureKind kind) {
        return Counter.builder("innbucks.auth.failures")
                .description("Failed authentication attempts, by kind — the rate signal for spike alerting")
                .tag("kind", kind.tag())
                .register(meterRegistry);
    }

    private static HttpServletRequest currentRequest() {
        return RequestContextHolder.getRequestAttributes() instanceof ServletRequestAttributes attrs
                ? attrs.getRequest() : null;
    }

    private static String hash(String subject) {
        try {
            MessageDigest digest = MessageDigest.getInstance("SHA-256");
            byte[] full = digest.digest(subject.getBytes(StandardCharsets.UTF_8));
            // 12 bytes is ample: this only has to distinguish accounts within one
            // source's window, and collisions would merely undercount.
            byte[] truncated = new byte[12];
            System.arraycopy(full, 0, truncated, 0, truncated.length);
            return HexFormat.of().formatHex(truncated);
        } catch (NoSuchAlgorithmException impossible) {
            throw new IllegalStateException("SHA-256 unavailable", impossible);
        }
    }
}
