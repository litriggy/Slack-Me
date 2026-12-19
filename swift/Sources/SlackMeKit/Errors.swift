import Foundation

/// An error that carries the JS `name` and `message` TS would have: TS slices `e.message` into posts and logs
/// (`(e as Error).message.slice(0, 160)`) and health.ts classifies by it. Every wave's errors conform, so that text
/// stays identical.
public protocol JSErrorConvertible: Error {
  var jsName: String { get }
  var jsMessage: String { get }
}

/// A plain `new Error(message)`.
public struct BotError: JSErrorConvertible, CustomStringConvertible, Equatable {
  public var message: String
  public var name: String
  public init(_ message: String, name: String = "Error") {
    self.message = message
    self.name = name
  }
  public var jsName: String { name }
  public var jsMessage: String { message }
  public var description: String { message }
}

extension JSONParseError: JSErrorConvertible {
  public var jsName: String { name }
  public var jsMessage: String { message }
}

extension JSBigIntError: JSErrorConvertible {
  public var jsName: String { "SyntaxError" }
  public var jsMessage: String { message }
}

/// `(e as Error).message` for any Swift error.
public func jsMessage(_ e: any Error) -> String {
  if let j = e as? JSErrorConvertible { return j.jsMessage }
  if e is CancellationError { return "The operation was aborted" }
  return String(describing: e)
}

/// `(e as Error).name`.
public func jsName(_ e: any Error) -> String { (e as? JSErrorConvertible)?.jsName ?? "Error" }
