import SwiftUI
import AppKit
import IOKit
#if APPSTORE
import IOKit.usb
#else
import IOUSBHost
#endif
import BCCore

// Reads the activity files (FIT) straight from a Garmin watch connected by USB.
// Newer Garmin watches do not show up as a drive but speak MTP ("Media Transfer Protocol"), which macOS cannot mount.
// This is a small MTP client on top of IOUSBHost. The watch is only READ: nothing on it is changed or deleted.

// what the watch sends is read with bounds: a short or garbled answer gives 0, it never reads beyond the data
private func byte(_ d: Data, _ o: Int) -> Int { o >= 0 && o < d.count ? Int(d[d.startIndex + o]) : 0 }
private func le16(_ d: Data, _ o: Int) -> Int { byte(d, o) | byte(d, o + 1) << 8 }
private func le32(_ d: Data, _ o: Int) -> Int { le16(d, o) | le16(d, o + 2) << 16 }
private func put16(_ v: Int) -> [UInt8] { [UInt8(v & 255), UInt8(v >> 8 & 255)] }
private func put32(_ v: Int) -> [UInt8] { [UInt8(v & 255), UInt8(v >> 8 & 255), UInt8(v >> 16 & 255), UInt8(v >> 24 & 255)] }

enum MTPError: LocalizedError {
    case noDevice
    case busy
    case failed(String)
    var errorDescription: String? {
        switch self {
        case .noDevice: return L("No Garmin device found. Connect it with a USB data cable (not a charging-only cable); on a bike computer wake the screen and choose the USB mode if it asks.\n\n") + GarminVolume.diagnostics()
        case .busy: return L("Another program is using the device (for example “Android File Transfer” or Garmin Express). Quit it and try again.")
        case .failed(let m): return m
        }
    }
}

struct WatchFile: Identifiable {
    let id: Int              // MTP object handle
    let name: String
    let size: Int
    let start: Date?         // from the file name (local time)
    var url: URL? = nil      // device that shows up as a drive (Edge …): the file on that drive
}

final class MTPClient {
#if APPSTORE
    // SANDBOX VERSION: the App Sandbox only allows the old USB interface (IOUSBLib), not IOUSBHost.
    private typealias DevPtr = UnsafeMutablePointer<UnsafeMutablePointer<IOUSBDeviceInterface182>?>
    private typealias IntfPtr = UnsafeMutablePointer<UnsafeMutablePointer<IOUSBInterfaceInterface190>?>
    private var dev: DevPtr?
    private var intf: IntfPtr?
    private var pipeIn: UInt8 = 0
    private var pipeOut: UInt8 = 0
#else
    private var dev: IOUSBHostDevice?
    private var intf: IOUSBHostInterface?
    private var bin: IOUSBHostPipe?
    private var bout: IOUSBHostPipe?
#endif
    private var tid = 0

    /// All work on the USB connection of the watch (reading, sending, closing) runs one after the other on this queue: a second
    /// session opened while the first is still open would never be answered by the watch.
    static let usbQueue = DispatchQueue(label: "garmin.usb", qos: .userInitiated)

    /// "Another program uses the device": the system's code is a negative number as Int32 (0xE00002C5) and a large positive one as UInt32;
    /// both spellings are accepted (converting the negative number to an unsigned type would stop the program).
    static func isExclusiveAccess(_ error: Error) -> Bool {
        let c = (error as NSError).code
        return c == Int(Int32(bitPattern: UInt32(bitPattern: kIOReturnExclusiveAccess))) || c == Int(UInt32(bitPattern: kIOReturnExclusiveAccess))
    }

