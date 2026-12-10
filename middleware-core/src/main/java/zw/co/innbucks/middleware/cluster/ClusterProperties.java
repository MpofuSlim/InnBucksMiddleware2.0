package zw.co.innbucks.middleware.cluster;

import org.springframework.boot.context.properties.ConfigurationProperties;

import java.net.InetAddress;
import java.net.UnknownHostException;
import java.util.UUID;

/**
 * How the copies of the middleware in one cell share state.
 *
 * <p>{@code shared-state}: {@code postgres} (the default) keeps the rate-limit
 * buckets and the credential-spray detector in the cell's database, so every
 * copy enforces ONE limit and sees ALL the traffic, and limits survive a
 * restart. {@code memory} keeps them in each container, as before: correct only
 * while the cell runs exactly one copy, and every restart refills every bucket.
 * Scheduled jobs take a database lock either way (see {@link JobLock}).
 *
 * <p>{@code node-name}: who holds a job lock, for operators reading
 * {@code job_lock}. Defaults to the host name (the container id under Docker).
 */
@ConfigurationProperties(prefix = "innbucks.cluster")
public record ClusterProperties(SharedState sharedState, String nodeName) {

    public enum SharedState {
        MEMORY, POSTGRES
    }

    public ClusterProperties {
        sharedState = sharedState == null ? SharedState.POSTGRES : sharedState;
        nodeName = nodeName == null || nodeName.isBlank() ? defaultNodeName() : nodeName.strip();
        if (nodeName.length() > 200) {
            nodeName = nodeName.substring(0, 200);
        }
    }

    public boolean shared() {
        return sharedState == SharedState.POSTGRES;
    }

    private static String defaultNodeName() {
        try {
            return InetAddress.getLocalHost().getHostName();
        } catch (UnknownHostException e) {
            return "node-" + UUID.randomUUID();
        }
    }
}
