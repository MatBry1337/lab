#!/usr/bin/env bash
# etcd-backup.sh — snapshot → verify → gzip → upload to S3 → rotate old backups
set -euo pipefail

TIMESTAMP=$(date -u +%Y%m%dT%H%M%SZ)
SNAPSHOT_FILE="/tmp/etcd-snapshot-${TIMESTAMP}.db"
GZIP_FILE="${SNAPSHOT_FILE}.gz"
S3_KEY="etcd-backups/${TIMESTAMP}.db.gz"

echo "==> [1/5] Taking etcd snapshot..."
ETCDCTL_API=3 etcdctl snapshot save "${SNAPSHOT_FILE}" \
  --endpoints="${ETCD_ENDPOINTS}" \
  --cacert="${ETCD_CACERT}" \
  --cert="${ETCD_CERT}" \
  --key="${ETCD_KEY}"

echo "==> [2/5] Verifying snapshot..."
ETCDCTL_API=3 etcdctl snapshot status "${SNAPSHOT_FILE}" --write-out=table

echo "==> [3/5] Compressing snapshot..."
gzip "${SNAPSHOT_FILE}"

echo "==> [4/5] Uploading to s3://${S3_BUCKET}/${S3_KEY}..."
aws s3 cp "${GZIP_FILE}" "s3://${S3_BUCKET}/${S3_KEY}" \
  --storage-class STANDARD_IA

echo "==> [5/5] Rotating backups older than 30 days..."
CUTOFF=$(date -u -d '30 days ago' +%Y%m%dT%H%M%SZ 2>/dev/null \
         || date -u -v-30d +%Y%m%dT%H%M%SZ)   # GNU / BSD fallback
aws s3 ls "s3://${S3_BUCKET}/etcd-backups/" \
  | awk '{print $4}' \
  | while read -r key; do
      ts="${key%.db.gz}"
      if [[ "${ts}" < "${CUTOFF}" ]]; then
        echo "    Deleting old backup: ${key}"
        aws s3 rm "s3://${S3_BUCKET}/etcd-backups/${key}"
      fi
    done

# Optional: send a heartbeat metric to CloudWatch so you can alert on silence
if [[ -n "${CLOUDWATCH_NAMESPACE:-}" ]]; then
  aws cloudwatch put-metric-data \
    --namespace "${CLOUDWATCH_NAMESPACE}" \
    --metric-name "etcdBackupSuccess" \
    --value 1 \
    --unit Count
fi

echo "==> Backup complete: s3://${S3_BUCKET}/${S3_KEY}"
