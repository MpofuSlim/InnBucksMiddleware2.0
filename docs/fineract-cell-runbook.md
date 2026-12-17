# Fineract cell runbook

Standing up (or upgrading) the Fineract half of an InnBucks cell. First cell:
budget a day. Later cells: about an hour with this runbook. Everything here
assumes the box already runs Docker + compose and you can SSH to it.

The layout on the box:

```
~/InnBucksMiddleware2.0/            # this repo (middleware stack, root compose)
~/InnBucksMiddleware2.0/deploy/fineract/   # the Fineract stack (this kit)
```

## 0. One-time host setup

```sh
# The private network both stacks share — the ONLY path to Fineract's 8443.
docker network create innbucks-cell-shared
```

## 1. Pin + build the image (repo: MpofuSlim/fineract)

Upgrades are deliberate: pick the commit, tag it, let the Release workflow
build → Trivy-scan → push → attest. Never deploy a local `develop` build.

```sh
git -C fineract tag innbucks-cell-1 <commit>
git -C fineract push origin innbucks-cell-1
```

Watch the **Release InnBucks cell image** workflow. A red Trivy gate means a
fixable CRITICAL/HIGH CVE exists — upgrade it, or add a governed waiver to
`.trivyignore` (owner + reason + review date; rules in the file). On green,
the image exists as `ghcr.io/mpofuslim/fineract:innbucks-cell-1` and
`:sha-<commit>`, verifiable with:

```sh
gh attestation verify oci://ghcr.io/mpofuslim/fineract@<digest> --repo MpofuSlim/fineract
```

## 2. TLS: the cell CA and Fineract's keystore

One tiny internal CA per cell; Fineract serves its cert, the middleware
trusts the CA. Run in `deploy/fineract/ssl/` (gitignored — keys never leave
the box):

```sh
mkdir -p ssl && cd ssl
# Cell CA (10y) — the ONLY thing the middleware needs to trust.
openssl req -x509 -newkey rsa:4096 -sha256 -days 3650 -nodes \
  -keyout cell-ca.key -out cell-ca.crt -subj "/CN=InnBucks Cell CA"
# Fineract server cert, SAN = the compose network alias "fineract".
openssl req -newkey rsa:2048 -nodes -keyout fineract.key -out fineract.csr \
  -subj "/CN=fineract"
openssl x509 -req -in fineract.csr -CA cell-ca.crt -CAkey cell-ca.key \
  -CAcreateserial -days 825 -sha256 -out fineract.crt \
  -extfile <(printf "subjectAltName=DNS:fineract,DNS:localhost")
# Keystore for Fineract (password goes to FINERACT_KEYSTORE_PASSWORD in .env):
openssl pkcs12 -export -in fineract.crt -inkey fineract.key \
  -name fineract -out fineract-keystore.p12
# REQUIRED: openssl writes this 0600 owned by you, but the Fineract image runs
# as `nobody:nogroup` (fineract-provider/build.gradle), so the container can't
# open the mount and Boot dies at startup with
#   Caused by: java.nio.file.AccessDeniedException: /ssl/fineract-keystore.p12
# Safe: the P12 is password-protected and that password lives in .env at 0600,
# so a readable keystore alone yields nothing.
chmod 644 fineract-keystore.p12
```

### The middleware truststore MUST contain the public CAs too

> [!WARNING]
> `-Djavax.net.ssl.trustStore` **replaces** the JVM's default `cacerts`; it does
> not add to it. A truststore holding only the cell CA makes the middleware
> trust Fineract and **nothing else on the internet** — the SMS/notification
> gateway, and any other outbound HTTPS, fail with:
> ```
> PKIX path building failed: unable to find valid certification path to requested target
> ```
> Fineract keeps working the whole time, so this surfaces late — on the first
> outbound call that isn't Fineract. Build the store from the JVM's default
> trust anchors and add the cell CA alongside them.

```sh
cd deploy/fineract/ssl
TRUSTSTORE_PW=<generate: openssl rand -hex 24>

docker run --rm -v "$PWD":/w -w /w -e PW="$TRUSTSTORE_PW" eclipse-temurin:21-jre sh -c '
  set -e
  rm -f /w/ts.p12
  keytool -importkeystore -noprompt \
    -srckeystore "$JAVA_HOME/lib/security/cacerts" -srcstorepass changeit \
    -destkeystore /w/ts.p12 -deststoretype PKCS12 -deststorepass "$PW"
  keytool -importcert -noprompt -file /w/cell-ca.crt -alias innbucks-cell-ca \
    -keystore /w/ts.p12 -storetype PKCS12 -storepass "$PW"
  keytool -list -keystore /w/ts.p12 -storepass "$PW" | grep -c trustedCertEntry
'
sudo chown "$(id -u):$(id -g)" ts.p12
mv -f ts.p12 innbucks-cell-truststore.p12
```

That trailing `-list | grep -c` is the check that matters: expect roughly 150
entries. **`1` means you built the CA-only store and outbound HTTPS will fail.**

Wire the truststore into the **middleware** service (root
`docker-compose.yml`): mount it and extend `JAVA_TOOL_OPTIONS`:

```yaml
    volumes:
      - ./deploy/fineract/ssl/innbucks-cell-truststore.p12:/ssl/truststore.p12:ro
    environment:
      JAVA_TOOL_OPTIONS: >-
        -XX:MaxRAMPercentage=70.0
        -Djavax.net.ssl.trustStore=/ssl/truststore.p12
        -Djavax.net.ssl.trustStorePassword=<truststore password>
```

Never set the client to skip TLS verification instead.

## 3. Boot the Fineract stack

```sh
cd deploy/fineract
cp .env.example .env          # fill: image tag + three generated secrets
docker compose pull && docker compose up -d
docker compose logs -f fineract   # first boot runs all tenant migrations — minutes
```

8443 is loopback-only on the host. For the admin UI / provisioning from your
laptop: `ssh -L 8443:127.0.0.1:8443 <box>`.

### Postgres JIT is off

The compose starts Fineract's Postgres with `jit=off`. Fineract's list
queries are wide (hundreds of columns, about twenty joins), so the planner's
cost estimate passes JIT's thresholds and Postgres compiles each call to
machine code. On staging (2026-12-17), `GET /loans` took 6 s for 11 loans:
5.97 s compiling, 3 ms running. JIT only pays off for long analytical scans,
which this database does not run.

A cell running the previous compose picks the setting up only when the
container is recreated, which restarts Postgres. Fineract loses its database
for a few seconds and reconnects by itself. Do it at a quiet time:

```sh
cd deploy/fineract
docker compose up -d fineract-db        # recreates it with the new command
docker exec innbucks-fineract-db psql -U fineract -d fineract_default -Atc 'show jit'   # off
```

### Browser access (CORS)

imari, the CBS portal, calls Fineract from the browser. Fineract's own CORS
defaults accept every origin with credentials, so `docker-compose.yml` sets two
things:

- **Credentials are off, always.** With them on, any site a staff member
  visits could read Fineract's answers to calls carrying a Basic password the
  browser cached at Fineract's own sign-in prompt. Fineract is stateless and
  sets no cookie, so that cached password is the one browser-held credential.
  Off, other sites can't read those answers, and a credentialed call that
  needs a preflight (any JSON write, any custom header) is never sent. imari
  sets `Authorization` itself and never uses credentials mode, so it is
  unaffected. It is not an `.env` setting: nothing we run needs credentials.
- **Origins come from `FINERACT_CORS_ALLOWED_ORIGIN_PATTERNS`** in this box's
  `.env`. Unset is every origin, which is where cells stay until imari serves
  from its own host. Then set it to that exact origin (comma-separated for
  several), set the middleware's `CORS_ALLOWED_ORIGINS` to match, and run
  `docker compose up -d fineract`.

Allowed headers stay `*`. Spring answers that by echoing the headers a
preflight asks for (`CorsConfiguration.checkHeaders`), so `Authorization` and
`Fineract-Platform-TenantId` are allowed by name, which the browser requires
for `Authorization`.

Check it after any change, from `deploy/fineract`:

```sh
curl -sS --cacert ssl/cell-ca.crt -o /dev/null -D - -X OPTIONS \
  -H 'Origin: https://<imari origin>' \
  -H 'Access-Control-Request-Method: GET' \
  -H 'Access-Control-Request-Headers: authorization,fineract-platform-tenantid' \
  https://localhost:8443/fineract-provider/api/v1/offices | grep -i '^access-control'
```

Expect `Access-Control-Allow-Origin` naming the origin,
`Access-Control-Allow-Headers: authorization, fineract-platform-tenantid`, and
**no** `Access-Control-Allow-Credentials` line. An origin that is not allowed
gets a `403` with none of these headers.

Then run the same check against the public URL imari actually calls. If nginx
on that route adds `Access-Control-*` headers of its own, remove them: the
browser refuses a response carrying two `Access-Control-Allow-Origin` headers,
and one nginx sets alone would override this setting. Fineract is the only CORS
authority for its own API.

**What CORS does not cover.** A plain cross-site form post (no preflight) still
reaches Fineract carrying a cached Basic password. Fineract disables CSRF
protection (`SecurityConfig`), accepts the tenant as a `tenantIdentifier`
query parameter, and has endpoints that accept form-style bodies. The browser
only holds such a password if someone typed it into Fineract's own `401` Basic
prompt, so staff should sign in through imari, never at a Fineract URL in the
browser. The origin limit does not change this either.

## 4. Provision the tenant

**Per-market policy lives in `deploy/cells/cell.<iso>.env`, not in your shell
history.** Role grants, the maker-checker task list, control-account glCodes —
anything that should be identical every time this market's cell is stood up —
belongs in that file, which is committed and reviewable as a diff. Secrets stay
in the gitignored `.env`. From `deploy/fineract`, source both, add the three
passwords the script needs, and run it, all inside the parentheses:

