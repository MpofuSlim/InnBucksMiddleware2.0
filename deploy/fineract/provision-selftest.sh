#!/usr/bin/env bash
# Regression cover for provision-lib.sh — the parsing and set arithmetic behind
# provision-cell.sh's steps 6b and 6e, the customer-deposit lock (5, 6b, 6e,
# 6f, 7) and the staff password policy (6a2) — plus a few STRUCTURAL checks on
# provision-cell.sh itself, where the lock depends on which list the script
# passes where, and in what order. Step 6a2 is also RUN, against a stub Fineract
# held in files, because its safety is an order of writes that no grep can see.
#
# Needs no cell, no Docker and no network. Run it after touching provision-lib.sh
# or the policy format in deploy/cells/cell.*.env:
#
#     ./provision-selftest.sh
#
# WHY THIS EXISTS. mc_violations answers "is any permission the middleware issues
# currently maker-checkerable". A FALSE NEGATIVE there is not a cosmetic bug: the
# assertion reports "clear", the operator enables maker-checker, and every
# customer deposit parks for a human approver who does not exist. The substring
# case below (DEPOSIT_SAVINGSACCOUNT vs ..._CHECKER) is exactly how a plain grep
# would produce the opposite error, and the ordering case is how a sloppy split
# would produce the first one.
set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"
# shellcheck source=provision-lib.sh
. ./provision-lib.sh

PASS=0 FAIL=0
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL %s\n     expected: %q\n     actual:   %q\n' "$1" "$2" "$3"; }
is()   { [[ "$2" == "$3" ]] && ok "$1" || bad "$1" "$3" "$2"; }   # is NAME ACTUAL EXPECTED

printf 'split_list\n'
is "comma list"            "$(split_list ',' 'A,B,C')"            "$(printf 'A\nB\nC')"
is "pipe list"             "$(split_list '|' 'A|B')"              "$(printf 'A\nB')"
is "trims whitespace"      "$(split_list ',' ' A , B ')"          "$(printf 'A\nB')"
is "drops empties"         "$(split_list ',' 'A,,B,')"            "$(printf 'A\nB')"
is "empty input"           "$(split_list ',' '')"                 ""
is "unset-safe"            "$(split_list ',')"                    ""
# A role name legitimately contains spaces; only the OUTER separator splits.
is "keeps inner spaces"    "$(split_list ';' 'Test Risk Manager;Ops')" "$(printf 'Test Risk Manager\nOps')"

printf 'parse_role_grants\n'
is "single role" \
   "$(parse_role_grants 'Ops=A,B' 2>/dev/null)" \
   "$(printf 'Ops\tA,B')"
is "two roles" \
   "$(parse_role_grants 'Ops=A;Risk=B,C' 2>/dev/null)" \
   "$(printf 'Ops\tA\nRisk\tB,C')"
is "role name with spaces" \
   "$(parse_role_grants 'Test Risk Manager=BLOCKDEBIT_SAVINGSACCOUNT' 2>/dev/null)" \
   "$(printf 'Test Risk Manager\tBLOCKDEBIT_SAVINGSACCOUNT')"
# Splitting on the FIRST '=' only — a code will never contain '=', but a
# defensive split keeps a stray one from silently truncating the code list.
is "splits on first = only" \
   "$(parse_role_grants 'Ops=A=B' 2>/dev/null)" \
   "$(printf 'Ops\tA=B')"
is "drops entry with no =" \
   "$(parse_role_grants 'Ops=A;GARBAGE;Risk=B' 2>/dev/null)" \
   "$(printf 'Ops\tA\nRisk\tB')"
is "warns on malformed entry" \
   "$(parse_role_grants 'GARBAGE' 2>&1 >/dev/null | head -1)" \
   "malformed role grant (expected Role=CODE,CODE): GARBAGE"
is "drops empty codes" \
   "$(parse_role_grants 'Ops=' 2>/dev/null)" \
   ""
is "empty input" "$(parse_role_grants '' 2>/dev/null)" ""

printf 'mc_violations\n'
MW=(READ_CLIENT READ_SAVINGSACCOUNT READ_ACCOUNTTRANSFER
    CREATE_CLIENT ACTIVATE_CLIENT CREATE_SAVINGSACCOUNT APPROVE_SAVINGSACCOUNT
    ACTIVATE_SAVINGSACCOUNT DEPOSIT_SAVINGSACCOUNT WITHDRAWAL_SAVINGSACCOUNT
    CREATE_ACCOUNTTRANSFER)

is "nothing flagged" \
   "$(mc_violations "$(printf 'CREATE_JOURNALENTRY\nWRITEOFF_LOAN')" "${MW[@]}")" \
   ""
is "one middleware code flagged" \
   "$(mc_violations "$(printf 'CREATE_JOURNALENTRY\nDEPOSIT_SAVINGSACCOUNT')" "${MW[@]}")" \
   "DEPOSIT_SAVINGSACCOUNT"
is "several flagged, in PROTECTED order" \
   "$(mc_violations "$(printf 'WITHDRAWAL_SAVINGSACCOUNT\nCREATE_CLIENT')" "${MW[@]}")" \
   "$(printf 'CREATE_CLIENT\nWITHDRAWAL_SAVINGSACCOUNT')"
is "empty flagged set" "$(mc_violations '' "${MW[@]}")" ""
is "no protected codes"  "$(mc_violations "$(printf 'CREATE_CLIENT')")" ""

# THE case that makes this file worth having. Every middleware code has a
# '<CODE>_CHECKER' sibling, and flagging the CHECKER permission is normal and
# harmless. A substring match would report the rail as broken every time the
# bank set up a checker — and, worse, the reverse mistake (matching
# DEPOSIT_SAVINGSACCOUNT against a flagged list containing only the checker)
# would train an operator to ignore the warning.
is "CHECKER sibling is NOT a violation" \
   "$(mc_violations "$(printf 'DEPOSIT_SAVINGSACCOUNT_CHECKER\nCREATE_CLIENT_CHECKER')" "${MW[@]}")" \
   ""
is "real code flagged alongside its CHECKER still caught" \
   "$(mc_violations "$(printf 'DEPOSIT_SAVINGSACCOUNT_CHECKER\nDEPOSIT_SAVINGSACCOUNT')" "${MW[@]}")" \
   "DEPOSIT_SAVINGSACCOUNT"
# A regex-special character in the haystack must not be interpreted (-F).
is "literal match, not regex" \
   "$(mc_violations "$(printf 'CREATE_CLIENT.*')" "${MW[@]}")" \
   ""

printf 'suggest_codes\n'
CODES=$(printf 'READ_CLIENT\nCREATE_CLIENT\nDEPOSIT_SAVINGSACCOUNT\nWITHDRAWAL_SAVINGSACCOUNT\nDEPOSIT_SAVINGSACCOUNT_CHECKER\nBLOCKDEBIT_SAVINGSACCOUNT\nUNBLOCKDEBIT_SAVINGSACCOUNT\nAPPROVE_SAVINGSACCOUNT')
is "suggests on the entity half" \
   "$(suggest_codes 'FROBNICATE_CLIENT' "$CODES")" \
   "READ_CLIENT CREATE_CLIENT"
is "no resemblance is empty, not an error" \
   "$(suggest_codes 'FROBNICATE_WIDGET' "$CODES")" \
   ""
is "empty inputs" "$(suggest_codes '' "$CODES")$(suggest_codes 'X_Y' '')" ""
# 6 codes contain SAVINGSACCOUNT; the hint is capped at 5.
is "caps the hint at 5" \
   "$(suggest_codes 'BOGUS_SAVINGSACCOUNT' "$CODES" | wc -w | tr -d ' ')" \
   "5"

