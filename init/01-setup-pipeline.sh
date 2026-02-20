#!/bin/bash
# ──────────────────────────────────────────────────────────────
#  LocalStack Init Hook — /etc/localstack/init/ready.d/
#  Auto-runs when LocalStack is healthy. Uses awslocal.
# ──────────────────────────────────────────────────────────────
set -euo pipefail

BUCKET="ocr-documents"
UPLOAD_QUEUE="ocr-upload-queue"
STATUS_QUEUE="ocr-status-queue"
LAMBDA_NAME="ocr-processor"
REGION="us-east-1"
ACCOUNT="000000000000"

# Lambda runs in a Docker container on the ocr-pipeline network
# so it reaches LocalStack via hostname "localstack", NOT localhost
LAMBDA_ENDPOINT="http://localstack:4566"

echo ""
echo "╔═══════════════════════════════════════════════╗"
echo "║  🚀 Initializing OCR Pipeline                 ║"
echo "╚═══════════════════════════════════════════════╝"
echo ""

# ─── 1. S3 Bucket ──────────────────────────────────
echo "📦 [1/7] Creating S3 bucket: ${BUCKET}"
awslocal s3 mb "s3://${BUCKET}" 2>/dev/null || echo "   ↳ already exists"

echo "   ↳ Setting CORS"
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
echo "📬 [2/7] Creating SQS queues"

UPLOAD_QUEUE_URL=$(awslocal sqs create-queue \
  --queue-name "${UPLOAD_QUEUE}" \
  --attributes '{"VisibilityTimeout":"300","ReceiveMessageWaitTimeSeconds":"5"}' \
  --query 'QueueUrl' --output text)
echo "   ↳ Upload: ${UPLOAD_QUEUE_URL}"

STATUS_QUEUE_URL=$(awslocal sqs create-queue \
  --queue-name "${STATUS_QUEUE}" \
  --attributes '{"VisibilityTimeout":"30","ReceiveMessageWaitTimeSeconds":"5","MessageRetentionPeriod":"3600"}' \
  --query 'QueueUrl' --output text)
echo "   ↳ Status: ${STATUS_QUEUE_URL}"

UPLOAD_QUEUE_ARN=$(awslocal sqs get-queue-attributes \
  --queue-url "${UPLOAD_QUEUE_URL}" \
  --attribute-names QueueArn \
  --query 'Attributes.QueueArn' --output text)
echo "   ↳ Upload ARN: ${UPLOAD_QUEUE_ARN}"

# ─── 3. S3 → SQS Notification ─────────────────────
echo "🔗 [3/7] S3 event notifications → SQS"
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
echo "   ↳ Configured: s3://${BUCKET}/uploads/* → ${UPLOAD_QUEUE}"

# ─── 4. IAM Role ──────────────────────────────────
echo "🔑 [4/7] IAM role"
awslocal iam create-role \
  --role-name lambda-ocr-role \
  --assume-role-policy-document '{
    "Version":"2012-10-17",
    "Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]
  }' 2>/dev/null || echo "   ↳ exists"

for POLICY in AmazonS3FullAccess AmazonSQSFullAccess CloudWatchLogsFullAccess; do
  awslocal iam attach-role-policy \
    --role-name lambda-ocr-role \
    --policy-arn "arn:aws:iam::aws:policy/${POLICY}" 2>/dev/null || true
done
echo "   ↳ Policies attached"

# ─── 5. Package Lambda with dependencies ──────────
echo "⚡ [5/7] Packaging Lambda + dependencies"

cd /tmp && rm -rf lambda_build && mkdir lambda_build

# Copy source
cp /opt/lambda-src/ocr_function.py lambda_build/
echo "   ↳ Source copied"

# Install pypdf for real PDF text extraction
pip install pypdf -t lambda_build/ --quiet --no-cache-dir 2>/dev/null || \
  pip3 install pypdf -t lambda_build/ --quiet --no-cache-dir 2>/dev/null || \
  echo "   ⚠ pypdf install failed — will use fallback PDF parser"
echo "   ↳ Dependencies installed"

# Zip everything
cd lambda_build
zip -r /tmp/lambda.zip . -q
cd /tmp
ZIPSIZE=$(du -h /tmp/lambda.zip | cut -f1)
echo "   ↳ Package: ${ZIPSIZE}"

# ─── 6. Deploy Lambda ─────────────────────────────
echo "⚡ [6/7] Deploying Lambda: ${LAMBDA_NAME}"

awslocal lambda delete-function --function-name "${LAMBDA_NAME}" 2>/dev/null || true

# STATUS_QUEUE_URL for the Lambda — it runs in a Docker container
# on the ocr-pipeline network, so it must use "localstack" hostname
LAMBDA_STATUS_QUEUE="${LAMBDA_ENDPOINT}/${ACCOUNT}/${STATUS_QUEUE}"

awslocal lambda create-function \
  --function-name "${LAMBDA_NAME}" \
  --runtime python3.12 \
  --handler ocr_function.handler \
  --role "arn:aws:iam::${ACCOUNT}:role/lambda-ocr-role" \
  --zip-file fileb:///tmp/lambda.zip \
  --timeout 120 \
  --memory-size 512 \
  --environment "Variables={
    AWS_ENDPOINT_URL=${LAMBDA_ENDPOINT},
    AWS_DEFAULT_REGION=${REGION},
    STATUS_QUEUE_URL=${LAMBDA_STATUS_QUEUE},
    RESULT_BUCKET=${BUCKET}
  }"
