#!/usr/bin/env bash
#
# setup_encrypt_creds.sh
# ---------------------------------------------------------------------------
# ONE-TIME SETUP SCRIPT (run interactively, once, by an admin).
# Safe to re-run if you need to update the stored credentials.
#
# Purpose: replace the plaintext ".oracle_creds" file (ora_user / ora_pass /
# ora_db / ora_db_srv) used by DB scripts with an ENCRYPTED credentials file,
# so that:
#   - No plaintext password is ever stored on disk.
#   - Any script that needs a DB connection (via run_sql_secure.sh) can run
#     completely unattended (cron), without anyone typing a password.
#
# How it works:
#   1. You are prompted ONCE for the DB password (hidden input, not echoed).
#   2. A random 256-bit master key is generated and stored in a key file
#      (.cleanup.key) readable ONLY by the service account (chmod 400).
#      If a key file already exists, it is reused (existing ciphertext
#      created with it remains valid).
#   3. The credentials (user/pass/host/service) are encrypted with AES-256-CBC
#      using that key, and written to .oracle_creds.enc (chmod 400).
#   4. The original plaintext .oracle_creds (if any) is securely removed.
#
# Re-running this script (e.g. to fix a typo or rotate the password) is
# supported: any existing .oracle_creds.enc is temporarily made writable,
# overwritten, and re-locked to chmod 400 automatically.
#
# IMPORTANT: BASE_DIR below MUST be set to the exact same path as BASE_DIR
# in run_sql_secure.sh. These two scripts must always agree on where the
# encrypted credentials live - if they point to different folders, the
# credentials will be created in one place and never found in the other.
#
# Usage (run once, as the account that will later run scheduled DB scripts):
#   chmod 700 setup_encrypt_creds.sh
#   ./setup_encrypt_creds.sh              # uses BASE_DIR below
#   ./setup_encrypt_creds.sh /some/path   # optional: override BASE_DIR for this run only
# ---------------------------------------------------------------------------

set -euo pipefail
set +o history

# ============================ EDIT THIS ======================================
# This MUST be identical to the BASE_DIR value configured in run_sql_secure.sh
BASE_DIR="./"
# =============================================================================

TARGET_DIR="${1:-$BASE_DIR}"              # directory where creds file will live
CREDS_ENC_FILE="${TARGET_DIR}/.oracle_creds.enc"
KEY_FILE="${TARGET_DIR}/.cleanup.key"
PLAINTEXT_CREDS="${TARGET_DIR}/.oracle_creds"   # old plaintext file, if migrating

# --- Fail fast with a clear message if a placeholder path was pasted in by
#     mistake, or the target directory doesn't actually exist. ---
if [[ "$TARGET_DIR" == *"shared-drive.location"* ]]; then
    echo "ERROR: BASE_DIR has not been configured. Edit the BASE_DIR line near" >&2
    echo "the top of $(basename "$0") - it must match BASE_DIR in run_sql_secure.sh" >&2
    echo "exactly (e.g. /firco_app/screeningpreparation/shared/work/db)." >&2
    exit 1
fi
if [[ ! -d "$TARGET_DIR" ]]; then
    echo "ERROR: Target directory does not exist: $TARGET_DIR" >&2
    echo "Create it first, or pass the correct path as an argument to this script." >&2
    exit 1
fi

echo "Credentials will be stored in: $TARGET_DIR"

echo "=== Secure DB Credentials Setup ==="
echo

read -r -p "Oracle username [ora_user]: " ORA_USER
read -r -p "Oracle DB host [ora_db]: " ORA_DB
read -r -p "Oracle service name [ora_db_srv]: " ORA_DB_SRV
read -r -s -p "Oracle password [ora_pass] (hidden): " ORA_PASS
echo

# 1. Generate a random 256-bit key (base64-encoded) - only if one doesn't exist yet
if [[ -f "$KEY_FILE" ]]; then
    echo "Key file already exists at $KEY_FILE - reusing it."
else
    openssl rand -base64 32 > "$KEY_FILE"
    chmod 400 "$KEY_FILE"
    echo "Generated new master key: $KEY_FILE (chmod 400)"
fi

# 2. If an encrypted credentials file already exists (e.g. from a previous
#    run), temporarily restore write permission so it can be safely
#    overwritten. Without this, a chmod 400 file cannot be re-written even
#    by its own owner, which previously caused a "Permission denied" error
#    when re-running this script to fix/update credentials.
if [[ -f "$CREDS_ENC_FILE" ]]; then
    chmod 600 "$CREDS_ENC_FILE"
    echo "Existing $CREDS_ENC_FILE found - it will be overwritten."
fi

# 3. Build the plaintext credentials block in memory only, then encrypt it directly
#    (piped straight into openssl - never written unencrypted to disk)
CREDS_PLAINTEXT="ora_user=${ORA_USER}
ora_pass=${ORA_PASS}
ora_db=${ORA_DB}
ora_db_srv=${ORA_DB_SRV}"

echo "$CREDS_PLAINTEXT" | openssl enc -aes-256-cbc -pbkdf2 -salt \
    -pass file:"$KEY_FILE" -out "$CREDS_ENC_FILE"

chmod 400 "$CREDS_ENC_FILE"
unset CREDS_PLAINTEXT ORA_PASS ORA_USER ORA_DB ORA_DB_SRV

echo "Encrypted credentials written to: $CREDS_ENC_FILE (chmod 400)"

# 4. Securely remove any old plaintext creds file
if [[ -f "$PLAINTEXT_CREDS" ]]; then
    shred -u "$PLAINTEXT_CREDS" 2>/dev/null || rm -f "$PLAINTEXT_CREDS"
    echo "Old plaintext file $PLAINTEXT_CREDS securely deleted."
fi

echo
echo "Setup complete. Any script using run_sql_secure.sh will now decrypt"
echo "these credentials automatically at runtime - no typing needed."
echo
echo "IMPORTANT: back up $KEY_FILE somewhere safe (e.g., a password manager"
echo "or vault). If it is lost, $CREDS_ENC_FILE cannot be decrypted and this"
echo "setup must be repeated."
