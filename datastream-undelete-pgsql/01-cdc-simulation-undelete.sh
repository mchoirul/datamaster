#!/usr/bin/env bash
# ==============================================================================
# 01-cdc-simulation-undelete.sh
# Purpose: End-to-end idempotent simulation verifying that altering a PostgreSQL
#          publication live to `publish = 'insert, update'` stops DELETE events
#          from replicating to BigQuery (Datastream append-only) with zero
#          stream restart. Provisions Cloud SQL (PG 16), BigQuery, and
#          Datastream, runs Phase 1 (deletes ON) and Phase 2 (deletes OFF), and
#          asserts event counts.
# Usage:   ./01-cdc-simulation-undelete.sh [REGION] [SUFFIX]
#          ./01-cdc-simulation-undelete.sh <SUFFIX>          # resume by suffix
#          NEW_RUN=1 ./01-cdc-simulation-undelete.sh [REGION] # force new run
# Regions: asia-southeast1 (default) | asia-southeast2 | us-central1
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

REGION_ARG=""
SUFFIX_ARG="${SUFFIX:-}"

# Accept either: [REGION] [SUFFIX] or [<SUFFIX>] (matches 02/03/04 arg order)
if [[ $# -ge 1 ]]; then
  case "$1" in
    asia-southeast1|asia-southeast2|us-central1)
      REGION_ARG="$1"
      SUFFIX_ARG="${2:-$SUFFIX_ARG}"
      ;;
    *)
      SUFFIX_ARG="$1"
      REGION_ARG="${2:-}"
      ;;
  esac
fi

# Auto-resume the most recent local state file when no SUFFIX is passed
# (prevents accidentally creating a duplicate Cloud SQL instance on re-run).
if [[ -z "$SUFFIX_ARG" && "${NEW_RUN:-0}" != "1" ]]; then
  LATEST_STATE="$(ls -1t "${SCRIPT_DIR}"/.state-*.env 2>/dev/null | head -n 1 || true)"
  if [[ -n "$LATEST_STATE" ]]; then
    SUFFIX_ARG="$(basename "$LATEST_STATE")"
    SUFFIX_ARG="${SUFFIX_ARG#.state-}"
    SUFFIX_ARG="${SUFFIX_ARG%.env}"
    echo "==> Found existing state file '$(basename "$LATEST_STATE")' — auto-resuming SUFFIX=${SUFFIX_ARG} (set NEW_RUN=1 to force a brand-new run)"
  fi
fi

if [[ -n "$SUFFIX_ARG" && -f "$(state_file_path "$SUFFIX_ARG")" ]]; then
  echo "==> Resuming existing run from $(state_file_path "$SUFFIX_ARG")"
  load_state "$SUFFIX_ARG" "$REGION_ARG"
else
  require_project_id
  REGION="${REGION_ARG:-${REGION:-asia-southeast1}}"
  SUFFIX="${SUFFIX_ARG:-$(printf '%04d' "$(( $(date +%s) % 10000 ))")}"

  INSTANCE_NAME="ds-pub-test-pg-${SUFFIX}"
  DB_NAME="testdb"
  DB_USER="postgres"
  DB_PASS="${DB_PASS:-DsTest!$(openssl rand -hex 6)}"

  PUB_NAME="datastreamappend"
  SLOT_NAME="ds_append_slot"
  PG_CP="ds-pg-src-${SUFFIX}"
  BQ_CP="ds-bq-dst-${SUFFIX}"
  STREAM_NAME="ds-pub-test-stream-${SUFFIX}"
  BQ_DATASET="ds_pub_test_${SUFFIX}"
  PG_IP=""
fi

case "$REGION" in
  asia-southeast1)
    DS_IPS="34.87.56.130/32,35.186.145.36/32,35.240.226.116/32,34.87.108.57/32,34.126.64.172/32"
    ;;
  asia-southeast2)
    DS_IPS="34.101.103.120/32,34.101.251.172/32,34.101.237.228/32,34.101.225.99/32,34.101.77.131/32"
    ;;
  us-central1)
    DS_IPS="34.72.28.29/32,34.67.234.134/32,34.67.6.157/32,34.72.239.218/32,34.71.242.81/32"
    ;;
  *)
    echo "ERROR: Unsupported region '$REGION'. Supported: asia-southeast1 | asia-southeast2 | us-central1" >&2
    echo "Add Datastream static IPs from https://docs.cloud.google.com/datastream/docs/ip-allowlists-and-regions" >&2
    exit 1
    ;;
