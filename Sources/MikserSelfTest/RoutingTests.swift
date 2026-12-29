import Foundation
import CoreAudio
import MikserCore

/// Which input buffers are the tap's, and which output channels carry left and right.
func routingSuite(_ h: Harness) {
    typealias TapInput = GainMath.TapInput
    typealias StereoPair = GainMath.StereoPair

    func layout(_ aggregate: [Int], device: [Int], channels: Int = 2, interleaved: Bool = true) -> TapInput? {
        GainMath.tapInput(aggregate: aggregate, device: device, tapChannels: channels, tapInterleaved: interleaved)
    }

    h.suite("Tap input: the tap's buffers follow the device's own") { h in
        func picks(_ name: String, _ got: TapInput?, _ want: TapInput?) {
            h.check(name, got == want, "got \(String(describing: got)), want \(String(describing: want))")
        }
        picks("[1 ch, 2 ch]: mono microphone, then the tap", layout([1, 2], device: [1]), TapInput(first: 1, count: 1))
        picks("[2 ch, 2 ch]: stereo input, then the tap", layout([2, 2], device: [2]), TapInput(first: 1, count: 1))
        picks("[2 ch]: output-only device, just the tap", layout([2], device: []), TapInput(first: 0, count: 1))
        picks("[8 ch, 2 ch]: interface inputs, then the tap", layout([8, 2], device: [8]), TapInput(first: 1, count: 1))
        picks("several device streams, then the tap", layout([1, 1, 2], device: [1, 1]), TapInput(first: 2, count: 1))
        picks("a planar tap takes one buffer per channel", layout([2, 1, 1], device: [2], interleaved: false), TapInput(first: 1, count: 2))

        picks("no buffers at all is refused", layout([], device: []), nil)
        picks("fewer buffers than a planar tap needs is refused", layout([1], device: [], interleaved: false), nil)
        picks("only the device's stereo input published so far is refused", layout([2], device: [2]), nil)
        picks("only the tap published so far is refused", layout([2], device: [1]), nil)
        picks("more buffers than the device and the tap account for is refused", layout([1, 2, 2], device: [1]), nil)
        picks("a last buffer that is not the tap's shape is refused", layout([2, 1], device: [2]), nil)
        picks("a planar tap behind a wrong shape is refused", layout([1, 2, 1], device: [1], interleaved: false), nil)
        picks("a tap without channels is refused", layout([2], device: [2], channels: 0, interleaved: false), nil)
    }

    h.suite("Render: only the tap's buffers reach the output") { h in
        func tap() -> AppTap {
            AppTap(key: .bundle("t"), requestedObjectIDs: [1], processObjectIDs: [1], outputDeviceID: 0, outputUID: "u", target: 1)
        }
        func render(_ input: BufferListBox, _ tapInput: TapInput?, pair: StereoPair = StereoPair(), out shapes: [(channels: Int, samples: Int)] = [(2, 4)]) -> [[Float]] {
            let output = BufferListBox(shapes)
            for i in shapes.indices { output.fill(i) { _ in 9 } }
            tap()._renderForTesting(input: input.list, output: output.list, tapInput: tapInput, pair: pair)
            return shapes.indices.map { output.samples($0) }
        }
        let app: [Float] = [0.8, 0.4, 0.8, 0.4]
        for channels in [1, 2, 8] {
            let input = BufferListBox([(channels, channels * 2), (2, 4)])
            input.fill(0) { _ in 0.111 }; input.fill(1, app)
            let got = render(input, TapInput(first: 1, count: 1))
            h.check("[\(channels) ch, 2 ch]: the app is heard, not the microphone", got == [app], "\(got)")
        }
        let alone = BufferListBox([(2, 4)]); alone.fill(0, app)
        h.check("[2 ch]: the tap alone is heard", render(alone, TapInput(first: 0, count: 1)) == [app])
        let planar = BufferListBox([(2, 4), (1, 2), (1, 2)])
        planar.fill(0) { _ in 0.111 }; planar.fill(1, [0.8, 0.8]); planar.fill(2, [0.4, 0.4])
        h.check("a planar tap behind a stereo input is heard", render(planar, TapInput(first: 1, count: 2)) == [app])

        // A NULL buffer is what a switched-off device stream looks like in the callback.
        let off = BufferListBox([(1, 2), (2, 4)]); off.fill(1, app)
        off.list[0].mData = nil
        h.check("a switched-off microphone stream does not disturb the tap", render(off, TapInput(first: 1, count: 1)) == [app])

        let silent: [[Float]] = [[0, 0, 0, 0]]
        let mic = BufferListBox([(2, 4)]); mic.fill(0) { _ in 0.111 }
        var got = render(mic, TapInput(first: 1, count: 1))
        h.check("a list that ends before the tap gives silence", got == silent, "\(got)")
        // Storage for two buffers, a count of one: reading past the count would find the second.
        let truncated = BufferListBox([(2, 4), (2, 4)]); truncated.fill(0) { _ in 0.111 }; truncated.fill(1) { _ in 0.7 }
        truncated.list.count = 1
        got = render(truncated, TapInput(first: 1, count: 1))
        h.check("nothing past the end of a short list is read", got == silent, "\(got)")
        got = render(truncated, TapInput(first: 0, count: 2))
        h.check("a list that cuts the tap short gives silence", got == silent, "\(got)")
        got = render(BufferListBox([]), TapInput(first: 1, count: 1))
        h.check("an empty list gives silence", got == silent, "\(got)")
        let grown = BufferListBox([(1, 2), (2, 4)]); grown.fill(0) { _ in 0.111 }; grown.fill(1, app)
        got = render(grown, TapInput(first: 0, count: 1))
        h.check("inputs that appeared after activation give silence, not the microphone", got == silent, "\(got)")
        got = render(mic, nil)
        h.check("a tap whose layout was never stored gives silence", got == silent, "\(got)")

        got = render(grown, TapInput(first: 1, count: 1), pair: StereoPair(left: 2, right: 3), out: [(4, 8)])
        h.check("the stored pair is used by the callback", got == [[0, 0, 0.8, 0.4, 0, 0, 0.8, 0.4]], "\(got)")
    }

    h.suite("Stereo pair: the device's preferred channels") { h in
        func pair(_ left: UInt32, _ right: UInt32, of channels: Int) -> StereoPair {
            StereoPair.preferred((left: left, right: right), outputChannels: channels)
        }
        h.check("1-2 of 2", pair(1, 2, of: 2) == StereoPair(left: 0, right: 1))
        h.check("3-4 of 4", pair(3, 4, of: 4) == StereoPair(left: 2, right: 3), "\(pair(3, 4, of: 4))")
        h.check("a swapped pair stays swapped", pair(2, 1, of: 2) == StereoPair(left: 1, right: 0), "\(pair(2, 1, of: 2))")
        h.check("missing property falls back to 1-2", StereoPair.preferred(nil, outputChannels: 4) == StereoPair())
        h.check("5-6 of 4 falls back to 1-2", pair(5, 6, of: 4) == StereoPair())
        h.check("4-5 of 4 falls back to 1-2", pair(4, 5, of: 4) == StereoPair())
        h.check("channel 0 falls back to 1-2", pair(0, 1, of: 4) == StereoPair() && pair(3, 0, of: 4) == StereoPair())
        h.check("a huge channel number falls back to 1-2", pair(.max, .max - 1, of: 4) == StereoPair())
        h.check("one channel named twice falls back to 1-2", pair(3, 3, of: 4) == StereoPair() && pair(1, 1, of: 1) == StereoPair())

        func mix(_ pair: StereoPair, planarInput: Bool = false, into shapes: [(channels: Int, samples: Int)]) -> [[Float]] {
            let input = BufferListBox(planarInput ? [(1, 2), (1, 2)] : [(2, 4)])
            if planarInput { input.fill(0, [1, 2]); input.fill(1, [10, 20]) } else { input.fill(0, [1, 10, 2, 20]) }
            let output = BufferListBox(shapes)
            for i in shapes.indices { output.fill(i) { _ in 7 } }
            _ = GainMath.mixLists(input: input.list, output: output.list, gain: 1, target: 1, ramp: 1, pair: pair)
            return shapes.indices.map { output.samples($0) }
        }
        let p34 = StereoPair(left: 2, right: 3)
        func gives(_ name: String, _ got: [[Float]], _ want: [[Float]]) { h.check(name, got == want, "got \(got)") }
        gives("3-4 on one 4-channel stream", mix(p34, into: [(4, 8)]), [[0, 0, 1, 10, 0, 0, 2, 20]])
        gives("3-4 on two 2-channel streams", mix(p34, into: [(2, 4), (2, 4)]), [[0, 0, 0, 0], [1, 10, 2, 20]])
        gives("3-4 on four planar streams", mix(p34, into: [(1, 2), (1, 2), (1, 2), (1, 2)]), [[0, 0], [0, 0], [1, 2], [10, 20]])
        gives("3-4 from a planar tap", mix(p34, planarInput: true, into: [(2, 4), (2, 4)]), [[0, 0, 0, 0], [1, 10, 2, 20]])
        gives("a pair split across streams", mix(StereoPair(left: 1, right: 2), into: [(2, 4), (2, 4)]), [[0, 1, 0, 2], [10, 0, 20, 0]])
        gives("a swapped pair on a stereo stream", mix(StereoPair(left: 1, right: 0), into: [(2, 4)]), [[10, 1, 20, 2]])
        gives("1-2 on two 2-channel streams", mix(StereoPair(), into: [(2, 4), (2, 4)]), [[1, 10, 2, 20], [0, 0, 0, 0]])
        gives("an out-of-range pair on one stream uses 1-2", mix(StereoPair(left: 4, right: 5), into: [(4, 8)]), [[1, 10, 0, 0, 2, 20, 0, 0]])
        gives("an out-of-range pair on two streams uses 1-2", mix(StereoPair(left: 3, right: 4), into: [(2, 4), (2, 4)]), [[1, 10, 2, 20], [0, 0, 0, 0]])
        gives("a negative channel uses 1-2", mix(StereoPair(left: -1, right: 0), into: [(2, 4)]), [[1, 10, 2, 20]])
        gives("a mono output still gets the average", mix(p34, into: [(1, 2)]), [[5.5, 11]])
        let stereo = BufferListBox([(2, 4)]); stereo.fill(0, [1, 10, 2, 20])
        let partial = BufferListBox([(2, 4), (2, 4)]); partial.list[1] = AudioBuffer(mNumberChannels: 2, mDataByteSize: 0, mData: nil)
        _ = GainMath.mixLists(input: stereo.list, output: partial.list, gain: 1, target: 1, ramp: 1)
        h.check("an output stream without data does not silence the others", partial.samples(0) == [1, 10, 2, 20], "\(partial.samples(0))")
        gives("a longer second stream has its tail silenced", mix(p34, into: [(2, 4), (2, 6)]), [[0, 0, 0, 0], [1, 10, 2, 20, 0, 0]])
    }

    h.suite("Stream layout read from this machine") { h in
        guard let dev = HAL.defaultOutputDevice() else { h.check("default output device exists", false); return }
        let channels = HAL.streamChannels(dev, scope: kAudioDevicePropertyScopeOutput)
        h.check("the default output reports its output channels", (channels ?? []).reduce(0, +) > 0, "\(String(describing: channels))")
        h.check("the default output reports its input channels, even if there are none", HAL.streamChannels(dev, scope: kAudioDevicePropertyScopeInput) != nil)
        h.check("an unknown device reports no layout", HAL.streamChannels(AudioObjectID(kAudioObjectUnknown), scope: kAudioDevicePropertyScopeInput) == nil)
    }
}