    /// Is a Garmin device (that is not a drive) connected?
    static func devicePresent() -> Bool {
        let m = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary
        m["IOPropertyMatch"] = ["idVendor": 0x091E]
        var it: io_iterator_t = 0
        IOServiceGetMatchingServices(kIOMainPortDefault, m as CFDictionary, &it)
        let svc = IOIteratorNext(it)
        IOObjectRelease(it)
        if svc != 0 { IOObjectRelease(svc) }
        return svc != 0
    }

#if APPSTORE
    private static func uuid(_ b: [UInt8]) -> CFUUID {
        CFUUIDCreateWithBytes(nil, b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])
    }
    private static let plugInID = uuid([0xC2, 0x44, 0xE8, 0x58, 0x10, 0x9C, 0x11, 0xD4, 0x91, 0xD4, 0x00, 0x50, 0xE4, 0xC6, 0x42, 0x6F])
    private static let deviceType = uuid([0x9d, 0xc7, 0xb7, 0x80, 0x9e, 0xc0, 0x11, 0xD4, 0xa5, 0x4f, 0x00, 0x0a, 0x27, 0x05, 0x28, 0x61])
    private static let interfaceType = uuid([0x2d, 0x97, 0x86, 0xc6, 0x9e, 0xf3, 0x11, 0xD4, 0xad, 0x51, 0x00, 0x0a, 0x27, 0x05, 0x28, 0x61])
    private static let deviceIID = uuid([0x15, 0x2f, 0xc4, 0x96, 0x48, 0x91, 0x11, 0xD5, 0x9d, 0x52, 0x00, 0x0a, 0x27, 0x80, 0x1e, 0x86])      // IOUSBDeviceInterface182
    private static let interfaceIID = uuid([0x8f, 0xdb, 0x84, 0x55, 0x74, 0xa6, 0x11, 0xD6, 0x97, 0xb1, 0x00, 0x30, 0x65, 0xd3, 0x60, 0x8e])   // IOUSBInterfaceInterface190

    /// The COM-style interface of a USB service (device or interface) from the old IOUSBLib.
    private static func queryInterface(_ svc: io_service_t, type: CFUUID, iid: CFUUID) throws -> UnsafeMutableRawPointer {
        var plug: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
        var score: Int32 = 0
        let kr = IOCreatePlugInInterfaceForService(svc, type, plugInID, &plug, &score)
        guard kr == KERN_SUCCESS, let plug, let vt = plug.pointee else {
            if kr == kIOReturnExclusiveAccess { throw MTPError.busy }
            throw MTPError.failed(L("The watch could not be opened: %@", "IOCreatePlugInInterfaceForService \(String(kr, radix: 16))"))
        }
        var raw: LPVOID?
        _ = vt.pointee.QueryInterface(plug, CFUUIDGetUUIDBytes(iid), &raw)
        IODestroyPlugInInterface(plug)
        guard let raw else { throw MTPError.failed(L("The watch could not be opened: %@", "QueryInterface")) }
        return raw
    }

    init() throws {
        let m = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary
        m["IOPropertyMatch"] = ["idVendor": 0x091E]                 // Garmin
        var it: io_iterator_t = 0
        IOServiceGetMatchingServices(kIOMainPortDefault, m as CFDictionary, &it)
        let svc = IOIteratorNext(it)
        IOObjectRelease(it)
        guard svc != 0 else { throw MTPError.noDevice }
        defer { IOObjectRelease(svc) }
        let d = try Self.queryInterface(svc, type: Self.deviceType, iid: Self.deviceIID).assumingMemoryBound(to: UnsafeMutablePointer<IOUSBDeviceInterface182>?.self)
        dev = d
        var kr = d.pointee!.pointee.USBDeviceOpenSeize(d)
        if kr != KERN_SUCCESS { kr = d.pointee!.pointee.USBDeviceOpen(d) }
        guard kr == KERN_SUCCESS else {
            close()
            if kr == kIOReturnExclusiveAccess { throw MTPError.busy }
            throw MTPError.failed(L("The watch could not be opened: %@", "USBDeviceOpen \(String(UInt32(bitPattern: kr), radix: 16))"))
        }
        kr = d.pointee!.pointee.SetConfiguration(d, 1)
        guard kr == KERN_SUCCESS else {
            close()
            throw MTPError.failed(L("The watch could not be opened: %@", "SetConfiguration \(String(UInt32(bitPattern: kr), radix: 16))"))
        }
        // the interface appears a moment after the configuration: the first one with a bulk pipe in each direction
        var req = IOUSBFindInterfaceRequest(bInterfaceClass: 0xFFFF, bInterfaceSubClass: 0xFFFF, bInterfaceProtocol: 0xFFFF, bAlternateSetting: 0xFFFF)
        var found = false
        for _ in 0..<20 where !found {
            var it2: io_iterator_t = 0
            guard d.pointee!.pointee.CreateInterfaceIterator(d, &req, &it2) == KERN_SUCCESS else { usleep(150_000); continue }
            while case let isvc = IOIteratorNext(it2), isvc != 0 {
                defer { IOObjectRelease(isvc) }
                guard let raw = try? Self.queryInterface(isvc, type: Self.interfaceType, iid: Self.interfaceIID) else { continue }
                let i = raw.assumingMemoryBound(to: UnsafeMutablePointer<IOUSBInterfaceInterface190>?.self)
                var ok = i.pointee!.pointee.USBInterfaceOpenSeize(i)
                if ok != KERN_SUCCESS { ok = i.pointee!.pointee.USBInterfaceOpen(i) }
                guard ok == KERN_SUCCESS else { _ = i.pointee!.pointee.Release(i); continue }
                var n: UInt8 = 0
                _ = i.pointee!.pointee.GetNumEndpoints(i, &n)
                var pin: UInt8 = 0, pout: UInt8 = 0
                if n > 0 {
                    for pipe in 1...n {
                        var dir: UInt8 = 0, num: UInt8 = 0, type: UInt8 = 0, interval: UInt8 = 0
                        var maxPacket: UInt16 = 0
                        if i.pointee!.pointee.GetPipeProperties(i, pipe, &dir, &num, &type, &maxPacket, &interval) == KERN_SUCCESS, type == 2 {   // bulk
                            if dir == 1 { pin = pipe } else if dir == 0 { pout = pipe }
                        }
                    }
                }
                if pin != 0 && pout != 0 { intf = i; pipeIn = pin; pipeOut = pout; found = true; break }
                _ = i.pointee!.pointee.USBInterfaceClose(i); _ = i.pointee!.pointee.Release(i)
            }
            IOObjectRelease(it2)
            if !found { usleep(150_000) }
        }
        guard found else { close(); throw MTPError.failed(L("The watch does not offer a file transfer interface.")) }
    }

    func close() {
        if intf != nil { _ = try? transact(0x1003, [1]) }           // CloseSession
        if let i = intf { _ = i.pointee!.pointee.USBInterfaceClose(i); _ = i.pointee!.pointee.Release(i) }
        if let d = dev { _ = d.pointee!.pointee.USBDeviceClose(d); _ = d.pointee!.pointee.Release(d) }
        intf = nil; dev = nil; pipeIn = 0; pipeOut = 0
    }

    private func write(_ bytes: [UInt8]) throws {
        guard let intf, pipeOut != 0 else { throw MTPError.failed("not connected") }
        var data = bytes
        func send() -> IOReturn { data.withUnsafeMutableBytes { intf.pointee!.pointee.WritePipeTO(intf, pipeOut, $0.baseAddress, UInt32(bytes.count), 15_000, 15_000) } }
        var kr = send()
        if kr != KERN_SUCCESS {                                      // a stalled pipe is cleared and the transfer tried once more
            _ = intf.pointee!.pointee.ClearPipeStallBothEnds(intf, pipeOut)
            kr = send()
            if kr != KERN_SUCCESS {
                throw MTPError.failed(L("Sending to the device failed: %@ (%@ %@, %@ bytes).", "WritePipe", "IOKit", "\(String(UInt32(bitPattern: kr), radix: 16))", "\(bytes.count)"))
            }
        }
    }

    private func read(_ size: Int) throws -> Data {
        guard let intf, pipeIn != 0 else { throw MTPError.failed("not connected") }
        var buf = [UInt8](repeating: 0, count: size)
        var n = UInt32(size)
        let kr = buf.withUnsafeMutableBytes { intf.pointee!.pointee.ReadPipeTO(intf, pipeIn, $0.baseAddress, &n, 20_000, 20_000) }
        guard kr == KERN_SUCCESS else {
            _ = intf.pointee!.pointee.ClearPipeStallBothEnds(intf, pipeIn)
            throw MTPError.failed(L("Sending to the device failed: %@ (%@ %@, %@ bytes).", "ReadPipe", "IOKit", "\(String(UInt32(bitPattern: kr), radix: 16))", "\(size)"))
        }
        return Data(buf[0..<Int(n)])
    }

