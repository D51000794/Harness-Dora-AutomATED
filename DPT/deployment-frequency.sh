#!/bin/bash
set -euo pipefail

command -v curl >/dev/null 2>&1 || { echo >&2 "curl is required but not installed."; exit 1; }
command -v jq >/dev/null 2>&1 || { echo >&2 "jq is required but not installed."; exit 1; }
command -v gcloud >/dev/null 2>&1 || { echo >&2 "gcloud CLI is required but not installed."; exit 1; }

METRICS_NAME="${METRICS_NAME:-DeploymentFrequency}"
APP_NAME="${APP_NAME:-Harness}"
ORG_ID="${ORG_ID:-Doctoral_Progress_Tracker}"
PROJECT_ID="${PROJECT_ID:-Build_Deploy}"
PIPELINE_ID="${PIPELINE_ID:-Doctoral_Progress_Tracker}"
INSTITUTION="${INSTITUTION:-}"
ENVIRONMENT="${ENVIRONMENT:-dev}"

END_TIME="${END_TIME:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
START_TIME="${START_TIME:-$(date -u -d '7 days ago' +%Y-%m-%dT%H:%M:%SZ)}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --org) ORG_ID="$2"; shift 2 ;;
    --project) PROJECT_ID="$2"; shift 2 ;;
    --pipeline) PIPELINE_ID="$2"; shift 2 ;;
    --institution) INSTITUTION="$2"; shift 2 ;;
    --start) START_TIME="$2"; shift 2 ;;
    --end) END_TIME="$2"; shift 2 ;;
    --metrics-name) METRICS_NAME="$2"; shift 2 ;;
    --env) ENVIRONMENT="$2"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

DEV_SA_KEY="${DEV_SA_KEY:-/home/peservices/gcp/keys/atge-dev-sa.json}"
PROD_SA_KEY="${PROD_SA_KEY:-/home/peservices/gcp/keys/atge-prod-sa.json}"

case "$ENVIRONMENT" in
  dev)  GCS_BUCKET="gs://gcp-atge-inbound-extracts-dev/harness/Doctoral_Progress_Tracker/deployment_frequency/";  SA_KEY="$DEV_SA_KEY" ;;
  prod) GCS_BUCKET="gs://gcp-atge-inbound-extracts-prod/harness/Doctoral_Progress_Tracker/deployment_frequency/"; SA_KEY="$PROD_SA_KEY" ;;
  *) echo "Error: ENVIRONMENT must be 'dev' or 'prod', got '$ENVIRONMENT'" >&2; exit 1 ;;
esac

PREVIOUS_ACCOUNT="$(gcloud auth list --filter=status:ACTIVE --format='value(account)' 2>/dev/null || true)"
echo "Activating ${ENVIRONMENT} service account for GCS upload..."
if [[ ! -f "$SA_KEY" ]]; then
  echo "Error: service account key not found at $SA_KEY" >&2
  exit 1
fi
gcloud auth activate-service-account --key-file="$SA_KEY"

API_URL="http://10.100.6.201:8000/api/harness/deployment-frequency"
OUTPUT_FILE="$(mktemp /tmp/api_response.XXXXXX.json)"
FINAL_FILE="${PIPELINE_ID}${INSTITUTION:+_${INSTITUTION}}_${METRICS_NAME}_$(date -u +%Y%m%d%H%M%S).ndjson"

echo "Calling API for ${ORG_ID}/${PROJECT_ID}/${PIPELINE_ID}${INSTITUTION:+ (institution=${INSTITUTION})} (${START_TIME} -> ${END_TIME})..."
CURL_RC=0
HTTP_CODE="$(curl -s -G "${API_URL}" \
  --data-urlencode "project_id=${PROJECT_ID}" \
  --data-urlencode "pipeline_id=${PIPELINE_ID}" \
  --data-urlencode "org_id=${ORG_ID}" \
  --data-urlencode "start_ts=${START_TIME}" \
  --data-urlencode "end_ts=${END_TIME}" \
  ${INSTITUTION:+--data-urlencode "institution=${INSTITUTION}"} \
  -H "accept: application/json" \
  -o "$OUTPUT_FILE" -w '%{http_code}')" || CURL_RC=$?
if (( CURL_RC != 0 )); then
  echo "Error: API call failed for pipeline ${PIPELINE_ID}: curl exit ${CURL_RC} (7 = cannot connect to the API, 28 = timed out). URL: ${API_URL}" >&2
  rm -f "$OUTPUT_FILE"; exit 1
