import Foundation

/// Brings `memory` back where macOS compressed it or swapped it out while it sat unused (`touch_pages` in v2t/backends.py).
public func pageIn(_ memory: UnsafeRawBufferPointer) {
  pageIn(memory, lock: { mlock($0, $1) == 0 }, read: { $0.load(as: UInt8.self) })
}

func pageIn(
  _ memory: UnsafeRawBufferPointer, lock: (UnsafeRawPointer, Int) -> Bool, read: (UnsafeRawPointer) -> UInt8
) {
  guard let start = memory.baseAddress, !memory.isEmpty else { return }
  let page = Int(getpagesize()), offset = Int(bitPattern: start) % page
  // locking reads every page in, faster than one by one; none is kept locked
  if lock(start - offset, offset + memory.count) {
    munlock(start - offset, offset + memory.count)
  } else {  // more than macOS lets a program lock
    var sum = read(start)
    for at in stride(from: page - offset, to: memory.count, by: page) { sum &+= read(start + at) }
    use(sum)
  }
}

/// Not optimised, so that the compiler keeps the reads behind `value`, which nothing else needs.
@inline(never) @_optimize(none) private func use(_ value: UInt8) {}