# THE regression. Both of these shapes previously killed provision-cell.sh
# outright — under 'set -euo pipefail' a no-match grep exits 1 and an early-
# closing head SIGPIPEs grep into 141, and the script died mid-step 6b with no
# message, silently skipping 6c-6e and the maker-checker assertion with it.
# Run in a subshell with -e ON, so a regression fails here instead of on a cell.
survives() { ( set -euo pipefail; . ./provision-lib.sh
               near=$(suggest_codes "$1" "$2"); printf 'alive:%s' "$near" ); }
is "no-match does not kill a set -e caller" \
   "$(survives 'FROBNICATE_WIDGET' "$CODES")" "alive:"
is "overflowing match does not kill a set -e caller" \
   "$(survives 'BOGUS_SAVINGSACCOUNT' "$CODES" | cut -d' ' -f1)" "alive:DEPOSIT_SAVINGSACCOUNT"

printf 'suggest_roles\n'
ROLES=$(printf 'SUPER USER\nTEST Teller\nTEST Internal Audit\nTEST Risk Manager\nTEST Operations Manager\nTEST Operations Manager Checker\nTEST Branch Operations Supervisor / Branch Manager\ninnbucks-mw-read')
# THE case this exists for. The ZW cell file said "Test Internal Auditor"; the
# cell has "TEST Internal Audit". Every role on that cell begins "TEST", so a
# match-any-word filter would list all of them and help nobody — the intended
# role must come FIRST, which is what the scoring buys.
is "puts the intended role first despite a shared TEST prefix" \
   "$(suggest_roles 'Test Internal Auditor' "$ROLES" | cut -d'|' -f1)" \
   "TEST Internal Audit"
is "case-insensitive, and an exact name still ranks first" \
   "$(suggest_roles 'test risk manager' "$ROLES" | cut -d'|' -f1)" \
   "TEST Risk Manager"
is "capped at three suggestions" \
   "$(suggest_roles 'TEST Manager' "$ROLES" | tr '|' '\n' | grep -c .)" \
   "3"
is "nothing alike is empty" "$(suggest_roles 'Zzzz Qqqq' "$ROLES")" ""
is "short words are ignored"  "$(suggest_roles 'a of the' "$ROLES")" ""
is "empty inputs" "$(suggest_roles '' "$ROLES")$(suggest_roles 'X' '')" ""
is "a glob in the name does not expand" "$(suggest_roles '*' "$ROLES")" ""
is "never kills a set -e caller" \
   "$( ( set -euo pipefail; . ./provision-lib.sh
         n=$(suggest_roles 'Zzzz Qqqq' "$ROLES"); printf 'alive:%s' "$n" ) )" \
   "alive:"

printf 'checker_gaps\n'
# THE gap this exists for: the ZW cell flagged eight tasks and granted ONE
# checker. Nothing errored; seven approval queues simply could never drain.
is "reports a flagged task with no checker grant" \
   "$(checker_gaps 'WRITEOFF_LOAN,APPROVE_LOAN' 'Ops=WRITEOFF_LOAN_CHECKER')" \
   "APPROVE_LOAN"
is "silent when every task is covered" \
   "$(checker_gaps 'WRITEOFF_LOAN,APPROVE_LOAN' 'A=WRITEOFF_LOAN_CHECKER;B=APPROVE_LOAN_CHECKER')" \
   ""
is "the MAKER grant is not mistaken for the checker" \
   "$(checker_gaps 'WRITEOFF_LOAN' 'Ops=WRITEOFF_LOAN')" \
   "WRITEOFF_LOAN"
is "checkers may share one role" \
   "$(checker_gaps 'CREATE_USER,APPROVE_LOAN' 'A=CREATE_USER_CHECKER,APPROVE_LOAN_CHECKER')" \
   ""
is "no grants at all reports every task" \
   "$(checker_gaps 'CREATE_USER,APPROVE_LOAN' '')" \
   "$(printf 'CREATE_USER\nAPPROVE_LOAN')"
is "no tasks is silent" "$(checker_gaps '' 'A=CREATE_USER_CHECKER')" ""
is "never kills a set -e caller" \
   "$( ( set -euo pipefail; . ./provision-lib.sh
         g=$(checker_gaps 'CREATE_USER' ''); printf 'alive:%s' "$g" ) )" \
   "alive:CREATE_USER"

printf 'json_flag_map\n'
if command -v jq >/dev/null; then
  is "flags true"  "$(json_flag_map true  A B | jq -c .)" '{"permissions":{"A":true,"B":true}}'
  is "flags false" "$(json_flag_map false A   | jq -c .)" '{"permissions":{"A":false}}'
  # The deposit lock's revoke rides the same body: false REMOVES a role's code.
  is "revoke body for the write role" \
     "$(json_flag_map false $(write_role_revokes 0) | jq -c .)" \
     '{"permissions":{"DEPOSIT_SAVINGSACCOUNT":false}}'
else
  printf '  skip json_flag_map (jq not installed)\n'
fi

# ─── The customer-deposit lock ───────────────────────────────────────────────
# POST /transactions/deposit credits a wallet from nothing. These cases pin the
# core-side lock: production (no opt-in) neither grants nor keeps
# DEPOSIT_SAVINGSACCOUNT, and only a box that says exactly 1 gets it.
printf 'parse_deposit_opt_in\n'
is "unset is OFF"   "$(parse_deposit_opt_in)"    "0"
is "empty is OFF"   "$(parse_deposit_opt_in '')" "0"
is "0 is OFF"       "$(parse_deposit_opt_in 0)"  "0"
is "1 is ON"        "$(parse_deposit_opt_in 1)"  "1"
# Anything else is REFUSED, never guessed: read as off, a staging box that wrote
# "true" silently loses deposits; read as on, a typo reopens money creation.
for v in true yes on TRUE ' 1' '1 ' 2 -1 'MIDDLEWARE_CUSTOMER_DEPOSITS=1'; do
  is "refuses $(printf '%q' "$v")" \
     "$(parse_deposit_opt_in "$v" >/dev/null && echo accepted || echo refused)" "refused"
done
is "a refusal prints no value a careless caller could use" \
   "$(parse_deposit_opt_in true || true)" ""
# Fail closed by default: a caller that forgets the '|| fail' still stops. The
# subshell must NOT sit on the left of '||' here, because bash suspends set -e
# for anything whose status a '||' tests, and the case would pass vacuously.
STOP_OUT=$( ( set -euo pipefail; . ./provision-lib.sh
              v=$(parse_deposit_opt_in yes); printf 'continued:%s' "$v" ) 2>/dev/null )
is "a refusal stops a set -e caller that does not handle it" "${STOP_OUT:-stopped}" "stopped"

printf 'write_role_grants / write_role_revokes\n'
MW_WRITE=(CREATE_CLIENT ACTIVATE_CLIENT CREATE_SAVINGSACCOUNT APPROVE_SAVINGSACCOUNT
          ACTIVATE_SAVINGSACCOUNT DEPOSIT_SAVINGSACCOUNT WITHDRAWAL_SAVINGSACCOUNT
          CREATE_ACCOUNTTRANSFER)
is "OFF excludes the deposit permission and keeps the rest, in order" \
   "$(write_role_grants 0 "${MW_WRITE[@]}")" \
   "$(printf 'CREATE_CLIENT\nACTIVATE_CLIENT\nCREATE_SAVINGSACCOUNT\nAPPROVE_SAVINGSACCOUNT\nACTIVATE_SAVINGSACCOUNT\nWITHDRAWAL_SAVINGSACCOUNT\nCREATE_ACCOUNTTRANSFER')"
