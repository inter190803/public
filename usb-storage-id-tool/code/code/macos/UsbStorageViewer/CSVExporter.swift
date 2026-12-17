//
//  CSVExporter.swift
//  設計書 第11章 (CSV 仕様) の macOS 実装。Windows 版と完全同一の 32列スキーマ。
//  - 1論理ボリューム = 1行。ボリュームを持たない媒体も必ず1行 (第11.1節)
//  - UTF-8 with BOM + CRLF + RFC 4180 クォート (第11.2節)
//  - VID/PID は 0x 接頭辞、シリアル参照列 SN: を併設 (第11.3節)
//  - 制御文字サニタイズ + 数式トリガー無害化 (第11.4節)
//

import Foundation

enum CSVExporter {

    static let headers: [String] = [
        "scan_timestamp", "hostname", "os_platform", "os_version", "view_mode",
        "target_category", "storage_unit_key", "usb_device_key", "vendor_id", "product_id",
        "vid_pid", "device_serial", "device_serial_excel_safe", "serial_status", "serial_confidence",
        "warning_codes", "vendor_name", "product_name", "usb_revision", "bus_protocol",
        "storage_serial", "physical_device_path", "usb_instance_id", "disk_instance_id",
        "mount_state", "mount_point", "volume_label", "file_system",
        "volume_total_bytes", "volume_free_bytes", "physical_size_bytes", "volume_serial_or_uuid",
    ]

    /// 第11.4節: 制御文字を除去し、先頭の数式トリガー文字 (= + - @ タブ) を無害化する
    /// - Returns: (整形後の文字列, 無害化が発動したか)
    static func sanitize(_ value: String) -> (text: String, triggerSanitized: Bool) {
        if value.isEmpty { return ("", false) }
        // NUL・CR・LF・タブ等の制御文字は半角スペースへ置換し、行構造の破壊を防ぐ
        var cleaned = ""
        for scalar in value.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                cleaned.append(" ")
            } else {
                cleaned.unicodeScalars.append(scalar)
            }
        }
        let lead = cleaned.drop(while: { $0 == " " })
        if let first = lead.first, ["=", "+", "-", "@"].contains(first) {
            return ("'" + cleaned, true)
        }
        return (cleaned, false)
    }

    private static func csvLine(_ fields: [String]) -> String {
        let cells = fields.map { f -> String in
            "\"" + f.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return cells.joined(separator: ",")
    }

    private static func numCell(_ v: UInt64?) -> String {
        guard let v = v else { return "" }
        return String(v)
    }

    /// CSV データ (UTF-8 BOM 付き) を生成する
    static func makeCSV(devices: [PhysicalDevice], viewMode: String,
                        timestamp: String, osVersion: String, hostname: String) -> Data {
        var lines: [String] = [csvLine(headers)]

        for d in devices {
            let vidPid = (d.vendorId.isEmpty || d.productId.isEmpty)
                ? "" : "VID_\(d.vendorId)&PID_\(d.productId)"
            let vidOut = d.vendorId.isEmpty ? "" : "0x" + d.vendorId
            let pidOut = d.productId.isEmpty ? "" : "0x" + d.productId
            let revOut = d.usbRevision.isEmpty ? "" : "0x" + d.usbRevision

            // シリアルは照合正値のため改変しない。無害化が発動した場合のみ警告コードで監査可能にする
            let serialCell = sanitize(d.deviceSerial)
            var rowWarnings = d.warningCodes
            if serialCell.triggerSanitized && !rowWarnings.contains("W_SERIAL_SANITIZED_IN_CSV") {
                rowWarnings.append("W_SERIAL_SANITIZED_IN_CSV")
            }
            let excelSafe = d.deviceSerial.isEmpty ? "" : "SN:" + d.deviceSerial

            // 実ボリュームが無い媒体はプレースホルダ行 (Scanner が mount_state 付きで用意) をそのまま使う
            let vols = d.volumes.isEmpty
                ? [LogicalVolume(volumeKey: "", mountState: .notApplicable, mountPoint: "",
                                 volumeLabel: "", fileSystem: "", volumeTotalBytes: nil,
                                 volumeFreeBytes: nil, volumeUUID: "", volumeBSDName: "",
                                 capacityDenied: false)]
                : d.volumes

            for v in vols {
                let fields: [String] = [
                    timestamp,
                    sanitize(hostname).text,
                    "macOS",
                    sanitize(osVersion).text,
                    viewMode,
                    d.targetCategory.rawValue,
                    sanitize(d.storageUnitKey).text,
                    sanitize(d.usbDeviceKey).text,
                    vidOut,
                    pidOut,
                    vidPid,
                    serialCell.text,
                    sanitize(excelSafe).text,
                    d.serialStatus.rawValue,
                    d.serialConfidence.rawValue,
                    rowWarnings.joined(separator: ";"),
                    sanitize(d.vendorName).text,
                    sanitize(d.productName).text,
                    revOut,
                    d.busProtocol,
                    sanitize(d.storageSerial).text,
                    sanitize(d.physicalDevicePath).text,
                    sanitize(d.usbInstanceId).text,
                    sanitize(d.diskInstanceId).text,
                    v.mountState.rawValue,
                    sanitize(v.mountPoint).text,
                    sanitize(v.volumeLabel).text,
                    sanitize(v.fileSystem).text,
                    numCell(v.volumeTotalBytes),
                    numCell(v.volumeFreeBytes),
                    numCell(d.physicalSizeBytes),
                    sanitize(v.volumeUUID).text,
                ]
                lines.append(csvLine(fields))
            }
        }

        let text = lines.joined(separator: "\r\n") + "\r\n"
        var data = Data([0xEF, 0xBB, 0xBF])  // UTF-8 BOM
        data.append(text.data(using: .utf8) ?? Data())
        return data
    }

    /// 既定ファイル名 (設計 F-08): external-storage_<hostname>_YYYYMMDD-HHMMSS.csv
    static func defaultFileName(hostname: String) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return "external-storage_\(hostname)_\(f.string(from: Date())).csv"
    }

    /// ISO 8601 (ローカル + タイムゾーン) のスキャンタイムスタンプ
    static func isoTimestamp() -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: Date())
    }

    static func osVersionText() -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    static func hostName() -> String {
        return ProcessInfo.processInfo.hostName
    }
}
