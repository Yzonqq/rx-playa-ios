import AVFoundation

/// Slot layout and manual curves from shared/playback/Equalizer{Curve,Preset}.kt.
enum Equalizer {
    static let frequencies: [Int] = [60, 150, 400, 1_000, 2_500, 6_000, 14_000]
    static let presets: [(name: String, bands: [Float])] = [
        ("Ровный",       [0, 0, 0, 0, 0, 0, 0]),
        ("Акустика",     [3, 1.5, 0, 1.5, 2.5, 2, 1]),
        ("Больше баса",  [6, 4, 1.5, 0, 0, 0, 0]),
        ("Меньше баса",  [-6, -4, -1.5, 0, 0, 0, 0]),
        ("Вокал",        [-3, -1.5, 1, 3.5, 3, 1, -1]),
        ("Больше ВЧ",    [0, 0, 0, 0, 1.5, 3.5, 5]),
        ("Меньше ВЧ",    [0, 0, 0, 0, -1.5, -3.5, -5]),
        ("Тонкомпенсация", [6, 3.5, 0, -1.5, -1, 2, 5]),
        ("Речь",         [-5, -2.5, 1.5, 4, 3.5, 1.5, -2]),
        ("Электроника",  [5, 3, -1, 0, 1, 3, 4]),
        ("Рок",          [4, 2.5, -1, -1.5, 1, 3, 3.5]),
        ("Хип-хоп",      [6, 4, 0.5, -1, 0.5, 2, 2.5]),
        ("Джаз",         [3, 1.5, 0, 1, 1.5, 2, 2.5]),
        ("Классика",     [3, 2, 0, 0, 1, 2.5, 3]),
        ("Малые колонки",[5, 4, 2, 0.5, 0, -1, -2]),
        ("Поздний вечер",[3, 1, 0, 1.5, 1, -1, -3])
    ]

    private static let allFrequencies = frequencies + [250, 1_000, 4_000]
    private static let types: [AVAudioUnitEQFilterType] = [
        .lowShelf, .parametric, .parametric, .parametric, .parametric, .parametric, .highShelf,
        .lowShelf, .parametric, .highShelf
    ]

    static func manual(_ values: [Float]) -> [Float] {
        frequencies.indices.map { index in
            guard values.indices.contains(index), values[index].isFinite else { return 0 }
            return min(12, max(-12, values[index]))
        }
    }

    struct Tone: Codable, Equatable {
        var tilt: Int = 0
        var mid: Int = 0
        var focused: Bool = false

        var levels: [Float] {
            let slope = Float(max(-5, min(5, tilt))) * 1.2
            let contour = Float(max(-5, min(5, mid))) * 1.2
            return [-slope, contour, slope]
        }
    }

    static func apply(_ values: [Float], tone: Tone?, to eq: AVAudioUnitEQ, sampleRate: Double) {
        let gains = tone.map { Array(repeating: Float(0), count: 7) + $0.levels } ?? manual(values) + [0, 0, 0]
        let q = Array(repeating: 1.0, count: 7) + (tone?.focused == true ? [0.9, 2.2, 0.9] : [0.5, 0.7, 0.5])
        for (index, band) in eq.bands.enumerated() {
            let hz = Double(allFrequencies[index])
            guard hz < sampleRate * 0.5, abs(gains[index]) > 0.01 else {
                band.bypass = true
                continue
            }
            band.filterType = types[index]
            band.frequency = Float(hz)
            band.bandwidth = Float(2 * asinh(0.5 / q[index]) / log(2.0))
            band.gain = gains[index]
            band.bypass = false
        }
        eq.globalGain = compensation(gains, q: q)
    }

    // Sample the summed response over 96 logarithmic frequencies, as on Android.
    static func compensation(_ gains: [Float], q: [Double]) -> Float {
        var peak = 0.0
        for index in 0..<96 {
            let hz = 20 * pow(1_000.0, Double(index) / 95)
            var gain = 0.0
            for slot in allFrequencies.indices {
                guard gains.indices.contains(slot), q.indices.contains(slot),
                      abs(gains[slot]) > 0.01, q[slot] > 0 else { continue }
                let a = pow(10, Double(gains[slot]) / 40)
                let x = hz / Double(allFrequencies[slot])
                let z = x * x
                let t = z / (q[slot] * q[slot])
                let upper = (a - z) * (a - z) + t * a
                let lower = (1 - a * z) * (1 - a * z) + t * a
                let squared: Double
                switch types[slot] {
                case .lowShelf: squared = a * a * upper / lower
                case .highShelf: squared = a * a * lower / upper
                default:
                    let flat = (1 - z) * (1 - z)
                    squared = (flat + t * a * a) / (flat + t / (a * a))
                }
                gain += 10 * log10(squared)
            }
            peak = max(peak, gain)
        }
        return -Float(peak) * 0.5
    }
}
