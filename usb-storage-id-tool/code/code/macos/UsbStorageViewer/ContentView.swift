//
// ContentView.swift
// 設計書 第5章 (機能設計) / 第6章 (画面設計) の macOS 実装。
// レイアウト: 上部ツールバー + 中央一覧 (OutlineGroup ツリー) + 下部詳細ペイン + ステータスバー。
// macOS では複数ボリュームをネイティブのツリー階層で表現する (第6.3節)。
//
// 実機未検証。
//

import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - ViewModel

@MainActor
final class ScannerViewModel: ObservableObject {
@Published var devices: [PhysicalDevice] = []
@Published var isScanning = false
@Published var statusText = "起動しました"
@Published var lastUpdatedText = ""
@Published var diagnostics: [String] = []
@Published var includeAllDevices = false
@Published var autoUpdate = true

private var generation = 0
private let observer = DiskArbitrationObserver()
private var started = false

func startIfNeeded() {
guard!started else { return}
started = true
observer.onChange = { [weak self] in
guard let self = self, self.autoUpdate else { return}
self.rescan()
}
observer.start()
rescan()
}

/// 非同期スキャン (第10.1節)。世代番号で古い結果の上書きを防ぐ。
func rescan() {
generation += 1
let gen = generation
let allDevices = includeAllDevices
isScanning = true
statusText = "デバイスを検出しています..."
Task.detached(priority:.userInitiated) {
let outcome = IOKitScanner.scan(includeAllDevices: allDevices)
await MainActor.run {
guard gen == self.generation else { return}
self.devices = outcome.devices
self.diagnostics = outcome.diagnostics
self.isScanning = false
let ext = outcome.devices.filter { $0.targetCategory ==.externalStorage}.count
let vols = outcome.devices.reduce(0) { $0 + $1.volumes.filter {!$0.volumeBSDName.isEmpty}.count}
self.statusText = "検出完了 (外部記憶媒体: \(ext)台 / ボリューム: \(vols)件)"
let f = DateFormatter()
f.dateStyle =.none
f.timeStyle =.medium
self.lastUpdatedText = "最終更新: " + f.string(from: outcome.completedAt)
}
}
}

var warningCount: Int {
devices.filter {!$0.warningCodes.isEmpty}.count
}
}

// MARK: - ツリー行 (OutlineGroup 用)

struct TreeRow: Identifiable {
var id: String
var device: PhysicalDevice
var volume: LogicalVolume?
var isParent: Bool
var branchPrefix: String = ""
var children: [TreeRow]? = nil
}

// MARK: - メインビュー

