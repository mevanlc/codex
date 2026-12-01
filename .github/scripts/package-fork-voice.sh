#!/usr/bin/env bash
set -euo pipefail

# Build on a runner matching the app's architecture. Linux's voice host uses
# GNU libc even though the app itself is built for MUSL.
arch="${APP_TARGET%%-*}"
voice_target="$APP_TARGET"
voice_host=codex-voice-host
wrapper=(--remote-download-toplevel --print-failed-action-summary)
flags=(--config=release --build_metadata="COMMIT_SHA=$STABLE_GIT_COMMIT")
case "$APP_TARGET" in
  *-unknown-linux-musl)
    prefix=linux_$arch
    voice_target="${APP_TARGET%-musl}-gnu"
    ;;
  *-apple-darwin)
    prefix=macos_$arch
    flags+=(--macos_minimum_os=14.0)
    ;;
  *-pc-windows-msvc)
    prefix=windows_$arch
    voice_host+=.exe
    wrapper+=(--windows-msvc-host-platform)
    flags+=(--platforms=//:local_windows_msvc '--output_groups=default,receipt,sdk')
    ;;
  *) echo "Unsupported voice package target: $APP_TARGET" >&2; exit 1 ;;
esac

# The release workflow stamps Cargo.toml and builds the CLI before this step,
# so Cargo has already refreshed the workspace versions in Cargo.lock.
build=(bash .github/scripts/run-bazel-ci.sh "${wrapper[@]}" -- build "${flags[@]}" --
  "//third_party/voice:native_runtime_$prefix" //codex-rs/voice-host:codex-voice-host)
if [[ "$APP_TARGET" == *-pc-windows-msvc ]]; then
  build[0]=$(cygpath -w "$BASH")
  MSYS2_ARG_CONV_EXCL='*' VOICE_ARCH="$arch" \
    python .github/scripts/watch_voice_bazel.py "${build[@]}"
else
  "${build[@]}"
fi

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
runtime="$stage/runtime"
helper="$stage/$voice_host"
voice_scripts=third_party/voice
python "$voice_scripts/release_runtime.py" stage --target "$voice_target" \
  --source "bazel-bin/third_party/voice/native_runtime_$prefix" --output "$runtime"
cp "bazel-bin/codex-rs/voice-host/$voice_host" "$helper"
chmod -R u+w "$stage"
chmod a+x "$helper"

case "$APP_TARGET" in
  *-apple-darwin)
    find "$runtime" -name '*.dylib' -exec codesign --force --sign - {} +
    codesign --force --sign - --identifier com.openai.codex.voice-host \
      --entitlements .github/scripts/macos-signing/codex-voice-host.entitlements.plist "$helper"
    ;;
  *-pc-windows-msvc)
    python "$voice_scripts/windows_crt.py" --root "$runtime" --target "$voice_target" --helper "$helper"
    ;;
esac

python "$voice_scripts/release_runtime.py" seal --target "$voice_target" --output "$runtime"
python "$voice_scripts/assemble_package.py" --package "$PACKAGE_DIR" --helper "$helper" \
  --runtime "$runtime" --voice-target "$voice_target" --build-commit "$STABLE_GIT_COMMIT" \
  --release-version "$VERSION" --output "$stage/package"
PYTHONPATH=scripts python - "$stage/package" "$ARCHIVE_PATH" <<'PY'
import sys
from pathlib import Path

from codex_package.archive import write_archive

write_archive(Path(sys.argv[1]), Path(sys.argv[2]), force=True)
PY
