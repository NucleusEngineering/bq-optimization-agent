#!/bin/bash

# This script runs a series of BigQuery queries to get job IDs for the evaluation dataset.
# It then populates the `evaluation_dataset.json` file with these job IDs.
#
# Prerequisites:
# - gcloud CLI (authenticated)
# - bq CLI
# - jq

set -eo pipefail # Exit on error, and on pipe failures

LOG_FILE="logs/populate_dataset.log"
exec &> >(tee -a "$LOG_FILE")

echo "Script started at $(date)"
echo "==========================================================="

# --- Prerequisite check ---
echo "Checking for prerequisites..."
for cmd in bq jq gcloud; do
    if ! command -v "$cmd" &> /dev/null; then
        echo "[FATAL] '$cmd' command not found. Please ensure it is installed and in your PATH."
        exit 1
    fi
done
echo "All prerequisites found."
echo "--------------------------------------------------"

# --- Configuration ---
EVAL_DATASET_FILE="evaluation_dataset.json"
GOOGLE_CLOUD_PROJECT=""

# Load from .env file if it exists
if [ -f .env ]; then
    echo "Loading configuration from .env file."
    # Read GOOGLE_CLOUD_PROJECT from .env, removing potential quotes and whitespace
    if grep -q -E '^[[:space:]]*GOOGLE_CLOUD_PROJECT=' .env; then
        GOOGLE_CLOUD_PROJECT=$(grep -E '^[[:space:]]*GOOGLE_CLOUD_PROJECT=' .env | cut -d'=' -f2- | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e "s/^'//" -e "s/'$//" -e 's/^"//' -e 's/"$//')
    fi
fi

# If GOOGLE_CLOUD_PROJECT is not set, get it from gcloud
if [ -z "$GOOGLE_CLOUD_PROJECT" ]; then
    echo "GOOGLE_CLOUD_PROJECT not found in .env, trying to get it from gcloud config."
    GOOGLE_CLOUD_PROJECT=$(gcloud config get-value project 2>/dev/null)
    if [ -z "$GOOGLE_CLOUD_PROJECT" ]; then
        echo "[FATAL] Could not determine project ID." >&2
        echo "Please create a .env file with 'GOOGLE_CLOUD_PROJECT=your-project-id' or run 'gcloud config set project YOUR_PROJECT_ID'." >&2
        exit 1
    fi
fi
echo "Using Project ID: $GOOGLE_CLOUD_PROJECT"
echo "--------------------------------------------------"


# --- Backup original dataset ---
SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )"
TEMPLATE_FILE="$SCRIPT_DIR/evaluation_dataset.template.json"

# Ensure the evaluation_dataset.json exists, create from template if not
if [ ! -f "$EVAL_DATASET_FILE" ]; then
    echo "Creating $EVAL_DATASET_FILE from $TEMPLATE_FILE"
    cp "$TEMPLATE_FILE" "$EVAL_DATASET_FILE"
fi

BACKUP_DIR="eval_resources/evaluation_runs"
mkdir -p "$BACKUP_DIR"
BACKUP_FILE="$BACKUP_DIR/${EVAL_DATASET_FILE}.$(date +%Y%m%d_%H%M%S).bak"
echo "Backing up current dataset to $BACKUP_FILE..."
cp "$EVAL_DATASET_FILE" "$BACKUP_FILE"
echo "Backup complete."
echo "--------------------------------------------------"


# --- Query Definitions (Unoptimized queries) ---

QUERY_DAILY_AVG_UNOPTIMIZED=$(cat <<'EOF'
SELECT
    -- Calculating averages
    AVG(CAST(t.gas_price AS NUMERIC)) AS avg_gas_price_wei,
    AVG(t.value) AS avg_transaction_value_wei
FROM
    -- Scan the entire transactions table first
    `bigquery-public-data.crypto_ethereum_classic.transactions` AS t
WHERE
    -- 1. Find the latest date by re-calculating the MAX date for every row,
    -- or by joining the max_date CTE without an explicit ON clause,
    -- leading to a non-sargable predicate against the entire table.
    DATE(t.block_timestamp) = (
        SELECT MAX(DATE(block_timestamp))
        FROM `bigquery-public-data.crypto_ethereum_classic.transactions`
    )
EOF
)

