import Engine
import Foundation

do {
  try runEngine(Array(CommandLine.arguments.dropFirst()))
} catch {
  FileHandle.standardError.write(Data("v2t-engine: \(error)\n".utf8))
  exit(1)
}
