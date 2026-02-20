# OCR Pipeline — LocalStack + Tesseract

Real OCR text extraction from images and PDFs using Tesseract.

## IMPORTANT: First Run

If you had a previous version, you MUST reset to clear the old cached Lambda:

```bash
./reset.sh
```

Or manually:

```bash
docker-compose down -v --remove-orphans
docker-compose up -d --build
```

Then watch the init log until you see "Pipeline Ready!":

```bash
docker logs -f localstack
```

You should see this verification in the logs:

```
   Verifying Lambda code is correct version...
   ✔ Has ocr-service HTTP call (correct)
   ✔ No fake OCR code (correct)
   ✔ Lambda will send files to http://ocr-service:5000/ocr
```

If you see `FATAL: Lambda has OLD fake OCR code!` — the old Lambda files
are still on disk. Re-extract the zip and try again.

## Architecture

```
Browser → nginx(:8080) → S3 → SQS → Lambda → ocr-service(:5000) → Tesseract
                                                    ↓
                                              SQS status queue → Browser
```

**Lambda does NOT do OCR.** It downloads the file from S3 and sends it
via HTTP to the `ocr-service` container which has Tesseract installed.

## What Each Container Does

| Container | What's Inside | Purpose |
|-----------|---------------|---------|
| `ocr-service` | Python + Tesseract + pypdf + pdf2image | Real OCR engine |
| `localstack` | S3, SQS, Lambda | AWS services |
| `frontend` | Nginx | Serves UI + proxies to LocalStack |

## OCR Capabilities

| File Type | Engine | Details |
|-----------|--------|---------|
| **Images** (PNG, JPG, etc.) | Tesseract | Preprocessed → grayscale → contrast → sharpen → OCR |
| **PDFs** (text-based) | pypdf | Direct text extraction per page |
| **PDFs** (scanned) | pdf2image + Tesseract | Pages → 300dpi images → OCR |

## Test OCR Directly

```bash
curl -X POST http://localhost:5000/ocr -F "file=@photo.png"
curl -X POST http://localhost:5000/ocr -F "file=@document.pdf"
curl http://localhost:5000/health
```

## Debugging

```bash
docker logs -f localstack          # Init + Lambda logs
docker logs -f ocr-service         # Tesseract logs

# Verify Lambda has correct env vars
docker exec localstack awslocal lambda get-function-configuration \
  --function-name ocr-processor \
  --query 'Environment.Variables'

# Check S3 results
docker exec localstack awslocal s3 ls s3://ocr-documents/ --recursive
```

## Files

```
docker-compose.yml            ← 3 services on "ocr-pipeline" network
reset.sh                      ← Nuclear reset script
ocr-service/
  ├── Dockerfile              ← Python 3.12 + Tesseract + poppler
  └── app.py                  ← Flask API: POST /ocr → extracted text
lambda/
  └── ocr_function.py         ← S3 download → HTTP to ocr-service → SQS status
init/
  └── 01-setup-pipeline.sh    ← ready.d hook: creates S3/SQS/Lambda + verifies code
frontend/
  └── index.html              ← Tailwind UI
nginx/
  └── default.conf            ← /aws/* proxy
```
