import Combine
import Foundation
import AVFoundation
import CoreAudio
struct SoundTests {
    static func main() throws {
        var count = 0
        func check(_ condition: @autoclosure () -> Bool, _ label: String) {
            guard condition() else { fatalError(label) }; count += 1
        }
        func measured(_ samples: [Float]) -> InputLevel { samples.withUnsafeBufferPointer { InputLevel.measure($0) } }
        check(measured([]) == InputLevel(), "Empty buffer resets")
        check(measured([0, 0, 0]).rmsDB == -60, "Silence floor")
        check(abs(measured([0.5, -0.5]).rmsDB + 6.0206) < 0.001, "Half amplitude RMS")
        check(abs(measured([1, 0]).rmsDB + 3.0103) < 0.001, "Power average, not absolute average")
        check(measured([1, 0]).peakDB == 0, "Peak separate from RMS")
        check(measured([1.1]).rmsDB == 0, "Above full scale bounded")
        check(measured([0.99]).clipping, "Near full scale clipping")
        check(!measured([0.5]).clipping, "Normal level not clipping")
        check(measured([.nan, .infinity]).rmsDB == -60, "Invalid sample values safe")
        check(InputLevel(rmsDB: -30).fraction == 0.5, "Meter scale")
        check(InputLevel(rmsDB: 3).fraction == 1, "Meter upper bound")
        check(InputLevel(rmsDB: -90).fraction == 0, "Meter lower bound")
        check(InputLevel.from(sum: .infinity, count: 1, peak: 1) == InputLevel(), "Invalid sum")
        check(NoiseMode.available(mask: 0).isEmpty, "Unsupported endpoint")
        check(NoiseMode.available(mask: 1) == [.off, .cancellation], "ANC support")
        check(NoiseMode.available(mask: 2) == [.off, .transparency], "Transparency support")
        check(NoiseMode.available(mask: 7) == [.off, .cancellation, .transparency, .adaptive], "Full support")
        check(NoiseMode.available(mask: 8).isEmpty, "Unknown flags do not invent modes")
        check(NoiseMode.available(mask: 9) == [.off, .cancellation], "Unknown flag does not grant a known mode")
        check(NoiseMode(rawValue: 2) == .cancellation, "HAL mode mapping")
        check(NoiseMode(rawValue: 0) == nil, "Unknown current mode")
        let fake = SoundController(snapshot: SoundSnapshot())
        fake.setVisible(true); fake.startMeter()
        check(!fake.metering && !fake.meterPending, "Preview never requests microphone")
        fake.level = InputLevel(rmsDB: -10, peakDB: -1, clipping: true); fake.metering = true;
        fake.receivingAudio = true
        fake.setVisible(false)
        check(
            !fake.metering && !fake.receivingAudio && fake.level == InputLevel(), "Leaving tab stops and clears meter")
        var publications = 0
        let quiet = fake.objectWillChange.sink { _ in publications += 1 }
        fake.setVisible(false); fake.setVisible(true); fake.setVisible(false)
        check(publications == 0, "Idle tab switches publish nothing")
        withExtendedLifetime(quiet) {}
        var changed = SoundSnapshot(); changed.volume = 0.5
        check(
            SoundSnapshot() == SoundSnapshot() && changed != SoundSnapshot(),
            "Snapshot equality detects a volume change")
        check(
            fake.snapshot.outputName == "No output device" && fake.snapshot.inputName == "No input device",
            "Unavailable routes honest")
        print("\(count) sound checks passed. No audio, route, volume or listening-mode mutation performed.")
    }
}
