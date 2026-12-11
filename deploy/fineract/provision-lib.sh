#!/usr/bin/env bash
# Pure helpers for provision-cell.sh — no network, no state, no side effects,
# so provision-selftest.sh can cover them without a cell.
#
# Only the parsing, the set arithmetic and the sets themselves (the middleware's
# permission codes and role names) live here. Anything that talks to Fineract
# stays in provision-cell.sh, where it is obvious that it does.

# ─── The middleware's own roles and permission codes (steps 5, 6b, 6e, 6f) ───
#
# The two AppUsers the middleware rides, and their roles, which share the name.
# These roles belong to this script: their codes are READ_PERMS / WRITE_PERMS
# below, never a cell file (step 6b refuses a BANK_ROLE_GRANTS entry naming
# either; see is_middleware_role).
MW_READ_ROLE=innbucks-mw-read
MW_WRITE_ROLE=innbucks-mw-write

# Every code is checked against the running build before the roles are written
# (step 5). Notes on the two non-obvious ones:
#   * There is NO READ_SAVINGSACCOUNTTRANSACTION permission — the transaction
#     endpoints validate READ against the SAVINGSACCOUNT resource, so
#     READ_SAVINGSACCOUNT already covers the reconciliation read-back.
#   * ACTIVATE_CLIENT is required because the adapter creates clients with
#     active:true, and Fineract's createClient runs the activate command
#     inline (ClientWritePlatformServiceJpaRepositoryImpl ->
#     validateRollbackCommand(activateClient) -> validateHasPermissionTo).
#
# WRITE_PERMS is everything the adapter CAN issue. What the write role is
# actually GRANTED is mw_write_grants below: DEPOSIT_SAVINGSACCOUNT only on a
# box that opts in to customer deposits. Transfers do not need it: an account
# transfer is checked against CREATE_ACCOUNTTRANSFER alone, and its two legs
# run through SavingsAccountDomainService with no further permission check.
READ_PERMS=(READ_CLIENT READ_SAVINGSACCOUNT READ_ACCOUNTTRANSFER)
WRITE_PERMS=(CREATE_CLIENT ACTIVATE_CLIENT CREATE_SAVINGSACCOUNT APPROVE_SAVINGSACCOUNT
             ACTIVATE_SAVINGSACCOUNT DEPOSIT_SAVINGSACCOUNT WITHDRAWAL_SAVINGSACCOUNT
             CREATE_ACCOUNTTRANSFER)

# SERVICE_PERMS — codes BOTH roles hold because the two AppUsers are service
# accounts, not people. Granted through mw_read_grants / mw_write_grants.
#   * BYPASS_TWOFACTOR. With staff two-factor sign-in switched on
#     (FINERACT_SECURITY_2FA_ENABLED=true), Fineract's TwoFactorAuthenticationFilter
#     withholds the TWOFACTOR_AUTHENTICATED authority from every call by a user
#     without this code that carries no two-factor token, and every API path
#     requires that authority. Nobody can type a code for a service account, so
#     without it the switch would stop every registration, payment and read the
#     middleware makes, at once. It is a 'special' permission: it grants nothing
#     but skipping the code, and Fineract never lets it be maker-checkered.
#     These accounts' passwords are generated (~122 bits) and live only in the
#     middleware's .env, which is what stands in for the second factor.
SERVICE_PERMS=(BYPASS_TWOFACTOR)