struct ContentView: View {
@StateObject private var vm = ScannerViewModel()
@State private var searchText = ""
@State private var warnOnly = false
@State private var selectedRowId: String?
@State private var showDiagnostics = false

private var filteredDevices: [PhysicalDevice] {
vm.devices.filter { d in
if!vm.includeAllDevices && d.targetCategory!=.externalStorage { return false}
if warnOnly && d.warningCodes.isEmpty { return false}
if!searchText.isEmpty &&!deviceMatches(d, query: searchText) { return false}
return true
}
}

private func deviceMatches(_ d: PhysicalDevice, query: String) -> Bool {
var hay = [d.vendorId, d.productId, d.deviceSerial, d.vendorName, d.productName,
d.usbInstanceId, d.storageSerial, d.busProtocol].joined(separator: " ")
for v in d.volumes {
hay += " " + [v.mountPoint, v.volumeLabel, v.fileSystem].joined(separator: " ")
}
return hay.localizedCaseInsensitiveContains(query)
}

private var treeRows: [TreeRow] {
filteredDevices.map { d in
let realVolumes = d.volumes.filter {!$0.volumeBSDName.isEmpty}
if realVolumes.count > 1 {
let children = realVolumes.enumerated().map { (i, v) in
TreeRow(id: d.storageUnitKey + "/" + v.volumeKey,
device: d, volume: v, isParent: false,
branchPrefix: i == realVolumes.count - 1? "└─ ": "├─ ")
}
return TreeRow(id: d.storageUnitKey, device: d,
volume: nil, isParent: true, children: children)
}
return TreeRow(id: d.storageUnitKey, device: d,
volume: d.volumes.first, isParent: true)
}
}

private var selectedDevice: PhysicalDevice? {
guard let rid = selectedRowId else { return filteredDevices.first}
return vm.devices.first { d in
rid == d.storageUnitKey || rid.hasPrefix(d.storageUnitKey + "/")
}
}

var body: some View {
VStack(spacing: 0) {
toolbar
Divider()
columnHeader
List(selection: $selectedRowId) {
OutlineGroup(treeRows, children: \.children) { row in
DeviceRowView(row: row)
.listRowBackground(rowBackground(row))
}
}
.listStyle(.inset)
Divider()
detailPane
Divider()
statusBar
}
.frame(minWidth: 1120, minHeight: 640)
.onAppear { vm.startIfNeeded()}
.sheet(isPresented: $showDiagnostics) { diagnosticsSheet}
}

// MARK: ツールバー (第6.1節 / F-01〜F-04, F-07, F-08)

private var toolbar: some View {
HStack(spacing: 12) {
Picker("モード", selection: $vm.includeAllDevices) {
Text("外部記憶媒体のみ").tag(false)
Text("全デバイス表示").tag(true)
}
.pickerStyle(.segmented)
.frame(width: 260)
.onChange(of: vm.includeAllDevices) { _ in vm.rescan()}

HStack {
Image(systemName: "magnifyingglass")
TextField("検索 (ドライブ名 / VID / シリアル / 製品名)", text: $searchText)
.textFieldStyle(.roundedBorder)
.frame(width: 240)
}
Toggle("警告のみ", isOn: $warnOnly)
.toggleStyle(.checkbox)

Button("↻ 再検出") { vm.rescan()}
.keyboardShortcut("r", modifiers: [.command])

Menu("許可リスト情報コピー") {
Button("VID をコピー") { copyValue(selectedDevice?.vendorId, isSerial: false)}
Button("PID をコピー") { copyValue(selectedDevice?.productId, isSerial: false)}
Button("デバイスシリアルをコピー") { copyValue(selectedDevice?.deviceSerial, isSerial: true)}
Button("デバイスインスタンスIDをコピー") { copyValue(selectedDevice?.usbInstanceId, isSerial: false)}
Divider()
Button("申請用セット (VID=... / PID=... / Serial=...)") { copySet(tabSeparated: false)}
Button("申請用セット (タブ区切り)") { copySet(tabSeparated: true)}
}

Button("CSVエクスポート") { exportCSV()}
Button("診断情報") { showDiagnostics = true}

Spacer()
Toggle("自動更新", isOn: $vm.autoUpdate)
.toggleStyle(.checkbox)
}
.padding(.horizontal, 12)
.padding(.vertical, 8)
}

// MARK: 列ヘッダー (第6.2節)

private var columnHeader: some View {
HStack(spacing: 8) {
headerCell("区分", Col.category)
headerCell("マウントポイント", Col.mount)
headerCell("ボリューム名", Col.label)
headerCell("VID", Col.vid)
headerCell("PID", Col.pid)
headerCell("デバイスシリアル", Col.serial)
headerCell("信頼度 / 警告", Col.confidence)
headerCell("ベンダー名", Col.vendor)
headerCell("製品名", Col.product)
headerCell("FS", Col.fs)
headerCell("空き / 総容量", Col.capacity)
headerCell("バス", Col.bus)
}
.font(.caption)
.foregroundColor(.secondary)
.padding(.horizontal, 12)
.padding(.vertical, 4)
.background(Color(nsColor:.controlBackgroundColor))
}

private func headerCell(_ title: String, _ width: CGFloat) -> some View {
Text(title).frame(width: width, alignment:.leading).lineLimit(1)
}

// MARK: 詳細ペイン (F-05)

private var detailPane: some View {
ScrollView {
Text(detailText)
.font(.system(.body, design:.monospaced))
.textSelection(.enabled)
.frame(maxWidth:.infinity, alignment:.leading)
.padding(10)
}
.frame(height: 218)
.background(Color(nsColor:.textBackgroundColor))
}

private var detailText: String {
guard let d = selectedDevice else {
return "表示対象のデバイスがありません。再検出するか、表示モードを切り替えてください。"
}
var lines: [String] = []
lines.append("")
lines.append(" VID: \(d.vendorId.isEmpty? "— (非USB)": d.vendorId) PID: \(d.productId.isEmpty? "— (非USB)": d.productId) デバイスシリアル: \(d.deviceSerial.isEmpty? "(未設定)": d.deviceSerial)")
lines.append(" 信頼度: \(d.serialConfidence.rawValue) シリアル状態: \(d.serialStatus.rawValue) 区分: \(d.targetCategory.displayName)")
lines.append("")
lines.append("")
lines.append(" 1. デバイスシリアル (USB記述子 / 照合正値): \(d.deviceSerial.isEmpty? "(未設定)": d.deviceSerial)")
lines.append(" 2. ストレージシリアル (Disk/SCSI層): \(d.storageSerial.isEmpty? "(未報告)": d.storageSerial)")
let volSerials = d.volumes.filter {!$0.volumeUUID.isEmpty}
.map { "\($0.mountPoint)=\($0.volumeUUID)"}
lines.append(" 3. ボリューム UUID (FS層 / 照合不可): \(volSerials.isEmpty? "(なし)": volSerials.joined(separator: ", "))")
lines.append("")
lines.append("")
lines.append(" バス種別: \(d.busProtocol) | 物理パス: \(d.physicalDevicePath.isEmpty? "—": d.physicalDevicePath)")
lines.append(" 親 USB ID: \(d.usbInstanceId.isEmpty? "—": d.usbInstanceId)")
lines.append(" Disk ID: \(d.diskInstanceId.isEmpty? "—": d.diskInstanceId)")
lines.append(" ベンダー名: \(d.vendorName.isEmpty? "(不明)": d.vendorName) | 製品名: \(d.productName.isEmpty? "(不明)": d.productName) | USB リビジョン: \(d.usbRevision.isEmpty? "—": "0x" + d.usbRevision)")
if!d.warningCodes.isEmpty {
lines.append("")
lines.append("")
for code in d.warningCodes {
lines.append(" ⚠ \(code): \(SerialAccuracy.warningGuide[code]?? "")")
}
}
return lines.joined(separator: "\n")
}

// MARK: ステータスバー (第6.4節: 非ブロッキング表示)

private var statusBar: some View {
HStack(spacing: 16) {
Text(vm.statusText)
Spacer()
if vm.isScanning {
ProgressView().controlSize(.small)
Text("更新中...")
}
Text("警告: \(vm.warningCount)件")
Text(vm.lastUpdatedText)
}
.font(.callout)
.foregroundColor(.secondary)
.padding(.horizontal, 12)
.padding(.vertical, 5)
.background(Color(nsColor:.controlBackgroundColor))
}

// MARK: 診断シート (F-09)

private var diagnosticsSheet: some View {
VStack(alignment:.leading, spacing: 8) {
Text("診断情報").font(.headline)
Text("OS: \(CSVExporter.osVersionText())")
Text("イベント検知: DiskArbitration + IOKit 通知 (デバウンス 400ms)")
Text("TCC: リムーバブルボリュームの容量取得時に許可ダイアログが表示される場合があります (要実機確認 V-01)")
Divider()
ScrollView {
Text(vm.diagnostics.isEmpty? "(取得ログはありません)": vm.diagnostics.joined(separator: "\n"))
.font(.system(.body, design:.monospaced))
.frame(maxWidth:.infinity, alignment:.leading)
.textSelection(.enabled)
}
HStack {
Spacer()
Button("閉じる") { showDiagnostics = false}
.keyboardShortcut(.defaultAction)
}
}
.padding(16)
.frame(width: 640, height: 400)
}

// MARK: - アクション

private func rowBackground(_ row: TreeRow) -> Color {
if!row.isParent { return Color.gray.opacity(0.06)}
switch row.device.serialConfidence {
case.high: return Color.green.opacity(0.10)
case.medium: return Color.yellow.opacity(0.14)
case.low: return Color.red.opacity(0.10)
case.none: return Color.clear
}
}

/// F-07: コピー操作。信頼度 Low / None のシリアルは注意喚起する (コピー自体は阻害しない)
private func copyValue(_ value: String?, isSerial: Bool) {
guard let value = value,!value.isEmpty else { return}
NSPasteboard.general.clearContents()
NSPasteboard.general.setString(value, forType:.string)
if isSerial, let d = selectedDevice, d.serialConfidence ==.low || d.serialConfidence ==.none {
vm.statusText = "注意: 個体識別不可のシリアルをコピーしました (信頼度: \(d.serialConfidence.rawValue))。許可リスト登録には使用しないでください"
} else {
vm.statusText = "クリップボードへコピーしました"
}
}

private func copySet(tabSeparated: Bool) {
guard let d = selectedDevice else { return}
let text = tabSeparated
? "\(d.vendorId)\t\(d.productId)\t\(d.deviceSerial)"
: "VID=\(d.vendorId) / PID=\(d.productId) / Serial=\(d.deviceSerial)"
copyValue(text, isSerial: true)
}

/// F-08: CSV エクスポート (出力範囲の選択ダイアログ付き)
private func exportCSV() {
let alert = NSAlert()
alert.messageText = "CSV エクスポートの出力範囲"
alert.informativeText = "現在の表示モードの全件を出力するか、検索・警告フィルタ適用後の表示分のみを出力するかを選択してください。"
alert.addButton(withTitle: "表示モードの全件")
alert.addButton(withTitle: "フィルタ適用後のみ")
alert.addButton(withTitle: "キャンセル")
let response = alert.runModal()
if response ==.alertThirdButtonReturn { return}

let modeDevices = vm.devices.filter {
vm.includeAllDevices || $0.targetCategory ==.externalStorage
}
let targets = (response ==.alertSecondButtonReturn)
? modeDevices.filter { d in
(!warnOnly ||!d.warningCodes.isEmpty)
&& (searchText.isEmpty || deviceMatches(d, query: searchText))
}
: modeDevices

let panel = NSSavePanel()
panel.nameFieldStringValue = CSVExporter.defaultFileName(hostname: CSVExporter.hostName())
panel.allowedContentTypes = [UTType.commaSeparatedText]
guard panel.runModal() ==.OK, let url = panel.url else { return}
let data = CSVExporter.makeCSV(
devices: targets,
viewMode: vm.includeAllDevices? "AllDevices": "ExternalOnly",
timestamp: CSVExporter.isoTimestamp(),
osVersion: CSVExporter.osVersionText(),
hostname: CSVExporter.hostName())
do {
try data.write(to: url)
vm.statusText = "CSV を出力しました: \(url.path)"
} catch {
vm.statusText = "CSV 出力に失敗しました: \(error.localizedDescription)"
}
}
}

