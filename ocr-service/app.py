"""
OCR Service — POST /ocr with file → returns extracted text.

- Images: Tesseract OCR (tries multiple PSM modes)
- PDFs:   pypdf text extraction first, then pdf2image + Tesseract for scanned pages
"""
import io
import traceback

import pytesseract
from flask import Flask, request, jsonify
from pdf2image import convert_from_bytes
from PIL import Image, ImageFilter, ImageOps
from pypdf import PdfReader

app = Flask(__name__)


# ═══════════════════════════════════════════════════════════
#  Image OCR
# ═══════════════════════════════════════════════════════════

def preprocess_image(img):
    """Preprocess image for better OCR: grayscale, contrast, sharpen."""
    if img.mode == "RGBA":
        # White background for transparent PNGs
        bg = Image.new("RGB", img.size, (255, 255, 255))
        bg.paste(img, mask=img.split()[3])
        img = bg
    elif img.mode != "RGB":
        img = img.convert("RGB")

    # Convert to grayscale
    img = ImageOps.grayscale(img)
    # Auto-contrast
    img = ImageOps.autocontrast(img, cutoff=1)
    # Sharpen
    img = img.filter(ImageFilter.SHARPEN)
    return img


def ocr_image(img, filename="image"):
    """Run Tesseract on a PIL Image, trying multiple configs."""
    w, h = img.size
    print(f"  [IMG] {filename}: {w}x{h} mode={img.mode}")

    processed = preprocess_image(img)

    # Try default first
    text = pytesseract.image_to_string(processed, lang="eng").strip()
    if len(text) > 10:
        print(f"  [IMG] Default PSM → {len(text)} chars")
        return text

    # Try different Page Segmentation Modes
    for psm in [6, 4, 3, 11, 1]:
        try:
            text = pytesseract.image_to_string(
                processed, lang="eng", config=f"--psm {psm}"
            ).strip()
            if len(text) > 10:
                print(f"  [IMG] PSM {psm} → {len(text)} chars")
                return text
        except Exception:
            pass

    # Try on original (unprocessed) as last resort
    if img.mode not in ("L", "RGB"):
        img = img.convert("RGB")
    text = pytesseract.image_to_string(img, lang="eng").strip()
    if text:
        print(f"  [IMG] Raw image → {len(text)} chars")
        return text

    return "[No readable text detected in image]"


# ═══════════════════════════════════════════════════════════
#  PDF OCR
# ═══════════════════════════════════════════════════════════

def ocr_pdf(file_bytes):
    """Extract text from PDF: try pypdf first, then OCR scanned pages."""
    pages_text = []
    total = 0

    # Step 1: pypdf text extraction
    try:
        reader = PdfReader(io.BytesIO(file_bytes))
        total = len(reader.pages)
        print(f"  [PDF] {total} pages, trying pypdf text extraction...")

        for i, page in enumerate(reader.pages):
            try:
                t = (page.extract_text() or "").strip()
                if t:
                    pages_text.append((i, t, "pypdf"))
            except Exception as e:
                print(f"  [PDF] Page {i+1} pypdf error: {e}")

        extracted_chars = sum(len(t) for _, t, _ in pages_text)
        print(f"  [PDF] pypdf got {extracted_chars} chars from {len(pages_text)}/{total} pages")

        # If we got text from all pages, we're done
        if len(pages_text) == total and extracted_chars > 50:
            return format_pages(pages_text, total)

    except Exception as e:
        print(f"  [PDF] pypdf failed entirely: {e}")

    # Step 2: OCR pages that had no text (or all pages if pypdf failed)
    pages_with_text = {i for i, _, _ in pages_text}

    try:
        print(f"  [PDF] Converting to images for Tesseract OCR...")
        images = convert_from_bytes(file_bytes, dpi=300, fmt="png")
        total = len(images)

        for i, img in enumerate(images):
            if i in pages_with_text:
                continue  # Already got text from pypdf
            try:
                print(f"  [PDF] OCR page {i+1}/{total}...")
                t = ocr_image(img, f"page-{i+1}")
                if t and not t.startswith("[No readable"):
                    pages_text.append((i, t, "tesseract"))
                else:
                    pages_text.append((i, "[No text detected on this page]", "none"))
            except Exception as e:
                pages_text.append((i, f"[OCR error: {e}]", "error"))

    except Exception as e:
        print(f"  [PDF] pdf2image failed: {e}")
        traceback.print_exc()
        if not pages_text:
            return f"[PDF OCR failed: {e}]"

    return format_pages(pages_text, total)


def format_pages(pages_text, total):
    """Format page results into a single string."""
    # Sort by page number
    pages_text.sort(key=lambda x: x[0])
    parts = []
    for i, text, method in pages_text:
        parts.append(f"--- Page {i+1}/{total} ({method}) ---\n{text}")
    return "\n\n".join(parts)


# ═══════════════════════════════════════════════════════════
#  Routes
# ═══════════════════════════════════════════════════════════

@app.route("/health", methods=["GET"])
def health():
    try:
        v = pytesseract.get_tesseract_version()
        return jsonify({"status": "ok", "tesseract": str(v)})
    except Exception as e:
        return jsonify({"status": "error", "error": str(e)}), 500


@app.route("/ocr", methods=["POST"])
def ocr_endpoint():
    """
    POST /ocr — extract text from uploaded file.

    Accepts multipart (field='file') or raw body with X-Filename header.
    Returns: {"text": "...", "method": "...", "filename": "...", "size_bytes": N}
    """
    try:
        if "file" in request.files:
            f = request.files["file"]
            data = f.read()
            fname = f.filename or "unknown"
            ctype = f.content_type or ""
        else:
            data = request.get_data()
            fname = request.headers.get("X-Filename", "unknown")
            ctype = request.content_type or ""

        if not data:
            return jsonify({"error": "No file data"}), 400

        print(f"\n{'='*60}")
        print(f"[OCR] File: {fname} | Size: {len(data)} bytes | Type: {ctype}")
        print(f"{'='*60}")

        lower = fname.lower()
        method = "unknown"

        if lower.endswith(".pdf") or "pdf" in ctype.lower():
            text = ocr_pdf(data)
            method = "pdf-ocr"
        elif any(lower.endswith(e) for e in
                 (".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp", ".tiff", ".tif")):
            img = Image.open(io.BytesIO(data))
            text = ocr_image(img, fname)
            method = "tesseract"
        else:
            # Unknown — try as image
            try:
                img = Image.open(io.BytesIO(data))
                text = ocr_image(img, fname)
                method = "tesseract"
            except Exception:
                try:
                    text = data.decode("utf-8")
                    method = "plaintext"
                except UnicodeDecodeError:
                    text = f"[Unsupported file: {fname}]"
                    method = "unsupported"

        print(f"[OCR] Result: {len(text)} chars via {method}")
        print(f"[OCR] Preview: {text[:200]}...")

        return jsonify({
            "text": text,
            "method": method,
            "filename": fname,
            "size_bytes": len(data),
        })

    except Exception as e:
        print(f"[OCR] FATAL: {e}")
        traceback.print_exc()
        return jsonify({"error": str(e)}), 500


if __name__ == "__main__":
    v = pytesseract.get_tesseract_version()
    print("=" * 60)
    print(f"  OCR Service | Tesseract {v}")
    print(f"  POST /ocr   | GET /health")
    print("=" * 60)
    app.run(host="0.0.0.0", port=5000, debug=False)