QUERY_ERC20_UNOPTIMIZED=$(cat <<'EOF'
WITH ERC20_Contracts AS (
    -- CTE 1: Filters the small 'contracts' dimension table once to identify ERC20s.
    SELECT address 
    FROM `bigquery-public-data.crypto_ethereum_classic.contracts` 
    WHERE is_erc20 = TRUE
),
MonthlyLogCounts AS (
    -- CTE 2: Filters early and aggregates the massive 'logs' table to find high-activity contracts (> 1,000 logs/month).
    SELECT
        t1.address,
        FORMAT_DATE('%Y-%m', t1.block_timestamp) AS transaction_month, 
        COUNT(t1.log_index) AS log_event_count 
    FROM
        `bigquery-public-data.crypto_ethereum_classic.logs` AS t1
    INNER JOIN
        ERC20_Contracts AS t2 ON t1.address = t2.address
    GROUP BY
        1, 2
    HAVING
        log_event_count > 1000
),
FrequentTopics AS (
    -- CTE 3: Joins the already filtered, small result from CTE 2 back to the 'logs' table
    -- only for the relevant contracts/months to find the topic frequency (event signature).
    SELECT
        t1.address,
        t1.transaction_month,
        topic,
        -- Applies a rank over the small, relevant subset of data.
        ROW_NUMBER() OVER (PARTITION BY t1.address, t1.transaction_month ORDER BY COUNT(topic) DESC) AS topic_rank
    FROM
        MonthlyLogCounts AS t1
    INNER JOIN
        `bigquery-public-data.crypto_ethereum_classic.logs` AS t2 
        ON t1.address = t2.address AND FORMAT_DATE('%Y-%m', t2.block_timestamp) = t1.transaction_month
    CROSS JOIN
        UNNEST(t2.topics) AS topic WITH OFFSET AS topic_index
    WHERE
        topic_index = 0 -- Isolates the event signature hash (topics[0])
    GROUP BY
        1, 2, 3
)
-- Final Query: Selects the result ranked 1 (the most frequent event hash) for each contract/month.
SELECT
    COUNT(DISTINCT address) AS unique_erc20_contracts_exceeding_1k,
    ARRAY_AGG(
        STRUCT(t1.address, t1.transaction_month, t1.topic AS most_frequent_signature_hash) 
        ORDER BY t1.address, t1.transaction_month
    ) AS details_by_contract_and_month
FROM FrequentTopics AS t1
WHERE t1.topic_rank = 1
EOF
)

QUERY_PEAK_SECURITY_UNOPTIMIZED=$(cat <<'EOF'
SELECT
    t1.miner,
    t1.gas_limit
FROM
    `bigquery-public-data.crypto_ethereum_classic.blocks` AS t1
WHERE
    t1.total_difficulty = (
        -- This forces a scan of the blocks table
        SELECT
            MAX(total_difficulty)
        FROM
            `bigquery-public-data.crypto_ethereum_classic.blocks`
    )
LIMIT 1
EOF
)

QUERY_TOP_INTERNAL_UNOPTIMIZED=$(cat <<'EOF'
SELECT
    t.to_address,
    SUM(t.value) AS total_value_received_wei
FROM
    `bigquery-public-data.crypto_ethereum_classic.traces` AS t
WHERE
    t.trace_type = 'call'
    AND t.status = 1
    AND (t.call_type NOT IN ('delegatecall', 'callcode', 'staticcall') OR t.call_type IS NULL)
    AND t.block_timestamp >= '2020-01-01 00:00:00 UTC'
    AND t.block_timestamp < '2020-01-08 00:00:00 UTC'
    AND t.to_address IS NOT NULL
GROUP BY
    t.to_address
ORDER BY
    total_value_received_wei DESC
LIMIT 10
EOF
)

