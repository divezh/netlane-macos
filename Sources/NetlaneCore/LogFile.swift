import Foundation

public enum LogFile {
    /// A log over the limit becomes «<name>.1» (one is kept) instead of vanishing: the previous sessions are
    /// what explains the failure being looked at.
    public static func rotate(_ path: String, limit: Int) {
        let manager = FileManager.default
        guard let size = (try? manager.attributesOfItem(atPath: path))?[.size] as? NSNumber, size.intValue > limit else { return }
        let previous = path + ".1"
        try? manager.removeItem(atPath: previous)
        try? manager.moveItem(atPath: path, toPath: previous)
    }
}
