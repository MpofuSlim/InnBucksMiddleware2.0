package zw.co.innbucks.middleware.anomaly;

import java.time.Instant;

/**
 * Where the credential-spray detector keeps each source's window (the distinct
 * accounts it failed against, whether it has alerted or blocked) and the
 * sources currently blocked. {@link PostgresSprayStore} (the default) shares
 * them across every copy of the middleware, so the thresholds count ALL the
 * traffic and a block holds on every copy; {@link MemorySprayStore} keeps them
 * in this container, correct only while the cell runs one copy.
 */
public interface SprayStore {

    /**
     * What one failure did to its source's window. {@code crossedAlert} and
     * {@code crossedBlock} are each true for exactly one failure per source and
     * window, whichever copy records it.
     */
    record Tracked(int distinct, boolean crossedAlert, boolean crossedBlock) {
    }

    /** Record that {@code source} failed against the account {@code subjectHash}. */
    Tracked track(String source, String subjectHash, Instant now);

    /** Seconds until the source's block lifts, or 0 when it is not blocked. */
    long remainingBlockSeconds(String source, Instant now);

    /** How many sources are blocked now. */
    long blockedSources(Instant now);

    /** Forget windows two windows old and blocks that have lifted. */
    void prune();

    /**
     * True when {@link #track} reads and writes the database: the detector then
     * records a failure reported inside a transaction off the request thread,
     * so recording never joins, slows or breaks that transaction.
     */
    boolean recordsOffThread();
}
