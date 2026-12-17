//
// Models.swift
// 外部記憶媒体 識別情報表示ツール (macOS 版)
//
// 設計書「外部記憶媒体 識別情報表示ツール 設計書」第4章 (共通データモデル) に対応する
// 内部データモデル。物理デバイス (ストレージユニット) 起点 → 論理ボリューム LEFT JOIN (1: 0..N)。
//
// 本コードは実機 (macOS) 未検証。設計書 第13章の要実機確認事項 (V-01〜V-10) を参照。
//

import Foundation

/// 対象区分 (設計 第4.2節 target_category)
enum TargetCategory: String {
case externalStorage = "ExternalStorage"
case nonStorageUSB = "NonStorageUSB"
case internalStorage = "InternalStorage"
case virtualStorage = "VirtualStorage"
case other = "Other"

/// GUI バッジ表示 (設計 第6.2節)
var displayName: String {
switch self {
case.externalStorage: return "外部記憶"
case.nonStorageUSB: return "対象外:非ｽﾄﾚｰｼﾞ"
case.internalStorage: return "対象外:内蔵"
case.virtualStorage: return "対象外:仮想"
case.other: return "対象外"
}
}
}

/// デバイスシリアル状態 (設計 第4.2節 serial_status)
enum SerialStatus: String {
case valid = "Valid"
case missing = "Missing"
case osGeneratedSuspected = "OsGeneratedSuspected" // Windows 専用 (macOS では発生しない)
case dummyOrWeak = "DummyOrWeak"
case duplicate = "Duplicate"
case notApplicable = "NotApplicable"
}

/// 許可リスト適格性・信頼度ランク (設計 第9.6節)
enum SerialConfidence: String {
case high = "High"
case medium = "Medium"
case low = "Low"
case none = "None"
}

/// マウント状態 (設計 第4.2節 mount_state)
enum MountState: String {
case mounted = "Mounted"
case unmounted = "Unmounted"
case noDriveLetter = "NoDriveLetter" // Windows 概念 (macOS では未使用)
case locked = "Locked"
case unformattedOrRaw = "UnformattedOrRaw"
case noMedia = "NoMedia"
case timeout = "Timeout"
case notApplicable = "NotApplicable"
}

/// 論理ボリューム (子エンティティ)
struct LogicalVolume: Identifiable {
var id: String { volumeKey}
var volumeKey: String // VolumeBSDName (+ VolumeUUID)
var mountState: MountState
var mountPoint: String // 例: /Volumes/BACKUP (未マウント時は空)
var volumeLabel: String // ボリューム名
var fileSystem: String // 例: apfs / exfat / msdos / hfs
var volumeTotalBytes: UInt64?
var volumeFreeBytes: UInt64?
var volumeUUID: String // 第3層 (照合不可・保持情報)
var volumeBSDName: String // 例: disk5s1
var capacityDenied: Bool = false // TCC 等で容量取得不可だった場合 (設計 第8.4節フォールバック)
}

/// 物理デバイス (親エンティティ)
struct PhysicalDevice: Identifiable {
var id: String { storageUnitKey}
var storageUnitKey: String // Whole IOMedia の IORegistryEntryID (16進)
var usbDeviceKey: String // 親 IOUSBHostDevice の IORegistryEntryID (16進)
var vendorId: String // 4桁大文字16進 (非USB時は空)
var productId: String
var deviceSerial: String // 第1層: USB 記述子シリアル (照合の正)
var usbRevision: String // bcdDevice (4桁16進)
var vendorName: String
var productName: String
var busProtocol: String // USB / USB (UASP) / Thunderbolt / PCIe / Virtual / Other...
var isInternal: String // External / Internal / Virtual / Unknown
var targetCategory: TargetCategory
var usbInstanceId: String // entryID=...;loc=0x... 形式 (切り分け用)
var diskInstanceId: String // Whole IOMedia の EntryID (16進)
var physicalDevicePath: String // /dev/diskN
var storageSerial: String // 第2層: ストレージシリアル
var physicalSizeBytes: UInt64?
var serialStatus: SerialStatus
var serialConfidence: SerialConfidence
var warningCodes: [String]
var volumes: [LogicalVolume]
var hasUsbNode: Bool
}

/// スキャン結果一式
struct ScanOutcome {
var devices: [PhysicalDevice]
var diagnostics: [String]
var completedAt: Date
}