```sh
( set -a; source ../cells/cell.zw.env; source .env; set +a   # policy, then secrets
  export MW_READ_PASSWORD="$(grep '^FINERACT_READ_PASSWORD=' ../../.env | cut -d= -f2-)"
  export MW_WRITE_PASSWORD="$(grep '^FINERACT_WRITE_PASSWORD=' ../../.env | cut -d= -f2-)"
  read -rsp 'admin password: ' ADMIN_PASSWORD; echo; export ADMIN_PASSWORD
  export CURL_OPTS="--cacert ssl/cell-ca.crt"
  ./provision-cell.sh )
```

The AppUser passwords come from the middleware's `.env`, the one place they
are kept. The script never changes an existing user's password, so they only
need to be the values the middleware already uses. The admin password is typed,
never stored on the box.

**Keep the parentheses.** They run the whole thing in a subshell, so nothing the
two files export outlives the run. A leftover export is not harmless:
- `.env` holds `FINERACT_IMAGE_TAG`, and `docker compose` prefers an exported
  variable over `.env`. So the next upgrade in that shell silently pulls the
  old image after you have edited `.env` (it did, on staging, 2026-10-29).
- It also leaves the cell's database, master and keystore passwords in the
  shell's environment, for every later command to inherit.
- `exec bash -l` does not clear any of it (`exec` hands the environment on); a
  new SSH session does.

Everything the script does is idempotent and **additive** — a re-run re-asserts
the cell file's intent and never revokes a grant the file does not name, because
stripping a permission an operator added deliberately is worse than leaving one
behind. See `deploy/cells/cell.example.env` for what each key means. **The one
exception is the middleware's own write role**, which loses
`DEPOSIT_SAVINGSACCOUNT` on every box that has not opted in to customer
deposits (see "Customer deposits at the core" below). And the cell file can
grant the middleware's own two roles nothing at all: their codes are set by the
script alone.

The block below is the equivalent done by hand, and still the right shape for a
first stand-up where you are generating the passwords as you go:

```sh
cd deploy/fineract
export ADMIN_PASSWORD=password                  # the stock default…
export ROTATE_ADMIN_PASSWORD="$(./provision-cell.sh --gen-password)"   # …rotated first thing
export MW_READ_PASSWORD="$(./provision-cell.sh --gen-password)"
export MW_WRITE_PASSWORD="$(./provision-cell.sh --gen-password)"
export CELL_CURRENCY=USD
export CURL_OPTS="--cacert ssl/cell-ca.crt"
# Optional but recommended: registers Fineract's Web hook back to the
# middleware so a teller/admin posting still SMSes the customer. Put the SAME
# value in the middleware .env as FINERACT_CORE_EVENTS_TOKEN (it is the
# webhook's auth, carried in the URL over the private cell network).
export CORE_EVENTS_TOKEN="$(openssl rand -hex 32)"
# Optional: the CBS console's Entity ("company") client dropdowns. The defaults
# are ZIMBABWE-shaped — set these per market, or to '' to skip. See below.
# export CLIENT_CONSTITUTIONS="Sole Trader|Partnership|…"
# export CLIENT_BUSINESS_LINES="Agriculture|Mining|…"
# STAGING ONLY: let the middleware's write user post customer deposits. Never on
# production; see "Customer deposits at the core" below.
# export MIDDLEWARE_CUSTOMER_DEPOSITS=1
RUN_SMOKE=1 ./provision-cell.sh
```

Use `--gen-password`, not `openssl rand -base64 24`: Fineract's active
`strong` policy forbids **consecutive repeated characters**, which base64
output violates about 40% of the time. The script also pre-checks all three
passwords against the cell's active policy before its first write, so a bad
one fails immediately instead of half-way through the run.

The script is idempotent (re-run safely, including after the admin password
has already been rotated — it detects that and skips step 2). It waits for
Fineract, rotates the admin password, allows the cell currency, creates the
zero-interest wallet savings product, creates the two least-privilege roles +
AppUsers (verifying every permission code exists on this build first — never
`ALL_FUNCTIONS`), and with `RUN_SMOKE=1` drives the adapter's exact call
sequence (client → wallet create/approve/activate → deposit → read-back by
external id) using the new middleware credentials. Without the customer-deposit
opt-in, the deposit is a zero-amount probe the core must refuse, and the
read-back reads the wallet (see "Customer deposits at the core" above). It
prints the values the
middleware's `.env` needs. **Store the rotated admin password in your
password manager** — it is the break-glass credential for this cell.

That block exports into your shell on purpose: you need `$MW_READ_PASSWORD`
and `$MW_WRITE_PASSWORD` afterwards for the middleware's `.env`, and
`$ROTATE_ADMIN_PASSWORD` for your password manager. Once all three are stored,
**end the SSH session** (`exit`). Until then every command in that shell
inherits the cell's admin password.

### Customer deposits at the core: staging opts in, production never

`POST /transactions/deposit` is an unfunded cash-in: any signed-in customer
credits their own wallet with any amount, from nothing. Two independent locks
keep it shut, and **both** must be opened for it to work:

| lock | where | production | staging |
|---|---|---|---|
| the middleware's switch | `TRANSACTIONS_DEPOSIT_ENABLED` in the **middleware's** `.env` (section 5) | unset | `true` |
| the core's permission | `MIDDLEWARE_CUSTOMER_DEPOSITS` in **`deploy/fineract/.env`**, read by `provision-cell.sh` | unset | `1` |

The second lock exists because the first one is a line in a gitignored file:
copied from staging at go-live, it would reopen money creation with no review
and no record, while the middleware's Fineract user still held the permission.
Now, unless the box says `MIDDLEWARE_CUSTOMER_DEPOSITS=1`, step 5 grants
`innbucks-mw-write` every write code **except** `DEPOSIT_SAVINGSACCOUNT` and
then **revokes** it (`PUT /v1/roles/{id}/permissions` with `false`, which
Fineract applies as a removal). Fineract then refuses the middleware's deposits
with `403 error.msg.not.authorized` whatever the middleware's flag says.

> [!IMPORTANT]
> **The core's lock is closed only on a cell this script has provisioned since
> the lock was added.** It lives in Fineract's roles, not in the middleware
> image, so rolling a new image changes nothing there: a cell provisioned
> earlier keeps `DEPOSIT_SAVINGSACCOUNT` on `innbucks-mw-write`, and the
> middleware's switch stays its ONLY lock until `provision-cell.sh` runs on it
> again. That run is a required, one-time rollout step on every existing cell;
> see "One-time rollout" below.

- **Why `deploy/fineract/.env` and not the cell file.** `cell.zw.env` is shared
  by every ZW box, staging and production alike, so a committed switch would be
  on for both or off for both. The opt-in is per box, like the secrets, in the
  file the canonical run sources **after** the cell file. The script **refuses
  to run** while any `deploy/cells/*.env` assigns it, and refuses any value but
  `1`, `0` or unset (`true` and `yes` stop the run rather than being guessed).
  Staging adds the line once:

  ```sh
  echo "MIDDLEWARE_CUSTOMER_DEPOSITS=1" >> deploy/fineract/.env   # STAGING ONLY
  ```
- **Step 6f proves it from what Fineract will enforce**, not from what step 5
  asked for: it reads every role the user `innbucks-mw-write` holds and looks
  for `DEPOSIT_SAVINGSACCOUNT` or `ALL_FUNCTIONS` (which stands in for every
  code). It prints `LOCKED` (no opt-in) or `ON` (opted in). A role someone added
  to the user in the console, a bank role that 6b widened while the user holds
  it, or a revoke that maker-checker parked (a 200 that changed nothing), is
  reported as `deposit lock OPEN`. The script never removes a role the bank
  assigned: take that role off the user in the console and re-run. **It runs
  after every step that writes a role** (5 and 6b), so it reads the state the
  run leaves behind; `provision-selftest.sh` fails if a role or user write is
  ever placed after it. Problems here and in step 5's revoke are collected
  rather than fatal on the spot, so every other step still runs (6e's
  maker-checker assertion above all), and **the run then fails**.
- **A cell file cannot grant the middleware's roles.** Step 6b refuses any
  `BANK_ROLE_GRANTS` entry naming `innbucks-mw-read` or `innbucks-mw-write`, in
  any letter case: nothing of the entry is applied, and the run fails at the end
  until the line is removed. Their codes are the script's (`READ_PERMS` /
  `WRITE_PERMS` in `provision-lib.sh`). Before this, step 6a ran ahead of 6b, so
  `innbucks-mw-write=DEPOSIT_SAVINGSACCOUNT` in `cell.zw.env` (the file
  production sources too) re-granted the code step 5 had just revoked, the run
  printed `LOCKED` and exited 0, and it did so on every re-run. The selftest also
  fails on any committed cell file that names either role.
