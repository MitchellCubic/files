#!/usr/bin/env bash
set -euo pipefail

#############################################
# Config (set via env vars or edit defaults)
#############################################
DB_HOST="${DB_HOST:-127.0.0.1}"
DB_PORT="${DB_PORT:-3306}"
DB_USER="${DB_USER:-root}"
DB_PASS="${DB_PASS:-}"           # prefer env var; or leave blank to be prompted (see below)

OUT_DIR="${OUT_DIR:-./backup_out}"
DATA_SQL="${DATA_SQL:-${OUT_DIR}/alldbs_no_system.sql}"
USERS_SQL="${USERS_SQL:-${OUT_DIR}/users_and_grants.sql}"

# Databases to exclude from the "data dump"
EXCLUDE_DBS_REGEX='^(information_schema|performance_schema|mysql|sys)$'

#############################################
# Helpers
#############################################
mkdir -p "$OUT_DIR"

MYSQL_BASE=( mysql
  -h "$DB_HOST"
  -P "$DB_PORT"
  -u "$DB_USER"
  --protocol=tcp
  --batch --raw --skip-column-names
)

MYSQLDUMP_BASE=( mysqldump
  -h "$DB_HOST"
  -P "$DB_PORT"
  -u "$DB_USER"
  --protocol=tcp
  --quick
  --hex-blob
  --routines
  --triggers
  --events
)

# If DB_PASS set, use it; otherwise mysql will prompt when needed if we add -p without value.
if [[ -n "$DB_PASS" ]]; then
  MYSQL_BASE+=( -p"$DB_PASS" )
  MYSQLDUMP_BASE+=( -p"$DB_PASS" )
else
  # prompt mode
  MYSQL_BASE+=( -p )
  MYSQLDUMP_BASE+=( -p )
fi

#############################################
# 1) Dump all non-system databases into one file
#############################################
echo "[*] Discovering databases on ${DB_HOST}:${DB_PORT} ..."
mapfile -t DBS < <("${MYSQL_BASE[@]}" -e "SHOW DATABASES;" | tr -d '\r' | grep -Ev "${EXCLUDE_DBS_REGEX}" || true)

