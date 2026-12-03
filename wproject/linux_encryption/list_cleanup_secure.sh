#!/usr/bin/env bash
#
# delete_flagged_files.sh
# ---------------------------------------------------------------------------
# Reads the query results already produced by run_sql_secure.sh and deletes
# (or, by default, simulates deleting) any referenced files matching .xlsx
# or .kz extensions found under BASE_DIR.
#
# This script has NO knowledge of DB credentials, connection strings, or
# sqlplus at all - it only consumes a plain text file of filenames/IDs that
# run_sql_secure.sh already wrote. This keeps the two concerns fully
# separated:
#   - run_sql_secure.sh  -> securely gets data OUT of the database
#   - delete_flagged_files.sh -> acts on that data (file cleanup)
#
# Typical usage (two separate steps, run in sequence):
#   ./run_sql_secure.sh find_files_to_delete.sql /secure/db_creds/sql_output.log
#   ./delete_flagged_files.sh /secure/db_creds/sql_output.log
#
# Usage:
#   ./delete_flagged_files.sh [output_file]
#   [output_file] defaults to "sql_output.log" in the current directory if
#   omitted - but it is strongly recommended to always pass the exact same
#   path you gave to run_sql_secure.sh as its output_file argument.
#
# NOTE: real deletion is intentionally commented out below (dry-run mode),
# exactly as in the original script. See the "rm" line further down to
# enable it.
# ---------------------------------------------------------------------------

#set -x
#set +H

# ============================ EDIT THIS ======================================
BASE_DIR="./"   # folder containing the actual data
                                               # files to search/delete (this is
                                               # DIFFERENT from the secure creds
                                               # folder used by run_sql_secure.sh)
# =============================================================================

OUTPUT_FILE="${1:-sql_output.log}"
DELETED_FILES_LOG="deleted_files.log"

if [[ "$BASE_DIR" == *"shared-drive.location"* ]]; then
  echo "ERROR: BASE_DIR has not been configured. Edit the BASE_DIR line near"
  echo "the top of $(basename "$0") and set it to the folder containing the data files."
  exit 1
fi

if [[ ! -f "$OUTPUT_FILE" ]]; then
  echo "Error: Query output file '$OUTPUT_FILE' not found."
  echo "Run run_sql_secure.sh first to generate it, e.g.:"
  echo "  ./run_sql_secure.sh <your_query.sql> $OUTPUT_FILE"
  exit 2
fi

# --- Create deleted files log if it doesn't exist ---
if [ ! -f "$DELETED_FILES_LOG" ]; then
  touch "$DELETED_FILES_LOG"
  echo "Created deleted files log: $DELETED_FILES_LOG"
fi

# --- Function to check if file was already deleted ---
is_already_deleted() {
  local filepath="$1"
  grep -Fxq "$filepath" "$DELETED_FILES_LOG"
}

# --- Function to add file to deleted log ---
add_to_deleted_log() {
  local filepath="$1"
  echo "$filepath" >> "$DELETED_FILES_LOG"
}

# --- Parse output and delete files ---
echo "Deleting files listed in SQL output ($OUTPUT_FILE)..."

while IFS= read -r file; do
  # Skip empty lines
  [[ -z "$file" ]] && continue

  # Convert filename to lowercase for case-insensitive matching
  file_lower="${file,,}"
  if [[ "$file_lower" =~ ^#?.*\.(xlsx|kz)$ ]]; then

    # Search for the file in BASE_DIR and all subdirectories
    found_files=$(find "$BASE_DIR" -type f -name "$file" 2>/dev/null)

    if [[ -z "$found_files" ]]; then
      echo "File not found in directory or subdirectories: $file"
      # Try the original location as fallback
      full_path="$BASE_DIR$file"
      if is_already_deleted "$full_path"; then
        echo "Already deleted previously: $full_path"
      else
        add_to_deleted_log "$full_path"
      fi
    else
      # Process each found file (in case of duplicates in different subdirectories)
      while IFS= read -r full_path; do
        # Check if file was already deleted in a previous run
        if is_already_deleted "$full_path"; then
          echo "Already deleted previously: $full_path"
          continue
        fi

        if [[ -f "$full_path" ]]; then
#         rm "$full_path" && echo "Deleted: $full_path" && add_to_deleted_log "$full_path" || echo "Failed to delete: $full_path"
          echo "Deleted: $full_path"
          add_to_deleted_log "$full_path"
        else
          echo "File not found: $full_path"
          add_to_deleted_log "$full_path"
        fi
      done <<< "$found_files"
    fi
  else
    echo "Skipping non-target file: $file"
  fi
done < "$OUTPUT_FILE"

exit 0
