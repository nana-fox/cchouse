import CCHCore
import Foundation

/// Process-local state under AccountStore's accountLock. Only this file can mutate it.
/// Closing admission revokes permits immediately, leaving durable journals for the next launch.
final class AccountTxnLeases {
    fileprivate var owners: [AccountID: AccountTxn.Permit] = [:]
    fileprivate var recovering: [AccountID: UUID] = [:]
    fileprivate(set) var writesClosed = false

    func hasOwner(_ id: AccountID) -> Bool { owners[id] != nil }
}

extension AccountStore {
    func reserve(_ kind: AccountTxn.Kind, for id: AccountID) -> AccountTxn.Permit? {
        withAccountLock {
            guard !leases.writesClosed, state(of: id) == .idle else { return nil }
            let permit = AccountTxn.Permit(account: id, kind: kind)
            leases.owners[id] = permit
            return permit
        }
    }

    func closeAccountWrites() {
        withAccountLock {
            leases.writesClosed = true
            leases.owners.removeAll()
        }
    }

    /// False once quit has revoked every write permit (`closeAccountWrites`).
    var accountWritesOpen: Bool { withAccountLock { !leases.writesClosed } }

    func requireWritesOpen() throws {
        if leases.writesClosed { throw StoreError.quitting }
    }

    func state(of id: AccountID, owner: AccountTxn.Permit? = nil) -> AccountTxn.State {
        withAccountLock {
            if legacyPending(id) { return .blocked(nil) }
            if let replay = leases.recovering[id] { return .recovering(replay) }
            let permit = leases.owners[id]
            if let permit, permit != owner { return .operating(permit) }
            if transactionPending(id) {
                let record = try? journal(id)
                return .blocked(record?.kind)
            }
            if let permit { return .operating(permit) }
            guard let aliases = try? accountAliases(), aliases[id] == nil else { return .blocked(nil) }
            if (try? isDefinitelyAbsent(paths.accountDir(id))) == true { return .absent }
            return (try? readConfig(id)) == nil ? .blocked(nil) : .idle
        }
    }

    func release(_ permit: AccountTxn.Permit) {
        withAccountLock {
            if leases.owners[permit.account] == permit { leases.owners[permit.account] = nil }
        }
    }

    func requireOwner(_ id: AccountID, _ owner: AccountTxn.Permit?, kind: AccountTxn.Kind? = nil) throws {
        try requireWritesOpen()
        guard leases.owners[id] == owner,
              owner == nil || kind == nil || owner?.kind == kind else { throw StoreError.transactionPending(id) }
    }

    // Caller holds accountLock for the entire replay, including checkpoint callbacks.
    func withRecovery<T>(_ id: AccountID, operation: UUID, _ body: () throws -> T) rethrows -> T {
        leases.recovering[id] = operation
        defer { leases.recovering[id] = nil }
        return try body()
    }
}