# is_middleware_role NAME — succeeds when NAME is one of the middleware's own
# roles (whitespace-trimmed, case-insensitive), fails otherwise.
#
# Step 6b grants codes to roles a cell file names, and a cell file is shared by
# every box of its market. Let it name innbucks-mw-write and the committed file
# can hand production's middleware DEPOSIT_SAVINGSACCOUNT (or ALL_FUNCTIONS),
# reopening the customer-deposit lock that the per-box opt-in exists to keep
# shut, and widen the least-privilege set the code defines. So 6b refuses such
# an entry outright and the run fails. Case-insensitive on purpose: refusing a
# near-identical name costs nothing, and admitting one could cost the lock.
# A predicate: call it as a condition (if, &&), never bare under set -e.
is_middleware_role() {
  local name="${1-}" r
  name="${name#"${name%%[![:space:]]*}"}"; name="${name%"${name##*[![:space:]]}"}"
  [[ -n "$name" ]] || return 1
  for r in "$MW_READ_ROLE" "$MW_WRITE_ROLE"; do
    [[ "${name,,}" == "${r,,}" ]] && return 0
  done
  return 1
}

# split_list SEP STRING — one item per line, whitespace-trimmed, blanks dropped.
# Used for the '|'- and ','-separated policy lists in a cell file, where a
# trailing separator or a space after a comma is an ordinary typo rather than
# something an operator should have to think about.
split_list() {
  local sep="$1" str="${2:-}" item
  [[ -n "$str" ]] || return 0
  while IFS= read -r item; do
    item="${item#"${item%%[![:space:]]*}"}"   # ltrim
    item="${item%"${item##*[![:space:]]}"}"   # rtrim
    [[ -n "$item" ]] && printf '%s\n' "$item"
  done < <(tr "$sep" '\n' <<<"$str")
  return 0
}

# parse_role_grants STRING — "Role A=X,Y;Role B=Z" -> "Role A<TAB>X,Y" per line.
# A malformed entry (no '=') is dropped and reported on stderr rather than
# silently swallowed: a role that never gets its codes authenticates fine and is
# refused everywhere, which is painful to diagnose from the far end.
#
# Role names may contain spaces ("Test Risk Manager"); codes may not, so the
# split is on the FIRST '=' only.
parse_role_grants() {
  local str="${1:-}" entry role codes
  [[ -n "$str" ]] || return 0
  while IFS= read -r entry; do
    [[ -n "$entry" ]] || continue
    if [[ "$entry" != *=* ]]; then
      printf 'malformed role grant (expected Role=CODE,CODE): %s\n' "$entry" >&2
      continue
    fi
    role="${entry%%=*}"; codes="${entry#*=}"
    role="${role#"${role%%[![:space:]]*}"}"; role="${role%"${role##*[![:space:]]}"}"
    [[ -n "$role" && -n "$codes" ]] || {
      printf 'role grant with empty role or codes: %s\n' "$entry" >&2
      continue
    }
    printf '%s\t%s\n' "$role" "$codes"
  done < <(split_list ';' "$str")
  return 0
}

# mc_violations FLAGGED_LIST PROTECTED... — prints each PROTECTED code that
# appears in FLAGGED_LIST (a newline-separated set), one per line.
#
# THE safety-critical function in this kit. It answers "is any permission the
# middleware issues currently maker-checkerable", and a false negative here is
# the difference between a working customer rail and every deposit parking for
# a human approver who does not exist.
#
# grep -x -F, never a substring match: DEPOSIT_SAVINGSACCOUNT must not be
# considered flagged merely because DEPOSIT_SAVINGSACCOUNT_CHECKER is.
mc_violations() {
  local flagged="${1:-}"; shift || true
  local code
  [[ -n "$flagged" ]] || return 0
  for code in "$@"; do
    [[ -n "$code" ]] || continue
    if grep -qxF -- "$code" <<<"$flagged"; then printf '%s\n' "$code"; fi
  done
  return 0
}

# suggest_codes CODE ALL_CODES — up to 5 codes resembling CODE, space-joined,
# for the "did you mean" half of an unknown-permission warning. Empty when
# nothing resembles it.
#
# ALWAYS SUCCEEDS, and that is the entire point. Its caller runs under
# 'set -euo pipefail' while reporting a typo, so a naive
#     near=$(grep -i "$frag" <<<"$all" | head -5 | paste -sd' ' -)
# kills the whole provision run SILENTLY in two ordinary cases: grep matching
# nothing (exit 1), and head closing early so grep dies of SIGPIPE (141) — the
# same trap gen_password documents. Either one exits BEFORE the warning it was
# computing, and takes steps 6c-6e with it, including the maker-checker
# assertion. A missing hint is cosmetic; a skipped assertion is not.
#
# Hence: grep neutralised with '|| true', 'awk NR<=5' instead of head (it drains
# the stream rather than closing it), and an unconditional 'return 0'.
#
# -F, not a regex: a permission-code fragment is literal text.
suggest_codes() {
  local code="${1:-}" all="${2:-}" needle out
  needle="${code#*_}"                      # drop the ACTION_, keep the entity
  [[ -n "$needle" && -n "$all" ]] || return 0
  out=$({ grep -iF -- "$needle" <<<"$all" || true; } | awk 'NR<=5' | paste -sd' ' -) || true
  printf '%s' "$out"
  return 0
}

# suggest_roles NAME ALL_NAMES — up to 5 existing role names resembling NAME,
# '|'-joined (role names contain spaces and '/', so a comma would be ambiguous).
#
# Same always-succeeds contract as suggest_codes, for the same reason — see the
# note there. This one matters more in practice: role names are typed by a human
# into a cell file and are the thing most likely to be wrong, so the hint IS the
# fix. On the ZW cell, 'Test Internal Auditor' should have pointed straight at
# 'TEST Internal Audit'.
#
# It RANKS by how many of the name's words a role contains, and that is the
# whole design. A plain "contains any word" filter is useless on a real cell:
# every role there is prefixed "TEST", so every role matches and the hint lists
# all of them. Scoring puts the intended role FIRST — 'Test Internal Auditor'
# scores 2 against 'TEST Internal Audit' and 1 against everything else.
#
# Words shorter than 4 characters are ignored (they match noise), comparison is
# case-insensitive, and ties break alphabetically so the output is deterministic
# and testable. Capped at 3: this is a nudge toward the right name, not a
# directory listing. awk receives the name as a VARIABLE, so no glob or regex
# metacharacter in it can be interpreted.
suggest_roles() {
  local name="${1:-}" all="${2:-}" out
  [[ -n "$name" && -n "$all" ]] || return 0
  out=$(awk -v name="$name" '
      BEGIN { n = split(tolower(name), w, /[^[:alnum:]]+/) }
      {
        role = tolower($0); score = 0
        for (i = 1; i <= n; i++)
          if (length(w[i]) >= 4 && index(role, w[i]) > 0) score++
        if (score > 0) printf "%d\t%s\n", score, $0
      }' <<<"$all" \
    | sort -t"$(printf '\t')" -k1,1nr -k2,2 \
    | awk 'NR<=3' | cut -f2- | paste -sd'|' -) || true
  printf '%s' "$out"
  return 0
}

# checker_gaps TASKS GRANTS — prints each maker-checker task for which no role
# in GRANTS holds the matching '<TASK>_CHECKER'.
#
# Flagging a task and granting its checker are two halves of ONE decision, and
# splitting them across two settings in the same file makes it easy to do one
# and not the other. The ZW cell shipped exactly that: eight tasks flagged, one
# checker granted. Nothing fails — commands park correctly into an inbox no
# non-superuser can act on, which reads to an operator as "maker-checker is
# broken", the same symptom the UAT already reported for a different reason.
#
# Reported as a gap rather than an error: a bank may deliberately route some
# approvals through a CHECKER_SUPER_USER, and five actions have no seeded
# _CHECKER row at all, so this cannot be a hard refusal.
checker_gaps() {
  local tasks="${1:-}" grants="${2:-}" task granted
  [[ -n "$tasks" ]] || return 0
  granted=$({ parse_role_grants "$grants" 2>/dev/null | cut -f2- | tr ',' '\n' || true; } \
            | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  while IFS= read -r task; do
    [[ -n "$task" ]] || continue
    grep -qxF -- "${task}_CHECKER" <<<"$granted" || printf '%s\n' "$task"
  done < <(split_list ',' "$tasks")
  return 0
}

# ─── Customer deposits: the core-side lock (steps 5, 6f and 7) ───────────────
#
# POST /transactions/deposit is an UNFUNDED cash-in: any signed-in customer
# credits their own wallet from nothing. The middleware refuses it unless its
# TRANSACTIONS_DEPOSIT_ENABLED is on, but that flag lives in a gitignored .env,
# where one line carried over from staging would reopen money creation with no
# review and no record. This is the SECOND, independent lock: the middleware's
# write AppUser is not granted the one Fineract permission a deposit needs
# unless the box opts in at provision time, so the core refuses the command
# even when the flag is wrong.
#
# The opt-in is PER BOX (MIDDLEWARE_CUSTOMER_DEPOSITS=1 in that box's gitignored
# deploy/fineract/.env), never in a committed cell file: one cell file serves
# every box of a market (staging and production both source cell.zw.env), so a
# committed switch would be on for both or off for both.
CUSTOMER_DEPOSIT_PERMISSION=DEPOSIT_SAVINGSACCOUNT

# parse_deposit_opt_in VALUE — prints 1 (opted in) or 0 (off).
#
# Unset or empty is 0: production is safe with no action. Only the literal 1
# opts in. Any other spelling (true, yes, on, ' 1') RETURNS 1 and prints
# nothing, and the caller must stop: guessing is wrong in both directions.
# Read as off, a staging box that wrote "true" silently loses deposits; read as
# on, a typo anywhere reopens money creation.
parse_deposit_opt_in() {
  case "${1-}" in
    ''|0) printf '0' ;;
    1)    printf '1' ;;
    *)    return 1 ;;
  esac
}

# write_role_grants OPT_IN CODE... — the codes to GRANT the middleware's write
# role: CODE... in order, minus the customer-deposit permission unless OPT_IN is
# exactly 1 (anything else is treated as off, failing closed).
#
# Step 6e protects exactly these codes (plus the read role's), so the deposit
# permission is shielded from maker-checker only on a box that grants it. Where
# the middleware cannot deposit, the bank is free to dual-control teller
# deposits, and 6e will not unflag them.
write_role_grants() {
  local opt_in="${1:-0}" code; shift || true
  for code in "$@"; do
    [[ -n "$code" ]] || continue
    [[ "$opt_in" != 1 && "$code" == "$CUSTOMER_DEPOSIT_PERMISSION" ]] && continue
    printf '%s\n' "$code"
  done
  return 0
}

# mw_read_grants — what step 5 GRANTS the middleware's read role: READ_PERMS,
# then SERVICE_PERMS.
mw_read_grants() {
  printf '%s\n' "${READ_PERMS[@]}" "${SERVICE_PERMS[@]}"
}

# mw_write_grants OPT_IN — what step 5 GRANTS the middleware's write role:
# WRITE_PERMS through write_role_grants, then SERVICE_PERMS. provision-cell.sh
# takes both lists from here and nowhere else, so the selftest covers what the
# script actually grants, not a copy of it.
mw_write_grants() {
  write_role_grants "${1:-0}" "${WRITE_PERMS[@]}" "${SERVICE_PERMS[@]}"
}

# mw_protected_codes OPT_IN — what step 6e keeps off the maker-checker task
# list: the read role's codes, then the write role's GRANTS. Derived, never a
# copied list, so a code added to READ_PERMS / WRITE_PERMS is protected with no
# other change, and DEPOSIT_SAVINGSACCOUNT is protected exactly where the
# middleware can issue it.
mw_protected_codes() {
  printf '%s\n' "${READ_PERMS[@]}"
  mw_write_grants "${1:-0}"
}

# write_role_revokes OPT_IN — the codes to actively REMOVE from the write role:
# the deposit permission unless OPT_IN is exactly 1, else nothing.
#
# Withholding a grant is not enough on its own. A cell provisioned before this
# lock already has the permission on the role, and PUT /roles/{id}/permissions
# MERGES, so only an explicit false takes it away (Role.updatePermission ->
# removePermission). This is the one code the script revokes; every other grant
# stays additive.
write_role_revokes() {
  [[ "${1:-0}" == 1 ]] || printf '%s\n' "$CUSTOMER_DEPOSIT_PERMISSION"
  return 0
}

# deposit_capable_codes HELD — prints each code in HELD (newline-separated; the
# union of every role the write AppUser holds) that lets its holder post a
# savings deposit: the deposit permission itself, or ALL_FUNCTIONS, which
# AppUser.hasPermissionTo honours ahead of every specific code. Empty means the
# core refuses the AppUser's deposits.
#
# Exact match, never substring: DEPOSIT_SAVINGSACCOUNT_CHECKER grants no deposit.
# Case-insensitive, because Fineract compares codes that way
# (Permission.hasCode -> equalsIgnoreCase).
deposit_capable_codes() {
  local held="${1:-}" code
  [[ -n "$held" ]] || return 0
  for code in "$CUSTOMER_DEPOSIT_PERMISSION" ALL_FUNCTIONS; do
    if grep -qixF -- "$code" <<<"$held"; then printf '%s\n' "$code"; fi
  done
  return 0
}

# classify_deposit_probe STATUS BODY — reads the answer to the smoke step's
# zero-amount deposit, sent with the write AppUser's credentials on a box that
# has NOT opted in. Prints one word:
#
#   refused   403 carrying error.msg.not.authorized: Fineract's permission check
#             refused the command (AppUser.validateHasPermissionTo, run in
#             logCommandSource before the command executes). The lock holds.
#   allowed   the permission check PASSED: a 400 (amount 0 fails positiveAmount),
#             a 403 domain veto with another code, or a 2xx. The lock is NOT in
#             place. Nothing moved: an amount of 0 cannot pass validation.
#   unproven  anything that says nothing about the permission (connection
#             failure, 401, 404, 5xx).
classify_deposit_probe() {
  local status="${1:-000}" body="${2:-}"
  case "$status" in
    403) if grep -qF -- 'error.msg.not.authorized' <<<"$body"; then printf 'refused'; else printf 'allowed'; fi ;;
    2??|400) printf 'allowed' ;;
    *) printf 'unproven' ;;
  esac
  return 0
}

