#!/bin/bash
set -e

echo "============================================"
echo "  LocalStack OCR Pipeline - Setup Script"
echo "============================================"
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

alias awslocal="aws --endpoint-url=$ENDPOINT --region=$REGION"

# ─────────────────────────────────────────────
# 1. Create S3 Bucket
# ─────────────────────────────────────────────
echo "▸ Creating S3 bucket: $BUCKET"
aws --endpoint-url=$ENDPOINT s3 mb s3://$BUCKET 2>/dev/null || echo "  Bucket already exists"

# Set CORS on the bucket
echo "▸ Setting CORS policy on S3 bucket"
aws --endpoint-url=$ENDPOINT s3api put-bucket-cors \
  --bucket $BUCKET \
  --cors-configuration '{
    "CORSRules": [
      {
        "AllowedOrigins": ["*"],
        "AllowedMethods": ["GET", "PUT", "POST", "DELETE", "HEAD"],
        "AllowedHeaders": ["*"],
        "ExposeHeaders": ["ETag", "x-amz-request-id"],
        "MaxAgeSeconds": 3000
      }
    ]
  }'

# ─────────────────────────────────────────────
# 2. Create SQS Queues
# ─────────────────────────────────────────────
echo "▸ Creating SQS queue: $UPLOAD_QUEUE"
UPLOAD_QUEUE_URL=$(aws --endpoint-url=$ENDPOINT sqs create-queue \
  --queue-name $UPLOAD_QUEUE \
  --attributes '{"VisibilityTimeout":"120","ReceiveMessageWaitTimeSeconds":"5"}' \
  --query 'QueueUrl' --output text)
echo "  URL: $UPLOAD_QUEUE_URL"

echo "▸ Creating SQS queue: $STATUS_QUEUE"
STATUS_QUEUE_URL=$(aws --endpoint-url=$ENDPOINT sqs create-queue \
  --queue-name $STATUS_QUEUE \
  --attributes '{"VisibilityTimeout":"30","ReceiveMessageWaitTimeSeconds":"5","MessageRetentionPeriod":"3600"}' \
  --query 'QueueUrl' --output text)
echo "  URL: $STATUS_QUEUE_URL"

# Get queue ARNs
UPLOAD_QUEUE_ARN=$(aws --endpoint-url=$ENDPOINT sqs get-queue-attributes \
  --queue-url $UPLOAD_QUEUE_URL \
  --attribute-names QueueArn \
  --query 'Attributes.QueueArn' --output text)
echo "  Upload Queue ARN: $UPLOAD_QUEUE_ARN"

# Set SQS policy to allow S3 to send messages
echo "▸ Setting SQS policy for S3 notifications"
POLICY='{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {"Service": "s3.amazonaws.com"},
      "Action": "SQS:SendMessage",
      "Resource": "'$UPLOAD_QUEUE_ARN'",
      "Condition": {
        "ArnLike": {"aws:SourceArn": "arn:aws:s3:::ocr-documents"}
      }
    }
  ]
}'
aws --endpoint-url=$ENDPOINT sqs set-queue-attributes \
  --queue-url $UPLOAD_QUEUE_URL \
  --attributes '{"Policy":"'"$(echo $POLICY | sed 's/"/\\"/g')"'"}'

# ─────────────────────────────────────────────
# 3. Configure S3 Event Notifications → SQS
# ─────────────────────────────────────────────
echo "▸ Configuring S3 event notifications → SQS"
aws --endpoint-url=$ENDPOINT s3api put-bucket-notification-configuration \
  --bucket $BUCKET \
  --notification-configuration '{
    "QueueConfigurations": [
      {
        "QueueArn": "'"$UPLOAD_QUEUE_ARN"'",
        "Events": ["s3:ObjectCreated:*"],
        "Filter": {
          "Key": {
            "FilterRules": [
              {"Name": "prefix", "Value": "uploads/"}
            ]
          }
        }
      }
    ]
  }'

# ─────────────────────────────────────────────
# 4. Create Lambda Function
# ─────────────────────────────────────────────
echo "▸ Packaging Lambda function"
cd /tmp
rm -rf lambda_pkg lambda_pkg.zip
mkdir lambda_pkg
cp /docker-entrypoint-initaws.d/../lambda/ocr_function.py lambda_pkg/ 2>/dev/null || \
  cp /opt/code/localstack/lambda/ocr_function.py lambda_pkg/ 2>/dev/null || \
  echo "  Lambda file will be copied from mount"

# If running from host, the file should be in the scripts directory
if [ -f "/docker-entrypoint-initaws.d/ocr_function.py" ]; then
  cp /docker-entrypoint-initaws.d/ocr_function.py lambda_pkg/
fi

# Create the zip
cd lambda_pkg
zip -r /tmp/lambda_pkg.zip . > /dev/null
cd /tmp

echo "▸ Creating Lambda function: $LAMBDA_NAME"
# Create IAM role first
aws --endpoint-url=$ENDPOINT iam create-role \
  --role-name lambda-ocr-role \
  --assume-role-policy-document '{
    "Version": "2012-10-17",
    "Statement": [{"Effect": "Allow", "Principal": {"Service": "lambda.amazonaws.com"}, "Action": "sts:AssumeRole"}]
  }' 2>/dev/null || echo "  Role already exists"

# Delete existing lambda if present
aws --endpoint-url=$ENDPOINT lambda delete-function \
  --function-name $LAMBDA_NAME 2>/dev/null || true

aws --endpoint-url=$ENDPOINT lambda create-function \
  --function-name $LAMBDA_NAME \
  --runtime python3.11 \
  --handler ocr_function.handler \
  --role arn:aws:iam::${ACCOUNT}:role/lambda-ocr-role \
  --zip-file fileb:///tmp/lambda_pkg.zip \
  --timeout 120 \
  --memory-size 512 \
  --environment "Variables={
    AWS_ENDPOINT_URL=http://host.docker.internal:4566,
    AWS_DEFAULT_REGION=$REGION,
    STATUS_QUEUE_URL=http://sqs.us-east-1.localhost.localstack.cloud:4566/000000000000/$STATUS_QUEUE,
    RESULT_BUCKET=$BUCKET
  }"

# ─────────────────────────────────────────────
# 5. Create SQS → Lambda Event Source Mapping
# ─────────────────────────────────────────────
echo "▸ Creating SQS → Lambda trigger"
aws --endpoint-url=$ENDPOINT lambda create-event-source-mapping \
  --function-name $LAMBDA_NAME \
  --event-source-arn $UPLOAD_QUEUE_ARN \
  --batch-size 1 \
  --enabled 2>/dev/null || echo "  Event source mapping may already exist"

echo ""
echo "============================================"
echo "  ✅ Setup Complete!"
echo "============================================"
echo ""
echo "  S3 Bucket:      $BUCKET"
echo "  Upload Queue:   $UPLOAD_QUEUE_URL"
echo "  Status Queue:   $STATUS_QUEUE_URL"
echo "  Lambda:         $LAMBDA_NAME"
echo ""
echo "  Pipeline: S3 → SQS → Lambda → OCR → SQS"
echo "============================================"
