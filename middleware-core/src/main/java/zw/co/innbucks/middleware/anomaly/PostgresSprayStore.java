package zw.co.innbucks.middleware.anomaly;

import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.transaction.support.TransactionTemplate;

import java.time.Instant;
import java.time.OffsetDateTime;

/**
 * The spray detector's state in the cell's database, shared by every copy of
 * the middleware: a window row per source, the distinct accounts it failed
 * against in that window, and the sources blocked. One failure is recorded in
 * one short transaction that starts by upserting the source's window row, so
 * two copies recording failures from one source take turns, and the alert and
 * the block each fire once per window: the copy whose update flips the flag
 * is the one that reports it. Times are the database's.
 *
 * <p>The detector never calls {@link #track} inside a caller's transaction: a
 * failure reported from one is recorded off the request thread
 * ({@link #recordsOffThread}). The block check is one indexed read on the
 * auth path.
 */
public class PostgresSprayStore implements SprayStore {

    static final String WINDOW = "INSERT INTO auth_spray_window AS w (source, window_start, alerted, blocked) "
            + "VALUES (?, now(), false, false) "
            + "ON CONFLICT (source) DO UPDATE SET "
            + "window_start = CASE WHEN w.window_start < now() - ? * INTERVAL '1 millisecond' THEN now() ELSE w.window_start END, "
            + "alerted = CASE WHEN w.window_start < now() - ? * INTERVAL '1 millisecond' THEN false ELSE w.alerted END, "
            + "blocked = CASE WHEN w.window_start < now() - ? * INTERVAL '1 millisecond' THEN false ELSE w.blocked END "
            + "RETURNING window_start";
    static final String SUBJECT = "INSERT INTO auth_spray_subject (source, window_start, subject_hash) "
            + "SELECT ?, ?, ? WHERE (SELECT count(*) FROM auth_spray_subject WHERE source = ? AND window_start = ?) < ? "
            + "ON CONFLICT DO NOTHING";
    static final String DISTINCT = "SELECT count(*) FROM auth_spray_subject WHERE source = ? AND window_start = ?";
    static final String MARK_ALERTED = "UPDATE auth_spray_window SET alerted = true WHERE source = ? AND window_start = ? AND NOT alerted";
    static final String MARK_BLOCKED = "UPDATE auth_spray_window SET blocked = true WHERE source = ? AND window_start = ? AND NOT blocked";
    static final String BLOCK = "INSERT INTO auth_spray_block (source, blocked_until) VALUES (?, now() + ? * INTERVAL '1 millisecond') "
            + "ON CONFLICT (source) DO UPDATE SET blocked_until = EXCLUDED.blocked_until";
    static final String REMAINING = "SELECT CEIL(EXTRACT(EPOCH FROM blocked_until - now()))::bigint FROM auth_spray_block "
            + "WHERE source = ? AND blocked_until > now()";
    static final String BLOCKED_COUNT = "SELECT count(*) FROM auth_spray_block WHERE blocked_until > now()";

    /** The longest source stored; an address is at most 45 characters. */
    static final int MAX_SOURCE = 64;

    private final AuthAnomalyProperties properties;
    private final JdbcTemplate jdbcTemplate;
    private final TransactionTemplate transactions;

    public PostgresSprayStore(AuthAnomalyProperties properties, JdbcTemplate jdbcTemplate, TransactionTemplate transactions) {
        this.properties = properties;
        this.jdbcTemplate = jdbcTemplate;
        this.transactions = transactions;
    }

    @Override
    public Tracked track(String source, String subjectHash, Instant now) {
        String key = cut(source);
        long window = properties.window().toMillis();
        return transactions.execute(status -> {
            OffsetDateTime start = jdbcTemplate.queryForObject(WINDOW, (rs, row) -> rs.getObject(1, OffsetDateTime.class),
                    key, window, window, window);
            jdbcTemplate.update(SUBJECT, key, start, subjectHash, key, start, properties.maxSubjectsPerSource());
            Integer counted = jdbcTemplate.queryForObject(DISTINCT, Integer.class, key, start);
            int distinct = counted == null ? 0 : counted;
            boolean crossedAlert = distinct >= properties.distinctSubjectsAlert()
                    && jdbcTemplate.update(MARK_ALERTED, key, start) == 1;
            boolean crossedBlock = properties.blockEnabled() && distinct >= properties.distinctSubjectsBlock()
                    && jdbcTemplate.update(MARK_BLOCKED, key, start) == 1;
            if (crossedBlock) {
                jdbcTemplate.update(BLOCK, key, properties.blockDuration().toMillis());
            }
            return new Tracked(distinct, crossedAlert, crossedBlock);
        });
    }

    @Override
    public long remainingBlockSeconds(String source, Instant now) {
        return jdbcTemplate.query(REMAINING, rs -> rs.next() ? Math.max(0L, rs.getLong(1)) : 0L, cut(source));
    }

    @Override
    public long blockedSources(Instant now) {
        Long count = jdbcTemplate.queryForObject(BLOCKED_COUNT, Long.class);
        return count == null ? 0L : count;
    }

    @Override
    public void prune() {
        long keep = properties.window().multipliedBy(2).toMillis();
        jdbcTemplate.update("DELETE FROM auth_spray_subject WHERE window_start < now() - ? * INTERVAL '1 millisecond'", keep);
        jdbcTemplate.update("DELETE FROM auth_spray_window WHERE window_start < now() - ? * INTERVAL '1 millisecond'", keep);
        jdbcTemplate.update("DELETE FROM auth_spray_block WHERE blocked_until < now()");
    }

    @Override
    public boolean recordsOffThread() {
        return true;
    }

    private static String cut(String source) {
        return source.length() <= MAX_SOURCE ? source : source.substring(0, MAX_SOURCE);
    }
}
