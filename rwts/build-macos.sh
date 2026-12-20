#!/usr/bin/env bash
# Build, sign and notarize the macOS QuickSupport DMGs for one architecture.
#
# The build-macos jobs of .github/workflows/rwts-release.yml run this on the
# shared macOS runners, once per architecture. A team member can also run it
# on any Mac with Xcode when the runners are down. It repeats the macOS job
# of the upstream workflow, with signing replaced by rwts-sign.
#
# Usage:  rwts/build-macos.sh <version> [arch]     # e.g. 1.4.9-1 x86_64
#         arch is x86_64 or arm64; the default is the host. An arm64 Mac can
#         cross-build x86_64 (cargo --target plus the vcpkg x64-osx triplet).
# Needs:  Xcode, Homebrew, rustup, rwts-sign, and flutter on PATH: 3.24.5 for
#         x86_64, 3.44.9 for arm64 (as upstream).
#         For arm64 outside Actions, first run
#         .github/patches/apply_flutter_3.44_source_patches.sh with GNU sed.
#         In Actions rwts-sign uses the job's OIDC token; on a Mac set
#         RWTS_SIGN_TOKEN or keep a chmod 600 .rwts-sign.credentials.
set -euo pipefail
VERSION="${1:?usage: rwts/build-macos.sh <version>}"
cd "$(dirname "$0")/.."
APP_NAME="RWTS QuickSupport"
ARCH="${2:-$(uname -m)}"
case "$ARCH" in x86_64|arm64) ;; *) echo "arch must be x86_64 or arm64" >&2; exit 1;; esac
TARGET=$([ "$ARCH" = arm64 ] && echo aarch64-apple-darwin || echo x86_64-apple-darwin)
TRIPLET=$([ "$ARCH" = arm64 ] && echo arm64-osx || echo x64-osx)
export MAC_ARCH="$ARCH"
export RWTS_VERSION="$VERSION" # in-app update check compares against this
EXTRA=$([ "$ARCH" = arm64 ] && echo "--screencapturekit" || echo "")

command -v rwts-sign >/dev/null || pipx install rwts-sign --pip-args "--index-url https://devpi.realworld.net.au/realworld/dev/+simple/"
# vcpkg uses the system Ninja when VCPKG_FORCE_SYSTEM_BINARIES is set, as run-vcpkg does on the runner.
brew list create-dmg pkgconf cocoapods ninja >/dev/null 2>&1 || brew install create-dmg pkgconf cocoapods ninja
# Homebrew ships NASM 3.x, which breaks the aom build. Put 2.16.03 first on PATH.
if ! nasm --version 2>/dev/null | grep -q 'version 2\.'; then
  NASM_ZIP="$(mktemp -d)/nasm-2.16.03-macosx.zip"
  curl -fsSL -o "$NASM_ZIP" https://www.nasm.us/pub/nasm/releasebuilds/2.16.03/macosx/nasm-2.16.03-macosx.zip
  echo "0d29bcd8a5fc617333f4549c7c1f93d1866a4a0915c40359e0a8585bb1a5aa75  $NASM_ZIP" | shasum -a 256 -c -
  mkdir -p "$HOME/.local/bin"
  unzip -j -o -q "$NASM_ZIP" nasm-2.16.03/nasm -d "$HOME/.local/bin"
  export PATH="$HOME/.local/bin:$PATH"
  nasm --version | grep -q 'version 2\.'
fi
rustup toolchain install 1.81 --profile minimal >/dev/null
rustup target add --toolchain 1.81 "$TARGET" >/dev/null
rustup component add rustfmt --toolchain 1.81 >/dev/null
export RUSTUP_TOOLCHAIN=1.81
# Read the whole output first: Flutter may print an update notice before the version line,
# and a pipe that closes early makes it crash with a broken pipe.
FLUTTER_VERSION_OUTPUT="$(flutter --version 2>&1)"
FLUTTER_WANTED=$([ "$ARCH" = arm64 ] && echo 3.44.9 || echo 3.24.5)
grep -q "^Flutter $FLUTTER_WANTED" <<<"$FLUTTER_VERSION_OUTPUT" || { echo "flutter $FLUTTER_WANTED required, got:" >&2; echo "$FLUTTER_VERSION_OUTPUT" >&2; exit 1; }

# bindgen 0.59 in libs/scrap cannot parse headers through a very new Homebrew
# libclang (silently emits empty structs). Use Xcode's libclang instead.
XCODE_LIBCLANG="$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain/usr/lib"
[ -f "$XCODE_LIBCLANG/libclang.dylib" ] && export LIBCLANG_PATH="$XCODE_LIBCLANG"

# Bridge files (normally produced by the generate-bridge job).
if [ ! -f src/bridge_generated.rs ] || [ ! -f flutter/lib/generated_bridge.dart ]; then
  cargo install cargo-expand --version 1.0.95 --locked
  cargo install flutter_rust_bridge_codegen --version 1.80.1 --features uuid --locked
  (cd flutter && flutter pub get)
  ~/.cargo/bin/flutter_rust_bridge_codegen --rust-input ./src/flutter_ffi.rs --dart-output ./flutter/lib/generated_bridge.dart --c-output ./flutter/macos/Runner/bridge_generated.h
fi

