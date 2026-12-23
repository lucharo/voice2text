import Darwin

/// Files kept in memory for as long as this lives, as v2t/priority.py's `PinnedFiles` keeps them. macOS drops an idle
/// model's weights first when memory is short, and the next dictation waits while they are read again. The files are
/// mapped once more here, so Core ML's own mappings are left alone; both share the same memory.
final class PinnedFiles: Sendable {
  let paths: [String]
  private let mappings: [(address: UInt, count: Int)]
  var bytes: Int { mappings.reduce(0) { $0 + $1.count } }

  /// Pins what it can of `paths`, up to `limit` bytes in all.
  init(_ paths: [String], limit: Int = 128 << 20) {
    var pinned: [String] = [], mappings: [(address: UInt, count: Int)] = [], left = limit
    for path in paths {
      guard let mapping = Self.pin(path, atMost: left) else { continue }
      pinned.append(path)
      mappings.append((UInt(bitPattern: mapping.baseAddress), mapping.count))
      left -= mapping.count
    }
    (self.paths, self.mappings) = (pinned, mappings)
  }

  deinit {
    for mapping in mappings { munmap(UnsafeMutableRawPointer(bitPattern: mapping.address), mapping.count) }  // unlocks too
  }

  private static func pin(_ path: String, atMost limit: Int) -> UnsafeRawBufferPointer? {
    let file = open(path, O_RDONLY)
    guard file >= 0 else { return nil }
    defer { close(file) }
    var facts = stat()
    guard fstat(file, &facts) == 0, facts.st_size > 0, facts.st_size <= limit else { return nil }
    let count = Int(facts.st_size)
    guard let address = mmap(nil, count, PROT_READ, MAP_SHARED, file, 0), address != MAP_FAILED else { return nil }
    guard mlock(address, count) == 0 else {
      munmap(address, count)
      return nil
    }
    return UnsafeRawBufferPointer(start: address, count: count)
  }

  /// The compiled weights Core ML has mapped into this process for the models it runs on the CPU, 36 MB for Parakeet v3.
  static func mappedByCoreML() -> Set<String> {
    var found: Set<String> = [], address: UInt64 = 0
    var region = proc_regionwithpathinfo()
    let size = Int32(MemoryLayout<proc_regionwithpathinfo>.size)
    while proc_pidinfo(getpid(), PROC_PIDREGIONPATHINFO, address, &region, size) > 0 {
      let path = withUnsafeBytes(of: region.prp_vip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
      if path.contains("e5bundlecache") || path.hasSuffix(".bnnsir") { found.insert(path) }
      let next = region.prp_prinfo.pri_address + region.prp_prinfo.pri_size
      guard next > address else { break }
      address = next
    }
    return found
  }
}
