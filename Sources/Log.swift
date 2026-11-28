import Foundation

/// Logs to stderr and to ~/Library/Logs/KeyBeat.log.
func klog(_ message: String) {
    let line = "\(Date().formatted(date: .omitted, time: .standard)) \(message)\n"
    FileHandle.standardError.write(Data(line.utf8))
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/KeyBeat.log")
    if let h = try? FileHandle(forWritingTo: url) {
        h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
    } else {
        try? Data(line.utf8).write(to: url)
    }
}