# vcpkg native libraries.
export VCPKG_ROOT="${VCPKG_ROOT:-$HOME/vcpkg}"
if [ ! -x "$VCPKG_ROOT/vcpkg" ]; then
  git clone -q https://github.com/microsoft/vcpkg "$VCPKG_ROOT"
  (cd "$VCPKG_ROOT" && git checkout -q 9e593bb18ea69cc5095e012465dcd675a822ed0d && ./bootstrap-vcpkg.sh -disableMetrics)
fi
# ffmpeg is a "host" dependency in vcpkg.json; pin the host triplet too or a cross build gets the wrong one.
if ! "$VCPKG_ROOT/vcpkg" install --triplet "$TRIPLET" --host-triplet "$TRIPLET" --x-install-root="$VCPKG_ROOT/installed"; then
  # As the upstream workflow: show the vcpkg logs, or the cause stays on the runner.
  cmake --version || true
  find "$VCPKG_ROOT/buildtrees" -name "*.log" | while read -r log; do echo "$log:"; cat "$log"; done
  exit 1
fi

# Xcode 27 refuses the upstream 10.14 deployment target, so both architectures build for 12.3.
if true; then
  MIN=12.3
  sed -i '' -e "s/MACOSX_DEPLOYMENT_TARGET\=[0-9]*.[0-9]*/MACOSX_DEPLOYMENT_TARGET=${MIN}/" build.py
  sed -i '' -e "s/platform :osx, '.*'/platform :osx, '${MIN}'/" flutter/macos/Podfile
  sed -i '' -e "s/osx_minimum_system_version = \"[0-9]*.[0-9]*\"/osx_minimum_system_version = \"${MIN}\"/" Cargo.toml
  sed -i '' -e "s/MACOSX_DEPLOYMENT_TARGET = [0-9]*.[0-9]*;/MACOSX_DEPLOYMENT_TARGET = ${MIN};/" flutter/macos/Runner.xcodeproj/project.pbxproj
fi
# Xcode adds com.apple.security.get-task-allow to ad-hoc ("-") signatures.
# rcodesign keeps the entitlements it finds, and Apple's notary rejects that one.
export FLUTTER_XCODE_CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO
# Products left by a build for the other architecture break the Flutter link step.
rm -rf flutter/build/macos
./build.py --flutter --hwcodec --unix-file-copy-paste $EXTRA
git checkout -q build.py flutter/macos/Podfile Cargo.toml flutter/macos/Runner.xcodeproj/project.pbxproj || true

APP="flutter/build/macos/Build/Products/Release/${APP_NAME}.app"
# Uploads of ~30 MB sometimes hit a write timeout; one retry covers that.
sign() { rwts-sign "$@" || { echo "rwts-sign failed, retrying once" >&2; sleep 10; rwts-sign "$@"; }; }
mkdir -p SignOutput
for flavour in quicksupport technician; do
  W="/tmp/qs-$flavour"; rm -rf "$W"; mkdir -p "$W"
  NAME="$APP_NAME"
  cp -R "$APP" "$W/${NAME}.app"
  cp "rwts/${flavour}.custom.txt" "$W/${NAME}.app/Contents/Resources/custom.txt"
  if [ "$flavour" = technician ]; then
    # Its own name and bundle identifier, so it can sit beside the customer app
    # and macOS keeps its permissions separate. The code reads the identifier
    # from the bundle at run time.
    NAME="${APP_NAME} Technician"
    mv "$W/${APP_NAME}.app" "$W/${NAME}.app"
    mv "$W/${NAME}.app/Contents/MacOS/${APP_NAME}" "$W/${NAME}.app/Contents/MacOS/${NAME}"
    PLIST="$W/${NAME}.app/Contents/Info.plist"
    plutil -replace CFBundleExecutable -string "$NAME" "$PLIST"
    plutil -replace CFBundleName -string "$NAME" "$PLIST"
    plutil -replace CFBundleDisplayName -string "$NAME" "$PLIST"
    plutil -replace CFBundleIdentifier -string "au.com.rwts.quicksupport.technician" "$PLIST"
  fi
  ditto -c -k --keepParent "$W/${NAME}.app" "$W/app.zip"
  sign macos-app "$W/app.zip" --notarize
  rm -rf "$W/${NAME}.app"; ditto -x -k "$W/app.zip" "$W/"
  if [ "$flavour" = technician ]; then OUT="SignOutput/RWTS-QuickSupport-Tech-${VERSION}-${ARCH}.dmg"; else OUT="SignOutput/RWTS-QuickSupport-${VERSION}-${ARCH}.dmg"; fi
  rm -f "$OUT"
  # The headless runner VM has no Finder session, so the window-layout AppleScript times out there.
  create-dmg ${GITHUB_ACTIONS:+--skip-jenkins} --icon "${NAME}.app" 200 190 --hide-extension "${NAME}.app" --window-size 800 400 --app-drop-link 600 185 "$OUT" "$W/${NAME}.app"
  sign macos-dmg "$OUT" --notarize
  xcrun stapler validate "$OUT"
done
ls -la SignOutput/*.dmg

if [ -z "${GITHUB_ACTIONS:-}" ]; then
  echo "Upload with: GH_HOST=github.realworld.net.au gh release upload rwts/${VERSION} SignOutput/*.dmg --clobber -R realworldtech/rustdesk"
fi