echo "   ↳ Created"

# Wait for Active state
echo "   ↳ Waiting for Active state..."
for i in $(seq 1 30); do
  STATE=$(awslocal lambda get-function --function-name "${LAMBDA_NAME}" \
    --query 'Configuration.State' --output text 2>/dev/null || echo "Pending")
  if [ "${STATE}" = "Active" ] || [ "${STATE}" = "active" ]; then
    echo "   ↳ ✅ Lambda is Active"
    break
  fi
  echo "   ↳ State: ${STATE} (attempt ${i}/30)"
  sleep 2
done

# ─── 7. SQS → Lambda Trigger ──────────────────────
echo "🔗 [7/7] SQS → Lambda event source mapping"

# Delete any existing mappings first
EXISTING=$(awslocal lambda list-event-source-mappings \
  --function-name "${LAMBDA_NAME}" \
  --query 'EventSourceMappings[].UUID' --output text 2>/dev/null || echo "")

for UUID in ${EXISTING}; do
  if [ "${UUID}" != "None" ] && [ -n "${UUID}" ]; then
    echo "   ↳ Removing old mapping: ${UUID}"
    awslocal lambda delete-event-source-mapping --uuid "${UUID}" 2>/dev/null || true
  fi
done

sleep 2

ESM_UUID=$(awslocal lambda create-event-source-mapping \
  --function-name "${LAMBDA_NAME}" \
  --event-source-arn "${UPLOAD_QUEUE_ARN}" \
  --batch-size 1 \
  --enabled \
  --query 'UUID' --output text 2>/dev/null || echo "FAILED")
echo "   ↳ Mapping UUID: ${ESM_UUID}"

sleep 2

# ─── Verify ───────────────────────────────────────
echo ""
echo "🔍 Verification:"

echo "   S3:"
awslocal s3 ls 2>/dev/null | sed 's/^/     /'

echo "   SQS:"
awslocal sqs list-queues --query 'QueueUrls[]' --output text 2>/dev/null | tr '\t' '\n' | sed 's/^/     /'

echo "   Lambda:"
awslocal lambda list-functions \
  --query 'Functions[].{Name:FunctionName,Runtime:Runtime}' --output table 2>/dev/null | sed 's/^/     /'

echo "   Event Source Mappings:"
awslocal lambda list-event-source-mappings --function-name "${LAMBDA_NAME}" \
  --query 'EventSourceMappings[].{UUID:UUID,State:State,Src:EventSourceArn}' --output table 2>/dev/null | sed 's/^/     /'

echo "   S3 Notifications:"
awslocal s3api get-bucket-notification-configuration --bucket "${BUCKET}" 2>/dev/null | sed 's/^/     /'

# ─── End-to-end smoke test ────────────────────────
echo ""
echo "🧪 Running smoke test..."

# Create a test file
echo "Hello OCR Pipeline! This is a test document for text extraction." > /tmp/test-ocr.txt
awslocal s3 cp /tmp/test-ocr.txt "s3://${BUCKET}/uploads/test-smoke.txt" --quiet

echo "   ↳ Uploaded test file to s3://${BUCKET}/uploads/test-smoke.txt"
echo "   ↳ Waiting 10s for pipeline to process..."
sleep 10

# Check if result appeared
RESULT=$(awslocal s3 ls "s3://${BUCKET}/results/uploads/" 2>/dev/null || echo "")
if [ -n "${RESULT}" ]; then
  echo "   ↳ ✅ Pipeline working! Results found in S3."
  awslocal s3 ls "s3://${BUCKET}/results/" --recursive 2>/dev/null | sed 's/^/     /'
else
  echo "   ↳ ⚠ No results yet — check 'docker logs localstack' for errors."
  echo "   ↳ Checking SQS upload queue depth..."
  awslocal sqs get-queue-attributes \
    --queue-url "${UPLOAD_QUEUE_URL}" \
    --attribute-names ApproximateNumberOfMessages ApproximateNumberOfMessagesNotVisible \
    2>/dev/null | sed 's/^/     /'
fi

# Check Lambda logs
echo "   ↳ Recent Lambda log:"
LOG_GROUP="/aws/lambda/${LAMBDA_NAME}"
LOG_STREAM=$(awslocal logs describe-log-streams \
  --log-group-name "${LOG_GROUP}" \
  --order-by LastEventTime --descending --limit 1 \
  --query 'logStreams[0].logStreamName' --output text 2>/dev/null || echo "NONE")

if [ "${LOG_STREAM}" != "NONE" ] && [ "${LOG_STREAM}" != "None" ] && [ -n "${LOG_STREAM}" ]; then
  awslocal logs get-log-events \
    --log-group-name "${LOG_GROUP}" \
    --log-stream-name "${LOG_STREAM}" \
    --limit 5 \
    --query 'events[].message' --output text 2>/dev/null | head -10 | sed 's/^/     /'
else
  echo "     No Lambda logs yet"
fi

echo ""
echo "╔═══════════════════════════════════════════════╗"
echo "║  ✅  Pipeline Ready                            ║"
echo "║                                                ║"
echo "║  Frontend  → http://localhost:8080             ║"
echo "║  LocalStack → http://localhost:4566            ║"
echo "║                                                ║"
echo "║  Upload → S3 → SQS → Lambda → OCR → Results   ║"
echo "╚═══════════════════════════════════════════════╝"
echo ""
