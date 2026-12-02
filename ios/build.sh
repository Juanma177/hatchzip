#!/bin/sh
# Builds an unsigned HatchZip.ipa on a Mac with Xcode, Rust and XcodeGen.
# Sideloadly or AltStore signs it with your Apple ID when installing.
set -eu
cd "$(dirname "$0")"
ROOT="$(cd .. && pwd)"

export IPHONEOS_DEPLOYMENT_TARGET=16.0
rustup target add aarch64-apple-ios

# RAR needs UnRAR's C++ source to build for iOS; without it the app still
# extracts ZIP, 7z and tar, and refuses RAR archives.
if (cd "$ROOT" && cargo build --release -p hatchzip-ios --target aarch64-apple-ios --features rar); then
    echo "Built with RAR support"
else
    echo "warning: the RAR build failed; building without RAR support" >&2
    (cd "$ROOT" && cargo build --release -p hatchzip-ios --target aarch64-apple-ios)
fi
mkdir -p build/rust
cp "$ROOT/target/aarch64-apple-ios/release/libhatchzip_ios.a" build/rust/

xcodegen generate
xcodebuild \
    -project HatchZip.xcodeproj \
    -scheme HatchZip \
    -configuration Release \
    -sdk iphoneos \
    -destination 'generic/platform=iOS' \
    -derivedDataPath build/dd \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    build

rm -rf build/Payload build/HatchZip.ipa
mkdir -p build/Payload
cp -R build/dd/Build/Products/Release-iphoneos/HatchZip.app build/Payload/
(cd build && zip -qry HatchZip.ipa Payload)
echo "Built $(pwd)/build/HatchZip.ipa"