is "ON grants every write code, the deposit permission included" \
   "$(write_role_grants 1 "${MW_WRITE[@]}")" \
   "$(printf '%s\n' "${MW_WRITE[@]}")"
# Fail closed: only the literal 1 grants. parse_deposit_opt_in already refuses
# other spellings; this is the second line if a caller skips it.
is "any non-1 opt-in is treated as OFF" \
   "$(write_role_grants true "${MW_WRITE[@]}" | grep -c DEPOSIT_SAVINGSACCOUNT)" "0"
is "the CHECKER sibling is not the deposit permission" \
   "$(write_role_grants 0 DEPOSIT_SAVINGSACCOUNT_CHECKER CREATE_CLIENT)" \
   "$(printf 'DEPOSIT_SAVINGSACCOUNT_CHECKER\nCREATE_CLIENT')"
is "OFF revokes the deposit permission (an older cell's role still holds it)" \
   "$(write_role_revokes 0)" "DEPOSIT_SAVINGSACCOUNT"
is "unset opt-in revokes too" "$(write_role_revokes)" "DEPOSIT_SAVINGSACCOUNT"
is "ON revokes nothing"       "$(write_role_revokes 1)" ""

printf 'mw_write_grants / mw_protected_codes (what provision-cell.sh actually uses)\n'
# The script takes its grant list and 6e's protected set from these two and
# nothing else (pinned under "provision-cell.sh wiring" below), so these cases
# cover what a cell is really given, not a copy of it.
is "this file's copy of the write codes is the lib's" \
   "$(printf '%s\n' "${WRITE_PERMS[@]}")" "$(printf '%s\n' "${MW_WRITE[@]}")"
is "OFF grants every write code but the deposit permission, then the service codes" \
   "$(mw_write_grants 0)" "$(write_role_grants 0 "${MW_WRITE[@]}"; printf 'BYPASS_TWOFACTOR')"
is "the service codes are exactly the two-factor exemption" \
   "$(printf '%s\n' "${SERVICE_PERMS[@]}")" "BYPASS_TWOFACTOR"
is "the read role gets its read codes, then the service codes" \
   "$(mw_read_grants)" "$(printf 'READ_CLIENT\nREAD_SAVINGSACCOUNT\nREAD_ACCOUNTTRANSFER\nBYPASS_TWOFACTOR')"
# Staff two-factor sign-in refuses every call by a user without the exemption,
# so BOTH service accounts must hold it whatever the deposit opt-in says:
# missing on either role, switching two-factor on stops the app.
is "opt-in 0: the write role holds the two-factor exemption" \
   "$(mw_write_grants 0 | grep -cxF BYPASS_TWOFACTOR)" "1"
is "opt-in 1: the write role holds the two-factor exemption" \
   "$(mw_write_grants 1 | grep -cxF BYPASS_TWOFACTOR)" "1"
is "the read role holds the two-factor exemption" \
   "$(mw_read_grants | grep -cxF BYPASS_TWOFACTOR)" "1"
is "ON grants every write code, then the service codes" \
   "$(mw_write_grants 1)" "$(printf '%s\n' "${WRITE_PERMS[@]}" "${SERVICE_PERMS[@]}")"
is "unset opt-in grants as OFF" "$(mw_write_grants)" "$(mw_write_grants 0)"
is "OFF protects the read codes, then the grants" \
   "$(mw_protected_codes 0)" "$(printf '%s\n' "${READ_PERMS[@]}"; mw_write_grants 0)"
is "OFF does not protect the deposit permission" \
   "$(mw_protected_codes 0 | grep -cxF DEPOSIT_SAVINGSACCOUNT)" "0"
is "ON protects the deposit permission" \
   "$(mw_protected_codes 1 | grep -cxF DEPOSIT_SAVINGSACCOUNT)" "1"
is "every other adapter code is protected either way" \
   "$(comm -3 <(mw_protected_codes 0 | sort) <(mw_protected_codes 1 | sort) | tr -d '[:space:]')" \
   "DEPOSIT_SAVINGSACCOUNT"

printf 'step 6e protects what step 5 grants\n'
# 6e's protected set is mw_protected_codes (READ_PERMS + the write role's
# grants), so a flagged DEPOSIT_SAVINGSACCOUNT is the middleware's problem only
# where the middleware can deposit. Elsewhere it is the bank's teller-deposit
# code, and 6e must not unflag the bank's dual control on it.
FLAGGED=$(printf 'DEPOSIT_SAVINGSACCOUNT\nCREATE_JOURNALENTRY')
is "ON: a flagged deposit permission is a violation" \
   "$(mc_violations "$FLAGGED" $(mw_protected_codes 1))" \
   "DEPOSIT_SAVINGSACCOUNT"
is "OFF: a flagged deposit permission is the bank's, not a violation" \
   "$(mc_violations "$FLAGGED" $(mw_protected_codes 0))" \
   ""
is "OFF: every other middleware code is still protected" \
   "$(mc_violations "$(printf 'CREATE_ACCOUNTTRANSFER\nDEPOSIT_SAVINGSACCOUNT')" $(mw_protected_codes 0))" \
   "CREATE_ACCOUNTTRANSFER"

printf 'deposit_capable_codes\n'
is "the deposit permission is capable" \
   "$(deposit_capable_codes "$(printf 'CREATE_CLIENT\nDEPOSIT_SAVINGSACCOUNT')")" "DEPOSIT_SAVINGSACCOUNT"
# AppUser.hasPermissionTo lets ALL_FUNCTIONS stand in for every code, so a role
# carrying it opens the lock as surely as the code itself.
is "ALL_FUNCTIONS is capable" \
   "$(deposit_capable_codes "$(printf 'READ_CLIENT\nALL_FUNCTIONS')")" "ALL_FUNCTIONS"
is "both are reported" \
   "$(deposit_capable_codes "$(printf 'ALL_FUNCTIONS\nDEPOSIT_SAVINGSACCOUNT')")" \
   "$(printf 'DEPOSIT_SAVINGSACCOUNT\nALL_FUNCTIONS')"
is "the CHECKER sibling grants no deposit" \
   "$(deposit_capable_codes 'DEPOSIT_SAVINGSACCOUNT_CHECKER')" ""
is "ALL_FUNCTIONS_READ grants no deposit" \
   "$(deposit_capable_codes 'ALL_FUNCTIONS_READ')" ""
# Fineract matches codes case-insensitively (Permission.hasCode).
is "case-insensitive, like Fineract" \
   "$(deposit_capable_codes 'deposit_savingsaccount')" "DEPOSIT_SAVINGSACCOUNT"
is "a locked write role is empty" \
   "$(deposit_capable_codes "$(write_role_grants 0 "${MW_WRITE[@]}")")" ""
is "nothing held is empty" "$(deposit_capable_codes '')" ""
is "never kills a set -e caller" \
   "$( ( set -euo pipefail; . ./provision-lib.sh
         c=$(deposit_capable_codes 'READ_CLIENT'); printf 'alive:%s' "$c" ) )" \
   "alive:"

