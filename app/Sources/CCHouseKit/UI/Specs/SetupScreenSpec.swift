enum Surface: String, CaseIterable, Encodable {
    case page
    case sheet
}

struct SetupSnapshot: Encodable {
    let baseAvailable: Bool
    let baseOutdated: Bool
    let baseUpdateAvailable: Bool
    let claudeInstalled: Bool
    let claudeDeferred: Bool
    let setupWorking: Bool
    let claudeWorking: Bool
    let hasDownloadProblem: Bool
    var runtimeRequested = false
    var baseFailed = false
    /// The user cancelled the runtime download / install in this process (Issue #52: 「已暂停」).
    var baseCancelled = false
    let surface: Surface
}

struct SetupScreenSpec: Equatable, Encodable {
    enum AutoAction: String, Encodable {
        case none
        case downloadBase
        case downloadClaude
    }

    static let cancelTitle = "取消"
    static let laterTitle = "稍后"

    let surface: Surface
    let title: String
    let claudeStep: Bool
    let downloadTitle: String
    let autoAction: AutoAction
    let newAccountEnabled: Bool

    func primaryTitle(resumable: Bool, failed: Bool, cancelled: Bool = false) -> String {
        if resumable && !claudeStep { return "继续下载" }
        if failed { return "重试" }
        // Issue #52: cancelled with no resume point left, the button starts the download over.
        if cancelled && !claudeStep { return "重新下载" }
        return downloadTitle
    }

    static func derive(_ snapshot: SetupSnapshot) -> Self {
        let baseNeedsSetup = !snapshot.baseAvailable || snapshot.baseOutdated
        let working = snapshot.setupWorking || snapshot.claudeWorking
        // The runtime sheet owns its failure/progress until install succeeds and hands off to Claude.
        let runtimeSheet = snapshot.surface == .sheet && (snapshot.runtimeRequested || snapshot.baseFailed)
        let claudeStep = !baseNeedsSetup && !runtimeSheet && !snapshot.setupWorking && !snapshot.claudeInstalled
            && (snapshot.surface == .sheet || !snapshot.claudeDeferred || snapshot.claudeWorking)
        let optionalUpdate = snapshot.baseAvailable && (snapshot.baseUpdateAvailable || runtimeSheet) && !claudeStep

        let title: String
        if snapshot.baseOutdated {
            title = "需要更新运行环境"
        } else if optionalUpdate {
            title = "更新运行环境"
        } else if snapshot.baseCancelled && baseNeedsSetup && !snapshot.setupWorking && !snapshot.baseFailed {
            // Issue #52: right after 「取消」 the screen says the download stopped, not that it is preparing.
            title = "运行环境下载已暂停"
        } else {
            title = "正在准备 cchouse"
        }

        let autoAction: AutoAction
        if snapshot.surface == .page && !snapshot.baseAvailable
            && !snapshot.hasDownloadProblem && !snapshot.setupWorking && !snapshot.baseFailed && !snapshot.baseCancelled {
            autoAction = .downloadBase
        } else if snapshot.surface == .page && claudeStep && !working {
            autoAction = .downloadClaude
        } else {
            autoAction = .none
        }

        return Self(
            surface: snapshot.surface, title: title, claudeStep: claudeStep,
            downloadTitle: snapshot.baseOutdated || optionalUpdate ? "更新" : "下载",
            autoAction: autoAction,
            newAccountEnabled: !baseNeedsSetup && !working
        )
    }
}
