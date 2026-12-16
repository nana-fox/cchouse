import Foundation

/// Desktop control on the existing guestd control connection (guest-vsock §2.5).
public enum DesktopGuest {
    public static let controlCapability = "desktop_control_v1"
    public static let appsCapability = "desktop_apps_v1"
    public static let oauthCapability = "desktop_oauth_v1"
    public static let maxFrame = 65_536
    public static let maxPolicyFrame = 44_685
    public static let appID = DesktopAppRules.appID

    public enum EventName: String, CaseIterable, Sendable {
        case state = "desktop_state", focus = "desktop_focus", job = "desktop_job"
        case quiesced = "desktop_quiesced"
        /// Deprecated: retained only for decoding events from un-restarted older `cch-guestd`
        /// instances. Newer `cch-guestd` releases no longer emit `desktop_oauth` and drive
        /// workspace switches solely via `desktop_focus`.
        case oauth = "desktop_oauth"
    }

    public enum Code: String, Error, Sendable {
        case unsupported, invalidRequest = "invalid_request", staleInstance = "stale_instance"
        case staleGeneration = "stale_generation", notAllowed = "not_allowed", busy, noWindow = "no_window"
        case needsRestart = "needs_restart", resourceUnverified = "resource_unverified"
        case insufficientSpace = "insufficient_space", artifactUnverified = "artifact_unverified"
        case authorizationExpired = "authorization_expired", packageFailed = "package_failed"
        case stopUnverified = "stop_unverified", keyringUnavailable = "keyring_unavailable"
    }

    public enum Purpose: String, Sendable { case backup, package }
    public enum Kind: String, Codable, Sendable { case install, upgrade, uninstall }
    public enum Device: String, Sendable { case ready, missing, unverified }
    public enum Session: String, Sendable {
        case ready, legacy, starting, keyringUnavailable = "keyring_unavailable", unverified
    }
    public enum Resource: String, Sendable { case ready, insufficientMemory = "insufficient_memory", unverified }
    public enum Install: String, Sendable { case absent, installed, incomplete, unknown }
    public enum Run: String, Sendable { case stopped, starting, running, stopping, failed, unknown }
    public enum JobState: String, Sendable { case accepted, running, succeeded, failed, unknown }
    public enum Clearance: String, Sendable { case clear, busy, unknown }
    /// Deprecated: retained only for decoding `desktop_oauth` payloads from un-restarted older
    /// `cch-guestd` instances; newer `cch-guestd` releases no longer emit this event.
    public enum OAuthStage: String, Sendable { case browserOpened = "browser_opened", appActivated = "app_activated" }

