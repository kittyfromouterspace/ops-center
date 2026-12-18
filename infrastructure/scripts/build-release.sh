#!/bin/bash
set -e

echo "=== Building ops_center release ==="

# Ensure we're in the project root
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
cd "$PROJECT_ROOT"

# Clean previous builds
echo "Cleaning previous builds..."
rm -rf _build/prod/rel/ops_center

# Get dependencies
echo "Installing dependencies..."
mix deps.get --only prod

# Build assets
echo "Building assets..."
mix assets.deploy

# Build release
echo "Building release..."
MIX_ENV=prod mix release --overwrite

# Create tarball
echo "Creating deployment artifact..."
cd _build/prod/rel
tar -czf ops_center-release.tar.gz ops_center/

echo "✅ Release artifact created: _build/prod/rel/ops_center-release.tar.gz"
echo "Size: $(du -h ops_center-release.tar.gz | cut -f1)"
