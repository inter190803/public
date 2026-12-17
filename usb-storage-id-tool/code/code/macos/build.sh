#!/bin/bash
# 外部記憶媒体 識別情報表示ツール (macOS 版) のビルドスクリプト
# Xcode プロジェクトを使わず、swiftc で Universal Binary (arm64 + x86_64) を組み立てて.app 化する。
# 前提: Xcode または Command Line Tools (swiftc) がインストールされた macOS 13 以降。
# 開発環境に Mac 実機がないため本スクリプト自体も実機未検証。要実機確認 V-01〜V-10 と合わせて確認すること。
set -euo pipefail
cd "$(dirname "$0")"

SRC_DIR="UsbStorageViewer"
BUILD_DIR="build"
APP_NAME="UsbStorageViewer"
APP_DIR="${BUILD_DIR}/${APP_NAME}.app"

rm -rf "${BUILD_DIR}"
mkdir -p "${APP_DIR}/Contents/MacOS"

# SwiftUI の @main エントリを使うため -parse-as-library を指定する
COMMON_FLAGS=(-O -parse-as-library
-framework AppKit -framework IOKit -framework DiskArbitration -framework SwiftUI
"${SRC_DIR}"/*.swift)

echo "[1/4] arm64 をコンパイル..."
swiftc -target arm64-apple-macos13.0 "${COMMON_FLAGS[@]}" -o "${BUILD_DIR}/${APP_NAME}-arm64"
echo "[2/4] x86_64 をコンパイル..."
swiftc -target x86_64-apple-macos13.0 "${COMMON_FLAGS[@]}" -o "${BUILD_DIR}/${APP_NAME}-x86_64"

echo "[3/4] Universal Binary を作成..."
lipo -create "${BUILD_DIR}/${APP_NAME}-arm64" "${BUILD_DIR}/${APP_NAME}-x86_64" \
-output "${APP_DIR}/Contents/MacOS/${APP_NAME}"
cp "${SRC_DIR}/Info.plist" "${APP_DIR}/Contents/Info.plist"

echo "[4/4] アドホック署名 (開発用)..."
# 組織配布時は Developer ID Application 証明書で署名し、公証 (Notarization) + ステープリングを行うこと (設計書 第8.4節)。
codesign --force --sign - "${APP_DIR}"

echo "完了: ${APP_DIR}"
echo "配布前に設計書 第13章の要実機確認 (特に V-01 TCC / V-06 APFS 親辿り) を実施してください。"
