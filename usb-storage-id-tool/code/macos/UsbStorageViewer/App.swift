//
// App.swift
// 外部記憶媒体 識別情報表示ツール (macOS 版) のエントリポイント。
// 設計書: https://inter190803.github.io/public/usb-storage-id-tool/
// 対象: macOS 13 (Ventura) 以降、Universal Binary (arm64 + x86_64)。
// App Sandbox は無効 (Developer ID 配布)。理由は設計書 第8.4節を参照。
//
// 本コードは実機 (macOS) 未検証。検証範囲は設計書との突き合わせと
// 構文レベルの静的確認まで。実運用前に設計書 第13章の要実機確認事項 (V-01〜V-10) を確認すること。
//

import SwiftUI

@main
struct UsbStorageViewerApp: App {
var body: some Scene {
WindowGroup {
ContentView()
}
.windowResizability(.contentMinSize)
}
}
