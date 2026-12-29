import Foundation
import CoreAudio

/// Pure, allocation-free gain math for the real-time path. Tested without a HAL.
public enum GainMath {
    public struct Result {
        public var gain: Float
        public var peakIn: Float
        public var peakOut: Float
        public init(gain: Float, peakIn: Float = 0, peakOut: Float = 0) {
            self.gain = gain; self.peakIn = peakIn; self.peakOut = peakOut
        }
    }

    /// Which buffers of the aggregate's input list carry the tap. The rest are the output device's
    /// own inputs (a microphone, an interface's line inputs) and are never read.
    public struct TapInput: Equatable {
        public var first: Int
        public var count: Int
        public init(first: Int, count: Int) { self.first = first; self.count = count }
    }

    /// The aggregate lists the device's own input buffers first and the tap's last. `aggregate` and
    /// `device` are channels per input buffer. Nil unless the two counts add up and the last buffers
    /// have the tap's shape: a stereo microphone alone looks exactly like a stereo tap alone, so a
    /// half-published aggregate can only be told apart by the device's own count.
    public static func tapInput(aggregate: [Int], device: [Int], tapChannels: Int, tapInterleaved: Bool) -> TapInput? {
        guard tapChannels > 0 else { return nil }
        let count = tapInterleaved ? 1 : tapChannels
        guard aggregate.count == device.count + count,
              aggregate.suffix(count).allSatisfy({ $0 == (tapInterleaved ? tapChannels : 1) }) else { return nil }
        return TapInput(first: device.count, count: count)
    }

    /// The output channels that carry left and right, counted from zero across all output buffers.
    public struct StereoPair: Equatable {
        public var left: Int
        public var right: Int
        public init(left: Int = 0, right: Int = 1) { self.left = left; self.right = right }

        /// From the device's one-based channel numbers; channels 1-2 when there are none or they do not fit.
        public static func preferred(_ channels: (left: UInt32, right: UInt32)?, outputChannels: Int) -> StereoPair {
            guard let channels else { return StereoPair() }
            let pair = StereoPair(left: Int(channels.left) - 1, right: Int(channels.right) - 1)
            return pair.fits(outputChannels) ? pair : StereoPair()
        }

        @inline(__always) var isDefault: Bool { left == 0 && right == 1 }
        @inline(__always) func fits(_ channels: Int) -> Bool {
            left >= 0 && right >= 0 && left < channels && right < channels && left != right
        }
    }

    /// One-pole smoothing coefficient so a gain change settles in about `seconds`.
    public static func rampCoefficient(sampleRate: Double, seconds: Double = 0.030) -> Float {
        guard sampleRate > 0, seconds > 0 else { return 1 }
        return Float(1 - exp(-1 / (seconds * sampleRate)))
    }

    /// Channel rule shared by every layout: a mono input feeds every output channel, a mono output
    /// averages the input, otherwise channel c gets input channel c and channels past the input stay
    /// silent (never right into centre, LFE or surrounds). On a device with another stereo pair,
    /// left and right go to that pair and every other channel stays silent.
    @inline(__always)
    static func mapped(_ read: (Int) -> Float, inChannels ic: Int, outChannel c: Int, outChannels oc: Int, pair: StereoPair) -> Float {
        if ic == 1 { return read(0) }
        if oc == 1 {
            var sum: Float = 0
            for k in 0..<ic { sum += read(k) }
            return sum / Float(ic)
        }
        if pair.isDefault { return c < ic ? read(c) : 0 }
        return c == pair.left ? read(0) : c == pair.right ? read(1) : 0
    }

