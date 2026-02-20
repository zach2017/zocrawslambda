"""
OCR Processor Lambda
====================
Triggered by SQS (from S3 event notification).
Extracts text from PDFs (using pypdf) and images.
Sends status updates to SQS status queue.
Stores results in S3.

IMPORTANT: This Lambda runs in a Docker container on the
"ocr-pipeline" Docker network. It reaches LocalStack via
http://localstack:4566 — NOT localhost.
"""
import io
import json
import os
import re
import struct
import traceback
import zlib
from datetime import datetime
from urllib.parse import unquote_plus

import boto3

# ── Config ────────────────────────────────────────────────────
# Default endpoint is localstack on the Docker network
ENDPOINT = os.environ.get("AWS_ENDPOINT_URL", "http://localstack:4566")
REGION = os.environ.get("AWS_DEFAULT_REGION", "us-east-1")
STATUS_QUEUE = os.environ.get(
    "STATUS_QUEUE_URL",
    "http://localstack:4566/000000000000/ocr-status-queue",
)
RESULT_BUCKET = os.environ.get("RESULT_BUCKET", "ocr-documents")

print(f"[INIT] Endpoint={ENDPOINT} StatusQueue={STATUS_QUEUE} Bucket={RESULT_BUCKET}")

# ── AWS Clients ───────────────────────────────────────────────
_opts = dict(
    endpoint_url=ENDPOINT,
    region_name=REGION,
    aws_access_key_id="test",
    aws_secret_access_key="test",
)
s3_client = boto3.client("s3", **_opts)
sqs_client = boto3.client("sqs", **_opts)


def send_status(file_key, status, message, extracted_text=None):
    """Send status update to the status SQS queue."""
    body = {
        "file_key": file_key,
        "status": status,
        "message": message,
        "timestamp": datetime.utcnow().isoformat() + "Z",
    }
    if extracted_text is not None:
        body["extracted_text"] = extracted_text
    try:
        sqs_client.send_message(
            QueueUrl=STATUS_QUEUE, MessageBody=json.dumps(body)
        )
        print(f"[STATUS] {status} | {file_key} | {message}")
    except Exception as e:
        print(f"[STATUS-ERR] {e}")
        traceback.print_exc()


# ══════════════════════════════════════════════════════════════
#  PDF Text Extraction
# ══════════════════════════════════════════════════════════════

def extract_pdf_with_pypdf(data: bytes) -> str:
    """Use pypdf library for proper PDF text extraction."""
    try:
        from pypdf import PdfReader

        reader = PdfReader(io.BytesIO(data))
        pages_text = []
        total_pages = len(reader.pages)

        for i, page in enumerate(reader.pages):
            try:
                text = page.extract_text()
                if text and text.strip():
                    pages_text.append(f"--- Page {i+1}/{total_pages} ---\n{text.strip()}")
            except Exception as e:
                pages_text.append(f"--- Page {i+1}/{total_pages} ---\n[Extraction error: {e}]")

        if pages_text:
            return "\n\n".join(pages_text)
        else:
            return f"[PDF has {total_pages} page(s) but no extractable text. The pages may contain scanned images requiring OCR.]"

    except ImportError:
        print("[WARN] pypdf not available, falling back to regex parser")
        return extract_pdf_fallback(data)
    except Exception as e:
        print(f"[WARN] pypdf failed: {e}, falling back")
        return extract_pdf_fallback(data)


def extract_pdf_fallback(data: bytes) -> str:
    """Fallback PDF parser — extracts text operators from raw PDF streams."""
    text_parts = []
    content = data.decode("latin-1", errors="replace")

    # Method 1: Find BT...ET text blocks and extract strings
    for block in re.findall(r"BT(.*?)ET", content, re.DOTALL):
        # Parenthesized strings: (Hello World)
        for match in re.findall(r"\(([^)]*)\)", block):
            cleaned = match.strip()
            if cleaned and len(cleaned) > 1:
                text_parts.append(cleaned)
        # Hex strings: <48656C6C6F>
        for hex_match in re.findall(r"<([0-9A-Fa-f\s]+)>", block):
            try:
                hex_clean = hex_match.replace(" ", "")
                if len(hex_clean) % 2 == 0:
                    decoded = bytes.fromhex(hex_clean).decode("utf-16-be", errors="replace")
                    if decoded.strip():
                        text_parts.append(decoded.strip())
            except (ValueError, UnicodeDecodeError):
                pass

    if text_parts:
        return " ".join(text_parts)

    # Method 2: Decompress FlateDecode streams and search for text
    for match in re.finditer(rb"stream\r?\n(.+?)\r?\nendstream", data, re.DOTALL):
        try:
            decompressed = zlib.decompress(match.group(1)).decode("latin-1", errors="replace")
            for block in re.findall(r"BT(.*?)ET", decompressed, re.DOTALL):
                for s in re.findall(r"\(([^)]*)\)", block):
                    if s.strip() and len(s.strip()) > 1:
                        text_parts.append(s.strip())
        except (zlib.error, UnicodeDecodeError):
            pass

    if text_parts:
        return " ".join(text_parts)

    # Method 3: Last resort — grab readable ASCII sequences
    readable = re.findall(r"[\x20-\x7E]{5,}", content)
    skip = {"stream", "endstream", "endobj", "xref", "trailer", "startxref",
            "obj", "null", "true", "false", "length", "filter", "flatedecode",
            "type", "font", "pages", "page", "catalog", "resources"}
    filtered = [r for r in readable
                if not any(r.lower().strip().startswith(s) for s in skip)
                and not r.startswith("/")
                and not r.startswith("%")
                and len(r) > 5]
    if filtered:
        return " ".join(filtered[:80])

    return "[PDF processed — no text could be extracted. The file may contain only images.]"