fi
if [[ "$HTTP_CODE" != 2* ]]; then
  echo "Error: API call failed for pipeline ${PIPELINE_ID}: HTTP ${HTTP_CODE} from ${API_URL}" >&2
  echo "  Response: $(head -c 1500 "$OUTPUT_FILE" 2>/dev/null)" >&2
  rm -f "$OUTPUT_FILE"; exit 1
fi

if ! jq empty "$OUTPUT_FILE" 2>/dev/null; then
  echo "Error: API response is not valid JSON." >&2
  cat "$OUTPUT_FILE" >&2
  rm -f "$OUTPUT_FILE"; exit 1
fi

# UNVERIFIED: deployment frequency APIs often return a LIST of deployments
# rather than one summary object. If so, this mapping needs to become
# `jq -c '.deployments[] | {...}'` (or similar) instead of a single object.
# Confirm the real shape before trusting this data.
jq -c '{
  record_type:              "summary",
    deployments_per_day:      .deployment_frequency.deployments_per_day,
    deployments_per_week:     .deployment_frequency.deployments_per_week,
    deployments_per_month:    .deployment_frequency.deployments_per_month,
    total_deployments:        .deployment_frequency.total_deployments,
    successful_deployments_count: (.deployment_frequency.successful_deployments // null),
    failed_deployments_count:  (.deployment_frequency.failed_deployments // null),
    aborted_deployments_count: (.deployment_frequency.aborted_deployments // null),
    ignore_failed_deployments_count: (.deployment_frequency.ignore_failed_deployments // null),
    monthly_deployments:      (.deployment_frequency.monthly // []),
    time_range_days:          .deployment_frequency.time_range_days,
    start_date:               .deployment_frequency.start_date,
    end_date:                 .deployment_frequency.end_date,
    frequency_category:       .deployment_frequency.frequency_category,
    data_quality:             .deployment_frequency.data_quality,
    warning:                  .deployment_frequency.warning,
    message:                  .deployment_frequency.message,
    total_executions:         .metadata.total_items,
    pipeline_id:              .pipeline_id,
    pipeline_name:            .pipeline_name,
    institution:              (.institution // ((.tags // {}) | to_entries | map(select(.key | ascii_downcase == "institution")) | .[0].value)),
    tags:                     ((.tags // {}) | tojson),
    environment:              .environment,
    latest_execution_id:      (.executions[0].execution_id // null),
    latest_deployment_start:  (.executions[0].deployment_start // null),
    latest_deployment_end:    (.executions[0].deployment_end // null),
    executions:               (.executions // []),
    successful_deployments:   (if .executions == null then null else ([.executions[] | select(((.status // "") | ascii_downcase) == "success" or ((.status // "") | ascii_downcase) == "succeeded")] | length) end),
    pipelines_checked:        .pipelines_checked,
    time_range_start:         .time_range.start,
    time_range_end:           .time_range.end,
    account_id:               .metadata.account_id,
    org_id:                   .metadata.org_id,
    project_id:               .metadata.project_id,
    start_time_iso:           .metadata.start_time_iso,
    end_time_iso:             .metadata.end_time_iso,
    start_time_ms:            .metadata.start_time_ms,
    end_time_ms:              .metadata.end_time_ms,
    total_pages:              .metadata.total_pages,
    total_items:              .metadata.total_items,
    page_size:                .metadata.page_size
}' "$OUTPUT_FILE" > "$FINAL_FILE"

if [[ ! -s "$FINAL_FILE" ]]; then
  echo "Error: NDJSON output is empty for pipeline ${PIPELINE_ID}." >&2
  rm -f "$OUTPUT_FILE" "$FINAL_FILE"; exit 1
fi
echo "NDJSON saved to $FINAL_FILE"
cat "$FINAL_FILE"

echo "Uploading $FINAL_FILE to ${GCS_BUCKET} (${ENVIRONMENT})..."
if ! gcloud storage cp "$FINAL_FILE" "$GCS_BUCKET"; then
  echo "Error: Failed to upload $FINAL_FILE to $GCS_BUCKET" >&2
  rm -f "$OUTPUT_FILE" "$FINAL_FILE"; exit 1
fi
echo "Successfully uploaded to $GCS_BUCKET"

if [[ -n "$PREVIOUS_ACCOUNT" ]]; then
  gcloud config set account "$PREVIOUS_ACCOUNT" >/dev/null 2>&1 || true
fi

rm -f "$OUTPUT_FILE" "$FINAL_FILE"
echo "Done."