//
// IOKitScanner.swift
// 設計書 第8.2節 (取得経路の詳細手順 5ステップ) の実装。
// 主経路: IOKit (IOUSBHostDevice 列挙 + IOMedia 親チェーン遡上) + DiskArbitration 結合。
// system_profiler / diskutil は主経路に使わない (第8.2節: 検証・フォールバック専用)。
//
// 実機未検証。APFS の複雑な構成での親辿りは要実機確認 V-06。
//

import Foundation
import IOKit
import DiskArbitration

enum IOKitScanner {

// MARK: - IOKit プロパティ取得ヘルパー

private static func cfProperty(_ entry: io_registry_entry_t, _ key: String) -> Any? {
guard let raw = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0) else {
return nil
}
return raw.takeRetainedValue()
}

private static func stringProp(_ entry: io_registry_entry_t, _ key: String) -> String? {
return cfProperty(entry, key) as? String
}

private static func numberProp(_ entry: io_registry_entry_t, _ key: String) -> NSNumber? {
return cfProperty(entry, key) as? NSNumber
}

private static func registryID(_ entry: io_registry_entry_t) -> UInt64 {
var id: UInt64 = 0
IORegistryEntryGetRegistryEntryID(entry, &id)
return id
}

private static func hex4(_ value: UInt16) -> String {
return String(format: "%04X", value)
}

private static func hexID(_ value: UInt64) -> String {
return String(format: "0x%016llX", value)
}

// MARK: - USB デバイス情報 (Step 1 の中間表現)

struct USBInfo {
var entryID: UInt64
var vid: String
var pid: String
var revision: String
var serial: String?
var vendorName: String?
var productName: String?
var locationID: UInt32
}

// MARK: - 親チェーン遡上の結果

private struct ParentWalk {
var blockCharacteristics: [String: String] = [:]
var usbEntryID: UInt64? = nil
/// (bsdName, entryID, isAPFSSynthesized, size) — 遭遇順 (近い順)
var wholeAncestors: [(bsd: String, entryID: UInt64, isAPFS: Bool, size: UInt64)] = []
var hasUAS: Bool = false
}

private static func walkParents(of entry: io_registry_entry_t) -> ParentWalk {
var walk = ParentWalk()
var iterator: io_iterator_t = 0
let kr = IORegistryEntryCreateIterator(
entry, kIOServicePlane,
IOOptionBits(kIORegistryIterateParents | kIORegistryIterateRecursively),
&iterator)
guard kr == KERN_SUCCESS else { return walk}
defer { IOObjectRelease(iterator)}

while true {
let obj = IOIteratorNext(iterator)
if obj == 0 { break}
defer { IOObjectRelease(obj)}

if IOObjectConformsTo(obj, "IOUSBHostDevice")!= 0 {
if walk.usbEntryID == nil {
walk.usbEntryID = registryID(obj) // 最も近い USB ノードで確定 (第12章 #11: ハブを誤認しない)
}
continue
}
if IOObjectConformsTo(obj, "IOBlockStorageDevice")!= 0 {
if walk.blockCharacteristics.isEmpty,
let chars = cfProperty(obj, "Device Characteristics") as? NSDictionary {
var dict: [String: String] = [:]
for key in ["Vendor Name", "Product Name", "Serial Number"] {
if let v = chars[key] as? String { dict[key] = v}
}
walk.blockCharacteristics = dict
}
continue
}
if IOObjectConformsTo(obj, "IOUSBMassStorageUASDriver")!= 0 {
walk.hasUAS = true
continue
}
if IOObjectConformsTo(obj, "IOMedia")!= 0 {
let whole = numberProp(obj, "Whole")?.boolValue?? false
if whole, let bsd = stringProp(obj, "BSD Name") {
let content = stringProp(obj, "Content")?? ""
let size = numberProp(obj, "Size")?.uint64Value?? 0
walk.wholeAncestors.append(
(bsd: bsd, entryID: registryID(obj), isAPFS: content == "Apple_APFS", size: size))
}
continue
}
}
return walk
}

// MARK: - DiskArbitration 記述の取得ヘルパー

private static func daDescription(session: DASession, bsdName: String) -> NSDictionary? {
guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsdName) else { return nil}
guard let desc = DADiskCopyDescription(disk) else { return nil}
return desc as NSDictionary
}

private static func daString(_ desc: NSDictionary?, _ key: CFString) -> String? {
guard let desc = desc else { return nil}
if let v = desc[key as String] as? String { return v}
if let url = desc[key as String] as? URL { return url.path}
return nil
}

private static func daBool(_ desc: NSDictionary?, _ key: CFString) -> Bool? {
guard let desc = desc else { return nil}
return (desc[key as String] as? NSNumber)?.boolValue
}