# ══════════════════════════════════════════════════════════════
#  Image Text Extraction
# ══════════════════════════════════════════════════════════════

def get_image_info(data: bytes) -> dict:
    """Extract metadata from image bytes (no external deps)."""
    info = {"format": "Unknown", "width": 0, "height": 0, "size_kb": len(data) / 1024}

    # PNG
    if data[:8] == b"\x89PNG\r\n\x1a\n":
        info["format"] = "PNG"
        if len(data) >= 24:
            w, h = struct.unpack(">II", data[16:24])
            info["width"], info["height"] = w, h
        # Extract tEXt/iTXt chunks (PNG can contain text metadata)
        info["text_chunks"] = extract_png_text(data)

    # JPEG
    elif data[:2] == b"\xff\xd8":
        info["format"] = "JPEG"
        info["width"], info["height"] = parse_jpeg_dimensions(data)

    # GIF
    elif data[:4] == b"GIF8":
        info["format"] = "GIF"
        if len(data) >= 10:
            w, h = struct.unpack("<HH", data[6:10])
            info["width"], info["height"] = w, h

    # WEBP
    elif data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        info["format"] = "WEBP"

    # BMP
    elif data[:2] == b"BM":
        info["format"] = "BMP"
        if len(data) >= 26:
            w, h = struct.unpack("<II", data[18:26])
            info["width"], info["height"] = w, abs(h)

    # TIFF
    elif data[:2] in (b"II", b"MM"):
        info["format"] = "TIFF"

    return info


def extract_png_text(data: bytes) -> list:
    """Extract text chunks from PNG files (tEXt, iTXt)."""
    texts = []
    pos = 8  # Skip PNG signature
    while pos < len(data) - 8:
        try:
            chunk_len = struct.unpack(">I", data[pos:pos+4])[0]
            chunk_type = data[pos+4:pos+8].decode("ascii", errors="replace")
            chunk_data = data[pos+8:pos+8+chunk_len]

            if chunk_type == "tEXt":
                parts = chunk_data.split(b"\x00", 1)
                if len(parts) == 2:
                    key = parts[0].decode("latin-1", errors="replace")
                    val = parts[1].decode("latin-1", errors="replace")
                    texts.append(f"{key}: {val}")

            elif chunk_type == "iTXt":
                null_pos = chunk_data.find(b"\x00")
                if null_pos > 0:
                    key = chunk_data[:null_pos].decode("utf-8", errors="replace")
                    rest = chunk_data[null_pos+1:]
                    texts.append(f"{key}: {rest.decode('utf-8', errors='replace')[:200]}")

            pos += 12 + chunk_len  # 4(len) + 4(type) + data + 4(crc)

            if chunk_type == "IEND":
                break
        except (struct.error, IndexError):
            break

    return texts


def parse_jpeg_dimensions(data: bytes) -> tuple:
    """Parse JPEG dimensions from SOF markers."""
    pos = 2
    while pos < len(data) - 9:
        if data[pos] != 0xFF:
            break
        marker = data[pos + 1]
        if marker in (0xC0, 0xC1, 0xC2):  # SOF markers
            h = struct.unpack(">H", data[pos+5:pos+7])[0]
            w = struct.unpack(">H", data[pos+7:pos+9])[0]
            return w, h
        elif marker == 0xD9:  # EOI
            break
        elif marker in (0xD0, 0xD1, 0xD2, 0xD3, 0xD4, 0xD5, 0xD6, 0xD7, 0xD8, 0x01):
            pos += 2
        else:
            if pos + 3 < len(data):
                seg_len = struct.unpack(">H", data[pos+2:pos+4])[0]
                pos += 2 + seg_len
            else:
                break
    return 0, 0


