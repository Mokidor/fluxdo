#!/usr/bin/env bash
set -euo pipefail

export FLUXDO_SYSTEM_FFMPEG=1
defines=()
if [[ -n "${FLUXDO_RELEASE_VERSION:-}" ]]; then
  defines+=(--dart-define="FLUXDO_RELEASE_VERSION=${FLUXDO_RELEASE_VERSION}")
fi
if [[ -n "${FLUXDO_UPDATE_REPO:-}" ]]; then
  defines+=(--dart-define="FLUXDO_UPDATE_REPO=${FLUXDO_UPDATE_REPO}")
fi
dart tool/flutterw.dart build linux --release "${defines[@]}"
dart tool/bridge/check_exports.dart linux x86_64 build/linux/x64/release/bundle/native/libfluxdo_core.so
python3 -m scripts.ci.linux.package --tag "$1" --output dist
