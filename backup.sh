#!/bin/bash

set -o errexit -o nounset -o pipefail

export AWS_PAGER=""

# ── Sentry Cron Monitor check-ins (optional) ───────────────────────────────────────────────
# Sentry alerts on a FAILED run (status=error), on a MISSED run (no check-in within the schedule
# + checkin_margin) and on a run that never finishes (in_progress longer than max_runtime). The
# missed-run case is what catches a backup that silently stopped running.
#
# Where check-ins go (first one set wins):
#   SENTRY_CRONS_URL  the monitor's full check-in URL, as Sentry's Crons setup page shows it:
#                     https://o<ORG>.ingest.<region>.sentry.io/api/<PROJECT>/cron/<SLUG>/<KEY>/
#   SENTRY_DSN        a project DSN; the URL is built from it with SENTRY_MONITOR_SLUG
#                     (default checkam-db-backup, the monitor that already exists)
# Neither set = no check-ins at all.
#
# Every check-in sends monitor_config, so Sentry creates the monitor on the first run, or
# brings an existing one's settings in line with this file. Keep SENTRY_SCHEDULE equal to the
# Render cron schedule (UTC).
#
# Best-effort by design: a check-in never fails the backup. curl has a 10 s cap and any problem
# is logged as a warning (status only, never the URL: it holds the project key).
SENTRY_SCHEDULE="${SENTRY_SCHEDULE:-0 3 * * *}"

sentry_crons_url() {
    if [ -n "${SENTRY_CRONS_URL:-}" ]; then
        echo "$SENTRY_CRONS_URL"
        return
    fi
    local dsn="${SENTRY_DSN:-}"
    # https://<public_key>@<host>/<project_id>
    if [[ "$dsn" =~ ^(https?)://([^:@/]+)(:[^@/]*)?@([^/]+)/(.+/)?([0-9]+)/?$ ]]; then
        local scheme="${BASH_REMATCH[1]}" key="${BASH_REMATCH[2]}" host="${BASH_REMATCH[4]}"
        local path="${BASH_REMATCH[5]}" project="${BASH_REMATCH[6]}"
        echo "${scheme}://${host}/${path}api/${project}/cron/${SENTRY_MONITOR_SLUG:-checkam-db-backup}/${key}/"
    elif [ -n "$dsn" ]; then
        echo "Warning: SENTRY_DSN is not a valid DSN; skipping Sentry check-ins." >&2
    fi
}
SENTRY_URL="$(sentry_crons_url)"

# One id per run links in_progress to its ok/error. /proc is there on Render's Linux hosts;
# without it, Sentry pairs the closing check-in with the open one by itself.
SENTRY_CHECK_IN_ID="$(cat /proc/sys/kernel/random/uuid 2>/dev/null || true)"

sentry_checkin() {
    local status="$1"
    [ -n "$SENTRY_URL" ] || return 0
    local id_field=""
    [ -z "$SENTRY_CHECK_IN_ID" ] || id_field="\"check_in_id\": \"${SENTRY_CHECK_IN_ID}\", "
    local body
    body="{${id_field}\"status\": \"${status}\", \"monitor_config\": {\"schedule\": {\"type\": \"crontab\", \"value\": \"${SENTRY_SCHEDULE}\"}, \"timezone\": \"UTC\", \"checkin_margin\": 30, \"max_runtime\": 60, \"failure_issue_threshold\": 1, \"recovery_threshold\": 1}}"
    local code
    code="$(curl -s -m 10 -o /dev/null -w '%{http_code}' -X POST \
        -H 'Content-Type: application/json' --data-raw "$body" "$SENTRY_URL" || true)"
    case "$code" in
        2??) ;;
        *) echo "Warning: Sentry check-in '${status}' was not accepted (HTTP ${code:-none})." >&2 ;;
    esac
    return 0
}

# errexit fires on the first failed command, so any real failure exits non-zero. main() sends
# 'ok' on success and returns 0, so this EXIT trap only reports 'error' on an actual failure.
report_failure_on_error() {
    local rc=$?
    [ "$rc" -eq 0 ] || sentry_checkin error
}
trap report_failure_on_error EXIT
# A stop by signal exits non-zero, so the EXIT trap reports it as a failure too.
trap 'exit 143' TERM
trap 'exit 130' INT

s3() {
    aws s3 --region "$AWS_REGION" "$@"
}

s3api() {
    aws s3api "$1" --region "$AWS_REGION" --bucket "$S3_BUCKET_NAME" "${@:2}"
}

bucket_exists() {
    s3 ls "$S3_BUCKET_NAME" &> /dev/null
}

create_bucket() {
    echo "Bucket $S3_BUCKET_NAME doesn't exist. Creating it now..."

    # create bucket
    # us-east-1 rejects a LocationConstraint; every other region requires it
    if [ "$AWS_REGION" = "us-east-1" ]; then
        s3api create-bucket \
            --object-ownership BucketOwnerEnforced
    else
        s3api create-bucket \
            --create-bucket-configuration LocationConstraint="$AWS_REGION" \
            --object-ownership BucketOwnerEnforced
    fi

    # block public access
    s3api put-public-access-block \
        --public-access-block-configuration \
        "BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true"

    # enable versioning for objects in the bucket
    s3api put-bucket-versioning --versioning-configuration Status=Enabled

    # encrypt objects in the bucket
    s3api put-bucket-encryption \
      --server-side-encryption-configuration \
      '{"Rules": [{"ApplyServerSideEncryptionByDefault": {"SSEAlgorithm": "AES256"}}]}'
}

ensure_bucket_exists() {
    if bucket_exists; then
        return
    fi
    create_bucket
}

pg_dump_database() {
    pg_dump  --no-owner --no-privileges --clean --if-exists --quote-all-identifiers "$DATABASE_URL"
}

upload_to_bucket() {
    # if the zipped backup file is larger than 50 GB add the --expected-size option
    # see https://docs.aws.amazon.com/cli/latest/reference/s3/cp.html
    s3 cp - "s3://$S3_BUCKET_NAME/$(date +%Y/%m/%d/backup-%H-%M-%S.sql.gz)"
}

main() {
    sentry_checkin in_progress
    ensure_bucket_exists
    echo "Taking backup and uploading it to S3..."
    pg_dump_database | gzip | upload_to_bucket
    echo "Done."
    sentry_checkin ok
}

main
