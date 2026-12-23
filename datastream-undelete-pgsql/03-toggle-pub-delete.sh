#!/usr/bin/env bash
# ==============================================================================
# 03-toggle-pub-delete.sh
# Purpose: Live-toggles DELETE (and TRUNCATE) replication on the PostgreSQL
#          publication without restarting Datastream, or inspects current
#          pg_publication flags and Datastream stream status.
# Usage:   ./03-toggle-pub-delete.sh <SUFFIX> <off|on|status> [REGION]
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

if [[ $# -lt 2 ]]; then
  echo "Usage: $0 <SUFFIX> <off|on|status> [REGION]"
  echo "  off    -> ALTER PUBLICATION datastreamappend SET (publish = 'insert, update')"
  echo "  on     -> ALTER PUBLICATION datastreamappend SET (publish = 'insert, update, delete, truncate')"
  echo "  status -> Show current pg_publication flags and Datastream stream status"
  exit 1
fi

SUFFIX="$1"
MODE="$2"
REGION_OVERRIDE="${3:-}"

load_state "$SUFFIX" "$REGION_OVERRIDE"
require_db_pass
ensure_my_ip_authorized "$INSTANCE_NAME"
if [[ -z "${PG_IP:-}" ]]; then
  PG_IP="$(get_pg_primary_ip "$INSTANCE_NAME")"
fi

CURRENT_PUBDELETE="$(psql_exec -tA -c "SELECT pubdelete FROM pg_publication WHERE pubname = '$PUB_NAME';")"

case "$MODE" in
  off)
    if [[ "$CURRENT_PUBDELETE" == "f" ]]; then
      echo "==> Publication '$PUB_NAME' already has DELETE disabled (pubdelete=f), leaving as-is."
    else
      echo "==> Disabling DELETE (and TRUNCATE) on publication '$PUB_NAME'..."
      psql_exec -c "ALTER PUBLICATION $PUB_NAME SET (publish = 'insert, update');"
    fi
    ;;
  on)
    if [[ "$CURRENT_PUBDELETE" == "t" ]]; then
      echo "==> Publication '$PUB_NAME' already has DELETE enabled (pubdelete=t), leaving as-is."
    else
      echo "==> Enabling DELETE (and TRUNCATE) on publication '$PUB_NAME'..."
      psql_exec -c "ALTER PUBLICATION $PUB_NAME SET (publish = 'insert, update, delete, truncate');"
    fi
    ;;
  status)
    echo "==> Checking current status..."
    ;;
  *)
    echo "ERROR: Invalid mode '$MODE'. Use: off | on | status" >&2
    exit 1
    ;;
esac

echo "--- pg_publication flags ---"
psql_exec -c "SELECT pubname, pubinsert, pubupdate, pubdelete, pubtruncate FROM pg_publication WHERE pubname = '$PUB_NAME';"

echo "--- Datastream stream status ---"
show_stream_status