QUERY_TOP_SENDER_UNOPTIMIZED=$(cat <<'EOF'
WITH TopSenders AS (
    -- CTE 1: Identify the top 5 addresses based on the count of successful transactions
    SELECT
        t.from_address AS address,
        COUNT(t.hash) AS transaction_count
    FROM
        `bigquery-public-data.crypto_ethereum_classic.transactions` AS t
    WHERE
        t.receipt_status = 1 
        AND t.block_timestamp >= '2020-01-01 00:00:00 UTC' 
        AND t.block_timestamp < '2020-04-01 00:00:00 UTC'  
    GROUP BY
        1
    ORDER BY
        transaction_count DESC
    LIMIT 5
),

TotalFees AS (
    -- CTE 2: Requires a second scan of the 'transactions' table unnecessarily
    SELECT
        t.from_address AS address,
        SUM(CAST(t.gas_price AS NUMERIC) * CAST(t.receipt_gas_used AS NUMERIC)) AS total_fees_paid
    FROM
        `bigquery-public-data.crypto_ethereum_classic.transactions` AS t
    INNER JOIN
        TopSenders AS s ON t.from_address = s.address
    WHERE
        t.block_timestamp >= '2020-01-01 00:00:00 UTC'
        AND t.block_timestamp < '2020-04-01 00:00:00 UTC'
        AND t.receipt_status = 1
    GROUP BY
        1
),

TotalValueSent AS (
    -- CTE 3: Scans the 'traces' table
    SELECT
        tr.from_address AS address,
        SUM(tr.value) AS total_value_sent
    FROM
        `bigquery-public-data.crypto_ethereum_classic.traces` AS tr
    INNER JOIN
        TopSenders AS s ON tr.from_address = s.address
    WHERE
        tr.block_timestamp >= '2020-01-01 00:00:00 UTC'  
        AND tr.block_timestamp < '2020-04-01 00:00:00 UTC' 
    GROUP BY
        1
)

-- Final SELECT: Joins the calculated fees and values to find the net ether flow
SELECT
    f.address,
    v.total_value_sent,
    f.total_fees_paid,
    v.total_value_sent - f.total_fees_paid AS net_ether_flow_wei
FROM
    TotalFees AS f
INNER JOIN
    TotalValueSent AS v ON f.address = v.address
ORDER BY
    net_ether_flow_wei DESC
LIMIT 100
EOF
)

# --- Main Execution ---

# Array of query variables, in the order they appear in the JSON file
QUERIES=(
    "$QUERY_DAILY_AVG_UNOPTIMIZED"
    "$QUERY_ERC20_UNOPTIMIZED"
    "$QUERY_PEAK_SECURITY_UNOPTIMIZED"
    "$QUERY_TOP_INTERNAL_UNOPTIMIZED"
    "$QUERY_TOP_SENDER_UNOPTIMIZED"
)

TEMP_JSON_FILE="temp_dataset.json"
cp "$EVAL_DATASET_FILE" "$TEMP_JSON_FILE"

for i in "${!QUERIES[@]}"; do
    query_content="${QUERIES[$i]}"
    query_name="Unoptimized Query #$((i + 1))"

    echo "=================================================="
    echo "Executing $query_name"
    echo "--------------------------------------------------"
    echo "[INFO] Preparing to execute: $query_name"
    echo "[INFO] Query Content:"
    echo "$query_content"
    echo "--------------------------------------------------"
    echo "[INFO] Submitting query to BigQuery..."

    # Submit the query and capture the job ID
    job_submission_output=$(bq query \
        --project_id="$GOOGLE_CLOUD_PROJECT" \
        --nouse_cache \
        --nosync \
        --use_legacy_sql=false \
        --format=json \
        --location=US \
        "$query_content" 2>&1)
    
    echo "[INFO] bq command finished."

    # Check for bq query exit code
    if [ $? -ne 0 ]; then
        echo "  [FAILURE] bq query command failed for query: $query_name."
        echo "  => BQ SUBMISSION OUTPUT:"
        echo "$job_submission_output"
        rm "$TEMP_JSON_FILE"
        exit 1
    fi

    echo "  [SUCCESS] Query submitted."
    job_id=$(echo "$job_submission_output" | jq -r .jobReference.jobId 2>/dev/null)
    location=$(echo "$job_submission_output" | jq -r .jobReference.location 2>/dev/null)

    if [ -z "$job_id" ] || [ -z "$location" ]; then
        echo "  [FAILURE] Failed to parse job ID or location from bq output for query: $query_name."
        echo "  => BQ SUBMISSION OUTPUT:"
        echo "$job_submission_output"
        rm "$TEMP_JSON_FILE"
        exit 1
    fi

    full_job_id="${GOOGLE_CLOUD_PROJECT}:${location}.${job_id}"
    echo "  *** Full Job ID: $full_job_id ***"

    # Update the prompt in the temporary JSON file
    new_prompt="Can you optimize the following job id: ${full_job_id}"
    
    jq --argjson index "$i" --arg new_prompt "$new_prompt" \
        '.[$index].prompt = $new_prompt' \
        "$TEMP_JSON_FILE" > "${TEMP_JSON_FILE}.tmp" && mv "${TEMP_JSON_FILE}.tmp" "$TEMP_JSON_FILE"

    echo "  Updated dataset in memory for job $((i + 1))"
done

# Replace the original file with the updated one
mv "$TEMP_JSON_FILE" "$EVAL_DATASET_FILE"

echo "==========================================================="
echo "Script finished at $(date)."
echo "Successfully populated '$EVAL_DATASET_FILE' with new BigQuery job IDs."
