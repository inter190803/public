<#
.SYNOPSIS
外部記憶媒体 識別情報表示ツール (Windows 版)

.DESCRIPTION
設計書「外部記憶媒体 識別情報表示ツール 設計書」(全14章) に基づく Windows 実装。
公開レポート: https://inter190803.github.io/public/usb-storage-id-tool/

接続中の外部記憶媒体 (USB メモリ / 外付け HDD・SSD 等) について、許可リスト照合の正である
VID / PID / デバイスシリアル (USB 記述子 iSerialNumber 由来) を、論理ボリューム
(ドライブレター / ラベル / 容量) と正確に対応づけて一覧・詳細表示し、CSV 出力する。
完全な読み取り専用ツールであり、デバイスの変更・登録・ブロックは一切行わない (設計 第1.3節)。

実装の要点 (設計との対応):
- 取得は物理デバイス起点 + 論理ボリューム LEFT JOIN (第4章 / 第7.2節 5ステップ)
- USB ノード解決は PnP 親チェーン (DEVPKEY_Device_Parent) 遡上 (第7.2節 Step 2)
→ USBSTOR (BOT) でも SCSI\ (UAS/UASP) でも、複合デバイス (MI_xx) でも解決できる
- シリアルは 3層 (USB記述子 / ストレージ / ボリューム) を厳密に分離 (第2章 / 第9章)
- OS 生成 ID (& 含有)・固定/重複シリアル・ブリッジ疑いを検知し信頼度ランクを表示 (第9章)
- 取得はバックグラウンド Runspace で非同期実行し、全体 8秒タイムアウト + 部分結果表示 (第10章)
- 挿抜検知は WM_DEVICECHANGE (Add-Type NativeWindow)、不可環境では低負荷ポーリングへ自動縮退 (第7.4節)
- CSV は Win/Mac 共通 32列スキーマ、UTF-8 BOM + CRLF、0x 接頭辞とインジェクション対策 (第11章)

動作要件:
- Windows 10 / 11、Windows PowerShell 5.1 (標準搭載)。PowerShell 7 での動作は要実機確認 (V-04)
- WinForms のため STA が必須: powershell.exe -STA -File.\UsbStorageIdViewer.ps1
- 管理者権限は不要 (標準ユーザーで動作する設計。Storage モジュールが使えない環境では
WMI 経路のみで縮退動作する。要実機確認 V-02)
- Constrained Language Mode (CLM) 環境では GUI を起動できないため、その旨を表示して終了する (第7.6節)

本コードは実機 (Windows) 未検証である。開発環境に Windows / Mac 実機が存在しないため、
検証は設計書との突き合わせと PowerShell パーサーによる構文確認までに留まる。
実運用前に設計書 第13章の要実機確認事項 (V-01〜V-10、特に V-02 / V-03 / V-04 / V-07) を
実機で確認すること。

.NOTES
Version: 0.1.0 (2026-12-17 初版・実機未検証)
License: 社内利用を想定したサンプル実装。配布時は組織のコード署名方針に従うこと (第7.6節)。
#>
[CmdletBinding()]
param()

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Continue'