- **`RUN_SMOKE=1` without the opt-in** does not post the 1.00 deposit. It sends
  a **zero-amount** deposit as `innbucks-mw-write` and requires the core to
  refuse it with `403 error.msg.not.authorized`: the lock, proved end to end
  with the real credential. Zero cannot move money even if the lock were open
  (Fineract's validator refuses it), so a `400` there means the permission
  check let the command through: `deposit lock OPEN`, and the run fails. The
  read credential is still proven, by reading the probe wallet back. There is
  no transfer step in this smoke; the end-to-end smoke in section 5 funds its
  transfer per cell (a teller deposit on production).
- **Step 6e protects what step 5 grants.** On a box without the opt-in,
  `DEPOSIT_SAVINGSACCOUNT` is not a middleware code, so 6e leaves it alone: the
  bank may put teller deposits under dual control there.

**Re-provisioning an existing cell** (for example production after this change,
with nothing new in its `.env`) revokes `DEPOSIT_SAVINGSACCOUNT` from
`innbucks-mw-write` on that run, and 6f must print `LOCKED`. Nothing else
changes: transfers need only `CREATE_ACCOUNTTRANSFER`, withdrawals keep
`WITHDRAWAL_SAVINGSACCOUNT`, registration keeps its codes, and teller deposits
run under the bank's own roles. **On staging, add the opt-in line before
re-running**, or the run closes staging's deposits at the core. If that happens
anyway, the app sees `502 core_banking_unavailable` (not a 422 naming the
permission) and the ledger row is `FAILED` with `core_auth_failed`, never
parked `UNKNOWN`; the middleware log names the missing permission. Add the
line and re-run.

#### One-time rollout: re-provision every existing cell

Do this once on every cell that was provisioned before the core deposit lock
existed, after that change merges. It is not part of the image roll, and
nothing else will do it.

1. **Every cell except staging (production first).** Change nothing in
   `deploy/fineract/.env`: no `MIDDLEWARE_CUSTOMER_DEPOSITS` line is exactly
   what closes the lock. Run the canonical sequence from the top of this
   section:

   ```sh
   cd deploy/fineract
   ( set -a; source ../cells/cell.zw.env; source .env; set +a   # policy, then secrets
     export MW_READ_PASSWORD="$(grep '^FINERACT_READ_PASSWORD=' ../../.env | cut -d= -f2-)"
     export MW_WRITE_PASSWORD="$(grep '^FINERACT_WRITE_PASSWORD=' ../../.env | cut -d= -f2-)"
     read -rsp 'admin password: ' ADMIN_PASSWORD; echo; export ADMIN_PASSWORD
     export CURL_OPTS="--cacert ssl/cell-ca.crt"
     ./provision-cell.sh )
   ```

   Done means BOTH: the run exits 0, and step 6f prints
   `LOCKED: no role of innbucks-mw-write grants DEPOSIT_SAVINGSACCOUNT or
   ALL_FUNCTIONS`. A `deposit lock OPEN` line, or a refusal of a cell-file
   entry, fails the run: fix what it names and re-run. Then check the
   middleware side is closed as well: its `.env` has no
   `TRANSACTIONS_DEPOSIT_ENABLED` line, and its boot logs `Customer deposits:
   OFF`.

   For end-to-end proof, add `RUN_SMOKE=1`: the core must refuse a real
   zero-amount deposit sent with the write credential. Fineract cannot delete
   the `SMOKE-Probe` client and wallet that run leaves behind, so on production
   use it only where the bank accepts that; 6f is the required check.
2. **Staging.** Add the opt-in line first (above), then the same run. 6f must
   print `ON`, and the smoke's 1.00 deposit must succeed.

Until a cell has had this run, treat its core lock as open, whatever this
section says about the design.

### Client Constitution / Main Business Line code values (step 4d)

Fineract ships the two **codes** the Entity-client form reads but **zero
values**, and it rejects any `clientNonPersonDetails` block with no
`constitutionId` — so on an unseeded cell the CBS console's Company Details
section cannot be used at all (contract in
[`client-legal-form-api.md`](client-legal-form-api.md)). Step 4d seeds them.

- **The defaults are Zimbabwe-shaped** — `Private Business Corporation` is a
  COBE Act entity type. Set `CLIENT_CONSTITUTIONS` / `CLIENT_BUSINESS_LINES`
  (`|`-separated) for any other market, or `''` to skip and let an admin add
  them under Admin → System → Manage Codes.
- **Get the constitution list signed off before a cell serves real companies.**
  Each value becomes a `m_client_non_person.constitution_cv_id` foreign key, so
  renaming or dropping one afterwards is a migration, not an edit. Seeding is
  additive and never touches values already on the cell.
- **This step is deliberately non-fatal.** The middleware creates only PERSON
  clients, so nothing it does depends on these; a back-office form section must
  not be able to fail a cell stand-up. Failures print `WARN` lines naming the
  cause (missing `CREATE_CODEVALUE`, or maker-checker parking the writes — a
  success-shaped 2xx with no `resourceId`), and re-running the script is the
  fix.

If step 1 reports that Fineract rejected the credentials, that is a password
problem and waiting will not fix it — on a re-run, `ADMIN_PASSWORD` must be
the value you rotated *to* (or leave `ROTATE_ADMIN_PASSWORD` exported at that
same value and the script will work it out).

### Fineract's seeded demo super user (step 6a)

Fineract's own seed data creates `interopUser` on every new tenant, in the
`Super user` role (`ALL_FUNCTIONS`), under a seeded password nobody manages.
Nothing InnBucks runs uses it: the middleware signs in as `innbucks-mw-read` /
`innbucks-mw-write`, and Fineract's interoperation module is not in use. So
step 6a deletes it on every run. That is Fineract's soft delete: the account
can no longer sign in, and its audit history stays.

- **A cell provisioned before this step** still has it. The next run removes
  it and logs `removed user id 3.`; after that the step logs `none present.`
- **A refused delete, or one maker-checker parks,** fails the run at the end
  ("Fineract's seeded demo super user is still active"), after every other
  step has run. Fix what it names, or approve the parked delete, and re-run.
- **`system`** (id 2) is left on purpose. It has the same seeded password but
  holds no role, so it can sign in and do nothing, and Fineract runs scheduled
  jobs as it.

This lists who still holds the super-user role on a cell. It is seeded as
`Super user` and may have been renamed, hence the case-insensitive match.
Compliance reviews this list: anyone on it can approve their own maker-checker
commands.

```sh
cd deploy/fineract
docker compose exec -T fineract-db psql -U fineract -d fineract_default -c "
SELECT u.username, u.firstname, u.lastname FROM m_appuser u
JOIN m_appuser_role ur ON ur.appuser_id = u.id JOIN m_role r ON r.id = ur.role_id
WHERE upper(r.name) = 'SUPER USER' AND NOT u.is_deleted ORDER BY 1;"
```

### Staff password policy (step 6a2)

Fineract can lock an account after repeated wrong passwords, expire passwords
and refuse the reuse of recent ones. All three are off on a new tenant. Step
6a2 switches them on from the cell file and, on every run, protects the
accounts that must never be caught by them.

**Always, whatever the cell file says.** The script's own three accounts
(`innbucks-mw-read`, `innbucks-mw-write` and the admin it signs in as) are set
to "password never expires" with login retries off, and that is read back
before anything is switched on. If it did not land (the account is missing, the
update was refused, or maker-checker parked it), no setting is switched on and
the run fails at the end.

- A locked or expired middleware account stops every payment. Lockout needs no
  sign-in to trigger: anyone who can reach Fineract and knows the username
  locks the account by sending wrong passwords.
- A locked admin leaves nobody able to unlock anyone.
- The admin is therefore protected by its password alone. Keep it generated
  (`ROTATE_ADMIN_PASSWORD="$(./provision-cell.sh --gen-password)"`); the step
  warns when the one it was given is under 16 characters. Rotating it is a
  procedure, not something Fineract forces.
- Switching login retries off also clears a lock. If someone enabled lockout
  on a middleware account in the console and it locked, re-running the script
  is the fix.

**From the cell file** (`deploy/cells/cell.<iso>.env`). A key left out, or 0,
leaves that control as the console has it. The script never switches one off
or lowers it.

| Key | Range | Fineract configuration |
|---|---|---|
| `STAFF_LOGIN_MAX_ATTEMPTS` | 3 to 10 | `max-login-retry-attempts` |
| `STAFF_PASSWORD_MAX_AGE_DAYS` | 30 to 365 | `force-password-reset-days` |
| `STAFF_PASSWORD_HISTORY_COUNT` | 1 to 24 | `password-reuse-check-history-count` |

- **A value outside its range is refused** and fails the run; the other
  settings still apply.
- **Each setting is read back** after it is written, because an update that
  maker-checker parks also answers 200.
- **Lockout is counted only for accounts with login retries enabled**, and a
  new account starts with it off. With the limit set, every run switches it on
  for every account except the script's own, `system` and the usernames in
  `STAFF_LOGIN_LOCKOUT_EXEMPT_USERS`. An account created between runs is not
  covered until the next run, unless the console sends
  `isLoginRetriesEnabled: true` when it creates the user.
- **Password history only works from `innbucks-cell-10`.** Before it, the
  check compared two salted hashes and never matched.

**Before lockout or expiry is switched on, the console must handle them.**

- A locked account answers 401, exactly like a wrong password, and stays
  locked until an administrator unlocks it. The user API does not say which
  accounts are locked.
- A tab that keeps calling with an old password counts as wrong passwords and
  locks its own account. The console must stop at the first 401.
- An expired password makes every call answer 400 with
  `error.msg.password.outdated` until the user changes it through
  `POST /v1/users/{id}/pwd`. Signing in through `POST /v1/authentication`
  answers 403 with `shouldRenewPassword: true`.

**Unlocking an account.** There is no unlock command: switching the account's
login retries off clears the lock and the failed-attempt count, and switching
them back on restores the protection. As an administrator:

```sh
api() { curl -sS $CURL_OPTS -u "mifos:$ADMIN_PASSWORD" -H 'Fineract-Platform-TenantId: default' \
          -H 'Content-Type: application/json' "$@"; }
api https://localhost:8443/fineract-provider/api/v1/users | jq -r '.[] | "\(.id)\t\(.username)"'
api -X PUT -d '{"isLoginRetriesEnabled":false}' https://localhost:8443/fineract-provider/api/v1/users/<id>
api -X PUT -d '{"isLoginRetriesEnabled":true}'  https://localhost:8443/fineract-provider/api/v1/users/<id>
```

**Not managed here: `force-password-reset-on-first-login`. Leave it off.**
While it is on, Fineract marks every account an administrator creates or
re-passwords as "must change password" and refuses all its calls until it
does. That includes a middleware AppUser that is re-created, or re-passworded
in the console: every payment is then refused. The step warns while the setting
is on.

**The last thing the step does** is sign in as each middleware AppUser with
the password given to the run.

- `signs in, password current`: the account works.
- A password Fineract wants renewed **fails the run**: every middleware call as
  that user is being refused. Change the password as that user
  (`POST /v1/users/{id}/pwd` with its current credentials), then put the new
  value in the middleware's `.env` and recreate the middleware. Re-apply the
  bcrypt cost afterwards ("AppUser bcrypt cost", below).
- A 401 only warns: the password given to this run is wrong. If the
  middleware's own `.env` holds the same value, it cannot sign in either.

### Staff two-factor sign-in (switching it on)

Fineract's two-factor sign-in is a boot setting,
`FINERACT_SECURITY_2FA_ENABLED`, and it is off on every cell today. The cell
compose declares it (default `false`); the Fineract service has no
`env_file:`, so a value in `deploy/fineract/.env` reaches the container only
through that declaration. With it on, Fineract refuses every API call by a user
who cannot bypass it unless the call carries that user's two-factor access
token (`Fineract-Platform-TFA-Token`). So, in this order:

1. **Re-provision the cell** with a `provision-cell.sh` that carries
   `SERVICE_PERMS`. Step 5 then gives both middleware roles
   `BYPASS_TWOFACTOR`: the two AppUsers are service accounts with nobody to
   type a code, and without it every registration, payment and read the
   middleware makes is refused the moment two-factor goes on. Check it
   landed: `GET /v1/roles/{id}/permissions` on `innbucks-mw-read` and
   `innbucks-mw-write` shows `BYPASS_TWOFACTOR` selected on both.
2. **Deploy a middleware image** whose console statement endpoints forward
   the operator's token (`ConsoleStatementController`, the
   `Fineract-Platform-TFA-Token` header). An older image sends the operator's
   Basic credential alone, and every console statement then reads as
   `404 account_not_accessible`.