# committed_deposit_opt_ins FILE... — prints each FILE that ASSIGNS
# MIDDLEWARE_CUSTOMER_DEPOSITS (a comment mentioning it does not count).
#
# A committed cell file is shared by every box of its market, so an opt-in
# there opts PRODUCTION in on its next provision. provision-cell.sh refuses to
# run while any committed cell file carries one.
committed_deposit_opt_ins() {
  local f
  for f in "$@"; do
    [[ -f "$f" ]] || continue
    if grep -qE '^[[:space:]]*(export[[:space:]]+)?MIDDLEWARE_CUSTOMER_DEPOSITS[[:space:]]*=' "$f"; then
      printf '%s\n' "$f"
    fi
  done
  return 0
}

# json_flag_map BOOL CODE... — {"permissions":{"CODE":BOOL,...}}, the body shape
# PUT /v1/permissions takes for both flagging and unflagging, and the shape
# PUT /v1/roles/{id}/permissions takes for granting (true) and revoking (false).
json_flag_map() {
  local val="$1"; shift
  printf '%s\n' "$@" | jq -R . | jq -s --argjson v "$val" 'map({(.): $v}) | add | {permissions: .}'
}

# Fineract's own seed data (tenant/parts/0002_initial_data.xml) creates these
# accounts on EVERY new tenant. interopUser (id 3) sits in the 'Super user'
# role, i.e. ALL_FUNCTIONS, under a seeded password nobody here manages.
# Nothing InnBucks runs uses it: the middleware rides its own two users, and
# Fineract's interoperation module is not in use. So step 6a removes it on
# every run. 'system' (id 2) is deliberately NOT listed: it holds no role, and
# Fineract runs scheduled jobs as it.
SEEDED_DEMO_USERS=(interopUser)

