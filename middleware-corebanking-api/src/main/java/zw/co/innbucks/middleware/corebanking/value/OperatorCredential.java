package zw.co.innbucks.middleware.corebanking.value;

import java.util.Objects;
import java.util.regex.Pattern;

/**
 * A back-office operator's credential for THEIR core banking system, opaque
 * to everything above the adapter. For Fineract this is the raw
 * {@code Authorization: Basic …} header value the Mifos web app already
 * attaches to every call it makes; a Veengu adapter would carry that core's
 * token shape in the same field.
 *
 * <p>{@code secondFactor} is the operator's second-factor proof for the same
 * core, when the core asks for one: for Fineract, the two-factor access token
 * the console holds once the operator has typed their code (Fineract checks it
 * on every call when staff two-factor sign-in is switched on). Null when the
 * console sent none. Like the first field it is forwarded, never read.
 *
 * <p>The middleware never stores, logs or interprets either — the ONLY legal
 * use is forwarding them to the adapter's own core so the core can say who
 * this is and what they may read. That is the whole design: back-office
 * identity is DELEGATED to the core, so this middleware still holds no
 * operator identity of its own.
 */
public record OperatorCredential(String authorizationHeader, String secondFactor) {

    /**
     * What a second-factor token may look like: printable token characters
     * only, so nothing a caller sends can split or extend the header it rides
     * in. Fineract's tokens are random alphanumerics; the extra characters
     * leave room for a core whose tokens are base64 or JWT-shaped.
     */
    private static final Pattern SECOND_FACTOR = Pattern.compile("[A-Za-z0-9._~+/=-]{1,512}");

    public OperatorCredential {
        Objects.requireNonNull(authorizationHeader, "authorizationHeader");
        if (authorizationHeader.isBlank()) {
            throw new IllegalArgumentException("authorizationHeader must not be blank");
        }
        if (secondFactor != null) {
            secondFactor = secondFactor.strip();
            if (secondFactor.isEmpty()) {
                secondFactor = null;
            } else if (!SECOND_FACTOR.matcher(secondFactor).matches()) {
                throw new IllegalArgumentException("secondFactor is not a well-formed token");
            }
        }
    }

    /** An operator who sent no second-factor proof. */
    public OperatorCredential(String authorizationHeader) {
        this(authorizationHeader, null);
    }

    /** Whether {@code value} would be accepted as {@link #secondFactor()}: null and blank count as absent. */
    public static boolean wellFormedSecondFactor(String value) {
        return value == null || value.isBlank() || SECOND_FACTOR.matcher(value.strip()).matches();
    }

    /** Never expose the credential in logs, error messages or toString. */
    @Override
    public String toString() {
        return "OperatorCredential[redacted]";
    }
}
