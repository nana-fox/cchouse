import Foundation

/// Account presence controls the guide; installed runtime files remain reusable.
struct FirstUseScreenSpec: Equatable, Encodable {
    let showsGuide: Bool
    let startsAtConfiguration: Bool

    static func derive(hasAccounts: Bool, hasDraft: Bool) -> Self {
        let guide = !hasAccounts
        return Self(showsGuide: guide, startsAtConfiguration: guide && hasDraft)
    }
}
