package zw.co.innbucks.middleware.anomaly;

import com.github.benmanes.caffeine.cache.Cache;
import com.github.benmanes.caffeine.cache.Caffeine;

import java.time.Duration;
import java.time.Instant;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;

/**
 * The spray detector's state in this container's memory: per copy, so with
 * more than one copy in a cell each sees only its share of the traffic and a
 * block holds on one copy only. Both caches are bounded, so an attacker
 * rotating addresses cannot grow them without limit.
 */
public class MemorySprayStore implements SprayStore {

    private final AuthAnomalyProperties properties;

    /** source address -> the accounts it has failed against this window. */
    private final Cache<String, SourceWindow> sources;

    /** source address -> instant the block lifts. */
    private final Cache<String, Instant> blocked;

    public MemorySprayStore(AuthAnomalyProperties properties) {
        this.properties = properties;
        this.sources = Caffeine.newBuilder()
                // Two windows of slack so a source that goes quiet is forgotten
                // rather than accumulating across unrelated bursts.
                .expireAfterAccess(properties.window().multipliedBy(2))
                .maximumSize(Math.max(1, properties.maxTrackedSources()))
                .build();
        this.blocked = Caffeine.newBuilder()
                .expireAfterWrite(properties.blockDuration())
                .maximumSize(Math.max(1, properties.maxTrackedSources()))
                .build();
    }

    @Override
    public Tracked track(String source, String subjectHash, Instant now) {
        SourceWindow window = sources.get(source, key -> new SourceWindow(now));
        // Per-source lock: contention is confined to a single attacking address,
        // and honest traffic never contends at all.
        synchronized (window) {
            if (Duration.between(window.windowStart, now).compareTo(properties.window()) > 0) {
                window.reset(now);
            }
            if (window.subjects.size() < properties.maxSubjectsPerSource()) {
                window.subjects.add(subjectHash);
            }
            int distinct = window.subjects.size();
            boolean crossedAlert = false;
            boolean crossedBlock = false;
            if (!window.alerted && distinct >= properties.distinctSubjectsAlert()) {
                window.alerted = true;
                crossedAlert = true;
            }
            if (properties.blockEnabled() && !window.blocked && distinct >= properties.distinctSubjectsBlock()) {
                window.blocked = true;
                crossedBlock = true;
                blocked.put(source, now.plus(properties.blockDuration()));
            }
            return new Tracked(distinct, crossedAlert, crossedBlock);
        }
    }

    @Override
    public long remainingBlockSeconds(String source, Instant now) {
        Instant until = blocked.getIfPresent(source);
        if (until == null) {
            return 0L;
        }
        long seconds = Duration.between(now, until).getSeconds();
        if (seconds <= 0) {
            blocked.invalidate(source);
            return 0L;
        }
        return seconds;
    }

    @Override
    public long blockedSources(Instant now) {
        return blocked.estimatedSize();
    }

    @Override
    public void prune() {
        sources.cleanUp();
        blocked.cleanUp();
    }

    @Override
    public boolean recordsOffThread() {
        return false;
    }

    /** One source's tumbling window. Guarded by its own monitor. */
    private static final class SourceWindow {

        private final Set<String> subjects = ConcurrentHashMap.newKeySet();
        private Instant windowStart;
        private boolean alerted;
        private boolean blocked;

        private SourceWindow(Instant windowStart) {
            this.windowStart = windowStart;
        }

        private void reset(Instant now) {
            subjects.clear();
            windowStart = now;
            alerted = false;
            blocked = false;
        }
    }
}