esac

MY_IP="$(get_my_ipv4)"
save_state

on_error() {
  local exit_code=$?
  echo >&2
  echo "==============================================================================" >&2
  echo "ERROR: Simulation failed (exit code $exit_code). Existing resources were preserved." >&2
  echo "To retry/resume this run without recreating existing objects:" >&2
  echo "  SUFFIX=${SUFFIX} ./01-cdc-simulation-undelete.sh ${REGION}" >&2
  echo "To tear down all resources for this run:" >&2
  echo "  ./04-teardown-cdc-undelete.sh ${SUFFIX} ${REGION}" >&2
  echo "==============================================================================" >&2
}
trap on_error ERR

echo "Project: $PROJECT_ID | Region: $REGION | Suffix: $SUFFIX | Client IP: $MY_IP"
echo "State file: $(state_file_path "$SUFFIX")"

# ==============================================================================
# Step 1: Enable APIs & create small Cloud SQL PostgreSQL instance
# ==============================================================================
echo "==> [1/8] Ensuring required APIs are enabled..."
gcloud services enable sqladmin.googleapis.com datastream.googleapis.com bigquery.googleapis.com

echo "==> [2/8] Ensuring Cloud SQL PostgreSQL 16 instance '$INSTANCE_NAME' exists..."
if gcloud sql instances describe "$INSTANCE_NAME" --format='value(name)' >/dev/null 2>&1; then
  echo "  Cloud SQL instance '$INSTANCE_NAME' already exists, leaving as-is."
  ensure_my_ip_authorized "$INSTANCE_NAME"
else
  echo "  Creating Cloud SQL PostgreSQL 16 instance (takes ~5-8 min)..."
  gcloud sql instances create "$INSTANCE_NAME" \
    --database-version=POSTGRES_16 \
    --edition=ENTERPRISE \
    --tier=db-f1-micro \
    --region="$REGION" \
    --root-password="$DB_PASS" \
    --database-flags=cloudsql.logical_decoding=on \
    --authorized-networks="${DS_IPS},${MY_IP}"
fi

PG_IP="$(get_pg_primary_ip "$INSTANCE_NAME")"
save_state
echo "Cloud SQL Public IP: $PG_IP"

if gcloud sql databases describe "$DB_NAME" --instance="$INSTANCE_NAME" >/dev/null 2>&1; then
  echo "  Database '$DB_NAME' already exists, leaving as-is."
else
  gcloud sql databases create "$DB_NAME" --instance="$INSTANCE_NAME"
fi

# ==============================================================================
# Step 2: Configure PostgreSQL table, default publication & replication slot
# ==============================================================================
echo "==> [3/8] Ensuring table, publication ($PUB_NAME), and slot ($SLOT_NAME) exist..."
psql_exec <<SQL
ALTER USER $DB_USER WITH REPLICATION;

CREATE TABLE IF NOT EXISTS public.orders (
  id INT PRIMARY KEY,
  batch TEXT NOT NULL,
  payload TEXT NOT NULL,
  updated_at TIMESTAMPTZ DEFAULT now()
);

-- Log full old row on DELETE so non-PK columns (like 'batch') are populated
-- in BigQuery append-only DELETE events instead of arriving as NULL.
ALTER TABLE public.orders REPLICA IDENTITY FULL;

DO \$\$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_publication WHERE pubname = '$PUB_NAME') THEN
    CREATE PUBLICATION $PUB_NAME FOR TABLE public.orders;
    RAISE NOTICE 'Created publication %.', '$PUB_NAME';
  ELSE
    RAISE NOTICE 'Publication % already exists, leaving as-is.', '$PUB_NAME';
  END IF;
END
\$\$;