#else
    init() throws {
        let m = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary
        m["IOPropertyMatch"] = ["idVendor": 0x091E]                 // Garmin
        var it: io_iterator_t = 0
        IOServiceGetMatchingServices(kIOMainPortDefault, m as CFDictionary, &it)
        let svc = IOIteratorNext(it)
        IOObjectRelease(it)
        guard svc != 0 else { throw MTPError.noDevice }
        do {
            let d = try IOUSBHostDevice(__ioService: svc, options: [], queue: nil, interestHandler: nil)
            dev = d
            try d.__configure(withValue: 1, matchInterfaces: true)
        } catch {
            dev?.destroy(); dev = nil
            if Self.isExclusiveAccess(error) { throw MTPError.busy }
            throw MTPError.failed(L("The watch could not be opened: %@", "\(error.localizedDescription)"))
        }
        // the interface appears a moment after the configuration
        var isvc: io_service_t = 0
        for _ in 0..<20 {
            let im = IOServiceMatching("IOUSBHostInterface") as NSMutableDictionary
            im["IOPropertyMatch"] = ["idVendor": 0x091E]
            var it2: io_iterator_t = 0
            IOServiceGetMatchingServices(kIOMainPortDefault, im as CFDictionary, &it2)
            isvc = IOIteratorNext(it2)
            IOObjectRelease(it2)
            if isvc != 0 { break }
            usleep(150_000)
        }
        guard isvc != 0 else { throw MTPError.failed(L("The watch does not offer a file transfer interface.")) }
        do {
            let i = try IOUSBHostInterface(__ioService: isvc, options: [], queue: nil, interestHandler: nil)
            intf = i
            bin = try i.copyPipe(withAddress: 0x81)
            bout = try i.copyPipe(withAddress: 0x03)
        } catch {
            intf?.destroy(); dev?.destroy(); intf = nil; dev = nil
            if Self.isExclusiveAccess(error) { throw MTPError.busy }
            throw MTPError.failed(L("The transfer interface of the watch could not be opened: %@", "\(error.localizedDescription)"))
        }
    }

    func close() {
        _ = try? transact(0x1003, [1])           // CloseSession
        intf?.destroy(); dev?.destroy()
        intf = nil; dev = nil; bin = nil; bout = nil
    }

    private func write(_ bytes: [UInt8]) throws {
        guard let bout else { throw MTPError.failed("not connected") }
        let d = NSMutableData(bytes: bytes, length: bytes.count)
        var n = 0
        do { try bout.__sendIORequest(with: d, bytesTransferred: &n, completionTimeout: 15) }
        catch {
            // a stalled pipe (the device refused the last transfer) is cleared and the transfer tried once more
            try? bout.clearStall()
            n = 0
            do { try bout.__sendIORequest(with: d, bytesTransferred: &n, completionTimeout: 15) }
            catch let e2 as NSError {
                throw MTPError.failed(L("Sending to the device failed: %@ (%@ %@, %@ bytes).", "\(e2.localizedDescription)", "\(e2.domain)", "\(e2.code)", "\(bytes.count)"))
            }
        }
    }

    private func read(_ size: Int) throws -> Data {
        guard let bin else { throw MTPError.failed("not connected") }
        let d = NSMutableData(length: size)!
        var n = 0
        try bin.__sendIORequest(with: d, bytesTransferred: &n, completionTimeout: 20)
        return Data(bytes: d.bytes, count: n)
    }

