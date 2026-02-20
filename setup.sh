#!/bin/bash
set -e

echo ""
echo "╔══════════════════════════════════════════════╗"
echo "║   LocalStack OCR Pipeline — Initializer      ║"
echo "╚══════════════════════════════════════════════╝"
echo ""

ENDPOINT="http://localhost:4566"
REGION="us-east-1"
ACCOUNT="000000000000"
BUCKET="ocr-documents"
UPLOAD_QUEUE="ocr-upload-queue"
STATUS_QUEUE="ocr-status-queue"
LAMBDA_NAME="ocr-processor"

export AWS_ACCESS_KEY_ID=test
export AWS_SECRET_ACCESS_KEY=test
export AWS_DEFAULT_REGION=$REGION

# ─── Wait for LocalStack ───────────────────────
echo "⏳ Waiting for LocalStack to be ready..."
until aws --endpoint-url=$ENDPOINT s3 ls 2>/dev/null; do
  sleep 2
  echo "   still waiting..."
done
echo "✅ LocalStack is ready!"
echo ""

# ─── 1. S3 Bucket ──────────────────────────────
echo "📦 Creating S3 bucket: $BUCKET"
aws --endpoint-url=$ENDPOINT s3 mb s3://$BUCKET 2>/dev/null || echo "   Already exists"

echo "   Setting CORS policy..."
aws --endpoint-url=$ENDPOINT s3api put-bucket-cors \
  --bucket $BUCKET \
  --cors-configuration '{
    "CORSRules": [{
      "AllowedOrigins": ["*"],
      "AllowedMethods": ["GET","PUT","POST","DELETE","HEAD"],
      "AllowedHeaders": ["*"],
      "ExposeHeaders": ["ETag","x-amz-request-id"],
      "MaxAgeSeconds": 3000
    }]
  }'
echo ""

# ─── 2. SQS Queues ─────────────────────────────
echo "📬 Creating SQS queues..."

UPLOAD_QUEUE_URL=$(aws --endpoint-url=$ENDPOINT sqs create-queue \
  --queue-name $UPLOAD_QUEUE \
  --attributes '{"VisibilityTimeout":"120","ReceiveMessageWaitTimeSeconds":"5"}' \
  --query 'QueueUrl' --output text)
echo "   Upload Queue: $UPLOAD_QUEUE_URL"

STATUS_QUEUE_URL=$(aws --endpoint-url=$ENDPOINT sqs create-queue \
  --queue-name $STATUS_QUEUE \
  --attributes '{"VisibilityTimeout":"30","ReceiveMessageWaitTimeSeconds":"5","MessageRetentionPeriod":"3600"}' \
  --query 'QueueUrl' --output text)
echo "   Status Queue: $STATUS_QUEUE_URL"

UPLOAD_QUEUE_ARN=$(aws --endpoint-url=$ENDPOINT sqs get-queue-attributes \
  --queue-url $UPLOAD_QUEUE_URL \
  --attribute-names QueueArn \
  --query 'Attributes.QueueArn' --output text)
echo "   Upload Queue ARN: $UPLOAD_QUEUE_ARN"
echo ""

# ─── 3. S3 → SQS Notification ──────────────────
echo "🔗 Wiring S3 notifications → SQS..."
aws --endpoint-url=$ENDPOINT s3api put-bucket-notification-configuration \
  --bucket $BUCKET \
  --notification-configuration '{
    "QueueConfigurations": [{
      "QueueArn": "'"$UPLOAD_QUEUE_ARN"'",
      "Events": ["s3:ObjectCreated:*"],
      "Filter": {
        "Key": {
          "FilterRules": [{"Name":"prefix","Value":"uploads/"}]
        }
      }
    }]
  }'
echo ""

# ─── 4. Lambda Function ────────────────────────
echo "⚡ Creating Lambda function: $LAMBDA_NAME"

# Package the lambda
cd /tmp
rm -rf lambda_build lambda_build.zip
mkdir lambda_build
cp "$(dirname "$0")/lambda/ocr_function.py" lambda_build/
cd lambda_build
zip -r /tmp/lambda_build.zip . > /dev/null
cd ..

# IAM role
aws --endpoint-url=$ENDPOINT iam create-role \
  --role-name lambda-ocr-role \
  --assume-role-policy-document '{
    "Version":"2012-10-17",
    "Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]
  }' 2>/dev/null || true

# Delete if exists
aws --endpoint-url=$ENDPOINT lambda delete-function \
  --function-name $LAMBDA_NAME 2>/dev/null || true

aws --endpoint-url=$ENDPOINT lambda create-function \
  --function-name $LAMBDA_NAME \
  --runtime python3.11 \
  --handler ocr_function.handler \
  --role arn:aws:iam::${ACCOUNT}:role/lambda-ocr-role \
  --zip-file fileb:///tmp/lambda_build.zip \
  --timeout 120 \
  --memory-size 512 \
  --environment "Variables={AWS_ENDPOINT_URL=http://localhost:4566,AWS_DEFAULT_REGION=$REGION,STATUS_QUEUE_URL=http://localhost:4566/000000000000/$STATUS_QUEUE,RESULT_BUCKET=$BUCKET}"
echo ""

# ─── 5. SQS → Lambda Trigger ───────────────────
echo "🔗 Creating SQS → Lambda event source mapping..."
aws --endpoint-url=$ENDPOINT lambda create-event-source-mapping \
  --function-name $LAMBDA_NAME \
  --event-source-arn $UPLOAD_QUEUE_ARN \
  --batch-size 1 \
  --enabled 2>/dev/null || echo "   Already exists"
echo ""

# ─── 6. Verify ─────────────────────────────────
echo "🔍 Verifying setup..."
echo "   S3 buckets:"
aws --endpoint-url=$ENDPOINT s3 ls
echo "   SQS queues:"
aws --endpoint-url=$ENDPOINT sqs list-queues --query 'QueueUrls' --output table
echo "   Lambda functions:"
aws --endpoint-url=$ENDPOINT lambda list-functions --query 'Functions[].FunctionName' --output table
echo ""

echo "╔══════════════════════════════════════════════╗"
echo "║   ✅ Pipeline Ready!                          ║"
echo "║                                                ║"
echo "║   Frontend:  http://localhost:8080             ║"
echo "║   LocalStack: http://localhost:4566            ║"
echo "║                                                ║"
echo "║   Flow: Upload → S3 → SQS → Lambda → OCR     ║"
echo "╚══════════════════════════════════════════════╝"
