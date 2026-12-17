# 外部記憶媒体 識別情報表示ツール (macOS 版)

設計書「外部記憶媒体 識別情報表示ツール 設計書」第8章に基づく Swift 実装。
設計書: https://inter190803.github.io/public/usb-storage-id-tool/

**本コードは実機 (macOS) 未検証です。** 開発環境に Mac 実機がないため、検証は
設計書との突き合わせ (機能チェックリスト) と構文レベルの静的確認までに留まります。
実運用前に、設計書 第13章の要実機確認事項 (V-01〜V-10) を実機で確認してください。

## 構成

| ファイル | 役割 (設計書との対応) |
|:--- |:--- |
| `UsbStorageViewer/App.swift` | エントリポイント (@main / SwiftUI) |
| `UsbStorageViewer/Models.swift` | 共通データモデル (第4章) |
| `UsbStorageViewer/IOKitScanner.swift` | 取得経路: IOKit 列挙 + IOMedia 親辿り + DiskArbitration 結合 + 容量取得 (第8.2節) |
| `UsbStorageViewer/DiskArbitrationObserver.swift` | 挿抜イベント検知 + 400ms デバウンス (第8.3節 / 第10.3節) |
| `UsbStorageViewer/SerialAccuracy.swift` | シリアル精度判定・信頼度ランク (第9章) |
| `UsbStorageViewer/CSVExporter.swift` | CSV 出力: Win/Mac 共通32列スキーマ (第11章) |
| `UsbStorageViewer/ContentView.swift` | GUI: ツールバー + OutlineGroup 一覧 + 詳細ペイン + ステータスバー (第5・6章) |
| `UsbStorageViewer/Info.plist` | バンドル設定 (`NSRemovableVolumesUsageDescription` を含む。第8.4節) |
| `build.sh` | swiftc による Universal Binary ビルド +.app 組み立て |

## ビルド手順

前提: macOS 13 以降 + Xcode または Command Line Tools (swiftc)。

```sh
cd code/macos
./build.sh
# → build/UsbStorageViewer.app が生成される
```

- 対象は macOS 13 (Ventura) 以降、Universal Binary (arm64 + x86_64)。
- `build.sh` は開発用にアドホック署名 (`codesign --sign -`) までを行う。

## 配布時の注意 (設計書 第8.4節)

- 組織配布時は **Developer ID Application 証明書による署名 + Apple の公証 (Notarization)
+ ステープリング** を実施した `.app` (`.dmg` / `.pkg`) を標準とする。
- **App Sandbox は無効** (Non-Sandboxed) とする。IOKit レジストリ走査・DiskArbitration・
任意マウントポイントの `statfs` は Sandbox 下では強い制限を受けるため。
Hardened Runtime は公証要件のため有効化する。
- TCC (リムーバブルボリューム権限) の発火条件は macOS バージョン依存のため **要実機確認 V-01**。
拒否時も VID / PID / シリアル等は表示され、空き容量のみ「(アクセス未許可)」になる設計。

## 既知の未検証ポイント (抜粋)

- V-01: `URL.resourceValues` / `statfs` での TCC ダイアログ発火条件
- V-05: Thunderbolt / USB4 PCIe トンネリング SSD の DA プロトコル実値
- V-06: 複数ボリューム APFS・FileVault ロック中・複数 Physical Store での IOKit 親辿り
- V-09: イベント検知〜マウント完了の遅延実測 (デバウンス 400ms の妥当性)
- V-10: Mac 版 Excel での CSV 開き確認
