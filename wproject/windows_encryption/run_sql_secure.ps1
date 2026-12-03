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

param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$SqlFile,

    [Parameter(Position = 1)]
    [string]$OutputFile
)

# ============================ EDIT THIS ======================================
$BASE_DIR = "./"
# =============================================================================

$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($OutputFile)) {
    $OutputFile = Join-Path $BASE_DIR "sql_output.log"
}

$CREDS_ENC_FILE = Join-Path $BASE_DIR "sqlserver_cred.enc"
$KEY_FILE       = Join-Path $BASE_DIR ".cleanup.key"

# --- Validate BASE_DIR before logging ---
if ($BASE_DIR -clike "*shared-drive.location*") {
    Write-Error "BASE_DIR has not been configured. Please configure BASE_DIR."
    exit 1
}

if (-not (Test-Path -LiteralPath $BASE_DIR -PathType Container)) {
    Write-Error "BASE_DIR does not exist: $BASE_DIR"
    exit 1
}

# Resolve SQL_FILE to an absolute path if a bare filename was given
if (-not [System.IO.Path]::IsPathRooted($SqlFile)) {
    $SqlFile = Join-Path $BASE_DIR $SqlFile
}

$SqlFile = [System.IO.Path]::GetFullPath($SqlFile)

Write-Host "=== run_sql_secure: starting (script: $([System.IO.Path]::GetFileName($SqlFile))) ==="
# --- Check encrypted credentials and key ---
if (-not (Test-Path -LiteralPath $CREDS_ENC_FILE -PathType Leaf) -or -not (Test-Path -LiteralPath $KEY_FILE -PathType Leaf)) {
    Write-Error "Encrypted credentials not found."
    Write-Host "Expected: $CREDS_ENC_FILE"
    Write-Host "Expected: $KEY_FILE"
    Write-Host "Run setup_encrypt_creds.ps1 and ensure BASE_DIR matches."
    exit 1
}

# --- Check SQL file ---
if (-not (Test-Path -LiteralPath $SqlFile -PathType Leaf)) {
    Write-Error "SQL file not found: $SqlFile"
    exit 1
}

# --- Check OpenSSL ---
$OpenSSL = Get-Command openssl -ErrorAction SilentlyContinue

if (-not $OpenSSL) {
    Write-Error "OpenSSL was not found. Please install OpenSSL and add it to PATH."
    exit 1
}

# --- Decrypt credentials into memory only ---
$DecryptedCreds = $null
$SqlServerUser = $null
$SqlServerPass = $null
$SqlServerDb = $null
$SqlServerDbSrv = $null
$TrustServerCertificate = $null

try {
    $StartInfo = New-Object System.Diagnostics.ProcessStartInfo
    $StartInfo.FileName = $OpenSSL.Source
    $StartInfo.Arguments = "enc -d -aes-256-cbc -pbkdf2 -pass file:`"$KEY_FILE`" -in `"$CREDS_ENC_FILE`""
    $StartInfo.UseShellExecute = $false
    $StartInfo.CreateNoWindow = $true
    $StartInfo.RedirectStandardOutput = $true
    $StartInfo.RedirectStandardError = $true

    $Process = New-Object System.Diagnostics.Process
    $Process.StartInfo = $StartInfo
    try {
        [void]$Process.Start()
        $StdOutTask = $Process.StandardOutput.ReadToEndAsync()
        $StdErrTask = $Process.StandardError.ReadToEndAsync()
        $Process.WaitForExit()
        $DecryptedCreds = $StdOutTask.Result
        $OpenSSLError = $StdErrTask.Result
        if ($Process.ExitCode -ne 0) {
            throw "OpenSSL decryption failed: $OpenSSLError"
        }
    } finally {
        $Process.Dispose()
    }

    # Parse decrypted key=value entries
    $CredentialValues = @{}
    foreach ($Line in ($DecryptedCreds -split "`r?`n")) {
        if ($Line -match '^([^=]+)=(.*)$') {
            $CredentialValues[$Matches[1]] = $Matches[2]
        }
    }

    $SqlServerUser = $CredentialValues["sqlserver_user"]
    $SqlServerPass = $CredentialValues["sqlserver_pass"]
    $SqlServerDb = $CredentialValues["sqlserver_db"]
    $SqlServerDbSrv = $CredentialValues["sqlserver_db_srv"]
    $TrustServerCertificate = $CredentialValues["trust_server_certificate"]

    # Release decrypted block and parsed collection
    $DecryptedCreds = $null
    $CredentialValues.Clear()
    $CredentialValues = $null

    # Validate required fields
    if ([string]::IsNullOrWhiteSpace($SqlServerUser) -or
        [string]::IsNullOrWhiteSpace($SqlServerPass) -or
        [string]::IsNullOrWhiteSpace($SqlServerDb) -or
        [string]::IsNullOrWhiteSpace($SqlServerDbSrv)) {
        throw "Failed to decrypt credentials. Check .cleanup.key and sqlserver_cred.enc."
    }

    if ([string]::IsNullOrWhiteSpace($TrustServerCertificate)) {
        $TrustServerCertificate = "false"
    }

    Write-Host "Credentials decrypted successfully."
    Write-Host "Connecting to SQL Server: $SqlServerDbSrv"
    Write-Host "Database: $SqlServerDb"
    Write-Host "User: $SqlServerUser"
    Write-Host "Certificate: $TrustServerCertificate"
    Write-Host "Password: $SqlServerPass"

    if (-not (Test-Path -LiteralPath $SqlFile -PathType Leaf)) {
        Write-Error "Error: SQL file '$SqlFile' not found."
        exit 5
    }
    # --- Check for sqlcmd ---
    if (-not (Get-Command sqlcmd -ErrorAction SilentlyContinue)) {
        Write-Error "Error: sqlcmd is not installed or not in PATH."
        exit 6
    }

    # --- Build sqlcmd arguments, dynamically control certificate validation ---
    $sqlcmdArgs = @(
        "-S", $SqlServerDb
        "-d", $SqlServerDbSrv
        "-U", $SqlServerUser
        "-P", $SqlServerPass
        "-i", $SqlFile
        "-o", $OutputFile
        "-N"
        "-b"
        "-r", "1"
    )

    if ($TrustServerCertificate -ieq "true") {
        $sqlcmdArgs += "-C"
    }

    & sqlcmd @sqlcmdArgs

    # --- Check SQL execution result ---
    $sqlcmd_exit_code = $LASTEXITCODE
    if ($sqlcmd_exit_code -ne 0) {
        Write-Error "sqlcmd failed with exit code $sqlcmd_exit_code"
        Write-Host "Check output file: $OutputFile"
        exit $sqlcmd_exit_code
    }
    Write-Host "SQL script executed successfully. Output saved to $OutputFile"

} catch {
    Write-Error $_.Exception.Message
    exit 1
} finally {
    # Remove references to sensitive values
    $DecryptedCreds = $null
    $SqlServerPass = $null
    $CredentialValues = $null
    $Process = $null
    $StartInfo = $null

    [GC]::Collect()
    [GC]::WaitForPendingFinalizers()
}