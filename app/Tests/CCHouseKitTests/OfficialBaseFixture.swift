import Foundation

/// The official base pin the app ships (app/Resources/Info.plist), so tests set BaseSetup up as a release build does.
enum OfficialBaseFixture {
    private static let info: [String: Any] = {
        let plist = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Resources/Info.plist").standardizedFileURL
        let data = try? Data(contentsOf: plist)
        return data.flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] } ?? [:]
    }()

    static var url: String { info["CCHBaseURL"] as? String ?? "" }
    static var sha256: String { info["CCHBaseSHA256"] as? String ?? "" }
    static var sizeMB: Int? { (info["CCHBaseSizeMB"] as? String).flatMap { Int($0) } }
}
