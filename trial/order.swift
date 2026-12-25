// order: the owners of the ordinary windows on screen, front to back, and the active app
import AppKit
let w = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as! [[String: Any]]
let names = w.filter { ($0[kCGWindowLayer as String] as? Int) == 0 }.compactMap { $0[kCGWindowOwnerName as String] as? String }
print(names.prefix(4).joined(separator: " > "), "| active:", NSWorkspace.shared.frontmostApplication?.localizedName ?? "none")
