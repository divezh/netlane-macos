import SwiftUI
import Compression
import NetlaneCore

/// The frames of Station.bin, inflated one at a time into a CGImage. Decoration only: a missing or broken
/// file leaves the page without the scene and is written to the log, never anything worse.
final class StationArt {
    static let shared: StationArt? = StationArt()
    private let atlas: StationAtlas
    private var cached: (index: Int, image: CGImage)?
    private(set) var broken = false

    private init?() {
        guard let url = Bundle.main.url(forResource: "Station", withExtension: "bin") else {
            EngineLog.write("station: Station.bin is missing"); return nil
        }
        do { atlas = try StationAtlas(try Data(contentsOf: url)) } catch {
            EngineLog.write("station: Station.bin unreadable: " + error.localizedDescription); return nil
        }
    }

    func image(_ index: Int) -> CGImage? {
        if broken { return nil }
        if let cached = cached, cached.index == index { return cached.image }
        let count = StationAtlas.width * StationAtlas.height
        var indices = [UInt8](repeating: 0, count: count)
        let frame = atlas.frames[index]
        let written = frame.withUnsafeBytes { source in
            indices.withUnsafeMutableBytes { target in
                compression_decode_buffer(target.bindMemory(to: UInt8.self).baseAddress!, count,
                                          source.bindMemory(to: UInt8.self).baseAddress!, frame.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written == count else {
            broken = true
            EngineLog.write("station: frame \(index) broken (\(written) of \(count) bytes)")
            return nil
        }
        var rgba = [UInt8](repeating: 255, count: count * 4)
        atlas.palette.withUnsafeBufferPointer { palette in
            for i in 0..<count {
                let c = Int(indices[i]) * 4
                rgba[i * 4] = palette[c]; rgba[i * 4 + 1] = palette[c + 1]; rgba[i * 4 + 2] = palette[c + 2]
            }
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: StationAtlas.width, height: StationAtlas.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: StationAtlas.width * 4, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        cached = (index, image)
        return image
    }
}

/// The winter mountain station under the main page, the same scene as on Windows. It moves only while the
/// window is the key one and «Reduce motion» is off; otherwise it holds the current frame. Shown at a
/// whole-number scale, cut evenly at the sides and from the sky.
struct StationStrip: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var activeState

    var body: some View {
        if let art = StationArt.shared, !art.broken {
            TimelineView(.animation(minimumInterval: Double(StationAtlas.frameMilliseconds) / 1000, paused: reduceMotion || activeState != .key)) { context in
                GeometryReader { geometry in
                    let size = geometry.size
                    let index = StationAtlas.frame(at: context.date.timeIntervalSinceReferenceDate)
                    if let place = StationAtlas.placement(width: Double(size.width), height: Double(size.height)),
                       let image = art.image(index),
                       let part = image.cropping(to: CGRect(x: place.sourceX, y: place.sourceY, width: place.columns, height: place.rows)) {
                        let height = CGFloat(place.rows * place.scale)
                        Image(decorative: part, scale: 1)
                            .resizable()
                            .interpolation(.none)
                            .frame(width: CGFloat(place.columns * place.scale), height: height)
                            .frame(width: size.width, height: height, alignment: .leading)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .frame(width: size.width, height: size.height, alignment: .bottom)
                    }
                }
            }
            .accessibilityHidden(true)
        }
    }
}