#endif

    /// One MTP transaction: (response code, data payload).
    func transact(_ code: Int, _ params: [Int] = []) throws -> (code: Int, data: Data) {
        tid += 1
        var cmd = put32(12 + params.count * 4) + put16(1) + put16(code) + put32(tid)
        for p in params { cmd += put32(p) }
        try write(cmd)
        var payload = Data()
        func next() throws -> Data { var b = Data(); while b.isEmpty { b = try read(256 * 1024) }; return b }     // a zero-length packet may come first
        var buf = try next()
        var stale = 0
        while true {
            guard buf.count >= 12 else { throw MTPError.failed(L("Unexpected answer from the watch (%@ bytes).", "\(buf.count)")) }
            let len = le32(buf, 0), type = le16(buf, 4), rc = le16(buf, 6)
            // an answer to an earlier request (left over from a transfer that was interrupted) is dropped
            if le32(buf, 8) != tid, stale < 8 { stale += 1; buf = try next(); continue }
            if type == 2 {
                payload.append(buf.subdata(in: (buf.startIndex + 12)..<(buf.startIndex + max(12, min(buf.count, len == 0xFFFF_FFFF ? buf.count : len)))))
                var total = buf.count
                while len != 0xFFFF_FFFF, total < len {
                    let more = try read(256 * 1024)
                    if more.isEmpty { continue }
                    payload.append(more.prefix(len - total))
                    total += more.count
                }
                buf = try next()
                continue
            }
            guard type == 3 else { throw MTPError.failed(L("Unexpected message type %@ from the watch.", "\(type)")) }
            return (rc, payload)
        }
    }

    func openSession() throws {
        var r = try transact(0x1002, [1])
        if r.code != 0x2001 && r.code != 0x201E {
            // a session left open by an interrupted transfer: close it and ask again once
            _ = try? transact(0x1003, [1])
            r = try transact(0x1002, [1])
        }
        if r.code != 0x2001 && r.code != 0x201E { throw MTPError.failed(L("The watch refused the session (code %@).", "\(String(r.code, radix: 16))")) }   // OK or SessionAlreadyOpen
    }

    func storageIDs() throws -> [Int] {
        let d = try transact(0x1004).data
        guard d.count >= 4 else { return [] }
        return (0..<min(le32(d, 0), (d.count - 4) / 4)).map { le32(d, 4 + $0 * 4) }
    }

    struct Entry { let handle: Int; let name: String; let isFolder: Bool; let size: Int }

    private func ptpString(_ d: Data, _ o: inout Int) -> String {
        guard o < d.count else { return "" }
        let n = Int(d[d.startIndex + o]); o += 1
        var u: [UInt16] = []
        for i in 0..<n where o + i * 2 + 1 < d.count { u.append(UInt16(d[d.startIndex + o + i * 2]) | UInt16(d[d.startIndex + o + i * 2 + 1]) << 8) }
        o += n * 2
        if u.last == 0 { u.removeLast() }
        return String(decoding: u, as: UTF16.self)
    }

    /// Objects directly inside a folder (parent 0xFFFFFFFF = the root of the storage).
    func children(storage: Int, parent: Int, progress: ((Int, Int) -> Void)? = nil) throws -> [Entry] {
        let kids = try transact(0x1007, [storage, 0, parent]).data
        guard kids.count >= 4 else { return [] }
        let c = min(le32(kids, 0), (kids.count - 4) / 4)
        var out: [Entry] = []
        for i in 0..<c {
            let h = le32(kids, 4 + i * 4)
            let r = try transact(0x1008, [h])
            guard r.code == 0x2001, r.data.count > 53 else { continue }
            var off = 52
            let name = ptpString(r.data, &off)
            out.append(Entry(handle: h, name: name, isFolder: le16(r.data, 4) == 0x3001, size: le32(r.data, 8)))
            if i % 20 == 0 { progress?(i, c) }
        }
        return out
    }

    func download(_ handle: Int) throws -> Data {
        let r = try transact(0x1009, [handle])
        guard r.code == 0x2001 else { throw MTPError.failed(L("The watch could not deliver the file (code %@).", "\(String(r.code, radix: 16))")) }
        return r.data
    }

    /// Sends a new file into a folder of the device (never replaces or deletes anything).
    func upload(name: String, data: Data, storage: Int, parent: Int) throws {
        // 1. SendObjectInfo: the description of the new object
        var info: [UInt8] = []
        info += put32(storage) + put16(0x3000) + put16(0) + put32(data.count)       // storage, format (undefined), protection, size
        info += put16(0) + put32(0) + put32(0) + put32(0)                            // thumbnail: none
        info += put32(0) + put32(0) + put32(0)                                       // image size / depth: none
        info += put32(parent) + put16(0) + put32(0) + put32(0)                       // parent, association, sequence
        let u = Array(name.utf16) + [0]
        info.append(UInt8(u.count))
        for c in u { info += put16(Int(c)) }
        info += [0, 0, 0]                                                            // capture date, modification date, keywords: empty strings
        let r = try transactSend(0x100C, [storage, parent], Data(info))
        guard r == 0x2001 else { throw MTPError.failed(L("The device did not accept “%@” (code %@).", "\(name)", "\(String(r, radix: 16))") ) }
        // 2. SendObject: the contents
        let r2 = try transactSend(0x100D, [], data)
        guard r2 == 0x2001 else { throw MTPError.failed(L("The device did not take the contents of “%@” (code %@).", "\(name)", "\(String(r2, radix: 16))") ) }
    }

    /// One MTP transaction with a data phase to the device; returns the response code.
    private func transactSend(_ code: Int, _ params: [Int], _ payload: Data) throws -> Int {
        tid += 1
        var cmd = put32(12 + params.count * 4) + put16(1) + put16(code) + put32(tid)
        for p in params { cmd += put32(p) }
        try write(cmd)
        // the header of the data container goes out on its own, then the contents: Garmin devices do not answer when both come in one transfer
        try write(put32(12 + payload.count) + put16(2) + put16(code) + put32(tid))
        var off = 0
        while off < payload.count {
            let n = min(64 * 1024, payload.count - off)
            try write([UInt8](payload.subdata(in: (payload.startIndex + off)..<(payload.startIndex + off + n))))
            off += n
        }
        if payload.count > 0, payload.count % 512 == 0 { try write([]) }       // a transfer that ends exactly on a packet boundary needs an empty packet
        let b = try readResponse()
        return b
    }

    private func readResponse() throws -> Int {
        var buf = Data()
        while buf.isEmpty { buf = try read(256 * 1024) }
        guard buf.count >= 12 else { throw MTPError.failed(L("Unexpected answer from the device.")) }
        // (a response to a send has no data phase)
        return le16(buf, 6)
    }

    /// Finds the folder GARMIN/Activity on one of the storages: (storage, handle of Activity).
    /// Finds GARMIN/NewFiles (where the device picks up new courses): (storage, handle).
    func findNewFilesFolder() throws -> (Int, Int)? {
        for sid in try storageIDs() {
            guard let g = try children(storage: sid, parent: 0xFFFF_FFFF).first(where: { $0.isFolder && $0.name.uppercased() == "GARMIN" }) else { continue }
            if let a = try children(storage: sid, parent: g.handle).first(where: { $0.isFolder && $0.name.lowercased() == "newfiles" }) { return (sid, a.handle) }
        }
        return nil
    }

    /// What the device shows at its top level (for the message when the expected folders are missing).
    func describeRoot() -> String {
        var out: [String] = []
        for sid in (try? storageIDs()) ?? [] {
            let top = (try? children(storage: sid, parent: 0xFFFF_FFFF)) ?? []
            out.append("Storage \(sid): " + (top.isEmpty ? "(empty)" : top.map { $0.name }.joined(separator: ", ")))
            if let g = top.first(where: { $0.isFolder && $0.name.uppercased() == "GARMIN" }) {
                out.append("GARMIN: " + ((try? children(storage: sid, parent: g.handle)) ?? []).map { $0.name }.joined(separator: ", "))
            }
        }
        return out.joined(separator: "\n")
    }

    func findActivityFolder() throws -> (Int, Int)? {
        for sid in try storageIDs() {
            guard let g = try children(storage: sid, parent: 0xFFFF_FFFF).first(where: { $0.isFolder && $0.name.uppercased() == "GARMIN" }) else { continue }
            if let a = try children(storage: sid, parent: g.handle).first(where: { $0.isFolder && ["activity", "activities"].contains($0.name.lowercased()) }) { return (sid, a.handle) }
        }
        return nil
    }
}

