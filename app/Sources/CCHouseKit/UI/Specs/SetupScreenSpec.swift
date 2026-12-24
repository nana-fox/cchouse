enum Surface: String, CaseIterable, Encodable {
    case page
    case sheet
}

struct SetupSnapshot: Encodable {
    let surface: Surface
    let needsSetup: Bool
    var updating = false
    var working = false
    var failed = false
    var paused = false
    var hasPartial = false
    /// The running work, or the failure, belongs to the download stage.
    var downloading = false
}

struct SetupScreenSpec: Equatable, Encodable {
    let surface: Surface
    let title: String
    let primaryTitle: String
    let stopTitle: String
    let failureNote: String?
    let autoStart: Bool
    let newAccountEnabled: Bool

    static func derive(_ snapshot: SetupSnapshot) -> Self {
        let paused = snapshot.paused && !snapshot.working && !snapshot.failed
        let title = paused ? "下载已暂停" : (snapshot.updating ? (snapshot.failed ? "更新失败" : "正在更新") : "正在准备 cchouse")
        let primaryTitle: String
        if snapshot.hasPartial { primaryTitle = "继续下载" }
        else if snapshot.failed { primaryTitle = "重试" }
        else if paused { primaryTitle = "重新下载" }
        else { primaryTitle = snapshot.updating ? "更新" : "下载" }

        return Self(surface: snapshot.surface, title: title, primaryTitle: primaryTitle,
                    stopTitle: snapshot.downloading ? "暂停下载" : "取消",
                    failureNote: snapshot.failed && snapshot.downloading && snapshot.hasPartial ? "已保留未完成的下载。" : nil,
                    autoStart: snapshot.surface == .page && snapshot.needsSetup && !snapshot.updating
                        && !snapshot.working && !snapshot.failed && !paused,
                    newAccountEnabled: !snapshot.needsSetup && !snapshot.working)
    }
}