    public static func newID() -> String {
        var rng = SystemRandomNumberGenerator()
        return (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &rng)) }.joined()
    }
    public static func validID(_ value: String) -> Bool { value.wholeMatch(of: #/[0-9a-f]{32}/#) != nil }
    static func validRequestID(_ value: String) -> Bool { value.wholeMatch(of: #/[A-Za-z0-9_-]{1,128}/#) != nil }
    static func validGeneration(_ number: UInt64, positive: Bool = false) -> Bool {
        number <= DesktopAppRules.maxInteger && (!positive || number > 0)
    }

    public struct Context: Equatable, Sendable {
        public let boot: String
        public let client: String
        public let generation: UInt64

        public init(boot: String, client: String, generation: UInt64) {
            self.boot = boot
            self.client = client
            self.generation = generation
        }

        public func sameConnection(as other: Self) -> Bool { boot == other.boot && client == other.client }

        init(_ body: Fields) throws {
            boot = try body.token("guestd_boot_id")
            client = try body.token("client_session_id")
            generation = try body.generation("session_generation")
        }
    }

    public enum StatusQuery: Equatable, Sendable { case job(String), lease(String) }
    public enum Activation: Equatable, Sendable { case browser, app(instance: String, policy: UInt64) }
    public enum Focus: Equatable, Sendable {
        case none, browser, app(instance: String)

        init(_ fields: Fields) throws {
            try fields.closed(["target", "app_id", "instance_id"])
            switch try fields.string("target") {
            case "none" where fields.values.count == 1: self = .none
            case "browser" where fields.values.count == 1: self = .browser
            case "app":
                try fields.app()
                self = .app(instance: try fields.token("instance_id"))
            default: throw Code.invalidRequest
            }
        }
    }

    public struct Authorization: Equatable, Sendable {
        public let appVersion: String
        public let manifestDigest: String
        public let indexSerial: UInt64
        public let indexDigest: String
        public let expiresAt: String

        public init(appVersion: String, manifestDigest: String, indexSerial: UInt64, indexDigest: String, expiresAt: String) {
            self.appVersion = appVersion
            self.manifestDigest = manifestDigest
            self.indexSerial = indexSerial
            self.indexDigest = indexDigest
            self.expiresAt = expiresAt
        }

        var valid: Bool {
            DebianVersion(appVersion) != nil && PluginRules.validDigest(manifestDigest) &&
                validGeneration(indexSerial, positive: true) && PluginRules.validDigest(indexDigest) &&
                DesktopAppRules.date(expiresAt) != nil
        }
    }

    public enum Package: Equatable, Sendable {
        case install(policy: UInt64, Authorization)
        case upgrade(policy: UInt64, Authorization)
        case uninstall

        public var kind: Kind {
            switch self {
            case .install: return .install
            case .upgrade: return .upgrade
            case .uninstall: return .uninstall
            }
        }
    }

    public enum Command: Equatable, Sendable {
        case status(StatusQuery? = nil)
        case policy(generation: UInt64, allowLaunch: Bool, allowInstall: Bool, revoked: [DesktopRevocation])
        case launch(policy: UInt64)
        case exit(instance: String)
        case activate(focus: String, Activation)
        case quiesce(lease: String, Purpose)
        case package(job: String, lease: String, Package)
        case release(lease: String)

        var op: String {
            switch self {
            case .status: return "desktop_status"
            case .policy: return "desktop_policy"
            case .launch: return "desktop_launch"
            case .exit: return "desktop_exit"
            case .activate: return "desktop_activate"
            case .quiesce: return "desktop_quiesce"
            case .package: return "desktop_package"
            case .release: return "desktop_release"
            }
        }

        func fields(session: UInt64) throws -> [String: Any] {
            func requireToken(_ token: String) throws {
                guard validID(token) else { throw Code.invalidRequest }
            }
            func requirePolicy(_ policy: UInt64) throws {
                guard validGeneration(policy, positive: true), session > 0 else { throw Code.invalidRequest }
            }
            switch self {
            case .status(nil):
                return [:]
            case .status(.job(let id)):
                try requireToken(id)
                return ["job_id": id]
            case .status(.lease(let id)):
                try requireToken(id)
                return ["lease_id": id]
            case .policy(let generation, let launch, let install, let revoked):
                guard validGeneration(generation, positive: true), DesktopRevocation.validate(revoked)
                else { throw Code.invalidRequest }
                return ["policy_generation": generation, "allow_launch": launch, "allow_install": install,
                        "revoked": revoked.map { ["app_id": $0.id, "app_version": $0.version] }]
            case .launch(let policy):
                try requirePolicy(policy)
                return ["app_id": appID, "policy_generation": policy]
            case .exit(let instance):
                try requireToken(instance)
                return ["app_id": appID, "instance_id": instance]
            case .activate(let focus, let target):
                try requireToken(focus)
                guard session > 0 else { throw Code.staleGeneration }
                switch target {
                case .browser: return ["focus_id": focus, "target": "browser"]
                case .app(let instance, let policy):
                    try requireToken(instance)
                    try requirePolicy(policy)
                    return ["focus_id": focus, "target": "app", "app_id": appID,
                            "instance_id": instance, "policy_generation": policy]
                }
            case .quiesce(let lease, let purpose):
                try requireToken(lease)
                return ["lease_id": lease, "purpose": purpose.rawValue]
            case .package(let job, let lease, let package):
                try requireToken(job)
                try requireToken(lease)
                var fields: [String: Any] = ["job_id": job, "lease_id": lease, "app_id": appID,
                                             "kind": package.kind.rawValue]
                switch package {
                case .uninstall: break
                case .install(let policy, let authorization), .upgrade(let policy, let authorization):
                    try requirePolicy(policy)
                    guard authorization.valid else { throw Code.invalidRequest }
                    fields["policy_generation"] = policy
                    fields["app_version"] = authorization.appVersion
                    fields["manifest_sha256"] = authorization.manifestDigest
                    fields["index_serial"] = authorization.indexSerial
                    fields["index_payload_sha256"] = authorization.indexDigest
                    fields["expires_at"] = authorization.expiresAt
                }
                return fields
            case .release(let lease):
                try requireToken(lease)
                return ["lease_id": lease]
            }
        }
    }

    public enum Request: Equatable, Sendable {
        case hello(boot: String, client: String, events: [EventName])
        case command(Context, Command)

        public var op: String {
            switch self {
            case .hello: return "desktop_hello"
            case .command(_, let command): return command.op
            }
        }

        public var interaction: Bool {
            if case .command(_, .launch) = self { return true }
            if case .command(_, .activate) = self { return true }
            return false
        }

        public func line(id: String) throws -> Data {
            guard validRequestID(id) else { throw Code.invalidRequest }
            var fields: [String: Any]
            let boot: String
            let client: String
            let limit: Int
            switch self {
            case .hello(let bootID, let clientID, let events):
                guard Set(events).count == events.count else { throw Code.invalidRequest }
                fields = ["events": events.map(\.rawValue)]
                boot = bootID
                client = clientID
                limit = maxFrame
            case .command(let context, let command):
                guard validGeneration(context.generation) else { throw Code.invalidRequest }
                fields = try command.fields(session: context.generation)
                fields["session_generation"] = context.generation
                boot = context.boot
                client = context.client
                limit = command.op == "desktop_policy" ? maxPolicyFrame : maxFrame
            }
            guard validID(boot), validID(client) else { throw Code.invalidRequest }
            fields["guestd_boot_id"] = boot
            fields["client_session_id"] = client
            fields["id"] = id
            fields["op"] = op
            var data = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])
            data.append(10)
            guard data.count <= limit else { throw Code.invalidRequest }
            return data
        }

        public func reply(_ values: [String: SendableJSON]) throws -> Reply {
            let body = Fields(values)
            let context = try Context(body)
            let payload: Reply.Payload
            let keys: Set<String>
            switch self {
            case .hello(let boot, let client, let requested):
                guard context.boot == boot, context.client == client, let raw = values["events"]?.strings
                else { throw Code.staleGeneration }
                let events = raw.compactMap(EventName.init(rawValue:))
                guard events.count == raw.count, Set(events).count == events.count,
                      Set(events).isSubset(of: Set(requested)) else { throw Code.invalidRequest }
                keys = ["events"]
                payload = .hello(events)
            case .command(let sent, let command):
                guard context.sameConnection(as: sent) else { throw Code.staleGeneration }
                if case .status = command {
                    guard context.generation >= sent.generation else { throw Code.staleGeneration }
                } else {
                    guard context == sent else { throw Code.staleGeneration }
                }

                switch command {
                case .status(let query):
                    let status = try Status(body)
                    if let job = status.job {
                        guard query == .job(job.id) else { throw Code.invalidRequest }
                    }
                    if let clearance = status.quiescence {
                        guard query == .lease(clearance.lease) else { throw Code.invalidRequest }
                    }
                    keys = Status.keys
                    payload = .status(status)
                case .policy(let generation, _, _, _):
                    guard try body.generation("policy_generation") == generation else { throw Code.staleGeneration }
                    keys = ["policy_generation"]
                    payload = .policy(generation)
                case .launch:
                    let state: Run = try body.enumValue("state")
                    guard state == .starting || state == .running else { throw Code.invalidRequest }
                    keys = ["instance_id", "state"]
                    payload = .launched(instance: try body.token("instance_id"), state)
                case .exit:
                    let state: Run = try body.enumValue("state")
                    guard state == .stopping || state == .stopped else { throw Code.invalidRequest }
                    keys = ["state"]
                    payload = .exited(state)
                case .activate(let requested, _):
                    let focus = try body.token("focus_id")
                    guard focus == requested else { throw Code.invalidRequest }
                    keys = ["focus", "focus_id"]
                    payload = .focus(focus, try Focus(body.object("focus")))
                case .quiesce(let lease, let purpose):
                    let proof = try Quiescence(body.object("quiescence"))
                    guard proof.lease == lease, proof.purpose == purpose else { throw Code.invalidRequest }
                    keys = ["quiescence"]
                    payload = .quiescence(proof)
                case .package(let requested, _, let package):
                    let job = try Job(body.object("job"))
                    guard job.id == requested, job.kind == package.kind else { throw Code.invalidRequest }
                    keys = ["job"]
                    payload = .job(job)
                case .release(let requested):
                    let lease = try body.token("lease_id")
                    guard lease == requested else { throw Code.invalidRequest }
                    keys = ["lease_id"]
                    payload = .released(lease)
                }
            }
            try body.closed(keys.union(Fields.contextKeys).union(["id", "ok"]))
            guard values["ok"]?.bool == true, try validRequestID(body.string("id")) else { throw Code.invalidRequest }
            return Reply(context: context, payload: payload)
        }

        public func failure(_ values: [String: SendableJSON]) throws -> Code {
            let body = Fields(values)
            try body.closed(Fields.contextKeys.union(["id", "ok", "code", "policy_generation"]))
            guard values["ok"]?.bool == false, try validRequestID(body.string("id")) else { throw Code.invalidRequest }
            if values["session_generation"] != nil { _ = try body.generation("session_generation") }
            if values["policy_generation"] != nil { _ = try body.generation("policy_generation") }
            let boot: String
            let client: String
            switch self {
            case .hello(let requestBoot, let requestClient, _):
                boot = requestBoot
                client = requestClient
            case .command(let context, _):
                boot = context.boot
                client = context.client
            }
            guard try values["guestd_boot_id"].map({ _ in try body.token("guestd_boot_id") == boot }) ?? true,
                  try values["client_session_id"].map({ _ in try body.token("client_session_id") == client }) ?? true
            else { throw Code.staleGeneration }
            return try body.enumValue("code")
        }
    }

    public struct Entry: Equatable, Sendable {
        public let install: Install
        public let run: Run
        public let hasWindow: Bool
        public let version: String?
        public let manifest: String?
        public let instance: String?
        public let code: Code?

        init(_ f: Fields) throws {
            try f.closed(["app_id", "install_state", "run_state", "has_window", "app_version",
                          "manifest_sha256", "instance_id", "code"])
            try f.app()
            install = try f.enumValue("install_state")
            run = try f.enumValue("run_state")
            guard let hasWindow = f.values["has_window"]?.bool else { throw Code.invalidRequest }
            self.hasWindow = hasWindow
            version = try f.optionalString("app_version")
            manifest = try f.optionalString("manifest_sha256")
            instance = try f.values["instance_id"].map { _ in try f.token("instance_id") }
            code = try f.optionalCode()
            if install == .installed {
                guard let version, let manifest, DebianVersion(version) != nil, PluginRules.validDigest(manifest)
                else { throw Code.invalidRequest }
            } else if version != nil || manifest != nil { throw Code.invalidRequest }
            if [.starting, .running, .stopping].contains(run), instance == nil { throw Code.invalidRequest }
        }
    }

    public struct Job: Equatable, Sendable {
        public let id: String
        public let kind: Kind
        public let state: JobState
        public let code: Code?

        init(_ f: Fields) throws {
            try f.closed(["job_id", "app_id", "kind", "state", "code"])
            try f.app()
            id = try f.token("job_id")
            kind = try f.enumValue("kind")
            state = try f.enumValue("state")
            code = try f.optionalCode()
        }
    }

    public struct Quiescence: Equatable, Sendable {
        public let lease: String
        public let purpose: Purpose
        public let state: Clearance

        init(_ f: Fields) throws {
            try f.closed(["lease_id", "purpose", "state"])
            lease = try f.token("lease_id")
            purpose = try f.enumValue("purpose")
            state = try f.enumValue("state")
        }
    }

    public struct State: Equatable, Sendable {
        public let policy: UInt64
        public let device: Device
        public let session: Session
        public let resource: Resource
        public let entry: Entry?

        static let keys: Set<String> = ["policy_generation", "device", "session", "resource", "entries"]

        init(_ f: Fields) throws {
            policy = try f.generation("policy_generation")
            device = try f.enumValue("device")
            session = try f.enumValue("session")
            resource = try f.enumValue("resource")
            guard case .array(let entries) = f.values["entries"], entries.count <= 1 else { throw Code.invalidRequest }
            entry = try entries.first.map {
                guard case .object(let entry) = $0 else { throw Code.invalidRequest }
                return try Entry(Fields(entry))
            }
        }
    }

    public struct Status: Equatable, Sendable {
        public let state: State
        public let focus: Focus
        public let job: Job?
        public let quiescence: Quiescence?

        static let keys = State.keys.union(["focus", "job", "quiescence"])

        init(_ f: Fields) throws {
            state = try State(f)
            focus = try Focus(f.object("focus"))
            job = try f.values["job"].map { _ in try Job(f.object("job")) }
            quiescence = try f.values["quiescence"].map { _ in try Quiescence(f.object("quiescence")) }
        }
    }

    public struct Reply: Equatable, Sendable {
        public enum Payload: Equatable, Sendable {
            case hello([EventName]), status(Status), policy(UInt64), launched(instance: String, Run)
            case exited(Run), focus(String, Focus), quiescence(Quiescence), job(Job), released(String)
        }

        public let context: Context
        public let payload: Payload
    }

    public struct Event: Equatable, Sendable {
        public enum Payload: Equatable, Sendable {
            case state(State), focus(Focus, id: String?), job(Job)
            case quiesced(Quiescence)
            /// Deprecated: retained only for decoding `desktop_oauth` events from un-restarted
            /// older `cch-guestd` instances; newer `cch-guestd` releases no longer emit this event.
            case oauth(instance: String, OAuthStage)
        }

        public let context: Context
        public let name: EventName
        public let payload: Payload

        public func isCurrent(for context: Context, events: Set<EventName>) -> Bool {
            guard events.contains(name), self.context.sameConnection(as: context) else { return false }
            return name == .state ? self.context.generation >= context.generation : self.context == context
        }

        static func decode(_ name: EventName, values: [String: SendableJSON]) throws -> Self {
            let f = Fields(values)
            let context = try Context(f)
            let keys: Set<String>
            let payload: Payload
            switch name {
            case .state:
                keys = State.keys
                payload = .state(try State(f))
            case .focus:
                guard context.generation > 0 else { throw Code.staleGeneration }
                keys = ["focus", "focus_id"]
                payload = .focus(try Focus(f.object("focus")), id: try f.values["focus_id"].map { _ in try f.token("focus_id") })
            case .job:
                keys = ["job"]
                payload = .job(try Job(f.object("job")))
            case .quiesced:
                keys = ["quiescence"]
                payload = .quiesced(try Quiescence(f.object("quiescence")))
            case .oauth:
                guard context.generation > 0 else { throw Code.staleGeneration }
                try f.app()
                keys = ["app_id", "instance_id", "stage"]
                payload = .oauth(instance: try f.token("instance_id"), try f.enumValue("stage"))
            }
            try f.closed(keys.union(Fields.contextKeys).union(["event"]))
            return .init(context: context, name: name, payload: payload)
        }
    }

    struct Fields {
        static let contextKeys: Set<String> = ["guestd_boot_id", "client_session_id", "session_generation"]
        let values: [String: SendableJSON]

        init(_ values: [String: SendableJSON]) { self.values = values }

        func closed(_ keys: Set<String>) throws {
            guard values.keys.allSatisfy(keys.contains) else { throw Code.invalidRequest }
        }
        func string(_ key: String) throws -> String {
            guard let s = values[key]?.string else { throw Code.invalidRequest }
            return s
        }
        func optionalString(_ key: String) throws -> String? { try values[key].map { _ in try string(key) } }
        func optionalCode() throws -> Code? { try values["code"].map { _ in try enumValue("code") } }
        func enumValue<T: RawRepresentable>(_ key: String) throws -> T where T.RawValue == String {
            guard let result = try T(rawValue: string(key)) else { throw Code.invalidRequest }
            return result
        }
        func token(_ key: String) throws -> String {
            let token = try string(key)
            guard validID(token) else { throw Code.invalidRequest }
            return token
        }
        func generation(_ key: String) throws -> UInt64 {
            guard let n = values[key]?.uint64, validGeneration(n) else { throw Code.invalidRequest }
            return n
        }
        func app() throws {
            guard try string("app_id") == appID else { throw Code.invalidRequest }
        }
        func object(_ key: String) throws -> Self {
            guard case .object(let values) = values[key] else { throw Code.invalidRequest }
            return Self(values)
        }
    }
}
