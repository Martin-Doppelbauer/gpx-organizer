import Foundation
import QuartzCore

/// 3Dconnexion SpaceMouse for the 3D view. The program talks to the driver's client library (3DxWare), which is loaded at run time:
/// without the driver nothing happens. Not part of the App Store version (its sandbox does not allow the library).
final class SpaceMouse {
    static let shared = SpaceMouse()

    /// Axes of the device, each about -1 … 1 after the dead zone and a gentle response curve: x right, y pull back (push forward is negative),
    /// z down (lifting is negative), rx tilt forward, ry tilt sideways, rz twist; dt is the time since the last message in seconds.
    var onMotion: ((_ x: Double, _ y: Double, _ z: Double, _ rx: Double, _ ry: Double, _ rz: Double, _ dt: Double) -> Void)?
    /// A button of the device was pressed (1, 2, …).
    var onButton: ((Int) -> Void)?

#if !APPSTORE
    private typealias MessageProc = @convention(c) (UInt32, UInt32, UnsafeMutableRawPointer?) -> Void
    private typealias DeviceProc = @convention(c) (UInt32) -> Void
    private typealias SetHandlersFn = @convention(c) (MessageProc?, DeviceProc?, DeviceProc?, Bool) -> Int16
    private typealias RegisterFn = @convention(c) (UInt32, UnsafeMutablePointer<UInt8>?, UInt16, UInt32) -> UInt16
    private typealias UnregisterFn = @convention(c) (UInt16) -> Void
    private typealias CleanupFn = @convention(c) () -> Void

    private var lib: UnsafeMutableRawPointer?
    private var clientID: UInt16 = 0
    private var unregisterFn: UnregisterFn?
    private var cleanupFn: CleanupFn?
    private var lastTime = CACurrentMediaTime()
    private var lastButtons: UInt32 = 0
    private var logged = 0

    /// Diagnostic log, only with `defaults write org.gpxorganizer.GPXOrganizer spaceMouseLog -bool YES`: /tmp/gpx-spacemouse.log
    private func log(_ text: String) {
        guard UserDefaults.standard.bool(forKey: "spaceMouseLog") else { return }
        let line = "\(Date()) \(text)\n"
        if let h = FileHandle(forWritingAtPath: "/tmp/gpx-spacemouse.log") { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? line.write(toFile: "/tmp/gpx-spacemouse.log", atomically: false, encoding: .utf8) }
    }

    var isActive: Bool { clientID != 0 }

    func start() {
        guard clientID == 0 else { return }
        log("start")
        if lib == nil { lib = dlopen("/Library/Frameworks/3DconnexionClient.framework/3DconnexionClient", RTLD_LAZY) }
        guard let lib, let a = dlsym(lib, "SetConnexionHandlers"), let b = dlsym(lib, "RegisterConnexionClient"),
              let c = dlsym(lib, "UnregisterConnexionClient"), let d = dlsym(lib, "CleanupConnexionHandlers") else {
            log("library or symbols missing: \(String(cString: dlerror()))"); return
        }
        let setHandlers = unsafeBitCast(a, to: SetHandlersFn.self)
        let register = unsafeBitCast(b, to: RegisterFn.self)
        unregisterFn = unsafeBitCast(c, to: UnregisterFn.self)
        cleanupFn = unsafeBitCast(d, to: CleanupFn.self)
        let r = setHandlers({ _, type, arg in SpaceMouse.shared.handle(type, arg) },
                            { pid in SpaceMouse.shared.log("device added \(pid)") }, { pid in SpaceMouse.shared.log("device removed \(pid)") }, false)
        log("SetConnexionHandlers -> \(r)")
        var name: [UInt8] = [13] + Array("GPX Organizer".utf8)               // Pascal string
        clientID = name.withUnsafeMutableBufferPointer { register(0x2A2A2A2A, $0.baseAddress, 1, 0x3FFF) }   // wildcard signature, take over, all axes and 8 buttons
        log("RegisterConnexionClient -> \(clientID)")
        lastTime = CACurrentMediaTime(); lastButtons = 0
    }

    func stop() {
        guard clientID != 0 else { return }
        unregisterFn?(clientID); clientID = 0
        cleanupFn?()
    }

    /// The message is a `ConnexionDeviceState` (packed to 2 bytes): command at 4, axes (6 × Int16) at 30, buttons (UInt32) at 44.
    private func handle(_ type: UInt32, _ arg: UnsafeMutableRawPointer?) {
        if logged < 8 { logged += 1; log("message type \(String(type, radix: 16)) command \(arg.map { String($0.loadUnaligned(fromByteOffset: 4, as: UInt16.self)) } ?? "-")") }
        guard type == 0x33645352, let arg else { return }            // '3dSR'
        let command = arg.loadUnaligned(fromByteOffset: 4, as: UInt16.self)
        if command == 3 {                                            // axes
            var v = [Double](repeating: 0, count: 6)
            for i in 0..<6 {
                let raw = Double(arg.loadUnaligned(fromByteOffset: 30 + 2 * i, as: Int16.self)) / 350
                let a = abs(raw)
                v[i] = a < 0.04 ? 0 : (raw < 0 ? -1 : 1) * pow(min(a, 1.5), 1.5)
            }
            if logged < 400, v.contains(where: { $0 != 0 }) {
                logged += 1
                let raws = (0..<6).map { arg.loadUnaligned(fromByteOffset: 30 + 2 * $0, as: Int16.self) }
                log("axes raw \(raws) -> \(v.map { String(format: "%.2f", $0) }) handler \(onMotion == nil ? "NIL" : "set")")
            }
            let now = CACurrentMediaTime()
            let dt = min(0.05, max(0.001, now - lastTime)); lastTime = now
            DispatchQueue.main.async { [weak self] in self?.onMotion?(v[0], v[1], v[2], v[3], v[4], v[5], dt) }
        } else if command == 2 {                                     // buttons
            let b = arg.loadUnaligned(fromByteOffset: 44, as: UInt32.self)
            let pressed = b & ~lastButtons; lastButtons = b
            for i in 0..<8 where pressed & (1 << UInt32(i)) != 0 { DispatchQueue.main.async { [weak self] in self?.onButton?(i + 1) } }
        }
    }
#else
    func start() {}
    func stop() {}
#endif
}
