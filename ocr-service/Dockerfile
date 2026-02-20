FROM python:3.12-slim

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
      tesseract-ocr \
      tesseract-ocr-eng \
      poppler-utils \
      curl \
      libglib2.0-0 \
      libsm6 \
      libxext6 \
      libxrender-dev \
    && rm -rf /var/lib/apt/lists/*

RUN pip install --no-cache-dir \
    flask==3.1.* \
    pytesseract==0.3.* \
    Pillow==11.* \
    pypdf==5.* \
    pdf2image==1.17.*

WORKDIR /app
COPY app.py .

EXPOSE 5000
CMD ["python", "-u", "app.py"]