# ---------------------------------------------------------------------------
# 起動ガード (設計 第7.1節 / 第7.6節)
# ---------------------------------------------------------------------------
if ($ExecutionContext.SessionState.LanguageMode -eq 'ConstrainedLanguage') {
Write-Host '[エラー] Constrained Language Mode (CLM) のため GUI を起動できません。' -ForegroundColor Red
Write-Host ' 管理者に、署名済みスクリプトとして Full Language Mode での実行許可を依頼してください。'
return
}
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
Write-Host '[警告] WinForms のため STA モードで起動してください: powershell.exe -STA -File.\UsbStorageIdViewer.ps1' -ForegroundColor Yellow
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# ===========================================================================
# スキャン本体 (バックグラウンド Runspace で実行される自己完結スクリプトブロック)
# 設計 第7.2節の 5ステップ + 第7.3節の区分判定 + 第9章の精度判定を実装する。
# 結果は引数の同期コレクションへ逐次追加され、全体タイムアウト時も部分結果が使える。
# ===========================================================================
$script:ScanScriptBlock = {
param(
[System.Collections.ArrayList]$ResultStore, # 同期済み ArrayList (デバイスオブジェクトを追加)
[hashtable]$CancelFlag, # 同期済み hashtable @{ Cancel = $false}
[string]$ViewMode, # 'ExternalOnly' / 'AllDevices'
[System.Collections.ArrayList]$DiagStore # 同期済み ArrayList (診断メッセージ)
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Continue'

function Add-Diag([string]$Message) {
try { [void]$DiagStore.Add(('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $Message))} catch {}
}

# --- 第9.3節: 既知ダミー・低エントロピー値のパターン -------------------
$script:DummySerialPatterns = @(
'^(.)\1+$', # 同一文字の繰り返し (0000..., FFFF...)
'^0+$', '^0123456789$', '^1234567890$', '^0123456789ABCDEF$',
'^12345678$', '^123456789$', '^ABCDEFGH$', '^000000000000$'
)
$script:DummySerialWords = @('NONE', 'NULL', 'N/A', 'NA', 'UNKNOWN', 'SERIAL', '0', 'DEFAULT', 'TO BE FILLED BY O.E.M.')

# --- 補助: 主要ブリッジベンダーの VID (第9.4節) -------------------------
$script:BridgeVendorIds = @('152D', '174C', '0BDA', '2109', '067B', '1F75')

# --- 補助: 汎用ベンダー名の補完用 USB ID 辞書 (第4.2節・補助) -----------
$script:VidVendorDict = @{
'0781' = 'SanDisk'; '090C' = 'Silicon Motion'; '0951' = 'Kingston'; '05DC' = 'Lexar'
'8564' = 'Transcend'; '13FE' = 'Phison'; '152D' = 'JMicron'; '174C' = 'ASMedia'
'0BDA' = 'Realtek'; '1058' = 'Western Digital'; '0BC2' = 'Seagate'; '04E8' = 'Samsung'
'0930' = 'Kioxia (Toshiba)'; '0411' = 'Buffalo'; '04BB' = 'I-O Data'; '054C' = 'Sony'
'03F0' = 'HP'; '1005' = 'Apacer'; '125F' = 'ADATA'; '058F' = 'Alcor Micro'
'14CD' = 'Super Top'; '1E3D' = 'Chipsbank'; '346D' = 'Phison'; '048D' = 'ITE Tech'
}

# -----------------------------------------------------------------------
# 第9章: シリアル精度判定 (1デバイス分)
# -----------------------------------------------------------------------
function Get-SerialAssessment {
param(
[AllowEmptyString()][string]$DeviceSerial,
[AllowEmptyString()][string]$StorageSerial,
[AllowEmptyString()][string]$VendorId,
[AllowEmptyString()][string]$ProductName,
[AllowEmptyString()][string]$UsbProductName,
[bool]$HasUsbNode
)
$warnings = New-Object System.Collections.ArrayList
$status = 'Valid'

if (-not $HasUsbNode) {
$status = 'NotApplicable'
}
elseif ([string]::IsNullOrWhiteSpace($DeviceSerial)) {
$status = 'Missing'
}
else {
# 第9.2節: Windows OS 生成 ID の疑い (& パターン)
if ($DeviceSerial -match '^[0-9A-Fa-f]&[0-9A-Fa-f]+(&[0-9A-Fa-f]+)+$' -or
($DeviceSerial.Length -ge 2 -and $DeviceSerial[1] -eq '&')) {
$status = 'OsGeneratedSuspected'
[void]$warnings.Add('W_OS_GENERATED_SERIAL')
}
else {
# 第9.3節: ダミー・低エントロピー
$trimmed = $DeviceSerial.Trim()
$isDummy = $false
if ($trimmed.Length -lt 4) { $isDummy = $true}
elseif ($script:DummySerialWords -contains $trimmed.ToUpper()) { $isDummy = $true}
else {
foreach ($pat in $script:DummySerialPatterns) {
if ($trimmed -match $pat) { $isDummy = $true; break}
}
}
if ($isDummy) {
$status = 'DummyOrWeak'
[void]$warnings.Add('W_WEAK_OR_DUMMY_SERIAL')
}
}
}

# 第9.1節: 第1層 vs 第2層の正規化比較 (不一致検知)
$mismatch = $false
if ($status -eq 'Valid' -and -not [string]::IsNullOrWhiteSpace($DeviceSerial) -and
-not [string]::IsNullOrWhiteSpace($StorageSerial)) {
$n1 = ($DeviceSerial.Trim().ToUpper() -replace '&0$', '')
$n2 = ($StorageSerial.Trim().ToUpper() -replace '&0$', '')
if ($n1 -ne $n2) {
$mismatch = $true
[void]$warnings.Add('W_SERIAL_MISMATCH')
}
}

# 第9.4節: ブリッジケース疑い
$bridge = $false
if ($HasUsbNode -and $status -eq 'Valid') {
if ($mismatch) { $bridge = $true}
elseif ($VendorId -and ($script:BridgeVendorIds -contains $VendorId.ToUpper())) {
# ブリッジ系 VID かつ USB 製品名とストレージ側モデル名が大きく異なる場合
$a = if ($UsbProductName) { $UsbProductName.Trim().ToUpper()} else { ''}
$b = if ($ProductName) { $ProductName.Trim().ToUpper()} else { ''}
if ($a -and $b -and ($a -notlike "*$($b.Substring(0, [Math]::Min(6, $b.Length)))*") -and
($b -notlike "*$($a.Substring(0, [Math]::Min(6, $a.Length)))*")) { $bridge = $true}
}
}
if ($bridge) { [void]$warnings.Add('W_BRIDGE_SUSPECTED')}

# カードリーダー疑い (第9.6節 Medium 条件)
$cardReader = $false
$nameForCheck = ('{0} {1}' -f $ProductName, $UsbProductName)
if ($nameForCheck -match '(?i)card\s*reader|cardreader|SD/MMC|multi.*reader') { $cardReader = $true}
if ($cardReader) { [void]$warnings.Add('W_CARD_READER_SUSPECTED')}

return @{
Status = $status
Warnings = @($warnings)
Mismatch = $mismatch
Bridge = $bridge
CardReader = $cardReader
}
}

# -----------------------------------------------------------------------
# 第9.6節: 信頼度ランク
# -----------------------------------------------------------------------
function Get-SerialConfidence {
param([hashtable]$Assessment, [string]$TargetCategory, [bool]$HasUsbNode)
if (-not $HasUsbNode -or $TargetCategory -in @('InternalStorage', 'VirtualStorage')) { return 'None'}
switch ($Assessment.Status) {
'Valid' {
if ($Assessment.Mismatch -or $Assessment.Bridge -or $Assessment.CardReader) { return 'Medium'}
return 'High'
}
default { return 'Low'} # OsGeneratedSuspected / DummyOrWeak / Duplicate / Missing
}
}

# -----------------------------------------------------------------------
# Step 2: PnP 親チェーン遡上による USB ノード解決 (第7.2節)
# -----------------------------------------------------------------------
$script:ParentCache = @{}
function Get-PnpParentId([string]$InstanceId) {
if ($script:ParentCache.ContainsKey($InstanceId)) { return $script:ParentCache[$InstanceId]}
$parent = $null
try {
$prop = Get-PnpDeviceProperty -InstanceId $InstanceId -KeyName 'DEVPKEY_Device_Parent' -ErrorAction Stop
if ($prop -and $prop.Data) { $parent = [string]$prop.Data}
}
catch { Add-Diag ("親取得失敗: {0} ({1})" -f $InstanceId, $_.Exception.Message)}
$script:ParentCache[$InstanceId] = $parent
return $parent
}

function Resolve-UsbNode([string]$StartInstanceId) {
# 戻り値: @{ InstanceId; Vid; Pid; Serial} または $null (非 USB)
$current = $StartInstanceId
$visited = @{}
for ($depth = 0; $depth -lt 10; $depth++) {
if (-not $current -or $visited.ContainsKey($current)) { return $null}
$visited[$current] = $true
$parent = Get-PnpParentId $current
if (-not $parent) { return $null}
# 複合デバイスのインターフェース層 (MI_xx) は止めずに遡上を継続 (第3.2節)
if ($parent -match '^USB\\VID_([0-9A-Fa-f]{4})&PID_([0-9A-Fa-f]{4})&MI_[0-9A-Fa-f]{2}(\\|$)') {
$current = $parent
continue
}
if ($parent -match '^USB\\VID_([0-9A-Fa-f]{4})&PID_([0-9A-Fa-f]{4})\\(.+)$') {
return @{
InstanceId = $parent
Vid = $Matches[1].ToUpper()
Pid = $Matches[2].ToUpper()
Serial = $Matches[3]
}
}
if ($parent -match '^USB\\ROOT_HUB' -or $parent -match '^HTREE\\') { return $null}
$current = $parent
}
return $null
}

function Get-UsbNodeProps([string]$UsbInstanceId) {
$props = @{ HardwareIds = @(); BusDesc = ''; Manufacturer = ''; FriendlyName = ''; DeviceDesc = ''}
try {
$all = Get-PnpDeviceProperty -InstanceId $UsbInstanceId -ErrorAction Stop -KeyName @(
'DEVPKEY_Device_HardwareIds', 'DEVPKEY_Device_BusReportedDeviceDesc',
'DEVPKEY_Device_Manufacturer', 'DEVPKEY_Device_FriendlyName', 'DEVPKEY_Device_DeviceDesc')
foreach ($p in $all) {
switch ($p.KeyName) {
'DEVPKEY_Device_HardwareIds' { $props.HardwareIds = @($p.Data)}
'DEVPKEY_Device_BusReportedDeviceDesc' { $props.BusDesc = [string]$p.Data}
'DEVPKEY_Device_Manufacturer' { $props.Manufacturer = [string]$p.Data}
'DEVPKEY_Device_FriendlyName' { $props.FriendlyName = [string]$p.Data}
'DEVPKEY_Device_DeviceDesc' { $props.DeviceDesc = [string]$p.Data}
}
}
}
catch { Add-Diag ("USB ノード付加プロパティ取得失敗: {0} ({1})" -f $UsbInstanceId, $_.Exception.Message)}
return $props
}

# =======================================================================
# Step 1 (補完): Storage モジュールを子 Runspace で試行 (個別 2秒タイムアウト, 第10.2節)
# 失敗・権限不足・タイムアウト時は $null を返し、WMI 経路で縮退継続する (第7.6節)。
# =======================================================================
$storageInfo = $null
try {
$sub = [powershell]::Create()
[void]$sub.AddScript({
$out = @{ Disks = @{}; VolumesByKey = @{}}
try {
foreach ($d in (Get-Disk -ErrorAction Stop)) {
$out.Disks[[int]$d.Number] = @{
BusType = [string]$d.BusType
UniqueId = [string]$d.UniqueId
IsBoot = [bool]$d.IsBoot
IsSystem = [bool]$d.IsSystem
}
}
} catch {}
try {
foreach ($p in (Get-Partition -ErrorAction Stop)) {
foreach ($v in @($p | Get-Volume -ErrorAction SilentlyContinue)) {
$key = '{0}:{1}' -f [int]$p.DiskNumber, [int]$p.PartitionNumber
$out.VolumesByKey[$key] = @{
UniqueId = [string]$v.UniqueId
DriveLetter = [string]$v.DriveLetter
Label = [string]$v.FileSystemLabel
FileSystem = [string]$v.FileSystem
Size = $v.Size
SizeRemaining = $v.SizeRemaining
AccessPaths = @($p.AccessPaths)
}
}
}
} catch {}
return $out
})
$async = $sub.BeginInvoke()
if ($async.AsyncWaitHandle.WaitOne(2000)) {
$res = $sub.EndInvoke($async)
if ($res -and $res.Count -gt 0) { $storageInfo = $res[0]}
}
else {
Add-Diag 'Storage モジュール補完が 2秒でタイムアウトしたため WMI 経路のみで継続'
try { $sub.Stop()} catch {}
}
$sub.Dispose()
}
catch { Add-Diag ("Storage モジュール補完をスキップ: {0}" -f $_.Exception.Message)}

# =======================================================================
# Step 1: 物理ディスク一覧 (対象限定 CIM クエリ。第7.5節: Win32_PnPEntity 全件列挙は禁止)
# =======================================================================
$disks = @()
try {
# ※ Get-CimAssociatedInstance (Step 4) に渡すため、Select-Object で射影せず CimInstance のまま保持する
        $disks = @(Get-CimInstance -ClassName Win32_DiskDrive -ErrorAction Stop)
}
catch { Add-Diag ("Win32_DiskDrive 取得失敗: {0}" -f $_.Exception.Message)}

# 論理ディスクのスナップショット (メモリ内 Join 用)
$logicalById = @{}
try {
foreach ($ld in (Get-CimInstance -ClassName Win32_LogicalDisk -ErrorAction Stop |
Select-Object DeviceID, VolumeName, FileSystem, Size, FreeSpace, VolumeSerialNumber, DriveType)) {
$logicalById[$ld.DeviceID] = $ld
}
}
catch { Add-Diag ("Win32_LogicalDisk 取得失敗: {0}" -f $_.Exception.Message)}

$devices = New-Object System.Collections.ArrayList

foreach ($disk in $disks) {
if ($CancelFlag.Cancel) { Add-Diag '全体タイムアウトによりスキャンを打ち切り (部分結果を表示)'; break}

# --- Step 2: USB ノード解決 ---------------------------------------
$usb = Resolve-UsbNode ([string]$disk.PNPDeviceID)
$hasUsb = ($null -ne $usb)

# --- Step 3: USB ノード付加プロパティ ------------------------------
$usbProps = $null
$usbRevision = ''
if ($hasUsb) {
$usbProps = Get-UsbNodeProps $usb.InstanceId
foreach ($hid in $usbProps.HardwareIds) {
if ($hid -match 'REV_([0-9A-Fa-f]{4})') { $usbRevision = $Matches[1].ToUpper(); break}
}
}

# --- バス種別 ------------------------------------------------------
$busType = ''
if ($storageInfo -and $storageInfo.Disks.ContainsKey([int]$disk.Index)) {
$busType = [string]$storageInfo.Disks[[int]$disk.Index].BusType
}
$busProtocol = 'Unknown'
if ($hasUsb) {
if ([string]$disk.PNPDeviceID -like 'SCSI\*') { $busProtocol = 'USB (UASP)'} else { $busProtocol = 'USB'}
}
elseif ($busType) {
switch ($busType) {
'USB' { $busProtocol = 'USB'}
'SD' { $busProtocol = 'SD'}
'MMC' { $busProtocol = 'SD'}
'1394' { $busProtocol = 'Other'}
'SATA' { $busProtocol = 'SATA'}
'NVMe' { $busProtocol = 'NVMe'}
'FileBackedVirtual' { $busProtocol = 'Virtual'}
'Spaces' { $busProtocol = 'Virtual'}
default { $busProtocol = 'Other'}
}
}
elseif ([string]$disk.InterfaceType -eq 'USB') { $busProtocol = 'USB'}

# --- 第7.3節: 対象区分の判定 ---------------------------------------
$pnpId = [string]$disk.PNPDeviceID
$targetCategory = 'InternalStorage'
if ($pnpId -like 'SWD\*' -or $busType -in @('FileBackedVirtual', 'Spaces')) {
$targetCategory = 'VirtualStorage'
}
elseif ($hasUsb) { $targetCategory = 'ExternalStorage'}
elseif ($busType -in @('USB', 'SD', 'MMC', '1394') -or [string]$disk.InterfaceType -eq 'USB') {
$targetCategory = 'ExternalStorage'
if (-not $hasUsb -and $busProtocol -eq 'Unknown') { $busProtocol = $busType}
}

$isInternal = switch ($targetCategory) {
'ExternalStorage' { 'External'}
'InternalStorage' { 'Internal'}
'VirtualStorage' { 'Virtual'}
default { 'Unknown'}
}

# --- ベンダー名 / 製品名 (第4.2節の優先順位) -------------------------
$vendorName = ''
$productName = ''
if ($usbProps) {
if ($usbProps.Manufacturer -and $usbProps.Manufacturer -notmatch '(?i)standard|generic|標準') { $vendorName = $usbProps.Manufacturer}
}
if (-not $vendorName -and $disk.Manufacturer -and $disk.Manufacturer -notmatch '(?i)standard|generic|標準') {
$vendorName = [string]$disk.Manufacturer
}
if (-not $vendorName -and $hasUsb -and $script:VidVendorDict.ContainsKey($usb.Vid)) {
$vendorName = $script:VidVendorDict[$usb.Vid]
}
if ($disk.Model) { $productName = ([string]$disk.Model).Trim()}
if (-not $productName -and $usbProps -and $usbProps.BusDesc) { $productName = $usbProps.BusDesc}

$deviceSerial = ''
if ($hasUsb) { $deviceSerial = ([string]$usb.Serial).Trim()}
$storageSerial = ''
if ($disk.SerialNumber) { $storageSerial = ([string]$disk.SerialNumber).Trim()}

# --- 精度判定 (第9章) ----------------------------------------------
$assessment = Get-SerialAssessment -DeviceSerial $deviceSerial -StorageSerial $storageSerial `
-VendorId $(if ($hasUsb) { $usb.Vid} else { ''}) `
-ProductName $productName `
-UsbProductName $(if ($usbProps) { $usbProps.BusDesc} else { ''}) `
-HasUsbNode $hasUsb

# --- Step 4: 論理ボリューム結合 (LEFT JOIN, 第4.1節) -----------------
$volumes = New-Object System.Collections.ArrayList
$logicalDisks = @()
try {
$parts = @(Get-CimAssociatedInstance -InputObject $disk -Association Win32_DiskDriveToDiskPartition -ErrorAction SilentlyContinue)
foreach ($part in $parts) {
$lds = @(Get-CimAssociatedInstance -InputObject $part -Association Win32_LogicalDiskToPartition -ErrorAction SilentlyContinue)
foreach ($ld in $lds) { $logicalDisks += $ld}
# Storage 補完: レター未割当だが AccessPaths を持つボリューム等 (第7.2節 Step 4 補完経路)
if ($storageInfo) {
$pIndex = 0
if ($part.Index -ne $null) { $pIndex = [int]$part.Index + 1} # PartitionNumber は 1 始まり
$vkey = '{0}:{1}' -f [int]$disk.Index, $pIndex
if ($storageInfo.VolumesByKey.ContainsKey($vkey)) {
$sv = $storageInfo.VolumesByKey[$vkey]
$already = $false
foreach ($x in $lds) { if ($sv.DriveLetter -and ([string]$x.DeviceID -eq ($sv.DriveLetter + ':'))) { $already = $true}}
if (-not $already) {
$mountPoint = ''
foreach ($ap in $sv.AccessPaths) {
if ($ap -match '^[A-Za-z]:\\' -and $ap -notmatch 'Volume\{') { $mountPoint = $ap; break}
}
[void]$volumes.Add([PSCustomObject]@{
VolumeKey = [string]$sv.UniqueId
MountState = $(if ($mountPoint) { 'Mounted'} else { 'NoDriveLetter'})
MountPoint = $mountPoint
VolumeLabel = [string]$sv.Label
FileSystem = [string]$sv.FileSystem
VolumeTotalBytes = $sv.Size
VolumeFreeBytes = $sv.SizeRemaining
VolumeSerial = ''
VolumeDeviceId = [string]$sv.UniqueId
})
}
}
}
}
}
catch { Add-Diag ("ボリューム結合失敗: {0} ({1})" -f $disk.DeviceID, $_.Exception.Message)}

foreach ($ld in $logicalDisks) {
$full = $logicalById[[string]$ld.DeviceID]
if (-not $full) { $full = $ld}
[void]$volumes.Add([PSCustomObject]@{
VolumeKey = [string]$ld.DeviceID
MountState = 'Mounted'
MountPoint = ([string]$ld.DeviceID + '\')
VolumeLabel = [string]$full.VolumeName
FileSystem = [string]$full.FileSystem
VolumeTotalBytes = $full.Size
VolumeFreeBytes = $full.FreeSpace
VolumeSerial = [string]$full.VolumeSerialNumber
VolumeDeviceId = [string]$ld.DeviceID
})
}

# ボリューム 0件時のマウント状態判定 (第7.2節 Step 4)
$noVolumeMountState = $null
if ($volumes.Count -eq 0) {
if (-not $disk.Size -or [int64]$disk.Size -eq 0) { $noVolumeMountState = 'NoMedia'}
elseif ($logicalDisks.Count -eq 0) {
# パーティション有無で RAW / レター未割当を大まかに分ける (ロック中判定の精緻化は要実機確認 V-07)
try {
$pc = @(Get-CimAssociatedInstance -InputObject $disk -Association Win32_DiskDriveToDiskPartition -ErrorAction SilentlyContinue).Count
if ($pc -eq 0) { $noVolumeMountState = 'UnformattedOrRaw'} else { $noVolumeMountState = 'NoDriveLetter'}
}
catch { $noVolumeMountState = 'UnformattedOrRaw'}
}
}

$device = [PSCustomObject]@{
StorageUnitKey = $pnpId
UsbDeviceKey = $(if ($hasUsb) { $usb.InstanceId} else { ''})
VendorId = $(if ($hasUsb) { $usb.Vid} else { ''})
ProductId = $(if ($hasUsb) { $usb.Pid} else { ''})
DeviceSerial = $deviceSerial
UsbRevision = $usbRevision
VendorName = $vendorName
ProductName = $productName
BusProtocol = $busProtocol
IsInternal = $isInternal
TargetCategory = $targetCategory
UsbInstanceId = $(if ($hasUsb) { $usb.InstanceId} else { ''})
DiskInstanceId = $pnpId
PhysicalDevicePath = [string]$disk.DeviceID
StorageSerial = $storageSerial
PhysicalSizeBytes = $disk.Size
SerialStatus = $assessment.Status
SerialConfidence = '' # 重複検知後に確定する
WarningCodes = @($assessment.Warnings)
Assessment = $assessment
NoVolumeMountState = $noVolumeMountState
Volumes = @($volumes)
HasUsbNode = $hasUsb
}
[void]$devices.Add($device)
}

# =======================================================================
# Step 5: 全デバイス表示モード時の追加列挙 (第7.2節 Step 5)
# =======================================================================
if ($ViewMode -eq 'AllDevices' -and -not $CancelFlag.Cancel) {
$knownUsb = @{}
foreach ($d in $devices) { if ($d.UsbInstanceId) { $knownUsb[$d.UsbInstanceId] = $true}}
try {
$extra = @()
try { $extra += @(Get-PnpDevice -Class USB -PresentOnly -ErrorAction Stop)} catch { Add-Diag ("Get-PnpDevice USB 失敗: {0}" -f $_.Exception.Message)}
try { $extra += @(Get-PnpDevice -Class WPD -PresentOnly -ErrorAction SilentlyContinue)} catch {}
foreach ($pd in $extra) {
$iid = [string]$pd.InstanceId
if ($knownUsb.ContainsKey($iid)) { continue}
if ($iid -match '^USB\\VID_([0-9A-Fa-f]{4})&PID_([0-9A-Fa-f]{4})\\(.+)$') {
$vid = $Matches[1].ToUpper(); $pid2 = $Matches[2].ToUpper(); $ser = $Matches[3]
$assessment = Get-SerialAssessment -DeviceSerial $ser -StorageSerial '' -VendorId $vid `
-ProductName ([string]$pd.FriendlyName) -UsbProductName '' -HasUsbNode $true
[void]$devices.Add([PSCustomObject]@{
StorageUnitKey = $iid
UsbDeviceKey = $iid
VendorId = $vid
ProductId = $pid2
DeviceSerial = $ser.Trim()
UsbRevision = ''
VendorName = ''
ProductName = [string]$pd.FriendlyName
BusProtocol = 'USB'
IsInternal = 'External'
TargetCategory = 'NonStorageUSB'
UsbInstanceId = $iid
DiskInstanceId = ''
PhysicalDevicePath = ''
StorageSerial = ''
PhysicalSizeBytes = $null
SerialStatus = $assessment.Status
SerialConfidence = ''
WarningCodes = @($assessment.Warnings)
Assessment = $assessment
NoVolumeMountState = 'NotApplicable'
Volumes = @()
HasUsbNode = $true
})
}
}
}
catch { Add-Diag ("追加列挙失敗: {0}" -f $_.Exception.Message)}
}

# =======================================================================
# 第9.3節: 端末内 重複シリアル検知 (異なる usb_device_key 間で同一 VID+PID+Serial)
# =======================================================================
$groups = @{}
foreach ($d in $devices) {
if ($d.DeviceSerial -and $d.SerialStatus -eq 'Valid') {
$k = '{0}|{1}|{2}' -f $d.VendorId, $d.ProductId, $d.DeviceSerial.ToUpper()
if (-not $groups.ContainsKey($k)) { $groups[$k] = New-Object System.Collections.ArrayList}
[void]$groups[$k].Add($d)
}
}
foreach ($k in $groups.Keys) {
$members = $groups[$k]
$distinctKeys = @($members | ForEach-Object { $_.UsbDeviceKey} | Select-Object -Unique)
if ($members.Count -gt 1 -and $distinctKeys.Count -gt 1) {
foreach ($m in $members) {
$m.SerialStatus = 'Duplicate'
$m.WarningCodes = @($m.WarningCodes) + 'W_DUPLICATE_SERIAL'
}
}
}

# 信頼度ランクの確定 (第9.6節)
foreach ($d in $devices) {
$d.Assessment.Status = $d.SerialStatus
$d.SerialConfidence = Get-SerialConfidence -Assessment $d.Assessment -TargetCategory $d.TargetCategory -HasUsbNode $d.HasUsbNode
[void]$ResultStore.Add($d)
}
}

# ===========================================================================
# CSV エクスポート (設計 第11章)
# ===========================================================================
function Protect-CsvField {
    # 第11.4節: 制御文字サニタイズ + 数式トリガー文字の無害化。戻り値: @{ Text; SanitizedTrigger }
    param([AllowEmptyString()][string]$Value)
    if ([string]::IsNullOrEmpty($Value)) { return @{ Text = ''; SanitizedTrigger = $false } }
    $t = $Value -replace '[\x00-\x1F\x7F]', ' '
    $trigger = $false
    $lead = $t.TrimStart()
    if ($lead.Length -gt 0 -and $lead[0] -in @('=', '+', '-', '@', "`t")) {
        $t = "'" + $t
        $trigger = $true
    }
    return @{ Text = $t; SanitizedTrigger = $trigger }
}

function ConvertTo-CsvLine {
    param([object[]]$Fields)
    $cells = foreach ($f in $Fields) {
        if ($null -eq $f) { '' }
        elseif ($f -is [string]) { '"' + ($f -replace '"', '""') + '"' }
        else { [string]$f }
    }
    return ($cells -join ',')
}

function Export-DevicesCsv {
    # 第11.5節: 全32列・Win/Mac 共通スキーマ。1ボリューム=1行、ボリューム0件の媒体も必ず1行。
    param(
        [object[]]$Devices,
        [string]$Path,
        [string]$ViewMode,
        [string]$Timestamp,
        [string]$OsVersionText
    )
    $headers = @('scan_timestamp', 'hostname', 'os_platform', 'os_version', 'view_mode',
        'target_category', 'storage_unit_key', 'usb_device_key', 'vendor_id', 'product_id',
        'vid_pid', 'device_serial', 'device_serial_excel_safe', 'serial_status', 'serial_confidence',
        'warning_codes', 'vendor_name', 'product_name', 'usb_revision', 'bus_protocol',
        'storage_serial', 'physical_device_path', 'usb_instance_id', 'disk_instance_id',
        'mount_state', 'mount_point', 'volume_label', 'file_system',
        'volume_total_bytes', 'volume_free_bytes', 'physical_size_bytes', 'volume_serial_or_uuid')

    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add((ConvertTo-CsvLine $headers))
    $hostname = $env:COMPUTERNAME

    foreach ($d in $Devices) {
        $vidPid = ''
        if ($d.VendorId -and $d.ProductId) { $vidPid = 'VID_{0}&PID_{1}' -f $d.VendorId, $d.ProductId }
        $vidOut = ''; if ($d.VendorId) { $vidOut = '0x' + $d.VendorId }
        $pidOut = ''; if ($d.ProductId) { $pidOut = '0x' + $d.ProductId }
        $revOut = ''; if ($d.UsbRevision) { $revOut = '0x' + $d.UsbRevision }

        # シリアルは照合正値のため改変しない。ただしインジェクション無害化が発動したら警告コードで監査可能にする (第11.4節)
        $serialCell = Protect-CsvField $d.DeviceSerial
        $rowWarnings = @($d.WarningCodes)
        if ($serialCell.SanitizedTrigger) { $rowWarnings += 'W_SERIAL_SANITIZED_IN_CSV' }
        $excelSafe = ''
        if ($d.DeviceSerial) { $excelSafe = 'SN:' + $d.DeviceSerial }

        $volumeRows = @()
        if ($d.Volumes -and $d.Volumes.Count -gt 0) { $volumeRows = @($d.Volumes) }
        else {
            $volumeRows = @([PSCustomObject]@{
                MountState = $(if ($d.NoVolumeMountState) { $d.NoVolumeMountState } else { 'NotApplicable' })
                MountPoint = ''; VolumeLabel = ''; FileSystem = ''
                VolumeTotalBytes = $null; VolumeFreeBytes = $null; VolumeSerial = ''
            })
        }

        foreach ($v in $volumeRows) {
            $fields = @(
                $Timestamp,
                (Protect-CsvField $hostname).Text,
                'Windows',
                (Protect-CsvField $OsVersionText).Text,
                $ViewMode,
                $d.TargetCategory,
                (Protect-CsvField $d.StorageUnitKey).Text,
                (Protect-CsvField $d.UsbDeviceKey).Text,
                $vidOut,
                $pidOut,
                $vidPid,
                $serialCell.Text,
                (Protect-CsvField $excelSafe).Text,
                $d.SerialStatus,
                $d.SerialConfidence,
                ($rowWarnings -join ';'),
                (Protect-CsvField $d.VendorName).Text,
                (Protect-CsvField $d.ProductName).Text,
                $revOut,
                $d.BusProtocol,
                (Protect-CsvField $d.StorageSerial).Text,
                (Protect-CsvField $d.PhysicalDevicePath).Text,
                (Protect-CsvField $d.UsbInstanceId).Text,
                (Protect-CsvField $d.DiskInstanceId).Text,
                $v.MountState,
                (Protect-CsvField $v.MountPoint).Text,
                (Protect-CsvField $v.VolumeLabel).Text,
                (Protect-CsvField $v.FileSystem).Text,
                $v.VolumeTotalBytes,
                $v.VolumeFreeBytes,
                $d.PhysicalSizeBytes,
                (Protect-CsvField $v.VolumeSerial).Text
            )
            [void]$lines.Add((ConvertTo-CsvLine $fields))
        }
    }

    $text = ($lines -join "`r`n") + "`r`n"
    [System.IO.File]::WriteAllText($Path, $text, (New-Object System.Text.UTF8Encoding($true)))
}

# ===========================================================================
# 表示整形ヘルパー
# ===========================================================================
function Format-BytesText([object]$Bytes) {
    if ($null -eq $Bytes) { return '' }
    $b = [double]$Bytes
    if ($b -ge 1TB) { return ('{0:N1} TB' -f ($b / 1TB)) }
    if ($b -ge 1GB) { return ('{0:N1} GB' -f ($b / 1GB)) }
    if ($b -ge 1MB) { return ('{0:N1} MB' -f ($b / 1MB)) }
    return ('{0:N0} B' -f $b)
}

function Get-OsVersionText {
    $caption = ''
    $ver = ''
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        $caption = [string]$os.Caption
        $ver = [string]$os.Version
    } catch { }
    $display = ''
    try {
        $cv = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
        $display = [string]$cv.DisplayVersion
    } catch { }
    $base = if ($caption) { $caption -replace '^Microsoft\s+', '' } else { 'Windows ' + [string][Environment]::OSVersion.Version }
    if ($display) { return ('{0} ({1})' -f $base, $display) }
    if ($ver) { return ('{0} ({1})' -f $base, $ver) }
    return $base
}

function Get-ConfidenceDisplay([string]$Confidence, [object]$Device) {
    $reason = ''
    if ($Device.WarningCodes -contains 'W_OS_GENERATED_SERIAL') { $reason = '生成ID疑い' }
    elseif ($Device.WarningCodes -contains 'W_DUPLICATE_SERIAL') { $reason = '重複シリアル' }
    elseif ($Device.WarningCodes -contains 'W_WEAK_OR_DUMMY_SERIAL') { $reason = 'ダミー値疑い' }
    elseif ($Device.SerialStatus -eq 'Missing') { $reason = 'シリアル欠落' }
    elseif ($Device.WarningCodes -contains 'W_SERIAL_MISMATCH') { $reason = 'シリアル不一致' }
    elseif ($Device.WarningCodes -contains 'W_BRIDGE_SUSPECTED') { $reason = 'ブリッジ疑い' }
    elseif ($Device.WarningCodes -contains 'W_CARD_READER_SUSPECTED') { $reason = 'カードリーダー' }
    elseif ($Device.WarningCodes -contains 'W_VOLUME_TIMEOUT') { $reason = '応答なし' }
    switch ($Confidence) {
        'High'   { return '● 高（登録可）' }
        'Medium' { return ('▲ 中（要確認）: {0}' -f $reason) }
        'Low'    { return ('■ 低（個体指定不可）: {0}' -f $reason) }
        default  { return '— （対象外/非USB）' }
    }
}

function Get-CategoryDisplay([string]$Category) {
    switch ($Category) {
        'ExternalStorage' { return '外部記憶' }
        'NonStorageUSB'   { return '対象外:非ｽﾄﾚｰｼﾞ' }
        'InternalStorage' { return '対象外:内蔵' }
        'VirtualStorage'  { return '対象外:仮想' }
        default           { return '対象外' }
    }
}

function Get-MountStateDisplay([string]$State, [object]$Volume) {
    switch ($State) {
        'Mounted'          { return $Volume.MountPoint }
        'NoDriveLetter'    { return '(レター未割当)' }
        'Unmounted'        { return '(未マウント)' }
        'Locked'           { return '(ロック中)' }
        'UnformattedOrRaw' { return '(未フォーマット/RAW)' }
        'NoMedia'          { return '(メディアなし)' }
        'Timeout'          { return '(応答なし)' }
        default            { return '—' }
    }
}

# 警告コード → 運用ガイド文 (第9章)
$script:WarningGuide = @{
    'W_OS_GENERATED_SERIAL'    = 'OS 生成 ID の疑い: USB デバイスにシリアル番号が設定されていないため、Windows が接続ポート位置等から生成した ID です。端末・ポートが変わると値が変化するため、許可リストへの個体登録には使用できません。'
    'W_DUPLICATE_SERIAL'       = '重複シリアル: 同一の VID/PID/シリアルを報告する別デバイスが同じ端末に接続されています。同型番製品の固定シリアルの可能性があり、個体識別できません。'
    'W_WEAK_OR_DUMMY_SERIAL'   = 'ダミー/低エントロピーなシリアル: 全個体共通の固定文字列が書き込まれている可能性があります。個体識別には使用できません。'
    'W_SERIAL_MISMATCH'        = 'シリアル不一致: USB 記述子シリアル (第1層) とストレージシリアル (第2層) が異なります。許可リスト照合に使うのは第1層です。'
    'W_BRIDGE_SUSPECTED'       = 'ブリッジ経由の疑い: この VID/PID/シリアルは外付けケース (USB-SATA/NVMe ブリッジ) 側の値である可能性があります。ケース内のディスクを入れ替えても同一デバイスとして許可される点に留意してください。'
    'W_CARD_READER_SUSPECTED'  = 'カードリーダーの疑い: 表示されている VID/PID/シリアルはリーダー本体のもので、挿入されたカード自体の固有識別子ではありません。'
    'W_VOLUME_TIMEOUT'         = 'ボリューム応答タイムアウト: 容量取得が制限時間内に応答しませんでした。物理層の識別情報は表示されています。再検出をお試しください。'
    'W_SERIAL_SANITIZED_IN_CSV' = 'CSV 出力時にシリアル先頭の数式トリガー文字を無害化しました (元値は画面表示を参照)。'
}

# ===========================================================================
# GUI (設計 第5章 / 第6章)
# ===========================================================================
$script:Devices = @()
$script:DiagStore = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
$script:Scanning = $false
$script:ScanPs = $null
$script:ScanAsync = $null
$script:ScanRunspace = $null
$script:ResultStore = $null
$script:CancelFlag = $null
$script:ScanStartedAt = $null
$script:CancelAt = $null
$script:ScanGeneration = 0
$script:CollapsedGroups = @{}
$script:EventAvailable = $false
$script:ArrivalPending = $false
$script:FollowupUsed = $false
$script:OsVersionText = Get-OsVersionText

# --- フォーム ---------------------------------------------------------------
$form = New-Object System.Windows.Forms.Form
$form.Text = '外部記憶媒体 識別情報ビューア'
$form.Size = New-Object System.Drawing.Size(1220, 780)
$form.MinimumSize = New-Object System.Drawing.Size(900, 560)
$form.StartPosition = 'CenterScreen'
try { $form.Font = New-Object System.Drawing.Font('Yu Gothic UI', 9)} catch {}

$script:MonoFont = $null
try { $script:MonoFont = New-Object System.Drawing.Font('Consolas', 9)} catch {}

# --- ツールバー (第6.1節) ----------------------------------------------------
$toolbar = New-Object System.Windows.Forms.FlowLayoutPanel
$toolbar.Dock = 'Top'
$toolbar.Height = 74
$toolbar.WrapContents = $true
$toolbar.Padding = New-Object System.Windows.Forms.Padding(8, 6, 8, 6)

$lblMode = New-Object System.Windows.Forms.Label
$lblMode.Text = 'モード:'
$lblMode.AutoSize = $true
$lblMode.Margin = New-Object System.Windows.Forms.Padding(2, 8, 2, 0)
$toolbar.Controls.Add($lblMode)

$script:RbExternal = New-Object System.Windows.Forms.RadioButton
$script:RbExternal.Text = '外部記憶媒体のみ'
$script:RbExternal.Checked = $true
$script:RbExternal.AutoSize = $true
$script:RbExternal.Margin = New-Object System.Windows.Forms.Padding(2, 6, 8, 0)
$toolbar.Controls.Add($script:RbExternal)

$script:RbAll = New-Object System.Windows.Forms.RadioButton
$script:RbAll.Text = '全デバイス表示'
$script:RbAll.AutoSize = $true
$script:RbAll.Margin = New-Object System.Windows.Forms.Padding(2, 6, 12, 0)
$toolbar.Controls.Add($script:RbAll)

$lblSearch = New-Object System.Windows.Forms.Label
$lblSearch.Text = '検索:'
$lblSearch.AutoSize = $true
$lblSearch.Margin = New-Object System.Windows.Forms.Padding(2, 8, 2, 0)
$toolbar.Controls.Add($lblSearch)

$script:TxtSearch = New-Object System.Windows.Forms.TextBox
$script:TxtSearch.Width = 200
$script:TxtSearch.Margin = New-Object System.Windows.Forms.Padding(2, 4, 10, 0)
$toolbar.Controls.Add($script:TxtSearch)

$script:ChkWarnOnly = New-Object System.Windows.Forms.CheckBox
$script:ChkWarnOnly.Text = '警告のみ'
$script:ChkWarnOnly.AutoSize = $true
$script:ChkWarnOnly.Margin = New-Object System.Windows.Forms.Padding(2, 7, 12, 0)
$toolbar.Controls.Add($script:ChkWarnOnly)

$script:BtnRescan = New-Object System.Windows.Forms.Button
$script:BtnRescan.Text = '↻ 再検出 (F5)'
$script:BtnRescan.AutoSize = $true
$script:BtnRescan.Margin = New-Object System.Windows.Forms.Padding(2, 2, 6, 0)
$toolbar.Controls.Add($script:BtnRescan)

$script:BtnCopy = New-Object System.Windows.Forms.Button
$script:BtnCopy.Text = '許可リスト情報コピー'
$script:BtnCopy.AutoSize = $true
$script:BtnCopy.Margin = New-Object System.Windows.Forms.Padding(2, 2, 6, 0)
$toolbar.Controls.Add($script:BtnCopy)

$script:BtnCsv = New-Object System.Windows.Forms.Button
$script:BtnCsv.Text = 'CSVエクスポート'
$script:BtnCsv.AutoSize = $true
$script:BtnCsv.Margin = New-Object System.Windows.Forms.Padding(2, 2, 6, 0)
$toolbar.Controls.Add($script:BtnCsv)

$script:BtnDiag = New-Object System.Windows.Forms.Button
$script:BtnDiag.Text = '診断情報'
$script:BtnDiag.AutoSize = $true
$script:BtnDiag.Margin = New-Object System.Windows.Forms.Padding(2, 2, 12, 0)
$toolbar.Controls.Add($script:BtnDiag)

$script:ChkAuto = New-Object System.Windows.Forms.CheckBox
$script:ChkAuto.Text = '自動更新'
$script:ChkAuto.Checked = $true
$script:ChkAuto.AutoSize = $true
$script:ChkAuto.Margin = New-Object System.Windows.Forms.Padding(2, 7, 2, 0)
$toolbar.Controls.Add($script:ChkAuto)

$form.Controls.Add($toolbar)

# --- ステータスバー ----------------------------------------------------------
$statusStrip = New-Object System.Windows.Forms.StatusStrip
$script:TsStatus = New-Object System.Windows.Forms.ToolStripStatusLabel
$script:TsStatus.Spring = $true
$script:TsStatus.TextAlign = 'MiddleLeft'
$script:TsStatus.Text = '起動しました'
$script:TsUpdated = New-Object System.Windows.Forms.ToolStripStatusLabel
$script:TsUpdated.Text = ''
$script:TsWarnings = New-Object System.Windows.Forms.ToolStripStatusLabel
$script:TsWarnings.Text = ''
$script:TsProgress = New-Object System.Windows.Forms.ToolStripStatusLabel
$script:TsProgress.Text = ''
[void]$statusStrip.Items.Add($script:TsStatus)
[void]$statusStrip.Items.Add($script:TsUpdated)
[void]$statusStrip.Items.Add($script:TsWarnings)
[void]$statusStrip.Items.Add($script:TsProgress)
$form.Controls.Add($statusStrip)

# --- 一覧 + 詳細のスプリッタ --------------------------------------------------
$split = New-Object System.Windows.Forms.SplitContainer
$split.Dock = 'Fill'
$split.Orientation = 'Horizontal'
$split.SplitterDistance = 430
$form.Controls.Add($split)
$split.BringToFront()

$script:Grid = New-Object System.Windows.Forms.DataGridView
$script:Grid.Dock = 'Fill'
$script:Grid.ReadOnly = $true
$script:Grid.AllowUserToAddRows = $false
$script:Grid.AllowUserToDeleteRows = $false
$script:Grid.RowHeadersVisible = $false
$script:Grid.SelectionMode = 'FullRowSelect'
$script:Grid.MultiSelect = $false
$script:Grid.AutoSizeColumnsMode = 'Fill'
$gridColumns = @(
@{ Name = 'Category'; Header = '区分'; Fill = 9; Mono = $false},
@{ Name = 'Mount'; Header = 'ドライブ/マウント'; Fill = 13; Mono = $true},
@{ Name = 'Label'; Header = 'ボリューム名'; Fill = 11; Mono = $false},
@{ Name = 'Vid'; Header = 'VID'; Fill = 6; Mono = $true},
@{ Name = 'Pid'; Header = 'PID'; Fill = 6; Mono = $true},
@{ Name = 'Serial'; Header = 'デバイスシリアル'; Fill = 17; Mono = $true},
@{ Name = 'Confidence'; Header = '信頼度 / 警告'; Fill = 15; Mono = $false},
@{ Name = 'Vendor'; Header = 'ベンダー名'; Fill = 10; Mono = $false},
@{ Name = 'Product'; Header = '製品名'; Fill = 12; Mono = $false},
@{ Name = 'Fs'; Header = 'FS'; Fill = 6; Mono = $false},
@{ Name = 'Capacity'; Header = '空き / 総容量'; Fill = 14; Mono = $true},
@{ Name = 'Bus'; Header = 'バス種別'; Fill = 8; Mono = $false}
)
foreach ($c in $gridColumns) {
$col = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$col.Name = $c.Name
$col.HeaderText = $c.Header
$col.FillWeight = $c.Fill
if ($c.Mono -and $script:MonoFont) { $col.DefaultCellStyle.Font = $script:MonoFont}
[void]$script:Grid.Columns.Add($col)
}
$script:Grid.Columns['Capacity'].DefaultCellStyle.Alignment = 'MiddleRight'
$split.Panel1.Controls.Add($script:Grid)

$script:Detail = New-Object System.Windows.Forms.RichTextBox
$script:Detail.Dock = 'Fill'
$script:Detail.ReadOnly = $true
$script:Detail.BackColor = [System.Drawing.Color]::FromArgb(251, 252, 254)
if ($script:MonoFont) { $script:Detail.Font = $script:MonoFont}
$split.Panel2.Controls.Add($script:Detail)

# --- 右クリックメニュー (F-07 コピー操作) -------------------------------------
$ctx = New-Object System.Windows.Forms.ContextMenuStrip
$miCopyVid = $ctx.Items.Add('VID をコピー')
$miCopyPid = $ctx.Items.Add('PID をコピー')
$miCopySerial = $ctx.Items.Add('デバイスシリアルをコピー')
$miCopyInst = $ctx.Items.Add('デバイスインスタンスIDをコピー')
[void]$ctx.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
$miCopySet = $ctx.Items.Add('申請用セットをコピー (VID=... / PID=... / Serial=...)')
$miCopySetTab = $ctx.Items.Add('申請用セットをコピー (タブ区切り)')
$script:Grid.ContextMenuStrip = $ctx

# ===========================================================================
# スキャン制御 (第10章: 非同期 + 全体 8秒タイムアウト + 部分結果)
# ===========================================================================
$script:PollTimer = New-Object System.Windows.Forms.Timer
$script:PollTimer.Interval = 200

function Start-Scan {
if ($script:Scanning) { return}
$script:ScanGeneration++
$script:ResultStore = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
$script:CancelFlag = [hashtable]::Synchronized(@{ Cancel = $false})
$mode = if ($script:RbAll.Checked) { 'AllDevices'} else { 'ExternalOnly'}

$script:ScanRunspace = [runspacefactory]::CreateRunspace()
$script:ScanRunspace.ApartmentState = 'MTA'
$script:ScanRunspace.Open()
$script:ScanPs = [powershell]::Create()
$script:ScanPs.Runspace = $script:ScanRunspace
[void]$script:ScanPs.AddScript($script:ScanScriptBlock).AddArgument($script:ResultStore).AddArgument($script:CancelFlag).AddArgument($mode).AddArgument($script:DiagStore)
$script:ScanAsync = $script:ScanPs.BeginInvoke()
$script:ScanStartedAt = Get-Date
$script:CancelAt = $null
$script:Scanning = $true
$script:TsProgress.Text = '[更新中...]'
$script:TsStatus.Text = 'デバイスを検出しています...'
$script:PollTimer.Start()
}

function Finish-Scan([bool]$Partial) {
$script:PollTimer.Stop()
if ($script:ScanPs) {
if (-not $Partial) {
try { [void]$script:ScanPs.EndInvoke($script:ScanAsync)} catch {}
}
try { $script:ScanPs.Dispose()} catch {}
$script:ScanPs = $null
}
if ($script:ScanRunspace) {
try { $script:ScanRunspace.Close(); $script:ScanRunspace.Dispose()} catch {}
$script:ScanRunspace = $null
}
$script:Scanning = $false
$script:TsProgress.Text = ''

# 結果スナップショット
$snapshot = @()
if ($script:ResultStore) { $snapshot = @($script:ResultStore.ToArray())}
$script:Devices = $snapshot

$extCount = @($snapshot | Where-Object { $_.TargetCategory -eq 'ExternalStorage'}).Count
$volCount = 0
foreach ($d in $snapshot) { $volCount += @($d.Volumes).Count}
$warnCount = @($snapshot | Where-Object { $_.WarningCodes -and $_.WarningCodes.Count -gt 0}).Count

$script:TsUpdated.Text = '最終更新: ' + (Get-Date -Format 'HH:mm:ss')
$script:TsWarnings.Text = '警告: ' + $warnCount + '件'
if ($Partial) {
$script:TsStatus.Text = '一部情報の取得がタイムアウトしました (部分結果を表示中)。再検出をお試しください'
}
else {
$script:TsStatus.Text = '検出完了 (外部記憶媒体: {0}台 / ボリューム: {1}件)' -f $extCount, $volCount
}

Render-Grid

# 第10.3節: 到着直後スキャンで未マウント媒体が残っていれば 1回だけ補完再読込
if ($script:ArrivalPending -and -not $script:FollowupUsed) {
$needsFollowup = $false
foreach ($d in $snapshot) {
if ($d.TargetCategory -eq 'ExternalStorage' -and @($d.Volumes).Count -eq 0 -and
$d.NoVolumeMountState -in @('NoDriveLetter', 'UnformattedOrRaw')) { $needsFollowup = $true}
}
if ($needsFollowup) {
$script:FollowupUsed = $true
$script:FollowupTimer.Start()
}
else { $script:ArrivalPending = $false}
}
else { $script:ArrivalPending = $false}
}

$script:PollTimer.Add_Tick({
if (-not $script:Scanning) { return}
if ($script:ScanAsync.IsCompleted) { Finish-Scan $false; return}
$elapsed = ((Get-Date) - $script:ScanStartedAt).TotalMilliseconds
if ($elapsed -gt 8000 -and -not $script:CancelAt) {
# 全体タイムアウト (設計目標 8.0秒): キャンセルを立てて協調的打ち切りを待つ
$script:CancelFlag.Cancel = $true
$script:CancelAt = Get-Date
}
elseif ($script:CancelAt -and ((Get-Date) - $script:CancelAt).TotalMilliseconds -gt 1500) {
try { $script:ScanPs.Stop()} catch {}
Finish-Scan $true
}
})

# デバウンス (500ms, 第10.3節) と補完再読込 (1500ms) のタイマー
$script:DebounceTimer = New-Object System.Windows.Forms.Timer
$script:DebounceTimer.Interval = 500
$script:DebounceTimer.Add_Tick({
$script:DebounceTimer.Stop()
if ($script:ChkAuto.Checked) { Start-Scan}
})
$script:FollowupTimer = New-Object System.Windows.Forms.Timer
$script:FollowupTimer.Interval = 1500
$script:FollowupTimer.Add_Tick({
$script:FollowupTimer.Stop()
Start-Scan
})
# イベント検知不可環境向けの低負荷ポーリング (第7.4節フォールバック)
$script:PollFallbackTimer = New-Object System.Windows.Forms.Timer
$script:PollFallbackTimer.Interval = 10000
$script:PollFallbackTimer.Add_Tick({
if ($script:ChkAuto.Checked -and -not $script:Scanning) { Start-Scan}
})

# ===========================================================================
# 一覧描画 (第6.2節 / 第6.3節: 親行 + インデント子行のフラット表現)
# ===========================================================================
function Test-DeviceMatchesFilter([object]$Device, [string]$Query) {
if (-not $Query) { return $true}
$hay = @(
$Device.VendorId, $Device.ProductId, $Device.DeviceSerial, $Device.VendorName,
$Device.ProductName, $Device.UsbInstanceId, $Device.StorageSerial, $Device.BusProtocol
) -join ' '
foreach ($v in @($Device.Volumes)) {
$hay += ' ' + (@($v.MountPoint, $v.VolumeLabel, $v.FileSystem) -join ' ')
}
return ($hay -like ('*' + $Query + '*'))
}

function Render-Grid {
$mode = if ($script:RbAll.Checked) { 'AllDevices'} else { 'ExternalOnly'}
$query = $script:TxtSearch.Text.Trim()
$warnOnly = $script:ChkWarnOnly.Checked

$script:Grid.Rows.Clear()
foreach ($d in $script:Devices) {
if ($mode -eq 'ExternalOnly' -and $d.TargetCategory -ne 'ExternalStorage') { continue}
if ($warnOnly -and -not ($d.WarningCodes -and $d.WarningCodes.Count -gt 0)) { continue}
if (-not (Test-DeviceMatchesFilter $d $query)) { continue}

$vols = @($d.Volumes)
$isMulti = $vols.Count -gt 1
$collapsed = $script:CollapsedGroups.ContainsKey($d.StorageUnitKey)

# --- 親行 (集約行) ---
$mountText = ''
$labelText = ''
$fsText = ''
$capText = ''
if ($vols.Count -eq 1) {
$v = $vols[0]
$mountText = Get-MountStateDisplay $v.MountState $v
$labelText = if ($v.VolumeLabel) { $v.VolumeLabel} else { '(ラベルなし)'}
$fsText = if ($v.FileSystem) { $v.FileSystem} else { ''}
if ($null -ne $v.VolumeTotalBytes -and $null -ne $v.VolumeFreeBytes -and [int64]$v.VolumeTotalBytes -gt 0) {
$pct = [Math]::Round(([double]$v.VolumeFreeBytes / [double]$v.VolumeTotalBytes) * 100)
$capText = '空 {0} / {1} ({2}%)' -f (Format-BytesText $v.VolumeFreeBytes), (Format-BytesText $v.VolumeTotalBytes), $pct
}
elseif ($d.PhysicalSizeBytes) { $capText = '総容量 ' + (Format-BytesText $d.PhysicalSizeBytes)}
}
elseif ($isMulti) {
$mountText = ('{0} ({1}ボリューム)' -f $(if ($collapsed) { '▶'} else { '▼'}), $vols.Count)
if ($d.PhysicalSizeBytes) { $capText = '総容量 ' + (Format-BytesText $d.PhysicalSizeBytes)}
}
else {
$mountText = Get-MountStateDisplay $d.NoVolumeMountState $null
if ($d.TargetCategory -eq 'NonStorageUSB') { $mountText = '—'}
if ($d.PhysicalSizeBytes) { $capText = '総容量 ' + (Format-BytesText $d.PhysicalSizeBytes)}
}

$serialText = if ($d.DeviceSerial) { $d.DeviceSerial} elseif ($d.HasUsbNode) { '(未設定)'} else { '—'}
$idx = $script:Grid.Rows.Add(@(
(Get-CategoryDisplay $d.TargetCategory),
$mountText, $labelText,
$(if ($d.VendorId) { $d.VendorId} else { '—'}),
$(if ($d.ProductId) { $d.ProductId} else { '—'}),
$serialText,
(Get-ConfidenceDisplay $d.SerialConfidence $d),
$(if ($d.VendorName) { $d.VendorName} else { '(不明)'}),
$(if ($d.ProductName) { $d.ProductName} else { '(不明)'}),
$fsText, $capText, $d.BusProtocol
))
$row = $script:Grid.Rows[$idx]
$row.Tag = @{ Device = $d; Volume = $(if ($vols.Count -eq 1) { $vols[0]} else { $null}); IsParent = $true}
$tint = $null
switch ($d.SerialConfidence) {
'High' { $tint = [System.Drawing.Color]::FromArgb(230, 244, 236)}
'Medium' { $tint = [System.Drawing.Color]::FromArgb(253, 243, 215)}
'Low' { $tint = [System.Drawing.Color]::FromArgb(251, 234, 232)}
}
if ($tint) { $row.DefaultCellStyle.BackColor = $tint}

# --- 子行 (複数ボリューム時) ---
if ($isMulti -and -not $collapsed) {
for ($i = 0; $i -lt $vols.Count; $i++) {
$v = $vols[$i]
$branch = if ($i -eq $vols.Count - 1) { '└─ '} else { '├─ '}
$cap = ''
if ($null -ne $v.VolumeTotalBytes -and $null -ne $v.VolumeFreeBytes -and [int64]$v.VolumeTotalBytes -gt 0) {
$pct = [Math]::Round(([double]$v.VolumeFreeBytes / [double]$v.VolumeTotalBytes) * 100)
$cap = '空 {0} / {1} ({2}%)' -f (Format-BytesText $v.VolumeFreeBytes), (Format-BytesText $v.VolumeTotalBytes), $pct
}
$cidx = $script:Grid.Rows.Add(@(
'', ($branch + (Get-MountStateDisplay $v.MountState $v)),
$(if ($v.VolumeLabel) { $v.VolumeLabel} else { '(ラベルなし)'}),
'"', '"',
$(if ($i -eq 0) { '(同一物理デバイス)'} else { ''}),
'', '', '',
$(if ($v.FileSystem) { $v.FileSystem} else { ''}),
$cap, ''
))
$crow = $script:Grid.Rows[$cidx]
$crow.Tag = @{ Device = $d; Volume = $v; IsParent = $false}
$crow.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(242, 247, 252)
}
}
}
if ($script:Grid.Rows.Count -gt 0) {
$script:Grid.Rows[0].Selected = $true
Update-DetailForRow $script:Grid.Rows[0]
}
else {
$script:Detail.Text = '表示対象のデバイスがありません。再検出するか、表示モードを切り替えてください。'
}
}

# ===========================================================================
# 詳細インスペクタ (F-05)
# ===========================================================================
function Update-DetailForRow([System.Windows.Forms.DataGridViewRow]$Row) {
if (-not $Row -or -not $Row.Tag) { return}
$d = $Row.Tag.Device
$v = $Row.Tag.Volume
$sb = New-Object System.Text.StringBuilder
[void]$sb.AppendLine('')
[void]$sb.AppendLine((' VID: {0} PID: {1} デバイスシリアル: {2}' -f `
$(if ($d.VendorId) { $d.VendorId} else { '— (非USB)'}), `
$(if ($d.ProductId) { $d.ProductId} else { '— (非USB)'}), `
$(if ($d.DeviceSerial) { $d.DeviceSerial} else { '(未設定)'})))
[void]$sb.AppendLine((' 信頼度: {0} シリアル状態: {1} 区分: {2}' -f $d.SerialConfidence, $d.SerialStatus, (Get-CategoryDisplay $d.TargetCategory)))
[void]$sb.AppendLine('')
[void]$sb.AppendLine('')
[void]$sb.AppendLine((' 1. デバイスシリアル (USB記述子 / 照合正値): {0}' -f $(if ($d.DeviceSerial) { $d.DeviceSerial} else { '(未設定)'})))
[void]$sb.AppendLine((' 2. ストレージシリアル (Disk/SCSI層): {0}' -f $(if ($d.StorageSerial) { $d.StorageSerial} else { '(未報告)'})))
$volSerials = @()
foreach ($vv in @($d.Volumes)) { if ($vv.VolumeSerial) { $volSerials += ('{0}={1}' -f $vv.MountPoint, $vv.VolumeSerial)}}
[void]$sb.AppendLine((' 3. ボリュームシリアル (FS層 / 照合不可): {0}' -f $(if ($volSerials.Count) { $volSerials -join ', '} else { '(なし)'})))
[void]$sb.AppendLine('')
[void]$sb.AppendLine('')
[void]$sb.AppendLine((' バス種別: {0} | 物理パス: {1}' -f $d.BusProtocol, $(if ($d.PhysicalDevicePath) { $d.PhysicalDevicePath} else { '—'})))
[void]$sb.AppendLine((' 親 USB ID: {0}' -f $(if ($d.UsbInstanceId) { $d.UsbInstanceId} else { '—'})))
[void]$sb.AppendLine((' Disk ID: {0}' -f $(if ($d.DiskInstanceId) { $d.DiskInstanceId} else { '—'})))
[void]$sb.AppendLine((' ベンダー名: {0} | 製品名: {1} | USB リビジョン: {2}' -f `
$(if ($d.VendorName) { $d.VendorName} else { '(不明)'}), `
$(if ($d.ProductName) { $d.ProductName} else { '(不明)'}), `
$(if ($d.UsbRevision) { '0x' + $d.UsbRevision} else { '—'})))
if ($v) {
[void]$sb.AppendLine('')
[void]$sb.AppendLine('')
[void]$sb.AppendLine((' マウント: {0} | ラベル: {1} | FS: {2}' -f $v.MountPoint, $v.VolumeLabel, $v.FileSystem))
[void]$sb.AppendLine((' 総容量: {0} | 空き: {1} | ボリュームシリアル: {2}' -f `
(Format-BytesText $v.VolumeTotalBytes), (Format-BytesText $v.VolumeFreeBytes), `
$(if ($v.VolumeSerial) { $v.VolumeSerial} else { '(なし)'})))
}
if ($d.WarningCodes -and $d.WarningCodes.Count -gt 0) {
[void]$sb.AppendLine('')
[void]$sb.AppendLine('')
foreach ($code in $d.WarningCodes) {
$guide = $script:WarningGuide[$code]
if (-not $guide) { $guide = ''}
[void]$sb.AppendLine((' ⚠ {0}: {1}' -f $code, $guide))
}
}
$script:Detail.Text = $sb.ToString()
}

$script:Grid.Add_SelectionChanged({
if ($script:Grid.SelectedRows.Count -gt 0) { Update-DetailForRow $script:Grid.SelectedRows[0]}
})
$script:Grid.Add_CellDoubleClick({
param($sender, $e)
if ($e.RowIndex -lt 0) { return}
$row = $script:Grid.Rows[$e.RowIndex]
if ($row.Tag -and $row.Tag.IsParent) {
$d = $row.Tag.Device
if (@($d.Volumes).Count -gt 1) {
if ($script:CollapsedGroups.ContainsKey($d.StorageUnitKey)) { $script:CollapsedGroups.Remove($d.StorageUnitKey)}
else { $script:CollapsedGroups[$d.StorageUnitKey] = $true}
Render-Grid
}
}
})

# ===========================================================================
# コピー操作 (F-07)
# ===========================================================================
function Get-SelectedDevice {
if ($script:Grid.SelectedRows.Count -eq 0) { return $null}
$tag = $script:Grid.SelectedRows[0].Tag
if (-not $tag) { return $null}
return $tag.Device
}

function Copy-TextWithSerialCaution([string]$Text, [bool]$IsSerial, [object]$Device) {
if (-not $Text) { return}
[System.Windows.Forms.Clipboard]::SetText($Text)
if ($IsSerial -and $Device -and $Device.SerialConfidence -in @('Low', 'None')) {
$script:TsStatus.Text = '注意: 個体識別不可のシリアルをコピーしました (信頼度: ' + $Device.SerialConfidence + ')。許可リスト登録には使用しないでください'
}
else {
$script:TsStatus.Text = 'クリップボードへコピーしました'
}
}

$miCopyVid.Add_Click({ $d = Get-SelectedDevice; if ($d) { Copy-TextWithSerialCaution $d.VendorId $false $d}})
$miCopyPid.Add_Click({ $d = Get-SelectedDevice; if ($d) { Copy-TextWithSerialCaution $d.ProductId $false $d}})
$miCopySerial.Add_Click({ $d = Get-SelectedDevice; if ($d) { Copy-TextWithSerialCaution $d.DeviceSerial $true $d}})
$miCopyInst.Add_Click({ $d = Get-SelectedDevice; if ($d) { Copy-TextWithSerialCaution $d.UsbInstanceId $false $d}})
$miCopySet.Add_Click({
$d = Get-SelectedDevice
if ($d) { Copy-TextWithSerialCaution ('VID={0} / PID={1} / Serial={2}' -f $d.VendorId, $d.ProductId, $d.DeviceSerial) $true $d}
})
$miCopySetTab.Add_Click({
$d = Get-SelectedDevice
if ($d) { Copy-TextWithSerialCaution ("{0}`t{1}`t{2}" -f $d.VendorId, $d.ProductId, $d.DeviceSerial) $true $d}
})
$script:BtnCopy.Add_Click({ $miCopySet.PerformClick()})

# ===========================================================================
# CSV エクスポート (F-08 / 第11章)
# ===========================================================================
$script:BtnCsv.Add_Click({
if (-not $script:Devices -or $script:Devices.Count -eq 0) {
$script:TsStatus.Text = 'エクスポート対象のデータがありません'
return
}
# 出力範囲の選択ダイアログ
$dlg = New-Object System.Windows.Forms.Form
$dlg.Text = 'CSV エクスポート'
$dlg.Size = New-Object System.Drawing.Size(360, 170)
$dlg.StartPosition = 'CenterParent'
$dlg.FormBorderStyle = 'FixedDialog'
$dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false
$rbAllRows = New-Object System.Windows.Forms.RadioButton
$rbAllRows.Text = '現在の表示モードの全件'
$rbAllRows.Location = New-Object System.Drawing.Point(20, 18)
$rbAllRows.AutoSize = $true; $rbAllRows.Checked = $true
$dlg.Controls.Add($rbAllRows)
$rbFiltered = New-Object System.Windows.Forms.RadioButton
$rbFiltered.Text = 'フィルタ適用後の表示分のみ'
$rbFiltered.Location = New-Object System.Drawing.Point(20, 48)
$rbFiltered.AutoSize = $true
$dlg.Controls.Add($rbFiltered)
$btnOk = New-Object System.Windows.Forms.Button
$btnOk.Text = '次へ'
$btnOk.Location = New-Object System.Drawing.Point(150, 92)
$btnOk.DialogResult = 'OK'
$dlg.Controls.Add($btnOk)
$btnCancel = New-Object System.Windows.Forms.Button
$btnCancel.Text = 'キャンセル'
$btnCancel.Location = New-Object System.Drawing.Point(240, 92)
$btnCancel.DialogResult = 'Cancel'
$dlg.Controls.Add($btnCancel)
if ($dlg.ShowDialog($form) -ne 'OK') { return}

$mode = if ($script:RbAll.Checked) { 'AllDevices'} else { 'ExternalOnly'}
$targets = @($script:Devices | Where-Object { $mode -eq 'AllDevices' -or $_.TargetCategory -eq 'ExternalStorage'})
if (-not $rbAllRows.Checked) {
$query = $script:TxtSearch.Text.Trim()
$warnOnly = $script:ChkWarnOnly.Checked
$targets = @($targets | Where-Object {
(-not $warnOnly -or ($_.WarningCodes -and $_.WarningCodes.Count -gt 0)) -and (Test-DeviceMatchesFilter $_ $query)
})
}

$sfd = New-Object System.Windows.Forms.SaveFileDialog
$sfd.Filter = 'CSV ファイル (*.csv)|*.csv'
$sfd.FileName = 'external-storage_{0}_{1}.csv' -f $env:COMPUTERNAME, (Get-Date -Format 'yyyyMMdd-HHmmss')
if ($sfd.ShowDialog($form) -ne 'OK') { return}

try {
Export-DevicesCsv -Devices $targets -Path $sfd.FileName -ViewMode $mode `
-Timestamp (Get-Date -Format 'yyyy-MM-ddTHH:mm:sszzz') -OsVersionText $script:OsVersionText
$script:TsStatus.Text = 'CSV を出力しました: ' + $sfd.FileName
}
catch {
$script:TsStatus.Text = 'CSV 出力に失敗しました: ' + $_.Exception.Message
}
})

# ===========================================================================
# 診断情報 (F-09)
# ===========================================================================
$script:BtnDiag.Add_Click({
$isAdmin = $false
try {
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
$isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
} catch {}
$lines = @(
'OS: ' + $script:OsVersionText,
'PowerShell: ' + $PSVersionTable.PSVersion.ToString(),
'LanguageMode: ' + [string]$ExecutionContext.SessionState.LanguageMode,
'管理者権限: ' + $(if ($isAdmin) { 'あり'} else { 'なし (標準ユーザー)'}),
'WM_DEVICECHANGE 検知: ' + $(if ($script:EventAvailable) { '有効'} else { '無効 (手動再検出 / 低負荷ポーリングで代替)'}),
'',
'--- 取得ログ ---'
)
$lines += @($script:DiagStore.ToArray() | ForEach-Object { [string]$_})
$dlg = New-Object System.Windows.Forms.Form
$dlg.Text = '診断情報'
$dlg.Size = New-Object System.Drawing.Size(680, 420)
$dlg.StartPosition = 'CenterParent'
$tb = New-Object System.Windows.Forms.TextBox
$tb.Multiline = $true
$tb.ReadOnly = $true
$tb.ScrollBars = 'Both'
$tb.Dock = 'Fill'
$tb.Text = ($lines -join "`r`n")
if ($script:MonoFont) { $tb.Font = $script:MonoFont}
$dlg.Controls.Add($tb)
[void]$dlg.ShowDialog($form)
})

# ===========================================================================
# イベント配線
# ===========================================================================
$script:BtnRescan.Add_Click({ $script:FollowupUsed = $false; Start-Scan})
$form.KeyPreview = $true
$form.Add_KeyDown({
param($sender, $e)
if ($e.KeyCode -eq 'F5') { $script:FollowupUsed = $false; Start-Scan; $e.Handled = $true}
})
$script:TxtSearch.Add_TextChanged({ if (-not $script:Scanning) { Render-Grid}})
$script:ChkWarnOnly.Add_CheckedChanged({ if (-not $script:Scanning) { Render-Grid}})
$script:RbExternal.Add_CheckedChanged({ if ($script:RbExternal.Checked -and -not $script:Scanning) { Render-Grid}})
$script:RbAll.Add_CheckedChanged({
if ($script:RbAll.Checked) { Start-Scan} # Step 5 の追加列挙が必要なため再スキャン
})
$form.Add_Shown({ Start-Scan})
$form.Add_FormClosing({
$script:PollTimer.Stop(); $script:DebounceTimer.Stop(); $script:FollowupTimer.Stop(); $script:PollFallbackTimer.Stop()
if ($script:Scanning -and $script:ScanPs) {
$script:CancelFlag.Cancel = $true
try { $script:ScanPs.Stop()} catch {}
}
})

# --- WM_DEVICECHANGE 検知 (第7.4節)。Add-Type 不可環境ではポーリングへ縮退 ---
$script:DeviceWindow = $null
try {
Add-Type -TypeDefinition @'
using System;
using System.Windows.Forms;
public class DeviceChangeEventArgs: EventArgs {
public int EventType { get; private set;}
public DeviceChangeEventArgs(int eventType) { EventType = eventType;}
}
public class DeviceChangeWindow: NativeWindow {
public event EventHandler<DeviceChangeEventArgs> DeviceChanged;
public DeviceChangeWindow(IntPtr handle) { AssignHandle(handle);}
protected override void WndProc(ref Message m) {
if (m.Msg == 0x0219) { // WM_DEVICECHANGE
int ev = m.WParam.ToInt32();
if (ev == 0x8000 || ev == 0x8004 || ev == 0x0007) { // ARRIVAL / REMOVECOMPLETE / DEVNODES_CHANGED
EventHandler<DeviceChangeEventArgs> h = DeviceChanged;
if (h!= null) { h(this, new DeviceChangeEventArgs(ev));}
}
}
base.WndProc(ref m);
}
}
'@ -ErrorAction Stop
$script:DeviceWindow = New-Object DeviceChangeWindow($form.Handle)
$script:DeviceWindow.add_DeviceChanged({
param($sender, $e)
if ($e.EventType -eq 0x8000) { $script:ArrivalPending = $true; $script:FollowupUsed = $false}
$script:DebounceTimer.Stop()
$script:DebounceTimer.Start()
})
$script:EventAvailable = $true
}
catch {
# CLM / AppLocker 等で Add-Type が制限される環境: 手動再検出 + 低負荷ポーリングへ自動縮退 (第7.4節)
$script:EventAvailable = $false
$script:PollFallbackTimer.Start()
[void]$script:DiagStore.Add('WM_DEVICECHANGE 検知を有効化できませんでした (Add-Type 制限の可能性)。低負荷ポーリングへ縮退します')
}

[void]$form.ShowDialog()
