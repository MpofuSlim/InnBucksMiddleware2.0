-- State that must be the same for every copy of the middleware in a cell, so
-- the cell can run more than one (a rolling restart with no gap, or a second
-- container on another host). Until now it lived in each container's memory:
-- with two copies a scheduled job ran twice at once, every rate limit doubled,
-- and the credential-spray detector saw half the traffic and blocked a source
-- on one copy only.
--
-- Nothing here is sensitive: limiter keys name an address, a number or a
-- customer id together with the action, and spray subjects are truncated
-- SHA-256 digests, as in memory. Every row expires; ScheduledJobs prunes them.

-- One row per scheduled job: who holds it and until when. A job runs only on
-- the copy that moves lock_until forward; a copy that died releases it when
-- lock_until passes. Times are the database's, so the copies' clocks never
-- have to agree.
CREATE TABLE job_lock (
    name        VARCHAR(64)              PRIMARY KEY,
    lock_until  TIMESTAMP WITH TIME ZONE NOT NULL,
    locked_at   TIMESTAMP WITH TIME ZONE NOT NULL,
    locked_by   VARCHAR(255)             NOT NULL
);

-- A token bucket per limiter key. tokens refill continuously at
-- capacity / refill period; consumed is the decision of the last call, so the
-- one upsert that decides can also answer.
CREATE TABLE rate_limit_bucket (
    bucket_key   VARCHAR(255)             PRIMARY KEY,
    tokens       DOUBLE PRECISION         NOT NULL,
    refilled_at  TIMESTAMP WITH TIME ZONE NOT NULL,
    idle_until   TIMESTAMP WITH TIME ZONE NOT NULL,
    consumed     BOOLEAN                  NOT NULL
);
CREATE INDEX idx_rate_limit_bucket_idle ON rate_limit_bucket (idle_until);

-- Credential-spray detection: per source address, the current window and
-- whether it has already alerted or blocked (so each fires once per window,
-- whichever copy sees the crossing), the distinct accounts it failed against
-- in that window, and the sources currently blocked.
CREATE TABLE auth_spray_window (
    source        VARCHAR(64)              PRIMARY KEY,
    window_start  TIMESTAMP WITH TIME ZONE NOT NULL,
    alerted       BOOLEAN                  NOT NULL,
    blocked       BOOLEAN                  NOT NULL
);
CREATE INDEX idx_auth_spray_window_start ON auth_spray_window (window_start);

CREATE TABLE auth_spray_subject (
    source        VARCHAR(64)              NOT NULL,
    window_start  TIMESTAMP WITH TIME ZONE NOT NULL,
    subject_hash  VARCHAR(32)              NOT NULL,
    PRIMARY KEY (source, window_start, subject_hash)
);
CREATE INDEX idx_auth_spray_subject_start ON auth_spray_subject (window_start);

CREATE TABLE auth_spray_block (
    source         VARCHAR(64)              PRIMARY KEY,
    blocked_until  TIMESTAMP WITH TIME ZONE NOT NULL
);
