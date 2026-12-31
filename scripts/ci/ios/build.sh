#!/usr/bin/env bash
set -euo pipefail

version=$1
defines=(--dart-define="FLUXDO_RELEASE_VERSION=$version")
if [[ -n "${FLUXDO_UPDATE_REPO:-}" ]]; then
  defines+=(--dart-define="FLUXDO_UPDATE_REPO=${FLUXDO_UPDATE_REPO}")
fi
dart tool/flutterw.dart build ios --release --no-codesign \
  --build-name="${version%%[-+]*}" "${defines[@]}"
dart tool/bridge/check_exports.dart ios arm64 build/ios/iphoneos/Runner.app/Runner

mkdir -p dist
out="$PWD/dist/fluxdo-unsigned.ipa"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/Payload"
cp -R build/ios/iphoneos/Runner.app "$stage/Payload/"
(cd "$stage" && zip -qr release.ipa Payload)
mv "$stage/release.ipa" "$out"