printf 'classify_deposit_probe\n'
# The 403 body is Fineract's NoAuthorizationExceptionMapper shape (see
# FineractClientContractTest.PERMISSION_DENIED_BODY).
NOT_AUTH='{"userMessageGlobalisationCode":"error.msg.not.authorized","errors":[{"userMessageGlobalisationCode":"error.msg.not.authorized","defaultUserMessage":"User has no authority to: DEPOSIT_SAVINGSACCOUNT"}]}'
VETO='{"userMessageGlobalisationCode":"validation.msg.domain.rule.violation","errors":[{"userMessageGlobalisationCode":"error.msg.savingsaccount.transaction.account.is.not.active"}]}'
is "permission refusal: the lock holds"       "$(classify_deposit_probe 403 "$NOT_AUTH")" "refused"
# Amount 0 fails positiveAmount: a 400 means the permission check PASSED.
is "a validation 400 means the lock is open"  "$(classify_deposit_probe 400 '{"errors":[]}')" "allowed"
is "a domain veto 403 means the lock is open" "$(classify_deposit_probe 403 "$VETO")" "allowed"
is "a 2xx means the lock is open"             "$(classify_deposit_probe 200 '{"resourceId":9}')" "allowed"
is "no answer proves nothing"                 "$(classify_deposit_probe 000 '')" "unproven"
is "bad credentials prove nothing"            "$(classify_deposit_probe 401 '{}')" "unproven"
is "a missing account proves nothing"         "$(classify_deposit_probe 404 '{}')" "unproven"
is "a server error proves nothing"            "$(classify_deposit_probe 500 '{}')" "unproven"

printf 'committed_deposit_opt_ins\n'
TMP=$(mktemp -d)
printf 'CELL_CURRENCY=USD\n# MIDDLEWARE_CUSTOMER_DEPOSITS=1 never goes here\n' >"$TMP/clean.env"
printf 'CELL_CURRENCY=USD\nMIDDLEWARE_CUSTOMER_DEPOSITS=1\n'                   >"$TMP/plain.env"
printf '  export MIDDLEWARE_CUSTOMER_DEPOSITS=0\n'                            >"$TMP/export.env"
printf 'MIDDLEWARE_CUSTOMER_DEPOSITS_NOTE=x\n'                               >"$TMP/other.env"
is "a comment is not an assignment" "$(committed_deposit_opt_ins "$TMP/clean.env")" ""
is "an assignment is found"         "$(committed_deposit_opt_ins "$TMP/plain.env")" "$TMP/plain.env"
# Even =0 is refused: the key does not belong in a shared file at all, and a
# later edit of the value is a one-character diff.
is "export and any value count"     "$(committed_deposit_opt_ins "$TMP/export.env")" "$TMP/export.env"
is "a longer key is not the key"    "$(committed_deposit_opt_ins "$TMP/other.env")" ""
is "a missing file is skipped"      "$(committed_deposit_opt_ins "$TMP/absent.env")" ""
rm -rf "$TMP"
# THE guard that matters: the real committed cell files. One of them is
# sourced by production.
is "no committed cell file opts in" "$(committed_deposit_opt_ins ../cells/*.env)" ""

printf 'is_middleware_role (step 6b refuses these)\n'
# A cell file is shared by every box of its market. Granting the middleware's
# write role from one is how a committed line re-opened production's deposit
# lock past the per-box opt-in (step 5 revoked, 6b granted it back), so 6b
# refuses any entry naming either middleware role.
role_verdict() { is_middleware_role "$1" && printf 'refused' || printf 'granted'; }
is "the write role"                 "$(role_verdict innbucks-mw-write)" "refused"
is "the read role"                  "$(role_verdict innbucks-mw-read)"  "refused"
is "case does not get one through"  "$(role_verdict INNBUCKS-MW-WRITE)" "refused"
is "nor surrounding whitespace"     "$(role_verdict '  innbucks-mw-write ')" "refused"
is "a bank role is granted"         "$(role_verdict 'TEST Risk Manager')" "granted"
is "a longer name is another role"  "$(role_verdict innbucks-mw-writer)" "granted"
is "a prefix is another role"       "$(role_verdict innbucks-mw)" "granted"
is "empty is not a middleware role" "$(role_verdict '')" "granted"
is "the names are the script's users" "${MW_READ_ROLE} ${MW_WRITE_ROLE}" "innbucks-mw-read innbucks-mw-write"
# THE committed-file half: no committed cell file may name one. The script
# would refuse it and fail; this fails the change that adds it.
MW_GRANTS_IN_CELL_FILES=""
for f in ../cells/*.env; do
  # Sourced WITHOUT -u (the operator's shell has none), and a file that cannot
  # be read fails the check: under this script's -u a ${HOST_VALUE} anywhere
  # after the grants line killed the subshell silently, so the grants came
  # back empty and a middleware-role grant passed.
  if ! grants=$( set +u; set -a; . "$f" >/dev/null 2>&1 || exit 97; printf '%s' "${BANK_ROLE_GRANTS:-}" ); then
    MW_GRANTS_IN_CELL_FILES+="${f##*/}:unreadable "; continue
  fi
  while IFS=$'\t' read -r role _; do
    if is_middleware_role "$role"; then MW_GRANTS_IN_CELL_FILES+="${f##*/}:${role} "; fi
  done < <(parse_role_grants "$grants" 2>/dev/null)
done
is "no committed cell file grants the middleware's roles" "$MW_GRANTS_IN_CELL_FILES" ""

printf 'seeded_demo_user_ids (step 6a)\n'
USERS='[{"id":1,"username":"mifos"},{"id":2,"username":"system"},{"id":3,"username":"interopUser"},{"id":9,"username":"innbucks-mw-write"}]'
is "the list is exactly interopUser" "${SEEDED_DEMO_USERS[*]}" "interopUser"
is "finds interopUser, never system" "$(seeded_demo_user_ids "$USERS")" "3"
is "none present" "$(seeded_demo_user_ids '[{"id":1,"username":"mifos"}]')" ""
is "exact username only" \
   "$(seeded_demo_user_ids '[{"id":5,"username":"interopUser2"},{"id":6,"username":"interopuser"}]')" ""
is "an empty listing" "$(seeded_demo_user_ids '[]')" ""
# Under the script's set -e, a no-match or an unreadable listing must not end
# the run inside the helper (the same trap the 6b hint once fell into).
is "no match succeeds under -e" "$( set -e; seeded_demo_user_ids '[]'; echo rc=$? )" "rc=0"
is "unreadable listing succeeds under -e" "$( set -e; seeded_demo_user_ids 'not json'; echo rc=$? )" "rc=0"

printf 'staff password policy: settings and values (step 6a2)\n'
is "three settings, each with its Fineract configuration" \
   "$(staff_policy_settings | cut -f1,2 | tr '\t' '=' | paste -sd' ' -)" \
   "STAFF_LOGIN_MAX_ATTEMPTS=max-login-retry-attempts STAFF_PASSWORD_MAX_AGE_DAYS=force-password-reset-days STAFF_PASSWORD_HISTORY_COUNT=password-reuse-check-history-count"
is "every setting line has five fields" \
   "$(staff_policy_settings | awk -F'\t' 'NF != 5' | wc -l | tr -d ' ')" "0"
# force-password-reset-on-first-login is deliberately NOT a setting: while it is
# on, Fineract marks every account an administrator creates or re-passwords as
# "must change password" and refuses its calls, the middleware's included.
is "first-login reset is not managed" \
   "$(staff_policy_settings | grep -c 'first-login')" "0"
