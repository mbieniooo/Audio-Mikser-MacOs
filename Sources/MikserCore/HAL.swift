import Foundation
import CoreAudio

/// Thin, typed readers over the Core Audio HAL property API.
public enum HAL {
    public static let system = AudioObjectID(kAudioObjectSystemObject)

    public static func address(_ selector: AudioObjectPropertySelector,
                               scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                               element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    @discardableResult
    public static func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                               scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                               into value: inout T) -> OSStatus {
        var addr = address(selector, scope: scope)
        var size = UInt32(MemoryLayout<T>.size)
        return withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0) }
    }

    public static func readUInt32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                  scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var v: UInt32 = 0
        return read(object, selector, scope: scope, into: &v) == noErr ? v : nil
    }

    public static func readFloat64(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                   scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> Double? {
        var v: Float64 = 0
        return read(object, selector, scope: scope, into: &v) == noErr ? v : nil
    }

    public static func readObjectID(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> AudioObjectID? {
        var v = AudioObjectID(kAudioObjectUnknown)
        guard read(object, selector, into: &v) == noErr, v != kAudioObjectUnknown else { return nil }
        return v
    }

    public static func readString(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                  scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> String? {
        var addr = address(selector, scope: scope)
        var value: Unmanaged<CFString>? = nil
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0) }
        guard status == noErr, let s = value?.takeRetainedValue() as String? else { return nil }
        return s.isEmpty ? nil : s
    }

    public static func readObjectIDs(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [AudioObjectID]? {
        var addr = address(selector)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr else { return nil }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var list = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &list) == noErr else { return nil }
        return Array(list.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    public static func readASBD(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                scope: AudioObjectPropertyScope) -> AudioStreamBasicDescription? {
        var v = AudioStreamBasicDescription()
        return read(object, selector, scope: scope, into: &v) == noErr ? v : nil
    }

    // MARK: devices

    public static func defaultOutputDevice() -> AudioObjectID? { readObjectID(system, kAudioHardwarePropertyDefaultOutputDevice) }
    public static func deviceUID(_ device: AudioObjectID) -> String? { readString(device, kAudioDevicePropertyDeviceUID) }
    public static func deviceName(_ device: AudioObjectID) -> String? { readString(device, kAudioObjectPropertyName) }
    public static func nominalSampleRate(_ device: AudioObjectID) -> Double? { readFloat64(device, kAudioDevicePropertyNominalSampleRate) }
    public static func bufferFrameSize(_ device: AudioObjectID) -> UInt32? { readUInt32(device, kAudioDevicePropertyBufferFrameSize) }
    public static func isAlive(_ device: AudioObjectID) -> Bool { (readUInt32(device, kAudioDevicePropertyDeviceIsAlive) ?? 0) != 0 }
    public static func tapList() -> [AudioObjectID] { readObjectIDs(system, kAudioHardwarePropertyTapList) ?? [] }

    /// Channels per buffer of the lists an IO proc receives in this direction; empty when the device
    /// has no such streams, nil when it cannot be read.
    public static func streamChannels(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> [Int]? {
        var addr = address(kAudioDevicePropertyStreamConfiguration, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr else { return nil }
        let bytes = max(Int(size), MemoryLayout<AudioBufferList>.size)
        let raw = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: bytes)
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, raw) == noErr else { return nil }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).map { Int($0.mNumberChannels) }
    }

    /// The one-based output channels the device plays stereo on; nil when it does not say.
    public static func preferredStereoChannels(_ device: AudioObjectID) -> (left: UInt32, right: UInt32)? {
        var addr = address(kAudioDevicePropertyPreferredChannelsForStereo, scope: kAudioDevicePropertyScopeOutput)
        var channels: [UInt32] = [0, 0]
        var size = UInt32(2 * MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &channels) == noErr,
              size == UInt32(2 * MemoryLayout<UInt32>.size) else { return nil }
        return (channels[0], channels[1])
    }

    /// Switches the first `count` input streams off for one IO proc, so the device does not open them.
    /// The proc still gets a buffer for each, without data. Refused unless the device has `total` streams.
    @discardableResult
    public static func switchOffInputStreams(_ device: AudioObjectID, proc: AudioDeviceIOProcID, first count: Int, of total: Int) -> OSStatus {
        typealias Usage = AudioHardwareIOProcStreamUsage
        let flags = MemoryLayout<Usage>.offset(of: \Usage.mStreamIsOn)!
        let flag = MemoryLayout<UInt32>.size
        var addr = address(kAudioDevicePropertyIOProcStreamUsage, scope: kAudioDevicePropertyScopeInput)
        var size: UInt32 = 0
        let sized = AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size)
        guard sized == noErr else { return sized }
        guard count >= 0, count <= total, Int(size) == flags + total * flag else { return kAudioHardwareBadPropertySizeError }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: max(Int(size), MemoryLayout<Usage>.size), alignment: MemoryLayout<Usage>.alignment)
        defer { raw.deallocate() }
        raw.storeBytes(of: unsafeBitCast(proc, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        raw.storeBytes(of: UInt32(total), toByteOffset: MemoryLayout<Usage>.offset(of: \Usage.mNumberStreams)!, as: UInt32.self)
        for i in 0..<total { raw.storeBytes(of: i < count ? 0 : 1, toByteOffset: flags + i * flag, as: UInt32.self) }
        return AudioObjectSetPropertyData(device, &addr, 0, nil, size, raw)
    }

    public struct OutputDevice { public let id: AudioObjectID; public let uid: String; public let name: String }

    /// Every device with at least one output stream, in HAL order.
    public static func outputDevices() -> [OutputDevice] {
        (readObjectIDs(system, kAudioHardwarePropertyDevices) ?? []).compactMap { dev in
            var addr = address(kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeOutput)
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(dev, &addr, 0, nil, &size) == noErr, size > 0 else { return nil }
            guard let uid = deviceUID(dev) else { return nil }
            return OutputDevice(id: dev, uid: uid, name: deviceName(dev) ?? uid)
        }
    }

    public static func setDefaultOutputDevice(_ id: AudioObjectID) -> OSStatus {
        var addr = address(kAudioHardwarePropertyDefaultOutputDevice)
        var value = id
        return AudioObjectSetPropertyData(system, &addr, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &value)
    }

    /// Names of aggregate devices this process can see whose name starts with "Mikser ".
    public static func mikserDeviceNames() -> [String] {
        (readObjectIDs(system, kAudioHardwarePropertyDevices) ?? []).compactMap { deviceName($0) }.filter { $0.hasPrefix("Mikser ") }
    }

    private static let hostTicksToMs: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) / 1_000_000
    }()

    /// Milliseconds between two mach host times (0 if `from` is 0).
    public static func msBetween(_ from: UInt64, _ to: UInt64) -> Double {
        from == 0 ? -1 : Double(to &- from) * hostTicksToMs
    }

    public static func fourCC(_ status: OSStatus) -> String {
        let bytes = withUnsafeBytes(of: status.bigEndian) { Array($0) }
        let printable = bytes.allSatisfy { (32...126).contains($0) }
        return printable ? String(bytes.map { Character(UnicodeScalar($0)) }) : String(status)
    }

    public static func describe(_ status: OSStatus) -> String { "\(status) (\(fourCC(status)))" }
}