if [[ ${#DBS[@]} -eq 0 ]]; then
  echo "[!] No non-system databases found (excluding ${EXCLUDE_DBS_REGEX})."
else
  echo "[*] Databases to dump:"
  printf "    - %s\n" "${DBS[@]}"
fi

echo "[*] Writing data dump to: ${DATA_SQL}"
{
  echo "-- Dump created: $(date -Is)"
  echo "-- Source: ${DB_HOST}:${DB_PORT} user=${DB_USER}"
  echo "-- Contents: all non-system databases (excludes: information_schema, performance_schema, mysql, sys)"
  echo
  # Compatibility knobs for restore:
  echo "SET @OLD_SQL_MODE=@@SQL_MODE;"
  echo "SET SQL_MODE='NO_AUTO_VALUE_ON_ZERO';"
  echo "SET FOREIGN_KEY_CHECKS=0;"
  echo "SET UNIQUE_CHECKS=0;"
  echo "SET NAMES utf8;"
  echo
} > "$DATA_SQL"

# Dump each DB with --databases so CREATE DATABASE + USE are included
for db in "${DBS[@]}"; do
  echo "    [+] Dumping database: ${db}"
  "${MYSQLDUMP_BASE[@]}" --databases "$db" --single-transaction >> "$DATA_SQL"
  echo >> "$DATA_SQL"
done

{
  echo "SET FOREIGN_KEY_CHECKS=1;"
  echo "SET UNIQUE_CHECKS=1;"
  echo "SET SQL_MODE=@OLD_SQL_MODE;"
  echo "-- End of data dump"
} >> "$DATA_SQL"

echo "[+] Data dump complete."

#############################################
# 2) Export users + password hashes + grants into a MariaDB-friendly file
#############################################
echo "[*] Writing users/grants dump to: ${USERS_SQL}"

# Notes:
# - We DO NOT dump the mysql system schema.
# - We generate:
#   - CREATE USER (with password hash if available)
#   - GRANT statements from SHOW GRANTS
#
# MySQL 5.5 stores password hash in mysql.user.Password (old format, starts with '*')
# Newer MariaDB can accept:
#   IDENTIFIED VIA mysql_native_password USING '<hash>'
# which is generally the most compatible way to preserve hashes.

{
  echo "-- Users & grants export created: $(date -Is)"
  echo "-- Source: ${DB_HOST}:${DB_PORT} user=${DB_USER}"
  echo "-- This file is intended for import into newer MariaDB versions."
  echo
  echo "SET @OLD_SQL_MODE=@@SQL_MODE;"
  echo "SET SQL_MODE='NO_AUTO_VALUE_ON_ZERO';"
  echo "SET NAMES utf8;"
  echo
  echo "-- Create users and apply grants"
  echo
} > "$USERS_SQL"

# Pull user list + host + password hash from MySQL 5.5 mysql.user
# Exclude internal/blank users as needed.
# Note: some environments may have 'root' only on localhost; that's fine.
mapfile -t USER_ROWS < <(
  "${MYSQL_BASE[@]}" -e "SELECT user, host, Password FROM mysql.user WHERE user IS NOT NULL AND user <> '';" \
  | tr -d '\r' || true
)

if [[ ${#USER_ROWS[@]} -eq 0 ]]; then
  echo "[!] No users found in mysql.user, or you lack privilege to read it."
  echo "    (You must connect as a MySQL user with SELECT on mysql.user, typically root.)"
else
  echo "[*] Found ${#USER_ROWS[@]} user@host entries."
fi

# Function to safely single-quote SQL strings
sql_quote() {
  # usage: sql_quote "text"
  local s="${1//\\/\\\\}"
  s="${s//\'/\'\'}"
  printf "'%s'" "$s"
}

# Generate CREATE USER + SHOW GRANTS for each user@host
for row in "${USER_ROWS[@]}"; do
  # row is tab-separated: user \t host \t Password
  IFS=$'\t' read -r u h p <<< "$row"

  # Skip some known internal users if you want (optional):
  # [[ "$u" == "debian-sys-maint" ]] && continue

  UQ=$(sql_quote "$u")
  HQ=$(sql_quote "$h")

  {
    echo "-- ------------------------------------------------------------"
    echo "-- User: ${u}@${h}"
    echo "-- ------------------------------------------------------------"
  } >> "$USERS_SQL"

  # Create user
  if [[ -n "${p:-}" && "${p}" == \** ]]; then
    # Preserve hash (most compatible for MariaDB):
    # MariaDB syntax:
    #   CREATE USER IF NOT EXISTS 'u'@'h' IDENTIFIED VIA mysql_native_password USING '*HASH';
    echo "CREATE USER IF NOT EXISTS ${UQ}@${HQ} IDENTIFIED VIA mysql_native_password USING $(sql_quote "$p");" >> "$USERS_SQL"
  else
    # No password hash stored (or blank). Create user without password.
    # You may want to set passwords manually after restore.
    echo "CREATE USER IF NOT EXISTS ${UQ}@${HQ};" >> "$USERS_SQL"
  fi

  # Now dump grants
  # SHOW GRANTS output may contain backticks; MariaDB accepts them.
  # Ensure each line ends with semicolon.
  GRANTS=$("${MYSQL_BASE[@]}" -e "SHOW GRANTS FOR ${UQ}@${HQ};" 2>/dev/null || true)

  if [[ -z "$GRANTS" ]]; then
    echo "-- WARNING: Could not read grants for ${u}@${h} (insufficient privilege or user deleted mid-run)." >> "$USERS_SQL"
  else
    while IFS= read -r gline; do
      gline="$(echo "$gline" | tr -d '\r')"
      [[ -z "$gline" ]] && continue
      echo "${gline};" >> "$USERS_SQL"
    done <<< "$GRANTS"
  fi

  echo >> "$USERS_SQL"
done

{
  echo "-- ------------------------------------------------------------"
  echo "-- End users/grants export"
  echo "SET SQL_MODE=@OLD_SQL_MODE;"
} >> "$USERS_SQL"

echo "[+] Users/grants export complete."
echo
echo "[DONE] Created:"
echo "  - ${DATA_SQL}"
echo "  - ${USERS_SQL}"
echo
echo "Restore order on new MariaDB:"
echo "  1) mariadb < ${DATA_SQL}"
echo "  2) mariadb < ${USERS_SQL}"

