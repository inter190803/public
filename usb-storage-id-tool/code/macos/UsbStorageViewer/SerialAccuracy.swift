//
//  SerialAccuracy.swift
//  設計書 第9章 (精度設計) の macOS 実装。
//  - 第1層 (USB 記述子) と第2層 (ストレージ) のシリアルを混同しない
//  - ダミー・低エントロピー値の検知 (第9.3節)
//  - 端末内 重複シリアルの検知 (第9.3節)。同一 usb_device_key 配下 (マルチ LUN) は対象外
//  - ブリッジケース疑い (第9.4節)
//  - 信頼度ランク付け (第9.6節)
//  ※ macOS では OS 生成 ID は存在しない (iSerialNumber が無ければプロパティ自体が無い) ため、
//    欠落は Missing として直接検知する (第9.2節)。
//

import Foundation

enum SerialAccuracy {

    /// 既知ダミー文字列 (第9.3節)
    private static let dummyWords: Set<String> = [
        "NONE", "NULL", "N/A", "NA", "UNKNOWN", "SERIAL", "0", "DEFAULT", "TO BE FILLED BY O.E.M.",
    ]
    private static let dummyExact: Set<String> = [
        "0123456789", "1234567890", "0123456789ABCDEF", "12345678", "123456789", "ABCDEFGH", "000000000000",
    ]
    /// 主要ブリッジベンダーの VID (第9.4節)
    private static let bridgeVendorIds: Set<String> = ["152D", "174C", "0BDA", "2109", "067B", "1F75"]

    struct Assessment {
        var status: SerialStatus
        var warnings: [String]
        var mismatch: Bool
        var bridge: Bool
        var cardReader: Bool
    }

