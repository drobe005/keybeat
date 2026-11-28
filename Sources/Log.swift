import Foundation

private let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/KeyBeat.log")
private let logLock = NSLock()
private let logStamp: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f
}()

/// Logs to stderr and to ~/Library/Logs/KeyBeat.log. Problems are written with an "ERROR" prefix.
/// When the file passes 1 MB it is moved to KeyBeat.log.1 and a new one is started.
func klog(_ message: String) {
    logLock.lock(); defer { logLock.unlock() }
    let line = "\(logStamp.string(from: Date())) \(message)\n"
    FileHandle.standardError.write(Data(line.utf8))
    let fm = FileManager.default
    if let size = (try? fm.attributesOfItem(atPath: logURL.path))?[.size] as? Int, size > 1_000_000 {
        let old = logURL.appendingPathExtension("1")
        try? fm.removeItem(at: old)
        try? fm.moveItem(at: logURL, to: old)
    }
    if let h = try? FileHandle(forWritingTo: logURL) {
        h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
    } else {
        try? Data(line.utf8).write(to: logURL)
    }
}
