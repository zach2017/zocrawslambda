"""
OCR Processor Lambda — triggered by SQS messages from S3 event notifications.

Pipeline: S3(upload) → SQS(upload-queue) → THIS LAMBDA → SQS(status-queue)
                                                       → S3(results/)
"""
import json
import os
import re
import traceback
from datetime import datetime
from urllib.parse import unquote_plus

import boto3

# ── Config (set by init script via Lambda environment) ────────
ENDPOINT = os.environ.get("AWS_ENDPOINT_URL", "http://localhost:4566")
REGION = os.environ.get("AWS_DEFAULT_REGION", "us-east-1")
STATUS_QUEUE = os.environ.get("STATUS_QUEUE_URL",
    "http://localhost:4566/000000000000/ocr-status-queue")
RESULT_BUCKET = os.environ.get("RESULT_BUCKET", "ocr-documents")

# ── AWS Clients ───────────────────────────────────────────────
_client_opts = dict(
    endpoint_url=ENDPOINT,
    region_name=REGION,
    aws_access_key_id="test",
    aws_secret_access_key="test",
)
s3 = boto3.client("s3", **_client_opts)
sqs = boto3.client("sqs", **_client_opts)


def send_status(file_key, status, message, extracted_text=None):
    """Push a status message to the status SQS queue."""
    body = {
        "file_key": file_key,
        "status": status,
        "message": message,
        "timestamp": datetime.utcnow().isoformat() + "Z",
    }
    if extracted_text is not None:
        body["extracted_text"] = extracted_text
    try:
        sqs.send_message(QueueUrl=STATUS_QUEUE, MessageBody=json.dumps(body))
        print(f"[STATUS] {status} → {file_key}: {message}")
    except Exception as exc:
        print(f"[STATUS-ERR] Failed to send status: {exc}")


# ── Text Extractors ──────────────────────────────────────────

def extract_text_from_pdf(data: bytes) -> str:
    """Basic PDF text extraction — parses text operators from streams."""
    text_parts = []
    content = data.decode("latin-1", errors="replace")

    # Grab text between BT…ET blocks (PDF text objects)
    for block in re.findall(r"BT(.*?)ET", content, re.DOTALL):
        text_parts.extend(re.findall(r"\((.*?)\)", block))

    if text_parts:
        return " ".join(text_parts)

    # Fallback: pull readable ASCII runs
    readable = re.findall(r"[\x20-\x7E]{4,}", content)
    skip_words = {"stream", "endstream", "endobj", "xref", "trailer", "startxref"}
    filtered = [r for r in readable if not any(s in r.lower() for s in skip_words)]
    if filtered:
        return " ".join(filtered[:60])

    return (
        "[PDF received — basic text extraction found no readable content. "
        "The PDF may contain scanned images requiring a full OCR engine "
        "like Tesseract or AWS Textract.]"
    )


def extract_text_from_image(data: bytes, filename: str) -> str:
    """
    Simulated OCR for images.
    In production swap this with Tesseract, Textract, or a vision model.
    """
    size_kb = len(data) / 1024
    magic = {
        b"\x89PNG": "PNG",
        b"\xff\xd8": "JPEG",
        b"GIF8": "GIF",
        b"RIFF": "WEBP",
    }
    fmt = "Unknown"
    for sig, name in magic.items():
        if data[:len(sig)] == sig:
            fmt = name
            break

    return (
        f"[OCR Processed] File: {filename} | Format: {fmt} | Size: {size_kb:.1f} KB\n\n"
        f"In production, Tesseract or AWS Textract would extract the actual text here.\n"
        f"This LocalStack demo confirms the full pipeline works:\n"
        f"  S3 Upload → SQS → Lambda → OCR → Results stored in S3."
    )


# ── Handler ──────────────────────────────────────────────────

def handler(event, context):
    """Entry point — receives SQS event containing S3 notification."""
    print(f"[LAMBDA] Invoked with {len(event.get('Records', []))} record(s)")

    for record in event.get("Records", []):
        try:
            body = json.loads(record.get("body", "{}"))
            s3_records = body.get("Records", [])

            if not s3_records:
                print(f"[LAMBDA] No S3 records in message, skipping")
                continue

            for s3_rec in s3_records:
                bucket = s3_rec["s3"]["bucket"]["name"]
                key = unquote_plus(s3_rec["s3"]["object"]["key"])

                print(f"[LAMBDA] Processing s3://{bucket}/{key}")
                send_status(key, "PROCESSING", f"Lambda started processing: {key}")

                # ── Download from S3 ──
                try:
                    obj = s3.get_object(Bucket=bucket, Key=key)
                    file_bytes = obj["Body"].read()
                    content_type = obj.get("ContentType", "")
                    print(f"[LAMBDA] Downloaded {len(file_bytes)} bytes ({content_type})")
                except Exception as exc:
                    send_status(key, "ERROR", f"S3 download failed: {exc}")
                    continue

                # ── Extract text based on file type ──
                lower_key = key.lower()
                try:
                    if lower_key.endswith(".pdf") or "pdf" in content_type:
                        send_status(key, "PROCESSING", "Extracting text from PDF...")
                        extracted = extract_text_from_pdf(file_bytes)

                    elif any(lower_key.endswith(ext) for ext in
                             (".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp", ".tiff")):
                        send_status(key, "PROCESSING", "Running OCR on image...")
                        extracted = extract_text_from_image(file_bytes, key.split("/")[-1])

                    else:
                        # Try plain text
                        try:
                            extracted = file_bytes.decode("utf-8")
                        except UnicodeDecodeError:
                            extracted = f"[Unsupported file type: {key}]"

                except Exception as exc:
                    send_status(key, "ERROR", f"Text extraction failed: {exc}")
                    traceback.print_exc()
                    continue

                # ── Store result in S3 ──
                result_key = f"results/{key}.json"
                result_obj = {
                    "source_file": key,
                    "extracted_text": extracted,
                    "processed_at": datetime.utcnow().isoformat() + "Z",
                    "file_size_bytes": len(file_bytes),
                }
                try:
                    s3.put_object(
                        Bucket=bucket,
                        Key=result_key,
                        Body=json.dumps(result_obj, indent=2),
                        ContentType="application/json",
                    )
                    print(f"[LAMBDA] Result saved → s3://{bucket}/{result_key}")
                except Exception as exc:
                    print(f"[LAMBDA] Failed to save result: {exc}")

                # ── Send COMPLETED status with extracted text ──
                send_status(key, "COMPLETED", "OCR processing complete", extracted)

        except Exception as exc:
            print(f"[LAMBDA] Record processing error: {exc}")
            traceback.print_exc()
            send_status("unknown", "ERROR", f"Unexpected error: {exc}")

    return {"statusCode": 200, "body": "OK"}
