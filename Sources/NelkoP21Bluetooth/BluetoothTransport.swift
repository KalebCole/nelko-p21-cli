import Foundation
import IOBluetooth
import NelkoP21Core

public final class BluetoothTransport: Transport {
    private var devices: [String: IOBluetoothDevice] = [:]

    public init() {}

    public var isAvailable: Bool {
        NSClassFromString("IOBluetoothDevice") != nil && NSClassFromString("IOBluetoothRFCOMMChannel") != nil
    }

    public func pairedDevices() -> [Device] {
        devices.removeAll()
        return (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []).compactMap { device in
            guard let address = device.addressString,
                  let target = Device(name: device.name ?? "(unnamed)", address: address) else { return nil }
            devices[target.id] = device
            return target
        }
    }

    public func isOpenBlocked(_ target: Device) -> Bool {
        // macOS may keep the underlying ACL link up after closing the RFCOMM channel.
        devices[target.id]?.isConnected() ?? false
    }

    public func open(_ target: Device) throws -> any Session {
        guard let device = devices[target.id] else { throw TransportFailure.open }
        let session = BluetoothSession()
        var channel: IOBluetoothRFCOMMChannel?
        let status = device.openRFCOMMChannelSync(&channel, withChannelID: 1, delegate: session)
        guard status == kIOReturnSuccess, let channel, channel.isOpen(), channel.getMTU() > 0 else {
            if let channel {
                _ = channel.setDelegate(nil)
                if channel.isOpen() { _ = channel.close() }
            }
            if UInt32(bitPattern: status) == 0xe00002bc { throw TransportFailure.busy }
            throw TransportFailure.open
        }
        session.channel = channel
        return session
    }
}

private final class BluetoothSession: NSObject, Session, IOBluetoothRFCOMMChannelDelegate {
    var channel: IOBluetoothRFCOMMChannel?
    private let lock = NSLock()
    private var pending = Data()
    private var firstByteAt: TimeInterval?
    private var truncated = false
    private var closed = false

    var mtu: Int {
        guard let channel, channel.isOpen() else { return 0 }
        return Int(channel.getMTU())
    }

    func write(_ data: Data) throws {
        guard let channel, channel.isOpen(), let length = UInt16(exactly: data.count), length > 0 else {
            throw TransportFailure.write
        }
        var copy = data
        let status = copy.withUnsafeMutableBytes { channel.writeSync($0.baseAddress, length: length) }
        guard status == kIOReturnSuccess else { throw TransportFailure.write }
    }

    func readResponse(deadline window: ResponseWindow) -> Response {
        var end: TimeInterval?
        while true {
            let now = ProcessInfo.processInfo.systemUptime
            lock.lock()
            let arrivedInTime = firstByteAt.map { $0 <= window.deadline } ?? false
            if arrivedInTime, end == nil {
                end = min(window.deadline, now) + window.trailingGrace
            }
            let until = end ?? window.deadline
            if now >= until || closed || pending.count > window.byteLimit || truncated {
                let reply = arrivedInTime
                    ? Response(Data(pending.prefix(window.byteLimit)),
                               truncated: truncated || pending.count > window.byteLimit)
                    : Response(Data())
                pending.removeAll(keepingCapacity: true)
                firstByteAt = nil
                truncated = false
                lock.unlock()
                return reply
            }
            lock.unlock()
            let step = min(0.01, until - now)
            // IOBluetooth schedules delegate callbacks on the run loop used to open the channel.
            // If that run loop has no sources, sleep briefly instead of spinning.
            if !RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: step)) {
                Thread.sleep(forTimeInterval: step)
            }
        }
    }

    func rfcommChannelData(_ rfcommChannel: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!,
                           length dataLength: Int) {
        guard let dataPointer, dataLength > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        if firstByteAt == nil { firstByteAt = ProcessInfo.processInfo.systemUptime }
        let count = min(dataLength, 4096 - pending.count)
        if count > 0 { pending.append(dataPointer.assumingMemoryBound(to: UInt8.self), count: count) }
        truncated = truncated || count < dataLength
    }

    func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel!) {
        lock.lock()
        closed = true
        lock.unlock()
    }

    func close() {
        guard let channel else { return }
        self.channel = nil
        _ = channel.setDelegate(nil)
        if channel.isOpen() { _ = channel.close() }
    }
}
