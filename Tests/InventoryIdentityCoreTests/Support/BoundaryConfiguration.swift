import Foundation

struct BoundaryConfiguration: Equatable, Sendable {
  static let defaultExpandedWidth = 400.0
  static let allowedExpandedWidth = 80.0...2_000.0
  static let defaultPollingInterval = 0.25
  static let allowedPollingInterval = 0.1...5.0

  let expandedWidth: Double
  let targetBundleIdentifier: String?
  let executeCorrection: Bool
  let pollingInterval: Double

  init(
    expandedWidth: Double = defaultExpandedWidth,
    targetBundleIdentifier: String? = nil,
    executeCorrection: Bool = false,
    pollingInterval: Double = defaultPollingInterval
  ) throws {
    guard Self.allowedExpandedWidth.contains(expandedWidth) else {
      throw BoundaryConfigurationError(
        "Expanded width must be between "
          + "\(Int(Self.allowedExpandedWidth.lowerBound)) and "
          + "\(Int(Self.allowedExpandedWidth.upperBound)) points."
      )
    }
    guard Self.allowedPollingInterval.contains(pollingInterval) else {
      throw BoundaryConfigurationError(
        "Polling interval must be between "
          + "\(Self.allowedPollingInterval.lowerBound) and "
          + "\(Self.allowedPollingInterval.upperBound) seconds."
      )
    }
    let targetBundleIdentifier = targetBundleIdentifier?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard targetBundleIdentifier?.isEmpty != true else {
      throw BoundaryConfigurationError(
        "--target-bundle-id cannot be empty."
      )
    }
    guard !executeCorrection || targetBundleIdentifier != nil else {
      throw BoundaryConfigurationError(
        "--execute-correction requires --target-bundle-id."
      )
    }
    guard
      !executeCorrection
        || targetBundleIdentifier?.hasPrefix("com.apple.") != true
    else {
      throw BoundaryConfigurationError(
        "Live correction rejects Apple system bundle identifiers."
      )
    }
    self.expandedWidth = expandedWidth
    self.targetBundleIdentifier = targetBundleIdentifier
    self.executeCorrection = executeCorrection
    self.pollingInterval = pollingInterval
  }

  init(arguments: [String]) throws {
    var options = arguments.dropFirst().makeIterator()
    var width = Self.defaultExpandedWidth
    var interval = Self.defaultPollingInterval
    var target: String?
    var execute = false

    func number(_ option: String) throws -> Double {
      guard let raw = options.next(), let value = Double(raw) else {
        throw BoundaryConfigurationError("\(option) requires a numeric value.")
      }
      return value
    }
    while let option = options.next() {
      switch option {
      case "--expanded-width": width = try number(option)
      case "--poll-interval": interval = try number(option)
      case "--execute-correction": execute = true
      case "--target-bundle-id":
        guard let value = options.next() else { throw BoundaryConfigurationError("\(option) requires a value.") }
        target = value
      default: throw BoundaryConfigurationError("Unknown option: \(option)")
      }
    }
    try self.init(expandedWidth: width, targetBundleIdentifier: target,
      executeCorrection: execute, pollingInterval: interval)
  }
}

struct BoundaryConfigurationError: Error, Equatable,
  CustomStringConvertible
{
  let description: String

  init(_ description: String) {
    self.description = description
  }
}