policy_value() { parse_policy_number "$@" || printf 'REFUSED'; }
is "unset is left alone"            "$(policy_value '' 3 10)"    "0"
is "0 is left alone"                "$(policy_value 0 3 10)"     "0"
is "a value in range"               "$(policy_value 5 3 10)"     "5"
is "the lower bound"                "$(policy_value 3 3 10)"     "3"
is "the upper bound"                "$(policy_value 10 3 10)"    "10"
is "below the range is refused"     "$(policy_value 2 3 10)"     "REFUSED"
is "above the range is refused"     "$(policy_value 900 3 10)"   "REFUSED"
is "a word is refused"              "$(policy_value five 3 10)"  "REFUSED"
is "a leading zero is refused"      "$(policy_value 05 3 10)"    "REFUSED"
is "a trailing space is refused"    "$(policy_value '5 ' 3 10)"  "REFUSED"
is "a negative is refused"          "$(policy_value -5 3 10)"    "REFUSED"
is "a decimal is refused"           "$(policy_value 5.0 3 10)"   "REFUSED"
is "true is not a number"           "$(policy_value true 3 10)"  "REFUSED"
# Under the script's set -e a refused value must reach the caller's own
# handling, never end the run inside the helper.
is "a refusal is a status, not an exit" \
   "$( set -e; if v=$(parse_policy_number 900 3 10); then echo "got $v"; else echo refused; fi )" "refused"
# THE committed-file half: a value the script would refuse fails the change
# that adds it, not the next provisioning run.
BAD_POLICY_VALUES=""
for f in ../cells/*.env; do
  while IFS=$'\t' read -r var _ min max _; do
    if ! value=$( set +u; set -a; . "$f" >/dev/null 2>&1 || exit 97; printf '%s' "${!var-}" ); then
      BAD_POLICY_VALUES+="${f##*/}:unreadable "; continue
    fi
    parse_policy_number "$value" "$min" "$max" >/dev/null || BAD_POLICY_VALUES+="${f##*/}:${var}=${value} "
  done < <(staff_policy_settings)
done
is "no committed cell file carries a password setting the script would refuse" "$BAD_POLICY_VALUES" ""

printf 'staff password policy: whose accounts (step 6a2)\n'
is "the script's own accounts" \
   "$(script_accounts mifos | paste -sd' ' -)" "innbucks-mw-read innbucks-mw-write mifos"
is "another admin name follows ADMIN_USER" \
   "$(script_accounts ops-admin | paste -sd' ' -)" "innbucks-mw-read innbucks-mw-write ops-admin"
is "no admin name still lists the middleware's two" \
   "$(script_accounts | paste -sd' ' -)" "innbucks-mw-read innbucks-mw-write"
EXEMPT=$(lockout_exempt_users mifos 'imari-svc| reports ')
is "lockout skips the script's accounts, system and the cell file's list" \
   "$(paste -sd' ' - <<<"$EXEMPT")" "innbucks-mw-read innbucks-mw-write mifos system imari-svc reports"
exempt_verdict() { is_exempt_user "$1" "$EXEMPT" && printf 'exempt' || printf 'swept'; }
is "the write AppUser is exempt"        "$(exempt_verdict innbucks-mw-write)"  "exempt"
is "the read AppUser is exempt"         "$(exempt_verdict innbucks-mw-read)"   "exempt"
is "the admin is exempt"                "$(exempt_verdict mifos)"              "exempt"
is "case does not get one swept"        "$(exempt_verdict Innbucks-MW-Write)"  "exempt"
is "a staff account is swept"           "$(exempt_verdict Daniel)"             "swept"
is "a longer name is another account"   "$(exempt_verdict innbucks-mw-writer)" "swept"
is "a prefix is another account"        "$(exempt_verdict innbucks-mw)"        "swept"
is "an empty name is not exempt"        "$(exempt_verdict '')"                 "swept"
STAFF_USERS='[{"id":1,"username":"mifos","passwordNeverExpires":true},{"id":2,"username":"system"},{"id":8,"username":"innbucks-mw-read","passwordNeverExpires":true},{"id":9,"username":"innbucks-mw-write","passwordNeverExpires":false},{"id":20,"username":"Daniel"},{"id":21,"username":"Juliet Moyo"},{"id":30,"username":"imari-svc"}]'
is "the sweep is every account but the exempt ones" \
   "$(lockout_sweep_targets "$STAFF_USERS" "$EXEMPT" | tr '\t' '=' | paste -sd' ' -)" "20=Daniel 21=Juliet Moyo"
is "an empty listing sweeps nobody"   "$(lockout_sweep_targets '[]' "$EXEMPT")" ""
is "an unreadable listing sweeps nobody, and succeeds under -e" \
   "$( set -e; lockout_sweep_targets 'not json' "$EXEMPT"; echo rc=$? )" "rc=0"
is "a user's id by exact name"        "$(user_id_by_name "$STAFF_USERS" innbucks-mw-write)" "9"
is "no id for a near miss"            "$(user_id_by_name "$STAFF_USERS" innbucks-mw)" ""
is "no id from an unreadable listing" "$( set -e; user_id_by_name 'not json' mifos; echo rc=$? )" "rc=0"
is "never-expires reads true"         "$(user_never_expires "$STAFF_USERS" innbucks-mw-read)" "true"
is "never-expires reads false"        "$(user_never_expires "$STAFF_USERS" innbucks-mw-write)" "false"
is "a missing flag is false"          "$(user_never_expires "$STAFF_USERS" Daniel)" "false"
is "a missing user is false"          "$(user_never_expires "$STAFF_USERS" nobody)" "false"
is "an unreadable listing is false"   "$(user_never_expires 'not json' mifos)" "false"

printf 'staff password policy: reading Fineract'"'"'s answers (step 6a2)\n'
is "a parked command changed nothing" \
   "$(update_result '{"commandId":7,"rollbackTransaction":true}')" "parked"
is "an applied change"   "$(update_result '{"officeId":1,"resourceId":9,"changes":{"isLoginRetriesEnabled":false}}')" "changed"
is "already as asked"    "$(update_result '{"officeId":1,"resourceId":9,"changes":{}}')" "unchanged"
is "no changes key is already as asked" "$(update_result '{"officeId":1,"resourceId":9}')" "unchanged"
is "an empty answer is treated as parked" "$(update_result '')" "parked"
is "an unreadable answer is treated as parked" "$(update_result 'oops')" "parked"
is "a setting that is on"   "$(config_state '{"name":"x","enabled":true,"value":5}')"  "$(printf 'true\t5')"
is "a setting that is off"  "$(config_state '{"name":"x","enabled":false,"value":0}')" "$(printf 'false\t0')"
is "no value reads as 0"    "$(config_state '{"name":"x","enabled":true}')"            "$(printf 'true\t0')"
is "an error body is unknown" "$(config_state '{"developerMessage":"not found"}')" "unknown"
is "nothing is unknown"       "$(config_state '')" "unknown"
is "sign-in ok"               "$(classify_signin 200 '{"username":"u","authenticated":true}')" "ok"
is "a 200 that is not authenticated is unproven" "$(classify_signin 200 '{}')" "unproven"
is "a password that must be renewed (the sign-in endpoint's 403)" \
   "$(classify_signin 403 '{"username":"u","authenticated":true,"shouldRenewPassword":true}')" "renew"
is "a password that must be renewed (any other call's error)" \
   "$(classify_signin 400 '{"errors":[{"userMessageGlobalisationCode":"error.msg.password.outdated"}]}')" "renew"
is "a 403 for another reason is unproven" \
   "$(classify_signin 403 '{"errors":[{"userMessageGlobalisationCode":"error.msg.not.authorized"}]}')" "unproven"
is "a wrong password or a locked account" "$(classify_signin 401 '{}')" "refused"
is "no answer is unproven"                "$(classify_signin 000 '')" "unproven"
is "a server error is unproven"           "$(classify_signin 500 'boom')" "unproven"

