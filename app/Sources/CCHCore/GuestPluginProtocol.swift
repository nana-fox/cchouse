import Foundation

public enum GuestPluginProtocol {
    public enum Sweep: String, Sendable {
        case clean, sweeping, residual, unknown
    }

    public struct Peer: Equatable, Sendable {
        public let bootID: String
        public let host: Bool
        public let sweep: Sweep
        public let generation: UInt64
        public let supportsSync: Bool
        public let supportsManagement: Bool
        public let supportsConsole: Bool
        public let supportsTrial: Bool

        public init?(_ body: [String: SendableJSON]) {
            guard let boot = body["guestd_boot_id"]?.string, Self.validInstance(boot) else { return nil }
            bootID = boot
            host = body["capabilities"]?.strings?.contains("plugin_host") == true
            sweep = body["plugin_sweep_state"]?.string.flatMap(Sweep.init(rawValue:)) ?? .unknown
            generation = body["plugin_sync_generation"]?.uint64 ?? 0
            supportsManagement = host && body["capabilities"]?.strings?.contains("plugin_manage_v1") == true
            supportsConsole = supportsManagement && body["capabilities"]?.strings?.contains("plugin_console") == true
            supportsTrial = host && body["capabilities"]?.strings?.contains("plugin_trial_v1") == true
            supportsSync = body["plugin_sync_generation"]?.uint64 != nil || host
        }

        fileprivate static func validInstance(_ value: String) -> Bool {
            value.utf8.count == 32 && value.utf8.allSatisfy {
                (48...57).contains($0) || (97...102).contains($0)
            }
        }
    }

    public struct Item: Codable, Equatable, Sendable {
        public let id: String
        public let version: String
        public let sha256: String
        public let treeSHA256: String
        public let entry: String
        public let enabled: Bool
        public let console: Bool?

        enum CodingKeys: String, CodingKey {
            case id, version, sha256, treeSHA256 = "tree_sha256", entry, enabled, console
        }

        public init(id: String, version: String, sha256: String, treeSHA256: String, entry: String, enabled: Bool, console: Bool? = nil) {
            self.id = id
            self.version = version
            self.sha256 = sha256
            self.treeSHA256 = treeSHA256
            self.entry = entry
            self.enabled = enabled
            self.console = console
        }

        var valid: Bool {
            (console != true || id == "magpie") && PluginRules.validID(id) && PluginRules.validVersion(version) && PluginRules.validDigest(sha256)
                && PluginRules.validDigest(treeSHA256) && PluginRules.pathComponents(entry) != nil
        }
    }

    public struct Trial: Equatable, Sendable {
        public let bootID: String
        public let item: Item

        public init(bootID: String, item: Item) {
            self.bootID = bootID
            self.item = item
        }

        var valid: Bool {
            Peer.validInstance(bootID) && item.valid && item.enabled && item.console != true && item.id == "magpie"
        }

        public func result(_ body: [String: SendableJSON]) -> Bool? {
            guard valid, body["guestd_boot_id"]?.string == bootID,
                  body["sha256"]?.string == item.sha256, body["tree_sha256"]?.string == item.treeSHA256,
                  body["clean"]?.bool == true else { return nil }
            return body["healthy"]?.bool
        }
    }

    public struct Sync: Equatable, Sendable {
        public let bootID: String
        public let generation: UInt64
        public let items: [Item]
        public let stopIDs: [String]

        public init(bootID: String, generation: UInt64, items: [Item], stopIDs: [String] = []) {
            self.bootID = bootID
            self.generation = generation
            self.items = items
            self.stopIDs = stopIDs
        }

        var valid: Bool {
            Peer.validInstance(bootID) && generation > 0 && items.count <= 32 && stopIDs.count <= 256
                && items.allSatisfy(\.valid) && stopIDs.allSatisfy(PluginRules.validID)
                && Set(items.map(\.id)).count == items.count && Set(stopIDs).count == stopIDs.count
                && Set(stopIDs).isDisjoint(with: items.filter(\.enabled).map(\.id))
        }