DO \$\$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_replication_slots WHERE slot_name = '$SLOT_NAME') THEN
    PERFORM pg_create_logical_replication_slot('$SLOT_NAME', 'pgoutput');
    RAISE NOTICE 'Created replication slot %.', '$SLOT_NAME';
  ELSE
    RAISE NOTICE 'Replication slot % already exists, leaving as-is.', '$SLOT_NAME';
  END IF;
END
\$\$;

SELECT pubname, pubinsert, pubupdate, pubdelete, pubtruncate
FROM pg_publication
WHERE pubname = '$PUB_NAME';
SQL

# ==============================================================================
# Step 3: Create BigQuery dataset, Datastream connection profiles & stream
# ==============================================================================
echo "==> [4/8] Ensuring BigQuery dataset and Datastream connection profiles exist..."
if bq show --dataset "${PROJECT_ID}:${BQ_DATASET}" >/dev/null 2>&1; then
  echo "  BigQuery dataset '${PROJECT_ID}:${BQ_DATASET}' already exists, leaving as-is."
else
  bq --location="$REGION" mk --dataset "${PROJECT_ID}:${BQ_DATASET}"
fi

PG_CP_OP=""
if gcloud datastream connection-profiles describe "$PG_CP" --location="$REGION" >/dev/null 2>&1; then
  echo "  Datastream PG connection profile '$PG_CP' already exists, leaving as-is."
else
  PG_CP_OP="$(gcloud datastream connection-profiles create "$PG_CP" \
    --location="$REGION" \
    --type=postgresql \
    --display-name="$PG_CP" \
    --postgresql-hostname="$PG_IP" \
    --postgresql-port=5432 \
    --postgresql-database="$DB_NAME" \
    --postgresql-username="$DB_USER" \
    --postgresql-password="$DB_PASS" \
    --static-ip-connectivity \
    --format='value(name)')"
fi

BQ_CP_OP=""
if gcloud datastream connection-profiles describe "$BQ_CP" --location="$REGION" >/dev/null 2>&1; then
  echo "  Datastream BQ connection profile '$BQ_CP' already exists, leaving as-is."
else
  BQ_CP_OP="$(gcloud datastream connection-profiles create "$BQ_CP" \
    --location="$REGION" \
    --type=bigquery \
    --display-name="$BQ_CP" \
    --format='value(name)')"
fi

wait_datastream_op "$PG_CP_OP" "PG connection profile '$PG_CP'"
wait_datastream_op "$BQ_CP_OP" "BQ connection profile '$BQ_CP'"

cat > "/tmp/pg_source_config_${SUFFIX}.json" <<EOF
{
  "replicationSlot": "$SLOT_NAME",
  "publication": "$PUB_NAME",
  "includeObjects": {
    "postgresqlSchemas": [
      {
        "schema": "public",
        "postgresqlTables": [
          { "table": "orders" }
        ]
      }
    ]
  }
}
EOF

cat > "/tmp/bq_dest_config_${SUFFIX}.json" <<EOF
{
  "singleTargetDataset": {
    "datasetId": "${PROJECT_ID}:${BQ_DATASET}"
  },
  "appendOnly": {}
}
EOF

echo "==> [5/8] Ensuring Datastream stream '$STREAM_NAME' exists and is RUNNING..."
STREAM_CREATED_NOW=false
if gcloud datastream streams describe "$STREAM_NAME" --location="$REGION" >/dev/null 2>&1; then
  echo "  Datastream stream '$STREAM_NAME' already exists, leaving as-is."
else
  STREAM_CREATE_OP="$(gcloud datastream streams create "$STREAM_NAME" \
    --location="$REGION" \
    --display-name="$STREAM_NAME" \
    --source="$PG_CP" \
    --postgresql-source-config="/tmp/pg_source_config_${SUFFIX}.json" \
    --destination="$BQ_CP" \
    --bigquery-destination-config="/tmp/bq_dest_config_${SUFFIX}.json" \
    --backfill-all \
    --format='value(name)')"
  wait_datastream_op "$STREAM_CREATE_OP" "Datastream stream '$STREAM_NAME' creation"
  STREAM_CREATED_NOW=true
