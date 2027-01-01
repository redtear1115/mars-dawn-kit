import Foundation
import Testing
@testable import MarsDawnKit

/// Cold decompression timing for the four LZFSE-compressed vendor scripts (mars-dawn#807).
/// Not part of the normal run: set `MARSDAWN_RESOURCE_MEASURE=1`.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["MARSDAWN_RESOURCE_MEASURE"] == "1"))
struct CompressedResourceMeasurementTests {
    static let iterations = 30
    static let files = [
        "mermaid.min.js",
        "katex.min.js",
        "highlight.min.js",
        "js-yaml.umd.min.js",
    ]

    private static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000
            + Double(duration.components.attoseconds) / 1e15
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[mid - 1] + sorted[mid]) / 2
        }
        return sorted[mid]
    }

    @Test func measureColdDecompression() throws {
        let previewRoot = try #require(Bundle.module.url(forResource: "Preview", withExtension: nil))
        let vendor = previewRoot.appendingPathComponent("vendor")
        var totalCompressed = 0
        var totalRaw = 0

        for name in Self.files {
            let rawURL = vendor.appendingPathComponent(name)
            let compressedURL = rawURL.appendingPathExtension(CompressedResourceStore.fileExtension)
            let compressedBytes = try Data(contentsOf: compressedURL).count
            var rawBytes = 0
            var samples: [Double] = []
            samples.reserveCapacity(Self.iterations)

            for _ in 0..<Self.iterations {
                let store = CompressedResourceStore()
                let start = ContinuousClock.now
                let data = try store.data(for: rawURL)
                let elapsed = Self.milliseconds(ContinuousClock.now - start)
                rawBytes = data.count
                samples.append(elapsed)
            }

            totalCompressed += compressedBytes
            totalRaw += rawBytes
            let med = Self.median(samples)
            let peak = try #require(samples.max())
            print(String(
                format: "807|%@|compressed %d B|raw %d B|median %.3f ms|max %.3f ms",
                name, compressedBytes, rawBytes, med, peak
            ))
        }

        var combinedSamples: [Double] = []
        combinedSamples.reserveCapacity(Self.iterations)
        for _ in 0..<Self.iterations {
            let store = CompressedResourceStore()
            let start = ContinuousClock.now
            for name in Self.files {
                _ = try store.data(for: vendor.appendingPathComponent(name))
            }
            combinedSamples.append(Self.milliseconds(ContinuousClock.now - start))
        }
        let combinedMed = Self.median(combinedSamples)
        let combinedPeak = try #require(combinedSamples.max())
        print(String(
            format: "807|all 4|compressed %d B|raw %d B|median %.3f ms|max %.3f ms",
            totalCompressed, totalRaw, combinedMed, combinedPeak
        ))
    }
}