private static func daNumber(_ desc: NSDictionary?, _ key: CFString) -> UInt64? {
guard let desc = desc else { return nil}
return (desc[key as String] as? NSNumber)?.uint64Value
}

// MARK: - 容量取得 (Step 4: 個別 2秒タイムアウト、第10.2節)

private struct CapacityResult {
var total: UInt64?
var free: UInt64?
var timedOut: Bool
var denied: Bool
}

private static func fetchCapacity(mountPath: String) -> CapacityResult {
// statfs / NSURL 参照は応答しない媒体で長時間ブロックし得るため、
// バックグラウンドで実行しセマフォで 2秒だけ待つ (部分結果表示のため本体は止めない)。
var result = CapacityResult(total: nil, free: nil, timedOut: false, denied: false)
let semaphore = DispatchSemaphore(value: 0)
DispatchQueue.global(qos:.utility).async {
let url = URL(fileURLWithPath: mountPath)
do {
let values = try url.resourceValues(forKeys: [.volumeTotalCapacityKey,.volumeAvailableCapacityKey])
if let t = values.volumeTotalCapacity { result.total = UInt64(t)}
if let f = values.volumeAvailableCapacity { result.free = UInt64(f)}
} catch {
result.denied = true // TCC 拒否等 (設計 第8.4節: 容量列のみフォールバック)
}
semaphore.signal()
}
if semaphore.wait(timeout:.now() + 2.0) ==.timedOut {
result.timedOut = true
}
return result
}

// MARK: - メインスキャン

static func scan(includeAllDevices: Bool) -> ScanOutcome {
var diagnostics: [String] = []
func diag(_ msg: String) {
diagnostics.append("[\(DateFormatter.localizedString(from: Date(), dateStyle:.none, timeStyle:.medium))] \(msg)")
}

guard let daSession = DASessionCreate(kCFAllocatorDefault) else {
return ScanOutcome(devices: [], diagnostics: ["DiskArbitration セッションを作成できませんでした"], completedAt: Date())
}

// ---- Step 1: IOUSBHostDevice 列挙 ---------------------------------
var usbMap: [UInt64: USBInfo] = [:]
var usbIterator: io_iterator_t = 0
if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &usbIterator) == KERN_SUCCESS {
while true {
let obj = IOIteratorNext(usbIterator)
if obj == 0 { break}
let info = USBInfo(
entryID: registryID(obj),
vid: hex4(numberProp(obj, "idVendor")?.uint16Value?? 0),
pid: hex4(numberProp(obj, "idProduct")?.uint16Value?? 0),
revision: hex4(numberProp(obj, "bcdDevice")?.uint16Value?? 0),
serial: stringProp(obj, "USB Serial Number"),
vendorName: stringProp(obj, "USB Vendor Name"),
productName: stringProp(obj, "USB Product Name"),
locationID: numberProp(obj, "locationID")?.uint32Value?? 0)
usbMap[info.entryID] = info
IOObjectRelease(obj)
}
IOObjectRelease(usbIterator)
} else {
diag("IOUSBHostDevice の列挙に失敗しました")
}

// ---- Step 2: IOMedia 列挙 + 親チェーン解決 ---------------------------
struct WholeBuilder {
var bsd: String
var entryID: UInt64
var size: UInt64
var walk: ParentWalk
var volumeBSDs: [String] = []
var volumeSizes: [String: UInt64] = [:]
var volumeWalks: [String: ParentWalk] = [:]
}
var wholes: [String: WholeBuilder] = [:] // 物理 Whole BSD 名 → 構築中データ
var usbWithStorage: Set<UInt64> = []

var mediaIterator: io_iterator_t = 0
if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMedia"), &mediaIterator) == KERN_SUCCESS {
while true {
let obj = IOIteratorNext(mediaIterator)
if obj == 0 { break}
defer { IOObjectRelease(obj)}
guard let bsd = stringProp(obj, "BSD Name") else { continue}
let isWhole = numberProp(obj, "Whole")?.boolValue?? false
let size = numberProp(obj, "Size")?.uint64Value?? 0
let content = stringProp(obj, "Content")?? ""
let walk = walkParents(of: obj)
if let usbID = walk.usbEntryID { usbWithStorage.insert(usbID)}

if isWhole {
if content == "Apple_APFS" {
// APFS 合成ディスク自体は物理媒体として扱わない (ボリューム側の親辿りで物理へ結合する)
continue
}
if wholes[bsd] == nil {
wholes[bsd] = WholeBuilder(bsd: bsd, entryID: registryID(obj), size: size, walk: walk)
}
} else {
// 物理 Whole の決定: APFS 合成でない最初の Whole 祖先 (無ければ最初の Whole 祖先)
let physical = walk.wholeAncestors.first(where: {!$0.isAPFS})?? walk.wholeAncestors.first
guard let phys = physical else { continue}
if wholes[phys.bsd] == nil {
wholes[phys.bsd] = WholeBuilder(
bsd: phys.bsd, entryID: phys.entryID, size: phys.size,
walk: ParentWalk(blockCharacteristics: walk.blockCharacteristics,
usbEntryID: walk.usbEntryID, wholeAncestors: [], hasUAS: walk.hasUAS))
}
if!wholes[phys.bsd]!.volumeBSDs.contains(bsd) {
wholes[phys.bsd]!.volumeBSDs.append(bsd)
wholes[phys.bsd]!.volumeSizes[bsd] = size
wholes[phys.bsd]!.volumeWalks[bsd] = walk
}
}
}
IOObjectRelease(mediaIterator)
} else {
diag("IOMedia の列挙に失敗しました")
}

