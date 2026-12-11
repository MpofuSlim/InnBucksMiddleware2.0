package zw.co.innbucks.middleware.corebanking.value;

import org.junit.jupiter.api.Test;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

/**
 * The operator's second factor is forwarded into a header we send to the core,
 * so its form is the only thing standing between a caller and a header they
 * could split or extend.
 */
class OperatorCredentialTest {

    private static final String BASIC = "Basic b3BlcmF0b3I6dGVsbGVyLXB3";

    @Test
    void anOperatorWithNoSecondFactorHasNone() {
        assertThat(new OperatorCredential(BASIC).secondFactor()).isNull();
        assertThat(new OperatorCredential(BASIC, null).secondFactor()).isNull();
        assertThat(new OperatorCredential(BASIC, "   ").secondFactor()).isNull();
    }

    @Test
    void aWellFormedTokenIsKeptTrimmed() {
        assertThat(new OperatorCredential(BASIC, " 7f3K9qLm2Xv8Rt1Z ").secondFactor()).isEqualTo("7f3K9qLm2Xv8Rt1Z");
        assertThat(new OperatorCredential(BASIC, "eyJhbGciOiJIUzI1NiJ9.e30.c2ln-_~+/=").secondFactor())
                .isEqualTo("eyJhbGciOiJIUzI1NiJ9.e30.c2ln-_~+/=");
    }

    @Test
    void aTokenThatCouldSplitOrExtendAHeaderIsRefused() {
        for (String bad : new String[] {"abc\r\nX-Evil: 1", "abc\ndef", "abc def", "abc;def", "abc,def", "abc\"", "a".repeat(513)}) {
            assertThat(OperatorCredential.wellFormedSecondFactor(bad)).as(bad).isFalse();
            assertThatThrownBy(() -> new OperatorCredential(BASIC, bad)).as(bad)
                    .isInstanceOf(IllegalArgumentException.class)
                    .hasMessageNotContaining(bad.strip());
        }
    }

    @Test
    void absentCountsAsWellFormed() {
        assertThat(OperatorCredential.wellFormedSecondFactor(null)).isTrue();
        assertThat(OperatorCredential.wellFormedSecondFactor("")).isTrue();
        assertThat(OperatorCredential.wellFormedSecondFactor("  ")).isTrue();
        assertThat(OperatorCredential.wellFormedSecondFactor("a".repeat(512))).isTrue();
    }

    @Test
    void neitherPartEverPrints() {
        String printed = new OperatorCredential(BASIC, "7f3K9qLm2Xv8Rt1Z").toString();
        assertThat(printed).doesNotContain("b3Bl").doesNotContain("7f3K");
    }
}
