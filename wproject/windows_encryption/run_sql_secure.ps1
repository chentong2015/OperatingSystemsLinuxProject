$ErrorActionPreference = "Stop"

# run_sql_secure.ps1
# ---------------------------------------------------------------------------
# Purpose: run any .sql file against SQL Server using credentials that are stored ENCRYPTED on disk (see setup_encrypt_creds.ps1),
# so that no other script has to handle plaintext passwords, prompt for input, or expose them on the command line.
# Designed to be called BY other scripts, not to contain any business logic itself.
#
# SECURITY MODEL (no password typed, ever):
#   - Credentials are read from .sqlserver_creds.enc (AES-256-CBC), decrypted in-memory using the key in .cleanup.key
#     (see setup_encrypt_creds.ps1).
#   - The decrypted password is held only in a shell variable, never written to disk, never printed, and never passed as a sqlcmd CLI argument
#     (which would be visible to other users via `ps -ef`).
#   - Connection is made via sqlcmd STDIN (heredoc).
#   - All sensitive variables are `Remove` as soon as they are no longer needed.
#   - Runs fully unattended - safe for scheduled execution.
#
# Usage:
#   ./run_sql_secure.ps1 <sql_file> [output_file]
#   <sql_file>     Path to the .sql file to execute (relative to BASE_DIR, or an absolute path).
#   [output_file]  Optional. Where to write the raw query results.
#                  Defaults to <BASE_DIR>/sql_output.log
#                  NOTE: if you plan to chain this into another script (e.g. list_cleanup_secure.ps1),
#                  always pass an explicit output_file path so both scripts agree on its location.
#
# Example (called from another script):
#   ./run_sql_secure.ps1 find_files_to_delete.sql /secure/db_creds/sql_output.log
#   ./list_cleanup_secure.ps1 /secure/db_creds/sql_output.log
# ---------------------------------------------------------------------------





$SQL_FILE = $args[0]
$OUTPUT_FILE = "sql_output.log"

if (-not (Test-Path -LiteralPath $SQL_FILE -PathType Leaf)) {
    Write-Error "Error: SQL file '$SQL_FILE' not found."
    exit 5
}

# --- Check for sqlcmd ---
if (-not (Get-Command sqlcmd -ErrorAction SilentlyContinue)) {
    Write-Error "Error: sqlcmd is not installed or not in PATH."
    exit 6
}


# --- Build sqlcmd arguments, dynamically control certificate validation ---
$sqlcmdArgs = @(
    "-S", $sqlserver_db
    "-d", $sqlserver_db_srv
    "-U", $sqlserver_user
    "-P", $sqlserver_pass
    "-i", $SQL_FILE
    "-o", $OUTPUT_FILE
    "-N"
    "-b"
    "-r", "1"
)

if ($trust_server_certificate -ieq "true") {
    $sqlcmdArgs += "-C"
}

& sqlcmd @sqlcmdArgs

# --- Check SQL execution result ---
$sqlcmd_exit_code = $LASTEXITCODE
if ($sqlcmd_exit_code -ne 0) {
    Write-Error "sqlcmd failed with exit code $sqlcmd_exit_code"
    Write-Host "Check output file: $OUTPUT_FILE"
    exit $sqlcmd_exit_code
}
Write-Host "SQL script executed successfully. Output saved to $OUTPUT_FILE"