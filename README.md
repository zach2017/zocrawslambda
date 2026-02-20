# 🔍 OCR Pipeline — LocalStack

A fully local AWS OCR pipeline using **LocalStack (latest)** with automatic resource provisioning on startup. One command: `docker-compose up`.

## Architecture

```
┌──────────┐    ┌──────────┐    ┌──────────────┐    ┌───────────┐
│ Frontend  │───▸│ S3 Bucket│───▸│  SQS Upload  │───▸│  Lambda   │
│ (Tailwind)│    │ uploads/ │    │    Queue     │    │  (OCR)    │
└─────▲─────┘    └──────────┘    └──────────────┘    └─────┬─────┘
      │                                                     │
      │           ┌──────────────┐                          │
      └───────────│  SQS Status  │◂─────────────────────────┘
       (polling)  │    Queue     │   (status + extracted text)
                  └──────────────┘
```

## Quick Start

```bash
docker-compose up -d
```

That's it. LocalStack's `ready.d` init hook automatically creates:

- **S3 bucket** `ocr-documents` with CORS
- **SQS queue** `ocr-upload-queue` — receives S3 event notifications
- **SQS queue** `ocr-status-queue` — Lambda posts status updates here
- **Lambda function** `ocr-processor` — triggered by SQS, runs OCR
- **S3 → SQS notification** on `uploads/` prefix
- **SQS → Lambda event source mapping** (batch size 1)

Open the UI: **http://localhost:8080**

The green "Connected" indicator confirms LocalStack is ready.

## How It Works

1. **Upload** — browser PUTs file to S3 via nginx proxy (`/aws/…`)
2. **S3 Event** — triggers notification to SQS upload queue
3. **Lambda** — consumes SQS message, downloads file from S3
4. **OCR** — extracts text (PDF text extraction / image detection)
5. **Status** — Lambda sends progress messages to SQS status queue
6. **Results** — stored in S3 under `results/` + sent via SQS
7. **Frontend** — polls status queue, shows real-time progress

Multiple files queue up and process one-by-one (SQS batch size: 1).

## Project Structure

```
localstack-ocr/
├── docker-compose.yml          # LocalStack (latest) + Nginx
├── init/
│   └── 01-setup-pipeline.sh    # ready.d hook — auto-provisions all AWS resources
├── lambda/
│   └── ocr_function.py         # Python Lambda — OCR processor
├── frontend/
│   └── index.html              # Tailwind CSS + vanilla JS
├── nginx/
│   └── default.conf            # Reverse proxy /aws/* → localstack
└── README.md
```

## Key Design Decisions

| Decision | Why |
|---|---|
| `ready.d` init hook | Zero manual setup — everything provisions on `docker-compose up` |
| `LAMBDA_EXECUTOR=local` | Lambda runs inside LocalStack container — no nested Docker needed |
| Nginx reverse proxy | All browser requests stay same-origin — no CORS issues |
| SQS POST (form-encoded) | Standard AWS Query API format — works reliably with LocalStack |
| Batch size 1 | Sequential file processing — simple, predictable queue behavior |

## Debugging

```bash
# Watch LocalStack logs (including init + Lambda output)
docker logs -f localstack

# List S3 objects
docker exec localstack awslocal s3 ls s3://ocr-documents/ --recursive

# Check SQS queue depths
docker exec localstack awslocal sqs get-queue-attributes \
  --queue-url http://localhost:4566/000000000000/ocr-upload-queue \
  --attribute-names ApproximateNumberOfMessages

# Read status queue manually
docker exec localstack awslocal sqs receive-message \
  --queue-url http://localhost:4566/000000000000/ocr-status-queue \
  --max-number-of-messages 10

# Check Lambda logs
docker exec localstack awslocal logs tail /aws/lambda/ocr-processor --follow

# Invoke Lambda directly
docker exec localstack awslocal lambda invoke \
  --function-name ocr-processor \
  --payload '{"Records":[{"body":"{\"Records\":[{\"s3\":{\"bucket\":{\"name\":\"ocr-documents\"},\"object\":{\"key\":\"uploads/test.pdf\"}}}]}"}]}' \
  /tmp/out.json && docker exec localstack cat /tmp/out.json
```

## Reset

```bash
docker-compose down -v
docker-compose up -d
```

## Notes

- **LocalStack latest** — uses `localstack/localstack:latest` with `ready.d` init hooks
- **OCR is simulated** — swap `extract_text_from_image()` with Tesseract/Textract for production
- **PDF text extraction** is real — parses PDF text operators from the binary stream
- **No AWS CLI needed on host** — all provisioning happens inside the container via `awslocal`
