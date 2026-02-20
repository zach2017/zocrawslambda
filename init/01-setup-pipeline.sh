#!/bin/bash
# ──────────────────────────────────────────────────────────────
#  LocalStack Init Hook — ready.d
#  Runs automatically when LocalStack services are healthy.
#  Uses 'awslocal' (pre-installed in the container).
# ──────────────────────────────────────────────────────────────
set -euo pipefail

BUCKET="ocr-documents"
UPLOAD_QUEUE="ocr-upload-queue"
STATUS_QUEUE="ocr-status-queue"
LAMBDA_NAME="ocr-processor"
REGION="us-east-1"
ACCOUNT="000000000000"

echo ""
echo "╔═══════════════════════════════════════════════╗"
echo "║  🚀 Initializing OCR Pipeline Resources       ║"
echo "╚═══════════════════════════════════════════════╝"
echo ""

# ─── 1. S3 Bucket ──────────────────────────────────
echo "📦 [1/6] Creating S3 bucket: ${BUCKET}"
awslocal s3 mb "s3://${BUCKET}" 2>/dev/null || echo "   ↳ already exists"

echo "   ↳ Setting CORS policy"
awslocal s3api put-bucket-cors --bucket "${BUCKET}" --cors-configuration '{
  "CORSRules": [{
    "AllowedOrigins": ["*"],
    "AllowedMethods": ["GET","PUT","POST","DELETE","HEAD"],
    "AllowedHeaders": ["*"],
    "ExposeHeaders": ["ETag","x-amz-request-id"],
    "MaxAgeSeconds": 3000
  }]
}'

# ─── 2. SQS Queues ────────────────────────────────
echo "📬 [2/6] Creating SQS queues"

UPLOAD_QUEUE_URL=$(awslocal sqs create-queue \
  --queue-name "${UPLOAD_QUEUE}" \
  --attributes '{
    "VisibilityTimeout":"120",
    "ReceiveMessageWaitTimeSeconds":"5"
  }' \
  --query 'QueueUrl' --output text)
echo "   ↳ Upload Queue: ${UPLOAD_QUEUE_URL}"

STATUS_QUEUE_URL=$(awslocal sqs create-queue \
  --queue-name "${STATUS_QUEUE}" \
  --attributes '{
    "VisibilityTimeout":"30",
    "ReceiveMessageWaitTimeSeconds":"5",
    "MessageRetentionPeriod":"3600"
  }' \
  --query 'QueueUrl' --output text)
echo "   ↳ Status Queue: ${STATUS_QUEUE_URL}"

UPLOAD_QUEUE_ARN=$(awslocal sqs get-queue-attributes \
  --queue-url "${UPLOAD_QUEUE_URL}" \
  --attribute-names QueueArn \
  --query 'Attributes.QueueArn' --output text)
echo "   ↳ Upload ARN:   ${UPLOAD_QUEUE_ARN}"

# ─── 3. S3 → SQS Event Notification ───────────────
echo "🔗 [3/6] Wiring S3 event notifications → SQS"
awslocal s3api put-bucket-notification-configuration \
  --bucket "${BUCKET}" \
  --notification-configuration '{
    "QueueConfigurations": [{
      "QueueArn": "'"${UPLOAD_QUEUE_ARN}"'",
      "Events": ["s3:ObjectCreated:*"],
      "Filter": {
        "Key": {
          "FilterRules": [{"Name":"prefix","Value":"uploads/"}]
        }
      }
    }]
  }'

# ─── 4. IAM Role ──────────────────────────────────
echo "🔑 [4/6] Creating IAM role"
awslocal iam create-role \
  --role-name lambda-ocr-role \
  --assume-role-policy-document '{
    "Version":"2012-10-17",
    "Statement":[{
      "Effect":"Allow",
      "Principal":{"Service":"lambda.amazonaws.com"},
      "Action":"sts:AssumeRole"
    }]
  }' 2>/dev/null || echo "   ↳ already exists"

# Attach policies for S3, SQS, Logs access
awslocal iam attach-role-policy \
  --role-name lambda-ocr-role \
  --policy-arn arn:aws:iam::aws:policy/AmazonS3FullAccess 2>/dev/null || true
