# Encrypt-credentials.ps1
# ---------------------------------------------------------------------------
# ONE-TIME SETUP SCRIPT (run interactively, once, by an admin).
# Safe to re-run if you need to update the stored credentials.
#
# Purpose: replace the plaintext ".sqlserver_creds" file (sqlserver_user / sqlserver_pass / sqlserver_db / sqlserver_db_srv)
# used by DB scripts with an ENCRYPTED credentials file, so that:
#   - No plaintext password is ever stored on disk.
#   - Any script that needs a DB connection (via run_sql_secure.sh) can run
#     completely unattended (cron), without anyone typing a password.
#
# How it works:
#   1. You are prompted ONCE for the DB password (hidden input, not echoed).
#   2. A random 256-bit master key is generated and stored in a key file
#      (.cleanup.key) readable ONLY by the service account (chmod 400).
#      If a key file already exists, it is reused (existing ciphertext created with it remains valid).
#   3. The credentials (user / pass / host / service) are encrypted with AES-256-CBC
#      using that key, and written to .sqlserver_creds.enc (chmod 400).
#   4. The original plaintext .sqlserver_creds (if any) is securely removed.
#
# Re-running this script (e.g. to fix a typo or rotate the password) is
# supported: any existing .sqlserver_creds.enc is temporarily made writable,
# overwritten, and re-locked to chmod 400 automatically.
#
# IMPORTANT: BASE_DIR below MUST be set to the exact same path as BASE_DIR in run_sql_secure.ps1.
# These two scripts must always agree on where the encrypted credentials live.
# If they point to different folders, the credentials will be created in one place and never found in the other.
#
#
# Usage (Step #1):
# Run once, as the account that will later run scheduled DB scripts:
#   ./Encrypt-credentials.ps1              # uses BASE_DIR below
#   ./Encrypt-credentials.ps1 /some/path   # optional: override BASE_DIR for this run only
# ----------------------------------------------------------------------------------------

param(
    [string]$TargetDir
)
$ErrorActionPreference = "Stop"

# ============================ EDIT THIS ======================================
# This MUST be identical to the BASE_DIR value configured in run_sql_secure.ps1
$BASE_DIR = "./"
# =============================================================================

# Bash equivalent: TARGET_DIR="${1:-$BASE_DIR}"
if ([string]::IsNullOrEmpty($TargetDir)) {
    $TargetDir = $BASE_DIR
}

$CREDS_ENC_FILE = Join-Path $TargetDir "sqlserver_cred.enc"
$KEY_FILE = Join-Path $TargetDir ".cleanup.key"
$PLAINTEXT_CREDS = Join-Path $TargetDir "sqlserver_cred"


# Check whether OpenSSL is installed and available in PATH.
$OpenSSLCommand = Get-Command openssl -CommandType Application -ErrorAction SilentlyContinue
if ($null -eq $OpenSSLCommand) {
    Write-Host ""
    Write-Host "ERROR: OpenSSL is not installed or not found in PATH."
    Write-Host "Please install OpenSSL and add its installation directory to the PATH environment variable."
    Write-Host "Download: https://slproweb.com/products/Win32OpenSSL.html"
    exit 1
}

# ============================================================================
# Helper 1: Detect operating system
# Compatible with Windows PowerShell 5.1 and PowerShell 7
# ============================================================================
function Test-IsWindows {
    return ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT)
}