# seeded_demo_user_ids USERS_JSON — the ids of the seeded demo accounts still in
# a GET /v1/users listing, one per line, matched by exact username. Prints
# nothing when none is present, and still succeeds: under the script's set -e a
# no-match (or an unreadable listing) must never end the run here.
seeded_demo_user_ids() {
  local names
  names=$(printf '%s\n' "${SEEDED_DEMO_USERS[@]}" | jq -R . | jq -s .)
  jq -r --argjson names "$names" \
    '.[]? | select((.username? // "") as $u | any($names[]; . == $u)) | .id' \
    <<<"${1-}" 2>/dev/null || true
}

# ─── Staff password policy (step 6a2) ────────────────────────────────────────
#
# Fineract can lock an account after repeated wrong passwords, expire passwords
# and refuse the reuse of recent ones. All three are OFF on a new tenant, and a
# cell file switches them on (the three keys in staff_policy_settings).
#
# Two of them can take the middleware down with them, which is why part of the
# step is code and not policy:
#   * LOCKOUT is counted per account and needs no sign-in to trigger: anyone who
#     can reach Fineract and knows a username locks that account by sending
#     wrong passwords. On innbucks-mw-read / -write that stops every payment; on
#     the provisioning admin it leaves nobody able to unlock anyone.
#   * EXPIRY refuses every API call of an account whose password is older than
#     the limit, until a person changes it. A service account has no person.
# So the script's own three accounts (script_accounts) are exempted from both
# on EVERY run, before any setting is switched on, whatever the cell file says.

