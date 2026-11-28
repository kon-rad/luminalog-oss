#!/usr/bin/env bash
set -euo pipefail

# The upstream standalone Swift package is not yet published. Build its pinned
# source checkout and point ArgoSpeech at the resulting local Swift package.
revision=4a4e08f99c62ae1036551c259477fe4f3127f092
checkout="${ARGOSPEECH_NATIVE_CHECKOUT:-${TMPDIR:-/tmp}/argospeech-transcribe-cpp}"

if ! command -v cmake >/dev/null 2>&1; then
  echo 'cmake is required' >&2
  exit 1
fi
if [ ! -d "$checkout/.git" ]; then
  git init -q "$checkout"
  git -C "$checkout" remote add origin https://github.com/handy-computer/transcribe.cpp.git
fi
git -C "$checkout" fetch --depth 1 origin "$revision"
git -C "$checkout" checkout --detach -q FETCH_HEAD
TRANSCRIBE_XCFRAMEWORK_SLICES="${TRANSCRIBE_XCFRAMEWORK_SLICES:-macos ios-device ios-sim}" \
  "$checkout/scripts/ci/build_xcframework.sh"
printf 'ARGOSPEECH_TRANSCRIBE_CPP_PACKAGE=%s\n' "$checkout/bindings/swift"
