#!/bin/bash
set -euo pipefail

BUCKET="ocr-documents"
UPLOAD_QUEUE="ocr-upload-queue"
STATUS_QUEUE="ocr-status-queue"
LAMBDA_NAME="ocr-processor"
REGION="us-east-1"
ACCOUNT="000000000000"

# Lambda runs in Docker on ocr-pipeline network:
#   localstack  → http://localstack:4566
#   ocr-service → http://ocr-service:5000
LAMBDA_ENDPOINT="http://localstack:4566"
OCR_ENDPOINT="http://ocr-service:5000"

echo ""
echo "╔═══════════════════════════════════════════════╗"
echo "║  🚀 Initializing OCR Pipeline                 ║"
echo "╚═══════════════════════════════════════════════╝"

# ─── 1. S3 Bucket ──────────────────────────────────
echo ""
echo "📦 [1/7] S3 bucket: ${BUCKET}"
awslocal s3 mb "s3://${BUCKET}" 2>/dev/null || echo "   exists"
awslocal s3api put-bucket-cors --bucket "${BUCKET}" --cors-configuration '{
  "CORSRules": [{
    "AllowedOrigins": ["*"],
    "AllowedMethods": ["GET","PUT","POST","DELETE","HEAD"],
    "AllowedHeaders": ["*"],
    "ExposeHeaders": ["ETag","x-amz-request-id"],
    "MaxAgeSeconds": 3000
  }]
}'
echo "   ✔ Created with CORS"

# ─── 2. SQS Queues ────────────────────────────────
echo ""
echo "📬 [2/7] SQS queues"
UPLOAD_QUEUE_URL=$(awslocal sqs create-queue \
  --queue-name "${UPLOAD_QUEUE}" \
  --attributes '{"VisibilityTimeout":"300","ReceiveMessageWaitTimeSeconds":"5"}' \
  --query 'QueueUrl' --output text)
echo "   ✔ ${UPLOAD_QUEUE}: ${UPLOAD_QUEUE_URL}"

STATUS_QUEUE_URL=$(awslocal sqs create-queue \
  --queue-name "${STATUS_QUEUE}" \
  --attributes '{"VisibilityTimeout":"30","ReceiveMessageWaitTimeSeconds":"5","MessageRetentionPeriod":"3600"}' \
  --query 'QueueUrl' --output text)
echo "   ✔ ${STATUS_QUEUE}: ${STATUS_QUEUE_URL}"

UPLOAD_QUEUE_ARN=$(awslocal sqs get-queue-attributes \
  --queue-url "${UPLOAD_QUEUE_URL}" \
  --attribute-names QueueArn \
  --query 'Attributes.QueueArn' --output text)

# ─── 3. S3 → SQS Notification ─────────────────────
echo ""
echo "🔗 [3/7] S3 notifications → SQS"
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
echo "   ✔ uploads/* → ${UPLOAD_QUEUE}"

# ─── 4. IAM Role ──────────────────────────────────
echo ""
echo "🔑 [4/7] IAM role"
awslocal iam create-role \
  --role-name lambda-ocr-role \
  --assume-role-policy-document '{
    "Version":"2012-10-17",
    "Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]
  }' 2>/dev/null || true
for P in AmazonS3FullAccess AmazonSQSFullAccess CloudWatchLogsFullAccess; do
  awslocal iam attach-role-policy --role-name lambda-ocr-role \
    --policy-arn "arn:aws:iam::aws:policy/${P}" 2>/dev/null || true
done
echo "   ✔ lambda-ocr-role"

# ─── 5. Package Lambda ────────────────────────────
echo ""
echo "⚡ [5/7] Packaging Lambda"
cd /tmp && rm -rf lambda_build lambda.zip && mkdir lambda_build

cp /opt/lambda-src/ocr_function.py lambda_build/

# VERIFY the Lambda code is the NEW version that calls ocr-service
echo ""
echo "   Verifying Lambda code is correct version..."
if grep -q "call_ocr\|ocr-service" lambda_build/ocr_function.py; then
  echo "   ✔ Has ocr-service HTTP call (correct)"
else
  echo "   ✗ FATAL: Lambda is missing ocr-service call — old code!"
  head -5 lambda_build/ocr_function.py | sed 's/^/     /'
  exit 1
fi
if grep -q "extract_text_from_image\|demo extract\|production use\|pytesseract Pillow\|apt install tesseract" lambda_build/ocr_function.py; then
  echo "   ✗ FATAL: Lambda has OLD fake OCR code!"
  exit 1
else
  echo "   ✔ No fake OCR code (correct)"
fi
echo "   ✔ Lambda will send files to http://ocr-service:5000/ocr"

cd lambda_build && zip -r /tmp/lambda.zip . -q && cd /tmp
echo "   ✔ Zip: $(du -h /tmp/lambda.zip | cut -f1)"

# ─── 6. Deploy Lambda ─────────────────────────────
echo ""
echo "⚡ [6/7] Deploying Lambda: ${LAMBDA_NAME}"
awslocal lambda delete-function --function-name "${LAMBDA_NAME}" 2>/dev/null || true

LAMBDA_STATUS_Q="${LAMBDA_ENDPOINT}/${ACCOUNT}/${STATUS_QUEUE}"