# ============================================================================
# Helper 2: Convert arguments to Windows command-line format
# Compatible with Windows PowerShell 5.1 and PowerShell 7
# ============================================================================
function ConvertTo-WindowsArgument {
    param(
        [AllowNull()]
        [string]$Argument
    )

    if ($null -eq $Argument -or $Argument.Length -eq 0) {
        return '""'
    }
    if ($Argument -notmatch '[\s"]') {
        return $Argument
    }

    $Builder = New-Object System.Text.StringBuilder
    [void]$Builder.Append('"')
    $Backslashes = 0

    foreach ($Character in $Argument.ToCharArray()) {
        if ($Character -eq '\') {
            $Backslashes++
        } elseif ($Character -eq '"') {
            if ($Backslashes -gt 0) {
                [void]$Builder.Append(('\' * (2 * $Backslashes)))
            }

            [void]$Builder.Append('\')
            [void]$Builder.Append('"')
            $Backslashes = 0
        } else {
            if ($Backslashes -gt 0) {
                [void]$Builder.Append(('\' * $Backslashes))
                $Backslashes = 0
            }
            [void]$Builder.Append($Character)
        }
    }

    if ($Backslashes -gt 0) {
        [void]$Builder.Append(('\' * (2 * $Backslashes)))
    }
    [void]$Builder.Append('"')
    return $Builder.ToString()
}

# ============================================================================
# Helper 3: Restrict file permissions
# Windows:
#   ReadOnly  -> Current user read-only
#   ReadWrite -> Current user full control
# ============================================================================
function Set-PrivateFilePermission {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,
        [ValidateSet("ReadOnly", "ReadWrite")]
        [string]$Mode = "ReadOnly"
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "File not found: $Path"
    }

    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        $CurrentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        $Sections = [System.Security.AccessControl.AccessControlSections]::Access
        $Acl = [System.IO.File]::GetAccessControl($Path, $Sections)
        $Acl.SetAccessRuleProtection($true, $false)

        foreach ($Rule in @($Acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))) {
            [void]$Acl.RemoveAccessRuleSpecific($Rule)
        }

        if ($Mode -eq "ReadOnly") {
            $Rights = [System.Security.AccessControl.FileSystemRights]::Read `
                -bor [System.Security.AccessControl.FileSystemRights]::Delete
        } else {
            $Rights = [System.Security.AccessControl.FileSystemRights]::FullControl
        }

        $Rule = New-Object System.Security.AccessControl.FileSystemAccessRule($CurrentUser, $Rights,
        [System.Security.AccessControl.AccessControlType]::Allow)
        [void]$Acl.AddAccessRule($Rule)
        [System.IO.File]::SetAccessControl($Path, $Acl)
    } else {
        if ($Mode -eq "ReadOnly") {
            & chmod 400 -- $Path
        } else {
            & chmod 600 -- $Path
        }
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to set file permissions: $Path"
        }
    }
}

# ============================================================================
# Helper 4: Execute OpenSSL
# Compatible with Windows PowerShell 5.1 and PowerShell 7
# UTF-8 input is written directly to StandardInput.BaseStream.
# Passwords are NOT passed through command-line arguments.
# ============================================================================
function Invoke-OpenSSL {
    param(
        [string[]]$Arguments,
        [string]$InputText = ""
    )
    $StartInfo = New-Object System.Diagnostics.ProcessStartInfo

    $StartInfo.FileName = "openssl"
    $StartInfo.UseShellExecute = $false
    $StartInfo.CreateNoWindow = $true
    $StartInfo.RedirectStandardInput = $true
    $StartInfo.RedirectStandardOutput = $true
    $StartInfo.RedirectStandardError = $true

    # Use the same argument handling for PowerShell 5.1 and 7.
    $QuotedArguments = @(
    foreach ($Argument in $Arguments) {
        ConvertTo-WindowsArgument -Argument $Argument
    }
    )

    $StartInfo.Arguments = $QuotedArguments -join ' '
    $Process = New-Object System.Diagnostics.Process
    $Process.StartInfo = $StartInfo

    try {
        if (-not $Process.Start()) {
            throw "Failed to start OpenSSL."
        }
        # Read stdout and stderr asynchronously to avoid pipe deadlocks.
        $StdOutTask = $Process.StandardOutput.ReadToEndAsync()
        $StdErrTask = $Process.StandardError.ReadToEndAsync()

        # Write UTF-8 bytes directly to OpenSSL stdin.
        if ($InputText.Length -gt 0) {
            $InputBytes = [System.Text.Encoding]::UTF8.GetBytes($InputText)
            $Process.StandardInput.BaseStream.Write($InputBytes, 0, $InputBytes.Length)
        }

        $Process.StandardInput.Close()
        $Process.WaitForExit()
        $StdOut = $StdOutTask.GetAwaiter().GetResult()
        $StdErr = $StdErrTask.GetAwaiter().GetResult()
        if ($Process.ExitCode -ne 0) {
            throw "OpenSSL failed: $StdErr"
        }

        return $StdOut
    } finally {
        if ($null -ne $Process) {
            $Process.Dispose()
        }
    }
}


if ($TargetDir -like "*shared-drive.location*") {
    [Console]::Error.WriteLine("ERROR: BASE_DIR has not been configured. Edit the BASE_DIR line near")
    [Console]::Error.WriteLine("It must match BASE_DIR in run_sql_secure.ps1 exactly")
    exit 1
}

if (-not (Test-Path -LiteralPath $TargetDir -PathType Container)) {
    [Console]::Error.WriteLine("ERROR: Target directory does not exist: $TargetDir")
    [Console]::Error.WriteLine("Create it first, or pass the correct path as an argument to this script.")
    exit 1
}

Write-Host "Credentials will be stored in: $TargetDir"
Write-Host ""
Write-Host "=== Secure SQL Server Credentials Setup ==="
Write-Host ""

# ============================================================================
# Read SQL Server connection information
# ============================================================================
$SQLSERVER_USER = $null
$SQLSERVER_DB = $null
$SQLSERVER_DB_SRV = $null
$SQLSERVER_PASS = $null
$SQLSERVER_PASS_SECURE = $null
$TRUST_SERVER_CERTIFICATE = $null
$CREDS_PLAINTEXT = $null

try {
    $SQLSERVER_USER = Read-Host "SQL Server username [sqlserver_user]"
    $SQLSERVER_PASS_SECURE = Read-Host "SQL Server password (hidden) [sqlserver_pass] " -AsSecureString
    $SQLSERVER_DB = Read-Host "SQL Server host,port [sqlserver_db]"
    $SQLSERVER_DB_SRV = Read-Host "SQL Server service [sqlserver_db_srv]"
    $TRUST_SERVER_CERTIFICATE = Read-Host "Trust server certificate (true or false) [trust_server_certificate]"

    # Convert SecureString to plaintext only in memory.
    $BSTR = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($SQLSERVER_PASS_SECURE)
    try {
        $SQLSERVER_PASS = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($BSTR)
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($BSTR)
    }

    # ========================================================================
    # 1. Generate a random 256-bit key (base64-encoded)
    # Only generate if one doesn't exist yet.
    # ========================================================================
    if (Test-Path -LiteralPath $KEY_FILE -PathType Leaf) {
        Write-Host "Key file already exists at $KEY_FILE - reusing it."
    } else {
        $KeyContent = Invoke-OpenSSL -Arguments @("rand", "-base64", "32")

        [System.IO.File]::WriteAllText($KEY_FILE, $KeyContent.Trim() + "`n", [System.Text.Encoding]::ASCII)
        Set-PrivateFilePermission -Path $KEY_FILE -Mode ReadOnly
        Write-Host "Generated new master key: $KEY_FILE (owner-only permissions)"
    }

    # ========================================================================
    # 2. Prepare existing encrypted credentials file for overwriting.
    # ========================================================================
    if (Test-Path -LiteralPath $CREDS_ENC_FILE -PathType Leaf) {
        Set-PrivateFilePermission -Path $CREDS_ENC_FILE -Mode ReadWrite
        Write-Host "Existing $CREDS_ENC_FILE found - it will be overwritten."
    } else {
        # Create the file first, so its ACL can be restricted before encryption.
        [System.IO.File]::WriteAllBytes(
                $CREDS_ENC_FILE,
                [byte[]]@()
        )
        Set-PrivateFilePermission -Path $CREDS_ENC_FILE -Mode ReadWrite
    }

    # ========================================================================
    # 3. Build plaintext credentials in memory only.
    # Encrypt directly through OpenSSL stdin.
    # Never write plaintext credentials to disk.
    # ========================================================================
    $CREDS_PLAINTEXT = @"
sqlserver_user=$SQLSERVER_USER
sqlserver_pass=$SQLSERVER_PASS
sqlserver_db=$SQLSERVER_DB
sqlserver_db_srv=$SQLSERVER_DB_SRV
trust_server_certificate=$TRUST_SERVER_CERTIFICATE
"@

    $null = Invoke-OpenSSL `
        -Arguments @(
        "enc",
        "-aes-256-cbc",
        "-pbkdf2",
        "-salt",
        "-pass", "file:$KEY_FILE",
        "-out", $CREDS_ENC_FILE
    ) `
    -InputText $CREDS_PLAINTEXT

    # Restore read-only permissions.
    Set-PrivateFilePermission -Path $CREDS_ENC_FILE -Mode ReadOnly
    Write-Host "Encrypted credentials written to: $CREDS_ENC_FILE (owner-only permissions)"

    # ========================================================================
    # 4. Remove old plaintext credentials file.
    # ========================================================================
    if (Test-Path -LiteralPath $PLAINTEXT_CREDS -PathType Leaf) {
        if (Test-IsWindows) {
            # Windows Remove-Item does not guarantee physical data erasure.
            Remove-Item -LiteralPath $PLAINTEXT_CREDS -Force
        } else {
            # Use shred where available.
            & shred -u $PLAINTEXT_CREDS 2>$null
            if ($LASTEXITCODE -ne 0) {
                Remove-Item -LiteralPath $PLAINTEXT_CREDS -Force
            }
        }
        Write-Host "Old plaintext file $PLAINTEXT_CREDS deleted."
    }

    Write-Host ""
    Write-Host "Setup complete successfully."
    Write-Host "Any script using run_sql_secure.ps1 will now decrypt these credentials automatically at runtime - no typing needed."
    Write-Host ""
    Write-Host "Back up $KEY_FILE somewhere safe (e.g., a password manager or vault)."
    Write-Host "If it is lost, $CREDS_ENC_FILE cannot be decrypted and this setup must be repeated."
    Write-Host ""
    exit 0
} catch {
    [Console]::Error.WriteLine("")
    [Console]::Error.WriteLine("ERROR: $($_.Exception.Message)")
    [Console]::Error.WriteLine("SQL Server credentials setup failed.")
    exit 1
} finally {
    # Clear sensitive variables.
    # This removes variable references, but does not guarantee memory erasure.
    $CREDS_PLAINTEXT = $null
    $SQLSERVER_PASS = $null
    $SQLSERVER_PASS_SECURE = $null
    $SQLSERVER_USER = $null
    $SQLSERVER_DB = $null
    $SQLSERVER_DB_SRV = $null
    $TRUST_SERVER_CERTIFICATE = $null
}