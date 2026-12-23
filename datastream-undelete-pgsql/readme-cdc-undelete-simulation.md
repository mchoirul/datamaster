# Datastream PostgreSQL Publication (`publish = 'insert, update'`) Simulation

Verify in GCP that altering a PostgreSQL publication to exclude `delete` works live with Google Cloud Datastream (BigQuery append-only mode) without restarting the stream or transferring `DELETE` rows to BigQuery.

## Prerequisites
* **GCP Cloud Shell** (has `gcloud`, `bq`, `psql`, `python3`, `curl`, and `openssl` pre-installed)
* Active project set: `gcloud config set project <YOUR_PROJECT_ID>`
* Permissions to enable APIs and create Cloud SQL, Datastream, and BigQuery resources

## Scripts

| File | Purpose |
|---|---|
| `common.sh` | Shared helpers: project/IP validation, `.state-<SUFFIX>.env` persistence, `psql` wrapper, BigQuery polling, and assertions |
| `01-cdc-simulation-undelete.sh` | Provisions Cloud SQL (PG 16, `REPLICA IDENTITY FULL`) + Datastream (BQ append-only), runs the 2-phase live `ALTER PUBLICATION` test, and asserts results |
| `02-inject-payload.sh` | Injects an isolated batch (100 `INSERT`, 20 `DELETE`, 10 `UPDATE`), polls BigQuery until flushed, and compares BigQuery vs. Postgres |
| `03-toggle-pub-delete.sh` | Live-toggles `DELETE` (and `TRUNCATE`) publishing `off` / `on` or checks `status` |
| `04-teardown-cdc-undelete.sh` | Deletes the stream, connection profiles, Cloud SQL instance, BigQuery dataset, temp configs, and local state file |

## Quick Start

### 1. Provision & run the initial simulation
Pass a supported region as an argument or `REGION` env var (`asia-southeast1` default, `asia-southeast2`, or `us-central1`):

```bash
./01-cdc-simulation-undelete.sh
# or specify region: ./01-cdc-simulation-undelete.sh asia-southeast2
# or resume a failed run without recreating existing objects:
SUFFIX=<SUFFIX> ./01-cdc-simulation-undelete.sh
```

`01-cdc-simulation-undelete.sh` is **idempotent**: if an error occurs mid-run, re-running it with `SUFFIX=<SUFFIX>` (or passing `<REGION> <SUFFIX>`) reloads `.state-<SUFFIX>.env`, skips every GCP and PostgreSQL object that already exists, and resumes from the remaining steps. It also automatically saves `REGION`, `PROJECT_ID`, `PG_IP`, and generated `DB_PASS` to `.state-<SUFFIX>.env` (`chmod 600`, gitignored), so follow-up scripts pick them up automatically.

Save the `SUFFIX` printed at the end (e.g., `4821`).

**Expected output (asserted automatically):**
* **Phase 1 (`pubdelete = t`):** `phase1` has `INSERT=100`, `UPDATE-INSERT=10`, `DELETE=20` in BigQuery.
* **After `ALTER PUBLICATION`:** Stream stays `RUNNING` with no restart or errors.
* **Phase 2 (`pubdelete = f`):** `phase2` has `INSERT=100`, `UPDATE-INSERT=10`, and **zero** `DELETE` rows; `phase1` `DELETE` count stays `20` even though 20 more Phase 1 rows were deleted.

> **Note on `REPLICA IDENTITY FULL`:** `public.orders` is created with `REPLICA IDENTITY FULL` so PostgreSQL logs all columns on `DELETE`. With `REPLICA IDENTITY DEFAULT`, non-PK columns such as `batch` would arrive as `NULL` in BigQuery append-only `DELETE` rows.

### 2. Run additional independent tests (optional)
```bash
export SUFFIX=<SUFFIX>

# Disable DELETE, inject a batch, verify 0 DELETE rows in BQ
./03-toggle-pub-delete.sh "$SUFFIX" off
./02-inject-payload.sh "$SUFFIX" test_no_delete

# Re-enable DELETE, inject a batch, verify 20 DELETE rows in BQ
./03-toggle-pub-delete.sh "$SUFFIX" on
./02-inject-payload.sh "$SUFFIX" test_with_delete
```

> **Cloud Shell IP drift:** Scripts `01`–`03` automatically check whether your current IPv4 is in Cloud SQL's `authorizedNetworks` and append it (preserving all Datastream static IPs) if your Cloud Shell ephemeral IP changed.

### 3. Teardown everything
```bash
./04-teardown-cdc-undelete.sh "$SUFFIX"
```
If `.state-<SUFFIX>.env` is no longer present, pass the region explicitly:
```bash
./04-teardown-cdc-undelete.sh "$SUFFIX" asia-southeast1
```

If `.state-<SUFFIX>.env` is no longer present, pass the region explicitly:
```bash
./04-teardown-cdc-undelete.sh "$SUFFIX" asia-southeast1
```