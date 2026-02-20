#!/bin/bash
# ──────────────────────────────────────────────────
#  RESET: Destroys all containers, volumes, networks
#  and rebuilds from scratch. Run this if you see
#  the old "demo extracts image metadata" message.
# ──────────────────────────────────────────────────
set -e

echo ""
echo "🧹 Cleaning up everything..."
echo ""

# Stop and remove containers + volumes + orphans
docker-compose down -v --remove-orphans 2>/dev/null || true

# Remove any leftover volumes from previous builds
docker volume rm localstack-ocr_ls-data 2>/dev/null || true
docker volume rm localstack-ocr_localstack-data 2>/dev/null || true

# Remove old LocalStack Lambda images that may be cached
echo "🗑  Removing cached Lambda containers..."
docker ps -a --filter "name=localstack_lambda" -q | xargs -r docker rm -f 2>/dev/null || true
docker images --filter "reference=*lambda*" -q | xargs -r docker rmi -f 2>/dev/null || true

echo ""
echo "🔨 Building OCR service (installs Tesseract)..."
echo ""
docker-compose build --no-cache ocr-service

echo ""
echo "🚀 Starting all services..."
echo ""
docker-compose up -d

echo ""
echo "⏳ Waiting for initialization (watch logs below)..."
echo "   Press Ctrl+C when you see 'Pipeline Ready!'"
echo ""
docker logs -f localstack