    /// Frame-wise ramped gain from one interleaved buffer into another, adapting channel counts.
    /// `pair` must fit the output (mixLists checks it).
    @inline(__always)
    public static func mixInterleaved(input: UnsafePointer<Float>, inChannels: Int,
                                      output: UnsafeMutablePointer<Float>, outChannels: Int,
                                      frames: Int, gain start: Float, target: Float, ramp: Float,
                                      pair: StereoPair = StereoPair()) -> Result {
        let ic = max(1, inChannels), oc = max(1, outChannels)
        var g = start
        var pin: Float = 0, pout: Float = 0
        for f in 0..<frames {
            g += (target - g) * ramp
            let ib = f * ic, ob = f * oc
            if ic == oc, pair.isDefault {
                for c in 0..<oc {
                    let x = input[ib + c], y = x * g
                    output[ob + c] = y
                    pin = max(pin, abs(x)); pout = max(pout, abs(y))
                }
            } else {
                for k in 0..<ic { pin = max(pin, abs(input[ib + k])) }
                for c in 0..<oc {
                    let x = mapped({ input[ib + $0] }, inChannels: ic, outChannel: c, outChannels: oc, pair: pair)
                    let y = x * g
                    output[ob + c] = y
                    pout = max(pout, abs(y))
                }
            }
        }
        if abs(g - target) < 1e-4 { g = target } // Float32 stalls ~3e-5 short; 1e-4 is -80 dB
        return Result(gain: g, peakIn: pin, peakOut: pout)
    }

    /// Whole buffer lists, any layout: interleaved or planar on either side, any channel counts, one
    /// or several output streams. One interleaved buffer on each side takes the fast path; everything
    /// else goes through one general frame loop with the channel rule above. Unwritten output is zeroed.
    ///
    /// With `tap`, only those input buffers are read. They must end the list: a shorter or longer
    /// list means the device's inputs changed, and silence is safer than someone's microphone.
    /// A `pair` that does not fit the output falls back to channels 1-2.
    ///
    /// Buffers are visited by index: `for b in output` would call into the Swift runtime on the IO thread.
    public static func mixLists(input: UnsafeMutableAudioBufferListPointer,
                                output: UnsafeMutableAudioBufferListPointer,
                                gain start: Float, target: Float, ramp: Float,
                                tap: TapInput? = nil, pair requested: StereoPair = StereoPair()) -> Result {
        let outCount = output.count
        guard outCount > 0 else { return Result(gain: start) }
        let first = tap?.first ?? 0, inCount = tap?.count ?? input.count
        guard inCount > 0, first >= 0, input.count - first == inCount else { silence(output); return Result(gain: start) }

        var inPlanar = inCount > 1
        for i in 0..<inCount where input[first + i].mNumberChannels != 1 { inPlanar = false }
        let ic = max(1, inPlanar ? inCount : Int(input[first].mNumberChannels))
        var oc = 0
        for i in 0..<outCount { oc += channelCount(output[i]) }
        let pair = requested.fits(oc) ? requested : StereoPair()

        if inCount == 1, outCount == 1 {
            guard let src = input[first].mData?.assumingMemoryBound(to: Float.self),
                  let out = output[0].mData?.assumingMemoryBound(to: Float.self) else { silence(output); return Result(gain: start) }
            let frames = min(sampleCount(input[first]) / ic, sampleCount(output[0]) / oc)
            let r = mixInterleaved(input: src, inChannels: ic, output: out, outChannels: oc,
                                   frames: frames, gain: start, target: target, ramp: ramp, pair: pair)
            zeroTail(output[0], from: frames * oc)
            return r
        }

        // General path. Frames = the shortest buffer on either side; an output stream without data does not count.
        var frames = Int.max
        if inPlanar {
            for i in 0..<inCount { frames = min(frames, sampleCount(input[first + i])) }
        } else {
            frames = sampleCount(input[first]) / ic
        }
        for i in 0..<outCount where output[i].mData != nil { frames = min(frames, sampleCount(output[i]) / channelCount(output[i])) }

        var g = start
        var pin: Float = 0, pout: Float = 0
        for f in 0..<frames {
            g += (target - g) * ramp
            @inline(__always) func read(_ k: Int) -> Float {
                if inPlanar {
                    guard let p = input[first + k].mData?.assumingMemoryBound(to: Float.self) else { return 0 }
                    return p[f]
                }
                guard let p = input[first].mData?.assumingMemoryBound(to: Float.self) else { return 0 }
                return p[f * ic + k]
            }
            for k in 0..<ic { pin = max(pin, abs(read(k))) }
            var base = 0 // the device channel this buffer starts at
            for i in 0..<outCount {
                let b = output[i], n = channelCount(b)
                if let p = b.mData?.assumingMemoryBound(to: Float.self) {
                    for c in 0..<n {
                        let y = mapped(read, inChannels: ic, outChannel: base + c, outChannels: oc, pair: pair) * g
                        pout = max(pout, abs(y))
                        p[f * n + c] = y
                    }
                }
                base += n
            }
        }
        for i in 0..<outCount { zeroTail(output[i], from: frames * channelCount(output[i])) }
        if abs(g - target) < 1e-4 { g = target }
        return Result(gain: g, peakIn: pin, peakOut: pout)
    }