# staff_policy_settings — the settings a cell file may switch on, one per line:
#   CELL_VARIABLE <TAB> fineract configuration <TAB> min <TAB> max <TAB> meaning
# The bounds refuse a typo (900 attempts, a 1-day password), not a policy: PCI
# DSS allows at most 10 attempts, and fewer than 3 locks people out on a slip.
staff_policy_settings() {
  printf '%s\t%s\t%s\t%s\t%s\n' \
    STAFF_LOGIN_MAX_ATTEMPTS     max-login-retry-attempts           3  10  'wrong passwords before an account locks' \
    STAFF_PASSWORD_MAX_AGE_DAYS  force-password-reset-days          30 365 'days before a password must be changed' \
    STAFF_PASSWORD_HISTORY_COUNT password-reuse-check-history-count 1  24  'previous passwords that cannot be reused'
}

# parse_policy_number VALUE MIN MAX — prints 0 (unset, empty or 0: the script
# leaves the setting as the console has it) or VALUE when it is a whole number
# from MIN to MAX. Anything else RETURNS 1 and prints nothing, and the caller
# must refuse it: '5 ', '05', 'five' and 900 are typos, and guessing either way
# is wrong. Read as unset, a control the bank asked for is silently missing;
# read as a number, the cell gets a limit nobody chose.
parse_policy_number() {
  local value="${1-}" min="${2:-1}" max="${3:-1}"
  case "$value" in
    ''|0) printf '0'; return 0 ;;
  esac
  [[ "$value" =~ ^[1-9][0-9]{0,5}$ ]] || return 1
  (( value >= min && value <= max )) || return 1
  printf '%s' "$value"
}