    /// 比較用の正規化 (前後空白除去・大文字化・末尾 "&0" の除去。第9.1節)
    static func normalizeForCompare(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespaces).uppercased()
        if t.hasSuffix("&0") { t = String(t.dropLast(2)) }
        return t
    }

    static func isDummyOrWeak(_ serial: String) -> Bool {
        let t = serial.trimmingCharacters(in: .whitespaces)
        if t.count < 4 { return true }
        if dummyWords.contains(t.uppercased()) { return true }
        if dummyExact.contains(t.uppercased()) { return true }
        // 同一文字の連続 (0000..., FFFF...)
        if let first = t.first, t.allSatisfy({ $0 == first }) { return true }
        return false
    }

    /// 1デバイス分の初期評価 (重複検知は evaluateAll で後付け)
    static func assess(deviceSerial: String, storageSerial: String, vendorId: String,
                       productName: String, usbProductName: String, hasUsbNode: Bool) -> Assessment {
        var warnings: [String] = []
        var status: SerialStatus = .valid

        if !hasUsbNode {
            status = .notApplicable
        } else if deviceSerial.trimmingCharacters(in: .whitespaces).isEmpty {
            status = .missing
        } else if isDummyOrWeak(deviceSerial) {
            status = .dummyOrWeak
            warnings.append("W_WEAK_OR_DUMMY_SERIAL")
        }

        // 第9.1節: 第1層 vs 第2層の不一致
        var mismatch = false
        if status == .valid && !deviceSerial.isEmpty && !storageSerial.isEmpty {
            if normalizeForCompare(deviceSerial) != normalizeForCompare(storageSerial) {
                mismatch = true
                warnings.append("W_SERIAL_MISMATCH")
            }
        }

        // 第9.4節: ブリッジ疑い
        var bridge = false
        if hasUsbNode && status == .valid {
            if mismatch {
                bridge = true
            } else if bridgeVendorIds.contains(vendorId.uppercased()) {
                let a = usbProductName.trimmingCharacters(in: .whitespaces).uppercased()
                let b = productName.trimmingCharacters(in: .whitespaces).uppercased()
                if !a.isEmpty && !b.isEmpty
                    && !a.contains(String(b.prefix(6))) && !b.contains(String(a.prefix(6))) {
                    bridge = true
                }
            }
        }
        if bridge { warnings.append("W_BRIDGE_SUSPECTED") }

        // カードリーダー疑い (第9.6節 Medium 条件)
        var cardReader = false
        let nameCheck = (productName + " " + usbProductName).lowercased()
        if nameCheck.contains("card reader") || nameCheck.contains("cardreader") || nameCheck.contains("sd/mmc") {
            cardReader = true
            warnings.append("W_CARD_READER_SUSPECTED")
        }

        return Assessment(status: status, warnings: warnings, mismatch: mismatch,
                          bridge: bridge, cardReader: cardReader)
    }

    /// 信頼度ランク (第9.6節)
    static func confidence(status: SerialStatus, mismatch: Bool, bridge: Bool, cardReader: Bool,
                           category: TargetCategory, hasUsbNode: Bool) -> SerialConfidence {
        if !hasUsbNode || category == .internalStorage || category == .virtualStorage { return .none }
        switch status {
        case .valid:
            return (mismatch || bridge || cardReader) ? .medium : .high
        default:
            return .low
        }
    }

    /// 重複検知 (第9.3節): 異なる usb_device_key 間で同一 VID+PID+Serial を報告するデバイスへ警告を付与する
    static func applyDuplicateDetection(_ devices: inout [PhysicalDevice]) {
        var groups: [String: [Int]] = [:]
        for (idx, d) in devices.enumerated() {
            guard d.serialStatus == .valid, !d.deviceSerial.isEmpty else { continue }
            let key = "\(d.vendorId)|\(d.productId)|\(d.deviceSerial.uppercased())"
            groups[key, default: []].append(idx)
        }
        for (_, indices) in groups where indices.count > 1 {
            let distinctKeys = Set(indices.map { devices[$0].usbDeviceKey })
            guard distinctKeys.count > 1 else { continue }  // マルチ LUN (同一親) は正常
            for i in indices {
                devices[i].serialStatus = .duplicate
                if !devices[i].warningCodes.contains("W_DUPLICATE_SERIAL") {
                    devices[i].warningCodes.append("W_DUPLICATE_SERIAL")
                }
                devices[i].serialConfidence = .low
            }
        }
    }

    /// 警告コード → 運用ガイド文 (詳細ペイン表示用)
    static let warningGuide: [String: String] = [
        "W_OS_GENERATED_SERIAL": "OS 生成 ID の疑い: 個体識別には使用できません (Windows 側で発生)。",
        "W_DUPLICATE_SERIAL": "重複シリアル: 同一の VID/PID/シリアルを報告する別デバイスが同じ端末に接続されています。同型番製品の固定シリアルの可能性があり、個体識別できません。",
        "W_WEAK_OR_DUMMY_SERIAL": "ダミー/低エントロピーなシリアル: 全個体共通の固定文字列が書き込まれている可能性があります。個体識別には使用できません。",
        "W_SERIAL_MISMATCH": "シリアル不一致: USB 記述子シリアル (第1層) とストレージシリアル (第2層) が異なります。許可リスト照合に使うのは第1層です。",
        "W_BRIDGE_SUSPECTED": "ブリッジ経由の疑い: この VID/PID/シリアルは外付けケース (USB-SATA/NVMe ブリッジ) 側の値である可能性があります。ケース内のディスクを入れ替えても同一デバイスとして許可される点に留意してください。",
        "W_CARD_READER_SUSPECTED": "カードリーダーの疑い: 表示されている VID/PID/シリアルはリーダー本体のもので、挿入されたカード自体の固有識別子ではありません。",
        "W_VOLUME_TIMEOUT": "ボリューム応答タイムアウト: 容量取得が制限時間内に応答しませんでした。物理層の識別情報は表示されています。再検出をお試しください。",
        "W_SERIAL_SANITIZED_IN_CSV": "CSV 出力時にシリアル先頭の数式トリガー文字を無害化しました (元値は画面表示を参照)。",
    ]
}
