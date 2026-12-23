#!/usr/bin/env bash
# ==============================================================================
# 04-teardown-cdc-undelete.sh
# Purpose: Tears down all GCP resources and local temp/state files created for a
#          simulation run (Datastream stream, connection profiles, Cloud SQL
#          instance, BigQuery dataset, /tmp JSON configs, and .state-<SUFFIX>.env).
# Usage:   ./04-teardown-cdc-undelete.sh <SUFFIX> [REGION]
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <SUFFIX> [REGION]"
  echo "Example: $0 4821"
  exit 1
fi

SUFFIX="$1"
REGION_OVERRIDE="${2:-}"

load_state "$SUFFIX" "$REGION_OVERRIDE"

TEARDOWN_ERRORS=0

delete_resource() {
  local label="$1"
  shift
  local err_output
  if err_output="$("$@" 2>&1)"; then
    echo "  Deleted: $label"
  elif grep -Eqi 'NOT_FOUND|not found|does not exist|404' <<< "$err_output"; then
    echo "  Skipped (not found or already deleted): $label"
  else
    echo "  ERROR deleting $label:" >&2
    echo "$err_output" >&2
    TEARDOWN_ERRORS=$((TEARDOWN_ERRORS + 1))
  fi
}

echo "Tearing down resources in project=$PROJECT_ID region=$REGION suffix=$SUFFIX"

echo "==> [1/5] Deleting Datastream stream: $STREAM_NAME"
STREAM_DEL_OP=""
if STREAM_DEL_OUT="$(gcloud datastream streams delete "$STREAM_NAME" --location="$REGION" --quiet --format='value(name)' 2>&1)"; then
  STREAM_DEL_OP="$STREAM_DEL_OUT"
  wait_datastream_op "$STREAM_DEL_OP" "stream '$STREAM_NAME' deletion" || TEARDOWN_ERRORS=$((TEARDOWN_ERRORS + 1))
elif grep -Eqi 'NOT_FOUND|not found|does not exist|404' <<< "$STREAM_DEL_OUT"; then
  echo "  Skipped (not found or already deleted): stream $STREAM_NAME"
else
  echo "  ERROR deleting stream $STREAM_NAME:" >&2
  echo "$STREAM_DEL_OUT" >&2
  TEARDOWN_ERRORS=$((TEARDOWN_ERRORS + 1))
fi

echo "==> [2/5] Deleting Datastream connection profiles: $PG_CP, $BQ_CP"
delete_resource "connection profile $PG_CP" \
  gcloud datastream connection-profiles delete "$PG_CP" --location="$REGION" --quiet

delete_resource "connection profile $BQ_CP" \
  gcloud datastream connection-profiles delete "$BQ_CP" --location="$REGION" --quiet

echo "==> [3/5] Deleting Cloud SQL instance: $INSTANCE_NAME"
delete_resource "Cloud SQL instance $INSTANCE_NAME" \
  gcloud sql instances delete "$INSTANCE_NAME" --quiet

echo "==> [4/5] Deleting BigQuery dataset (and all tables): ${PROJECT_ID}:${BQ_DATASET}"
delete_resource "BigQuery dataset ${PROJECT_ID}:${BQ_DATASET}" \
  bq rm -r -f -d "${PROJECT_ID}:${BQ_DATASET}"

echo "==> [5/5] Removing local temp & state files"
rm -f "/tmp/pg_source_config_${SUFFIX}.json" \
      "/tmp/bq_dest_config_${SUFFIX}.json" \
      "$(state_file_path "$SUFFIX")"

if (( TEARDOWN_ERRORS > 0 )); then
  echo "Teardown finished with ${TEARDOWN_ERRORS} error(s). Check output above to avoid orphaned resources." >&2
  exit 1
fi

echo "Teardown complete!"
