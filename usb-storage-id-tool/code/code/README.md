# 実装コード: 外部記憶媒体 識別情報表示ツール

設計書 (https://inter190803.github.io/public/usb-storage-id-tool/) に基づく実装コード一式。

| 版 | 言語 / フレームワーク | ファイル |
| :--- | :--- | :--- |
| Windows | PowerShell 5.1 + WinForms | `windows/UsbStorageIdViewer.ps1` (単一ファイル) |
| macOS | Swift (SwiftUI + IOKit + DiskArbitration) | `macos/UsbStorageViewer/*.swift`、`macos/build.sh`、`macos/README.md` |

## 検証状態について (重要)

**両版とも実機未検証です。** 開発環境に Windows / Mac 実機が存在しないため、実施した検証は
以下の範囲に留まります。「動作確認済み」ではありません。

- 設計書 (全14章) との突き合わせによる機能チェックリスト確認
- Windows 版: PowerShell パーサー (AST) による構文エラーなしの確認
- Mac 版: 構文レベルの静的確認 (括弧対応・構造チェック)

実運用前に、設計書 第13章の **要実機確認事項 V-01〜V-10** を実機で確認してください。
特に影響が大きいのは以下です。

- V-01 (Mac): TCC リムーバブルボリューム権限の発火条件
- V-02 (Win): Storage モジュール / Get-PnpDeviceProperty の標準ユーザー権限差
- V-03 (Win): 企業端末の CLM / AppLocker / WDAC 制約下での起動可否
- V-04 (Win): PowerShell 7 での互換動作
- V-06 (Mac): APFS 複雑構成での IOKit 親辿り
- V-07 (Win): BitLocker ロック中ボリュームの戻り値と Locked 判定

## 使い方

### Windows

```powershell
powershell.exe -STA -ExecutionPolicy RemoteSigned -File .\UsbStorageIdViewer.ps1
```

- Windows 10 / 11 標準搭載の Windows PowerShell 5.1 で動作する設計 (追加導入不要)。
- 管理者権限は不要。社内配布時はコード署名を推奨 (設計書 第7.6節)。

### macOS

`macos/README.md` のビルド手順を参照 (Xcode / CLT の swiftc で Universal Binary を構築)。

## 設計との対応 (要点)

- 識別子の正は USB 記述子シリアル (第1層)。ストレージシリアル (第2層)・ボリューム
  シリアル/UUID (第3層) とは厳密に分離して表示・出力する (設計書 第2章)。
- 列挙は物理デバイス起点 + 論理ボリューム LEFT JOIN。未フォーマット・ロック中・
  レター未割当の媒体も一覧から消えない (第4章)。
- OS 生成 ID (& 含有、Windows)・固定/重複シリアル・ブリッジ疑いを検知し、
  信頼度ランク (High / Medium / Low / None) で表示する (第9章)。
- CSV は両 OS 共通の32列スキーマ、UTF-8 BOM + CRLF、VID/PID への `0x` 接頭辞と
  CSV インジェクション対策を含む (第11章)。
- 本ツールは読み取り専用であり、デバイスの変更・登録・ブロックは行わない (第1.3節)。
