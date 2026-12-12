import Foundation

/// Station.bin, the winter mountain station under the main page. The picture is the Windows client's
/// (original art drawn by netlane-windows assets/alpine.py; copy Station.bin here when it changes):
/// a 256-colour palette as BGRA, then 320 frames of 400 x 80, each a little-endian length and a gzip member
/// holding the frame's palette indices. Parsing lives here so it is tested on Linux; the app inflates the
/// DEFLATE streams with Apple's Compression framework.
public struct StationAtlas {
    public static let width = 400, height = 80, frameCount = 320, frameMilliseconds = 40

    /// The palette as RGBA bytes, four per entry.
    public let palette: [UInt8]
    /// Each frame's raw DEFLATE stream (the gzip header and trailer removed).
    public let frames: [Data]

    public init(_ data: Data) throws {
        let bytes = [UInt8](data)
        guard bytes.count > 1024 else { throw FormatError("Station.bin is too short.") }
        var rgba = [UInt8](repeating: 255, count: 1024)
        for i in 0..<256 {
            rgba[i * 4] = bytes[i * 4 + 2]; rgba[i * 4 + 1] = bytes[i * 4 + 1]; rgba[i * 4 + 2] = bytes[i * 4]
        }
        var offset = 1024, frames: [Data] = []
        while frames.count < StationAtlas.frameCount {
            guard offset + 4 <= bytes.count else { throw FormatError("Station.bin ends at frame \(frames.count).") }
            let length = Int(bytes[offset]) | Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2]) << 16 | Int(bytes[offset + 3]) << 24
            offset += 4
            guard length > 18, length <= StationAtlas.width * StationAtlas.height * 2, offset + length <= bytes.count,
                  let range = StationAtlas.deflateRange(bytes, start: offset, length: length) else {
                throw FormatError("Station.bin frame \(frames.count) is broken.")
            }
            frames.append(Data(bytes[range]))
            offset += length
        }
        palette = rgba
        self.frames = frames
    }

    /// The DEFLATE stream of one gzip member (RFC 1952): after the 10-byte header and its optional fields,
    /// before the 8-byte trailer. nil when it is not a gzip member of DEFLATE.
    static func deflateRange(_ b: [UInt8], start: Int, length: Int) -> Range<Int>? {
        let end = start + length
        guard length >= 18, b[start] == 0x1f, b[start + 1] == 0x8b, b[start + 2] == 8 else { return nil }
        let flags = b[start + 3]
        var p = start + 10
        if flags & 4 != 0 { guard p + 2 <= end else { return nil }; p += 2 + (Int(b[p]) | Int(b[p + 1]) << 8) }
        for flag: UInt8 in [8, 16] where flags & flag != 0 {
            while p < end && b[p] != 0 { p += 1 }
            p += 1
        }
        if flags & 2 != 0 { p += 2 }
        guard p < end - 8 else { return nil }
        return p..<(end - 8)
    }

    /// Which frame to show at a moment, so every view of the scene moves in step.
    public static func frame(at seconds: Double) -> Int {
        let tick = Int((seconds * 1000 / Double(frameMilliseconds)).rounded(.down))
        return ((tick % frameCount) + frameCount) % frameCount
    }

    /// Where the picture goes in a strip of the given size: the smallest whole-number scale that fills the
    /// width (pixels never stretched unevenly), cut evenly at the sides and from the sky, bottom-aligned.
    public struct Placement: Equatable {
        public let scale: Int, columns: Int, rows: Int, sourceX: Int, sourceY: Int
    }
    public static func placement(width: Double, height: Double) -> Placement? {
        guard width >= 1, height >= 1 else { return nil }
        let scale = max(1, Int((width / Double(StationAtlas.width)).rounded(.up)))
        let columns = min(StationAtlas.width, Int((width / Double(scale)).rounded(.up)))
        let rows = min(StationAtlas.height, Int(height) / scale)
        guard columns > 0, rows > 0 else { return nil }
        return Placement(scale: scale, columns: columns, rows: rows, sourceX: (StationAtlas.width - columns) / 2, sourceY: StationAtlas.height - rows)
    }
}
