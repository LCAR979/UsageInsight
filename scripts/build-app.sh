#!/usr/bin/env bash

set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
repo_dir="$(cd "$script_dir/.." && pwd)"
app_dir="$repo_dir/build/UsageInsight.app"
contents_dir="$app_dir/Contents"

cd "$repo_dir"
swift build -c release
binary_dir="$(swift build -c release --show-bin-path)"

case "$app_dir" in
  "$repo_dir"/build/*) ;;
  *)
    echo "Refusing to replace unexpected app path: $app_dir" >&2
    exit 1
    ;;
esac

rm -rf "$app_dir"
mkdir -p "$contents_dir/MacOS" "$contents_dir/Resources"
cp "$binary_dir/UsageInsight" "$contents_dir/MacOS/UsageInsight"
cp "$repo_dir/Resources/Info.plist" "$contents_dir/Info.plist"
chmod +x "$contents_dir/MacOS/UsageInsight"

codesign --force --deep --sign - "$app_dir"
echo "Built $app_dir"
