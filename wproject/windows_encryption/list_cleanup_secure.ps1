# list_cleanup_secure.ps1
# ---------------------------------------------------------------------------
# Reads the query results already produced by run_sql_secure.ps1 and deletes
# (or, by default, simulates deleting) any referenced files matching .xlsx
# or .kz extensions found under BASE_DIR.
#
# This script has NO knowledge of DB credentials, connection strings, or sqlcmd at all,
# it only consumes a plain text file of filenames/IDs that run_sql_secure.ps1 already wrote.
# This keeps the two concerns fully separated:
#   - run_sql_secure.ps1  -> securely gets data OUT of the database
#   - list_cleanup_secure.ps1 -> acts on that data (file cleanup)
#
#
# Usage (Step #3):
#   ./list_cleanup_secure.ps1 [output_file]
#   [output_file] defaults to "sql_output.log" in the current directory if omitted,
#   but it is strongly recommended to always pass the exact same path you gave to run_sql_secure.ps1 as its output_file argument.
#
# Example:
#   ./run_sql_secure.ps1 find_files_to_delete.sql /secure/db_creds/sql_output.log
#   ./list_cleanup_secure.ps1 /secure/db_creds/sql_output.log
# ---------------------------------------------------------------------------

# ============================ EDIT THIS ======================================
# The folder containing the actual data files to search/delete (e.g. <shared-drive.location>/work/db/).
# It is different from the $BASE_DIR folder used by Encrypt-credentials.ps1 and run_sql_secure.ps1
$DELETION_DIR="C:\Users\chent5\Downloads\WLM\cleanup"
# =============================================================================

$ErrorActionPreference = "Stop"

$OUTPUT_FILE = if ($args.Count -gt 0) { $args[0] } else { "sql_output.log" }
$DELETED_FILES_LOG = "deleted_files.log"

if ($DELETION_DIR -eq "./") {
    Write-Host "ERROR: DELETION_DIR has not been configured."
    Write-Host "Edit the DELETION_DIR line near and set it to the folder containing the data files."
    exit 1
}
if (-not (Test-Path -LiteralPath $DELETION_DIR -PathType Container)) {
    Write-Error "DELETION_DIR does not exist: $DELETION_DIR"
    exit 1
}

if (-not (Test-Path -Path $OUTPUT_FILE -PathType Leaf)) {
    Write-Host "Error: Query output file '$OUTPUT_FILE' not found."
    Write-Host "Run run_sql_secure.ps1 first to generate it, e.g.:"
    Write-Host "  .\run_sql_secure.ps1 <your_query.sql> $OUTPUT_FILE"
    exit 2
}

# --- Create deleted files log if it doesn't exist ---
if (-not (Test-Path -LiteralPath $DELETED_FILES_LOG -PathType Leaf)) {
    New-Item -Path $DELETED_FILES_LOG -ItemType File -Force | Out-Null
    Write-Host "Created deleted files log: $DELETED_FILES_LOG"
}


# --- Function to check if file was already deleted ---
function IsAlreadyDeleted([string]$FilePath) {
    if (-not (Test-Path -LiteralPath $DELETED_FILES_LOG -PathType Leaf)) {
        return $false
    }

    $lines = [System.IO.File]::ReadAllLines($DELETED_FILES_LOG)
    foreach ($line in $lines) {
        if ($line -ceq $FilePath) {
            return $true
        }
    }
    return $false
}

# --- Function to add file to deleted log ---
function AddToDeletedLog([string]$FilePath) {
    Add-Content -LiteralPath $DELETED_FILES_LOG -Value $FilePath -Encoding UTF8
}


# Read each line from SQL output
foreach ($fileLine in [System.IO.File]::ReadLines($OUTPUT_FILE)) {
    # Skip empty lines
    $file = $fileLine.Trim()
    if ([string]::IsNullOrWhiteSpace($file)) {
        continue
    }

    # Convert filename to lowercase for case-insensitive matching
    $fileLower = $file.ToLowerInvariant()
    if ($fileLower -match '^#?.*\.(xlsx|kz)$') {
        # Search for the file in DELETION_DIR and all subdirectories
        try {
            $foundFiles = @(Get-ChildItem -LiteralPath $DELETION_DIR -File -Recurse | Where-Object { $_.Name -ceq $file })
        } catch {
            $foundFiles = @()
        }

        if ($foundFiles.Count -eq 0) {
            Write-Host "File not found in directory or subdirectories: $file"

            # Try the original location as fallback
            $full_path = Join-Path -Path $DELETION_DIR -ChildPath $file
            if (IsAlreadyDeleted $full_path) {
                Write-Host "Already deleted previously: $full_path"
            } else {
                AddToDeletedLog $full_path
            }
        } else {
            # Process each found file (including duplicates in different subdirectories)
            foreach ($foundFile in $foundFiles) {
                # Check if file was already deleted in a previous run
                $full_path = $foundFile.FullName
                if (IsAlreadyDeleted $full_path) {
                    Write-Host "Already deleted previously: $full_path"
                    continue
                }

                if (Test-Path -LiteralPath $full_path -PathType Leaf) {
                    try {
                        Remove-Item -LiteralPath $full_path -Force -ErrorAction Stop
                    } catch {
                        Write-Host "Failed to delete: $full_path"
                        continue
                    }
                    Write-Host "Deleted: $full_path"
                    AddToDeletedLog $full_path
                } else {
                    Write-Host "File not found: $full_path"
                    AddToDeletedLog $full_path
                }
            }
        }
    } else {
        Write-Host "Skipping non-target file: $file"
    }
}

exit 0