// ---- Step 3〜5: DA 結合 + 容量 + 区分判定 + 精度判定 ------------------
var devices: [PhysicalDevice] = []

for bsd in wholes.keys.sorted() {
guard let wb = wholes[bsd] else { continue}
let desc = daDescription(session: daSession, bsdName: bsd)
let protocol_ = daString(desc, kDADiskDescriptionDeviceProtocolKey)?? ""
let isInternalDA = daBool(desc, kDADiskDescriptionDeviceInternalKey)
let mediaSize = daNumber(desc, kDADiskDescriptionMediaSizeKey)?? wb.size

let usb = wb.walk.usbEntryID.flatMap { usbMap[$0]}
let hasUsb = usb!= nil

// ストレージ層情報: 自身の walk → ボリューム walk の順に補完
var blockChars = wb.walk.blockCharacteristics
if blockChars.isEmpty {
for vbsd in wb.volumeBSDs {
if let vw = wb.volumeWalks[vbsd],!vw.blockCharacteristics.isEmpty {
blockChars = vw.blockCharacteristics
break
}
}
}
let storageSerial = (blockChars["Serial Number"]?? "").trimmingCharacters(in:.whitespaces)

// バス種別
var busProtocol: String
if hasUsb {
busProtocol = wb.walk.hasUAS? "USB (UASP)": "USB"
} else if protocol_ == "PCI-Express" && isInternalDA == false {
busProtocol = "Thunderbolt"
} else if protocol_ == "Disk Image" || protocol_ == "Virtual Interface" {
busProtocol = "Virtual"
} else if protocol_.isEmpty {
busProtocol = "Unknown"
} else {
busProtocol = protocol_
}

// 区分判定 (第8.2節 Step 5)
var category: TargetCategory
if protocol_ == "Disk Image" || protocol_ == "Virtual Interface" {
category =.virtualStorage
} else if hasUsb || isInternalDA == false {
category =.externalStorage
} else if isInternalDA == true {
category =.internalStorage
} else {
category =.other
}
let isInternalText: String
switch category {
case.externalStorage: isInternalText = "External"
case.internalStorage: isInternalText = "Internal"
case.virtualStorage: isInternalText = "Virtual"
default: isInternalText = "Unknown"
}

// ベンダー名 / 製品名 (第4.2節の優先順位)
var vendorName = usb?.vendorName?? daString(desc, kDADiskDescriptionDeviceVendorKey)?? blockChars["Vendor Name"]?? ""
var productName = usb?.productName?? daString(desc, kDADiskDescriptionDeviceModelKey)?? blockChars["Product Name"]?? ""
vendorName = vendorName.trimmingCharacters(in:.whitespaces)
productName = productName.trimmingCharacters(in:.whitespaces)

// ボリューム構築 (Step 3/4)
var volumes: [LogicalVolume] = []
var volumeTimeout = false
for vbsd in wb.volumeBSDs.sorted() {
let vdesc = daDescription(session: daSession, bsdName: vbsd)
let mountPath = daString(vdesc, kDADiskDescriptionVolumePathKey)?? ""
let vName = daString(vdesc, kDADiskDescriptionVolumeNameKey)?? ""
let vKind = daString(vdesc, kDADiskDescriptionVolumeKindKey)?? ""
let vUUID = daString(vdesc, kDADiskDescriptionVolumeUUIDKey)?? ""
var state: MountState = mountPath.isEmpty?.unmounted:.mounted
var total: UInt64? = nil
var free: UInt64? = nil
var denied = false
if!mountPath.isEmpty {
let cap = fetchCapacity(mountPath: mountPath)
total = cap.total
free = cap.free
denied = cap.denied
if cap.timedOut {
state =.timeout
volumeTimeout = true
}
}
volumes.append(LogicalVolume(
volumeKey: vbsd + (vUUID.isEmpty? "": "|" + vUUID),
mountState: state,
mountPoint: mountPath,
volumeLabel: vName,
fileSystem: vKind,
volumeTotalBytes: total,
volumeFreeBytes: free,
volumeUUID: vUUID,
volumeBSDName: vbsd,
capacityDenied: denied))
}

// ゼロボリューム時の状態 (物理起点 LEFT JOIN: 必ず表示する)
var noVolumeState: MountState? = nil
if volumes.isEmpty {
noVolumeState = (mediaSize == 0)?.noMedia:.unformattedOrRaw
}

// 精度判定 (第9章)
let deviceSerial = (usb?.serial?? "").trimmingCharacters(in:.whitespaces)
let assessment = SerialAccuracy.assess(
deviceSerial: deviceSerial, storageSerial: storageSerial,
vendorId: usb?.vid?? "", productName: productName,
usbProductName: usb?.productName?? "", hasUsbNode: hasUsb)
var warnings = assessment.warnings
if volumeTimeout { warnings.append("W_VOLUME_TIMEOUT")}
let confidence = SerialAccuracy.confidence(
status: assessment.status, mismatch: assessment.mismatch,
bridge: assessment.bridge, cardReader: assessment.cardReader,
category: category, hasUsbNode: hasUsb)

// ボリューム行の mount_state をデバイス側の代表値として先頭行に使うため、
// ボリュームが無い場合はプレースホルダ行を1件作る (CSV の「必ず1行」規約と GUI の状態表示用)
var finalVolumes = volumes
if finalVolumes.isEmpty, let st = noVolumeState {
finalVolumes = [LogicalVolume(
volumeKey: bsd + "|none", mountState: st, mountPoint: "", volumeLabel: "",
fileSystem: "", volumeTotalBytes: nil, volumeFreeBytes: nil,
volumeUUID: "", volumeBSDName: "", capacityDenied: false)]
}

devices.append(PhysicalDevice(
storageUnitKey: hexID(wb.entryID),
usbDeviceKey: usb.map { hexID($0.entryID)}?? "",
vendorId: usb?.vid?? "",
productId: usb?.pid?? "",
deviceSerial: deviceSerial,
usbRevision: usb?.revision?? "",
vendorName: vendorName,
productName: productName,
busProtocol: busProtocol,
isInternal: isInternalText,
targetCategory: category,
usbInstanceId: usb.map { "entryID=\(hexID($0.entryID));loc=\(String(format: "0x%08X", $0.locationID))"}?? "",
diskInstanceId: hexID(wb.entryID),
physicalDevicePath: "/dev/" + bsd,
storageSerial: storageSerial,
physicalSizeBytes: mediaSize,
serialStatus: assessment.status,
serialConfidence: confidence,
warningCodes: warnings,
volumes: finalVolumes,
hasUsbNode: hasUsb))
}