def extract_text_from_image(data: bytes, filename: str) -> str:
    """Extract what we can from images without Tesseract."""
    info = get_image_info(data)

    lines = [
        f"Image: {filename}",
        f"Format: {info['format']}",
        f"Dimensions: {info['width']}×{info['height']}px" if info['width'] else "",
        f"Size: {info['size_kb']:.1f} KB",
        "",
    ]

    # If PNG has text chunks, show them
    if info.get("text_chunks"):
        lines.append("Embedded text metadata found in image:")
        for chunk in info["text_chunks"]:
            lines.append(f"  {chunk}")
        lines.append("")

    lines.extend([
        "Note: Full OCR text extraction from image pixels requires",
        "Tesseract or AWS Textract. This demo extracts image metadata",
        "and any embedded text data. For production use, add:",
        "  pip install pytesseract Pillow",
        "  apt install tesseract-ocr",
    ])

    return "\n".join(l for l in lines if l is not None)


# ══════════════════════════════════════════════════════════════
#  Lambda Handler
# ══════════════════════════════════════════════════════════════

def handler(event, context):
    """Entry point — receives SQS events containing S3 notifications."""
    records = event.get("Records", [])
    print(f"[LAMBDA] Invoked with {len(records)} SQS record(s)")
    print(f"[LAMBDA] Event: {json.dumps(event)[:500]}")

    for record in records:
        sqs_body = record.get("body", "{}")
        print(f"[LAMBDA] SQS body: {sqs_body[:300]}")

        try:
            body = json.loads(sqs_body)
        except json.JSONDecodeError as e:
            print(f"[LAMBDA] Bad JSON in SQS body: {e}")
            continue

        s3_records = body.get("Records", [])
        if not s3_records:
            # Some S3 notifications have different structure
            print(f"[LAMBDA] No 'Records' key. Body keys: {list(body.keys())}")
            continue

        for s3_rec in s3_records:
            try:
                bucket = s3_rec["s3"]["bucket"]["name"]
                raw_key = s3_rec["s3"]["object"]["key"]
                key = unquote_plus(raw_key)
                filename = key.split("/")[-1] if "/" in key else key

                print(f"[LAMBDA] Processing s3://{bucket}/{key}")
                send_status(key, "PROCESSING", f"Started: {filename}")

                # Download file from S3
                try:
                    obj = s3_client.get_object(Bucket=bucket, Key=key)
                    file_bytes = obj["Body"].read()
                    content_type = obj.get("ContentType", "application/octet-stream")
                    print(f"[LAMBDA] Downloaded {len(file_bytes)} bytes, type={content_type}")
                except Exception as e:
                    msg = f"S3 download failed: {e}"
                    print(f"[LAMBDA] {msg}")
                    send_status(key, "ERROR", msg)
                    continue

                # Extract text
                extracted = ""
                lower = key.lower()
                try:
                    if lower.endswith(".pdf") or "pdf" in content_type.lower():
                        send_status(key, "PROCESSING", "Extracting text from PDF...")
                        extracted = extract_pdf_with_pypdf(file_bytes)
                        print(f"[LAMBDA] PDF extracted {len(extracted)} chars")

                    elif any(lower.endswith(e) for e in
                             (".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp", ".tiff")):
                        send_status(key, "PROCESSING", "Analyzing image...")
                        extracted = extract_text_from_image(file_bytes, filename)

                    else:
                        # Try plain text
                        try:
                            extracted = file_bytes.decode("utf-8")
                            if extracted.strip():
                                print(f"[LAMBDA] Plain text: {len(extracted)} chars")
                            else:
                                extracted = f"[Empty file: {filename}]"
                        except UnicodeDecodeError:
                            extracted = f"[Binary file — unsupported format: {filename}]"

                except Exception as e:
                    msg = f"Extraction failed: {e}"
                    print(f"[LAMBDA] {msg}")
                    traceback.print_exc()
                    send_status(key, "ERROR", msg)
                    continue

                # Store result in S3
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
                    s3_client.put_object(
                        Bucket=bucket,
                        Key=result_key,
                        Body=json.dumps(result_obj, indent=2),
                        ContentType="application/json",
                    )
                    print(f"[LAMBDA] Result → s3://{bucket}/{result_key}")
                except Exception as e:
                    print(f"[LAMBDA] Result save failed: {e}")

                # Send COMPLETED
                send_status(key, "COMPLETED", f"Done: {filename}", extracted)
                print(f"[LAMBDA] ✅ Completed: {key}")

            except KeyError as e:
                print(f"[LAMBDA] Missing key in S3 record: {e}")
                print(f"[LAMBDA] Record: {json.dumps(s3_rec)[:300]}")
            except Exception as e:
                print(f"[LAMBDA] Error: {e}")
                traceback.print_exc()
                send_status("unknown", "ERROR", str(e))

    return {"statusCode": 200, "body": json.dumps({"processed": len(records)})}