fi

CURRENT_STATE="$(gcloud datastream streams describe "$STREAM_NAME" --location="$REGION" --format='value(state)')"
if [[ "$CURRENT_STATE" == "RUNNING" ]]; then
  echo "  Datastream stream '$STREAM_NAME' is already RUNNING."
else
  if [[ "$CURRENT_STATE" != "STARTING" ]]; then
    STREAM_START_OP="$(gcloud datastream streams update "$STREAM_NAME" \
      --location="$REGION" \
      --state=RUNNING \
      --update-mask=state \
      --format='value(name)')"
    wait_datastream_op "$STREAM_START_OP" "Datastream stream '$STREAM_NAME' start"
  fi

  echo "Waiting for stream to reach RUNNING state..."
  STREAM_READY=false
  for _ in $(seq 1 30); do
    STATE="$(gcloud datastream streams describe "$STREAM_NAME" --location="$REGION" --format='value(state)')"
    echo "  Stream state: $STATE"
    if [[ "$STATE" == "RUNNING" ]]; then
      STREAM_READY=true
      break
    fi
    if [[ "$STATE" == FAILED* ]]; then
      echo "ERROR: Datastream stream entered terminal state '$STATE'." >&2
      show_stream_status >&2
      exit 1
    fi
    sleep 10
  done

  if [[ "$STREAM_READY" != "true" ]]; then
    echo "ERROR: Timed out waiting for Datastream stream '$STREAM_NAME' to reach RUNNING." >&2
    show_stream_status >&2
    exit 1
  fi
fi

if [[ "$STREAM_CREATED_NOW" == "true" ]]; then
  # Give initial backfill a brief moment to settle
  sleep 20
fi

# ==============================================================================
# Step 4: PHASE 1 — Normal publication (pubdelete = t)
#   INSERT 100 -> DELETE 20 -> UPDATE 10 (UPDATE acts as a WAL fence after DELETE)
# ==============================================================================
echo "==> [6/8] PHASE 1 (normal publication): inserting 100, deleting 20, updating 10..."
if (( $(bq_event_count phase1 INSERT) >= 100 )); then
  echo "  Phase 1 events already present in BigQuery, skipping Phase 1 DML."
else
  psql_exec <<SQL
INSERT INTO public.orders (id, batch, payload)
SELECT g, 'phase1', 'row_' || g
FROM generate_series(1, 100) AS g
ON CONFLICT (id) DO NOTHING;

DELETE FROM public.orders
WHERE id BETWEEN 81 AND 100;

UPDATE public.orders
SET payload = payload || '_updated', updated_at = now()
WHERE id BETWEEN 1 AND 10;
SQL
  wait_for_bq_batch "phase1" 100 10 300
fi

echo "=== BigQuery inspection AFTER PHASE 1 ==="
bq query --use_legacy_sql=false --location="$REGION" "
SELECT
  batch,
  datastream_metadata.change_type,
  COUNT(*) AS event_count
