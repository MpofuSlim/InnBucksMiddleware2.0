package zw.co.innbucks.middleware.cluster;

import lombok.extern.slf4j.Slf4j;
import org.springframework.dao.DataAccessException;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

import java.time.Duration;

/**
 * One copy at a time for a scheduled job, across every copy of the middleware
 * in the cell: a row per job in {@code job_lock}, taken by moving its
 * {@code lock_until} forward only when it has passed.
 *
 * <ul>
 * <li>{@code atMost} bounds how long a copy that died mid-run keeps the job:
 *     set it well past the job's longest run, because a run still going when
 *     it passes can overlap the next copy's.</li>
 * <li>{@code atLeast} keeps the job held for that long after a short run, so a
 *     copy whose clock fires a second or two later finds it held and does not
 *     run the same night's job again.</li>
 * <li>Every time is the database's ({@code now()}), so the copies' clocks never
 *     have to agree.</li>
 * </ul>
 *
 * <p>Taking or releasing the lock runs in its own statement, never inside the
 * caller's transaction. A lock that cannot be taken because the database
 * refused skips the run (logged); the next tick tries again.
 */
@Slf4j
@Component
public class JobLock {

    static final String ACQUIRE = "INSERT INTO job_lock (name, lock_until, locked_at, locked_by) "
            + "VALUES (?, now() + ? * INTERVAL '1 millisecond', now(), ?) "
            + "ON CONFLICT (name) DO UPDATE SET lock_until = EXCLUDED.lock_until, locked_at = EXCLUDED.locked_at, "
            + "locked_by = EXCLUDED.locked_by WHERE job_lock.lock_until <= now()";
    static final String RELEASE = "UPDATE job_lock SET lock_until = GREATEST(now(), locked_at + ? * INTERVAL '1 millisecond') "
            + "WHERE name = ? AND locked_by = ?";

    private final JdbcTemplate jdbcTemplate;
    private final String node;

    public JobLock(JdbcTemplate jdbcTemplate, ClusterProperties properties) {
        this.jdbcTemplate = jdbcTemplate;
        this.node = properties.nodeName();
    }

    /** Runs {@code work} if this copy takes the lock; true when it ran. */
    public boolean run(String name, Duration atMost, Duration atLeast, Runnable work) {
        // Unique per run, so a release can never free a lock a later run of
        // another copy took after this one's atMost had passed.
        String holder = node + "/" + Long.toHexString(System.nanoTime());
        boolean taken;
        try {
            taken = jdbcTemplate.update(ACQUIRE, name, atMost.toMillis(), holder) == 1;
        } catch (DataAccessException e) {
            log.warn("Job {} skipped: its lock could not be taken ({})", name, e.toString());
            return false;
        }
        if (!taken) {
            log.debug("Job {} skipped: another copy holds it", name);
            return false;
        }
        try {
            work.run();
            return true;
        } finally {
            try {
                jdbcTemplate.update(RELEASE, atLeast.toMillis(), name, holder);
            } catch (DataAccessException e) {
                log.warn("Job {}: its lock could not be released ({}); it frees itself after {}", name, e.toString(), atMost);
            }
        }
    }
}