3. **Give Fineract a way to send the codes** (its SMS or email delivery for
   two-factor) and test it with one staff account.
4. **The console** must ask for the code after the password and send the
   token on every call, to Fineract and to the middleware's console
   statement endpoints. Without that screen, switching two-factor on signs
   every member of staff out.
5. Add `FINERACT_SECURITY_2FA_ENABLED=true` to `deploy/fineract/.env`, then
   recreate the Fineract container
   (`docker compose up -d --no-build --force-recreate fineract`) and check it
   landed: `docker exec innbucks-fineract printenv FINERACT_SECURITY_2FA_ENABLED`
   prints `true`. Two copies of Fineract need the same value. To switch it
   off again, remove the line and recreate.

`BYPASS_TWOFACTOR` is a "special" permission: it grants nothing but skipping
the code, and Fineract never lets it be maker-checkered. Never grant it to a
person's role. What stands in for a second factor on the two AppUsers is their
generated password (about 122 bits), which lives only in the middleware's
`.env`; keep them on an address allow-list as well once the fork's allow-list
is switched on.

### Sealing Fineract's audit trail

From `innbucks-cell-40` the fork seals its audit trail: every final command,
access-log row and field change gets an HMAC seal chained to the one before it
(job **Seal Audit Records**, every minute), and **Verify Audit Seals** (daily
02:15, or `POST /v1/auditseals/verify`) reports any record changed or deleted
in the database, a broken or cut chain, and a final record left unsealed.
`GET /v1/auditseals` shows the state (`READ_AUDITSEAL`). The key is
`FINERACT_AUDIT_SEAL_SECRET`; without it nothing is sealed.

Switching it on, once per cell, on the box:

```sh
cd ~/InnBucksMiddleware2.0/deploy/fineract
grep -q '^FINERACT_AUDIT_SEAL_SECRET=' .env \
  || echo "FINERACT_AUDIT_SEAL_SECRET=$(openssl rand -base64 48 | tr -d '\n')" >> .env
docker compose up -d --no-build --force-recreate fineract
# the key's length only, never its value:
docker exec innbucks-fineract sh -c 'printf %s "$FINERACT_AUDIT_SEAL_SECRET" | wc -c'
```

The length must be at least 32 (the line above makes 64). Within a few minutes
`GET /v1/auditseals` shows `configured: true` and `sealedCount` rising; the
first runs seal the existing history in batches.

- **One key per cell, rotated deliberately.** To rotate, move the current
  value to `FINERACT_AUDIT_SEAL_PREVIOUS_SECRETS` (comma separated, if there
  are several), put a new one in `FINERACT_AUDIT_SEAL_SECRET`, and recreate
  Fineract. New seals use the new key; the old ones are still checked in
  full. A seal naming a key that is in neither variable is reported as
  `UNKNOWN_KEY`, never skipped: the key id is a column like any other, so
  skipping would let anyone who can write the database hide a change by
  relabelling its seal. Rotating does not undo a leak: history sealed under a
  leaked key is only as trustworthy as that key's custody was.
- **The newest seals can be cut off by someone who can write the database**
  (delete the last seals and move the head back): the chain, like the
  middleware's own audit chain, has no anchor outside the database. Each
  daily check logs the head (`head seal N chain <first 16 hex>`); kept off
  the box, those lines show a later cut. Ship Fineract's log off the box.