awslocal lambda create-function \
  --function-name "${LAMBDA_NAME}" \
  --runtime python3.12 \
  --handler ocr_function.handler \
  --role "arn:aws:iam::${ACCOUNT}:role/lambda-ocr-role" \
  --zip-file fileb:///tmp/lambda.zip \
  --timeout 180 \
  --memory-size 512 \
  --environment "Variables={
    AWS_ENDPOINT_URL=${LAMBDA_ENDPOINT},
    AWS_DEFAULT_REGION=${REGION},
    STATUS_QUEUE_URL=${LAMBDA_STATUS_Q},
    RESULT_BUCKET=${BUCKET},
    OCR_SERVICE_URL=${OCR_ENDPOINT}
  }"
echo "   ✔ Created (timeout=180s)"
echo "   ✔ OCR_SERVICE_URL=${OCR_ENDPOINT}"

# Verify deployed Lambda has correct env vars
DEPLOYED_OCR=$(awslocal lambda get-function-configuration --function-name "${LAMBDA_NAME}" \
  --query 'Environment.Variables.OCR_SERVICE_URL' --output text 2>/dev/null || echo "MISSING")
echo "   ✔ Deployed OCR_SERVICE_URL=${DEPLOYED_OCR}"
if [ "${DEPLOYED_OCR}" = "MISSING" ] || [ "${DEPLOYED_OCR}" = "None" ]; then
  echo "   ✗ WARNING: OCR_SERVICE_URL not set in Lambda!"
fi

# Wait for Active
for i in $(seq 1 30); do
  STATE=$(awslocal lambda get-function --function-name "${LAMBDA_NAME}" \
    --query 'Configuration.State' --output text 2>/dev/null || echo "Pending")
  [ "${STATE}" = "Active" ] && echo "   ✔ Lambda Active" && break
  sleep 2
done

# ─── 7. SQS → Lambda Trigger ──────────────────────
echo ""
echo "🔗 [7/7] SQS → Lambda trigger"

# Remove old mappings
for UUID in $(awslocal lambda list-event-source-mappings \
  --function-name "${LAMBDA_NAME}" \
  --query 'EventSourceMappings[].UUID' --output text 2>/dev/null); do
  [ "${UUID}" != "None" ] && [ -n "${UUID}" ] && \
    awslocal lambda delete-event-source-mapping --uuid "${UUID}" 2>/dev/null || true
done
sleep 2

awslocal lambda create-event-source-mapping \
  --function-name "${LAMBDA_NAME}" \
  --event-source-arn "${UPLOAD_QUEUE_ARN}" \
  --batch-size 1 \
  --enabled > /dev/null
echo "   ✔ Mapping created (batch=1)"

# ─── Verify ───────────────────────────────────────
echo ""
echo "🔍 Verifying..."
echo "   S3:     $(awslocal s3 ls 2>/dev/null | wc -l) bucket(s)"
echo "   SQS:    $(awslocal sqs list-queues --query 'QueueUrls' --output text 2>/dev/null | wc -w) queue(s)"
echo "   Lambda: $(awslocal lambda list-functions --query 'Functions[].FunctionName' --output text 2>/dev/null)"
echo "   ESM:    $(awslocal lambda list-event-source-mappings --function-name ${LAMBDA_NAME} --query 'EventSourceMappings[0].State' --output text 2>/dev/null)"

# ─── Smoke test: OCR service reachable? ───────────
echo ""
echo "🧪 Smoke tests..."

# Test OCR service
OCR_HEALTH=$(curl -sf http://ocr-service:5000/health 2>/dev/null || echo "FAIL")
echo "   OCR service: ${OCR_HEALTH}"

# Upload a test text file
echo "Hello World! This is a smoke test for the OCR pipeline." > /tmp/test.txt
awslocal s3 cp /tmp/test.txt "s3://${BUCKET}/uploads/smoke-test.txt" --quiet
echo "   Uploaded smoke test file"
echo "   Waiting 15s for processing..."
sleep 15

# Check result
RESULT=$(awslocal s3 ls "s3://${BUCKET}/results/" --recursive 2>/dev/null || echo "")
if [ -n "${RESULT}" ]; then
  echo "   ✅ Pipeline works! Results in S3:"
  echo "${RESULT}" | sed 's/^/      /'
else
  echo "   ⚠  No results yet — checking Lambda logs..."
  LOG_GROUP="/aws/lambda/${LAMBDA_NAME}"
  STREAM=$(awslocal logs describe-log-streams --log-group-name "${LOG_GROUP}" \
    --order-by LastEventTime --descending --limit 1 \
    --query 'logStreams[0].logStreamName' --output text 2>/dev/null || echo "NONE")
  if [ "${STREAM}" != "NONE" ] && [ -n "${STREAM}" ]; then
    awslocal logs get-log-events --log-group-name "${LOG_GROUP}" \
      --log-stream-name "${STREAM}" --limit 10 \
      --query 'events[].message' --output text 2>/dev/null | head -15 | sed 's/^/      /'
  fi
fi

echo ""
echo "╔═══════════════════════════════════════════════╗"
echo "║  ✅  Pipeline Ready!                           ║"
echo "║                                                ║"
echo "║  Frontend:    http://localhost:8080             ║"
echo "║  LocalStack:  http://localhost:4566             ║"
echo "║  OCR Service: http://localhost:5000/health      ║"
echo "║                                                ║"
echo "║  Upload → S3 → SQS → Lambda → OCR → Results   ║"
echo "╚═══════════════════════════════════════════════╝"
echo ""
