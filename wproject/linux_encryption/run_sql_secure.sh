#!/usr/bin/env bash
#
# run_sql_secure.sh
# ---------------------------------------------------------------------------
# GENERIC SECURE SQL*PLUS WRAPPER
#
# Purpose: run any .sql file against Oracle using credentials that are stored
# ENCRYPTED on disk (see setup_encrypt_creds.sh), so that no other script has
# to handle plaintext passwords, prompt for input, or expose them on the
# command line. Designed to be called BY other scripts, not to contain any
# business logic itself.
#
# SECURITY MODEL (no password typed, ever):
#   - Credentials are read from .oracle_creds.enc (AES-256-CBC), decrypted
#     in-memory using the key in .cleanup.key (see setup_encrypt_creds.sh).
#   - The decrypted password is held only in a shell variable, never written
#     to disk, never printed, and never passed as a sqlplus CLI argument
#     (which would be visible to other users via `ps -ef`).
#   - Connection is made via sqlplus STDIN (heredoc).
#   - All sensitive variables are `unset` as soon as they are no longer needed.
#   - Runs fully unattended - safe for cron / scheduled execution.
#
# Usage:
#   ./run_sql_secure.sh <sql_file> [output_file]
#
#   <sql_file>     Path to the .sql file to execute (relative to BASE_DIR,
#                   or an absolute path).
#   [output_file]  Optional. Where to write the raw query results.
#                   Defaults to <BASE_DIR>/sql_output.log
#                   NOTE: if you plan to chain this into another script
#                   (e.g. delete_flagged_files.sh), always pass an explicit
#                   output_file path so both scripts agree on its location.
#
# Exit codes:
#   0  = connection + query succeeded (results written to output_file)
#   1  = missing credentials / decryption failure / SQL file not found
#   2  = DB connection or query failed (see output_file / run log)
#
# Example (called from another script):
#   ./run_sql_secure.sh find_files_to_delete.sql /secure/db_creds/sql_output.log
#   if [[ $? -eq 0 ]]; then
#       ./delete_flagged_files.sh /secure/db_creds/sql_output.log
#   fi
# ---------------------------------------------------------------------------

set -euo pipefail
set +o history

# ============================ EDIT THIS ======================================
BASE_DIR="./"
ORA_PORT="1521"     # Oracle listener port - matches the proven-working connect
                     # string format (//host:port/service). Only change this if
                     # your environment uses a non-default listener port.
# =============================================================================

SQL_FILE="${1:?Usage: $(basename "$0") <sql_file.sql> [output_file]}"
OUTPUT_FILE="${2:-${BASE_DIR}/sql_output.log}"
CREDS_ENC_FILE="${BASE_DIR}/.oracle_creds.enc"
KEY_FILE="${BASE_DIR}/.cleanup.key"
RUN_LOG="${BASE_DIR}/sql_connect_run.log"      # timestamped connection/audit log

# --- Fail fast with a clear message if BASE_DIR was never configured, or
#     points to a folder that doesn't actually exist. This must run BEFORE
#     any logging is attempted, since logging itself writes into BASE_DIR. ---
if [[ "$BASE_DIR" == *"shared-drive.location"* ]]; then
    echo "ERROR: BASE_DIR has not been configured. Edit the BASE_DIR line near" >&2
    echo "the top of $(basename "$0") and set it to your actual shared-drive path" >&2
    echo "(e.g. /firco_app/screeningpreparation/shared/work/db), then run this script again." >&2
    exit 1
fi
if [[ ! -d "$BASE_DIR" ]]; then
    echo "ERROR: BASE_DIR does not exist: $BASE_DIR" >&2
    echo "Create this directory, or correct the BASE_DIR path in $(basename "$0"), then try again." >&2
    exit 1
fi

# log(): always prints to stderr (so the user sees it no matter what), and
# best-effort appends to the run log file. Deliberately does NOT pipe through
# `tee` here - under `set -o pipefail`, a tee failure (e.g. bad path) would
# otherwise silently kill the whole script via `set -e`, producing confusing,
# inconsistent behavior between runs instead of a clear error.
log() {
    local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $1"
    echo "$msg" >&2
    echo "$msg" >> "$RUN_LOG" 2>/dev/null || true
}