    /// Runs the render code once on tiny buffers so lazy runtime work (type metadata, caches) happens
    /// off the IO thread. Called before the first IO callback.
    public static func warmUp() {
        let list = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(list.unsafeMutablePointer) }
        var a: [Float] = [0.1, 0.2, 0.3, 0.4], b: [Float] = [0, 0, 0, 0]
        a.withUnsafeMutableBufferPointer { ap in
            b.withUnsafeMutableBufferPointer { bp in
                list.count = 1
                list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: 16, mData: UnsafeMutableRawPointer(ap.baseAddress))
                let out = AudioBufferList.allocate(maximumBuffers: 1)
                defer { free(out.unsafeMutablePointer) }
                out[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: 16, mData: UnsafeMutableRawPointer(bp.baseAddress))
                _ = mixLists(input: list, output: out, gain: 1, target: 0.5, ramp: 0.5)
                _ = mixLists(input: list, output: out, gain: 1, target: 0.5, ramp: 0.5)
                // Two one-channel streams and a swapped pair: the general path.
                let split = AudioBufferList.allocate(maximumBuffers: 2)
                defer { free(split.unsafeMutablePointer) }
                split[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: UnsafeMutableRawPointer(bp.baseAddress))
                split[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: bp.baseAddress.map { UnsafeMutableRawPointer($0 + 2) })
                _ = mixLists(input: list, output: split, gain: 1, target: 0.5, ramp: 0.5,
                             tap: TapInput(first: 0, count: 1), pair: StereoPair(left: 1, right: 0))
            }
        }
    }

    /// Bit-exact copy for unexpected stream formats: no gain, no reinterpretation.
    public static func passthrough(input: UnsafeMutableAudioBufferListPointer, output: UnsafeMutableAudioBufferListPointer) {
        for i in 0..<output.count {
            let ob = output[i]
            guard let out = ob.mData else { continue }
            let outBytes = Int(ob.mDataByteSize)
            guard i < input.count, let src = input[i].mData else { memset(out, 0, outBytes); continue }
            let n = min(Int(input[i].mDataByteSize), outBytes)
            memcpy(out, src, n)
            if n < outBytes { memset(out.advanced(by: n), 0, outBytes - n) }
        }
    }

    public static func silence(_ output: UnsafeMutableAudioBufferListPointer) {
        for i in 0..<output.count { zeroTail(output[i], from: 0) }
    }

    @inline(__always) static func sampleCount(_ b: AudioBuffer) -> Int { Int(b.mDataByteSize) / MemoryLayout<Float>.size }

    @inline(__always) static func channelCount(_ b: AudioBuffer) -> Int { max(1, Int(b.mNumberChannels)) }

    @inline(__always) static func zeroTail(_ b: AudioBuffer, from sample: Int) {
        guard let p = b.mData?.assumingMemoryBound(to: Float.self) else { return }
        let n = sampleCount(b)
        if sample < n { p.advanced(by: sample).update(repeating: 0, count: n - sample) }
    }
}
