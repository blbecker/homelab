#!/usr/bin/env bash
set -euo pipefail

# Test Kyverno policies using the Kyverno CLI
# This script runs the Kyverno test suite for the rewrite-images-to-harbor policy

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
TEST_DIR="$REPO_ROOT/tests/kyverno/rewrite-images-to-harbor"

echo "🔍 Testing Kyverno policy: rewrite-images-to-harbor"

# Check if docker/podman is available
if command -v docker &> /dev/null; then
    CONTAINER_RUNTIME="docker"
elif command -v podman &> /dev/null; then
    CONTAINER_RUNTIME="podman"
else
    echo "❌ Neither docker nor podman found. Please install one of them."
    exit 1
fi

echo "📦 Using container runtime: $CONTAINER_RUNTIME"
echo "📁 Test directory: $TEST_DIR"

# Run the kyverno test
"$CONTAINER_RUNTIME" run --rm \
  -v "$REPO_ROOT:/data" \
  ghcr.io/kyverno/kyverno-cli:v1.17.1 \
  test /data/tests/kyverno/rewrite-images-to-harbor/

if [ $? -eq 0 ]; then
    echo "✅ All Kyverno tests passed!"
else
    echo "❌ Kyverno tests failed"
    exit 1
fi