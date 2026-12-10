package zw.co.innbucks.middleware.cluster;

import org.springframework.beans.factory.ObjectProvider;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Component;
import zw.co.innbucks.middleware.anomaly.SprayStore;
import zw.co.innbucks.middleware.audit.AuditIntegrityVerifier;
import zw.co.innbucks.middleware.auth.refresh.RefreshTokenService;
import zw.co.innbucks.middleware.idempotency.IdempotencyService;
import zw.co.innbucks.middleware.kyc.KycLifecycleJob;
import zw.co.innbucks.middleware.ledger.LedgerReconciliationJob;
import zw.co.innbucks.middleware.otp.ConsumedVerificationTokenStore;
import zw.co.innbucks.middleware.otp.OtpService;
import zw.co.innbucks.middleware.ratelimit.RateLimitStore;

import java.time.Duration;

/**
 * Every scheduled job of the middleware, in one place, each run under its
 * {@link JobLock} so that only one copy in the cell runs it at a time. The jobs
 * themselves are plain methods on their services, called through the Spring
 * proxies here so their transactions still apply; tests call them directly.
 * The cron and interval properties are the ones the jobs always had.
 *
 * <p>Locks: the nightly jobs are held for at least five minutes, so a copy whose
 * clock fires a little later does not run the same night's job again (each is
 * safe to repeat in any case); the ledger sweep is held for no longer than it
 * runs, so the next minute's sweep starts on whichever copy ticks first.
 */
@Component
public class ScheduledJobs {

    static final Duration NIGHTLY_AT_MOST = Duration.ofHours(1);
    static final Duration NIGHTLY_AT_LEAST = Duration.ofMinutes(5);
    static final Duration SWEEP_AT_MOST = Duration.ofMinutes(10);

    private final JobLock lock;
    private final AuditIntegrityVerifier auditVerifier;
    private final RefreshTokenService refreshTokens;
    private final IdempotencyService idempotency;
    private final ObjectProvider<KycLifecycleJob> kycLifecycle;
    private final LedgerReconciliationJob ledgerReconciliation;
    private final ConsumedVerificationTokenStore consumedVerificationTokens;
    private final OtpService otp;
    private final RateLimitStore rateLimits;
    private final SprayStore sprays;

    public ScheduledJobs(JobLock lock, AuditIntegrityVerifier auditVerifier, RefreshTokenService refreshTokens,
                         IdempotencyService idempotency, ObjectProvider<KycLifecycleJob> kycLifecycle,
                         LedgerReconciliationJob ledgerReconciliation,
                         ConsumedVerificationTokenStore consumedVerificationTokens, OtpService otp,
                         RateLimitStore rateLimits, SprayStore sprays) {
        this.lock = lock;
        this.auditVerifier = auditVerifier;
        this.refreshTokens = refreshTokens;
        this.idempotency = idempotency;
        this.kycLifecycle = kycLifecycle;
        this.ledgerReconciliation = ledgerReconciliation;
        this.consumedVerificationTokens = consumedVerificationTokens;
        this.otp = otp;
        this.rateLimits = rateLimits;
        this.sprays = sprays;
    }

    @Scheduled(fixedDelayString = "${innbucks.ledger.reconcile-interval:PT1M}")
    public void reconcileLedger() {
        lock.run("ledger-reconciliation", SWEEP_AT_MOST, Duration.ZERO, ledgerReconciliation::sweep);
    }

    @Scheduled(cron = "${innbucks.kyc.lifecycle-cron:0 25 3 * * *}")
    public void kycLifecycle() {
        KycLifecycleJob job = kycLifecycle.getIfAvailable();
        if (job != null) {
            nightly("kyc-lifecycle", job::run);
        }
    }

    @Scheduled(cron = "${innbucks.auth.refresh-token-prune-cron:0 30 3 * * *}")
    public void pruneRefreshTokens() {
        nightly("refresh-token-prune", refreshTokens::pruneExpiredRefreshTokens);
    }

    @Scheduled(cron = "${innbucks.idempotency.prune-cron:0 35 3 * * *}")
    public void pruneIdempotencyRecords() {
        nightly("idempotency-prune", idempotency::pruneExpiredIdempotencyRecords);
    }

    @Scheduled(cron = "${innbucks.auth.consumed-verification-token-prune-cron:0 37 3 * * *}")
    public void pruneConsumedVerificationTokens() {
        nightly("consumed-verification-token-prune", consumedVerificationTokens::pruneExpired);
    }

    @Scheduled(cron = "${innbucks.otp.prune-cron:0 40 3 * * *}")
    public void pruneOtpChallenges() {
        nightly("otp-prune", otp::pruneExpiredOtpChallenges);
    }

    @Scheduled(cron = "${innbucks.audit.verify-cron:0 45 3 * * *}")
    public void verifyAuditChain() {
        nightly("audit-verify", auditVerifier::verifyChain);
    }

    /** Idle buckets, old spray windows and lifted blocks. Nothing to do when the state is in memory. */
    @Scheduled(fixedDelayString = "${innbucks.cluster.prune-interval:PT10M}")
    public void pruneSharedState() {
        lock.run("shared-state-prune", SWEEP_AT_MOST, Duration.ofMinutes(1), () -> {
            rateLimits.prune();
            sprays.prune();
        });
    }

    private void nightly(String name, Runnable job) {
        lock.run(name, NIGHTLY_AT_MOST, NIGHTLY_AT_LEAST, job);
    }
}