# Resolve SQL_FILE to an absolute path if a bare filename was given
if [[ "$SQL_FILE" != /* ]]; then
    SQL_FILE="${BASE_DIR}/${SQL_FILE}"
fi

log "=== run_sql_secure: starting (script: $(basename "$SQL_FILE")) ==="

if [[ ! -f "$CREDS_ENC_FILE" || ! -f "$KEY_FILE" ]]; then
    log "ERROR: Encrypted credentials not found."
    log "Expected: $CREDS_ENC_FILE"
    log "Expected: $KEY_FILE"
    log "Run setup_encrypt_creds.sh and make sure its BASE_DIR matches this script's BASE_DIR ($BASE_DIR) exactly."
    exit 1
fi

if [[ ! -f "$SQL_FILE" ]]; then
    log "ERROR: SQL file not found: $SQL_FILE"
    exit 1
fi

# 1. Decrypt credentials into memory only (never written to disk in plaintext)
DECRYPTED_CREDS=$(openssl enc -d -aes-256-cbc -pbkdf2 -pass file:"$KEY_FILE" -in "$CREDS_ENC_FILE")

ora_user=$(echo "$DECRYPTED_CREDS" | grep '^ora_user=' | cut -d'=' -f2-)
ora_pass=$(echo "$DECRYPTED_CREDS" | grep '^ora_pass=' | cut -d'=' -f2-)
ora_db=$(echo "$DECRYPTED_CREDS" | grep '^ora_db=' | cut -d'=' -f2-)
ora_db_srv=$(echo "$DECRYPTED_CREDS" | grep '^ora_db_srv=' | cut -d'=' -f2-)
unset DECRYPTED_CREDS

if [[ -z "$ora_user" || -z "$ora_pass" || -z "$ora_db" || -z "$ora_db_srv" ]]; then
    log "ERROR: Failed to decrypt credentials (check key file / .oracle_creds.enc)."
    unset ora_user ora_pass ora_db ora_db_srv
    exit 1
fi

log "Credentials decrypted successfully. Connecting to ${ora_db}:${ORA_PORT}/${ora_db_srv} as ${ora_user}..."

# 2. Connect to Oracle via sqlplus STDIN (heredoc) - password never appears as
#    a CLI argument, never echoed, never logged.
#    Connect string uses the //host:port/service EasyConnect format, matching
#    the proven-working format already used in production for this environment.
#    A unique marker line lets us reliably detect success vs. failure below,
#    without ever printing the password itself.
set +e
sqlplus -s /nolog > "$OUTPUT_FILE" <<SQL
WHENEVER SQLERROR EXIT SQL.SQLCODE
connect ${ora_user}/${ora_pass}@//${ora_db}:${ORA_PORT}/${ora_db_srv}
SET PAGESIZE 0
SET FEEDBACK OFF
SET HEADING OFF
SET ECHO OFF
SET VERIFY OFF
PROMPT ___CONNECT_OK___
@${SQL_FILE}
EXIT
SQL
SQLPLUS_EXIT_CODE=$?
set -e

# 3. Scrub credentials from memory immediately after the DB session ends
unset ora_user ora_pass ora_db ora_db_srv

# 4. Explicitly verify the connection actually succeeded (don't just assume it
#    did because sqlplus returned - a bad password/host can still exit 0 in
#    some cases, so we check both the exit code AND the marker/ORA- errors).
if [[ $SQLPLUS_EXIT_CODE -ne 0 ]] || ! grep -q "___CONNECT_OK___" "$OUTPUT_FILE" || grep -q "^ORA-" "$OUTPUT_FILE"; then
    log "ERROR: Database connection or query FAILED (sqlplus exit code: $SQLPLUS_EXIT_CODE)."
    log "First error line: $(grep -m1 '^ORA-' "$OUTPUT_FILE" 2>/dev/null || echo 'see '"$OUTPUT_FILE"' for details')"
    exit 2
fi

# Strip the marker line so callers only see actual query results
sed -i '/___CONNECT_OK___/d' "$OUTPUT_FILE"

ROWCOUNT=$(grep -cve '^\s*$' "$OUTPUT_FILE" || true)
log "Connection + query SUCCEEDED - ${ROWCOUNT} row(s) returned. Results written to: $OUTPUT_FILE"

exit 0
