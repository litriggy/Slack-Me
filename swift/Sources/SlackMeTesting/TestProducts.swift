import Foundation
import SlackMeKit

/// Where `swift build` put this run's products: the folder of the test bundle these helpers are linked into
/// (`.build/debug`, or the --scratch-path's). Bundle(for:) finds it under swift-testing too, where Bundle.allBundles
/// lists no .xctest and Bundle.main is the test runner.
public enum TestProducts {
  private final class Anchor {}

  public static var dir: String { JSPath.dirname(Bundle(for: Anchor.self).bundlePath) }

  /// An executable built next to the test bundle (slackme-guard, slackme-bot, slackme-save); nil when it is not there
  /// (`swift build` first, with the same --scratch-path). Never another build's binary from the checkout's
  /// `.build/debug`: a test must run what this build made.
  public static func executable(_ name: String) -> String? {
    let p = JSPath.join(dir, name)
    return FileManager.default.isExecutableFile(atPath: p) ? p : nil
  }
}
