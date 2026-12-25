import Foundation

/// Runtime grouping and classification must agree even on blank bundle IDs.
func normalizedIdentifier(_ value: String?) -> String? {
  guard let value, !value.isEmpty else { return nil }
  let whitespace = CharacterSet.whitespacesAndNewlines
  guard value.unicodeScalars.first.map(whitespace.contains) == true
    || value.unicodeScalars.last.map(whitespace.contains) == true else { return value }
  let trimmed = value.trimmingCharacters(in: whitespace)
  return trimmed.isEmpty ? nil : trimmed
}

public struct IdentityAssessor: Sendable {
  public init() {}

  public func classify(_ observations: [RawSourceItemObservation]) -> [ClassifiedSourceItem] {
    // Keep the scanner's physical order. Only unordered callers need a sort.
    let bundles = observations.map { normalizedIdentifier($0.bundleIdentifier) }
    var siblings: [String: [Int]] = [:]
    var ordered = true
    func precedes(_ a: Int, _ b: Int) -> Bool {
      let lhs = observations[a], rhs = observations[b]
      return (lhs.observedOrder, lhs.runtimeID) < (rhs.observedOrder, rhs.runtimeID)
    }
    for i in observations.indices {
      if i > 0 && precedes(i, i - 1) { ordered = false }
      // Unverified windows cannot establish a singleton or contribute a rank.
      if let bundle = bundles[i], observations[i].role == "AXMenuBarItem" {
        siblings[bundle, default: []].append(i)
      }
    }

    var identities: [Int: IdentityAssessment] = [:]
    for (bundle, indices) in siblings where indices.count > 1 {
      let identifiers = indices.map { persistableIdentifier(observations[$0].metadata.identifierCandidate) }
      let counts = identifiers.compactMap { $0 }.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
      let windows = indices.compactMap { observations[$0].statusWindowIdentifier }
      // Rank by window creation order only if the entire group is bound (ADR 0009).
      let ranks = windows.count == indices.count && Set(windows).count == windows.count
        ? Dictionary(uniqueKeysWithValues: zip(windows.sorted(), windows.indices)) : [:]
      for (i, identifier) in zip(indices, identifiers) {
        if let identifier, counts[identifier] == 1 {
          // The runtime discriminator stays the same when a singleton gains a sibling.
          identities[i] = IdentityAssessment(status: .provisionalDiscriminator,
            provisionalKey: .init(bundleIdentifier: bundle, discriminatorCandidate: identifier),
            reason: "The AXIdentifier is unique in this bundle and uses only identifier-safe characters.",
            persistentKey: "\(bundle)#ax:\(identifier)")
        } else if let window = observations[i].statusWindowIdentifier, let rank = ranks[window] {
          identities[i] = IdentityAssessment(status: .provisionalDiscriminator,
            provisionalKey: .init(bundleIdentifier: bundle, discriminatorCandidate: "rank:\(rank)"),
            reason: "Sibling items are told apart by status-window creation order.",
            persistentKey: "\(bundle)#w\(rank)")
        } else {
          identities[i] = IdentityAssessment(status: .ambiguous, provisionalKey: nil,
            reason: "Multiple Source Items from this bundle lack a unique non-content discriminator.")
        }
      }
    }

    func classifyItem(_ i: Int) -> ClassifiedSourceItem {
      let item = observations[i], bundle = bundles[i]
      return ClassifiedSourceItem(observation: item,
        identity: identities[i] ?? identity(for: item, bundle: bundle),
        manageability: manageability(for: item, bundle: bundle))
    }
    if ordered { return observations.indices.map(classifyItem) }
    return observations.indices.sorted(by: precedes).map(classifyItem)
  }

  private func identity(for item: RawSourceItemObservation, bundle: String?) -> IdentityAssessment {
    guard let bundle else {
      return IdentityAssessment(status: .ambiguous, provisionalKey: nil,
        reason: "The source process has no bundle identifier.")
    }
    guard item.role == "AXMenuBarItem" else {
      let window = item.statusWindowIdentifier.map(String.init) ?? item.runtimeID
      return IdentityAssessment(status: .provisionalBundleIdentity,
        provisionalKey: .init(bundleIdentifier: bundle, discriminatorCandidate: "window:\(window)"),
        reason: "A status window without a verified Accessibility item is tracked at runtime only.")
    }
    // A singleton's unfiltered AX identifier must not alias a generated rank: or window: key.
    let identifier = normalizedIdentifier(item.metadata.identifierCandidate).map { $0.contains(":") ? "ax:\($0)" : $0 }
    return IdentityAssessment(status: identifier == nil ? .provisionalBundleIdentity : .provisionalDiscriminator,
      provisionalKey: .init(bundleIdentifier: bundle, discriminatorCandidate: identifier),
      reason: identifier == nil
        ? "Only one Source Item from this bundle is currently observed."
        : "The AXIdentifier is provisionally useful; only the bundle identifier is persisted for a single item.",
      persistentKey: bundle)
  }

  /// Only short identifier-shaped values may become part of a saved key.
  func persistableIdentifier(_ value: String?) -> String? {
    guard let value = normalizedIdentifier(value), value.utf8.count <= 64,
      value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) })
    else { return nil }
    return value
  }

  private func manageability(for item: RawSourceItemObservation, bundle: String?) -> ManageabilityAssessment {
    guard item.role == "AXMenuBarItem" else {
      return .init(status: .protected,
        reason: "The visible status window has no verified Accessibility Source Item. Keep it visible.")
    }
    guard let bundle else {
      return .init(status: .protected, reason: "Ownership cannot be attributed to a source bundle without mutation.")
    }
    guard !bundle.hasPrefix("com.apple.") else {
      return .init(status: .protected, reason: "Apple system items have no validated safe movement path.")
    }
    guard item.frame?.isUsable == true else {
      return .init(status: .protected, reason: "No usable Accessibility geometry is available for safe interaction.")
    }
    guard item.actions.contains("AXPress") else {
      return .init(status: .requiresValidation,
        reason: "AXPress is unavailable; a later non-mutating capability probe must establish a safe activation path.")
    }
    return .init(status: .candidate, reason: "Public Accessibility metadata exposes geometry and AXPress.")
  }
}