// ---- 全デバイス表示: ストレージに紐づかない USB デバイス (第8.2節 Step 5) ----
if includeAllDevices {
for (entryID, info) in usbMap where!usbWithStorage.contains(entryID) {
let serial = (info.serial?? "").trimmingCharacters(in:.whitespaces)
let assessment = SerialAccuracy.assess(
deviceSerial: serial, storageSerial: "", vendorId: info.vid,
productName: info.productName?? "", usbProductName: info.productName?? "",
hasUsbNode: true)
let confidence = SerialAccuracy.confidence(
status: assessment.status, mismatch: assessment.mismatch,
bridge: assessment.bridge, cardReader: assessment.cardReader,
category:.nonStorageUSB, hasUsbNode: true)
devices.append(PhysicalDevice(
storageUnitKey: hexID(entryID),
usbDeviceKey: hexID(entryID),
vendorId: info.vid,
productId: info.pid,
deviceSerial: serial,
usbRevision: info.revision,
vendorName: info.vendorName?? "",
productName: info.productName?? "",
busProtocol: "USB",
isInternal: "External",
targetCategory:.nonStorageUSB,
usbInstanceId: "entryID=\(hexID(entryID));loc=\(String(format: "0x%08X", info.locationID))",
diskInstanceId: "",
physicalDevicePath: "",
storageSerial: "",
physicalSizeBytes: nil,
serialStatus: assessment.status,
serialConfidence: confidence,
warningCodes: assessment.warnings,
volumes: [LogicalVolume(
volumeKey: hexID(entryID) + "|none", mountState:.notApplicable,
mountPoint: "", volumeLabel: "", fileSystem: "",
volumeTotalBytes: nil, volumeFreeBytes: nil,
volumeUUID: "", volumeBSDName: "", capacityDenied: false)],
hasUsbNode: true))
}
}

// ---- 重複検知 + 信頼度再確定 (第9.3節) ------------------------------
SerialAccuracy.applyDuplicateDetection(&devices)

return ScanOutcome(devices: devices, diagnostics: diagnostics, completedAt: Date())
}
}