// MARK: - 列幅 (第6.2節)

enum Col {
static let category: CGFloat = 88
static let mount: CGFloat = 138
static let label: CGFloat = 112
static let vid: CGFloat = 46
static let pid: CGFloat = 46
static let serial: CGFloat = 168
static let confidence: CGFloat = 168
static let vendor: CGFloat = 100
static let product: CGFloat = 128
static let fs: CGFloat = 56
static let capacity: CGFloat = 168
static let bus: CGFloat = 84
}

// MARK: - 一覧行

struct DeviceRowView: View {
var row: TreeRow

private var d: PhysicalDevice { row.device}

var body: some View {
HStack(spacing: 8) {
Text(row.isParent? d.targetCategory.displayName: "")
.frame(width: Col.category, alignment:.leading)
Text(mountText)
.font(.system(.body, design:.monospaced))
.frame(width: Col.mount, alignment:.leading)
Text(labelText)
.frame(width: Col.label, alignment:.leading)
Text(row.isParent? (d.vendorId.isEmpty? "—": d.vendorId): "\"")
.font(.system(.body, design:.monospaced))
.frame(width: Col.vid, alignment:.center)
Text(row.isParent? (d.productId.isEmpty? "—": d.productId): "\"")
.font(.system(.body, design:.monospaced))
.frame(width: Col.pid, alignment:.center)
Text(serialText)
.font(.system(.body, design:.monospaced))
.frame(width: Col.serial, alignment:.leading)
Text(row.isParent? confidenceText: "")
.foregroundColor(confidenceColor)
.frame(width: Col.confidence, alignment:.leading)
Text(row.isParent? (d.vendorName.isEmpty? "(不明)": d.vendorName): "")
.frame(width: Col.vendor, alignment:.leading)
Text(row.isParent? (d.productName.isEmpty? "(不明)": d.productName): "")
.frame(width: Col.product, alignment:.leading)
.lineLimit(1)
Text(fsText)
.frame(width: Col.fs, alignment:.center)
Text(capacityText)
.font(.system(.body, design:.monospaced))
.frame(width: Col.capacity, alignment:.trailing)
Text(row.isParent? d.busProtocol: "")
.frame(width: Col.bus, alignment:.center)
}
.font(.system(size: 12))
.lineLimit(1)
}

private var mountText: String {
if let v = row.volume {
if row.isParent {
return mountDisplay(v)
}
return row.branchPrefix + mountDisplay(v)
}
// 親行 (複数ボリューム集約)
let count = d.volumes.filter {!$0.volumeBSDName.isEmpty}.count
return "(\(count)ボリューム)"
}

private func mountDisplay(_ v: LogicalVolume) -> String {
switch v.mountState {
case.mounted: return v.mountPoint
case.unmounted: return "(未マウント)"
case.locked: return "(ロック中)"
case.unformattedOrRaw: return "(未フォーマット/RAW)"
case.noMedia: return "(メディアなし)"
case.timeout: return "(応答なし)"
case.noDriveLetter: return "(レター未割当)"
case.notApplicable: return "—"
}
}

private var labelText: String {
guard let v = row.volume else { return ""}
if v.volumeBSDName.isEmpty &&!row.isParent { return ""}
return v.volumeLabel.isEmpty? "(ラベルなし)": v.volumeLabel
}

private var serialText: String {
if row.isParent {
if d.deviceSerial.isEmpty { return d.hasUsbNode? "(未設定)": "—"}
return d.deviceSerial
}
return "(同一物理デバイス)"
}

private var fsText: String {
guard let v = row.volume else { return ""}
return v.fileSystem
}

private var capacityText: String {
if let v = row.volume, let total = v.volumeTotalBytes, let free = v.volumeFreeBytes, total > 0 {
let pct = Int((Double(free) / Double(total) * 100).rounded())
return "空 \(formatBytes(free)) / \(formatBytes(total)) (\(pct)%)"
}
if row.isParent, let size = d.physicalSizeBytes, size > 0 {
return "総容量 \(formatBytes(size))"
}
if let v = row.volume, v.capacityDenied { return "(アクセス未許可)"}
return ""
}

private var confidenceText: String {
switch d.serialConfidence {
case.high: return "● 高（登録可）"
case.medium: return "▲ 中（要確認）: \(primaryReason)"
case.low: return "■ 低（個体指定不可）: \(primaryReason)"
case.none: return "— （対象外/非USB）"
}
}

private var primaryReason: String {
if d.warningCodes.contains("W_OS_GENERATED_SERIAL") { return "生成ID疑い"}
if d.warningCodes.contains("W_DUPLICATE_SERIAL") { return "重複シリアル"}
if d.warningCodes.contains("W_WEAK_OR_DUMMY_SERIAL") { return "ダミー値疑い"}
if d.serialStatus ==.missing { return "シリアル欠落"}
if d.warningCodes.contains("W_SERIAL_MISMATCH") { return "シリアル不一致"}
if d.warningCodes.contains("W_BRIDGE_SUSPECTED") { return "ブリッジ疑い"}
if d.warningCodes.contains("W_CARD_READER_SUSPECTED") { return "カードリーダー"}
if d.warningCodes.contains("W_VOLUME_TIMEOUT") { return "応答なし"}
return ""
}

private var confidenceColor: Color {
switch d.serialConfidence {
case.high: return.green
case.medium: return.orange
case.low: return.red
case.none: return.secondary
}
}

private func formatBytes(_ bytes: UInt64) -> String {
let gb = Double(bytes) / 1_073_741_824.0
if gb >= 1024 { return String(format: "%.1f TB", gb / 1024)}
if gb >= 1 { return String(format: "%.1f GB", gb)}
let mb = Double(bytes) / 1_048_576.0
return String(format: "%.1f MB", mb)
}
}
