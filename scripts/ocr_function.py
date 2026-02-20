import json
import boto3
import os
import base64
import re
import traceback
from io import BytesIO
from datetime import datetime

ENDPOINT_URL = os.environ.get("AWS_ENDPOINT_URL", "http://localhost:4566")
REGION = os.environ.get("AWS_DEFAULT_REGION", "us-east-1")
STATUS_QUEUE = os.environ.get("STATUS_QUEUE_URL", "http://localhost:4566/000000000000/ocr-status-queue")
RESULT_BUCKET = os.environ.get("RESULT_BUCKET", "ocr-documents")

s3 = boto3.client("s3", endpoint_url=ENDPOINT_URL, region_name=REGION,
                   aws_access_key_id="test", aws_secret_access_key="test")
sqs = boto3.client("sqs", endpoint_url=ENDPOINT_URL, region_name=REGION,
                    aws_access_key_id="test", aws_secret_access_key="test")


def send_status(file_key, status, message, extracted_text=None):
    """Send a status message to the status SQS queue."""
    body = {
        "file_key": file_key,
        "status": status,
        "message": message,
        "timestamp": datetime.utcnow().isoformat() + "Z"
    }
    if extracted_text is not None:
        body["extracted_text"] = extracted_text
    try:
        sqs.send_message(
            QueueUrl=STATUS_QUEUE,
            MessageBody=json.dumps(body)
        )
        print(f"Status sent: {status} for {file_key}")
    except Exception as e:
        print(f"Failed to send status: {e}")


def extract_text_from_pdf(file_bytes):
    """Extract text from PDF bytes using basic parsing."""
    text_parts = []
    content = file_bytes.decode("latin-1")

    # Find all stream objects and extract readable text
    streams = re.findall(r'BT(.*?)ET', content, re.DOTALL)
    for stream in streams:
        # Extract text between parentheses (PDF text operators)
        texts = re.findall(r'\((.*?)\)', stream)
        text_parts.extend(texts)

    if text_parts:
        return " ".join(text_parts)

    # Fallback: extract any readable ASCII sequences
    readable = re.findall(r'[\x20-\x7E]{4,}', content)
    # Filter out PDF structural keywords
    skip = {'stream', 'endstream', 'endobj', 'xref', 'trailer', 'startxref'}
    filtered = [r for r in readable if not any(s in r.lower() for s in skip)]
    if filtered:
        return " ".join(filtered[:50])

    return "[PDF detected - text extraction returned no readable content. The PDF may contain scanned images requiring full OCR.]"


def extract_text_from_image(file_bytes):
    """
    Simulated OCR for images.
    In production, this would use Tesseract, AWS Textract, or another OCR engine.
    For this LocalStack demo, we acknowledge the image and return metadata.
    """
    size_kb = len(file_bytes) / 1024
    # Check for PNG
    if file_bytes[:8] == b'\x89PNG\r\n\x1a\n':
        fmt = "PNG"
    elif file_bytes[:2] == b'\xff\xd8':
        fmt = "JPEG"
    elif file_bytes[:4] == b'GIF8':
        fmt = "GIF"
    elif file_bytes[:4] == b'RIFF':
        fmt = "WEBP"
    else:
        fmt = "Unknown"

    return (
        f"[OCR Processed] Image format: {fmt}, Size: {size_kb:.1f} KB. "
        f"In production, Tesseract/Textract would extract actual text here. "
        f"This is a LocalStack demo showing the full pipeline flow: "
        f"S3 Upload → SQS → Lambda → OCR → Results."
    )


def handler(event, context):
    """Lambda handler triggered by SQS messages from S3 notifications."""
    print(f"Received event: {json.dumps(event)}")

    for record in event.get("Records", []):
        try:
            # Parse SQS message body
            body = json.loads(record.get("body", "{}"))

            # Handle S3 event notification format
            s3_records = body.get("Records", [])
            if not s3_records:
                # Maybe it's a direct message
                print(f"No S3 records found in message: {body}")
                continue

            for s3_record in s3_records:
                bucket = s3_record["s3"]["bucket"]["name"]
                key = s3_record["s3"]["object"]["key"]

                # URL-decode the key
                from urllib.parse import unquote_plus
                key = unquote_plus(key)

                print(f"Processing: s3://{bucket}/{key}")

                # Send PROCESSING status
                send_status(key, "PROCESSING", f"Lambda started OCR on: {key}")

                # Download from S3
                try:
                    response = s3.get_object(Bucket=bucket, Key=key)
                    file_bytes = response["Body"].read()
                    content_type = response.get("ContentType", "")
                    print(f"Downloaded {len(file_bytes)} bytes, type: {content_type}")
                except Exception as e:
                    send_status(key, "ERROR", f"Failed to download from S3: {str(e)}")
                    continue

                # Determine file type and extract text
                extracted_text = ""
                lower_key = key.lower()

                try:
                    if lower_key.endswith(".pdf") or "pdf" in content_type:
                        send_status(key, "PROCESSING", "Extracting text from PDF...")
                        extracted_text = extract_text_from_pdf(file_bytes)
                    elif any(lower_key.endswith(ext) for ext in [".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp", ".tiff"]):
                        send_status(key, "PROCESSING", "Running OCR on image...")
                        extracted_text = extract_text_from_image(file_bytes)
                    else:
                        # Try to read as plain text
                        try:
                            extracted_text = file_bytes.decode("utf-8")
                        except UnicodeDecodeError:
                            extracted_text = f"[Unsupported file format: {key}]"

                except Exception as e:
                    send_status(key, "ERROR", f"OCR extraction failed: {str(e)}")
                    traceback.print_exc()
                    continue

                # Store result in S3
                result_key = f"results/{key}.json"
                result_data = {
                    "source_file": key,
                    "extracted_text": extracted_text,
                    "processed_at": datetime.utcnow().isoformat() + "Z",
                    "file_size_bytes": len(file_bytes)
                }

                try:
                    s3.put_object(
                        Bucket=bucket,
                        Key=result_key,
                        Body=json.dumps(result_data, indent=2),
                        ContentType="application/json"
                    )
                    print(f"Result stored: s3://{bucket}/{result_key}")
                except Exception as e:
                    print(f"Failed to store result: {e}")

                # Send COMPLETED status with extracted text
                send_status(key, "COMPLETED", "OCR processing complete", extracted_text)

        except Exception as e:
            print(f"Error processing record: {e}")
            traceback.print_exc()
            send_status("unknown", "ERROR", f"Processing error: {str(e)}")

    return {"statusCode": 200, "body": "OK"}