# ─── provision-cell.sh wiring ────────────────────────────────────────────────
# The lib cases above prove the sets are right. These prove the script USES
# them, where a refactor that passed WRITE_PERMS to the write role, or rebuilt
# 6e's set by hand, or moved 6f back above 6b, would keep every case above
# green while opening the lock on production. Each check requires a POSITIVE
# match, so a reworded line fails here rather than passing vacuously: update
# the check with the line, deliberately.
printf 'provision-cell.sh wiring\n'
CELL=provision-cell.sh
count_lines() { grep -cF -- "$1" "$CELL"; }
is "the write role is ensured with the opt-in-filtered grants" \
   "$(grep -F 'ensure_role "$MW_WRITE_ROLE"' "$CELL" | grep -cF '"${WRITE_GRANTS[@]}"')" "1"
is "no role is ever ensured with the unfiltered WRITE_PERMS" \
   "$(grep -F 'ensure_role ' "$CELL" | grep -cF 'WRITE_PERMS')" "0"
is "the read role is ensured with mw_read_grants (the service codes included)" \
   "$(grep -F 'ensure_role "$MW_READ_ROLE"' "$CELL" | grep -cF '"${READ_GRANTS[@]}"')" "1"
is "no role is ever ensured with the bare READ_PERMS" \
   "$(grep -F 'ensure_role ' "$CELL" | grep -cF 'READ_PERMS')" "0"
is "the read grants come from mw_read_grants" \
   "$(count_lines 'mapfile -t READ_GRANTS   < <(mw_read_grants)')" "1"
is "step 5 checks the service codes exist on the build" \
   "$(count_lines 'for p in "${READ_PERMS[@]}" "${WRITE_PERMS[@]}" "${SERVICE_PERMS[@]}"; do')" "1"
is "the grants come from mw_write_grants" \
   "$(count_lines 'mapfile -t WRITE_GRANTS  < <(mw_write_grants "$MW_DEPOSITS")')" "1"
is "step 5 revokes from the write role" \
   "$(count_lines 'api PUT "/v1/roles/${WRITE_ROLE_ID}/permissions" "$(json_flag_map false "${WRITE_REVOKES[@]}")"')" "1"
is "6e's protected set comes from mw_protected_codes" \
   "$(count_lines 'mapfile -t PROTECTED_CODES < <(mw_protected_codes "$MW_DEPOSITS")')" "1"
is "6e checks the flagged codes against that set" \
   "$(count_lines 'mc_violations "$FLAGGED_CODES" "${PROTECTED_CODES[@]}"')" "1"
is "6b refuses the middleware's roles" \
   "$(count_lines 'if is_middleware_role "$role_name"; then')" "1"
is "6a deletes what seeded_demo_user_ids finds" \
   "$(count_lines 'SEEDED_IDS=$(seeded_demo_user_ids "$(api GET "/v1/users")")')" "1"
is "a 6a, 6a2, 6b or lock failure fails the run" \
   "$(count_lines 'if ((${#LOCK_FAILURES[@]} + ${#POLICY_REFUSALS[@]} + ${#SEED_FAILURES[@]} + ${#PASSWORD_POLICY_FAILURES[@]})); then')" "1"
# THE ordering. 6f must read the state the run leaves behind, so no role or
# user write may come after it (it once ran before 6b, and 6b granted the
# deposit permission back after 6f had printed LOCKED). The smoke comes after
# it and writes clients and wallets, never roles or users.
VERIFY_AT=$(grep -nF 'log "6f/7 verifying the customer-deposit lock' "$CELL" | cut -d: -f1)
LAST_ROLE_WRITE_AT=$(grep -nE 'api (PUT|POST|DELETE) "/v1/(roles|users)' "$CELL" | tail -1 | cut -d: -f1)
SMOKE_AT=$(grep -nF 'log "7/7 smoke' "$CELL" | cut -d: -f1)
is "6f exists, once" "$(count_lines 'log "6f/7 verifying the customer-deposit lock')" "1"
is "6f comes after every role and user write" \
   "$( (( ${VERIFY_AT:-0} > ${LAST_ROLE_WRITE_AT:-999999} )) && echo after || echo before)" "after"
is "6f comes before the smoke" \
   "$( (( ${VERIFY_AT:-999999} < ${SMOKE_AT:-0} )) && echo before || echo after)" "before"

# Step 6a2's own wiring: where its lists come from, and that it sits after the
# accounts exist (step 6) and, like every user write, before 6f.
is "6a2 exists, once" "$(count_lines 'log "6a2/7 staff password policy ..."')" "1"
is "the exemptions and their read-back both walk script_accounts" \
   "$(count_lines 'done < <(script_accounts "$ADMIN_USER")')" "2"
is "the settings come from staff_policy_settings" \
   "$(count_lines 'done < <(staff_policy_settings)')" "1"
is "the sweep skips what lockout_exempt_users lists" \
   "$(count_lines 'done < <(lockout_sweep_targets "$USERS_NOW" "$LOCKOUT_EXEMPT")')" "1"
POLICY_AT=$(grep -nF 'log "6a2/7 staff password policy ..."' "$CELL" | cut -d: -f1)
USERS_MADE_AT=$(grep -nF 'ensure_user "$MW_WRITE_ROLE" "$MW_WRITE_PASSWORD" "$WRITE_ROLE_ID"' "$CELL" | cut -d: -f1)
is "6a2 comes after the middleware's accounts are created" \
   "$( (( ${POLICY_AT:-0} > ${USERS_MADE_AT:-999999} )) && echo after || echo before)" "after"
is "6a2 comes before 6f" \
   "$( (( ${POLICY_AT:-999999} < ${VERIFY_AT:-0} )) && echo before || echo after)" "before"

# ─── Step 6a2, run ───────────────────────────────────────────────────────────
# The step's safety is an ORDER (exempt the script's own accounts, read that
# back, only then switch a setting on) and a set of refusals. A grep cannot see
# either, so the step's own text is taken out of provision-cell.sh and run,
# under the script's shell options, against a stub Fineract kept in files.
#
# run_6a2 [NAME=VALUE ...] prints the step's log lines, 'FAILURE ...' /
# 'REFUSAL ...' for what would fail the run, one 'WRITE ...' per write in the
# order sent, then 'COMPLETED' when the step ran to its end. NAME=VALUE sets a
# cell-file key (STAFF_...) or a stub switch:
#   PARK_USERS=1      user updates answer like a maker-checker-parked command
#   REFUSE_USERS=1    user updates are refused (HTTP 4xx)
#   PARK_CONFIG=1     configuration updates answer 200 and change nothing
#   NO_LOCKOUT=1      the build has no max-login-retry-attempts setting
#   DROP_USER=name    that account is missing from the user listing
#   LOCKOUT_NOW=n     max-login-retry-attempts is already on at n
#   FIRST_LOGIN_ON=1  force-password-reset-on-first-login is on
#   SIGNIN_READ / SIGNIN_WRITE   '<status> <body>' for that AppUser's sign-in
printf 'step 6a2, run against a stub Fineract\n'
STEP_6A2=$(awk '/^# 6a2\. Staff password policy/{on=1} on && /^# 6b/{exit} on' "$CELL")
is "the step's text was found in provision-cell.sh" \
   "$(grep -cF 'log "6a2/7 staff password policy ..."' <<<"$STEP_6A2")" "1"