// MARK: Session (all USB work runs on one background queue)

@MainActor
final class WatchSession: ObservableObject {
    enum Phase: Equatable { case idle, working(String), ready, failed(String), busy }
    @Published var phase: Phase = .idle
    @Published var files: [WatchFile] = []
    @Published var volume: GarminVolume?            // device that shows up as a drive (Edge …)
    private let queue = MTPClient.usbQueue
    private var client: MTPClient?
    private var storage = 0

    private func run<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            queue.async { do { cont.resume(returning: try work()) } catch { cont.resume(throwing: error) } }
        }
    }

    nonisolated static func startDate(_ name: String) -> Date? {
        // "2026-11-13-07-01-09.fit": local time of the watch
        let n = name.split(whereSeparator: { "-.".contains($0) }).compactMap { Int($0) }
        guard n.count >= 6 else { return nil }
        var c = DateComponents(); c.year = n[0]; c.month = n[1]; c.day = n[2]; c.hour = n[3]; c.minute = n[4]; c.second = n[5]
        return Calendar.current.date(from: c)
    }

    func connect() async {
        phase = .working(L("Looking for the device …"))
        // a device that shows up as a drive (Edge bike computers): read the files straight from it
        if let v = GarminVolume.find().first(where: { $0.activityFolder != nil }) {
            volume = v
            files = v.activities()
            phase = .ready
            return
        }
        volume = nil
        do {
            let (list, sid): ([WatchFile], Int) = try await run { [self] in
                client?.close(); client = nil
                let c = try MTPClient()
                client = c
                try c.openSession()
                guard let (sid, act) = try c.findActivityFolder() else { throw MTPError.failed(L("The folder GARMIN/Activity (or Activities) was not found on the device.\n\n") + c.describeRoot()) }
                let entries = try c.children(storage: sid, parent: act)
                let files = entries.filter { !$0.isFolder && $0.name.lowercased().hasSuffix(".fit") }
                    .map { WatchFile(id: $0.handle, name: $0.name, size: $0.size, start: Self.startDate($0.name)) }
                    .sorted { $0.name > $1.name }
                return (files, sid)
            }
            storage = sid
            files = list
            phase = .ready
        } catch MTPError.busy {
            phase = .busy
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    func fetch(_ f: WatchFile) async throws -> Data {
        if let u = f.url { return try Data(contentsOf: u) }
        return try await run { [self] in
            guard let c = client else { throw MTPError.failed(L("The watch is not connected.")) }
            return try c.download(f.id)
        }
    }

    func close() {
        queue.async { [self] in client?.close(); client = nil }          // on the USB queue: after a connection still being made
    }
}

// MARK: Sheet

struct GarminImportSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var session = WatchSession()
    @StateObject private var state = ImportState()

    final class ImportState: ObservableObject {
        @Published var onDisk: Set<String> = []
        @Published var chosen: Set<Int> = []
        @Published var year = 0
        @Published var onlyMissing = false
        @Published var status = ""
        @Published var busy = false
    }

    private var target: URL { model.rootURL.appendingPathComponent("Garmin", isDirectory: true) }
    private func yearOf(_ f: WatchFile) -> Int? { f.start.map { Calendar.current.component(.year, from: $0) } }
    private var years: [Int] { Array(Set(session.files.compactMap(yearOf))).sorted(by: >) }
    private var inYear: [WatchFile] { state.year == 0 ? session.files : session.files.filter { yearOf($0) == state.year } }
    private var chosenShown: [WatchFile] { shown.filter { state.chosen.contains($0.id) } }
    private var shown: [WatchFile] { state.onlyMissing ? inYear.filter { !state.onDisk.contains($0.name.lowercased()) } : inYear }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(session.volume.map { L("Import from %@", "\($0.title)") } ?? L("Import from Garmin Device")).font(.title3.bold())
            switch session.phase {
            case .idle, .working:
                HStack { ProgressView().controlSize(.small); Text(workingText) }
                Text("The device is only read; nothing on it is changed or deleted.").font(.caption).foregroundStyle(.secondary)
            case .busy:
                Text("Another program is using the watch.").font(.headline)
                Text("Programs such as “Android File Transfer” or Garmin Express keep the watch for themselves. Quit them and try again.").foregroundStyle(.secondary)
                if let app = otherApp { Button(L("Quit “%@” and Try Again", "\(app.localizedName ?? "that program")")) { app.terminate(); retry(after: 1.5) } }
                Button("Try Again") { retry(after: 0) }
            case .failed(let msg):
                Text(msg).foregroundStyle(.red)
                Button("Try Again") { retry(after: 0) }
            case .ready:
                list
            }
            if session.phase != .ready { HStack { Spacer(); Button("Close") { close() }.keyboardShortcut(.cancelAction) } }
        }
        .padding(18)
        .frame(width: 640, height: session.phase == .ready ? 560 : 240)
        .task { await start() }
        .onDisappear { session.close() }              // the dialog was closed or changed to "send": the watch is released
    }

    private var workingText: String { if case .working(let t) = session.phase { return t }; return L("Looking for the device …") }

    private var otherApp: NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first { ($0.localizedName ?? "").localizedCaseInsensitiveContains("Android File Transfer") }
    }

    private func close() { session.close(); dismiss() }

    private func retry(after: Double) {
        Task { try? await Task.sleep(nanoseconds: UInt64(after * 1e9)); await start() }
    }

    @ViewBuilder private var list: some View {
        HStack {
            Picker("Year", selection: $state.year) {
                Text("All years").tag(0)
                ForEach(years, id: \.self) { Text(String($0)).tag($0) }
            }.pickerStyle(.menu).fixedSize()
            Spacer()
            Toggle("Only missing", isOn: $state.onlyMissing).toggleStyle(.checkbox)
        }
        Text(L("%@ activities on the device, %@ not yet in your folders", "\(inYear.count)", "\(inYear.filter { !state.onDisk.contains($0.name.lowercased()) }.count)"))
            .font(.callout).foregroundStyle(.secondary)
        List {
            ForEach(shown) { f in
                let here = state.onDisk.contains(f.name.lowercased())
                HStack(spacing: 8) {
                    Toggle("", isOn: Binding(get: { state.chosen.contains(f.id) }, set: { if $0 { state.chosen.insert(f.id) } else { state.chosen.remove(f.id) } }))
                        .labelsHidden().toggleStyle(.checkbox)
                    Text(f.start.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? f.name)
                    Text(f.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: Int64(f.size), countStyle: .file)).font(.caption).foregroundStyle(.secondary).frame(width: 70, alignment: .trailing)
                    Text(here ? L("on disk") : "missing").font(.caption.bold()).foregroundStyle(here ? Color.secondary : Color.orange).frame(width: 52, alignment: .trailing)
                }
                .listRowBackground(here ? nil : Color.orange.opacity(0.12))
            }
        }
        .border(Color.secondary.opacity(0.3))
        HStack {
            Button(state.year == 0 ? L("Select Missing") : L("Select Missing from ") + String(state.year)) { state.chosen = Set(inYear.filter { !state.onDisk.contains($0.name.lowercased()) }.map(\.id)) }
            Button("Select None") { state.chosen = [] }
            Spacer()
            Text(L("Into: %@/Garmin", "\(model.rootURL.lastPathComponent)")).font(.caption).foregroundStyle(.secondary)
        }
        if !state.status.isEmpty { Text(state.status).font(.caption).foregroundStyle(.secondary) }
        HStack {
            Spacer()
            Button("Close") { close() }.keyboardShortcut(.cancelAction)
            Button((chosenShown.count == 1 ? L("Download 1 Activity") : L("Download %@ Activities", "\(chosenShown.count)"))) { Task { await download() } }
                .keyboardShortcut(.defaultAction).disabled(chosenShown.isEmpty || state.busy)
        }
    }

    private func start() async {
        let root = model.rootURL
        async let names = Task.detached(priority: .userInitiated) { Self.localFITNames(root) }.value
        await session.connect()
        state.onDisk = await names
        state.chosen = Set(session.files.filter { !state.onDisk.contains($0.name.lowercased()) }.map(\.id))
    }

    /// File names of all FIT files below the root folder (lower case).
    private static func localFITNames(_ root: URL) -> Set<String> {
        var out = Set<String>()
        guard let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return out }
        for case let u as URL in en where u.pathExtension.lowercased() == "fit" { out.insert(u.lastPathComponent.lowercased()) }
        return out
    }

    private func download() async {
        state.busy = true
        defer { state.busy = false }
        try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let todo = chosenShown            // only what the list shows right now (year and filter)
        var done = 0, failed = 0
        for f in todo {
            state.status = L("Downloading %@ of %@: %@", "\(done + failed + 1)", "\(todo.count)", "\(f.name)")
            do {
                let data = try await session.fetch(f)
                // the name comes from the watch: it must stay a plain file name inside the target folder
                var safe = f.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
                while safe.hasPrefix(".") { safe.removeFirst() }
                if safe.isEmpty { safe = "Activity \(f.id).fit" }
                var url = target.appendingPathComponent(safe)
                var n = 2
                while FileManager.default.fileExists(atPath: url.path) { url = target.appendingPathComponent((safe as NSString).deletingPathExtension + " \(n).fit"); n += 1 }
                try data.write(to: url, options: .atomic)
                if let d = f.start { try? FileManager.default.setAttributes([.modificationDate: d, .creationDate: d], ofItemAtPath: url.path) }
                state.onDisk.insert(f.name.lowercased()); state.chosen.remove(f.id)
                done += 1
            } catch { failed += 1; if failed >= 3 && done == 0 { break } }
        }
        state.status = L("%@ downloaded into “%@”", "\(done)", "\(target.lastPathComponent)") + (failed > 0 ? L(", %@ failed.", "\(failed)") : ".")
        model.reloadTree()
    }
}

/// Sheet and menu notification for the Garmin watch import.
struct GarminHook: ViewModifier {
    @EnvironmentObject var model: AppModel
    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $model.showGarminImport) { GarminDialog().environmentObject(model) }
            .onReceive(model.menuEvents(.garminImport)) { _ in model.garminSendMode = false; model.showGarminImport = true }
            .onReceive(model.menuEvents(.garminSend)) { _ in model.sendToGarmin() }
    }
}

extension Notification.Name { static let garminImport = Notification.Name("garminImport") }
