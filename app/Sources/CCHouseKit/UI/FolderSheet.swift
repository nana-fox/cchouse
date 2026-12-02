import AppKit
import CCHCore
import SwiftUI

/// 「添加项目文件夹」 (design-demo `.map-grid`): left — the Mac directory, chosen only through the native
/// NSOpenPanel 「选择文件夹…」; right — `~/share/<editable alias>`, validated against `[A-Za-z0-9._-]` and
/// the account's existing aliases.
struct FolderAddSheet: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime
    @State private var snapshot: FolderSnapshot?
    @State private var alias = ""
    @State private var aliasEdited = false
    @FocusState private var aliasFocused: Bool

    private var trimmedAlias: String { alias.trimmingCharacters(in: .whitespaces) }
    private var aliasError: FolderPolicy.AliasError? {
        FolderPolicy.validateAlias(trimmedAlias, existing: rt.config.sharedFolders.map(\.shareName))
    }
    /// `~/share/`, or `/mnt/share/` on a disk cloned from a pre-M2a base (no `share_bind`).
    private var sharePrefix: String { FolderPolicy.guestDisplay(rt.config.shareRoot) + "/" }
    private var canConfirm: Bool { snapshot != nil && aliasError == nil }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("添加项目文件夹")
                    .font(.system(size: 16, weight: .semibold))
                    .tracking(-0.2)
                    .foregroundStyle(Palette.ink)
                Spacer()
                Button { model.sheet = nil } label: { Image(systemName: "xmark").font(.system(size: 12, weight: .medium)) }
                    .buttonStyle(IconButtonStyle())
            }
            .padding(.horizontal, 22).padding(.top, 18).padding(.bottom, 12)

            VStack(alignment: .leading, spacing: 13) {
                HStack(alignment: .center, spacing: 8) {
                    column("Mac 目录") {
                        Text(snapshot.map { FolderPolicy.display($0.realPath) } ?? "尚未选择")
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(snapshot == nil ? Palette.ink3 : Palette.ink)
                            .lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 11).padding(.vertical, 8)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white))
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.hairline2, lineWidth: 0.5))
                            .help(snapshot?.realPath ?? "")
                        Button { choose() } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "folder").font(.system(size: 11, weight: .medium))
                                Text("选择文件夹…")
                            }
                        }
                        .buttonStyle(.cc)
                    }
                    Image(systemName: "arrow.right")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Palette.ink3)
                        .frame(width: 24)
                    column("账号环境内路径") {
                        HStack(spacing: 0) {
                            Text(sharePrefix)
                                .font(.system(size: 12.5, design: .monospaced))
                                .foregroundStyle(Palette.ink3)
                                .padding(.leading, 10)
                            TextField("别名", text: Binding(get: { alias }, set: { alias = $0; aliasEdited = true }))
                                .textFieldStyle(.plain)
                                .font(.system(size: 12.5, design: .monospaced))
                                .foregroundStyle(Palette.ink)
                                .focused($aliasFocused)
                                .padding(.leading, 2).padding(.trailing, 10).padding(.vertical, 8)
                                .onSubmit { confirm() }
                        }
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.white)
                                .shadow(color: aliasFocused ? Palette.accent.opacity(0.18) : .clear, radius: 3)
                        )
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(aliasFocused ? Palette.accent : Palette.hairline2, lineWidth: aliasFocused ? 1 : 0.5))
                        Text("账号环境终端与 Claude 均通过该路径读写")
                            .font(.system(size: 11)).foregroundStyle(Palette.ink3)
                    }
                }

                if let snap = snapshot {
                    if let err = aliasError {
                        Text(err.description).font(.system(size: 12)).foregroundStyle(Palette.red)
                    } else {
                        HStack(spacing: 8) {
                            StatusDot(color: Palette.green, size: 6.5)
                            Text(FolderPolicy.display(snap.realPath)).lineLimit(1).truncationMode(.middle)
                            Text("→").foregroundStyle(Palette.ink3)
                            Text(sharePrefix + trimmedAlias).fontWeight(.semibold).foregroundStyle(Palette.ink).lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(Palette.ink2)
                        .padding(.horizontal, 11).padding(.vertical, 7.5)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(hex: 0xF4F6F9)))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 0.5))
                    }
                }
            }
            .padding(.horizontal, 22).padding(.top, 4).padding(.bottom, 20)

            HStack {
                Text("仅授权此目录，账号环境无法访问其他文件")
                    .font(.system(size: 11.5)).foregroundStyle(Palette.ink3)
                Spacer()
                Button("取消") { model.sheet = nil }.buttonStyle(.cc).keyboardShortcut(.cancelAction)
                Button("确认添加") { confirm() }
                    .buttonStyle(.ccPrimary)
                    .disabled(!canConfirm)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 22).padding(.vertical, 12)
            .background(Color(hex: 0xF8F9FB))
            .overlay(alignment: .top) { Rectangle().fill(Palette.hairline).frame(height: 0.5) }
        }
        .frame(width: 512)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color.white)
    }

    private func column<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Palette.ink3)
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(hex: 0xF7F8FA)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 0.5))
    }

    private func choose() {
        model.chooseFolder(for: rt, in: nil) { snap in
            guard let snap else { return }
            snapshot = snap
            if !aliasEdited || trimmedAlias.isEmpty {
                alias = FolderPolicy.shareName(for: snap.realPath, existing: rt.config.sharedFolders.map(\.shareName))
                aliasEdited = false
            }
        }
    }

    private func confirm() {
        guard canConfirm, let snap = snapshot else { return }
        let a = trimmedAlias
        model.sheet = nil
        // A sensitive-location confirmation is an alert on the main window: present it once the sheet is gone.
        if FolderPolicy.warning(for: snap.realPath, dataRoot: model.store.paths.root.path) != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { model.confirmFolder(snap, alias: a, to: rt) }
        } else {
            model.confirmFolder(snap, alias: a, to: rt)
        }
    }
}