run_6a2() (
  set -euo pipefail
  unset STAFF_LOGIN_MAX_ATTEMPTS STAFF_PASSWORD_MAX_AGE_DAYS STAFF_PASSWORD_HISTORY_COUNT STAFF_LOGIN_LOCKOUT_EXEMPT_USERS
  PARK_USERS=0 REFUSE_USERS=0 PARK_CONFIG=0 NO_LOCKOUT=0 DROP_USER='' LOCKOUT_NOW='' FIRST_LOGIN_ON=0
  SIGNIN_READ='200 {"authenticated":true}' SIGNIN_WRITE='200 {"authenticated":true}'
  for kv in "$@"; do declare "$kv"; done
  d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
  # mw-write starts WITHOUT "never expires" and WITH login retries on (id 9 in
  # the retries file): the state a console edit could leave it in.
  cat >"$d/users.json" <<'JSON'
[{"id":1,"username":"mifos","passwordNeverExpires":false},
 {"id":2,"username":"system","passwordNeverExpires":false},
 {"id":8,"username":"innbucks-mw-read","passwordNeverExpires":true},
 {"id":9,"username":"innbucks-mw-write","passwordNeverExpires":false},
 {"id":20,"username":"Daniel","passwordNeverExpires":false},
 {"id":21,"username":"Juliet","passwordNeverExpires":false},
 {"id":30,"username":"imari-svc","passwordNeverExpires":false}]
JSON
  printf '9\n21\n' >"$d/retries"; : >"$d/writes"
  printf 'false\t5\n' >"$d/cfg.max-login-retry-attempts"
  printf 'false\t0\n' >"$d/cfg.force-password-reset-days"
  printf 'false\t3\n' >"$d/cfg.password-reuse-check-history-count"
  printf 'false\t0\n' >"$d/cfg.force-password-reset-on-first-login"
  if [[ "$NO_LOCKOUT" == 1 ]]; then rm "$d/cfg.max-login-retry-attempts"; fi
  if [[ -n "$LOCKOUT_NOW" ]]; then printf 'true\t%s\n' "$LOCKOUT_NOW" >"$d/cfg.max-login-retry-attempts"; fi
  if [[ "$FIRST_LOGIN_ON" == 1 ]]; then printf 'true\t0\n' >"$d/cfg.force-password-reset-on-first-login"; fi

  log() { printf '%s\n' "$*"; }
  password_policy_failure() { printf 'FAILURE %s\n' "$1"; }
  policy_refusal() { printf 'REFUSAL %s\n' "$1"; }
  api() {
    local method="$1" path="$2" body="${3:-}" id name changes cur want en val
    case "$method $path" in
      "GET /v1/users")
        jq --arg u "$DROP_USER" 'map(select(.username != $u))' "$d/users.json" ;;
      "PUT /v1/users/"*)
        id="${path##*/}"
        printf 'WRITE user %s %s\n' "$id" "$body" >>"$d/writes"
        if [[ "$REFUSE_USERS" == 1 ]]; then return 1; fi
        if [[ "$PARK_USERS" == 1 ]]; then printf '{"commandId":7,"rollbackTransaction":true}'; return 0; fi
        changes='{}'
        if jq -e 'has("passwordNeverExpires")' <<<"$body" >/dev/null; then
          want=$(jq -r '.passwordNeverExpires' <<<"$body")
          cur=$(jq -r --argjson i "$id" '.[] | select(.id == $i) | .passwordNeverExpires' "$d/users.json")
          if [[ "$cur" != "$want" ]]; then
            changes=$(jq -c --argjson w "$want" '. + {passwordNeverExpires: $w}' <<<"$changes")
            jq --argjson i "$id" --argjson w "$want" 'map(if .id == $i then .passwordNeverExpires = $w else . end)' \
              "$d/users.json" >"$d/users.tmp"
            mv "$d/users.tmp" "$d/users.json"
          fi
        fi
        if jq -e 'has("isLoginRetriesEnabled")' <<<"$body" >/dev/null; then
          if [[ "$NO_LOCKOUT" == 1 ]]; then return 1; fi   # an old build refuses the parameter
          want=$(jq -r '.isLoginRetriesEnabled' <<<"$body")
          if grep -qxF -- "$id" "$d/retries"; then cur=true; else cur=false; fi
          if [[ "$cur" != "$want" ]]; then
            changes=$(jq -c --argjson w "$want" '. + {isLoginRetriesEnabled: $w}' <<<"$changes")
            if [[ "$want" == true ]]; then
              printf '%s\n' "$id" >>"$d/retries"
            else
              { grep -vxF -- "$id" "$d/retries" || true; } >"$d/retries.tmp"
              mv "$d/retries.tmp" "$d/retries"
            fi
          fi
        fi
        printf '{"officeId":1,"resourceId":%s,"changes":%s}' "$id" "$changes" ;;
      "GET /v1/configurations/name/"*)
        name="${path##*/}"
        if [[ ! -f "$d/cfg.$name" ]]; then return 1; fi
        IFS=$'\t' read -r en val <"$d/cfg.$name"
        printf '{"name":"%s","enabled":%s,"value":%s}' "$name" "$en" "$val" ;;
      "PUT /v1/configurations/name/"*)
        name="${path##*/}"
        printf 'WRITE config %s %s\n' "$name" "$body" >>"$d/writes"
        if [[ "$PARK_CONFIG" == 1 ]]; then printf '{"commandId":8,"rollbackTransaction":true}'; return 0; fi
        printf '%s\t%s\n' "$(jq -r '.enabled' <<<"$body")" "$(jq -r '.value' <<<"$body")" >"$d/cfg.$name"
        printf '{"resourceId":1,"changes":{"enabled":true}}' ;;
      *)
        printf 'WRITE UNEXPECTED %s %s\n' "$method" "$path" >>"$d/writes"; return 1 ;;
    esac
  }
  api_probe() {   # METHOD PATH BODY USER PASS
    printf 'WRITE signin %s\n' "$4" >>"$d/writes"
    if [[ "$4" == "$MW_READ_ROLE" ]]; then printf '%s' "$SIGNIN_READ"; else printf '%s' "$SIGNIN_WRITE"; fi
  }
  ADMIN_USER=mifos ADMIN_PASSWORD='a-generated-20-chars' MW_READ_PASSWORD=read-secret MW_WRITE_PASSWORD=write-secret
  eval "$STEP_6A2"
  cat "$d/writes"
  printf 'RETRIES_ON %s\n' "$(sort -n "$d/retries" | paste -sd' ' -)"
  printf 'COMPLETED\n'
)
writes()     { grep '^WRITE ' <<<"$1" | grep -v '^WRITE signin' || true; }
count_of()   { grep -c -- "$2" <<<"$1" || true; }
first_line() { grep -n -- "$2" <<<"$1" | head -1 | cut -d: -f1; }
last_line()  { grep -n -- "$2" <<<"$1" | tail -1 | cut -d: -f1; }

# Nothing in the cell file: the exemptions still happen, and nothing else does.
OUT=$(run_6a2 2>&1)
is "no keys: runs to the end"               "$(count_of "$OUT" '^COMPLETED$')" "1"
is "no keys: nothing fails or is refused"   "$(count_of "$OUT" '^\(FAILURE\|REFUSAL\) ')" "0"
is "no keys: the three accounts are exempted, in one update each" \
   "$(writes "$OUT")" \
   "$(printf 'WRITE user 8 {"passwordNeverExpires":true,"isLoginRetriesEnabled":false}\nWRITE user 9 {"passwordNeverExpires":true,"isLoginRetriesEnabled":false}\nWRITE user 1 {"passwordNeverExpires":true,"isLoginRetriesEnabled":false}')"
is "no keys: no setting is written"         "$(count_of "$OUT" '^WRITE config ')" "0"
is "no keys: lockout is cleared off the write AppUser, staff are untouched" \
   "$(grep '^RETRIES_ON' <<<"$OUT")" "RETRIES_ON 21"
is "no keys: both AppUsers are signed in at the end" "$(count_of "$OUT" '^WRITE signin ')" "2"
is "no keys: the sign-in check is the last thing the step does" \
   "$(grep '^WRITE ' <<<"$OUT" | tail -2 | paste -sd' ' -)" "WRITE signin innbucks-mw-read WRITE signin innbucks-mw-write"

