//
//  DiskArbitrationObserver.swift
//  設計書 第8.3節 (イベント検知) の実装。
//  - DiskArbitration の Appeared / Disappeared / DescriptionChanged コールバック
//  - IOKit の IOUSBHostDevice マッチング通知 (ストレージ未認識の USB デバイス検知用)
//  - 連続発火を 400ms デバウンスで集約してから再スキャンを要求する (第10.3節)
//

import Foundation
import IOKit
import DiskArbitration

// MARK: - C コールバック (コンテキスト経由で Observer 本体へ委譲)

private func daAppearedCallback(disk: DADisk, context: UnsafeMutableRawPointer?) {
    guard let context = context else { return }
    Unmanaged<DiskArbitrationObserver>.fromOpaque(context).takeUnretainedValue().noteChange()
}

private func daDisappearedCallback(disk: DADisk, context: UnsafeMutableRawPointer?) {
    guard let context = context else { return }
    Unmanaged<DiskArbitrationObserver>.fromOpaque(context).takeUnretainedValue().noteChange()
}

private func daDescriptionChangedCallback(disk: DADisk, keys: CFArray, context: UnsafeMutableRawPointer?) {
    guard let context = context else { return }
    Unmanaged<DiskArbitrationObserver>.fromOpaque(context).takeUnretainedValue().noteChange()
}

private func ioMatchingCallback(context: UnsafeMutableRawPointer?, iterator: io_iterator_t) {
    // 通知を再武装させるためイテレータを必ず読み切る
    while true {
        let obj = IOIteratorNext(iterator)
        if obj == 0 { break }
        IOObjectRelease(obj)
    }
    guard let context = context else { return }
    Unmanaged<DiskArbitrationObserver>.fromOpaque(context).takeUnretainedValue().noteChange()
}

// MARK: - Observer 本体

final class DiskArbitrationObserver {
    /// デバウンス後に呼ばれる再スキャン要求ハンドラ
    var onChange: (() -> Void)?

    private var daSession: DASession?
    private var notifyPort: IONotificationPortRef?
    private var matchedIterator: io_iterator_t = 0
    private var terminatedIterator: io_iterator_t = 0
    private let debounceQueue = DispatchQueue(label: "jp.local.usbstorageviewer.debounce")
    private var pendingWork: DispatchWorkItem?

    func start() {
        let context = Unmanaged.passUnretained(self).toOpaque()

        // DiskArbitration コールバック (専用キューへセッションを接続)
        if let session = DASessionCreate(kCFAllocatorDefault) {
            daSession = session
            DASessionSetDispatchQueue(session, debounceQueue)
            DARegisterDiskAppearedCallback(session, nil, daAppearedCallback, context)
            DARegisterDiskDisappearedCallback(session, nil, daDisappearedCallback, context)
            DARegisterDiskDescriptionChangedCallback(session, nil, daDescriptionChangedCallback, context)
        }

        // IOKit: IOUSBHostDevice の出現 / 消滅通知 (全デバイス表示モードと故障デバイス検知用)
        if let port = IONotificationPortCreate(kIOMainPortDefault) {
            notifyPort = port
            IONotificationPortSetDispatchQueue(port, debounceQueue)
            IOServiceAddMatchingNotification(
                port, kIOMatchedNotification, IOServiceMatching("IOUSBHostDevice"),
                ioMatchingCallback, context, &matchedIterator)
            drain(matchedIterator)
            IOServiceAddMatchingNotification(
                port, kIOTerminatedNotification, IOServiceMatching("IOUSBHostDevice"),
                ioMatchingCallback, context, &terminatedIterator)
            drain(terminatedIterator)
        }
    }

    func stop() {
        pendingWork?.cancel()
        if matchedIterator != 0 { IOObjectRelease(matchedIterator); matchedIterator = 0 }
        if terminatedIterator != 0 { IOObjectRelease(terminatedIterator); terminatedIterator = 0 }
        if let port = notifyPort {
            IONotificationPortDestroy(port)
            notifyPort = nil
        }
        daSession = nil
    }

    private func drain(_ iterator: io_iterator_t) {
        while true {
            let obj = IOIteratorNext(iterator)
            if obj == 0 { break }
            IOObjectRelease(obj)
        }
    }

    /// コールバックからの変更通知 (デバウンス 400ms で集約。第10.3節)
    func noteChange() {
        pendingWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            DispatchQueue.main.async {
                self?.onChange?()
            }
        }
        pendingWork = work
        debounceQueue.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    deinit { stop() }
}
