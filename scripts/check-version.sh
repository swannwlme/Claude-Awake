#!/bin/bash
# Prints the version from project.yml and whether it still has to be released.
# Fails if the app changed since an existing release without a version bump.
set -euo pipefail
cd "$(dirname "$0")/.."

version=$(sed -n 's/^ *MARKETING_VERSION: *"\(.*\)"/\1/p' project.yml)
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "::error::Invalid MARKETING_VERSION: '$version'"; exit 1; }
tag="v$version"

release=true
if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
  if ! git diff --quiet "$tag" HEAD -- Sources Resources project.yml; then
    echo "::error::The app changed but $tag already exists: bump MARKETING_VERSION in project.yml"
    exit 1
  fi
  release=false
  echo "::notice::$tag is already released and the app is unchanged: nothing to publish"
fi

echo "version=$version"
echo "release=$release"