# All three keys: exemptions first, then the settings, then the sweep.
OUT=$(run_6a2 STAFF_LOGIN_MAX_ATTEMPTS=5 STAFF_PASSWORD_MAX_AGE_DAYS=90 STAFF_PASSWORD_HISTORY_COUNT=5 \
              STAFF_LOGIN_LOCKOUT_EXEMPT_USERS=imari-svc 2>&1)
is "all keys: runs to the end, nothing fails" \
   "$(count_of "$OUT" '^COMPLETED$') $(count_of "$OUT" '^\(FAILURE\|REFUSAL\) ')" "1 0"
is "all keys: the three settings are switched on with the file's values" \
   "$(grep '^WRITE config ' <<<"$OUT" | paste -sd' ' -)" \
   'WRITE config max-login-retry-attempts {"enabled":true,"value":5} WRITE config force-password-reset-days {"enabled":true,"value":90} WRITE config password-reuse-check-history-count {"enabled":true,"value":5}'
W=$(writes "$OUT")
is "all keys: every exemption is sent before the first setting" \
   "$( (( $(last_line "$W" 'passwordNeverExpires') < $(first_line "$W" '^WRITE config ') )) && echo before || echo after)" "before"
is "all keys: the sweep comes after the settings" \
   "$( (( $(first_line "$W" '{\"isLoginRetriesEnabled\":true}') > $(last_line "$W" '^WRITE config ') )) && echo after || echo before)" "after"
is "all keys: only staff are swept (not the AppUsers, admin, system or the file's exempt list)" \
   "$(grep -F '{"isLoginRetriesEnabled":true}' <<<"$W" | paste -sd' ' -)" \
   'WRITE user 20 {"isLoginRetriesEnabled":true} WRITE user 21 {"isLoginRetriesEnabled":true}'
is "all keys: lockout ends up on for staff only" "$(grep '^RETRIES_ON' <<<"$OUT")" "RETRIES_ON 20 21"
is "all keys: the log counts the accounts, and how many were new" \
   "$(count_of "$OUT" 'lockout is on for 2 account(s), 1 of them new on this run')" "1"

# A second run changes nothing: no setting is re-sent when it already reads so.
OUT=$(run_6a2 STAFF_LOGIN_MAX_ATTEMPTS=5 LOCKOUT_NOW=5 2>&1)
is "already set: the setting is not written again" "$(count_of "$OUT" '^WRITE config ')" "0"
is "already set: the sweep still runs (new accounts start with lockout off)" \
   "$(count_of "$OUT" '^WRITE user [0-9]* {\"isLoginRetriesEnabled\":true}$')" "3"

# The script never weakens: a setting the console switched on stays as it is.
OUT=$(run_6a2 LOCKOUT_NOW=3 2>&1)
is "console's value: left alone when the key is absent" \
   "$(count_of "$OUT" '^WRITE config ') $(count_of "$OUT" 'left as the console has it (enabled/value: true/3)')" "0 1"
is "console's value: no account's lockout flag is switched on by this run" \
   "$(count_of "$OUT" '{\"isLoginRetriesEnabled\":true}')" "0"

# THE ORDER, when the exemption does not land: nothing is switched on.
for scenario in PARK_USERS=1 REFUSE_USERS=1 DROP_USER=innbucks-mw-write; do
  OUT=$(run_6a2 STAFF_LOGIN_MAX_ATTEMPTS=5 STAFF_PASSWORD_MAX_AGE_DAYS=90 "$scenario" 2>&1)
  is "${scenario}: runs to the end"              "$(count_of "$OUT" '^COMPLETED$')" "1"
  is "${scenario}: no setting is switched on"    "$(count_of "$OUT" '^WRITE config ')" "0"
  is "${scenario}: no account is swept"          "$(count_of "$OUT" '{\"isLoginRetriesEnabled\":true}')" "0"
  is "${scenario}: both settings are reported as NOT switched on" \
     "$(count_of "$OUT" '^FAILURE .* was NOT switched on')" "2"
done
OUT=$(run_6a2 PARK_USERS=1 2>&1)
is "a parked exemption fails the run even with no keys set" "$(count_of "$OUT" '^FAILURE .*maker-checker parked')" "3"

# A value the script will not guess at: refused, and the others still apply.
OUT=$(run_6a2 STAFF_LOGIN_MAX_ATTEMPTS=900 STAFF_PASSWORD_HISTORY_COUNT=5 2>&1)
is "bad value: refused by name"            "$(count_of "$OUT" "^REFUSAL STAFF_LOGIN_MAX_ATTEMPTS='900' is not a whole number from 3 to 10")" "1"
is "bad value: that setting is not written, the valid one is" \
   "$(grep '^WRITE config ' <<<"$OUT")" 'WRITE config password-reuse-check-history-count {"enabled":true,"value":5}'
is "bad value: no sweep without a lockout limit" "$(count_of "$OUT" '{\"isLoginRetriesEnabled\":true}')" "0"

# A setting update that maker-checker parks answers 200: only the read-back shows it.
OUT=$(run_6a2 STAFF_LOGIN_MAX_ATTEMPTS=5 PARK_CONFIG=1 2>&1)
is "parked setting: reported from the read-back" "$(count_of "$OUT" '^FAILURE max-login-retry-attempts reads back as false/5 after being set to 5')" "1"
is "parked setting: no account is swept"         "$(count_of "$OUT" '{\"isLoginRetriesEnabled\":true}')" "0"

# A build before innbucks-cell-8: no lockout to exempt from, or to switch on.
OUT=$(run_6a2 STAFF_LOGIN_MAX_ATTEMPTS=5 STAFF_PASSWORD_HISTORY_COUNT=5 NO_LOCKOUT=1 2>&1)
is "old build: accounts are exempted from expiry only" \
   "$(writes "$OUT" | grep -c '^WRITE user [0-9]* {"passwordNeverExpires":true}$')" "3"
is "old build: the lockout key fails, the other setting applies" \
   "$(count_of "$OUT" '^FAILURE max-login-retry-attempts cannot be read on this build') $(count_of "$OUT" '^WRITE config password-reuse-check-history-count ')" "1 1"

# The sign-in check: a password Fineract wants renewed stops every payment.
OUT=$(run_6a2 'SIGNIN_WRITE=403 {"authenticated":true,"shouldRenewPassword":true}' 2>&1)
is "renewal demanded: fails the run, naming the account" \
   "$(count_of "$OUT" '^FAILURE innbucks-mw-write: Fineract demands a password change')" "1"
OUT=$(run_6a2 'SIGNIN_READ=401 {}' 2>&1)
is "a 401 only warns (the password given to this run may be stale)" \
   "$(count_of "$OUT" '^FAILURE ') $(count_of "$OUT" 'WARN: innbucks-mw-read: Fineract refused the password given to this run')" "0 1"
OUT=$(run_6a2 'SIGNIN_READ=200 {"authenticated":true,"base64EncodedAuthenticationKey":"c2VjcmV0"}' 2>&1)
is "the sign-in answer, which echoes the credentials, is never printed" "$(count_of "$OUT" 'c2VjcmV0')" "0"
is "nor is either password" "$(count_of "$OUT" 'read-secret\|write-secret')" "0"

# The setting this step does NOT manage, and warns about.
OUT=$(run_6a2 FIRST_LOGIN_ON=1 2>&1)
is "first-login reset on: warned, never written" \
   "$(count_of "$OUT" 'WARN: force-password-reset-on-first-login is ON') $(count_of "$OUT" '^WRITE config ')" "1 0"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