awslocal iam attach-role-policy \
  --role-name lambda-ocr-role \
  --policy-arn arn:aws:iam::aws:policy/AmazonSQSFullAccess 2>/dev/null || true
awslocal iam attach-role-policy \
  --role-name lambda-ocr-role \
  --policy-arn arn:aws:iam::aws:policy/CloudWatchLogsFullAccess 2>/dev/null || true

# ─── 5. Lambda Function ───────────────────────────
echo "⚡ [5/6] Packaging & deploying Lambda: ${LAMBDA_NAME}"

# Package lambda from mounted source
cd /tmp
rm -rf lambda_pkg lambda_pkg.zip
mkdir lambda_pkg

if [ -f "/opt/lambda-src/ocr_function.py" ]; then
  cp /opt/lambda-src/ocr_function.py lambda_pkg/
  echo "   ↳ Copied lambda source from /opt/lambda-src/"
else
  echo "   ✗ ERROR: /opt/lambda-src/ocr_function.py not found!"
  exit 1
fi

cd lambda_pkg && zip -r /tmp/lambda_pkg.zip . > /dev/null && cd /tmp
echo "   ↳ Package size: $(du -h /tmp/lambda_pkg.zip | cut -f1)"

# Remove old function if exists
awslocal lambda delete-function --function-name "${LAMBDA_NAME}" 2>/dev/null || true

awslocal lambda create-function \
  --function-name "${LAMBDA_NAME}" \
  --runtime python3.11 \
  --handler ocr_function.handler \
  --role "arn:aws:iam::${ACCOUNT}:role/lambda-ocr-role" \
  --zip-file fileb:///tmp/lambda_pkg.zip \
  --timeout 120 \
  --memory-size 512 \
  --environment "Variables={AWS_ENDPOINT_URL=http://localhost:4566,AWS_DEFAULT_REGION=${REGION},STATUS_QUEUE_URL=http://localhost:4566/${ACCOUNT}/${STATUS_QUEUE},RESULT_BUCKET=${BUCKET}}"

echo "   ↳ Lambda created"

# Wait for lambda to be active
echo "   ↳ Waiting for function to be Active..."
for i in $(seq 1 15); do
  STATE=$(awslocal lambda get-function --function-name "${LAMBDA_NAME}" \
    --query 'Configuration.State' --output text 2>/dev/null || echo "Pending")
  if [ "${STATE}" = "Active" ]; then
    echo "   ↳ Lambda is Active"
    break
  fi
  sleep 1
done

# ─── 6. SQS → Lambda Trigger ──────────────────────
echo "🔗 [6/6] Creating SQS → Lambda event source mapping"
awslocal lambda create-event-source-mapping \
  --function-name "${LAMBDA_NAME}" \
  --event-source-arn "${UPLOAD_QUEUE_ARN}" \
  --batch-size 1 \
  --enabled 2>/dev/null || echo "   ↳ already exists"

# ─── Verify ───────────────────────────────────────
echo ""
echo "🔍 Verifying resources..."
echo ""
echo "   S3 Buckets:"
awslocal s3 ls 2>/dev/null | sed 's/^/     /'
echo ""
echo "   SQS Queues:"
awslocal sqs list-queues --query 'QueueUrls[]' --output text 2>/dev/null | tr '\t' '\n' | sed 's/^/     /'
echo ""
echo "   Lambda Functions:"
awslocal lambda list-functions --query 'Functions[].{Name:FunctionName,Runtime:Runtime,State:State}' --output table 2>/dev/null | sed 's/^/     /'
echo ""
echo "   Event Source Mappings:"
awslocal lambda list-event-source-mappings --function-name "${LAMBDA_NAME}" \
  --query 'EventSourceMappings[].{Source:EventSourceArn,State:State}' --output table 2>/dev/null | sed 's/^/     /'

echo ""
echo "╔═══════════════════════════════════════════════╗"
echo "║  ✅  All resources initialized!                ║"
echo "║                                                ║"
echo "║  Frontend  → http://localhost:8080             ║"
echo "║  LocalStack → http://localhost:4566            ║"
echo "║                                                ║"
echo "║  S3 → SQS → Lambda(OCR) → SQS → Frontend     ║"
echo "╚═══════════════════════════════════════════════╝"
echo ""
