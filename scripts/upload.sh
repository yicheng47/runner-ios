#!/bin/bash
# Archives main, uploads it to App Store Connect and tags the commit ios/<version>-<build>.
# The build number is the highest ios/<version>-N tag plus one; override with BUILD=N.
# ARCHIVE_ONLY=1 skips the main/clean checks, the upload and the tag.
set -euo pipefail
cd "$(dirname "$0")/.."

version=$(sed -nE 's/^ *MARKETING_VERSION: "?([^"]+)"?$/\1/p' project.yml)
[ -n "$version" ] || { echo "No MARKETING_VERSION in project.yml." >&2; exit 1; }

xcodegen generate --quiet

stamp=
channel=
heartbeat=NO
if [ -z "${ARCHIVE_ONLY:-}" ]; then
    git fetch --quiet --tags origin main
    [ "$(git branch --show-current)" = main ] || { echo "Upload from main." >&2; exit 1; }
    [ -z "$(git status --porcelain)" ] || { echo "The working tree isn't clean (including the regenerated project)." >&2; exit 1; }
    [ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || { echo "main doesn't match origin/main." >&2; exit 1; }
    existing=$(git tag --points-at HEAD --list "ios/$version-*")
    [ -z "$existing" ] || { echo "HEAD is already uploaded as $existing." >&2; exit 1; }
    stamp=$(date -u +%Y%m%d.%H%M)
    channel=production
    # Approve only after the iOS contract, guide and store disclosures are verified.
    if [ "${RUNNER_HEARTBEAT_APPROVED:-}" = YES ]; then heartbeat=YES; fi
fi

last=$(git tag --list "ios/$version-*" | sed "s|^ios/$version-||" | grep -E '^[0-9]+$' | sort -n | tail -1 || true)
# TestFlight builds through 0.1.0 (13) predate the public repository.
if [ "$version" = "0.1.0" ] && [ "${last:-0}" -lt 13 ]; then last=13; fi
build=${BUILD:-$(( ${last:-0} + 1 ))}
tag="ios/$version-$build"
git rev-parse -q --verify "refs/tags/$tag" > /dev/null && { echo "$tag already exists." >&2; exit 1; }

# Saved where the Organizer lists archives, so its crash reports symbolicate against this build.
archive="$HOME/Library/Developer/Xcode/Archives/$(date +%F)/Runner $version ($build).xcarchive"
echo "Archiving $version ($build) from $(git rev-parse --short HEAD)"
xcodebuild -project Runner.xcodeproj -scheme Runner -configuration Release \
    -destination 'generic/platform=iOS' -derivedDataPath ./build -archivePath "$archive" \
    -allowProvisioningUpdates CURRENT_PROJECT_VERSION="$build" RUNNER_BUILD_STAMP="$stamp" \
    RUNNER_RELEASE_CHANNEL="$channel" RUNNER_HEARTBEAT_APPROVED="$heartbeat" \
    archive 2>&1 | grep -E "error:|warning:|ARCHIVE"

if [ -n "${ARCHIVE_ONLY:-}" ]; then
    echo "Archived $archive"
    exit 0
fi

echo "Uploading $version ($build)"
xcodebuild -exportArchive -archivePath "$archive" -exportOptionsPlist scripts/ExportOptions.plist \
    -exportPath ./build/upload -allowProvisioningUpdates 2>&1 | grep -E "error:|warning:|EXPORT|Upload|upload"

git tag -a "$tag" -m "TestFlight $version ($build)"
git push --quiet origin "$tag"
echo "Uploaded $version ($build) and pushed $tag"
