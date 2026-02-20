"""
OCR Processor Lambda
====================
Triggered by SQS (from S3 event notifications).

THIS LAMBDA DOES NOT DO OCR ITSELF.
It downloads the file from S3, sends it to the ocr-service
container via HTTP (http://ocr-service:5000/ocr), and posts
the result to the status SQS queue.

Network: Lambda runs in a Docker container on the "ocr-pipeline"
network, so it can reach:
  - localstack     → http://localstack:4566  (S3, SQS)
  - ocr-service    → http://ocr-service:5000 (Tesseract OCR)
"""
import json
import os
import traceback
from datetime import datetime
from urllib.parse import unquote_plus
from urllib.request import Request, urlopen
from urllib.error import URLError

import boto3

# ── Config ────────────────────────────────────────────────
ENDPOINT = os.environ.get("AWS_ENDPOINT_URL", "http://localstack:4566")
REGION = os.environ.get("AWS_DEFAULT_REGION", "us-east-1")
STATUS_QUEUE = os.environ.get("STATUS_QUEUE_URL",
    "http://localstack:4566/000000000000/ocr-status-queue")
RESULT_BUCKET = os.environ.get("RESULT_BUCKET", "ocr-documents")
OCR_SERVICE_URL = os.environ.get("OCR_SERVICE_URL", "http://ocr-service:5000")

print(f"[INIT] endpoint={ENDPOINT} ocr={OCR_SERVICE_URL} queue={STATUS_QUEUE}")

# ── AWS Clients ───────────────────────────────────────────
s3 = boto3.client("s3",
    endpoint_url=ENDPOINT, region_name=REGION,
    aws_access_key_id="test", aws_secret_access_key="test")
sqs = boto3.client("sqs",
    endpoint_url=ENDPOINT, region_name=REGION,
    aws_access_key_id="test", aws_secret_access_key="test")


def send_status(file_key, status, message, extracted_text=None):
    """Push status to SQS status queue."""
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
        print(f"[STATUS] {status} | {file_key} | {message}")
    except Exception as e:
        print(f"[STATUS-ERR] {e}")


def call_ocr_service(file_bytes, filename, content_type):
    """
    Send file to OCR service via HTTP multipart POST.
    Uses urllib only (no requests lib in Lambda runtime).
    Returns extracted text string.
    """
    boundary = "lambda_ocr_boundary_8x7k2m"

    # RFC 2046 multipart body
    body = b""
    body += f"--{boundary}\r\n".encode()
    body += f'Content-Disposition: form-data; name="file"; filename="{filename}"\r\n'.encode()
    body += f"Content-Type: {content_type}\r\n".encode()
    body += b"\r\n"
    body += file_bytes
    body += f"\r\n--{boundary}--\r\n".encode()

    url = f"{OCR_SERVICE_URL}/ocr"
    print(f"[OCR-CALL] POST {url} | {len(file_bytes)} bytes | {filename}")

    req = Request(url, data=body, method="POST")
    req.add_header("Content-Type", f"multipart/form-data; boundary={boundary}")

    try:
        with urlopen(req, timeout=150) as resp:
            result = json.loads(resp.read().decode("utf-8"))
            text = result.get("text", "")
            method = result.get("method", "unknown")
            print(f"[OCR-CALL] ✅ {len(text)} chars via {method}")
            print(f"[OCR-CALL] Preview: {text[:150]}")
            return text
    except URLError as e:
        msg = f"OCR service error: {e}"
        print(f"[OCR-CALL] {msg}")
        raise Exception(msg)
    except Exception as e:
        print(f"[OCR-CALL] {e}")
        traceback.print_exc()
        raise


def handler(event, context):
    """Lambda entry — SQS event containing S3 notifications."""
    records = event.get("Records", [])
    print(f"\n[LAMBDA] ═══ Invoked with {len(records)} record(s) ═══")

    for record in records:
        sqs_body = record.get("body", "{}")

        try:
            body = json.loads(sqs_body)
        except json.JSONDecodeError as e:
            print(f"[LAMBDA] Bad JSON: {e}")
            continue

        s3_records = body.get("Records", [])
        if not s3_records:
            print(f"[LAMBDA] No S3 Records in message")
            continue

        for s3_rec in s3_records:
            try:
                bucket = s3_rec["s3"]["bucket"]["name"]
                raw_key = s3_rec["s3"]["object"]["key"]
                key = unquote_plus(raw_key)
                filename = key.split("/")[-1]

                print(f"[LAMBDA] Processing: s3://{bucket}/{key}")
                send_status(key, "PROCESSING", f"Downloading: {filename}")

                # ── Download from S3 ──
                try:
                    obj = s3.get_object(Bucket=bucket, Key=key)
                    file_bytes = obj["Body"].read()
                    content_type = obj.get("ContentType", "application/octet-stream")
                    print(f"[LAMBDA] Downloaded {len(file_bytes)} bytes ({content_type})")
                except Exception as e:
                    send_status(key, "ERROR", f"S3 download failed: {e}")
                    continue

                # ── Call OCR service ──
                send_status(key, "PROCESSING", f"Running OCR on {filename}...")
                try:
                    extracted = call_ocr_service(file_bytes, filename, content_type)
                except Exception as e:
                    send_status(key, "ERROR", f"OCR failed: {e}")
                    traceback.print_exc()
                    continue

                if not extracted:
                    extracted = "[OCR returned empty result]"

                # ── Store result in S3 ──
                result_key = f"results/{key}.json"
                result_obj = {
                    "source_file": key,
                    "filename": filename,
                    "extracted_text": extracted,
                    "processed_at": datetime.utcnow().isoformat() + "Z",
                    "file_size_bytes": len(file_bytes),
                    "content_type": content_type,
                }
                try:
                    s3.put_object(
                        Bucket=bucket, Key=result_key,
                        Body=json.dumps(result_obj, indent=2),
                        ContentType="application/json",
                    )
                    print(f"[LAMBDA] Result → s3://{bucket}/{result_key}")
                except Exception as e:
                    print(f"[LAMBDA] Result save failed: {e}")

                # ── Send COMPLETED ──
                send_status(key, "COMPLETED", f"OCR complete: {filename}", extracted)
                print(f"[LAMBDA] ✅ Done: {filename}")

            except KeyError as e:
                print(f"[LAMBDA] Missing key: {e}")
            except Exception as e:
                print(f"[LAMBDA] Error: {e}")
                traceback.print_exc()
                send_status("unknown", "ERROR", str(e))

    return {"statusCode": 200}