# script_accounts ADMIN_USER — the accounts provision-cell.sh itself depends on,
# one per line: the middleware's two AppUsers and the admin it signs in as.
# Step 6a2 sets "password never expires" and switches login retries OFF on
# exactly these, on every run.
script_accounts() {
  printf '%s\n' "$MW_READ_ROLE" "$MW_WRITE_ROLE"
  [[ -n "${1-}" ]] && printf '%s\n' "$1"
  return 0
}

# lockout_exempt_users ADMIN_USER EXTRA — every username the lockout sweep must
# skip, one per line: script_accounts, Fineract's own 'system' user (it cannot
# sign in, and Fineract refuses the flag on it), and EXTRA, a '|'-separated list
# from the cell file for the bank's own integration accounts.
lockout_exempt_users() {
  script_accounts "${1-}"
  printf 'system\n'
  split_list '|' "${2-}"
  return 0
}

# is_exempt_user NAME EXEMPT — succeeds when NAME is in EXEMPT (newline-separated).
# Exact match on the whole name, never a substring: 'innbucks-mw-reader' is some
# other account. Case-insensitive, because the two mistakes are not equal:
# skipping a staff account that differs only in case leaves one account without
# lockout, while sweeping the middleware's account under another spelling can
# stop payments. A predicate: call it as a condition, never bare under set -e.
is_exempt_user() {
  local name="${1-}" exempt="${2-}"
  [[ -n "$name" && -n "$exempt" ]] || return 1
  grep -qixF -- "$name" <<<"$exempt"
}