- **The seal is only as strong as the separation between who holds this key
  and who can write Fineract's database.** Today both live on the same box,
  and `backup-cell.sh` copies `deploy/fineract/.env` into every backup (the
  same posture as the middleware's `AUDIT_HMAC_SECRET`). It still catches a
  change made with database access alone (a DBA, a leaked DB password, a
  restored or edited dump); moving the key to a secrets store the DBAs cannot
  read is the step that makes it catch them too.
- **Two copies of Fineract need the same key**, or each refuses the other's
  seals as forged.
- A failed check is an ERROR line in Fineract's log
  (`Audit seals FAILED verification: …`) and a row in `m_audit_seal_check`.
  It is never expected: read what it names before anything else.

### Lost the AppUser passwords (break-glass)

Fineract has no way to read a password back, and `provision-cell.sh`
deliberately will not change an existing user's password — so a lost
`MW_WRITE_PASSWORD` means the middleware `.env` cannot be completed. Rather
than hunt for the old values, mint all three fresh. Spring's delegating
encoder stores `{bcrypt}$2b$...`, so the hashes can be written directly.

**Note the two different bcrypt costs below — that split is deliberate**, and
the reasoning is in [AppUser bcrypt cost](#appuser-bcrypt-cost-6-on-the-money-path)
directly after this section. Do not "tidy" them into one value.

```sh
cd deploy/fineract

ADMIN_PW=$(./provision-cell.sh --gen-password)
READ_PW=$(./provision-cell.sh --gen-password)
WRITE_PW=$(./provision-cell.sh --gen-password)
printf '\nSAVE THESE\n  mifos             : %s\n  innbucks-mw-read  : %s\n  innbucks-mw-write : %s\n\n' \
  "$ADMIN_PW" "$READ_PW" "$WRITE_PW"

cat > /tmp/hash.py <<'PYEOF'
import os, bcrypt
# admin is interactive and low-volume -> keep the strong default cost.
# The two middleware users are verified on EVERY money movement -> cost 6.
# See "AppUser bcrypt cost" below before changing either number.
for k, cost in (("A", 10), ("R", 6), ("W", 6)):
    h = bcrypt.hashpw(os.environ[k].encode(), bcrypt.gensalt(cost)).decode()
    print(k + "_HASH='{bcrypt}" + h + "'")
PYEOF

eval "$(docker run --rm -v /tmp/hash.py:/hash.py:ro \
  -e A="$ADMIN_PW" -e R="$READ_PW" -e W="$WRITE_PW" \
  python:3-slim sh -c 'pip install -q bcrypt && python /hash.py')"

docker compose exec -T fineract-db psql -U fineract -d fineract_default -v ON_ERROR_STOP=1 <<SQL
UPDATE m_appuser SET password='${A_HASH}', firsttime_login_remaining=false, password_reset_required=false, nonexpired=true, nonlocked=true, nonexpired_credentials=true, enabled=true WHERE username='mifos';
UPDATE m_appuser SET password='${R_HASH}', firsttime_login_remaining=false, password_reset_required=false, nonexpired=true, nonlocked=true, nonexpired_credentials=true, enabled=true WHERE username='innbucks-mw-read';
UPDATE m_appuser SET password='${W_HASH}', firsttime_login_remaining=false, password_reset_required=false, nonexpired=true, nonlocked=true, nonexpired_credentials=true, enabled=true WHERE username='innbucks-mw-write';
SQL

docker compose restart fineract
```

Verify with an authenticated call. **`401` is the only failure** — the two
middleware users correctly return `403` on `/v1/offices` because they hold no
`READ_OFFICE`; that is least-privilege working, not a broken credential.

The same UPDATE clears `nonlocked`, which matters because Fineract locks an
account after repeated failed logins — retrying a stale password is enough to
lock yourself out, and the symptom looks identical to a wrong password.

### AppUser bcrypt cost (6 on the money path)

**`innbucks-mw-read` and `innbucks-mw-write` are stored at bcrypt cost 6, not
the default 10. `mifos` stays at 10.** This is a deliberate, measured
trade-off; the reasoning matters more than the number.

**Why it is safe here.** bcrypt's work factor exists to make *guessing* a
password expensive — it buys time against an offline attack on a stolen hash of
a LOW-entropy, human-chosen secret. These two are service accounts whose
passwords come from `provision-cell.sh --gen-password`: 20 characters from a
68-character alphabet, about **122 bits of entropy**. At that size the search
space is the defence and the KDF cost is irrelevant — cost 6 and cost 10 are
both "will never be brute-forced." `mifos` keeps cost 10 because it is
interactive, low-volume, and more likely to be given a human-chosen password one
day.

**This argument is conditional, and the condition must be checked.** It holds
only while those passwords really are generated. Before writing a cost-6 hash,
confirm the plaintext is long and varied (prints no secret):

```sh
p=$(grep -E '^FINERACT_WRITE_PASSWORD=' ~/InnBucksMiddleware2.0/.env | cut -d= -f2-)
echo "length=${#p} distinct=$(printf '%s' "$p" | fold -w1 | sort -u | wc -l)"
```

Want length ≥ 16 and distinct ≥ 15. **If someone has set a memorable password,
cost 6 is not acceptable** — regenerate before lowering the cost.

**Why it is worth doing.** `SecurityConfig` (fork) wires a
`DaoAuthenticationProvider` with `PasswordEncoderFactories
.createDelegatingPasswordEncoder()`, and there is **no password-verification
cache on that path** — `matches()` runs on every single request. Every deposit,
every balance read and every ownership check pays the full hash. Measured on the
staging cell (2026-08-27), same endpoint, single-threaded, five samples each:

| | median | mean |
|---|---|---|
| cost 10 | 187ms | 189ms |
| cost 6 | 98ms | 107ms |

**~85ms per authenticated request**, on a box where Fineract was spending ~425ms
of CPU per deposit — so roughly a 25% throughput gain, all of it CPU handed back.

**The trap: this is not durable.** `BCryptPasswordEncoder.matches()` reads the
cost out of the stored hash, so nothing in config pins it. **Any password change
through Fineract's API re-hashes at the delegating encoder's default cost 10 and
silently reverts this** — no error, no log, throughput just quietly drops back.
That includes a `provision-cell.sh` run that rotates these users, and the admin
UI. After any credential rotation, re-apply cost 6 and re-check:

```sh
docker exec innbucks-fineract-db psql -U fineract -d fineract_default -At -c \
  "SELECT username, substring(password from 1 for 15) FROM m_appuser
    WHERE username LIKE 'innbucks-mw-%';"
```

Both rows must read `{bcrypt}$2b$06$`. A `$10$` there means the change was lost.

Apply it the same way the break-glass section does — generate the hash at cost 6
and `UPDATE m_appuser` directly. **Verify with an authenticated call before
walking away: `401` is the only failure**; `403` on `/v1/offices` is
least-privilege working correctly and proves the password verified. Keep the old
hash to hand until you have seen that, because a bad hash locks the middleware
out of the core entirely.

### Maker-checker must not gate the middleware's commands

Fineract's dual-control workflow returns a **success-shaped response** for a
command it parks: HTTP 200 with `{"commandId":N,"rollbackTransaction":true}`
and no `resourceId`, while the transaction is rolled back
(`CommandSourceService.processCommand` → `RollbackTransactionNotApprovedException`).
Nothing was created. Downstream you get a baffling error — the smoke's
`POST /v1/savingsaccounts` complaining that `clientId` is mandatory, because
the client id it was told to use came back empty.

An automated rail cannot satisfy dual control: there is no second human, and
the middleware's service account must not be a checker super user. So the
codes the middleware issues have to be exempt — and only those, leaving every
human-facing permission under maker-checker as before.

```sh
docker compose exec -T fineract-db psql -U fineract -d fineract_default \
  -c "SELECT name, enabled FROM c_configuration WHERE name = 'maker-checker';"
docker compose exec -T fineract-db psql -U fineract -d fineract_default \
  -c "SELECT code, can_maker_checker FROM m_permission
      WHERE code IN ('CREATE_CLIENT','ACTIVATE_CLIENT','CREATE_SAVINGSACCOUNT',
                     'APPROVE_SAVINGSACCOUNT','ACTIVATE_SAVINGSACCOUNT',
                     'DEPOSIT_SAVINGSACCOUNT','WITHDRAWAL_SAVINGSACCOUNT',
                     'CREATE_ACCOUNTTRANSFER');"
```

If the global flag is on and any of those codes has `can_maker_checker = t`:

```sh
docker compose exec -T fineract-db psql -U fineract -d fineract_default \
  -c "UPDATE m_permission SET can_maker_checker = false
      WHERE code IN ('CREATE_CLIENT','ACTIVATE_CLIENT','CREATE_SAVINGSACCOUNT',
                     'APPROVE_SAVINGSACCOUNT','ACTIVATE_SAVINGSACCOUNT',
                     'DEPOSIT_SAVINGSACCOUNT','WITHDRAWAL_SAVINGSACCOUNT',
                     'CREATE_ACCOUNTTRANSFER');"
docker compose restart fineract
```

On a box **without** the customer-deposit opt-in (production), leave
`'DEPOSIT_SAVINGSACCOUNT'` out of the UPDATE: the middleware cannot issue it
there, so its flag is the bank's dual control on teller deposits, not a rail
problem. Step 6e makes the same distinction.

The column is `can_maker_checker` — not `is_maker_checker`, which is the name
the API and the docs suggest. Note also that `CREATE_CLIENT` alone is not
enough to check: creating a client with `active:true` runs the activate
command inline, so `ACTIVATE_CLIENT` gates it too.

**The middleware now also guards this client-side** (`FineractClient`
refuses a `rollbackTransaction:true` response as `CoreUnknownOutcomeException`,
pinned by the parked-command cases in `FineractClientContractTest`): a
mis-flagged permission can no longer make a parked deposit read as a SUCCESS
— the row parks UNKNOWN, the log screams `Fineract PARKED command … for
maker-checker approval`, and the parked-overdue page fires if it's not fixed.
The rail still stalls until the SQL above runs, so the guard is a tripwire,
not a substitute for the exemption. Never resolve it by approving the parked
commands in bulk from the Checker Inbox — approval RE-EXECUTES them, moving
customer money at approval time, hours after the app told the customer the
movement failed.

### Maker-checker is provisioned, not hand-configured

`provision-cell.sh` steps 6b–6e apply the bank's operational policy from the
cell file, in the one order that is safe, and 6f then checks what they left:

1. **6b** grant the bank's operational roles (`BANK_ROLE_GRANTS`) — the role
   must ALREADY EXIST (roles belong to the bank; a name matching nothing is
   refused, with the closest existing names printed), and every code is checked
   against the running build first, so a typo warns loudly instead of silently
   producing a role that authenticates fine and is refused everywhere. The
   middleware's own two roles are never the bank's: an entry naming either is
   refused and fails the run (see "Customer deposits at the core").

   **Get the role names from the cell, never from a test script.** 6b used to
   create a missing role, and on the ZW cell that turned three near-miss names
   ("Test Internal Auditor" vs the real "TEST Internal Audit") into three empty
   roles nobody held — each granted correctly and each reported as success,
   while the auditor still could not read the audit log. A grant to a role with
   no members changes nothing for anyone, so check both:

   ```sh
   api GET /v1/roles | jq -r '.[]|"\(.id)\t\(.name)"'
   api GET /v1/users | jq -r '.[]|"\(.username)\t\([.selectedRoles[]?.name]|join(", "))"'
   ```
2. **6c** make the GL control accounts refuse manual journals
   (`CONTROL_ACCOUNT_GLCODES`, keyed on glCode because ids differ per cell).
3. **6d** warn about loan products whose accounting rule is None — a write-off
   on one of those succeeds and posts **nothing** to the GL, silently.
4. **6e** flag the bank's maker-checker tasks (`MAKER_CHECKER_TASKS`), then
   **assert the middleware's own permission codes are NOT flagged**, then
   optionally flip the global switch (`ENABLE_MAKER_CHECKER`).
5. **6f** verify the customer-deposit lock on what the steps above left behind
   (not configurable; see "Customer deposits at the core").

**Step 6e's assertion is not configurable and runs on every provision.** It is
derived from what step 5 actually grants (`mw_protected_codes` in
`provision-lib.sh`: `READ_PERMS` plus the write role's grant list) rather than a
copied list, so adding a permission to the middleware protects it
automatically. `DEPOSIT_SAVINGSACCOUNT` is therefore protected only
on a box opted in to customer deposits; elsewhere it is the bank's code and may
be dual-controlled. If it finds one flagged it unflags it and says so.

> [!IMPORTANT]
> **Apache Fineract SEEDS three of the middleware's own write permissions as
> maker-checkerable.** This is not a guard against a careless console user — a
> virgin cell arrives with part of the customer rail already flagged. Verified
> in `0002_initial_data.xml` on 2026-09-18 (66 of 834 seeded permissions carry
> `can_maker_checker="true"`):
>
> | code | id | seeded | what it is for us |
> |---|---|---|---|
> | `APPROVE_SAVINGSACCOUNT` | 359 | **true** | the approve leg of the wallet saga — every registration |
> | `ACTIVATE_CLIENT` | 313 | **true** | every registration |
> | `CREATE_ACCOUNTTRANSFER` | 379 | **true** | every customer transfer |
> | `CREATE_SAVINGSACCOUNT` | 189 | false | — |
> | `DEPOSIT_` / `WITHDRAWAL_SAVINGSACCOUNT` | 250/252 | false | — |
>
> The flag sits harmless while the global switch is off, so a cell can carry it
> for months and break only on the day someone enables maker-checker. Then
> registration and transfers park, and `FineractClient.failIfParkedByMakerChecker`
> correctly refuses them as `CoreUnknownOutcomeException` — the customer simply
> cannot register or transfer, by any route.
>
> So run 6e **before** enabling maker-checker on any new cell, and read its last
> line. "Keep the middleware's codes off the task list" is not enough advice on
> its own: Fineract puts three of them on that list for you.

On the ZW cell (2026-09-18) the assertion found `CREATE_SAVINGSACCOUNT` and
`CREATE_ACCOUNTTRANSFER` flagged. Only the second is seeded that way, and
nothing in the fork ever flips the first — so someone had used the console's
*Configure Maker Checker Tasks* screen. `PUT /permissions` merges rather than
replaces (`PermissionWritePlatformServiceJpaRepositoryImpl:58`, iterating only
the request's entries), but that screen posts every checkbox it renders, so one
save rewrites the whole maintenance set — which also explains why the two
seeded-true codes above were *not* flagged there. If the assertion keeps finding
codes flagged after a provision, that screen is where it is coming from.

READ permissions cannot be flagged at all: the same write service throws
`PermissionNotFoundException` for any code that is `READ_*`, ends `_CHECKER`, or
sits in the `special` grouping (`:62-64`). So the three `READ_PERMS` in the
assertion are structurally safe and only the write codes can ever trip it.

The parsing and set arithmetic behind 6b/6e, and behind the customer-deposit
lock (what step 5 grants and revokes, which roles 6b refuses, what 6f counts as
deposit-capable, how the smoke reads its probe, and that no committed cell file
opts in or names a middleware role), live in `provision-lib.sh` and are covered
by `./provision-selftest.sh` (no cell, no network). The selftest also checks the
script's WIRING, which the lib cases cannot see: that the write role is given
the opt-in-filtered grants, that step 5 revokes, that 6e's set and 6b's refusal
come from the lib, and that 6f follows every role and user write. Each of those
checks needs a positive match, so rewording one of those lines fails the
selftest until the check is updated with it. CI runs it on every push; run it
yourself after touching any of the three files or a cell file — a false
negative in the violation check is the difference between a working customer
rail and every deposit parking for an approver who does not exist.

**The script runs under `set -euo pipefail`, so any helper that can legitimately
"find nothing" must be written to succeed anyway.** A `grep … | head -N | …`
returns nonzero both when grep matches nothing and when head closes early and
SIGPIPEs grep into 141; either kills the run *silently*, wherever it happens to
sit. That bit step 6b on the ZW cell: the "did you mean" hint for an unknown
permission code exited the script before it could print the warning it was
building, and 6c–6e — the maker-checker assertion among them — never ran. The
output simply stopped after the first role, with no error.

Read that as the general rule, not one fixed line: **a provisioning step may
fail loudly, never silently, and least of all while reporting someone else's
typo.** If you add a step, check what it does on the empty result. The selftest
covers the two shapes above by running them in a subshell with `-e` ON, so a
regression fails on your laptop rather than half-way through a cell.

### Enabling maker-checker for the BANK's own dual control

The back office WILL want maker-checker on (reversals, journals, write-offs,
product and user changes). Verified against the fork — all four pieces are
needed, and each alone looks like "maker-checker is broken":

1. **The global switch is seeded OFF** (`c_configuration` `maker-checker`,
   `enabled=false` from the first tenant changeset). Enable via the API —
   `PUT /v1/configurations/name/maker-checker` `{"enabled":true}` — which
   evicts the config cache immediately; a direct SQL UPDATE needs a Fineract
   restart to be seen. While it is off, every per-task flag is dead, which is
   why "Configure Maker Checker Tasks" alone changes nothing.
2. **Flag the tasks** (`PUT /v1/permissions` `{"permissions":{"CREATE_JOURNALENTRY":true,…}}`
   or the console's Configure Maker Checker Tasks) — immediate, uncached.
   Never flag the middleware codes above (seven, plus `DEPOSIT_SAVINGSACCOUNT`
   on a box opted in to customer deposits).
3. **The maker must NOT hold `ALL_FUNCTIONS` or `CHECKER_SUPER_USER`** — a
   superuser maker self-checks and posts directly (`AppUser.hasPermissionTo`
   short-circuits on `ALL_FUNCTIONS`), so testing maker-checker as the
   `mifos` admin proves nothing. Test with the real least-privilege roles.
4. **Checkers need the `<CODE>_CHECKER` permission** for each task (seeded
   for most codes) — it both scopes what their Checker Inbox
   (`GET /v1/makercheckers`, pending-only) shows and authorizes
   `POST /v1/makercheckers/{id}?command=approve|reject`. Self-approval is
   refused unless `enable-same-maker-checker` is enabled (seeded off — leave
   it off; it defeats the point).

Five actions have **no seeded `_CHECKER` row** (`UNDOWRITEOFF_LOAN`,
`RECOVERYPAYMENT_LOAN`, `REVERSE_JOURNALENTRY`, `ADJUSTTRANSACTION_SAVINGSACCOUNT`,
`UNDO_WAIVECHARGE`): under maker-checker only a `CHECKER_SUPER_USER` can
approve those until a fork changeset adds the rows — flag them as tasks only
with that understood.

### The logical business date (bites every cell restored from a dump)

Fineract dates writes by its **logical business date**, not the wall clock,
whenever the `enable-business-date` configuration is on. Nothing advances that
date while the stack is down, so a cell restored from an older dump comes up
with a stale one — and then *every* write dated today is rejected with

```
Activation date cannot be in the future.  {"parameterName":"activationDate","args":[{"value":"<today>"}]}
```

which names the date you **sent**, never the stale one it compared against.
The middleware hits this too, not just the smoke: `FineractClient` stamps
`activationDate`/`submittedOnDate`/`transactionDate` from the real clock, so
`POST /register` and every deposit fail the same way.

`provision-cell.sh` now checks this at startup and fails with the fix. For a
savings-only wallet cell, **turn the feature off** — Fineract then uses the
tenant's own date and nothing has to advance it daily:

> [!IMPORTANT]
> **Global-configuration keys are kebab-case: `enable-business-date`, not
> `enable_business_date`.** Migration `0149_update_global_configuration_names`
> renamed every one of them:
> ```sql
> UPDATE c_configuration SET name = REPLACE(REPLACE(LOWER(name), '_', '-'), ' ', '-');
> ```
> A query using the old underscored name matches nothing — and "no row" reads
> exactly like "the feature is off", in SQL and over the API alike. That
> mis-diagnosis cost a full debugging round on the first cell. The Java
> constants are the source of truth (`GlobalConfigurationConstants`).

```sh
cd deploy/fineract
docker compose exec -T fineract-db psql -U fineract -d fineract_default \
  -c "SELECT id, name, enabled FROM c_configuration WHERE name = 'enable-business-date';"
docker compose exec -T fineract-db psql -U fineract -d fineract_default \
  -c "UPDATE c_configuration SET enabled = false WHERE name = 'enable-business-date';"
docker compose restart fineract
```

The restart is **required**, not tidiness: the flag is cached
(`@Cacheable("configByName")` in `GlobalConfigurationRepositoryWrapper`) and
evicted only on the API update path, so a direct SQL write stays invisible
until the process restarts. Safe once the tenant DB is migrated — do not do it
while a first boot is still running migrations.

Note this bypasses Fineract's command-audit trail (no `m_portfolio_command_source`
row). Acceptable on a cell you are standing up; on a live cell, prefer the API
if you can get it to answer.

After the restart, `POST /v1/businessdate` starts refusing with
"business date is not enabled" — that is expected, not a new fault.

Keep it on only if the cell deliberately runs COB batch processing — in which
case something must advance the date daily, or this recurs tomorrow.

While you are there, check the tenant timezone, which the compose file can only
set when it *creates* the tenant row — a restored `fineract_tenants` keeps
whatever the old stack used (the upstream sample ships `Asia/Kolkata`):

```sh
docker compose exec -T fineract-db psql -U fineract -d fineract_tenants \
  -c "SELECT identifier, timezone_id FROM tenants;"
# expect UTC; if not:
docker compose exec -T fineract-db psql -U fineract -d fineract_tenants \
  -c "UPDATE tenants SET timezone_id='UTC' WHERE identifier='default';"
docker compose restart fineract
```

A non-UTC tenant puts every Fineract-side date out of step with the
middleware, which is UTC everywhere by construction.

## 5. Wire and start the middleware

`.env` in the repo root. The `FINERACT_*` values come from what
`provision-cell.sh` printed — including **`FINERACT_PAYMENT_TYPE_ID`**, which
is boot-required: Fineract validates `paymentTypeId` on every savings
transaction, so a cell without it rejects every deposit and withdrawal.

```sh
umask 077
cat > .env <<EOF
SPRING_PROFILES_ACTIVE=uat          # uat keeps Swagger on; prod disables it
INNBUCKS_COUNTRY=ZW
INNBUCKS_CORE_PROVIDER=fineract

POSTGRES_USER=innbucks
POSTGRES_PASSWORD=$(openssl rand -base64 36 | tr -d '\n')

JWT_SIGNING_KEY=$(openssl rand -base64 48 | tr -d '\n')
VERIFICATION_SIGNING_KEY=$(openssl rand -base64 48 | tr -d '\n')
NATIONAL_ID_HMAC_KEY=$(openssl rand -base64 48 | tr -d '\n')
OTP_HMAC_SECRET=$(openssl rand -base64 48 | tr -d '\n')
AUDIT_HMAC_SECRET=$(openssl rand -base64 48 | tr -d '\n')

FINERACT_BASE_URL=https://fineract:8443/fineract-provider/api
FINERACT_TENANT_ID=default
FINERACT_READ_USERNAME=innbucks-mw-read
FINERACT_READ_PASSWORD=<from provisioning>
FINERACT_WRITE_USERNAME=innbucks-mw-write
FINERACT_WRITE_PASSWORD=<from provisioning>
FINERACT_OFFICE_ID=1
FINERACT_SAVINGS_PRODUCT_ID=<from provisioning>
FINERACT_PAYMENT_TYPE_ID=<from provisioning>
FINERACT_CURRENCY=USD

NOTIFY_PROVIDER=innbucks-gateway
NOTIFY_API_URL=<platform team>
NOTIFY_API_KEY=<platform team>
NOTIFY_API_USERNAME=<platform team>
NOTIFY_API_PASSWORD=<platform team>

CORS_ALLOWED_ORIGINS=https://<the FE origin>
TRUSTSTORE_PASSWORD=<from the TLS step>
EOF
```

`NOTIFY_PROVIDER` is a hard switch, not auto-detection: filling in the four
`NOTIFY_API_*` values while leaving `console` selected keeps OTP codes in the
logs and sends nothing. Gateway mode makes all four boot-required.

**Staging only — customer deposits.** `POST /transactions/deposit` is an
unfunded cash-in: any signed-in customer credits their own wallet with any
amount, with no source of funds and no GL trail (the wallet product's
accounting rule is None). It is off unless the cell says otherwise. A staging
cell, where testers have to fund wallets and the smoke below deposits, adds:

```sh
echo "TRANSACTIONS_DEPOSIT_ENABLED=true" >> .env   # STAGING ONLY
```

**Never on a cell that holds real money.** Production leaves it unset, and
funds wallets through a real cash-in channel, such as a teller deposit
recorded in Fineract. On an existing staging cell, add the line **before**
rolling the image that introduced the flag; otherwise deposits stop on that
roll.

**This flag is only the first lock.** The core refuses the middleware's
deposits too unless the box was provisioned with
`MIDDLEWARE_CUSTOMER_DEPOSITS=1` in `deploy/fineract/.env` (section 4,
"Customer deposits at the core"). Staging needs **both**: with the flag on and
the core lock closed, every deposit answers `502 core_banking_unavailable` and
lands in the ledger as `FAILED` / `core_auth_failed`, and the middleware log
names the missing `DEPOSIT_SAVINGSACCOUNT`. On production neither is set, so
once production has been re-provisioned with this script (section 4, "One-time
rollout"), a flag carried over by mistake still cannot mint money: the core
says no. Before that run, production's core still grants the permission and
this flag is the only lock.

### The compose override (truststore, loopback, forwarded headers)

```yaml
# docker-compose.override.yml — gitignored, per-box
services:
  middleware:
    # !override REPLACES the base list. Without the tag Compose MERGES them,
    # and the container tries to bind 0.0.0.0:8090 and 127.0.0.1:8090 at once:
    #   Error starting userland proxy: listen tcp4 0.0.0.0:8090: address already in use
    ports: !override
      - "127.0.0.1:8090:8090"
      - "127.0.0.1:9090:9090"
    volumes:
      - ./deploy/fineract/ssl/innbucks-cell-truststore.p12:/ssl/truststore.p12:ro
    environment:
      # Makes X-Forwarded-Prefix take effect, so springdoc emits URLs under
      # the edge's path prefix instead of the container root.
      SERVER_FORWARD_HEADERS_STRATEGY: framework
      # Without this every customer shares ONE rate-limit bucket keyed on the
      # proxy's address — the /register limiter either blocks everyone or
      # means nothing. Only safe because 8090 is loopback-only above.
      RATE_LIMIT_TRUST_FORWARDED_FOR: "true"
      JAVA_TOOL_OPTIONS: >-
        -XX:MaxRAMPercentage=70.0
        -Djavax.net.ssl.trustStore=/ssl/truststore.p12
        -Djavax.net.ssl.trustStorePassword=${TRUSTSTORE_PASSWORD:?set TRUSTSTORE_PASSWORD in .env}
```

### KYC encryption key (only when switching KYC intake on)

KYC intake (`/me/kyc*`, CLAUDE.md slice 12) is **off** unless `.env` says
`KYC_ENABLED=true`; off, nothing below is needed and the cell boots exactly
as before. On, every typed ID number, typed address and photo is stored as
AES-256-GCM ciphertext in the middleware's Postgres, sealed with keys from a
**key file** — and the key file is boot-required.

**The key never goes in `.env`.** `deploy/backup-cell.sh` copies `.env` into
every backup, next to `middleware-cluster.sql.gz`: a key there would ride
along with the ciphertext it protects (the script now refuses to run if it
finds a `KYC_*KEY*` value in `.env`). The file lives on the host OUTSIDE the
repo and outside the backup root (the script refuses that too), and is
bind-mounted read-only:

```sh
# 1. The uid the middleware runs as inside the image (alpine "app" user).
APP_UID=$(docker run --rm --entrypoint id "ghcr.io/mpofuslim/innbucks-middleware:$IMAGE_TAG" -u)

# 2. The key file, readable by that uid only, in a root-only directory (the
#    Docker daemon mounts it as root; the app reads it as $APP_UID). "current"
#    seals new data; every listed key keeps opening what it sealed.
sudo install -d -m 0700 -o root -g root /etc/innbucks/kyc
umask 077
printf 'current=v1\nv1=%s\n' "$(openssl rand -base64 32)" > /tmp/kyc-keys
sudo install -m 0400 -o "$APP_UID" /tmp/kyc-keys /etc/innbucks/kyc/kyc-keys
shred -u /tmp/kyc-keys
```

Add the mount to the box's `docker-compose.override.yml`, and two lines to
`.env`:

```yaml
services:
  middleware:
    volumes:
      - ./deploy/fineract/ssl/innbucks-cell-truststore.p12:/ssl/truststore.p12:ro
      - /etc/innbucks/kyc/kyc-keys:/run/secrets/innbucks-kyc-keys:ro
```

```sh
KYC_ENABLED=true
KYC_KEYS_FILE=/run/secrets/innbucks-kyc-keys
```

Then `docker compose up -d --no-build --force-recreate middleware` (the file is
bind-mounted as a single file, so a changed file needs a recreate too). A good
boot logs `KYC intake ON: key file /run/secrets/innbucks-kyc-keys holds 1 key(s)
[v1], sealing with v1`; a missing or malformed file stops the boot with a
`KYC key ring:` message that never contains key material.

**Keep a copy of the key file offline, apart from the backups.** Without it,
every KYC row in every backup is unreadable — that is the point, and it also
means losing the only copy loses the KYC evidence.

**Rotation:** add `v2=<openssl rand -base64 32>`, set `current=v2`, recreate.
New data seals with v2; rows sealed with v1 keep opening with v1, so **v1 stays
in the file** until nothing carries its prefix. Count what each key still
seals:

```sql
SELECT split_part(national_id_ciphertext, ':', 1) AS key_id, count(*) FROM kyc_round GROUP BY 1;
SELECT convert_from(substring(content_ciphertext FROM 1 FOR position('\x3a'::bytea IN content_ciphertext) - 1), 'UTF8')
       AS key_id, count(*) FROM kyc_file GROUP BY 1;
```

(There is no re-seal job yet; retiring a key means re-sealing its rows first —
a follow-up, not a manual SQL edit.)

**Before real customers' KYC is accepted — go-live gates, not code:** the
box's EBS volume encrypted (Docker's volumes live on it); backups encrypted at
creation and pruned on compliance's retention schedule (they are plain gzip
today); the key file's offline copy made. Deleted KYC rows survive as dead
tuples until VACUUM and in every backup taken before, until those age out.

**Smoke-test one upload in the released image before switching KYC on.**
The photo pipeline (ImageIO's JPEG codec in `java.desktop`) is tested on the
build JDK, never inside the `eclipse-temurin:21-jre-alpine` runtime image. On
staging with `KYC_ENABLED=true`, open a request from a test account and upload
a photo SHAPED THE WAY THE APP SENDS ONE — a baseline (not progressive) JPEG
under 2 MiB and 16 MP, e.g. a phone photo re-saved at about 1600 px on its
long side. A camera original is the wrong test file: it is often over 2 MiB
(a 413), over 16 MP (`too_many_pixels`), or HEIC on an iPhone (`not_jpeg`),
and each of those is the intake doing its job. Send the raw bytes —
`--data-binary`, never `-d`, which strips line breaks and corrupts the file:

```sh
curl -sS -X POST "https://<host>/middleware/me/kyc/submissions/$ID/files/id_front" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: image/jpeg' --data-binary @id.jpg
```

A `200` with `width`/`height` proves the decoder, scaler and encoder run
there. On a refusal, read its `reason` before blaming the image:
`too_many_pixels`, `too_small`, `not_jpeg` and any 413 are about the FILE.
Only a `500`, or `corrupt` / `unsupported_encoding` for a file that a
middleware run from source (dev profile, build JDK) accepts, points at
something the runtime image is missing.

Then start it. **Pull a published, scanned image — do not build on the box.**
The Release workflow (`.github/workflows/release.yml`) gates on the test
suite, builds, Trivy-scans CRITICAL/HIGH, pushes to GHCR and attests SLSA
provenance. Every merge to `main` publishes `:latest` and
`:sha-<commit>`; a `v*` tag publishes that too.

```sh
# Log in once per box (classic PAT, read:packages scope is enough to pull).
echo "$GHCR_TOKEN" | docker login ghcr.io -u mpofuslim --password-stdin

# Pin the version this cell runs. :latest is mutable — fine for staging,
# never for a cell you need to reason about after the fact.
#
# The tag is the FULL 40-character commit SHA (the workflow uses
# `type=sha,format=long`). A 7-character short SHA is not a tag that exists
# and fails with "manifest unknown" — copy it from `git rev-parse origin/main`,
# not from the abbreviated log.
sed -i '/^IMAGE_TAG=/d' .env && echo "IMAGE_TAG=sha-$(git rev-parse origin/main)" >> .env

# Plain `docker pull`, not `docker compose pull`: the middleware service still
# carries a `build:` section (for the local-build fallback below), and compose
# treats buildable services inconsistently across versions.
docker pull "ghcr.io/mpofuslim/innbucks-middleware:sha-$(git rev-parse origin/main)"

# --force-recreate is not optional: the compose override bind-mounts the
# truststore as a SINGLE FILE, which binds the inode. A plain restart keeps
# the old container (and the old image) alive.
docker compose up -d --no-build --force-recreate middleware
docker compose logs -f middleware
```

Verify what you're about to run was built by this repo, not handed to you:

```sh
gh attestation verify oci://ghcr.io/mpofuslim/innbucks-middleware@<digest> \
  --repo MpofuSlim/InnBucksMiddleware2.0
```

This finds nothing for an image built while the repository is private: GitHub
does not store these attestations for a private repository owned by a user
account, so the Release workflow skips the step. Such an image still carries
the provenance and SBOM that buildx attached at push
(`docker buildx imagetools inspect <image>@<digest> --format '{{ json .Provenance }}'`),
and the check that it is the build you mean is the `sha-<commit>` tag itself,
which the workflow only pushes from that commit after the tests and the scan.

Rolling back is then re-pinning `IMAGE_TAG` to the previous `sha-` tag and
`docker compose up -d` — no rebuild, and the exact bytes that were running
before.

Building locally is the fallback when you need an unmerged change on the box.
If the box's buildx predates 0.17 (`compose build requires buildx 0.17.0 or
later`), use the legacy builder — the Dockerfile has no BuildKit-only
features, so the image is identical:

```sh
DOCKER_BUILDKIT=0 docker build -t ghcr.io/mpofuslim/innbucks-middleware:dev .
docker compose up -d
```

A locally built image is unscanned and unattested. Treat it as a debugging
tool, not a deploy.

Three lines confirm a good boot: `Started MiddlewareApplication`,
`ProductionSecretsGuard: all 5 guarded secrets pass`, and
`SmsSender: InnBucks notification gateway at <url>` (not the console stub).

A fourth says which posture the deposit switch is in. Production must show
`Customer deposits: OFF`. Staging shows the `CUSTOMER DEPOSITS ARE ON` WARN
banner on every boot. That is expected there, and a page anywhere else.

### The edge

The middleware must not be published directly — plain 8090 puts customer PINs
and JWTs in clear, and a directly reachable origin lets anyone forge
`X-Forwarded-For` past the rate limiter. Terminate TLS at nginx and proxy to
loopback. Serving under a path prefix (`/middleware`) needs the prefix header,
or Swagger loads but every "Try it out" 404s:

```nginx
location = /middleware { return 301 /middleware/; }

# Internal-only surface — the Fineract core-event webhook lives under
# /internal/** and must be reachable ONLY over the private cell network
# (Fineract calls http://innbucks-middleware:8090 directly). This deny is
# layer 3 of the three-files-must-agree pattern: the controller's shared
# token and SecurityConfig's permitAll are the other two. nginx picks the
# LONGEST matching prefix, so this wins over /middleware/ below regardless
# of order.
location /middleware/internal/ { return 404; }

location /middleware/ {
    proxy_pass http://127.0.0.1:8090/;   # trailing slash strips the prefix
    proxy_http_version 1.1;
    proxy_set_header Host               $host;
    proxy_set_header X-Forwarded-For    $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto  https;
    proxy_set_header X-Forwarded-Prefix /middleware;
    proxy_read_timeout 60s;
}
```

**KYC photo uploads need their own location** (only when KYC is on). nginx's
default `client_max_body_size` is 1 MB, below the middleware's own 2 MiB cap
(`KYC_IMAGE_MAX_BYTES`), and nginx's 413 is an HTML page with no `errorCode`.
Set the limit just ABOVE the middleware's, so an oversize photo normally gets
the app's JSON `413 kyc_file_too_large`, and keep the body in memory — past
`client_body_buffer_size` nginx spools a request body to a temp file, i.e. a
plaintext copy of the photo on disk:

```nginx
# Longest prefix wins over /middleware/ below. proxy_set_header lines are NOT
# inherited by a location that sets its own, so they are repeated here.
location /middleware/me/kyc/ {
    client_max_body_size    2200k;   # just above KYC_IMAGE_MAX_BYTES (2 MiB)
    client_body_buffer_size 2200k;   # never spool a photo to disk
    proxy_pass http://127.0.0.1:8090/me/kyc/;
    proxy_http_version 1.1;
    proxy_set_header Host               $host;
    proxy_set_header X-Forwarded-For    $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto  https;
    proxy_set_header X-Forwarded-Prefix /middleware;
    proxy_read_timeout 60s;
}
```

Keep nginx's default `proxy_request_buffering on` for this location: nginx
then receives the WHOLE body before it opens the upstream request, so a slow
phone on a bad network never holds one of the middleware's few upload places
(`KYC_IMAGE_MAX_CONCURRENT_UPLOADS`, default 4 — a full house is an immediate
`503 kyc_upload_busy` with `Retry-After`) while it trickles bytes in.

Raise both together with `KYC_IMAGE_MAX_BYTES`, never alone. Clients must treat
ANY 413 as "too large", whatever its body — a body far over the limit is
answered by nginx (or Cloudflare) before the app sees it. Uploads should use
`POST`: the Cloudflare WAF in front of the InnBucks domains refused `PUT` with a
multipart body (measured on the ticketing platform), and a raw-JPEG `PUT`
through this edge has not been measured.

Placement inside the `server` block does not matter — nginx picks the longest
matching prefix. Behind Cloudflare, restrict 443 at the firewall to
[Cloudflare's ranges](https://www.cloudflare.com/ips/); otherwise the origin
is reachable directly and the forwarded IP is attacker-controlled. Never use
Cloudflare's "Flexible" mode — it leaves the edge-to-origin hop in plaintext.

**Do not proxy Fineract itself to the public internet.** 8443 is loopback-only
by design; an nginx `location` that forwards to it undoes the whole
containment story and puts the core banking API online. Admin access is the
SSH tunnel.

Verify the prefix landed before handing the URL over — this is the check that
catches a half-working edge:

```sh
curl -s https://<host>/middleware/v3/api-docs | jq '.servers'
# must show https://<host>/middleware — a bare "/" means the prefix header
# is not reaching the app and every FE call will 404
```

### End-to-end smoke, through the middleware

1. `POST /register` (Idempotency-Key header) → 201 with the wallet id.
2. `/auth/otp/request` → real SMS on the gateway provider. Codes only appear
   in the logs on the `console` stub, which a deployment profile flags with a
   page-worthy ERROR at boot.
3. `/auth/otp/verify` → `POST /auth/pin/set` → `POST /auth/login` → Bearer token.
4. `GET /me/accounts` → the wallet with balance 0.
5. Fund the wallet, then `POST /transactions/transfer` — watch
   `ledger_transaction` land COMPLETED and, for anything parked,
   `innbucks.ledger.parked_overdue` stay at zero. How you fund it depends on
   the cell:
   - **Staging** (`TRANSACTIONS_DEPOSIT_ENABLED=true` here, and provisioned
     with `MIDDLEWARE_CUSTOMER_DEPOSITS=1`, section 4):
     `POST /transactions/deposit`. The endpoint credits money from nothing,
     which is exactly why only staging has it on. A `502
     core_banking_unavailable` here means the second half is missing: the
     cell was provisioned without the opt-in.
   - **Production** (both unset): `POST /transactions/deposit` must answer
     **403 `deposit_disabled`**, and that refusal is itself the check: it
     proves the go-live posture of the middleware, as `provision-cell.sh`
     step 6f's `LOCKED` (and its smoke's refused zero-amount probe) proves the
     core's. Fund the wallet with a teller deposit in Fineract instead. With
     `FINERACT_CORE_EVENTS_TOKEN` provisioned, that also exercises the
     core-event alert (the customer gets the SMS).

Tell the FE team three things or they will lose a day each: **amounts cross
the API in MINOR units** (cents), **every state-changing call needs an
`Idempotency-Key`** (and reusing one replays the original response, including
a failure), and a fresh customer sits in `pending_verification` until the PIN
is set — login before that is supposed to fail.

## 6. Upgrade / rollback

- **Upgrade**: tag a new commit `innbucks-cell-2`, let the Release workflow
  go green, set `FINERACT_IMAGE_TAG=innbucks-cell-2`, `docker compose up -d`.
  Read the fork's migration notes between the two commits first — Fineract
  runs schema migrations forward automatically; there is no down-migration.
- **Rollback (image only)**: set `FINERACT_IMAGE_TAG` back to the previous
  `sha-<commit>` tag and `docker compose up -d` — safe ONLY if the newer
  version didn't migrate the schema past the old one; otherwise restore the
  Postgres volume from backup. Which is the reminder to
  **back up `innbucks-fineract-pgdata` before every upgrade.**

### Two copies: a deploy with no gap, or a second host

Both halves of the cell can run as two copies. Nothing in the code needs
changing; what changes is the compose file and nginx.

**The middleware.** Every scheduled job takes a lock in `job_lock`, and the
rate limits and spray detection live in the database
(`CLUSTER_SHARED_STATE=postgres`, the default). Do not run two copies with
`memory`: every limit doubles and a spray block holds on one copy only.

1. Add a second service in the box's `docker-compose.override.yml`: the same
   image, env and networks as `middleware`, `container_name:
   innbucks-middleware-b`, and its ports on loopback only, 8091 for the API
   and 9091 for management. Set `CLUSTER_NODE_NAME` on each copy (a and b),
   so `job_lock.locked_by` says which copy ran a job.
2. Point nginx at both, in place of the single `proxy_pass`:
   ```nginx
   upstream innbucks_middleware {
       server 127.0.0.1:8090 max_fails=1 fail_timeout=10s;
       server 127.0.0.1:8091 max_fails=1 fail_timeout=10s;
   }
   # in location /middleware/:
   proxy_pass http://innbucks_middleware/;
   proxy_next_upstream error timeout http_502 http_503;
   proxy_next_upstream_tries 2;
   ```
   `proxy_next_upstream` retries only a request the copy never answered,
   which is safe for payments: every movement carries its `Idempotency-Key`.
   Never add `non_idempotent` to it.
3. Deploy one copy at a time: recreate `middleware`, wait until
   `/actuator/health` on 9090 says UP, then recreate `middleware-b`.
4. Fineract's core-event web hook still names one container
   (`innbucks-middleware`). While that copy is down, hook deliveries fail and
   Fineract's retry job (phase 14) sends them again when it is back.

**Fineract.** A second instance (`fineract-b`) uses the same image and
database, with `FINERACT_NODE_ID=2` and `FINERACT_MODE_BATCH_MANAGER_ENABLED=false`
so it runs no scheduled jobs. Every job row is node 1's (`job.node_id`)
except the dirty-jobs sweep (`JOB_EXEC`, node 0), which re-runs only its own
node's failed jobs. Its caches expire within a minute (a staff member's two-factor
token within 30 seconds), so a change made through one instance reaches the
other within that. The middleware reaches Fineract by one base URL, so
balancing the two needs an upstream in front of them, like the middleware's
above.

## Security invariants for this stack

- No public 8443, ever — loopback publish + the shared docker network only.
- Every credential in `.env`, rotated from defaults; the tenant-store master
  password encrypts tenant creds at rest.
- The middleware rides two least-privilege AppUsers; the admin account is
  break-glass only. Neither AppUser ever has `isLoginRetriesEnabled` on: with
  Fineract's login lockout switched on globally, wrong passwords sent with
  their usernames would lock the middleware out of the core. Nor does either
  password ever expire. `provision-cell.sh` step 6a2 asserts both on every run,
  for the two AppUsers and the admin, before it switches any password setting
  on (section 4, "Staff password policy").
- The write AppUser holds `DEPOSIT_SAVINGSACCOUNT` only on a box provisioned
  with `MIDDLEWARE_CUSTOMER_DEPOSITS=1` (staging). Production never sets it,
  and `provision-cell.sh` step 6f must print `LOCKED` there. A cell provisioned
  before that lock existed keeps the permission until the script runs on it
  again (section 4, "One-time rollout").
- Fineract's CORS never allows credentials, and once imari has its own host,
  allows only its origin (section 3, "Browser access (CORS)").
- The image is pinned + scanned + attested; upgrades are deliberate tags.