        public func response(_ body: [String: SendableJSON]) -> Snapshot? {
            guard body["guestd_boot_id"]?.string == bootID, body["sync_generation"]?.uint64 == generation,
                  let ready = body["forward_ready"]?.bool, case .array(let rows) = body["results"],
                  rows.count <= 1024 + items.count + stopIDs.count else { return nil }
            var results: [String: Status] = [:]
            for row in rows {
                guard case .object(let fields) = row, let status = Status(fields),
                      results.updateValue(status, forKey: status.id) == nil else { return nil }
            }
            guard (items.map(\.id) + stopIDs).allSatisfy({ results[$0] != nil }) else { return nil }
            let sweep = body["plugin_sweep_state"]?.string.flatMap(Sweep.init(rawValue:)) ?? .unknown
            return Snapshot(bootID: bootID, generation: generation, ready: ready, sweep: sweep, results: results)
        }
    }

    public struct Status: Equatable, Sendable {
        public enum State: String, Sendable { case starting, running, stopped, failed, absent }

        public let id: String
        public let state: State
        public let instanceID: String?
        public let code: String?

        init?(_ fields: [String: SendableJSON]) {
            guard let id = fields["id"]?.string, PluginRules.validID(id),
                  let value = fields["state"]?.string, let state = State(rawValue: value) else { return nil }
            let instance = fields["instance_id"]?.string
            guard instance.map(Peer.validInstance) ?? (state != .running),
                  fields["instance_id"] == nil || instance != nil else { return nil }
            self.id = id
            self.state = state
            self.instanceID = instance
            // Guest errors are an enum on the wire. Never carry arbitrary guest strings into UI or logs.
            self.code = fields["code"]?.string.flatMap { Self.codes.contains($0) ? $0 : nil }
        }

        private static let codes: Set<String> = [
            "unsupported", "artifact_mismatch", "manifest_invalid", "uid_conflict", "data_dir_invalid",
            "mask_failed", "spawn_failed", "endpoint_unverified", "unhealthy", "stop_timeout"
        ]
    }

    public struct Snapshot: Equatable, Sendable {
        public let bootID: String
        public let generation: UInt64
        public var ready: Bool
        public let sweep: Sweep
        public var results: [String: Status]

        public func provesStopped(_ id: String) -> Bool {
            guard sweep == .clean, let state = results[id]?.state else { return false }
            return state == .stopped || state == .absent
        }

        public var provesEmpty: Bool { sweep == .clean && results.values.allSatisfy { $0.state == .stopped } }
    }

    static func decodeEvent(_ name: String, fields: [String: SendableJSON]) -> GuestProtocol.Event? {
        guard let boot = fields["guestd_boot_id"]?.string, Peer.validInstance(boot) else { return nil }
        if name == "plugin_forward", let ready = fields["ready"]?.bool {
            return .pluginForward(bootID: boot, ready: ready)
        }
        guard name == "plugin_state", let generation = fields["sync_generation"]?.uint64, generation > 0,
              let status = Status(fields), status.state != .absent else { return nil }
        return .pluginState(bootID: boot, generation: generation, status: status)
    }

    public struct Handshake: Equatable, Sendable {
        public let bootID: String
        public let generation: UInt64
        public let pluginID: String
        public let instanceID: String

        public init(bootID: String, generation: UInt64, pluginID: String, instanceID: String) {
            self.bootID = bootID
            self.generation = generation
            self.pluginID = pluginID
            self.instanceID = instanceID
        }

        public func line() throws -> Data {
            guard Peer.validInstance(bootID), Peer.validInstance(instanceID), generation > 0,
                  PluginRules.validID(pluginID) else { throw PluginJSON.Invalid.document }
            var bytes = try JSONSerialization.data(withJSONObject: [
                "v": 1, "guestd_boot_id": bootID, "sync_generation": generation,
                "plugin_id": pluginID, "instance_id": instanceID
            ], options: .sortedKeys)
            bytes.append(10)
            return bytes
        }

        public static func acceptsReply(_ bytes: Data) -> Bool {
            guard let reply = try? PluginJSON.decode(Reply.self, from: bytes, limit: 255) else { return false }
            return reply.ok
        }

        private struct Reply: Decodable {
            let ok: Bool
            enum Keys: String, CodingKey, CaseIterable { case ok }
            init(from decoder: Decoder) throws {
                ok = try PluginJSON.closed(decoder, keys: Keys.self).decode(Bool.self, forKey: .ok)
            }
        }
    }
}

