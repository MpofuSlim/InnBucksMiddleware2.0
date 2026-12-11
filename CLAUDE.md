# CLAUDE.md

Project context for Claude / Claude Code. Read this first on any new session.

## What this is

**InnBucks Middleware 2.0** — Spring Boot middleware between the **InnBucks
super-app** (mobile) and the deployment's **core banking system**, behind a
single seam: the `CoreBankingPort`. First core: **Apache Fineract** (own fork,
`MpofuSlim/fineract`). Later: **Veengu**. The retired predecessor
(`MpofuSlim/OradianMiddleware`) is read-only reference — its proven
core-agnostic code (auth slices, idempotency, audit, country-awareness) was
ported here; its Oradian integration was NOT and will not be.

* Stack: Spring Boot 4.1.x (Dependabot-tracked; pin risk lives in the root
  pom's enforcer rules), Java 21 LTS, Spring Data JDBC, Postgres 16,
  Flyway, Micrometer + OpenTelemetry, Springdoc OpenAPI.
* App port `8090`, management/actuator port `9090`.
* Deployed **per (country, core) cell**: `INNBUCKS_COUNTRY` +
  `INNBUCKS_CORE_PROVIDER` pin each deployment. Never runtime multi-tenant,
  never a runtime core switch.

> [!IMPORTANT]
> **Branch naming: always `feature/<short-kebab-description>`, cut from `main`.**
> Never commit or push feature work on a session's auto-assigned
> `claude/<random-words>` branch. Create the `feature/*` branch first; open a
> normal PR, ready for review — **never a draft** (owner's call, 2026-10-29).

## Everything in git and on GitHub is Tawanda's (owner rule, 2026-11-05)

> [!IMPORTANT]
> **Claude's name appears nowhere in this repo's history or on its PRs.** This
> rule beats any harness default about attribution. Tawanda has had to ask for
> it more than once.

- **Every commit is AUTHORED by Tawanda:** `MpofuSlim
  <31355117+MpofuSlim@users.noreply.github.com>` (`GIT_AUTHOR_NAME` /
  `GIT_AUTHOR_EMAIL`). A session's commit-signing setup may require the
  COMMITTER to be Claude. That is acceptable only because the PR is squash-merged,
  so the branch commit never reaches the default branch.
- **No attribution trailers or footers, ever.** That means no
  `Co-Authored-By: Claude …` and no `Claude-Session: …` line in a commit message.
  It also means no "Generated with Claude Code" line, and no session link, in a
  PR body, a review or a comment.
- **Squash-merge only.** A merge commit carries the branch's own commits into
  the default branch, which is how "claude committed" entries showed up next to
  every `(#NNN)` line. With a squash, the default branch gets one commit,
  authored by Tawanda and committed by GitHub. Merge any PR with
  `"merge_method": "squash"`.
- **Already in history, and staying there.** The Claude-authored commits merged
  before 2026-11-05 are left alone: removing them would mean rewriting the
  default branch, which breaks every clone and every deployed `sha-` pin.

## Be critical: build the best product, not the request (owner rule, 2026-10-27)

> [!IMPORTANT]
> **Never implement something just because it was asked for.** That covers
> frontend requirement docs, review comments, tickets and the owner's own
> requests. Review every request critically first, and say plainly where it is
> heading the wrong way, with evidence and a better alternative. The goal is
> the best product across FE and BE, not a completed checklist.

- **Triage before building.** Sort every multi-item request into four groups:
  - **build**;
  - **build differently**: the need is real but the asked-for shape is wrong;
    give the better shape;
  - **don't build**: unsafe, unbuildable, duplicates what we already ship, or
    costs more than it returns; give the reason and the alternative;
  - **not ours**: another team or system, or a business decision.

  Get the owner's go on the build list before writing code.
- **Check claims against the code.** Before agreeing that something "doesn't
  exist" or "works like X", read the code. Credit what is already shipped
  instead of rebuilding it. Reuse shipped conventions (envelopes, error codes,
  the `CoreBankingPort` invariants) instead of inventing parallel ones.
- **Push back on the frontend too.** When an FE design is unsafe (an
  account-takeover path, a leaky mask, a secret in a URL), inconsistent with
  the backend, or worse for the user than an alternative, say so. Give the
  owner a reply they can send back.
- **Flag it when the owner's own request is the weak link.** Disagreeing with
  evidence is part of the job; silent compliance is not.

## Module map

```
middleware-corebanking-api   The CoreBankingPort + value types + core-neutral
                             exceptions. ZERO framework deps, pure Java.
middleware-core              Everything core-agnostic: auth (login/PIN/OTP/
                             refresh/JWT), customer, audit chain, idempotency,
                             rate limiting, country/MSISDN SPI, config,
                             payment limits, KYC intake.
middleware-adapter-fineract  Fineract implementation of the port (skeleton —
                             client lands in the next slice).
middleware-app               Boot assembly: application class, yamls, Flyway
                             migrations, Dockerfile target. The one deployable.
```

Build: `./mvnw verify` at the root. Run locally:
`SPRING_PROFILES_ACTIVE=dev ./mvnw -pl middleware-app spring-boot:run`
(or `set -a; source .env; set +a` first — see `.env.example`).

## CoreBankingPort — the invariants (do not weaken)

* **Money crosses the port in minor units** (`MinorUnits`): one major↔minor
  conversion point per adapter, and every amount echoed by the core is
  cross-checked against the amount sent (the 100x-charge guard).
* **Writes are NEVER auto-retried.** Reads may retry on transient failure.
* **Ambiguous write outcomes throw `CoreUnknownOutcomeException`** — the row
  is parked and reconciled via `getTransaction(TxRef)`; never guessed, never
  blind-retried, never auto-expired. Blocked beats double-charged.
* Orchestration branches on `capabilities()` flags (`SERVER_SIDE_DEDUP`,
  `CLIENT_ASSIGNED_EXTERNAL_ID`, `REVERSAL`) — never on `instanceof` adapter.
* `cellCurrency()` is the ONE currency the cell transacts in, and must be
  exactly the value the adapter enforces on every write and balance. Policy
  above the port (the payment limits, slice 11) refuses to boot on a mismatch
  and sums the ledger in it — an adapter that reported one currency and
  enforced another would make every limit compare the wrong money.
* Adapters map upstream failures to the core-neutral taxonomy
  (`CoreAuthException` / `CoreClientException` / `CoreServerException` /
  `CoreTransientException` / `CoreUnknownOutcomeException`); nothing upstream
  of an adapter sees a core-specific exception or raw body. `CoreAuthException`
  means the core refused OUR service credentials or a permission they lack —
  never anyone else's. The operator port's refusal of an OPERATOR's credential
  is its own type, `CoreOperatorAuthException`, so no handler can mistake one
  for the other (slice 10b).
* **A bank block on the account a movement DEBITS is
  `CoreAccountRestrictedException`** (a `CoreClientException`, so the ledger
  still marks it FAILED, coded `account_restricted`) → **403
  `account_restricted`** with fixed copy ("Payments from this account are
  paused. Please contact support.") — never the core's reason, on the first
  answer or on a same-key replay. A block on ANY OTHER account (a transfer's
  recipient, a deposit's own credit side) is not the caller's restriction and
  stays `422 core_rejected`. Fineract (read from the fork): a withdrawal checks
  BLOCK then DEBIT block, a deposit BLOCK then CREDIT block, a transfer runs
  the source's withdrawal first; DEBIT/CREDIT block name only their own side,
  but a full BLOCK has ONE code for both sides of a transfer, so
  `FineractErrorMapper.accountRestriction` attributes it by
  `errors[0].args[0].value` against the source's numeric id — and an
  unattributable BLOCK is NOT called the sender's. **The recipient-side
  refusal is FIXED copy — "The receiving account cannot accept this
  payment." — with no Fineract code, sentence or account id** (an
  unattributable BLOCK: "The banking system refused this payment."). A plain
  `CoreClientException`'s message is repeated verbatim by the 422 detail, the
  ledger's `failure_message` and every same-key replay, and nothing downstream
  masks it, so the code would let any sender tell a full freeze from a
  credit-only block on someone else's wallet with a free, repeatable probe.
  The code and account id go to ONE adapter log line keyed by the movement's
  ref. Whether even the fixed copy says too much (it still reveals the
  recipient cannot receive) is the owner's call. Pinned by the restriction
  cases in `FineractClientContractTest`, `AccountRestrictedResponseTest` and
  `TransactionFlowIntegrationTest`.
* **Every client refusal of a TRANSFER is fixed copy, not just a block's.**
  A transfer is the one write that touches someone else's account, and
  Fineract's sentences on that path name accounts by internal id and state
  ("Savings account with identifier 12 does not exist", "Trying to transfer
  from USD to ZWG"). `FineractErrorMapper.transferRefusal` (codes read from
  the fork) answers insufficient balance — raised only by the SOURCE's
  withdrawal leg, `handleDeposit` has no balance check — with "There is not
  enough money in your account for this payment.", different currencies
  (about the destination) with the recipient copy above, and EVERYTHING else
  with "The banking system refused this payment." — including "account is
  not active", which both legs raise with the same code and args, so it can
  never be called the sender's. The two account reads before the write
  (`FineractAdapter.transferSide`) follow the same rule: a destination
  Fineract does not know reads exactly like one that cannot receive (no
  existence probe, no id echoed). Ops get the Fineract code — never an
  account id or sentence — in one INFO line keyed by ref. Deposits and
  withdrawals touch only the caller's own account and keep Fineract's
  wording. A permission Fineract refuses OUR AppUser on a transfer
  (`error.msg.not.authorized`) is still `CoreAuthException` — 502, ledger
  `core_auth_failed` — never the fixed-copy decline: `transferRefusal` only
  rewords refusals of the customer's request. The one transfer refusal that is not fixed copy never reaches
  Fineract: an amount not in the cell's currency is refused by the adapter in
  its own words, naming only the two currencies (documented as the transfer
  422's fourth detail). A same-key replay of a `core_auth_failed` / `core_unreachable` /
  `core_server_error` row answers fixed copy too
  (`MovementService.replayedFailureMessage`, deciding "ours" with the one
  `LedgeredMovementExecutor.isOperationalFailure`): the stored message is
  adapter detail the first (generic 502/503) answer never showed. Pinned by
  `FineractTransferRefusalContractTest` and `MovementServiceRestrictionTest`.
* **The account listing carries the bank's block**, so nothing pays a second
  call to learn it. `DepositAccountRef` / `DepositAccountSummary` carry an
  `AccountRestriction` (`NONE` / `DEBITS_BLOCKED` / `CREDITS_BLOCKED` /
  `FULLY_BLOCKED`, never null). Fineract: the listing's savings `subStatus`
  (read from the fork — ONE value, 400 block / 500 blockCredit / 600
  blockDebit, everything else blocks nothing; blocking the second direction of
  a half-blocked account stores 400, so "both directions" always arrives as a
  full block; Gson writes the id AND the derived booleans, and either decides).
  It is ADVISORY: a missing value is `NONE`, and the core still refuses every
  write the block covers. `MovementService` refuses a withdraw/transfer whose
  SOURCE the ownership listing shows debit- or fully blocked with the same
  403 `account_restricted` — before the step-up token is spent, the
  idempotency claim, any ledger row or core write — EXCEPT when the key
  already has a ledger row: a same-key retry of a payment that ran before the
  block must get its recorded outcome, not a "restricted" that reads as
  "failed". No ledger row records these, so they are counted on
  `innbucks.transactions.restricted_refusals{type}`. **Accepted trade-off:**
  the step-up PRESENCE check still runs first (PR #53: a tokenless
  high-value attempt costs no core call), so a blocked source at or above the
  threshold is told `account_restricted` only on the token-bearing retry,
  after one SMS approval (bounded by the per-customer step-up allowance,
  slice 11). Checking the block first would cost every high-value payment a
  second listing to spare a rare blocked customer one SMS, and a full block
  signs the customer out anyway. **The per-tier limits (slice 11) run before
  both, for the same reason:** the advisory limit check is local and the
  block is only known from the listing, the first core call on the path. So
  a blocked source whose payment is ALSO over a limit is answered 422
  `limit_exceeded`, not `account_restricted`. Reading the block first would
  have to precede the limits, and so the step-up presence check, putting a
  core call on every limit refusal and every token-less high-value first
  attempt (`MovementServiceTest` pins that a limit refusal makes none). The
  limit answer is still true — the payment is over the limit, block or no
  block — and costs no SMS and no state; the next attempt within the limits
  meets the listing and gets `account_restricted`. What it does mislead on:
  the refusal's `remainingMinor` / `nextTier` describe a payment the block
  will refuse anyway. Pinned by the
  sub-status cases in `FineractAccountListingContractTest`,
  `MovementServiceRestrictionTest`, `TransactionFlowIntegrationTest` and, for
  the order against the limits, the `aBlockedSource*` cases in
  `MovementServiceTest`.
* **A maker-checker-PARKED command is UNKNOWN, never a success.** Fineract
  answers a parked command with a success-shaped
  `200 {"commandId":N,"rollbackTransaction":true}` and no resourceId/echo —
  before the guard, a parked deposit closed the ledger COMPLETED and SMS'd
  the customer while zero money moved. `FineractClient.failIfParkedByMakerChecker`
  refuses that shape as `CoreUnknownOutcomeException` (reconciliation-by-ref
  then settles it: checker approves → ref appears → COMPLETED; rejects →
  positive 404 → FAILED). Pinned by the parked-command cases in
  `FineractClientContractTest`. The operational fix stays "keep the
  middleware's permission codes off the maker-checker task list" — runbook
  §"Maker-checker must not gate the middleware's commands".

## Auth model

* **Inbound (mobile → middleware)**: customer-facing JWT, HS256 by default
  (`JWT_SIGNING_KEY`); RS256-with-`kid` minting + dual-verify decoder are
  SHIPPED behind `JWT_SIGNING_ALG`/`JWT_PRIVATE_KEY`/`JWT_PUBLIC_KEY`
  (slice 5 — flip in the staged order in `.env.example`). Issued by
  `POST /auth/login` (MSISDN + Argon2id PIN → 10-min access + 30-day
  rotating opaque refresh, family revocation on replay AND on device
  mismatch — the refresh token only rotates on the device it was issued to;
  a PIN set or reset revokes EVERY family the customer holds, and so does a
  FULL bank block on the wallet, at the next refresh).
  `sub` = customer UUID; claims: `country`, `kyc_tier`, `scopes`, `did`,
  `auth_time` — exactly these, pinned by `JwtIssuerClaimsTest`. **No
  national-ID derivative**: `nid_hash` (the keyed hash) was dropped because
  nothing server-side read it and the token is readable by whoever holds it,
  so it was a stable personal identifier on the device and in every log that
  captures a bearer. Do not add it back; the app must not rely on it.
  High-value withdrawals/transfers additionally need a step-up SMS approval
  bound to the exact transaction (`X-Step-Up-Token`; `innbucks.stepup.*`),
  and every withdrawal/transfer is checked against the caller's per-tier
  payment limits first (slice 11).
* **Refresh deliberately IGNORES the wrong-PIN lock.** Anyone can type wrong
  PINs against a number, so gating refresh on `locked` would be a
  sign-out-everywhere DoS on any customer. Sessions end only by explicit
  actions: a PIN set/reset, a replay or device mismatch, or the bank's FULL
  block (all above).
* **SMS/notifications ride the InnBucks notification gateway**
  (`NOTIFY_PROVIDER=innbucks-gateway` + `NOTIFY_API_*` — same platform
  gateway as the ticketing fleet; email surface pinned for later), with an
  optional WhatsApp fallback channel (`WHATSAPP_FALLBACK_ENABLED` +
  `WHATSAPP_GATEWAY_URL`/`WHATSAPP_API_KEY`). The `console` provider is a
  dev/UAT stub only — deployment profiles scream at boot on it.
* **Verification/step-up tokens are signed with a SEPARATE key**
  (`VERIFICATION_SIGNING_KEY`). Equal keys = access-token minter can mint
  PIN-reset tokens (account takeover); `ProductionSecretsGuard` refuses to
  boot on equality, in every environment.
* **Outbound (middleware → Fineract)**: HTTP Basic with TWO least-privilege
  AppUsers (`innbucks-mw-read` / `innbucks-mw-write`), per-command Fineract
  permissions, never `ALL_FUNCTIONS`. Both roles also hold `BYPASS_TWOFACTOR`
  (`SERVICE_PERMS` in `provision-lib.sh`; owner's approval 2026-12-11), because
  with staff two-factor sign-in switched on Fineract refuses every call by a
  user without it that carries no token, and a service account has nobody to
  type a code. Never grant it to a person's role. Runbook "Staff two-factor
  sign-in" is the switch-on order. `Fineract-Platform-TenantId` pinned per
  cell. The customer JWT NEVER reaches Fineract. Fineract's self-service API
  is DEAD upstream (FINERACT-2480 removed it as insecure) — do not resurrect.
* **Identity tokens: a third party learns WHO the customer is, never holds
  a token that acts for them.** The Magaya app's profile-picture function
  needed the caller's number, and was being handed the app's own access token
  (`customer:write`: it can move money for 10 minutes). `POST /me/identity-token`
  (app's token, `customer:read`) mints a token whose ONLY scope is
  `identity:read` — no KYC tier, no device, cannot mint another; it expires 2
  minutes after issue, plus the decoder's 60 s skew, and is reusable until
  then — and
  `GET /me/identity` (that scope only; the app's token is refused there) answers
  `{customerId, msisdn}`. **Two locks, on purpose:** every other authenticated
  path needs a `customer:*` scope at the security FILTER
  (`SecurityConfig`: `anyRequest().hasAnyAuthority(...)`) as well as in its own
  `@PreAuthorize`, so an endpoint that forgets its annotation is still closed to
  identity tokens (`ScopeDeniedHandler` gives the filter's 403 the same
  `insufficient_scope` body). **Never add `identity:read` to a login/refresh
  token, and never accept it on an endpoint that returns more than identity.**
  It shares the access token's issuer and audience and names no relying party:
  fine for ONE third party; give it a per-party audience before a second one
  receives these tokens. Pinned by `IdentityTokenIntegrationTest`.
* Customer ↔ core mapping: `customer.core_provider` + `customer.core_external_id`;
  for Fineract the client `externalId` = our customer UUID (client-assigned,
  crash-recoverable by GET).

## Security invariants (A02/A09 — a change that weakens any needs a called-out reason)

* **Fail-closed secrets guard** (`ProductionSecretsGuard`): "deployment" = an
  active-profile set with NO `dev`/`test`/`it`/`local` profile, **including
  the empty set**. Boot-required, ≥32 chars, no placeholder markers:
  `JWT_SIGNING_KEY`, `VERIFICATION_SIGNING_KEY`, `NATIONAL_ID_HMAC_KEY`,
  `OTP_HMAC_SECRET`, `AUDIT_HMAC_SECRET` (+ non-blank `DATASOURCE_PASSWORD`).
  Generate each: `openssl rand -base64 48`. All distinct values.
* **Low-entropy secrets are HMAC-keyed, never bare-hashed**: OTP codes
  (`OtpHasher`), national IDs (`NationalIdHasher`), and the idempotency
  request fingerprint (`IdempotencyFingerprinter`), because it covers
  `/register`'s body, national ID included. PINs: Argon2id
  (`PinHasher`). Refresh tokens: SHA-256 of a high-entropy opaque secret.
  The fingerprint's key is a SUB-KEY of `NATIONAL_ID_HMAC_KEY`
  (`HMAC(key, 0xFF ‖ label)`), not a new secret: it protects what that key
  already protects, and that key is never casually rotated. The 0xFF is the
  domain separation — UTF-8 never contains it, so no "national ID" a
  registrant types can make `NationalIdHasher` store the sub-key; a plain-text
  label could. Rotating `NATIONAL_ID_HMAC_KEY` therefore also re-keys
  in-flight fingerprints: a same-key retry within the TTL answers 422 (never a
  second execution) — drain `idempotency_record` (one TTL) first. Stored as
  `v2:` + base64url (46 chars, fits the VARCHAR(64)); an unprefixed value is
  the pre-keyed SHA-256 hex and still matches until it expires.
  The KYC path does not lean on that key: what it hands `IdempotencyService`
  carries an HMAC, never the low-entropy value itself (slice 12).
* **KYC data is sealed, and its key is kept apart from it** (slice 12): every
  typed ID, address and photo is an AES-256-GCM envelope (`KycCipher`: key-id
  prefix, random nonce, row/column AAD) under keys from a key FILE that is
  never an env value and never in a backup. Guarded only while
  `KYC_ENABLED=true`.
* **The two Fineract AppUsers are stored at bcrypt cost 6, `mifos` at 10** —
  the same entropy argument, run the other way. Fineract's
  `DaoAuthenticationProvider` has NO verification cache, so `matches()` runs on
  EVERY request and every money movement pays the hash; cost 10 measured 187ms
  vs cost 6 at 98ms (staging, 2026-08-27) — ~85ms of pure CPU per call. It is
  safe ONLY because `provision-cell.sh --gen-password` mints ~122 bits (20
  chars × 68-char alphabet): at that size the search space is the defence and
  the KDF cost is irrelevant. **Check the plaintext is still generated before
  ever writing a cost-6 hash** — a memorable password there makes cost 6
  indefensible. `mifos` keeps 10 (interactive, low-volume). **Not durable:**
  the cost lives in the hash, not in config, so ANY password change through
  Fineract's API silently re-hashes at 10 and reverts it, with no error —
  re-apply and verify `{bcrypt}$2b$06$` after every rotation. Full reasoning,
  measurement and procedure in `docs/fineract-cell-runbook.md`.
* **Tamper-evident audit chain**: every `audit_event` row carries `row_hmac`
  (content seal) + `chain_hmac = HMAC(key, prev ‖ row_hmac)` (deletion/reorder
  evidence), serialised via `audit_chain_head` `SELECT … FOR UPDATE` in a
  REQUIRES_NEW tx. Nightly `AuditIntegrityVerifier`: content tamper →
  `innbucks.audit.integrity.broken` (page), chain break →
  `innbucks.audit.chain.broken` (ticket). This chain carries the real customer
  identity per money movement — it is the compensating control for Fineract
  attributing everything to the service account. Launch gate, not polish.
* **A PIN change signs the customer out everywhere, and a rotation in flight
  cannot outrun it.** `PinService` revokes every refresh family in the PIN
  change's own transaction (`RefreshTokenService.revokeAllSessions`,
  `MANDATORY`; audited on the `PIN_SET`/`PIN_RESET` row as
  `refreshTokensRevoked`). Two halves make it hold: the revoke takes the
  customer row `FOR NO KEY UPDATE` and every rotation takes it `FOR SHARE`
  before minting (they conflict; neither blocks the KEY SHARE behind FK
  INSERTs), so the revoking UPDATE either sees the successor or the rotation
  sees the revocation — without it, a successor committed after the revoking
  statement's snapshot survives, and a client refreshing in a loop sits in
  that window most of the time. And rotation marks the presented row with a
  guarded `markReplaced` (`… AND revoked_at IS NULL AND replaced_by_jti IS
  NULL`), never a whole-row `save()`, which wrote the stale `revoked_at =
  NULL` it had read back over a committed revocation (logout included). The
  `replaced_by_jti` half makes two OVERLAPPING rotations of one token a
  replay, exactly as they are one request apart: both read the row unrotated,
  the second's UPDATE waits on the first's row lock, and Postgres re-evaluates
  the WHERE on the committed row — guarded on revocation alone it still
  matched, both answered 200, and the family forked into two live chains with
  no `REFRESH_REPLAY_DETECTED` (the theft signal silent for an attacker racing
  the real holder). On 0 rows rotation re-reads the row: revoked → invalid;
  rotated → replay (family revoked, the winner's successor included;
  audited; stamped with the time AFTER the lock wait, so the successor is
  never revoked before it was issued). **The app must single-flight
  `/auth/refresh`**: before this guard, overlapping refreshes forked and both
  kept a session; now they sign the customer out, and the winner's 200
  carries tokens that are already revoked. The Swagger on `/auth/refresh` says so;
  tell the app developer before deploying a build with this guard.
  Access tokens are NOT revoked — see the deferred list. Pinned by
  `PinResetSignOutIntegrationTest` (both interleavings, forced with an open
  transaction), `RefreshRotationRaceIntegrationTest` (the overlapping double
  submit, forced the same way) and `RefreshTokenServiceTest`.
* **A FULL bank block ends the customer's sessions at their next refresh**
  (`AccountBlockSessionGuard`, from `LoginController.refresh`). Staff
  restrict a customer by blocking the wallet in the back office; the core
  stops the money at once, and the next refresh (about one access-token
  lifetime) reads the block from the account listing, revokes EVERY family
  (`revokeAllSessions`, reason `account_blocked`, in its own short
  transaction), audits `REFRESH_BLOCKED_ACCOUNT_RESTRICTED`
  (`refreshTokensRevoked`) and answers 403 `account_restricted`; nothing is
  rotated. **Sequence: read the token, read the core, THEN spend the
  token.** `RefreshTokenService.liveSessionCustomer` is a single read (no
  lock, nothing spent) that lets only a live token (known, unrevoked,
  unexpired, not a replay, on its own device) cost a core read or learn of a
  block; the core is read with no transaction open; only then does `rotate()`
  spend the token, re-checking everything under its lock — it stays the ONE
  place a replay or device mismatch revokes a family. What the order buys is
  narrow: nothing is rotated on a full block, and a refresh that fails in the
  guard's own path (the revoke transaction cannot commit, say) leaves the
  token unspent for the client to present again. **It does NOT protect a
  client that gives up waiting**: nothing stops the refresh when the client
  does, so `rotate()` still spends the token after a client timeout or a
  dropped connection, the successor is lost with the response, and the retry
  with the old token is a replay that revokes the family — whichever order
  the read and the rotation run in, and exactly as any lost refresh response
  always has. **The bound is the only thing keeping a slow core from signing
  customers out**: a refresh answers within `…timeout` plus a rotation, which
  must stay well under the app's HTTP timeout — never raise `…timeout` towards
  it on the strength of the ordering. **Latency is bounded as well as errors**: the read runs off the request
  thread, at most `innbucks.auth.refresh-block-check.max-concurrent-reads` (8)
  at once and NEVER queued, and the refresh waits at most `…timeout` (2s) —
  far under a mobile client's HTTP timeout. Without it, one hung listing (the
  adapter retries a 10 s read three times, and the breaker opens only after
  calls FINISH) held each refresh's Tomcat thread ~30 s, enough to starve
  `/auth/login` and every other endpoint during a Fineract stall. A read past
  the timeout is ABANDONED, never interrupted (an interrupt would count a
  merely-slow call as a failure on the breaker payments share) and never
  cancelled (it keeps its slot until the core answers); with every slot busy
  a refresh skips the check at once, so the extra load on a struggling core
  is bounded by the slots. **A slot is a `Semaphore` permit that the read
  gives back as its own last act**, before its future completes, over a
  thread pool that never refuses a task — so `busy` means exactly "every slot
  holds an unfinished read". A read that never reaches a thread gives its
  permit back at once, at most once (`releaseOnce`): the pool lets an
  `OutOfMemoryError: unable to create native thread` out of `submit`, and a
  permit lost that way is never returned — lose them all and every refresh
  is `busy`, the block check off until a restart, with Fineract healthy.
  Never bound it with a fixed pool over a
  `SynchronousQueue` + `AbortPolicy`: that pool also refuses the read made just
  after the previous one FINISHED (its thread is not yet back waiting), which
  skipped the block check with the slot free on a few percent of back-to-back
  refreshes and made the MDC test flaky in CI.
  What remains is the exposure every single-use rotation has: a lost refresh
  response costs the session. A client whose own timeout is shorter than the
  server's answer, and which retries the same token, is a replay whether the
  retry lands after the first rotation or overlaps it (see the guarded
  `markReplaced` above) — as before this check existed, only with up to the
  budget added to how long a refresh can take. A DEBIT- or CREDIT-only block does NOT
  end sessions: it is the bank's payment pause, and the customer may still
  need balances, statements and incoming money — signing out would make a
  pause a lockout. **Fails OPEN** on every read failure (Fineract down,
  breaker open, our credential refused, a bad listing) and on every slow one:
  the money is already blocked in the core, and failing closed — or waiting —
  would sign customers out on a blip. Counted on
  `innbucks.auth.refresh.block_check{outcome}` (`none`, `debits_blocked`,
  `credits_blocked`, `fully_blocked`, `unmapped`, `read_failed`,
  `timed_out`, `busy`; all registered at 0); a sustained `read_failed`,
  `timed_out` or `busy` means blocks are not ending sessions. A customer with
  no core mapping is skipped. **Stated limits:** `/auth/login` is not gated,
  so a blocked customer can sign in again and keeps one access-token lifetime
  of read access until that session's first refresh; and an access token
  already issued lives out its TTL. Pinned by `AccountBlockSessionGuardTest`
  (incl. no transaction during the core read, one around the revoke, the
  bounded wait, busy only when every slot holds an unfinished read — 500
  back-to-back refreshes on one slot, never one `busy` — no interrupt, MDC
  carried),
  `RefreshTokenServiceTest` (the liveness read spends and revokes nothing),
  `RefreshAccountRestrictedResponseTest` (the order; a fault in the guard path
  rotates nothing) and `RefreshAccountBlockIntegrationTest` (the token is
  unspent while the core is read; a hung core answers within the budget).
* **Idempotency claim-row**: `IdempotencyService` claims the key with
  `INSERT … ON CONFLICT DO NOTHING` (status 0 sentinel) BEFORE running work —
  concurrent same-key requests can never double-execute. Replays return the
  ORIGINAL stored status. Same key + different body → 422; fresh claim in
  flight → 409; stale claim (>60s) taken over.
* **`POST /transactions/deposit` is an unfunded cash-in, shut by TWO
  independent locks, both closed by default — the core's once the cell has
  been provisioned by a `provision-cell.sh` that carries it.** A cell
  provisioned before the lock keeps the permission until the script runs there
  again: a one-time rollout step, not an image roll (Operational conventions;
  runbook §4 "One-time rollout"). (1) The middleware's switch,
  `innbucks.transactions.deposit.enabled` / `TRANSACTIONS_DEPOSIT_ENABLED`
  (`DepositGate`, below). (2) The core's permission: `provision-cell.sh` grants
  the write AppUser `DEPOSIT_SAVINGSACCOUNT` only when the box sets
  `MIDDLEWARE_CUSTOMER_DEPOSITS=1` in its gitignored `deploy/fineract/.env`, and
  otherwise REVOKES it, so Fineract refuses the deposit even when (1) is wrong.
  The second lock exists because the first is one line in a gitignored `.env`
  that a copy from staging would carry to production. Its opt-in is per box,
  never in a cell file: `cell.zw.env` is shared by staging and production, and
  the script refuses to run while any `deploy/cells/*.env` assigns it, or on
  any value but `1`/`0`/unset. A cell file cannot reach the lock another way
  either: step 6b refuses any `BANK_ROLE_GRANTS` entry naming
  `innbucks-mw-read`/`-write` (the run fails until it is removed). Step 6f
  proves the lock from what Fineract will enforce (every role the user holds;
  `ALL_FUNCTIONS` counts), and runs LAST of the role steps: it used to run
  before 6b, which could grant the code back after it had printed `LOCKED`. The
  smoke proves it with a zero-amount deposit the core must refuse, and a lock
  that is not as asked FAILS the run after every other step has run. With (1)
  on and (2) closed the app gets `502 core_banking_unavailable` and a
  `FAILED`/`core_auth_failed` ledger row, never `UNKNOWN` (see the
  `FineractErrorMapper` note in slice 3a). Staging opens both; production
  neither. Selftest cases in `provision-selftest.sh`.
  **The switch, in detail.** Every customer token carries `customer:write`, and
  the endpoint books a plain savings deposit (the cell's non-cash wallet payment
  type) of any amount into the caller's own wallet: no source of funds, no
  step-up, no maximum, and the wallet product's accounting rule is None, so no
  GL trail. Open, any customer mints money and then spends it, and no outgoing
  limit means anything. Off, it answers `403 deposit_disabled` as the FIRST
  statement of `MovementService.deposit`, ahead of the per-customer
  `/transactions/*` request budget (slice 11), the customer read, the
  ownership call, the idempotency claim, the ledger row and the core. Ahead of
  the budget on purpose: the refusal costs nothing, and charging it to the one
  budget all three endpoints share would let an app that still calls deposit on
  a switched-off cell eat the customer's withdrawals and transfers (pinned by
  `MovementServiceTest.aSwitchedOffDepositSpendsNoneOfThePaymentBudget`). Like
  `step_up_required`, a refusal is a counter
  (`innbucks.transactions.deposit.refused`, registered at 0) and an INFO line,
  never an audit row. The property is a primitive `boolean`, so a cell whose
  config never names it is OFF. **Never on where real money is held.** Staging
  turns it on (testers fund wallets; the runbook smoke deposits), and every
  boot under a deployment profile then logs a WARN banner
  (`ProductionSecretsGuard.isDeployment`, the guard's own notion, empty set
  included). Production stays off until a FUNDED cash-in rail exists, and that
  rail is a new design, never this flag flipped. **The packaged files are the
  deployed default, and no Spring test reads them**: the test suite turns the
  switch on in `middleware-app/src/test/resources/application.yaml`, which
  REPLACES the main file on the test classpath. So `PackagedDepositDefaultTest`
  reads `src/main/resources` from disk and fails if the default, or any
  packaged profile but `dev`, resolves ON with the variable unset. A staging
  cell turns it on with the variable, never a packaged file. Also pinned by
  `DepositGateTest`, `TransactionControllerDepositSwitchTest` and
  `DepositDisabledFlowIntegrationTest`.
* **Credential-spray detection** (`anomaly/AuthAnomalyDetector`): the
  brute-force shape the other two controls are blind to — one source trying a
  FEW PINs against MANY accounts. Per-account lockout fires at 7 failures (so
  an attacker stops at 5 and moves on) and the per-IP bucket allows 15
  logins/min (21,600 "legal" attempts a day), so a spray across 10,000 MSISDNs
  currently triggers nothing. Thresholds count **DISTINCT ACCOUNTS per source
  per window, never attempts** — that asymmetry is what makes auto-blocking
  safe behind NAT (an office legitimately produces many failures from one
  address, but not against 30 different accounts in 15 minutes). Alert at 10,
  block the source from the auth endpoints at 30 (`innbucks.security.anomaly.*`
  / `AUTH_ANOMALY_*`; `block-enabled=false` runs observe-only while tuning).
  Fires ONCE per source per window — auditing every failure would serialise an
  attack on `audit_chain_head`'s row lock and take money movements down with
  it. **Nothing in the detector may throw**: it runs on the sign-in path, and a
  monitoring fault must never become an auth outage — it fails open, loudly.
  Depends on correct client-IP resolution, so it is only as good as
  `RATE_LIMIT_TRUSTED_PROXY_COUNT` (0 = every user collapses into one
  "source"). Metrics `innbucks.auth.failures` (the rate signal — Prometheus
  catches the botnet case the per-source detector cannot) and
  `innbucks.auth.spray.detected`; rules in
  `deploy/prometheus/auth-anomaly-alerts.yml`. Pinned by
  `AuthAnomalyDetectorTest` + the block cases in `AuthRateLimitFilterTest`.
* **The failed-PIN counter is ONE atomic statement, and `LoginService.login`
  owns NO transaction.** `CustomerLockoutStore` increments
  `failed_pin_attempts` and applies the lockout transition in a single
  `UPDATE … RETURNING` (guard `failed_pin_attempts + 1 >= ?` — Postgres
  evaluates SET-list expressions against the OLD row, so the `+ 1` is
  load-bearing and the short spelling silently moves the lock from the 7th
  wrong PIN to the 8th). It replaced a read-modify-write under which K racing
  wrong PINs advanced the counter by 1, so a concurrent attacker never reached
  the cap at all. **Never re-add `@Transactional` to `login()`** (nor to the
  store): a transaction acquires its pooled connection EAGERLY at begin and
  would hold it across the ~100-300ms Argon2id compare — including the
  dummy-hash burn on the unknown-MSISDN branch, the highest-volume path under
  a spray — draining the pool with threads doing arithmetic. The increment now
  survives the thrown `InvalidCredentialsException` because it commits on an
  autocommit connection before the throw, NOT because of `noRollbackFor`.
  Pinned by `CustomerLockoutStoreIntegrationTest`,
  `LoginLockoutConcurrencyIntegrationTest` and
  `LoginServiceTransactionBoundaryTest`.
* **CI supply chain**: every third-party GitHub Action is pinned to an
  immutable commit SHA with a `# vX.Y.Z` comment. Least-privilege
  `permissions:` per workflow.
* **Release pipeline** (`.github/workflows/release.yml`): a merge to `main` or
  a `v*` tag runs the FULL test suite as a gate, builds the image, Trivy-scans
  CRITICAL/HIGH against the governed `.trivyignore` BEFORE any push, then
  pushes `ghcr.io/mpofuslim/innbucks-middleware:{latest,sha-<commit>}` with a
  SLSA provenance attestation + SBOM. The test gate exists because the
  Dockerfile builds with `-DskipTests` — without it a merge could publish a
  fully-attested image that was never tested. Deploys PULL a pinned
  `sha-<commit>`; building on the box yields an unscanned, unattested image
  and is a debugging tool, not a deploy.
  **Called-out exception (the repo was found PRIVATE on 2026-12-07):** the
  `Attest build provenance` step is gated on
  `github.event.repository.private == false`. GitHub does not store
  build-provenance attestations for a private repository owned by a user
  account; the step failed `Feature not available for user-owned private
  repositories` as the LAST step, after the scan and the push, so the run on
  `c13cbb2` was red with its image already in GHCR. Only the GitHub-native
  attestation is lost: images still carry buildx SLSA provenance
  (`provenance: mode=max`) and an SBOM, and Trivy still gates the push.
  `gh attestation verify` finds nothing for an image built while the repo is
  private. The step runs again by itself if the repo goes public or moves to
  an organisation. **A red Release run does not by itself mean the image is
  missing:** read which step failed before calling a deploy blocked.

## Caching policy — names only, never money

`CustomerNameResolver` (middleware-core) is the ONE cache in front of the core,
and it caches ONE thing: a customer's first/last name, keyed by
`core_external_id`, `expireAfterWrite` (`innbucks.core.profile-cache.*`,
default 5m). Three paths needed a name and each paid a full `getProfile`:
`GET /me/profile` (polled), `/accounts/lookup`, and the credit leg of every
transfer alert.

**Do NOT turn this into a caching decorator around `CoreBankingPort`.** The
safety argument is entirely about scope: nothing in this service DECIDES on a
name. Ownership comes from the core's live account list, money from the live
balance read, account status from the local row — a cached balance or a cached
account list would be a correctness bug no TTL makes safe. In
`RecipientLookupService` the ordering is load-bearing: the live ownership check
runs BEFORE the cached name, so a cached name can never resurrect a recipient
the core no longer lists.

Other invariants: **successes only** (a thrown exception or a null profile is
never cached, so a core blip cannot pin a miss for a whole TTL); the TTL is a
**staleness budget** — the worst-case delay before a teller's correction in the
core reaches the app; and because this middleware has no name-write path, TTL is
the complete invalidation story. **If a name-write path is ever added here it
MUST call `invalidate(coreExternalId)`.** Watch
`innbucks.core.profile_cache{outcome=hit|miss}`. Pinned by
`CustomerNameResolverTest`.

`TransactionNotifier.CoreReads` is NOT a second cache and is not covered by the
rule above: it is a memo scoped to ONE `deliver()` call — sub-second, discarded
after, never shared between deliveries or threads, no TTL. Both legs of a
transfer describe the same instant, so fetching an account once is strictly
more consistent than fetching it twice milliseconds apart. It memoizes
**successes only**, so a failed read never denies the other leg its own
best-effort attempt.

## Country-aware architecture (mandatory)

* `INNBUCKS_COUNTRY` env var pins each deployment (startup fails without it).
* SPIs needing a per-country impl: `MsisdnNormalizer` (currently
  `KenyaMsisdnNormalizer`; registry fails startup if the active country has
  no normalizer), and `NationalIdValidator` (KYC, slice 12: its registry
  fails startup without one once KYC is on, and a unit test requires one per
  `Country` so a new market cannot forget it).
* Every JWT carries `country`; MDC carries it; log pattern is
  `[country,correlationId,traceId,spanId]`.

## Persistence + Spring Data JDBC gotcha (don't repeat)

* `CrudRepository.save()` on an entity with a manually-assigned `@Id` emits
  **UPDATE** (0 rows) instead of INSERT — the row never lands. Use
  **`JdbcTemplate.update()` directly** for every INSERT with a client-generated
  `@Id` (`RefreshTokenService.persist`, `DevDataSeeder`, test seeds).
  Repository `save()` is fine for UPDATEs of loaded entities.

## Spring Boot 4 modular auto-config gotcha (don't repeat)

* **Flyway** is not auto-configured by our dependency set — `config/FlywayConfig`
  runs it explicitly via `@PostConstruct flyway.migrate()`. Don't remove it.
* No auto `ObjectMapper` bean either — `IdempotencyConfig` provides it.
* `EndpointRequest.toAnyEndpoint()` moved package — `SecurityConfig` uses a
  plain `/actuator/**` matcher.
* `@AutoConfigureMockMvc` moved — tests build `MockMvc` manually via
  `MockMvcBuilders.webAppContextSetup(...).apply(springSecurity()).build()`.
* `@MockitoBean` is unreliable — controller tests use `@TestConfiguration`
  with `@Primary` `Mockito.mock(...)` beans.
* New Boot-managed deps sometimes need explicit versions (`bcprov-jdk18on`);
  Testcontainers uses the imported BOM.

## Fineract wire shapes — READ THE FORK, do not infer

> [!IMPORTANT]
> **Before modelling any Fineract response, open the endpoint in
> `MpofuSlim/fineract` and read what it actually serialises.** This is not
> optional diligence — inferring the statement envelope from the Fineract docs
> instead of the source shipped a `500` on every customer statement, and cost
> three follow-up PRs to walk back.

Fineract serialises API responses with **Gson**
(`DefaultToApiJsonSerializer` → `GoogleGsonSerializerHelper`), and Gson
reflects over **FIELDS, not getters**. That one fact explains most surprises:

- `GET .../transactions/search` returns `org.springframework.data.domain.Page`
  → the JSON keys are `PageImpl`'s fields, so **`total` / `content` /
  `pageable`** — NOT `totalElements` (a getter, so Gson never emits it) and
  NOT Fineract's legacy `totalFilteredRecords` / `pageItems` wrapper, which
  other endpoints genuinely do use.
- `LocalDate` → `LocalDateAdapter` → a **`[yyyy, m, d]` ARRAY**, not an ISO
  string.
- `ExternalId` → `ExternalIdAdapter` → a **bare string**, or `JsonNull` when
  empty; Gson drops nulls, so the key is usually just absent.
- Plain enums (e.g. `TransactionEntryType`) have no adapter → `"CREDIT"` /
  `"DEBIT"`.
- `transient` fields are excluded by Gson, so they never appear.

Where to look, per endpoint: the `*ApiResource` class for the return type,
then that DTO's FIELDS, then `GoogleGsonSerializerHelper.registerTypeAdapters`
for any type with a custom rendering.

**A contract test that stubs a shape nobody observed pins your assumption, not
the upstream service** — it stays green while production 500s. Every stub
either transcribes a real response or matches a serializer read out of the
fork; say which, in the test.

> [!IMPORTANT]
> **An FE-facing doc is delivered IN THE CHAT — not committed, and never as a
> PR** (operator's decision, 2026-09-03). They forward these to the frontend
> dev directly, so a PR is pure ceremony: a link to open, copy out of and
> reformat. Write the markdown and paste it whole in the reply. Same for a
> revision — paste the new version in full, not a diff summary.
>
> The four console docs listed below predate that decision and stay as
> reference — their findings are worth keeping and are cited from here. Do not
> add to the set, and do not open a PR to revise one: put the revised markdown
> in the chat.

**`docs/savings-account-approval-api.md`** applies all of the above to the
savings lifecycle (`?command=approve|activate|reject|withdrawnByApplicant|
undoapproval`) for the **CBS back-office console**, which talks to Fineract
DIRECTLY and must keep doing so — this middleware has no admin surface, and
routing an operator action through it would put a customer-scoped JWT in front
of a back-office decision. Do not add approval endpoints here to serve that
screen. The doc is field-verified: per-command parameter whitelists are STRICT
(`checkForUnsupportedParameters` 400s on any extra key, and `activate` uniquely
rejects `note` while `undoapproval` rejects `locale`/`dateFormat`), dates are
written as strings but read back as `[y, m, d]` arrays, "future" is measured
against Fineract's BUSINESS date, and a maker-checker-parked command returns a
success-shaped 200 with `rollbackTransaction: true` and no `resourceId`.

**`docs/client-legal-form-api.md`** does the same for `POST /v1/clients` and the
Person/Entity split, for the same console and under the same
don't-route-it-through-here rule (the middleware only ever creates PERSON
clients, for individual mobile customers). The finding worth knowing even if you
never touch that screen: Fineract's name validation is **NOT keyed on
`legalFormId`**, so `firstname`+`lastname` with `legalFormId: 2` is **accepted**
— 200, no error, a company silently written into the person-shaped columns with
no `m_client_non_person` row. Entity needs `fullname` INSTEAD of the name parts
(the two are mutually exclusive) plus the optional `clientNonPersonDetails`
block, and `legalFormId` is asymmetric: sent as an integer, read back as a
`legalForm` OBJECT. Two more, measured on the cell 2026-09-02 (an earlier
revision of the doc said `clientNonPersonDetails` was all-optional — it is not):
the block is optional but **`constitutionId` is required whenever it is sent**
(the `ClientNonPerson` constructor always validates), so a cell with no
`Constitution` code values cannot record company details at all; and **on
UPDATE the block is silently discarded unless the body also carries
`legalFormId: 2`** — a clean 200 whose `changes` names only the other fields —
because the create-when-absent branch reads the legal form from the request,
not from the stored row. Same silent-write family as the finding above, one
verb along.

**`docs/running-reports-api.md`** covers `GET /v1/runreports/{name}` for the same
console, and carries a finding that applies FAR beyond reports: **a 403 from
Fineract does NOT mean "not authorised."** `PlatformDataIntegrityExceptionMapper:52`
and `PlatformDomainRuleExceptionMapper:53` both map to `Status.FORBIDDEN`, so a
SQL failure and a business-rule veto are indistinguishable from a real permission
denial by status alone — read `errors[].userMessageGlobalisationCode` from the
body instead. (`FineractErrorMapper` splits Fineract's 403 on exactly that:
the permission-denial code `error.msg.not.authorized` is auth, everything else
a domain veto. It used to look for the words "permission"/"authorization",
which Fineract's real denial body never contains — "User has no authority to:
X" — so every permission denial read as a veto and reached the customer as
`422 core_rejected` naming the permission. The same care is owed anywhere else
a 403 is interpreted.) Report parameters ride a `R_<variable>`
prefix that `AbstractReportingProcessService:36-47` strips — anything unprefixed
is silently ignored — and `ReportParameterData` does NOT expose
`parameter_variable`, so the name→variable map has to come from
`stretchy_parameter`.

**`docs/msisdn-format-console.md`** is the console's phone-number contract, and
differs from the three above in one way: the RULE is ours, not Fineract's.
Fineract's `mobileNo` is an unvalidated free-text column, so the console had
been storing whatever was typed (`0777112356` next to `+263777777777`), while
every customer-facing path here normalises through `ZimbabweMsisdnNormalizer`
first (`RegisterService:77`, `LoginService:91`, `OtpService`,
`RecipientLookupService:103`). The doc tells the console to mirror that
normalizer branch for branch — including its two fail-closed rules: letters or
stray symbols reject rather than get stripped, and only mobile prefixes (71
NetOne, 73 Telecel, 77/78/79 Econet — 79 added 2026-09-30) are valid, because these numbers exist to
receive OTPs. **The mixed formatting breaks search, not money** — recipient
lookup keys on our own `customer` table, never on Fineract's `mobileNo` — so
it is hygiene, not an incident. A console that accepts what the middleware
would reject creates records the app can never match, which is the actual
reason to copy the rule rather than fork it.

## Tests

* Unit tests live beside their classes in `middleware-core` /
  `middleware-corebanking-api` (no Spring context, no Docker).
* `@SpringBootTest` integration tests live in `middleware-app`, use the shared
  Postgres **Testcontainer** via `support/PostgresTestContainer` `@Import` +
  `@ServiceConnection`, `TRUNCATE` their tables in `@BeforeEach`, and seed via
  `JdbcTemplate` (not `repository.save`). They need Docker — CI runs them.
* Every external-HTTP client added here MUST get a standalone-WireMock
  contract test (no `@SpringBootTest`): one test per observed response shape,
  outbound wire-contract verification (`wireMock.verify(...)`), a
  connect-refused case, and guard-rail `verify(0, ...)` cases. This is the
  definition of done for the Fineract adapter.

## Operational conventions

* **No real secrets in committed files.** `application-dev.yaml` carries only
  marked `dev-only` placeholders (the marker is load-bearing — the guard
  rejects it under deployment profiles). `.env.example` committed, `.env`
  gitignored.
* Swagger UI at `http://localhost:8090/swagger-ui.html` (dev/uat), disabled in
  prod. Every controller: `@Tag` + `@Operation` + `@ApiResponses`; every DTO
  record: `@Schema` descriptions + examples. Public endpoints carry
  `@SecurityRequirements({})`.
* Containers pin `-Duser.timezone=UTC` in the Dockerfile ENTRYPOINT.
* **More than one copy per cell is safe (slice 13).** Every scheduled job runs
  under a database lock (`job_lock`), and the rate limits and the spray
  detector live in the database by default (`CLUSTER_SHARED_STATE=postgres`).
  `memory` brings back the per-container state, correct only for ONE copy.
  What stays per copy on purpose: the KYC upload/decode semaphores and the
  refresh block-check slots (they bound THIS container's memory and threads),
  and the customer-name cache (a staleness budget, see Caching policy).
* **The deposit switch is per environment, and so is the core's lock.**
  Staging's `.env` carries `TRANSACTIONS_DEPOSIT_ENABLED=true` AND its
  `deploy/fineract/.env` carries `MIDDLEWARE_CUSTOMER_DEPOSITS=1`; production's
  carry neither, its boot must log `Customer deposits: OFF`, and its
  `provision-cell.sh` step 6f must print `LOCKED`. On a cell rolling to the
  first image with the switch, add the staging line BEFORE the roll, or staging
  stops taking deposits on that roll; likewise add the opt-in before
  re-provisioning staging, because a run without it revokes the permission.
  Re-provisioning production with no change closes the core lock, and **that
  re-provision is REQUIRED, once, on every cell provisioned before the lock**:
  the permission lives in Fineract's roles, so rolling the image leaves it in
  place and the switch stays the only lock there. Done means the run exits 0
  and 6f prints `LOCKED`. Runbook §4 ("Customer deposits at the core", "One-time
  rollout") and §5.

## Environments (EC2, af-south-1)

Three boxes, deployed to over SSH by the operator. **Treat this repo as
PUBLIC — never commit hostnames/IPs, key filenames, or anything else that
targets these machines.** It was public for most of its life (so its history
has been readable by anyone) and was found private on 2026-12-07; the rule
does not depend on which it is today. Connection details live in the operator's local
`~/.ssh/config` under these Host aliases; ask the operator to run commands
there, or reference the aliases when writing runbook snippets:

* `innbucks-ticketing-staging` — staging box running the ticketing fleet.
* `innbucks-cbs-staging` — staging box for the CORE BANKING cell: the
  Fineract stack (`deploy/fineract`) + this middleware (root compose) per
  `docs/fineract-cell-runbook.md`.
* `innbucks-prod` — production. Deliberate, runbook-driven changes only.

### Deploying to a cell after a merge

> [!IMPORTANT]
> **Every time a PR merges to `main`, output the exact pull + run commands for
> the new image.** This is a standing expectation — don't make the operator ask.

Deploys are manual `docker compose` on the box. The Release workflow gates on
the test suite, Trivy-scans, pushes `ghcr.io/mpofuslim/innbucks-middleware`
as `:latest` **and** `:sha-<commit>`, and attests provenance — so the box
never builds, it pulls. Confirm the merge commit's Release run is green first.

```sh
cd ~/InnBucksMiddleware2.0
git pull

# The tag is the FULL 40-char SHA (metadata-action `type=sha,format=long`).
# A short SHA is not a tag that exists — it fails with "manifest unknown".
TAG="sha-$(git rev-parse origin/main)"

sed -i '/^IMAGE_TAG=/d' .env && echo "IMAGE_TAG=$TAG" >> .env
docker pull "ghcr.io/mpofuslim/innbucks-middleware:$TAG"

# --force-recreate is NOT optional: the compose override bind-mounts the
# truststore as a single FILE, which binds the inode; a plain restart keeps
# the old container and the old image. --no-build because the service still
# carries a build: section for the local-build fallback.
docker compose up -d --no-build --force-recreate middleware
docker compose logs -f middleware
```

Pin `IMAGE_TAG` to a `sha-` tag, never leave a cell on mutable `:latest` —
rollback is then re-pinning the previous tag and re-running the same two
commands, with the exact bytes that were running before. Full procedure
(TLS, truststore, edge, smoke) in `docs/fineract-cell-runbook.md`.

**When the merge touches `deploy/fineract/provision-*.sh`, the image roll is
not the whole deploy.** Fineract's roles and permissions change only when
`provision-cell.sh` runs on the cell, so the post-merge commands must include
that run, per cell, with what it must print. The customer-deposit lock is the
standing case: after the merge that introduced it, every non-staging cell needs
one re-provision with nothing new in `deploy/fineract/.env` (exit 0, 6f
`LOCKED`), and staging needs `MIDDLEWARE_CUSTOMER_DEPOSITS=1` added first (6f
`ON`). Until a cell has had that run, its core lock is open (runbook §4,
"One-time rollout").

## Slice progression

1. **Scaffold + core port** — multi-module build; ported OradianMiddleware's
   core-agnostic packages (auth slices 1–11 minus the Oradian-coupled
   endpoints); clean Flyway V1; `CoreBankingPort` contract; security fixes
   baked in: keyed OTP HMAC, separate verification signing key, fail-closed
   secrets guard, audit row+chain HMAC + nightly verifier, idempotency
   claim-row + stored replay status.
2. **Local transaction ledger (V2)** — `ledger` package in middleware-core,
   ported from ticketing payment-service's proven design. Write-ahead:
   `LedgeredMovementExecutor` is THE ONLY way to run a money movement (opens
   the PENDING `ledger_transaction` row in a REQUIRES_NEW tx BEFORE the core
   call, then records what actually happened). `LedgerService.transition()`
   is the single lifecycle chokepoint: legal-transitions map (PENDING →
   SUBMITTED/COMPLETED/FAILED/UNKNOWN; SUBMITTED → terminal/UNKNOWN;
   UNKNOWN → terminal/SUBMITTED; terminals immutable — illegal requests are
   refused + counted `innbucks.ledger.illegal_transitions`, never applied,
   never thrown), same-tx `ledger_transaction_event` journal, tamper-evident
   audit rows (TXN_COMPLETED/TXN_FAILED/TXN_UNKNOWN) with the real customer
   identity. Exception mapping: the four provably-not-applied core exception
   types → FAILED + rethrow; `CoreUnknownOutcomeException` → UNKNOWN,
   returned (caller renders PROCESSING); ANY unclassified exception → UNKNOWN
   + rethrow (conservative — could have fired post-send).
   `LedgerReconciliationJob` (fixed-delay, `innbucks.ledger.*` config):
   stale PENDING is PARKED as UNKNOWN (the call may have been sent —
   deliberately different from ticketing's stale→FAILED, which is only safe
   because an undelivered code can't be paid); due UNKNOWN/SUBMITTED rows
   poll `getTransaction` with per-row isolation + exponential backoff
   (`reconcile_attempts`/`next_reconcile_at`); ONLY positive core outcomes
   resolve a row; UNKNOWN rows are never auto-expired; rows parked past
   `parked-alert-threshold` trip `innbucks.ledger.parked_overdue` (operator
   page). The port is resolved via `ObjectProvider` — sweeps degrade
   gracefully until the first adapter bean lands.

3. **Fineract adapter (slice 3a)** — `middleware-adapter-fineract` is real:
   `FineractClient` (two RestClients — reads ride the read-only AppUser,
   commands the write one; `Fineract-Platform-TenantId`; `Idempotency-Key`
   on every mutation; `locale`+`dateFormat` in every date-bearing body;
   correlation propagated as `X-Correlation-ID`), `FineractErrorMapper`
   (the taxonomy: write 5xx / HTTP 425 / read-timeout-mid-write →
   `CoreUnknownOutcomeException` because the command reached the core; only
   connect-phase failures → `CoreTransientException`; Fineract's 403
   domain-rule vetoes → `CoreClientException`, a 403 carrying
   `error.msg.not.authorized` (our AppUser lacks a permission) →
   `CoreAuthException`: an ops fault, 502 generic to the customer, ledger
   `FAILED`/`core_auth_failed`, and a same-key replay of that row shows a
   generic message, never the stored operator detail), `FineractResilience`
   (breaker both ways, retry READS ONLY),
   `FineractAdapter` (capabilities SERVER_SIDE_DEDUP +
   CLIENT_ASSIGNED_EXTERNAL_ID; savings saga create→approve→activate with
   per-leg keys `<key>:create|approve|activate`, every leg resumable by
   POSITIVE re-read of actual state — never error-string sniffing;
   cell-currency check before every write; amount-echo cross-check after —
   mismatch parks, never succeeds). Port refinements this forced:
   `getTransaction(TransactionLookup)` (reconciliation needs kind + account
   context — Fineract indexes transactions under the savings account) and
   `openDepositAccount(...)` joined the port. **Reconciliation semantics**:
   deposits/withdrawals ALWAYS attach our ref as the savings-transaction
   externalId → found=COMPLETED, reversed=FAILED, 404-by-ref=POSITIVE
   never-landed FAILED. Transfers cannot carry the ref in
   `POST /v1/accounttransfers` (queryable by `?externalId=` but not
   settable) → absent transfer stays UNKNOWN, parked for the operator; the
   customer-retry path is still fully dedup'd upstream by Idempotency-Key.
   Adapter activates on `innbucks.core.provider=fineract` (then every
   `fineract.*` property is boot-required). **`FINERACT_PAYMENT_TYPE_ID`
   is boot-required too**: Fineract validates `paymentTypeId` as `notNull()`
   on every savings deposit/withdrawal, so a cell without one 400s every
   money movement — `provision-cell.sh` creates the payment type and prints
   the id. Contract pinned by standalone
   WireMock tests (29 cases). Gotchas: colon-bearing externalIds
   (`<uuid>:wallet`) hit the wire percent-encoded (`%3A`) — WireMock stub
   URLs must match the encoded form; and the `Idempotency-Key` we send is
   NOT our key — Fineract stores it in a `VARCHAR(50)` column, so
   `FineractIdempotencyKey.forCore` re-hashes our 64-char key (plus its
   saga-leg suffix) to 22 base64url chars. Re-hash, never truncate: the leg
   suffix is at the END, so truncation would collapse create/approve/activate
   into one key and Fineract would dedup the legs against each other.

3b. **Customer-facing endpoints through the port** — the mobile surface is
   live: `POST /register` (public, `@SecurityRequirements({})`, per-IP
   rate-limited via the new `ip-register` bucket, Idempotency-Key required —
   namespaced per MSISDN via `IdempotencyKeys.namespaced(scope, key)`
   (SHA-256, unit-separator between parts); createCustomer + wallet saga with
   per-step derived keys; customer row inserted first, core mapping updated
   after; a crashed registration leaves core_external_id NULL and the next
   attempt RESUMES on that row; fully-registered MSISDN → 409), `GET
   /me/profile` + `GET /me/accounts` (local identity merged with core
   names/balances; missing core mapping → 404 customer_not_registered),
   `POST /transactions/{deposit|withdraw|transfer}` (JWT `customer:write`;
   deposit is now OFF by default, an unfunded cash-in — see Security
   invariants;
   ownership checked against the CORE's account list BEFORE any claim/write —
   source for withdraw/transfer, target for deposit; key namespaced per
   customer → becomes idempotency_record key, ledger external_ref AND the
   upstream Idempotency-Key; all movement through `LedgeredMovementExecutor`;
   crash-retry with the same key answers from the EXISTING ledger row (never
   a second row — the core would replay the same result anyway; fresh attempt
   = fresh key); COMPLETED→SUCCESS, FAILED→FAILED, everything else→
   PROCESSING), and `GET /me/accounts/{accountId}/transactions` — the customer
   STATEMENT, sourced from the CORE (not our ledger: an account also accrues
   interest postings, fees and teller corrections that never crossed this
   middleware, and a statement missing those would not reconcile against the
   balance on `/me/accounts`; the trade-off is that a movement parked as
   UNKNOWN has no confirmed core entry and appears only once it reconciles).
   Ownership checked against the core's account list BEFORE the fetch; page
   size hard-capped at 100 (`TransactionHistoryQuery` refuses limit < 1, and
   the port contract forbids an unbounded query). **Fineract gotcha — the
   statement envelope, verified against a live cell (2026-07-31), NOT
   assumed:** `/transactions/search` returns a Spring Data page keyed
   `{"total":N,"content":[…],"pageable":{…}}`. It is NOT Fineract's legacy
   `totalFilteredRecords`/`pageItems` wrapper (other endpoints do use that)
   and NOT Spring's default `totalElements`. Modelling it on the legacy names
   with a primitive `long` count 500'd every statement in production, because
   Jackson rejects a whole document over one absent primitive. All three key
   spellings are now aliased and the count is boxed; **`totalCount` is
   nullable end-to-end — null is UNKNOWN, never zero**, and clients page until
   a page returns fewer than `limit` entries. Dates arrive as `[yyyy,m,d]`
   ARRAYS from the legacy Gson serializer (ISO strings also accepted).
   `CoreBankingExceptionHandler`:
   `CoreClientException` → 422
   `core_rejected`, carrying the adapter's message verbatim — the core's own
   wording on a deposit or withdrawal (the caller's own account), NEVER the
   core's on a transfer (fixed copy, or the adapter's own cell-currency
   refusal; see "Every client refusal of a TRANSFER is fixed copy" above) —
   except its
   `CoreAccountRestrictedException` refinement → 403 `account_restricted`
   (fixed copy), auth/server/transient → 502/503
   generic (ops detail stays in logs). Amounts cross the API in MINOR units.
   Contract pinned by `RegisterFlowIntegrationTest` +
   `TransactionFlowIntegrationTest` (stub port, real Postgres).

4. **Fineract cell hardening — code half DONE; ops half is the runbook.**
   The fork (`MpofuSlim/fineract`) carries the `Release InnBucks cell image`
   workflow: pushing an immutable `innbucks-cell-N` tag builds via Jib,
   gates on Trivy (CRITICAL/HIGH, `--ignore-unfixed`, governed
   `.trivyignore`), pushes `ghcr.io/mpofuslim/fineract:sha-<commit>` +
   the cell tag, and attests provenance. This repo carries the cell kit:
   `deploy/fineract/docker-compose.yml` (own Postgres, all secrets required
   from `.env`, UTC tenant timezone, no `test` profile / no JDWP agent,
   loopback-only 8443 + the external `innbucks-cell-shared` network that the
   root compose's middleware service also joins), `provision-cell.sh`
   (idempotent: admin rotation, cell currency, zero-interest wallet savings
   product, TWO least-privilege roles/AppUsers with permission codes
   verified against the build, client Constitution / Main Business Line code
   values for the CBS console's Entity form — step 4d, NON-fatal because the
   middleware creates only PERSON clients and a back-office dropdown must not
   fail a cell stand-up, and its defaults are ZW-shaped so set
   `CLIENT_CONSTITUTIONS`/`CLIENT_BUSINESS_LINES` per market — optional smoke
   driving the adapter's exact call sequence), and
   **`docs/fineract-cell-runbook.md`** — THE procedure
   for standing up/upgrading a cell (incl. the internal-CA TLS recipe and
   the middleware truststore wiring; `deploy/fineract/ssl/` is gitignored).
   Remaining is purely operator work on the box: run the runbook.
5. **Auth completion — DONE.** Four pieces, plus the WhatsApp fallback:
   - **SMS via the InnBucks notification gateway** (platform decision: the
     SAME gateway the ticketing fleet sends through — NOT Africa's Talking).
     `notify/` package: `NotificationGatewayClient` ported from ticketing's
     proven client (`POST /auth/third-party` → cached bearer until JWT `exp`
     −30s, `X-Api-Key` on every call, one forced refresh-and-replay on 401,
     SMS body `{message, reference, destinationMsisdn}` with auto
     `IBMW-SMS-<uuid>` refs, `SmsTextSanitizer` GSM whitelist on the SMS
     path, EMAIL surface (`{subject, message, reference, destinationEmail}`,
     subject-only sanitised) pinned now for later use; never logs
     bodies/MSISDNs; HTTP/1.1 pinned for wire parity with ticketing).
     Selection is ONE explicit switch — `innbucks.notify.provider`
     (`console` | `innbucks-gateway`) in `NotificationConfig`, NOT
     `@ConditionalOnMissingBean` (bean-order roulette). Gateway mode makes
     the four `NOTIFY_API_*` values boot-required; console mode under a
     deployment profile logs a page-worthy ERROR (UAT-legal, go-live
     blocker). Delivery failure rolls back the OTP tx (no challenge row
     without a dispatched SMS) → 503 `sms_delivery_failed`. Metric:
     `innbucks.sms.sent{outcome=success|whatsapp_fallback|failure}` — alert
     on failures, treat rising fallback as an SMS-provider incident.
   - **WhatsApp fallback** (`WHATSAPP_FALLBACK_ENABLED` + gateway URL/key):
     when the SMS gateway rejects/times out, the ORIGINAL body (no GSM
     transliteration — WhatsApp renders Unicode) rides the external WhatsApp
     gateway (`POST /api/messages/custom-notification`, lowercase
     `x-api-key`, 1600-char cap — same wire shape as ticketing's client).
     Delivery fails only when every configured channel fails.
   - **Device binding at refresh rotation**: the stored `device_hash` must
     equal the presented one (constant-time; null stored = mismatch, fail
     closed). Mismatch = theft signal → whole family revoked + audit
     `REFRESH_DEVICE_MISMATCH`, surfaced as the GENERIC `refresh_invalid`
     401 (no oracle for the attacker).
   - **Step-up OTP on high-value movement**: withdraw/transfer at/above the
     caller's KYC-tier threshold (`innbucks.stepup.thresholds.*`, MINOR
     units) 403s `step_up_required` + a server-computed `txnFp`
     (SHA-256 over customerId‖type‖from‖to‖amount‖currency, 0x1F-joined —
     customer id inside means cross-customer replay is impossible).
     AUTHENTICATED `/auth/step-up/request|verify` send the OTP to the
     LOGGED-IN customer's registered MSISDN and mint a verification token
     with purpose `STEP_UP` + `txn_fp` claim; the movement accepts it only
     on fingerprint match (constant-time) and consumes the `jti`
     (single-use, same `consumed_verification_token` store as PIN flows) —
     all BEFORE the idempotency claim, so refusal leaves zero state. The
     public `/auth/otp/*` endpoints REJECT purpose STEP_UP (else an
     unauthenticated caller could SMS approval codes to arbitrary numbers /
     mint unbound tokens). Deposits never step up. Crash-retry caveat
     (accepted): a same-key retry of an executed movement needs one fresh
     approval — the alternative (not consuming) lets a captured token
     re-fire the transfer with fresh keys for its whole TTL.
   - **RS256 minting with `kid`, staged like ticketing's migration**:
     `JWT_SIGNING_ALG` (HS256 default) + optional `JWT_PRIVATE_KEY` /
     `JWT_PUBLIC_KEY` / `JWT_KEY_ID` (PEM, `\n`-escape tolerant via
     `PemKeys`). The decoder selects the verification key by the TOKEN'S own
     `alg` header (RS256 → public key, HS256 → secret; anything else
     rejected). Order: (1) `JWT_PUBLIC_KEY` everywhere + roll, (2) flip
     minting, (3) ≥ max TTL later retire the HS256 secret. Misconfig fails
     at boot, never per-request. Verification tokens stay HS256 on their own
     separate key.
   Contract pinned by `NotificationGatewayClientContractTest`,
   `WhatsAppFallbackContractTest`, `JwtIssuerRs256Test`,
   `StepUpFlowIntegrationTest`, and the device-mismatch case in
   `LoginFlowIntegrationTest`.

6. **Release workflow — DONE.** `.github/workflows/release.yml`, mirroring the
   ticketing fleet's supply chain: a `test` job GATES the image build (no
   artifact is ever attested from a red commit), build with `load: true,
   push: false` so Trivy scans the exact bytes CRITICAL/HIGH before they can
   leave the runner, then push with `provenance: mode=max` + `sbom: true` +
   a GitHub-native signed build-provenance attestation (skipped while the repo
   is private — Security invariants, "Release pipeline"). Tags `:latest` (main
   only), `:sha-<full-commit>`, and `v*` tags. `.trivyignore` is a governed
   waiver list (owner + per-CVE reasoning + review date); the Dockerfile
   runtime stage does a blanket `apk --no-cache upgrade` inside the pinned
   Alpine branch — a named-package list made the gate a tripwire on every new
   advisory — plus hard `apk info -e '<pkg>>=<fixed>'` floor assertions, but
   ONLY for CVEs whose fix exists in the branch (an assertion Alpine can't
   satisfy fails every build forever; verify with `apk policy <pkg>` before
   adding one). See the deploy commands under **Environments** above.

7. **Transaction alerts (customer SMS on every money movement) — DONE.**
   `notify/txn`: one SMS after money ACTUALLY moves — deposit, withdrawal,
   outgoing transfer, and the incoming leg when the destination account
   belongs to a customer of this cell. Rides the same `SmsSender` (so the
   same WhatsApp fallback) as OTP.
   - **The seam is `LedgerService.transition()`**, which publishes
     `SettledMovementEvent` for COMPLETED/FAILED only. Being at the one
     chokepoint means a row the reconciler resolves an hour later alerts
     exactly like one that completed on the request thread, and a future
     caller cannot forget to. SUBMITTED and UNKNOWN are deliberately SILENT —
     UNKNOWN is precisely the state where any message we could send might be
     false.
   - **Subordinate to the movement, structurally.** The listener is
     `@TransactionalEventListener(AFTER_COMMIT)` (nobody is told about a
     movement that then rolled back) `@Async` on a bounded pool (a slow
     gateway must not add latency to the money path), and NOTHING escapes it
     — an exception from an after-commit callback propagates to the caller of
     `commit()`, which would make a dead SMS gateway look like a failed
     deposit. This is the deliberate OPPOSITE of the OTP path, where delivery
     failure DOES roll the challenge back. Fire-and-forget: a crash between
     commit and send loses the message; the ledger + statement are the record.
   - **Incoming-transfer recipients are resolved POSITIVELY.** The
     `<customerUuid>:wallet` convention only yields a CANDIDATE; it is then
     confirmed against the core's own account list for that customer before
     anything is sent. Acting on the convention alone would send one
     customer's amounts to another customer's phone. A core without
     `CLIENT_ASSIGNED_EXTERNAL_ID` will need a persisted account→customer
     map here, not a convention.
   - **Copy constraints are load-bearing.** The gateway 400s on
     ``! : / ? " * ;`` — hence `Ref.` and `14.05`, never `Ref:`/`14:05`;
     `TransactionMessageComposerTest` asserts every template round-trips
     `SmsTextSanitizer` unchanged, so a colon creeping back in fails the
     build. **The recipient's leg of a transfer names the SENDER**
     (`from T.Mpofu` — initial + surname, resolved from the core, best-effort
     with the account phrase as fallback) because four digits of an account
     they have never seen identify nobody; the sender's own leg keeps the
     account, having just seen the recipient's name on the confirm screen.
     Note this is the MIRROR of `/accounts/lookup`'s masking (`Tariro M.`)
     and deliberately so — that endpoint is an oracle anyone can query by
     number, this one only reaches someone who was actually paid. A rendered
     name is capped at the length of `account ending 0000`, so naming can
     never push a message into a second segment. Messages are budgeted to ONE 160-char GSM-7 segment: a narration
     that would overflow is DROPPED (the alert still sends) rather than
     silently doubling the per-transaction SMS bill. Accounts are masked to
     their last four identifying characters, matching the `accountId` tail
     the app already shows. Timestamps render in the deployment country's
     civil zone (`Country.zoneId()`, ZW → Africa/Harare) — storage and logs
     stay UTC.
   - **Cost + config.** `innbucks.notify.transactions.*` (`TXN_ALERTS_*`):
     `enabled` (default on), `notify-on-failure` (default OFF — the app
     already renders the error and a core outage would SMS everyone who
     tried; a transfer recipient is NEVER told about a failure), zone,
     length budgets. This multiplies SMS spend by transaction volume — a
     transfer between two of our customers is two messages. Watch
     `innbucks.transaction.notifications{type,leg,outcome}`;
     `outcome=failed` rising means customers are moving money blind, and
     `outcome=dropped` means the queue saturated.
   Contract pinned by `TransactionMessageComposerTest` (exact wording),
   `TransactionNotifierTest` (routing + guard rails) and the
   `aCompletedDepositAlertsTheCustomer` / silent-on-UNKNOWN cases in
   `TransactionFlowIntegrationTest` — the last of which is the only proof the
   after-commit + async wiring actually fires in a real context.

8. **Core-initiated movement alerts (Fineract webhook) — DONE.** A teller/
   admin posting money directly in the core sends no SMS through slice 7's
   ledger seam (no ledger row → no event — found in staging when an admin
   deposit stayed silent). Closed with the core talking BACK to us:
   - **`CoreMovementListener` SPI in the port module** (the inverse of
     `CoreBankingPort`): adapters translate their core's event wire format
     into `CoreMovementObserved` and invoke it; nothing downstream learns a
     core-specific field. `CoreMovementAlertService` implements it.
   - **Fineract side**: `provision-cell.sh` (step 4c, needs
     `CORE_EVENTS_TOKEN`) registers a Web hook on SAVINGSACCOUNT
     DEPOSIT/WITHDRAWAL pointing at
     `/internal/core-events/fineract/{token}/` over the PRIVATE cell network
     (trailing slash REQUIRED — Fineract's Retrofit client rejects a
     slash-less Payload URL and posts the slashed form; the controller maps
     both spellings).
     Fineract's Web hook can set no auth header, so the token rides the URL
     and IS the auth (constant-time compare; wrong/absent token → 404, not
     401 — don't confirm the endpoint exists). Three-files-must-agree:
     controller token + SecurityConfig permitAll + nginx
     `location /middleware/internal/ { return 404; }` (runbook) —
     springdoc `paths-to-exclude` keeps it out of Swagger.
   - **The hook body is a TRIGGER, never a source of truth**: it carries the
     pre-validation request, so the only fields read are the two numeric ids,
     and everything customer-facing is POSITIVELY re-read from Fineract via
     the read credential (`findSavingsById` + `findSavingsTransactionById`).
     A lying payload cannot reach a customer.
   - **Dedup by reference**: our movements attach the ledger `external_ref`
     to the core transaction; the hook echoes it back; a ref found in our
     ledger = already alerted via the ledger seam → dropped
     (`outcome=deduped_ours`), or every app deposit would SMS twice.
     Ownership is still POSITIVELY confirmed against the core's account list
     (naming convention = candidate only), reversed transactions are silent,
     and unprovable ownership means NO message, never a guess.
   - **The hook is answered BEFORE the work runs.** The token check and the
     cheap envelope filter are inline; the re-reads, ownership listing, name
     resolution and SMS ride a separate bounded pool (`coreEventExecutor`,
     `innbucks.core.events{outcome=accepted|ignored|dropped|failed}`). Inline,
     one hook parked a Tomcat thread across that whole chain, and a teller
     batch held several at once against the same core serving customers.
     Deliberately a SEPARATE pool from the ledger seam's — different latency
     shapes, and a teller batch must not starve app-initiated alerts. The pool
     drains on graceful shutdown; an event lost to a hard kill is never
     retried (Fineract's hook dispatch is fire-and-forget with no retry to
     drive), which is the accepted cost of not holding a request thread.
   - `FINERACT_CORE_EVENTS_TOKEN` blank = webhook disabled (boot warns) — a
     cell upgrades with zero config change and simply keeps the old gap
     until the operator provisions the token + re-runs provision-cell.sh.
   Contract pinned by `FineractCoreEventControllerTest` (WireMock, 10 cases
   incl. wrong-token 404 + re-read verification), `CoreMovementAlertServiceTest`
   (dedup, ownership, never-throw) and the observed-copy cases in
   `TransactionMessageComposerTest`.

   **Cell POLICY is data; cell SAFETY is code.** Per-market policy — bank role
   grants, the maker-checker task list, control-account glCodes — lives in
   `deploy/cells/cell.<iso>.env`: committed, NON-SECRET (treat this repo as public),
   reviewable as a diff, sourced before `provision-cell.sh`, applied by its
   steps 6b–6e additively and idempotently. Deliberately NOT configurable is
   **6e's assertion that the middleware's own permission codes are never
   `can_maker_checker`** — it is derived from what step 5 GRANTS (`READ_PERMS`
   plus the write role's grant list, so a new middleware permission is
   protected automatically, never a copied list that drifts; and
   `DEPOSIT_SAVINGSACCOUNT` only on a box opted in to customer deposits, so
   production's bank may dual-control teller deposits), it runs on EVERY provision
   even on a cell that never enables maker-checker (the flag can be set from
   the console too), and it unflags + screams rather than merely warning. A
   cell file can widen what the bank dual-controls; it can never switch off the
   thing that keeps the customer rail moving. **Step 6a is the same kind:** it
   removes Fineract's seeded demo super user (`interopUser`, `ALL_FUNCTIONS`
   under a seeded password nobody manages; `SEEDED_DEMO_USERS` in
   `provision-lib.sh`) on every run, and a refused or parked delete fails the
   run. `system` is left on purpose: no role, and Fineract runs jobs as it.
   **Step 6a2 (staff password policy) splits the same way.** Policy, from the
   cell file: `STAFF_LOGIN_MAX_ATTEMPTS`, `STAFF_PASSWORD_MAX_AGE_DAYS`,
   `STAFF_PASSWORD_HISTORY_COUNT` (bounded; a bad value is refused; a key left
   out leaves the console's value, and the script never switches a control off).
   Code, every run, before any of them is switched on: the two middleware
   AppUsers and the provisioning admin are set to "password never expires" with
   login retries off (`script_accounts`), read back, and nothing is switched on
   if that did not land. Lockout needs no sign-in to trigger, so on those
   accounts it is an outage anyone can cause; expiry refuses every call until a
   person changes the password. The step ends by signing in as each AppUser,
   and a password Fineract wants renewed fails the run. Three Fineract facts it
   rests on, read from the fork: the user API never returns
   `isLoginRetriesEnabled` or the lock state (so the update's own answer is the
   only evidence, and a console cannot list locked accounts); the only unlock is
   switching that flag off and on again; and
   `force-password-reset-on-first-login` marks every account an administrator
   creates or re-passwords as "must change password", a middleware AppUser
   included, so the step does not manage it and warns while it is on. The step
   is RUN by `provision-selftest.sh` against a stub Fineract kept in files,
   because its safety is an order of writes no grep can see. Lockout and expiry
   stay unset in `cell.zw.env` until the console handles a locked account and
   an expired password (owner's direction 2026-12-07: the console integrates
   in one pass at the end). Password history is on, and only works from
   `innbucks-cell-10`: before it the reuse check compared two salted hashes and
   never matched (fork PR #53). Ordering inside 6e is the rest of
   the safety argument: flag the bank's tasks → assert → only then flip the
   global switch. Parsing + set arithmetic are in `provision-lib.sh`, covered
   by `provision-selftest.sh` (no cell, no network, 242 cases, run by CI on
   every push so its guards on the committed cell files gate a merge); the
   `_CHECKER`-sibling case there is why the check is `grep -xF` and never a
   substring match — every protected code has a `<CODE>_CHECKER` sibling whose
   flagging is normal and harmless. **The script runs `set -euo pipefail`, so a
   helper that can legitimately find nothing MUST still succeed**: a
   `grep … | head -N` returns nonzero on no-match AND when head SIGPIPEs grep
   into 141, and either kills the run silently wherever it sits. That is how the
   unknown-code "did you mean" hint exited step 6b before printing the warning
   it was computing, skipping 6c–6e and the maker-checker assertion with it —
   the same SIGPIPE trap `gen_password` already documents, twenty lines later.
   A provisioning step may fail loudly, never silently. **Same rule, second
   offender: 6b must never CREATE a role it cannot find.** A grant names a role
   the bank's operators already hold; conjuring one produces an empty role
   nobody is assigned to, granted perfectly and reported as `N code(s)
   asserted`, while the person it was for still cannot do the thing. That is
   exactly what the ZW run did with three near-miss names from a test script
   ("Test Internal Auditor" vs the cell's real "TEST Internal Audit"). Role
   names in a cell file come from the cell's own `GET /v1/roles`, and a grant
   to a role with no members is worth nothing — check `GET /v1/users` too.

   **Not every provisioning choice is market policy.** The customer-deposit
   opt-in differs between two boxes of ONE market, so it is a per-box value
   (`deploy/fineract/.env`), and the script refuses a cell file that sets it
   (Security invariants). It is also the one revoke the script makes, and only
   on the middleware's own role. **The middleware's two roles are code, not
   policy**: their codes (`READ_PERMS`/`WRITE_PERMS`) and names live in
   `provision-lib.sh`, 6b refuses a cell-file grant to either and fails the run,
   and the selftest fails on a committed one. **A check must read the state the
   run leaves behind**: the deposit-lock verification (now 6f) once ran right
   after step 5, so a later 6b grant reopened the lock after it had printed
   `LOCKED`, exit 0. Lib cases cannot see that kind of bug, so the selftest also
   pins the script's WIRING by grep: which list reaches `ensure_role`, that the
   revoke is sent, that 6e's set and 6b's refusal come from the lib, and that no
   role or user write follows 6f. Each check needs a positive match, so a
   reworded line fails until its check is updated, never passes vacuously. **A selftest of `set -e` behaviour must not
   put the subshell on the left of `||`**: bash suspends errexit for anything
   whose status `||`, `&&` or `if` tests, so `$( (set -e; …) || echo stopped )`
   can never stop and the case passes vacuously. Capture the output and test
   that instead (the `parse_deposit_opt_in` case does).

   **Two Fineract facts the step depends on, verified in the fork 2026-09-18.**
   (1) **Fineract SEEDS three of our write permissions maker-checkerable** —
   `APPROVE_SAVINGSACCOUNT` (359), `ACTIVATE_CLIENT` (313) and
   `CREATE_ACCOUNTTRANSFER` (379) all carry `can_maker_checker="true"` in
   `0002_initial_data.xml`. So a VIRGIN cell already has registration and
   transfers flagged, and 6e is load-bearing at first provision, not merely a
   guard against console fiddling. The flag is inert until the global switch is
   flipped, which is why it can sit unnoticed for months. (2) **The three
   permission listings filter differently** and only one is unfiltered:
   `GET /v1/permissions` is `where code not like '%\_CHECKER'`,
   `?makerCheckerable=true` also drops `special` and `READ_%`, and
   `GET /v1/roles/{id}/permissions` has no where clause
   (`PermissionReadPlatformServiceImpl:96/108/113`). 249 of 912 seeded codes are
   checkers, so the obvious endpoint hides every one — which made 6b report a
   real permission as non-existent and skip the checker grant that dual control
   requires. Validate codes against the ROLE listing. Relatedly `PUT /permissions`
   MERGES (`PermissionWritePlatformServiceJpaRepositoryImpl:58`) and refuses any
   `READ_*`, `_CHECKER` or `special` code outright (`:62-64`), so our READ perms
   can never be flagged at all.

9. **Credential-spray detection — DONE.** See the security invariant above.
   The gap it closes was found by auditing the rate-limiting story end to end:
   every existing control is scoped to ONE victim or ONE address, and a spray
   defeats both by construction. Two deliberate scoping choices: the block
   covers the AUTH endpoints only (a customer sharing an office NAT with an
   attacker keeps using the token they already hold), and refresh-token
   failures are NOT tracked (a 128-bit random secret is not brute-forceable,
   and replay already triggers whole-family revocation).

   **Still open from the same audit, in priority order** — the first three are
   deployment settings, not code:
   (1) **DONE on the ZW cell** — `RATE_LIMIT_TRUST_FORWARDED_FOR` /
   `RATE_LIMIT_TRUSTED_PROXY_COUNT` are now `true` / `2`, confirmed by the boot
   line `Rate limiting resolves the client IP from X-Forwarded-For counting 2
   trusted proxy hop(s) from the right` (2026-09-02). **This is configured, not
   yet sound** — that same log line ends "sound ONLY while the origin refuses
   direct traffic", and (2) below is still open, so a spoofed XFF chain still
   defeats it. Re-verify the boot line after any cell that has not been rolled
   since; the ZW value does not travel to other cells. (2) The origin's
   443 is open to the world, so an attacker who finds it skips Cloudflare and
   forges the whole XFF chain — which is what still makes (1) decorative, and
   is now the top item rather than the second. (3)
   `/fineract-provider/**` answers from the public internet. (4) **DONE in
   slice 11** — `/transactions/*` has a per-customer request budget. (5) **Built
   in slice 11** as per-tier payment limits from the ledger (per payment, day,
   month, payments a day); they enforce nothing until compliance's values are
   merged into the policy file, so until then repeated transfers just under the
   step-up threshold are still bounded only by the request budget.

   **Two auth-concurrency gaps deliberately deferred** (found while making the
   lockout counter atomic; both need the SAME mechanism, so they ship together):
   (a) **concurrent-burst gate** — the lock/backoff gate is still decided on the
   snapshot read BEFORE the Argon2id compare, so K simultaneous requests all
   pass it, all pay the hash and all get a definitive 401 before the counter can
   refuse any of them. The counter is now honest (the account does lock) but the
   ladder's RATE is not enforced *within* a burst. (b) **PIN-changed-mid-login**
   — a login racing a PIN reset can still accept the OLD `pin_hash` it read
   before hashing (the reset's sign-out-everywhere does not catch it: the
   family that login mints lands AFTER the revocation, so it is simply new).
   Both close with a `SELECT … FOR NO KEY UPDATE` re-read of the
   row inside the settling statement's transaction. It MUST be `FOR NO KEY
   UPDATE`, not `FOR UPDATE`: `refresh_token.customer_id` and
   `ledger_transaction.customer_id` both FK to `customer`, so their INSERTs take
   `FOR KEY SHARE` and a plain `FOR UPDATE` would block refresh-token issuance
   and money movements behind a login. Deferred because it changes `/auth/login`
   from 401 to 429 under concurrency (a mobile-client contract change — confirm
   the app honours `Retry-After` first) and because a blocking row-lock wait
   holds a pooled connection, partly undoing the fix above on the money path.
   Also unfixed and in the same family: `PinService.apply` still computes
   Argon2id inside its own `@Transactional`, so `/auth/pin/{set,reset}` keep the
   connection-hold bug (fixing it drags in the consumed-verification-token
   INSERT, which genuinely needs its transaction).

10. **Customer statement document — DONE.** `statement/` in middleware-core:
   `GET /me/accounts/{id}/statement?from&to&format=json|pdf|csv` — the fixed-
   period DOCUMENT a customer keeps (downloads, emails, hands to a bank),
   complementing the paged `/transactions` feed. Statement generation lives
   ABOVE the port on purpose: it survives the Fineract→Veengu swap, and the
   ingredients (branding, `Country.zoneId()` civil time, resolved names,
   MSISDN) are all middleware-side. Fineract-side generation was measured and
   rejected — the fork has no statement module, no Pentaho, and a PDF export
   that renders a B0 grid and throws on space-bearing report names.
   - **One model, three renderings.** `StatementAssembler` (pure) builds
     `StatementDocument`; JSON/PDF/CSV renderers only FORMAT it, so the three
     can never disagree about a number. OpenPDF (A4) for the PDF; renderers
     compute nothing.
   - **Balance policy — core anchors, arithmetic fills, refusal over
     invention.** Opening balance = the core's own `runningBalance` on the
     latest pre-period entry (a newest-first probe, limit 5, walking past
     reversed/balance-less entries by adding their amounts back); no history
     = a REAL zero; anchor silent = back-derive from the first in-period
     balance; nothing reachable = 503 `statement_unavailable` — never
     summed-up balances, never invented ones. Per line the core's balance
     wins over arithmetic; disagreements increment
     `innbucks.statement.balance_mismatch` (operator signal that amounts and
     balances are drifting). Reversed entries are shown, flagged, balance-
     neutral, excluded from totals. Leans on the adapter's newest-first
     deterministic ordering (`transactionDate,id DESC`) — the Veengu adapter
     owes the same.
   - **Renders inline, so ceilings protect the money path**
     (`innbucks.statement.*`: 92 days / 1000 entries / page 100): single
     replica, request-thread render — a multi-year statement must not cost a
     customer their transfer. Over the cap = 400/422 with stable errorCodes,
     telling the app to narrow the period. The async render-and-notify-and-
     fetch design (plus persisted statement rows + content hash for
     reproducibility — a statement is a document with legal weight) is the
     deliberate NEXT slice, not something to fake by raising the ceilings.
   - Same sourcing rule as the feed: the CORE, never our ledger; UNKNOWN
     movements appear only once reconciled. Ownership against the core's
     account list BEFORE any read. Name is best-effort (core profile blip
     costs the name, not the statement). A back-office/console statement
     surface would need an operator identity this middleware deliberately
     lacks — decide that separately, don't bolt it onto the customer JWT.
   Contract pinned by `StatementAssemblerTest` (balance policy),
   `PdfStatementRendererTest` (asserts EXTRACTED text, not magic bytes),
   `CsvStatementRendererTest` (RFC-4180, grouped money must arrive quoted),
   `StatementServiceTest` (probe shape, paging, ceilings) and
   `StatementFlowIntegrationTest` (HTTP wiring, security, renderings).

10b. **Console (bank-issued) statement — DONE.** The "decide that separately"
   above was decided: `GET /console/savings-accounts/{id}/statement` serves the
   Mifos console WITHOUT this middleware growing an operator identity —
   **auth is the operator's own Fineract Basic credential, verified BY
   Fineract** (`CoreOperatorPort` / `FineractOperatorGateway`: one
   authorisation-bearing read of the savings account AS the operator; a 200
   proves both who they are and READ_SAVINGSACCOUNT on that account; the
   operator RestClient carries NO default auth header so our AppUser can never
   back an operator call). 403/404 flatten to one 404 `account_not_accessible`
   (no enumeration oracle); the 401 carries no `WWW-Authenticate` (no browser
   Basic popup over the console); Spring Security permits `/console/**` because
   the controller's delegated auth IS the auth. Same `StatementDocument` model
   and renderers as the customer surface — the two cannot disagree.
   - **Transaction reads are addressed by the CORE'S OWN account id** — the
     exact key the operator was just authorised against
     (`TransactionHistoryQuery.byCoreAccountId`, exactly one addressing per
     query) — so branch-created accounts (no externalId; the console's
     MAJORITY case in practice) statement like any other. The collection reads
     still ride our read-only AppUser; only the account authz read carries the
     operator's credential. Fineract serves both search path variants from the
     same method (read from the fork, `SavingsAccountTransactionsApiResource`).
   - **Whose credential was refused decides the answer.** The 401
     `operator_unauthorized` is for the OPERATOR's credential only
     (`CoreOperatorAuthException`, from `FineractOperatorGateway`). A refusal
     of OUR read AppUser during the transaction reads (a permission missing
     from its role, a wrong password in `.env`) is `CoreAuthException` and
     answers `502 core_banking_unavailable` "Your credential was accepted…",
     logged at ERROR. When both were `CoreAuthException`, a provisioning gap on
     our side told the operator their working password had been rejected.
     Pinned by `ConsoleStatementAuthSplitTest` (standalone) and
     `ConsoleStatementFlowIntegrationTest`.
   - **Throttled BEFORE the credential is touched** — the endpoint would
     otherwise be an operator-password oracle. Keyed per source ADDRESS
     deliberately (per-operator keying would let a spray widen itself by
     rotating usernames), so a branch behind one NAT shares a bucket; budget
     per cell via `innbucks.statement.console-requests-per-minute` (default
     30) — every raise is also a faster spray, and this throttle is the ONLY
     brute-force control in front of Fineract Basic auth on our cells.
     Fineract can lock an account after repeated wrong passwords since
     `innbucks-cell-8`, Basic-auth API calls included, but only when BOTH the
     global `max-login-retry-attempts` configuration and the user's
     `isLoginRetriesEnabled` flag are on, and both are off on our cells.
     **Never set that flag on `innbucks-mw-read` / `innbucks-mw-write`**:
     wrong passwords sent with their usernames (through `/console/**`, or
     straight at Fineract) would lock the middleware out of the core.
     `provision-cell.sh` step 6a2 switches it off on both, and on the admin,
     on every run.
   - CORS exposes `Content-Disposition` (else cross-origin JS reads the
     statement filename as null).
   - **The console's two-factor token rides the operator's calls.** With staff
     two-factor sign-in on, Fineract refuses an operator call without a valid
     `Fineract-Platform-TFA-Token`, so the console statement endpoints accept
     that header and `OperatorCredential.secondFactor` carries it to every
     call made AS the operator (never one made as our AppUsers). Its form is
     checked first (`wellFormedSecondFactor`: token characters only, at most
     512) and a malformed one is `401 operator_unauthorized` before anything
     is forwarded. CORS allows the header.
   Contract pinned by `FineractOperatorGatewayContractTest` (incl.
   `verify(0, …ourBasic…)`), the operator cases in `StatementServiceTest`,
   `TransactionHistoryQueryTest`, the core-id case in
   `FineractStatementContractTest` (read-credential header verify) and
   `ConsoleStatementFlowIntegrationTest` (permitAll proof: the 401 carries OUR
   problem body; branch-account stub refuses external-ref queries).

10c. **Console statements for fixed/recurring deposits and LOANS — DONE.**
   The console offered "Statement" on savings accounts only; business banking
   lives on loans and its managers/credit read the loan statement daily.
   - **Fixed and recurring deposits needed no new endpoint.** In the fork they
     are rows of the same `m_savings_account` table (`depositType` 200/300)
     behind the same reads — `retrieveOne` filters on id alone and the
     transaction search has no `deposit_type_enum` clause — so
     `GET /console/savings-accounts/{id}/statement` already served them. What
     was missing was the KIND: `OperatorAccountView.kind()` /
     `DepositAccountKind` (mapped from `depositType.id`, absent = `OTHER`,
     never a refusal) now heads the document — `accountType` in the JSON,
     "Fixed Deposit Statement" as the PDF/CSV title via the one
     `StatementDocument.title()`. Balance policy, lines, ceilings: unchanged.
   - **Loans are a separate document** (`statement/loan`:
     `LoanStatementDocument` / `LoanStatementAssembler` / `LoanStatementService`,
     `LoanPdfStatementRenderer` (landscape A4) / `LoanCsvStatementRenderer`,
     `GET /console/loans/{loanId}/statement?from&to&format`), not the deposit
     shape stretched: a loan is an obligation with four moving parts. The
     statement walks the PRINCIPAL outstanding (the one figure Fineract
     stores per transaction, `outstanding_loan_balance_derived`) with the
     same anchor-and-core-wins policy as deposits, shows every line's
     principal/interest/fee/penalty split, totals by `LoanEntryKind`
     (DISBURSEMENT / REPAYMENT / WAIVER / WRITE_OFF; OTHER walks the balance
     but totals nothing; NONE is bookkeeping — shown, never walked), and
     carries the core's POSITION as at generation (what is owed NOW, null for
     an undisbursed loan). Metrics `innbucks.loan_statement.generated` /
     `innbucks.loan_statement.balance_mismatch` (a separate name — Prometheus
     rejects one meter name with two tag-key sets).
   - **`from`/`to` are OPTIONAL on loans and there is NO period ceiling** —
     the request that matters is "the statement of this loan" (since
     disbursement); `from` absent = life of the loan, `to` absent = today in
     the cell's zone. The deposit 92-day ceiling guards against transactional
     volume a loan does not have (accruals are excluded at the wire:
     `excludedTypes=accrual,accrualActivity,accrualAdjustment`), so the ENTRY
     ceiling (`max-entries`) is the request-thread protection and still
     applies, plus a 2×max-entries scan cap because the walk starts from
     today and Fineract's loan history has no date filter (422
     `statement_too_large`, "ask for a shorter, more RECENT period").
   - **Every loan read rides the OPERATOR'S credential** — `CoreOperatorPort`
     grew `authorizeAndDescribeLoan` + `listLoanTransactions`. Deliberately
     unlike the deposit split (authorise as operator, read collections with
     our read AppUser, which was reuse of the customer-app reads): loans have
     no app surface, so Fineract enforces READ_LOAN per call and
     `innbucks-mw-read` never gains loan access. No re-provisioning to switch
     it on.
   - **Fineract has TWO JSON writers and the loan endpoints use both — read
     from the fork, then FIELD-VERIFIED on the ZW cell (2026-09-08):**
     `GET /v1/loans/{id}` is a Gson
     String (fields, `[y,m,d]` dates, ExternalIdAdapter), while
     `GET /v1/loans/{id}/transactions` returns Spring's `Page<LoanTransactionData>`
     through Jersey's JACKSON writer (`JerseyJacksonObjectArgumentHandler`:
     getters, `NON_NULL`, ISO-string dates — no `@JsonLocalDateArrayFormat`
     on that DTO — page keys `totalElements`/`content`). `GET /v1/savingsaccounts/{id}`
     is Jackson too (with array dates). `FineractDates` accepts both date
     shapes everywhere; the page DTO aliases every count spelling. Sort is by
     JPA field names (`dateOf,desc` + `id,desc`); the page is unfiltered by
     date, hence the one newest-first walk. `LoanTransactionData` has NO
     `reversed` field: reversal = `manuallyReversed || reversedOnDate != null`
     (the flag is only ever set alongside `reverse()`), and
     `resetDerivedComponents()` nulls the portions AND the balance on
     reversal, so a reversed row anchors nothing. Type→kind/effect table
     (keyed on the numeric `LoanTransactionType` id) in
     `FineractOperatorGateway.classify`.
   - **The staging verification (2026-09-08), worth keeping:** all seven live
     loans statemented, and on every disbursed one both invariants held —
     `opening + Σ principalDeltaMinor == closing` AND `closing ==
     position.principalOutstandingMinor` (zero
     `innbucks.loan_statement.balance_mismatch`), which is the real proof that
     the type→principal-effect table agrees with Fineract's own
     `outstanding_loan_balance_derived`. Three shapes confirmed live: a
     rejected (never-disbursed) loan returns `position: null` with no lines,
     Jackson's `NON_NULL` really does DROP an unallocated fee/penalty portion
     (so `feesMinor` is absent, not `0` — render blank), and **on a written-off
     loan `totals.writtenOffMinor` EXCEEDS `totals.disbursedMinor`** (loan 7:
     3 666.09 written off against 3 000.00 disbursed) because the write-off
     line's amount is principal + interest + fees while only its principal
     portion moves the balance. That last one is not a bug and must not be
     "fixed" into agreement — but it is the number an operator will query
     first, so the FE doc says it explicitly.
   Contract pinned by the loan cases in `FineractOperatorGatewayContractTest`
   (both writers' shapes, sort/paging/exclusions on the wire, `verify(0,
   …ourBasic…)`), `LoanStatementAssemblerTest`, `LoanStatementServiceTest`
   (the walk, the defaults, both ceilings), `Loan{Pdf,Csv}StatementRendererTest`,
   the FD title cases in the deposit renderer tests, and the loan + FD cases
   in `ConsoleStatementFlowIntegrationTest` (full JSON contract on the wire).

11. **Per-tier payment limits — DONE (values dormant, pending compliance).**
   `limits/` in middleware-core: per-KYC-tier `per_payment`, `daily`, `monthly`
   (minor units) and `daily_count` on app WITHDRAWALS and TRANSFERS, enforced
   atomically and counted once, plus `GET /me/limits`. Built on the ledger,
   with no counter table.
   - **The PENDING ledger row IS the reservation.** The binding check runs
     inside `LedgerService.openPending(draft, guard)` — still the ONE
     transaction on the payment path before the core call, REQUIRES_NEW — as a
     `PendingReservationGuard`: `pg_advisory_xact_lock(<"ILMT">,
     hashtext(customer_id::text))`, then ONE usage query, then refuse (throw:
     the transaction rolls back, no row, and because the executor opens the row
     before its try block, no core call) or let the INSERT go ahead. A later
     FAILED releases the amount by itself, because the sum excludes FAILED —
     there is no release step to forget and nothing to drift. The guard judges
     the period on the SAME instant the row is stamped with (`openedAt`).
     **No network call inside that transaction, ever** — the tier is resolved
     before it and passed in. `openPending(draft, guard)` and
     `LedgeredMovementExecutor.execute(draft, guard, call)` have **no guard-free
     overload**: every caller names its guard, so a withdrawal or transfer
     opened with `PendingReservationGuard.NONE` (past the limits) shows up in
     review instead of being a default. The wiring and the guard-before-INSERT
     order are pinned by unit tests (`LedgeredMovementExecutorTest`,
     `LedgerServiceTest`), not only by the timing-dependent concurrency IT.
   - **The lock is an ADVISORY lock, deliberately not a customer-row lock**:
     it contends with nothing else (login's counter UPDATE, PIN reset, and the
     `FOR KEY SHARE` every ledger/refresh-token INSERT takes on `customer`). If
     it is ever swapped for a row lock it MUST be `FOR NO KEY UPDATE`, never
     `FOR UPDATE` (see slice 9). `LimitUsageStore.lockCustomer` refuses to run
     outside a transaction — in autocommit the lock would be released at once.
   - **`openPending` pins READ COMMITTED.** The sum is a separate statement
     after the lock and must see the row the previous holder committed while
     this one waited; a REPEATABLE READ snapshot predates that commit. Measured
     (local Postgres 16, mutation run): REPEATABLE READ, or removing the lock,
     each let both of two racing payments through; the concurrency ITs fail.
   - **What counts — ONE predicate** (`LimitUsageStore.USAGE_SQL`, shared by
     the advisory check, the binding check and `/me/limits`, so the screen and
     the refusal cannot disagree): `type IN (WITHDRAWAL, TRANSFER)`,
     `status <> FAILED`, `currency =` the cell's, `created_at` in the window.
     PROCESSING (PENDING/SUBMITTED/UNKNOWN) counts in the day and month it was
     MADE — a transfer the core never confirms holds its amount until that
     period ends, and only an operator settling it could free it sooner. The
     windows are the market's calendar day and month (`Country.zoneId()`,
     Africa/Harare), computed in Java as UTC `[start, end)` and compared with
     the `timestamptz` column; no SQL does zone arithmetic.
   - **Two layers, same rules.** ADVISORY (`PaymentLimitService.precheck`, no
     lock) runs in `MovementService` BEFORE the step-up presence check, so a
     payment the limits will refuse is answered 422 `limit_exceeded`, never 403
     `step_up_required` (nobody fetches an SMS code for it). It **skips a key the
     ledger already holds**: a replay must return its recorded outcome, not be
     counted against itself. And it **reads the key again before refusing**: a
     double-tap whose original commits its PENDING row between the skip and the
     sum would otherwise be refused on its own payment. The re-read comes after
     the sum, so any row the sum counted is visible to it, and it keeps ONE usage
     predicate (no `external_ref <> ?` variant). BINDING is the guard above.
     Count-once is the unique `external_ref` (= the namespaced Idempotency-Key) — the binding
     check is only reached when no row exists for the key. **Accepted race:** a
     payment can pass the advisory check, spend its SMS approval, and lose the
     binding check to a concurrent payment; the approval is bound to the amount,
     so any retry re-approves anyway, and the money is never wrong.
   - **Order on withdraw/transfer:** blank `Idempotency-Key` refusal (400
     `missing_header`) → per-customer request budget → load
     customer → tier (ONCE) → advisory limits → step-up presence → ownership
     listing (+ the early 403 `account_restricted` on a blocked source, unless
     the key already has a ledger row — see "The account listing carries the
     bank's block") → step-up enforce → idempotency claim → `openPending` +
     binding check → core. The two LOCAL refusals come before the first core
     call, so a blocked source over a limit is told `limit_exceeded`; the
     block is reported on the next attempt within the limits.
     Deposits: the deposit switch (`DepositGate`, Security invariants) → the
     blank-key refusal → the request budget → customer → ownership → claim → `openPending` with
     `PendingReservationGuard.NONE` → core; no limits.
   - **The tier is read ONCE per request through `KycTierResolver`** and that one
     `KycTierResolution` goes to step-up and both limit checks — never re-read,
     never the token's `kyc_tier` claim. Today it is the local row the request
     already loaded; an UNRECOGNISED stored value is BASIC + WARN +
     `innbucks.kyc_tier.unrecognised`, never an exception. The throwing
     `KycTier.fromDbValue` and `Customer.kycTierEnum()` over it made one garbage
     row a 500 on every payment of that customer; the payment path was their
     only caller, so they are DELETED — login and `/me/profile` carry the
     stored string as is, and a tier for a DECISION comes from the seam only,
     never from parsing the column again. The seam can already say
     UNAVAILABLE for the live core read that will replace it: BASIC is then used
     only to ALLOW, and anything that would refuse (a limit, or step-up) is 503
     `kyc_tier_unavailable` — never a `limit_exceeded` / `step_up_required`
     resting on a guessed tier. That live read must happen OUTSIDE the ledger
     transaction and must not be cached (caching policy above).
   - **Values live in a reviewed policy file, not env, not code:**
     `middleware-app/src/main/resources/limits/limits-<iso>.yaml`, picked by
     `INNBUCKS_COUNTRY`, packaged into the attested image. Parsed STRICTLY
     (`PaymentLimitsPolicyLoader`: unknown or duplicate keys, a decimal, a
     quoted number, `daily:` with no value, a missing tier — all refuse boot;
     a typo must never read as "absent = unlimited"). Boot also refuses unless
     `country`/`currency` match the cell (`CoreBankingPort.cellCurrency()`, new
     on the port: the one currency the adapter already enforces), every value
     is positive, `per_payment <= daily <= monthly`, and no higher tier is
     stricter than a lower one (absent = unlimited). The location is not configurable — that
     would be an env override of the values by another name. Every
     supported country must ship a file (`PaymentLimitsPolicyFilesTest`). **The
     shipped ZW and KE files are DORMANT** (every kind absent; boot WARNs), and
     that test asserts they are, so whoever merges compliance's values edits
     the test in the same PR. At boot: the file's SHA-256 and effective values
     are logged, and `LIMITS_POLICY_LOADED` is audited — **best-effort**, like
     every audit today: a lost row must not turn an audit blip into a payments
     outage, and the boot log plus the image sha carry the same facts.
   - **Emergency overrides are TIGHTEN-ONLY** (`LIMITS_OVERRIDE_<TIER>_<KIND>`):
     a looser value refuses boot, any value tightens an absent one, each active
     override is a boot WARN plus a `LIMITS_OVERRIDE_ACTIVE` audit row on every
     boot. No other env override of a limit value exists — the old trap where a
     box's `.env` silently beats reviewed values.
     **An override that tightens NEVER refuses boot.** The emergency lever must
     not be able to take the cell down — login and statements included — at the
     moment someone clamps a limit, for being too cautious. (It used to: the
     effective policy re-ran the file's consistency rules, so clamping
     `STANDARD_DAILY` on the dormant file, where basic is unlimited, was a dead
     cell.) The consistency rules bind the FILE only. On the effective policy:
     within a tier, a present daily above the monthly, or a present per_payment
     above either, is **LOWERED** to it (absent kinds are never invented). Each
     lowered value is its own `LIMITS_OVERRIDE_ACTIVE` row with `derivedFrom`.
     Lowering changes no payment's outcome: a payment over the daily is refused
     by the daily whatever per_payment says, and a day lies inside its month.
     It changes only which limit a refusal names and what `/me/limits` shows,
     which becomes true (`PaymentLimitsPolicyLoaderTest` checks this over a
     grid). A higher tier left stricter than a lower one is a **boot WARN** plus
     `warnings` on `LIMITS_POLICY_LOADED`, never lowered to match: each tier is
     enforced on its own, so the only cost is that upgrading lowers that limit
     while the override stands, and lowering the lower tiers would tighten
     customers nobody named.
   - **Second approver and visibility, stated honestly:** a PR review is the
     second approver on a value change only once `main` requires a review from
     someone other than the author — it does not today. The repo has been
     public and may be again, so treat merged values as public (they are shown
     to customers anyway).
   - **No reversal give-back.** COMPLETED rows are terminal and the middleware
     never learns of a core-side undo: a withdrawal can be undone in Fineract
     (UNDOTRANSACTION), and a whole transfer only through
     `POST /v1/accounttransfers/{id}?command=undo`, which no seeded permission
     but `ALL_FUNCTIONS` reaches — and no hook reports either. The allowance
     comes back at the next day or month.
   - **App-channel only.** Ledger rows exist only for movements made through
     this middleware; teller, console, payroll and journal movements are not
     counted. A transfer to the caller's own other account counts like any
     other (only the wallet is app-visible today; counting is the conservative
     reading). Outflow limits mean little on a cell where
     `POST /transactions/deposit` is switched ON, because a customer can then
     credit their own wallet unfunded and spend it in limit-sized pieces; that
     is why the switch is off by default and the core holds a second lock
     (Security invariants, "unfunded cash-in"). Staging, which opens both, is
     the one place the limits can be walked around this way.
   - **Never compute a limit from `RateLimiterService`**: a bucket is a
     request budget, not a record (and in memory mode it forgets everything on
     restart and is per copy). The ledger is the only source of usage, which
     is also why these limits stay correct however many copies run.
   - **Errors and the screen.** 422 `limit_exceeded` (`LimitExceededProblem`):
     `limit` (`per_payment|daily|monthly|daily_count`), `limitMinor` +
     `remainingMinor` (money) or `limitCount` + `remainingCount`, `resetsAt`
     (ISO-8601 at the MARKET offset, e.g. `2026-10-29T00:00:00+02:00`; null for
     per_payment — the cap itself never resets), `kycTier`, `nextTier` (null at
     enhanced). **`remainingMinor` of every money refusal is the most that passes
     NOW**: exactly `/me/limits`' `sendableNowMinor`. For daily and monthly
     that follows from the precedence below. For per_payment it is set to that
     explicitly, and can be BELOW `limitMinor` (0 once the count is used up). Offering the cap
     when the day had less left sent the customer into a second refusal. One
     limit is reported:
     per_payment, then an exhausted daily count, then whichever of daily/monthly
     has LESS left (tie: monthly). `GET /me/limits` (`customer:read`):
     `kycTier`, `currency`, `stepUpAtOrAboveMinor` (null when step-up is off),
     `sendableNowMinor` = min(per_payment, daily remaining, monthly remaining),
     0 when the count is used up, **null when the tier has no money limit**
     (never a made-up number), and `limits` listing only configured kinds
     (`usedMinor` includes `processingMinor`). Refusals are metered
     (`innbucks.payment_limits.refused{limit,check=advisory|binding,outcome}`;
     a rising `binding` count means payments are racing for one allowance), not
     audited — they cost nothing and an audit row each would serialise a burst
     on `audit_chain_head`.
   - **The 00:00–02:00 Harare seam.** We post every Fineract movement with
     the UTC date (`FineractClient.today()` on the UTC clock), so a payment made
     between midnight and 02:00 Harare counts on the NEW day for limits while
     its statement line shows the PREVIOUS date. Known, labelled, not a bug in
     either; aligning them means changing the transaction date we send.
   - **Step-up stays where it was, with one new check.** The thresholds remain
     env (`innbucks.stepup.thresholds.*`) because ZW's live values are not
     confirmed and moving them into the policy file would change behaviour
     silently — **follow-up: move them into the policy file once ZW's values are
     confirmed.** At boot, a tier whose threshold sits ABOVE its per_payment
     limit is a WARN, not a refusal: approval could never fire, but the result
     is strictly safer than either setting alone (nothing that needed approval
     can move at all), and refusing would let a stale env value block a
     reviewed limits deploy.
   - **Step-up SMS has its own allowance.** `/auth/step-up/request` used to
     spend the per-NUMBER OTP bucket that the public `/auth/otp/request` also
     spends, so anyone who knew a number could exhaust it with PIN_RESET
     requests and block the owner's high-value payments. It now spends a
     per-CUSTOMER bucket (`OtpService.requestStepUp`,
     `RATE_LIMIT_CUSTOMER_STEPUP_REQUEST_*`, 5 / 15 min — still the anti-cost
     cap, same 429 `rate_limited` + `Retry-After`), `OtpService.request` refuses
     STEP_UP, and the per-IP filter gives step-up buckets of their own (same
     size) so strangers on a shared CGNAT address cannot drain them either.
     Still open in the same family: a spray-BLOCKED source address is refused
     the step-up endpoints too.
   - **`/transactions/*` has a per-customer request budget**
     (`RATE_LIMIT_CUSTOMER_PAYMENT_*`, 10 / min, spent in every
     `MovementService` method right after the blank-key refusal — in `deposit`
     after the deposit switch too; neither refusal spends it). A count limit is not a rate limit: refused
     and failed attempts are free against it.
   Contract pinned by `PaymentLimitsPolicyLoaderTest` (every refusal rule,
   overrides incl. lowering that never changes an outcome and the tier WARN, the
   empty-env binding, the step-up WARN), `PaymentLimitsPolicyAuditorTest`,
   `LedgeredMovementExecutorTest` + `LedgerServiceTest` (guard handed through,
   refusal = no row and no core call, guard before INSERT on the stamped
   instant), `LimitWindowsTest` (the
   seam, month end, Dec → Jan, offsets), `PaymentLimitServiceTest` (the rules,
   precedence, `sendableNowMinor` = every money refusal's `remainingMinor`, the
   Swagger examples as one reachable state, skip-on-existing-key and the
   re-read before refusing, lock-before-sum),
   `LimitUsageStoreTest` (the predicate and every bound slot),
   `LimitExceededProblemTest`, `MovementServiceTest` (guard order, withdraw and
   transfer),
   `OtpServiceStepUpAllowanceTest`, the step-up case in
   `AuthRateLimitFilterTest`, `PaymentLimitsPolicyFilesTest`, and against real
   Postgres by `PaymentLimitsIntegrationTest` (two racing payments → exactly one;
   the binding check alone over five rounds; same-key replay counted once;
   `/me/limits` agreeing with the refusal; FAILED released, PROCESSING counted).

12. **KYC intake — DONE (switched off by default; no decisions yet).** `kyc/`
   in middleware-core: a customer asks for a higher tier from the app —
   `GET /me/kyc`, `POST /me/kyc/submissions`, `PUT|POST
   /me/kyc/submissions/{id}/files/{kind}` (raw `image/jpeg` body), `POST
   /me/kyc/submissions/{id}/submit`, `POST /me/kyc/submissions/{id}/cancel`. The typed ID, the typed address (enhanced)
   and the photos live ENCRYPTED in the middleware's Postgres (V3). Nothing here
   decides: review, approval, the live tier read and the staff read surface are
   the next change; `KycDecisionApplier` is its in-process entry point, unit-
   tested, called by nothing yet. **Approving changes no tier.**
   - **The switch** `innbucks.kyc.enabled` (`KYC_ENABLED`, default false). Every
     KYC bean carries `@ConditionalOnKycEnabled`: off, the routes are unmapped
     (the plain 404 `not_found` of any unknown path) and no key is read.
     `KycSwitchTest` scans the package so a new KYC bean cannot escape it. On,
     the key file is boot-required in EVERY profile (`KycConfig`), and
     `ProductionSecretsGuard` requires `KYC_KEYS_FILE` under a deployment
     profile — **only while KYC is on**, so a deploy to a box nobody prepared
     for KYC cannot take payments down.
   - **Encryption: a versioned AES-256-GCM envelope** (`KycCipher`):
     `v1:` key-id prefix, a random 96-bit nonce per value, and AAD binding each
     value to its row and column (`KycAad` — never edit a label; add new ones),
     so a blob copied into another row does not open. Binary form for photos
     (`kyc_file.content_ciphertext`), base64 text form for the ID and address.
     **A photo's AAD reaches past its own row**: a round SHOWS a file by
     reference, so a database writer swapping in another customer's approved
     ID photo re-points `kyc_round_evidence`, never moves a blob — binding the
     file id alone stopped nothing. A file is sealed to (submission, upload
     round, kind, id), and `KycFileStore.read(submissionId, evidence)` rebuilds
     that from what the reader EXPECTS (the submission it shows, the evidence
     row's kind), never from the file row; carry-forward still opens because a
     file never leaves its submission or kind. In SQL the same rule is a
     composite FK (`fk_kyc_round_evidence_file` → `uq_kyc_file_owner`), so the
     re-point is refused outright and the seal is the backstop for a writer
     who can drop constraints.
   - **Keys come from a FILE, never env** (`KycKeyRing`; `current=vN` plus every
     `vN=<base64 32 bytes>`, parsed strictly, no message ever carries key
     material). `backup-cell.sh` copies the root `.env` into every backup next to
     the dump, so a key there would sit beside its ciphertext. The file is
     bind-mounted read-only from a host path outside the repo and the backup
     root; `backup-cell.sh` now refuses to run if `.env` holds a `KYC_*KEY*`
     value or the mounted file lives inside the repo/backup root, never copies
     it, skips any volume mounted under `/run/secrets`, and names the host path
     in the MANIFEST as "not in this backup". Rotation: add `v{n+1}`, point
     `current` at it, recreate; old rows keep opening with their key, so a key
     leaves the file only once nothing carries its prefix (no re-seal job yet).
     Runbook: "KYC encryption key". `.gitignore` now covers key files and the
     per-box `docker-compose.override.yml` (the runbook always said it did).
   - **Data model (V3):** `kyc_submission` (target tier, status
     `draft|pending_review|approved|rejected|expired`, `current_round`, sealed
     address, `expires_at` exactly while the CUSTOMER owes work), `kyc_round`
     (sealed canonical ID, its HMAC, mask, `signup_match`, `duplicate_count`,
     the decision columns), `kyc_file` (one row per upload, sealed bytes,
     `STORAGE EXTERNAL` — ciphertext does not compress), `kyc_round_evidence`
     (per round and kind, WHICH file that round shows). INSERTs through
     `JdbcTemplate` (the client-assigned-id gotcha). **One open submission per
     customer** is a partial unique index whose predicate also covers a
     rejection reopened for redo; `JdbcKycStore.OPEN_PREDICATE` must match it
     (`KycMigrationTest`).
   - **Rounds (why they exist).** Submit FREEZES the round: its ID and evidence
     never change again, so whoever decides sees exactly what was sent. A
     decision names its round and lands only on the current, frozen, undecided
     round of a `pending_review` submission. A rejection with a redo list opens
     round N+1: ONLY the redo kinds can be uploaded (`kyc_file_not_needed`
     otherwise); every other kind is carried forward BY REFERENCE (an evidence
     row pointing at round N's file — no bytes copied), and the ID is re-sealed
     to the new round's binding. A rejection with no redo closes the submission
     (a wrong ID or address is fixed by a new request, not a retake).
   - **Cancel** (`POST .../{id}/cancel`) — NOT in the app's request; added
     from review, so it needs the owner's go before the FE guide offers it.
     Without it a well-formed but WRONG entry (a transposed ZW serial, any 5-9
     KE digits, the wrong tier or address — none of which a retake can fix)
     locked the customer out for the 14-day draft TTL, because only one
     request may be open; the only other exit was submitting known-wrong data
     for staff to reject. It works only while the customer owns the round (a
     draft, or a rejection reopened for redo) and ends exactly as an expiry
     does (`KycHousekeeping.expire`: `expired`, the open round's own files
     deleted, submitted rounds' files left to retention), audited
     `KYC_SUBMISSION_EXPIRED` with `trigger: customer_cancelled`. Idempotent on
     an expired request; 409 `kyc_submission_not_open` with staff or decided
     (staff decide those). It spends the CREATE budget, so a cancel-and-recreate
     loop churns no faster than creates alone. POST, not DELETE, like `submit`.
     No new status: `expired` already means "closed unfinished, start again".
   - **National ID** (`NationalIdValidator` SPI, registry shaped like the MSISDN
     one, one per `Country` — `NationalIdValidatorRegistryTest`). Canonical =
     upper-case ASCII, spaces and every dash variant dropped, anything else
     refused (no folding of non-ASCII letters). **ZW: structure only** — 2
     digits, 6-7 digits, a letter, 2 digits; the check-letter algorithm is not
     published and a wrong guess would lock real customers out, and where the
     customer put the dash cannot be checked. **KE: 5-9 digits**, deliberately
     loose. 400 `national_id_invalid` never repeats the number.
     **`signup_match`** compares with the sign-up hash, which was taken over
     the number AS TYPED (trim only): the canonical form and 54 common ZW
     spellings are tried before `no_match` (so `no_match` can still be an odd
     separator). **`duplicate_count`** = other customers holding the number by
     sign-up hash (any spelling) or by a SUBMITTED (frozen) KYC round's HMAC,
     computed at FREEZE; never refused, never shown to the customer
     (`customer.national_id_hash` gained an index for it). A draft that was
     never sent — open, cancelled or lapsed — is no claim to the number:
     counting it flagged the real holder over a stranger's typo, and with
     cancel any account could plant a flag on a known number for one create
     and one cancel. Such a draft's round still keeps its sealed ID, HMAC and
     mask after it closes (its submission shows the mask); how long is
     compliance's call, beside the rejected-file retention. Mask: first 2 +
     last 3 (`63•••••••X18`); a number
     that would leave fewer than five hidden shows only its last 3.
   - **The idempotency fingerprint carries HMACs, never the number or the
     address** (`KycService.CreateFingerprint`): `IdempotencyService` keeps
     its fingerprint a day, and this path does not depend on that
     fingerprint being keyed: a hash of a bare ID number is a brute-force
     from the ID. Keys are namespaced `kyc-submission:<customer>`.
   - **Photos** (`KycImageProcessor`): a JPEG by its BYTES, never the
     Content-Type. `JpegStructure` walks the markers before any decoder sees
     the bytes: whole (EOI present — the JDK decoder answers truncation with a
     half-grey image and a warning), one baseline/extended-sequential frame,
     8-bit, 1 or 3 components, **exactly ONE scan interleaving every
     component** (progressive is refused: thousands of scans is a CPU bomb),
     dimensions in the header. The one-scan rule is a MEMORY rule, not a
     tidiness one: a sequential file split into one scan per component sets
     libjpeg's `has_multiple_scans`, and the JDK's native decoder then
     mallocs a coefficient buffer for the WHOLE image — 2 bytes per pixel per
     component, ~96 MB at the 16 MP cap, outside the Java heap where no cap
     here reaches it (measured: +93 MB RSS for a 187 KB 4000x4000 file vs
     +4 MB for the same image in one scan; two decode slots of that OOM-kill
     the 768 MB container). Cameras write one interleaved scan, so nothing
     real is lost. The pixel cap (16 MP) and minimum side (200 px) are
     checked on the declared dimensions — a 30000x30000 header is refused
     before a pixel is allocated. **Two cell-wide semaphores bound upload
     memory** (one replica, 768 MB, it moves money): an UPLOAD place (4) is
     taken before the body is read and held until the image is processed —
     full is an immediate 503 `kyc_upload_busy` + Retry-After, nothing read —
     so at most 4 bodies are ever in the heap whatever Tomcat's 200 threads
     or the rate-limit bursts of several accounts add up to; inside it, a
     DECODE slot (2, waited for up to 5 s). A declared body is read into ONE
     array of exactly `Content-Length` bytes, no copy. A chunked body goes
     through `readNBytes(cap + 1)`, which gathers 16 KB chunks and then copies
     them into one array, so it peaks at TWICE its size while it is read
     (4 places x 2 x 2 MiB = 16 MiB at worst, not 8). Behind nginx's default
     request buffering every body reaches us with a `Content-Length`, and that
     buffering is also what keeps a slow phone from sitting on a place while
     it trickles bytes in (runbook). Decode through the JPEG reader only,
     in-memory streams plus
     `ImageIO.setUseCache(false)` (no temp files), subsampled during decode,
     any decoder warning refused; then scaled (1600 documents, 1080 selfie)
     and re-encoded from pixels at q0.9 with NO metadata — EXIF, ICC, XMP and
     anything after EOI are gone; EXIF orientation is dropped, not applied.
     Byte cap 2 MiB: `Content-Length` over it is a JSON 413
     `kyc_file_too_large` before the body is touched, a chunked body is read
     only up to it. **Nothing parses a body before a controller**, so nothing
     reads one before authentication or outside an upload place: both Boot
     defaults that do are off app-wide. `spring.servlet.multipart.enabled=false`
     (Tomcat would spool every part to a temp file, a plaintext photo on disk)
     and `spring.mvc.formcontent.filter.enabled=false` — Boot's
     `FormContentFilter` reads the WHOLE body of any PUT/PATCH/DELETE sent as
     `application/x-www-form-urlencoded` into the heap, unlimited and
     unauthenticated, which made the upload places a bound on uploads only
     (and would also eat a raw-JPEG PUT mislabelled as a form). No endpoint
     takes a form. The test profile's `application.yaml` shadows the main one,
     so no `@SpringBootTest` sees either line: `ServletBodyParsingSwitchesTest`
     reads the SHIPPED file and proves Boot honours it. nginx's
     upload location sits just above the cap (runbook); a client must treat
     ANY 413 as too large.
   - **Rate limits** per customer AND per address (`ClientIpResolver`) on
     create/upload/submit (`KycRateLimiter`, `innbucks.kyc.rate-limit.*`), FIRST,
     through `RateLimiterService` (so `rate-limit.enabled` stays the master
     switch): 429 `rate_limited` + Retry-After. Every call spends, replays and
     refusals included — a refusal that costs nothing is no limit — so the app
     RESUMES from `GET /me/kyc`, never by calling create to read the 409's id.
     The create budget is 5 per customer per DAY, which only holds because
     `RateLimiterService` now keeps an idle key for its own window or an hour,
     whichever is longer: the old flat one-hour idle eviction recreated the
     bucket full, i.e. 5 per quiet hour (and silently shortened any window an
     operator raised past an hour through the env). With the buckets in the
     database (the default since slice 13) it is exact and survives restarts.
     In memory mode it stays a SOFT bound: every restart resets it, and past
     the limiter's one shared size cap (100,000 keys, ~45 MB at ~475 B a key,
     measured) Caffeine evicts by frequency, so a daily bucket spent quietly
     can be dropped and come back full.
   - **Lifecycle** (`KycLifecycleJob`, daily): drafts and reopened rounds past
     `draft-ttl` (14 d) expire and lose their unsubmitted files; REJECTED rounds'
     files go after `rejected-file-retention` (30 d — a placeholder, compliance's
     call); approved-round files are never deleted (evidence of record). Files
     are deleted only when no evidence row references them, which is what keeps
     a file carried into an approved round safe from its rejected round's
     purge. The write paths also expire a lapsed submission inline, so a
     customer is never stuck behind one until the sweep. **Unlocked, safely**:
     one replica, and each item is its own transaction under the submission
     row lock, re-checked and idempotent — a second runner would find nothing
     to do. **Deleted bytea is not gone**: it survives as dead tuples until
     VACUUM and in every earlier backup until those age out.
   - **Audit** (best-effort, like every customer event):
     `KYC_SUBMISSION_OPENED`, `KYC_FILE_STORED` (kind, round, size —
     never content), `KYC_ROUND_SUBMITTED` (with the duplicate count),
     `KYC_ROUND_DECIDED`, `KYC_SUBMISSION_EXPIRED`, `KYC_FILES_PURGED`. No ID,
     address or image anywhere in audit or logs; the KYC request record
     redacts its own `toString`, and an unreadable KYC body is answered without
     logging Jackson's message (it can quote the token).
   - **`onFile` is the evidence of RECORD** — the latest APPROVED round's masked
     ID, files and address; all false until one is approved. It used to be the
     latest FROZEN round of any outcome, which flipped photos to false when a
     rejected round's retention purged them (masked ID still shown), let a later
     rejected request hide approved evidence kept forever, and showed a photo
     rejected as unreadable as "on file" while `redo` asked for it. Approved
     files are never deleted, so the record never moves under the customer. What
     a pending or rejected request carries is `submission`'s to say, including
     the masked ID it was made with (`submission.nationalId`). This departs from
     the app's example, where a basic customer's rejected request showed a
     masked `onFile.nationalId`: that number is on the submission now, not
     claimed as on file.
   - **The tier**: read once per request through `KycTierResolver`; a tier that
     could not be read is 503 `kyc_tier_unavailable`, never a guessed "you can
     upgrade". A submission is SELF-CONTAINED: it carries everything its
     target tier needs even when an earlier approved one holds some of it
     (reusing evidence across submissions is the review step's decision).
   - **What the FE guide must state** (delivered in chat, per the FE-doc rule
     above) because it goes beyond the app's request: `submission.status` has a
     FIFTH value, `expired` (lapsed or cancelled: start a new request) — an app
     parsing a strict four-value enum breaks on the first lapsed draft;
     `submission.round`, `.missing`, `.expiresAt` (they drive the resume
     screen) and `.nationalId` (masked); `onFile` is the evidence of RECORD,
     not "last sent", and adds `proofOfAddress`; resume from `GET /me/kyc`,
     never by probing create; every NEW request takes a NEW Idempotency-Key,
     one opened after a cancel or an expiry included — for a day the old key
     replays the old, closed request's 201 (an id that then answers 409
     `expired`) and spends the create budget each time; uploads are raw
     `image/jpeg` bodies, POST preferred; ANY 413 means too large; 503
     `kyc_upload_busy` means retry after Retry-After; and the cancel endpoint
     once the owner says go.
   - **`approve()` is called only once the tier change is in force.** It frees
     the one-open slot and makes the round the record; on a reviewer's yes
     alone `/me/kyc` would show `approved` beside the old tier and offer the
     same upgrade again. The view is deliberately NOT patched to "pending while
     the tier lags" — a later downgrade also leaves the tier below an old
     approved target.
   - **A blank `Idempotency-Key` is 400 `missing_header`**, like an absent one,
     on every endpoint that takes it (`BlankIdempotencyKeyException` from
     `IdempotencyKeys`, one handler in `GlobalExceptionHandler`); it used to be
     the catch-all's 500 with an ERROR stack trace on `/register` and
     `/transactions/*` too. KYC create, withdraw and transfer refuse it FIRST;
     deposit refuses it right after the deposit switch, so a switched-off cell
     answers a blank key 403 `deposit_disabled` (an ABSENT header is still the
     400, from Spring, before the service runs). Always before the budget is
     spent and before any core read: a client stuck sending one must not use
     up its own next real payment.
   - **When to move the photos to object storage** (`KycFileStore` is the seam;
     an S3 + SSE-KMS implementation keeps the `kyc_file` row and moves only the
     bytes): **before any bulk upgrade, or once `pg_total_relation_size('kyc_file')`
     passes ~5 GB, whichever comes first.** `backup-cell.sh` STOPS the middleware
     for the dump and writes every byte twice (hex in the SQL dump, raw in the
     volume tarball; ciphertext does not compress), wants 3x the data free, and
     the store shares a 512 MB Postgres container with the ledger — so every GB
     here is payment downtime on every backup. A re-encoded photo is roughly
     0.15–0.4 MB, a request 0.5–1.6 MB.
   - **Go-live gates outside the code**: EBS encryption on the box, encrypted and
     pruned backups, an offline copy of the key file, compliance's tier
     requirements and retention, and one photo shaped the way the app sends
     it (baseline JPEG under 2 MiB and 16 MP, raw `--data-binary`) uploaded
     through the RELEASED image (the JPEG pipeline is tested on the build JDK,
     never in the alpine JRE runtime — runbook; a camera original is the
     wrong test file, its 413 / `too_many_pixels` / `not_jpeg` is the intake
     working).
   Contract pinned by `KycCipherTest` + `KycKeyRingTest` (envelope, AAD incl.
   a file opening only as its own submission/round/kind, previous and wrong
   keys, strict parsing), the national-ID tests (ZW/KE
   canonicalisation, refusals, spellings, mask, registry), `KycImageProcessorTest`
   (good JPEG, PNG, truncated, bomb header refused with no decode slot,
   progressive, one scan per component refused with no decode slot beside the
   same hand-built file in one scan accepted, EXIF and trailing data gone,
   downscale, slot released on failure), `KycServiceTest` / `KycRoundsTest` / `KycLifecycleJobTest` over an
   in-memory store with the SQL's semantics, `KycHttpTest` (standalone MockMvc:
   statuses, errorCodes, headers, every Swagger example parses with no
   duplicate keys and carries exactly the fields of a real response of its
   kind — problem examples leave out `instance`, the request path Spring adds
   to every problem, as every example in this codebase does), `KycSwitchTest`
   (off = nothing exists; on = key required; on = every
   bean wires), the guard cases in `ProductionSecretsGuardTest`,
   `ServletBodyParsingSwitchesTest` (the SHIPPED yaml switches multipart and
   the form filter off, and Boot honours it), and against
   real Postgres by `KycIntakeIntegrationTest` (full flow storing only
   ciphertext, the partial unique index, another customer's id 404, the expiry
   job, rounds and retention in SQL, a cancelled draft not counted as a
   duplicate, the composite FK refusing a re-pointed
   evidence row and the seal refusing it with the FK dropped) and
   `KycSwitchedOffIntegrationTest`.

13. **More than one copy per cell — DONE.** The state that kept a cell to one
   copy of the middleware moved to the database (V4), so a rolling restart or a
   second host is a deploy decision, not a code change.
   - **Scheduled jobs: one copy at a time** (`cluster/JobLock`, table
     `job_lock`; no new dependency). A job runs on the copy that moves its
     `lock_until` forward, which it can only do once that time has passed.
     `atMost` frees a copy that died mid-run; `atLeast` holds a short nightly
     run for five minutes so a copy whose clock fires a little later does not
     run the same night's job again; the ledger sweep is held only while it
     runs. All times are the DATABASE's, so the copies' clocks never have to
     agree. Every trigger now lives in `cluster/ScheduledJobs` (same cron and
     interval properties as before), which calls the jobs through their Spring
     proxies so their transactions still apply; the jobs themselves are plain
     methods tests call directly. **A new scheduled job goes there, under a
     lock, never as a bare `@Scheduled` on its service.** A lock that cannot be
     taken skips the tick (logged); a job's own failure still reaches the
     scheduler, and its lock is released either way.
   - **Rate limits: one bucket per key for the whole cell**
     (`PostgresRateLimitStore`, table `rate_limit_bucket`). One upsert decides:
     the row is created full less the token, or refilled for the time since
     it was last touched and a token taken only if one is there; the row lock
     serialises copies on the same key, so a limit is exact (24 racing callers
     on a bucket of 5: exactly 5). Inside a caller's transaction (an OTP
     request) the spend commits or rolls back with it, so a code that failed
     to send costs no allowance. A database error is the caller's error, never
     read as "allowed". Rows are pruned once their bucket would be full again.
     `MemoryRateLimitStore` is the old Caffeine code, unchanged. The console
     statement throttle now uses the same store, still outside the
     `rate-limit.enabled` switch.
   - **Credential spray: all the traffic, one block** (`PostgresSprayStore`,
     tables `auth_spray_window` / `_subject` / `_block`). One short transaction
     per failure, starting with an upsert of the source's window row, so
     copies take turns per source; the alert and the block each fire ONCE per
     window, from whichever copy's compare-and-set flips the flag (12 racing
     copies: one alert, one block). A failure is recorded inline, so the block
     is in place before the source's next request; one reported from inside a
     transaction (an OTP check) is recorded off the request thread instead
     (bounded queue, `innbucks.auth.spray.records_dropped` when full), so the
     detector never joins or breaks the caller's transaction. The block check
     is one indexed read on the auth path and still fails open.
   - **Switch:** `innbucks.cluster.shared-state` (`CLUSTER_SHARED_STATE`),
     `postgres` by default; `memory` is the old per-container behaviour and
     logs a WARN at boot. `CLUSTER_NODE_NAME` labels a copy in `job_lock`.
   - **What it does to a one-copy cell:** limits now survive a restart, every
     limited call is one indexed upsert, and the KYC daily create budget is
     exact. Nothing a client sees changes.
   Contract pinned by `SharedStateIntegrationTest` (real Postgres: the lock
   across copies, held-at-least, a dead copy's lock, a failing job; shared
   buckets, refill, the race, pruning and long keys; shared spray windows,
   once-only alerts and blocks, a new window, the race) and the updated
   `RateLimiterServiceTest` and `CredentialSprayIntegrationTest`.

Next (in order):
14. **Veengu adapter** behind the same port (`V-Tenant`/`V-Access-Token`
   headers, consent-then-execute saga, REVERSAL capability).
   **ON HOLD until the full Veengu API spec is in hand (owner's call,
   2026-07-30)** — do NOT start it from the older specs pinned in
   ticketing-system `docs/api/veengu-*.json`; when the full spec arrives,
   pin it in THIS repo under `docs/api/` and model the adapter against
   that (same trim-aggressively rule as the Fineract DTOs).

## Cell backup / restore

`deploy/backup-cell.sh` takes a point-in-time snapshot of a whole cell before
anything destructive (load test, Fineract upgrade, schema migration);
`deploy/restore-cell.sh` rolls it back. Both kinds of backup are taken on
purpose because they fail differently: **SQL dumps** (`pg_dumpall` per cluster)
survive a Postgres major-version change and can be read with your eyes;
**volume tarballs** restore as a file copy rather than a statement replay, which
is what you want in a hurry, but only into the SAME major version (the cell runs
PG18.3 for Fineract and PG16 for the middleware — the restore script guards the
mismatch explicitly).

The app containers are STOPPED for the dump, deliberately: `pg_dumpall` runs a
separate dump per database and Fineract has TWO (`fineract_tenants` +
`fineract_default`), so a live dump can capture them a second apart and restore
a mismatched pair.

Backups are VERIFIED, not assumed — gzip integrity, non-trivial size, and each
dump must actually mention a table it should. `row-counts-before.txt` is the
baseline the restore diffs against to prove it came back clean.

**A clean restore does NOT trip an audit chain-break, and a break after one is a
REAL finding — investigate it.** (This paragraph previously said the opposite.
It was wrong, and a doc that says "this alert is expected" is worse than no doc:
it trains an operator to dismiss the one signal the chain exists to raise.)

`AuditIntegrityVerifier` holds **no external checkpoint**. It walks `audit_event`
oldest-first straight out of the database, recomputes every `row_hmac` and
`chain_hmac`, and compares the final link against `audit_chain_head` — which
lives in that same database. A restore rewinds the rows and the head pointer
together, so the recomputation still joins up and the verifier reports clean.
Confirmed on the ZW cell: a restore on 2026-08-27 was followed by seven
consecutive nightly runs of `Audit chain verified clean: 186 row(s)`.

The one restore-shaped way to break it is a backup whose `audit_event` and
`audit_chain_head` were captured at different moments — which is exactly why
`backup-cell.sh` stops the app containers before dumping. A break after a
restore therefore points at the backup being torn, not at the restore being
normal. Rotating `AUDIT_HMAC_SECRET` is the other benign cause, and it is
benign only if you actually rotated it.

**The KYC key file is NOT in any backup, by design** (slice 12): the restored
`kyc_*` rows open only with the key file that sealed them, kept offline and
apart. `backup-cell.sh` refuses to run if `.env` holds a KYC key value or the
mounted key file sits inside the repo or the backup root.

Deferred (documented, not forgotten): **revocable access tokens** — a PIN
reset ends every refresh family, but an access token already issued is a
self-contained JWT and keeps working until it expires (`JWT_ACCESS_TTL`, 10
minutes); cutting it short needs a per-customer `token_version` claim checked
on every request. **Gating `/auth/login` on a full bank block** — today only
refresh reads it, so a blocked customer can sign in for one access-token
lifetime of read access; gating login costs a core read per sign-in and a new
403 the app must handle (owner's call). KMS/Secrets Manager custody + rotation
runbook (the KYC key file included, plus a re-seal job so an old KYC key can be
retired); moving KYC photos to S3 + SSE-KMS behind `KycFileStore` (slice 12 says
when); whether an expired or rejected round's sealed ID number should be
dropped like its files (compliance); per-customer namespacing of inbound Idempotency-Keys
(HMAC(customerUuid ‖ key)) before propagation; the payment-limit VALUES
(slice 11 ships the mechanism dormant, pending compliance) and moving the
step-up thresholds into the same policy file; **offsite/automated** backup scheduling (the scripts are manual and write to the
box — copying them off is still an operator step);
PENDING_VERIFICATION expiry job; drop `IdempotencyFingerprinter`'s legacy
(unprefixed SHA-256) match once a full idempotency TTL has passed since the
keyed fingerprint deployed on every cell.