FROM \`${PROJECT_ID}.${BQ_DATASET}.public_orders\`
GROUP BY 1, 2
ORDER BY 1, 2
"

echo "=== Phase 1 assertions ==="
assert_eq "phase1 INSERT"        "$(bq_event_count phase1 INSERT)"        "100"
assert_eq "phase1 UPDATE-INSERT" "$(bq_event_count phase1 UPDATE-INSERT)" "10"
assert_eq "phase1 DELETE"        "$(bq_event_count phase1 DELETE)"        "20"

# ==============================================================================
# Step 5: Alter publication LIVE (remove delete) — NO pause / NO restart
# ==============================================================================
echo "==> [7/8] Ensuring publication '$PUB_NAME' has publish = 'insert, update'..."
PUB_DELETE_FLAG="$(psql_exec -tA -c "SELECT pubdelete FROM pg_publication WHERE pubname = '$PUB_NAME';")"
if [[ "$PUB_DELETE_FLAG" == "f" ]]; then
  echo "  Publication '$PUB_NAME' already has pubdelete=f, leaving as-is."
else
  psql_exec -c "ALTER PUBLICATION $PUB_NAME SET (publish = 'insert, update');"
fi
psql_exec -c "SELECT pubname, pubinsert, pubupdate, pubdelete, pubtruncate FROM pg_publication WHERE pubname = '$PUB_NAME';"

# ==============================================================================
# Step 6: PHASE 2 — No-delete publication (pubdelete = f)
#   INSERT 100 -> DELETE 20 phase2 + DELETE 20 phase1 -> UPDATE 10 (WAL fence)
# ==============================================================================
echo "==> [8/8] PHASE 2 (no-delete publication): inserting 100, deleting 40, updating 10..."
if (( $(bq_event_count phase2 INSERT) >= 100 )); then
  echo "  Phase 2 events already present in BigQuery, skipping Phase 2 DML."
else
  psql_exec <<SQL
INSERT INTO public.orders (id, batch, payload)
SELECT g, 'phase2', 'row_' || g
FROM generate_series(101, 200) AS g
ON CONFLICT (id) DO NOTHING;

-- Delete 20 rows from phase2 AND 20 rows from phase1
DELETE FROM public.orders WHERE id BETWEEN 181 AND 200;
DELETE FROM public.orders WHERE id BETWEEN 1 AND 20;

UPDATE public.orders
SET payload = payload || '_updated', updated_at = now()
WHERE id BETWEEN 101 AND 110;
SQL
  wait_for_bq_batch "phase2" 100 10 300
fi

echo "=== Stream status AFTER PHASE 2 ==="
show_stream_status
FINAL_STATE="$(gcloud datastream streams describe "$STREAM_NAME" --location="$REGION" --format='value(state)')"

echo "=== BigQuery inspection AFTER PHASE 2 ==="
bq query --use_legacy_sql=false --location="$REGION" "
SELECT
  batch,
  datastream_metadata.change_type,
  COUNT(*) AS event_count
FROM \`${PROJECT_ID}.${BQ_DATASET}.public_orders\`
GROUP BY 1, 2
ORDER BY 1, 2
"

echo "=== Postgres remaining rows vs BigQuery distinct IDs ==="
psql_exec -c "SELECT batch, COUNT(*) AS pg_remaining_rows FROM public.orders GROUP BY 1 ORDER BY 1;"

bq query --use_legacy_sql=false --location="$REGION" "
SELECT batch, COUNT(DISTINCT id) AS bq_distinct_ids
FROM \`${PROJECT_ID}.${BQ_DATASET}.public_orders\`
GROUP BY 1
ORDER BY 1
"

echo "=== Phase 2 assertions ==="
assert_eq "stream state"         "$FINAL_STATE"                           "RUNNING"
assert_eq "phase1 DELETE"        "$(bq_event_count phase1 DELETE)"        "20"
assert_eq "phase2 INSERT"        "$(bq_event_count phase2 INSERT)"        "100"
assert_eq "phase2 UPDATE-INSERT" "$(bq_event_count phase2 UPDATE-INSERT)" "10"
assert_eq "phase2 DELETE"        "$(bq_event_count phase2 DELETE)"        "0"

trap - ERR

echo "=============================================================================="
echo "Simulation finished! State saved to: $(state_file_path "$SUFFIX")"
echo "  SUFFIX=$SUFFIX"
echo "  REGION=$REGION"
echo "  INSTANCE_NAME=$INSTANCE_NAME ($PG_IP)"
echo "  STREAM_NAME=$STREAM_NAME"
echo "  BQ_DATASET=${PROJECT_ID}:${BQ_DATASET}"
echo
echo "Follow-up commands (password & region auto-loaded from state file):"
echo "  ./03-toggle-pub-delete.sh ${SUFFIX} off|on|status"
echo "  ./02-inject-payload.sh ${SUFFIX} <batch_name>"
echo "  ./04-teardown-cdc-undelete.sh ${SUFFIX}"
echo "=============================================================================="

if (( ASSERT_FAILURES > 0 )); then
  echo "RESULT: FAILED (${ASSERT_FAILURES} assertion(s) failed)." >&2
  exit 1
fi
echo "RESULT: ALL ASSERTIONS PASSED."