extension GuestPluginProtocol {
    public struct Management: Sendable {
        public enum Action: String, Sendable { case inspect, recheck }
        public enum Failure: Error { case unavailable, unsupported, environmentUnsupported }
        public let pluginID: String
        public let instanceID: String
        public let action: Action
        public var timeout: TimeInterval { action == .recheck ? 13 : 8 }

        public init(pluginID: String, instanceID: String, action: Action) {
            self.pluginID = pluginID
            self.instanceID = instanceID
            self.action = action
        }

        public func line(id: String) throws -> Data {
            guard let number = UInt64(id), number > 0, String(number) == id,
                  PluginRules.validID(pluginID), Peer.validInstance(instanceID) else { throw Failure.unavailable }
            var data = try JSONSerialization.data(withJSONObject: [
                "id": id, "op": "plugin_manage", "plugin_id": pluginID, "instance_id": instanceID,
                "action": action.rawValue, "body": [String: String]()
            ], options: .sortedKeys)
            data.append(10)
            guard data.count <= 16384 else { throw Failure.unavailable }
            return data
        }

        public enum Models: String, Sendable { case unknown, empty, available }

        public struct Directory: Equatable, Sendable {
            public let models: Models
            public let complete: Bool
            public let total: Int
            public let providers: [Provider]
        }

        public struct Provider: Equatable, Sendable {
            public enum Kind: String, Sendable { case subscription, api, other }
            public enum Source: String, Sendable { case configured, discovered }
            public let id: String
            public let name: String
            public let kind: Kind
            public let source: Source
            public let enabled: Bool
            public let modelCount: Int?
        }

        private static let names: Set<String> = [
            "Claude Code", "ChatGPT", "Codex", "Copilot", "GitHub Copilot", "Gemini", "Gemini CLI",
            "Anthropic", "OpenAI", "Google", "OpenRouter", "DeepSeek", "自定义服务", "其他扩展来源"
        ]

        private static func allowed(_ name: String) -> Bool {
            if names.contains(name) { return true }
            guard let space = name.lastIndex(of: " "), names.contains(String(name[..<space])) else { return false }
            let suffix = name[name.index(after: space)...]
            guard let number = Int(suffix) else { return false }
            return (1...32).contains(number) && String(number) == suffix
        }

        /// Validate the original frame. No free-form account, error or configuration
        /// fields are carried into the presentation layer.
        public static func decode(_ line: Data, id: String) throws -> Directory {
            guard line.count < 65536, (try? PluginJSON.rejectDuplicateKeys(line, allowNull: true)) != nil,
                  let raw = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                throw Failure.unavailable
            }
            let fields = raw.mapValues(SendableJSON.init)
            guard fields["id"]?.string == id, let ok = fields["ok"]?.bool else { throw Failure.unavailable }
            if !ok {
                if fields.count == 4, fields["code"]?.string == "unsupported", fields["error"] == fields["code"] {
                    throw Failure.unsupported
                }
                throw Failure.unavailable
            }
            guard fields.count == 3, case .object(let body) = fields["body"], body.count == 5,
                  let revision = body["revision"]?.string, Peer.validInstance(revision),
                  let models = body["models"]?.string.flatMap(Models.init(rawValue:)),
                  let complete = body["complete"]?.bool, let total = body["total"]?.uint64, total <= Int32.max,
                  case .array(let rows) = body["providers"], rows.count == min(Int(total), 32) else {
                throw Failure.unavailable
            }
            var ids = Set<String>()
            let providers = try rows.map { row -> Provider in
                guard case .object(let item) = row, item.count == 6,
                      let id = item["id"]?.string, Peer.validInstance(id), ids.insert(id).inserted,
                      let name = item["name"]?.string, allowed(name),
                      let kind = item["kind"]?.string.flatMap(Provider.Kind.init(rawValue:)),
                      let source = item["source"]?.string.flatMap(Provider.Source.init(rawValue:)),
                      let enabled = item["enabled"]?.bool, let count = item["model_count"],
                      count == .null || (count.uint64 ?? .max) <= Int32.max else { throw Failure.unavailable }
                return Provider(id: id, name: name, kind: kind, source: source, enabled: enabled,
                                modelCount: count.uint64.map(Int.init))
            }
            return Directory(models: models, complete: complete, total: Int(total), providers: providers)
        }
    }
}
