# OCR Pipeline — LocalStack

Fully local AWS OCR pipeline. **One command**: `docker-compose up`

```
Upload → S3 → SQS → Lambda(OCR) → SQS → Frontend
                                 → S3 (results/)
```

## Quick Start

```bash
docker-compose up -d
# Wait ~30s for init, then open:
# http://localhost:8080
```

Watch initialization: `docker logs -f localstack`

The init script (`init/01-setup-pipeline.sh`) runs automatically via LocalStack's
`ready.d` hook and creates all AWS resources. No manual setup needed.

## What Gets Created

| Resource | Name | Purpose |
|----------|------|---------|
| S3 Bucket | `ocr-documents` | File storage + results |
| SQS Queue | `ocr-upload-queue` | S3 notifications → Lambda trigger |
| SQS Queue | `ocr-status-queue` | Lambda → Frontend status updates |
| Lambda | `ocr-processor` | OCR text extraction (pypdf) |
| Event Source | SQS → Lambda | Batch size 1, sequential processing |
| S3 Notification | uploads/* → SQS | Triggers on file upload |

## OCR Capabilities

- **PDF**: Real text extraction via `pypdf` library (bundled in Lambda zip).
  Extracts text page-by-page with page numbers. Falls back to raw PDF
  stream parsing if pypdf fails.
- **Images**: Extracts metadata (dimensions, format) and embedded PNG text
  chunks. For full pixel-level OCR, add Tesseract or AWS Textract.
- **Plain text**: Reads UTF-8 files directly.

## Architecture

- **Lambda runs in Docker** (default in LocalStack v3+) on the `ocr-pipeline`
  network, reaching LocalStack at `http://localstack:4566`
- **Frontend** talks through nginx proxy (`/aws/*` → `localstack:4566`)
- **Dual polling**: Frontend polls both SQS (status messages) AND S3 (result
  files) for maximum reliability

## Files

```
docker-compose.yml              ← localstack:latest + nginx
init/01-setup-pipeline.sh       ← ready.d hook (awslocal)
lambda/ocr_function.py          ← OCR processor with pypdf
frontend/index.html             ← Tailwind UI
nginx/default.conf              ← reverse proxy
```

## Troubleshooting

```bash
# Full logs (init + lambda invocations)
docker logs -f localstack

# Check if pipeline fired
docker exec localstack awslocal s3 ls s3://ocr-documents/ --recursive

# Check SQS depths
docker exec localstack awslocal sqs get-queue-attributes \
  --queue-url http://localhost:4566/000000000000/ocr-upload-queue \
  --attribute-names All

# Lambda logs
docker exec localstack awslocal logs tail /aws/lambda/ocr-processor --follow

# Event source mapping state
docker exec localstack awslocal lambda list-event-source-mappings \
  --function-name ocr-processor

# Manual Lambda test
docker exec localstack awslocal lambda invoke \
  --function-name ocr-processor \
  --payload '{"Records":[{"body":"{\"Records\":[{\"s3\":{\"bucket\":{\"name\":\"ocr-documents\"},\"object\":{\"key\":\"uploads/test-smoke.txt\"}}}]}"}]}' \
  /tmp/out.json && docker exec localstack cat /tmp/out.json
```

## Reset

```bash
docker-compose down -v && docker-compose up -d
```