# user_id_by_name USERS_JSON NAME — the id of the user whose username is exactly
# NAME in a GET /v1/users listing; nothing when absent or unreadable. Always
# succeeds.
user_id_by_name() {
  jq -r --arg u "${2-}" 'first(.[]? | select(.username? == $u) | .id) // empty' <<<"${1-}" 2>/dev/null || true
}

# user_never_expires USERS_JSON NAME — prints true when the listing shows NAME
# with passwordNeverExpires true, false otherwise (absent, unreadable or off).
# This is the read-back for the expiry exemption: the PUT's 200 alone proves
# nothing, because a maker-checker-parked command also answers 200.
user_never_expires() {
  local v
  v=$(jq -r --arg u "${2-}" 'first(.[]? | select(.username? == $u) | .passwordNeverExpires) // false' <<<"${1-}" 2>/dev/null) || v=false
  [[ "$v" == true ]] && printf 'true' || printf 'false'
}

# lockout_sweep_targets USERS_JSON EXEMPT — "id<TAB>username" for every listed
# user NOT in EXEMPT: the accounts step 6a2 switches login retries on for.
# Always succeeds; an unreadable listing yields nothing.
lockout_sweep_targets() {
  local id name
  while IFS=$'\t' read -r id name; do
    [[ -n "$id" && -n "$name" ]] || continue
    is_exempt_user "$name" "${2-}" && continue
    printf '%s\t%s\n' "$id" "$name"
  done < <(jq -r '.[]? | select(.id? != null and (.username? // "") != "") | "\(.id)\t\(.username)"' <<<"${1-}" 2>/dev/null || true)
  return 0
}

# update_result RESPONSE — reads Fineract's answer to a PUT that returned 2xx.
# Prints one word:
#   parked     no resourceId: maker-checker rolled the change back and queued it
#              for a checker. NOTHING changed.
#   changed    applied, and it changed something (a non-empty "changes").
#   unchanged  applied, and the value was already as asked.
# Fineract's user API never returns isLoginRetriesEnabled, so for that flag this
# is the only evidence there is: 'changed' also tells what it was before.
update_result() {
  local resp="${1-}"
  if [[ -z "$(jq -r '.resourceId // empty' <<<"$resp" 2>/dev/null || true)" ]]; then
    printf 'parked'
  elif [[ "$(jq -r '(.changes // {}) | length' <<<"$resp" 2>/dev/null || printf 0)" != 0 ]]; then
    printf 'changed'
  else
    printf 'unchanged'
  fi
  return 0
}

# config_state JSON — "enabled<TAB>value" from GET /v1/configurations/name/{name}
# (e.g. "true<TAB>5"); "unknown" when it cannot be read. Always succeeds.
config_state() {
  local out
  out=$(jq -r 'if type == "object" and has("enabled") then "\(.enabled)\t\(.value // 0)" else "unknown" end' <<<"${1-}" 2>/dev/null) || out=unknown
  printf '%s' "${out:-unknown}"
  return 0
}

# classify_signin STATUS BODY — reads the answer to POST /v1/authentication for
# one of the middleware's AppUsers. Prints one word:
#   ok        200 and authenticated: the account signs in and its password is
#             current.
#   renew     Fineract wants the password changed (403 carrying
#             shouldRenewPassword, or error.msg.password.outdated): it refuses
#             EVERY other call from this account until a person changes it.
#   refused   401: a wrong password, or a locked account (Fineract answers both
#             the same on purpose).
#   unproven  anything else (no answer, 404 where the endpoint is off, 5xx).
# The 200 body carries the credentials back in base64: never print the body.
classify_signin() {
  local status="${1:-000}" body="${2-}"
  case "$status" in
    200) if [[ "$(jq -r '.authenticated // false' <<<"$body" 2>/dev/null || true)" == true ]]; then printf 'ok'; else printf 'unproven'; fi ;;
    401) printf 'refused' ;;
    400|403)
      if grep -qF -- 'error.msg.password.outdated' <<<"$body" \
         || [[ "$(jq -r '.shouldRenewPassword // false' <<<"$body" 2>/dev/null || true)" == true ]]; then
        printf 'renew'
      else
        printf 'unproven'
      fi ;;
    *) printf 'unproven' ;;
  esac
  return 0
}
