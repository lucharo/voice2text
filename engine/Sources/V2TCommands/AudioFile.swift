import Foundation

/// Any recording as the models take it: 16 kHz, one channel.
enum AudioFile {
  struct Problem: Error, CustomStringConvertible {
    let description: String
    /// Whether the audio is at fault, not this Mac.
    let isTheAudio: Bool
  }

  /// `folders`: where to look for ffmpeg.
  static func samples(in file: URL, folders: [String]) async throws -> [Float] {
    let data = try Data(contentsOf: file, options: .mappedIfSafe)
    if let samples = wav(data) { return samples }
    return try await decode(file, folders: folders)
  }

  /// The same of a file that is only in memory, named `name`.
  static func samples(of data: Data, named name: String, folders: [String]) async throws -> [Float] {
    if let samples = wav(data) { return samples }
    // a file, not a pipe: an MP4 with its index at the end has to be read twice
    var file = FileManager.default.temporaryDirectory.appendingPathComponent("v2t-\(UUID().uuidString)")
    let kind = URL(fileURLWithPath: name).pathExtension
    if !kind.isEmpty, kind.count <= 16 { file.appendPathExtension(kind) }
    defer { try? FileManager.default.removeItem(at: file) }
    guard FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
      throw Problem(description: "could not write \(file.path)", isTheAudio: false)
    }
    do { return try await decode(file, folders: folders) } catch let problem as Problem where problem.isTheAudio {
      throw Problem(description: "could not decode the audio in \(name.isEmpty ? "file" : name)", isTheAudio: true)
    }
  }

  /// A WAV file that needs no converting: 16 bits, 16 kHz, its channels mixed to one. Nil for any other file.
  static func wav(_ data: Data) -> [Float]? {
    data.withUnsafeBytes { bytes in
      func word(_ at: Int) -> UInt16 { UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: at, as: UInt16.self)) }
      func long(_ at: Int) -> Int { Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: at, as: UInt32.self))) }
      func name(_ at: Int) -> String { String(decoding: bytes[at..<at + 4], as: UTF8.self) }
      guard bytes.count >= 12, name(0) == "RIFF", name(8) == "WAVE" else { return nil }
      var at = 12, channels = 0
      while at + 8 <= bytes.count {
        let start = at + 8, size = min(long(at + 4), bytes.count - start)  // a file still being written says too much
        switch name(at) {
        case "fmt ":
          guard size >= 16, word(start) == 1, long(start + 4) == 16_000, word(start + 14) == 16 else { return nil }
          channels = Int(word(start + 2))
        case "data":
          return channels > 0 ? mix(UnsafeRawBufferPointer(rebasing: bytes[start..<start + size]), channels) : nil
        default: break
        }
        at = start + size + size % 2
      }
      return nil
    }
  }

  private static func mix(_ bytes: UnsafeRawBufferPointer, _ channels: Int) -> [Float] {
    (0..<bytes.count / 2 / channels).map { frame in
      var sum: Float = 0
      for channel in 0..<channels {
        sum += Float(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: (frame * channels + channel) * 2, as: Int16.self)))
      }
      return sum / Float(channels) / 32768
    }
  }

  private static func decode(_ file: URL, folders: [String]) async throws -> [Float] {
    guard let ffmpeg = folders.map({ $0 + "/ffmpeg" }).first(where: FileManager.default.isExecutableFile) else {
      throw Problem(description: "ffmpeg is not installed (brew install ffmpeg)", isTheAudio: false)
    }
    return try await withCheckedThrowingContinuation { done in
      DispatchQueue.global(qos: .userInitiated).async {
        done.resume(
          with: Result {
            let process = Process(), out = Pipe()
            process.executableURL = URL(fileURLWithPath: ffmpeg)
            process.arguments = [
              "-nostdin", "-i", file.path, "-f", "s16le", "-ac", "1", "-acodec", "pcm_s16le", "-ar", "16000", "-",
            ]
            (process.standardOutput, process.standardError) = (out, FileHandle.nullDevice)
            try process.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
              throw Problem(description: "could not decode the audio in \(file.lastPathComponent)", isTheAudio: true)
            }
            return data.withUnsafeBytes { mix($0, 1) }
          })
      }
    }
  }
}
