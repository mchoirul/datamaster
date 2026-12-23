#!/usr/bin/env bash
# ==============================================================================
# 02-inject-payload.sh
# Purpose: Injects an isolated test batch (100 INSERTs, 20 DELETEs, 10 UPDATEs)
#          into public.orders, waits for Datastream to flush the batch to
#          BigQuery, and prints BigQuery event counts vs. Postgres row counts.
# Usage:   ./02-inject-payload.sh <SUFFIX> [BATCH_NAME] [REGION] [TIMEOUT_SEC]
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <SUFFIX> [BATCH_NAME] [REGION] [TIMEOUT_SEC]"
  echo "Example: $0 4821 test_run_1"
  exit 1
fi

SUFFIX="$1"
BATCH_NAME="${2:-run_$(date +%H%M%S)}"
REGION_OVERRIDE="${3:-}"
TIMEOUT_SEC="${4:-240}"

if [[ ! "$BATCH_NAME" =~ ^[a-zA-Z0-9_-]+$ ]]; then
  echo "ERROR: BATCH_NAME must match ^[a-zA-Z0-9_-]+$ (got: '$BATCH_NAME')." >&2
  exit 1
fi

load_state "$SUFFIX" "$REGION_OVERRIDE"
require_db_pass
ensure_my_ip_authorized "$INSTANCE_NAME"
if [[ -z "${PG_IP:-}" ]]; then
  PG_IP="$(get_pg_primary_ip "$INSTANCE_NAME")"
fi

echo "=============================================================================="
echo "Batch: $BATCH_NAME | Instance: $INSTANCE_NAME ($PG_IP) | Dataset: ${PROJECT_ID}:${BQ_DATASET}"
echo "=============================================================================="

echo "==> [1/4] Current publication settings & Datastream stream status:"
psql_exec -c "SELECT pubname, pubinsert, pubupdate, pubdelete, pubtruncate FROM pg_publication WHERE pubname = '$PUB_NAME';"
show_stream_status

PREV_INS="$(bq_event_count "$BATCH_NAME" "INSERT")"
PREV_UPD="$(bq_event_count "$BATCH_NAME" "UPDATE-INSERT")"

echo "==> [2/4] Injecting batch '$BATCH_NAME': 100 INSERTs, 20 DELETEs, 10 UPDATEs..."
psql_exec -v batch_name="$BATCH_NAME" <<'SQL'
BEGIN;

CREATE SEQUENCE IF NOT EXISTS public.orders_id_seq START 1001;

-- Track only IDs created in this run so reusing a batch name stays isolated
CREATE TEMP TABLE IF NOT EXISTS _batch_ids (id INT PRIMARY KEY) ON COMMIT DROP;
TRUNCATE TABLE _batch_ids;

WITH inserted AS (
  INSERT INTO public.orders (id, batch, payload)
  SELECT nextval('public.orders_id_seq')::INT, :'batch_name', 'row_' || g
  FROM generate_series(1, 100) AS g
  ON CONFLICT (id) DO NOTHING
  RETURNING id
)
INSERT INTO _batch_ids (id) SELECT id FROM inserted;

-- 20 DELETEs (last 20 rows of this run)
DELETE FROM public.orders
WHERE id IN (
  SELECT id FROM _batch_ids ORDER BY id DESC LIMIT 20
);

-- 10 UPDATEs (first 10 rows of this run; placed after DELETE as a WAL fence)
UPDATE public.orders
SET payload = payload || '_updated', updated_at = now()
WHERE id IN (
  SELECT id FROM _batch_ids ORDER BY id ASC LIMIT 10
);

COMMIT;
SQL

echo "==> [3/4] Waiting for Datastream to flush batch '$BATCH_NAME' to BigQuery..."
wait_for_bq_batch "$BATCH_NAME" "$((PREV_INS + 100))" "$((PREV_UPD + 10))" "$TIMEOUT_SEC"

echo "==> [4/4] Inspecting results..."
show_stream_status

echo "--- BigQuery events by batch & change_type ---"
bq query --use_legacy_sql=false --location="$REGION" "
SELECT
  batch,
  datastream_metadata.change_type,
  COUNT(*) AS event_count
FROM \`${PROJECT_ID}.${BQ_DATASET}.public_orders\`
GROUP BY 1, 2
ORDER BY 1, 2
"

echo "--- Postgres remaining rows vs BigQuery distinct IDs ---"
psql_exec -c "SELECT batch, COUNT(*) AS pg_remaining_rows FROM public.orders GROUP BY 1 ORDER BY 1;"

bq query --use_legacy_sql=false --location="$REGION" "
SELECT batch, COUNT(DISTINCT id) AS bq_distinct_ids
FROM \`${PROJECT_ID}.${BQ_DATASET}.public_orders\`
GROUP BY 1
ORDER BY 1
"
