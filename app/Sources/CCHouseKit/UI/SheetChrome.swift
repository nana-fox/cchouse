import AppKit
import SwiftUI

/// Shared sheet metrics (docs/ux/README.md §6).
enum SheetLayout {
    static let standardWidth: CGFloat = 456
    /// Tallest a sheet gets (a 13" screen still shows it whole); taller bodies scroll.
    static let maxHeight: CGFloat = 700
    /// Room kept free above and below the sheet on short screens.
    static let screenMargin: CGFloat = 60
    /// Room kept free below the sheet inside its parent window.
    static let parentMargin: CGFloat = 24
    static let horizontalPadding: CGFloat = 22
}

/// Left-side navigation and right-side cancel/primary actions for workflow sheets.
struct CCSheetFooter: View {
    struct Action {
        var title: String
        var symbol: String? = nil
        var disabled = false
        var cancels = false
        var perform: () -> Void

        @ViewBuilder func button(primary: Bool = false) -> some View {
            let button = Button(action: perform) {
                if let symbol { Label(title, systemImage: symbol) }
                else { Text(title) }
            }
            .disabled(disabled)
            if primary {
                button.buttonStyle(.ccPrimary).keyboardShortcut(.defaultAction)
            } else if cancels {
                button.buttonStyle(.cc).keyboardShortcut(.cancelAction)
            } else {
                button.buttonStyle(.cc)
            }
        }
    }

    var leading: Action? = nil
    var secondary: Action? = nil
    var extra: Action? = nil
    var primary: Action? = nil

    var bindsEscape: Bool { secondary?.cancels == true }

    var body: some View {
        HStack(spacing: 8) {
            leading?.button()
            Spacer(minLength: 8)
            secondary?.button()
            extra?.button()
            primary?.button(primary: true)
        }
    }
}

struct CCCopyLink: View {
    let title: String
    var copiedTitle = "已复制"
    let copy: () -> Bool
    @State private var confirmation: UUID?

    var body: some View {
        Button(confirmation == nil ? title : copiedTitle) {
            if copy() { confirmation = UUID() }
        }
        .buttonStyle(.ccLink)
        .task(id: confirmation) {
            guard confirmation != nil else { return }
            do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
            confirmation = nil
        }
    }

    static func copyText(_ text: String) -> Bool {
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
    }
}

/// The one sheet shell (docs/ux/README.md §6): header with title, optional accessory and ×; a top-aligned
/// body that scrolls past `SheetLayout.maxHeight`; an optional fixed footer. The window follows the
/// content's height both ways (`SheetWindowSizer`), its top edge staying put.
///
/// Esc: the × holds `.cancelAction` unless the footer has its own 取消 (`closeBindsEscape: false`),
/// which then holds it, so a sheet always answers Esc exactly once.
struct CCSheet<Content: View, Footer: View, Leading: View, Trailing: View>: View {
    static var standardWidth: CGFloat { SheetLayout.standardWidth }

    let title: String
    var subtitle: String? = nil
    var closeDisabled = false
    var closeBindsEscape = true
    var dismissDisabled = false
    var bodySpacing: CGFloat = 14
    let onClose: () -> Void
    private let width: CGFloat
    private let hasFooter: Bool
    private let content: Content
    private let footer: Footer
    private let leadingAccessory: Leading
    private let trailingAccessory: Trailing

    @State private var headerHeight: CGFloat = 0
    @State private var bodyHeight: CGFloat = 0
    @State private var footerHeight: CGFloat = 0
    /// The tallest the window may get on this screen and over its parent (reported back by `SheetWindowSizer`).
    @State private var windowLimit: CGFloat = SheetLayout.maxHeight

    init(_ title: String, subtitle: String? = nil, closeDisabled: Bool = false, closeBindsEscape: Bool = true, dismissDisabled: Bool = false,
         bodySpacing: CGFloat = 14, width: CGFloat = SheetLayout.standardWidth, onClose: @escaping () -> Void,
         @ViewBuilder content: () -> Content, @ViewBuilder footer: () -> Footer,
         @ViewBuilder leadingAccessory: () -> Leading, @ViewBuilder trailingAccessory: () -> Trailing) {
        self.title = title
        self.subtitle = subtitle
        self.closeDisabled = closeDisabled
        self.closeBindsEscape = closeBindsEscape
        self.dismissDisabled = dismissDisabled
        self.bodySpacing = bodySpacing
        self.onClose = onClose
        self.width = width
        self.hasFooter = Footer.self != EmptyView.self
        self.content = content()
        self.footer = footer()
        self.leadingAccessory = leadingAccessory()
        self.trailingAccessory = trailingAccessory()
    }

    var body: some View {
        VStack(spacing: 0) {
            header.reportHeight($headerHeight)
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: bodySpacing) { content }
                    .font(.cc(.body)).foregroundStyle(Palette.ink2)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(.horizontal, SheetLayout.horizontalPadding).padding(.top, 4).padding(.bottom, 20)
                    .reportHeight($bodyHeight)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(bodyHeight > bodyLimit ? .automatic : .never)
            // Ideal = the content (so the sheet hugs it); never taller than the content or the limit.
            .frame(minHeight: 0, idealHeight: shownBodyHeight, maxHeight: shownBodyHeight)
            if hasFooter {
                HStack(spacing: 8) { footer }
                    .frame(minHeight: 28)
                    .padding(.horizontal, SheetLayout.horizontalPadding)
                    .padding(.top, 12)
                    .padding(.bottom, 16)
                    .overlay(alignment: .top) { Rectangle().fill(Palette.hairline).frame(height: 0.5) }
                    .reportHeight($footerHeight)
            }
        }
        .frame(width: width)
        // While the window catches up with a shorter body, the content stays pinned to the top.
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor))
        .background(SheetWindowSizer(height: shownBodyHeight.map { headerHeight + $0 + footerHeight } ?? 0,
                                     onLimit: { windowLimit = $0 }))
        .interactiveDismissDisabled(dismissDisabled)
        .fittedSheet()
    }

    /// Same clamp as the window's, so a body cut by a short screen or parent still shows its scroll bar.
    private var bodyLimit: CGFloat { max(120, windowLimit - headerHeight - footerHeight) }
    private var shownBodyHeight: CGFloat? { bodyHeight > 0 ? min(bodyHeight, bodyLimit) : nil }

    private var header: some View {
        HStack(alignment: subtitle == nil ? .center : .top, spacing: 8) {
            leadingAccessory
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.cc(.title, weight: .semibold))
                    .tracking(-0.2)
                    .foregroundStyle(Palette.ink)
                    .accessibilityAddTraits(.isHeader)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.cc(.footnote))
                        .foregroundStyle(Palette.ink2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            Spacer(minLength: 8)
            trailingAccessory
            closeButton
        }
        .padding(.leading, SheetLayout.horizontalPadding).padding(.trailing, 16)
        .padding(.top, 16).padding(.bottom, 10)
    }

    @ViewBuilder private var closeButton: some View {
        let button = Button(action: onClose) {
            Image(systemName: "xmark").font(.cc(.control, weight: .medium))
        }
        .buttonStyle(IconButtonStyle())
        .disabled(closeDisabled)
        .help("关闭")
        .accessibilityLabel("关闭")
        if closeBindsEscape {
            button.keyboardShortcut(.cancelAction)
        } else {
            button
        }
    }
}

extension CCSheet where Leading == EmptyView, Trailing == EmptyView {
    init(_ title: String, subtitle: String? = nil, closeDisabled: Bool = false, closeBindsEscape: Bool = true, dismissDisabled: Bool = false,
         bodySpacing: CGFloat = 14, width: CGFloat = SheetLayout.standardWidth, onClose: @escaping () -> Void,
         @ViewBuilder content: () -> Content, @ViewBuilder footer: () -> Footer) {
        self.init(title, subtitle: subtitle, closeDisabled: closeDisabled, closeBindsEscape: closeBindsEscape, dismissDisabled: dismissDisabled,
                  bodySpacing: bodySpacing, width: width, onClose: onClose, content: content, footer: footer,
                  leadingAccessory: { EmptyView() }, trailingAccessory: { EmptyView() })
    }
}

extension CCSheet where Leading == EmptyView, Trailing == EmptyView, Footer == EmptyView {
    init(_ title: String, subtitle: String? = nil, closeDisabled: Bool = false, dismissDisabled: Bool = false, bodySpacing: CGFloat = 14,
         onClose: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.init(title, subtitle: subtitle, closeDisabled: closeDisabled, closeBindsEscape: true, dismissDisabled: dismissDisabled,
                  bodySpacing: bodySpacing, onClose: onClose, content: content, footer: { EmptyView() },
                  leadingAccessory: { EmptyView() }, trailingAccessory: { EmptyView() })
    }
}

private extension View {
    func reportHeight(_ height: Binding<CGFloat>) -> some View {
        onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height.wrappedValue = $0 }
    }
}

/// Keeps the hosting window exactly as tall as the sheet's content: shrinks as well as grows, holds the
/// window's top edge (`maxY`) still, and clamps to `SheetLayout.maxHeight`, the visible screen and the parent window.
/// Without it a presented sheet keeps its first height (`.presentationSizing(.fitted)` sizes it once).
/// macOS 27 re-centres sheets over their parent after the resize; the requested frame is top-anchored.
/// With 减少动态效果 on, the window jumps to its new height instead of animating.
struct SheetWindowSizer: NSViewRepresentable {
    /// The content's ideal height; 0 until it has been measured.
    var height: CGFloat
    /// Receives `min(SheetLayout.maxHeight, visible screen height − margin, parent height − margin)` whenever it changes.
    var onLimit: (CGFloat) -> Void = { _ in }

    func makeNSView(context: Context) -> SheetSizerView { SheetSizerView() }

    func updateNSView(_ view: SheetSizerView, context: Context) {
        view.reduceMotion = context.environment.accessibilityReduceMotion
        view.onLimit = onLimit
        view.targetHeight = height
    }

    final class SheetSizerView: NSView {
        var targetHeight: CGFloat = 0 {
            didSet { if abs(targetHeight - oldValue) > 0.5 { scheduleApply() } }
        }
        var reduceMotion = false
        var onLimit: (CGFloat) -> Void = { _ in }
        private var pending = false
        private var reportedLimit: CGFloat?
        private var lastTargetHeight: CGFloat?
        private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            lastTargetHeight = nil
            observeLimits()
            scheduleApply()
        }

        /// Dragged to another display, the display itself changed, or the parent window appeared or was
        /// resized: re-derive the height limit.
        private func observeLimits() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            let refresh: @Sendable (Notification) -> Void = { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleApply() }
            }
            let parentChanged: @Sendable (Notification) -> Void = { [weak self] note in
                // `sheetParent` is set only after willBeginSheet; apply() runs on the next turn.
                let begins = note.name == NSWindow.willBeginSheetNotification
                let source = (note.object as AnyObject?).map(ObjectIdentifier.init)
                MainActor.assumeIsolated {
                    guard let self, begins || source == self.window?.sheetParent.map(ObjectIdentifier.init) else { return }
                    self.scheduleApply()
                }
            }
            observers = [
                NotificationCenter.default.addObserver(forName: NSWindow.didChangeScreenNotification, object: window,
                                                       queue: .main, using: refresh),
                NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                       object: nil, queue: .main, using: refresh),
                NotificationCenter.default.addObserver(forName: NSWindow.willBeginSheetNotification, object: nil,
                                                       queue: .main, using: parentChanged),
                NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: nil,
                                                       queue: .main, using: parentChanged),
            ]
        }

        deinit { observers.forEach(NotificationCenter.default.removeObserver) }

        /// Never resize the window from inside a SwiftUI update pass.
        private func scheduleApply() {
            guard !pending else { return }
            pending = true
            DispatchQueue.main.async { [weak self] in
                self?.pending = false
                self?.apply()
            }
        }

        private func apply() {
            guard let window else { return }
            let screenLimit = (window.screen?.visibleFrame.height).map { $0 - SheetLayout.screenMargin } ?? .greatestFiniteMagnitude
            // A sheet hangs below the parent's title bar.
            let parentLimit = (window.sheetParent?.contentLayoutRect.height).map { $0 - SheetLayout.parentMargin } ?? .greatestFiniteMagnitude
            let limit = min(SheetLayout.maxHeight, screenLimit, parentLimit)
            if reportedLimit != limit {
                reportedLimit = limit
                onLimit(limit)
            }
            guard targetHeight > 0 else { return }
            let contentHeight = min(targetHeight, limit)
            let frame = window.frame
            let contentRect = window.contentRect(forFrameRect: frame)
            let newHeight = contentHeight + (frame.height - contentRect.height)
            // The frame may still be at the start of a shrink when the content grows back.
            // Retarget the animator even then, so it cannot finish at the stale height.
            let changedTarget = abs((lastTargetHeight ?? contentHeight) - contentHeight) > 1
            lastTargetHeight = contentHeight
            window.contentMinSize = NSSize(width: contentRect.width, height: contentHeight)
            window.contentMaxSize = NSSize(width: contentRect.width, height: contentHeight)
            guard changedTarget || abs(newHeight - frame.height) > 1 else { return }
            var next = frame
            next.size.height = newHeight
            next.origin.y = frame.maxY - newHeight
            if window.isVisible, !reduceMotion {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.18
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    window.animator().setFrame(next, display: true)
                }
            } else {
                window.setFrame(next, display: window.isVisible)
            }
        }
    }
}

/// Settings-style grouped list (docs/ux/README.md §6): rows on one soft surface, separated by
/// `CCGroupDivider`, with a hairline edge.
struct CCGroupBox<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Radius.field, style: .continuous).fill(Palette.controlSurface))
            .hairlineBorder(RoundedRectangle(cornerRadius: Radius.field, style: .continuous))
    }
}

/// Hairline between two rows of a `CCGroupBox`, inset from the leading edge.
struct CCGroupDivider: View {
    var inset: CGFloat = 12

    var body: some View {
        Rectangle().fill(Palette.hairline).frame(height: 0.5).padding(.leading, inset)
    }
}

/// One `CCGroupBox` row: 13pt title, optional 12pt `ink2` subtitle, trailing control.
struct CCSettingsRow<Trailing: View>: View {
    var title: String
    var subtitle: String? = nil
    var subtitleColor: Color = Palette.ink2
    var mono = false
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.cc(.body, weight: .medium)).foregroundStyle(Palette.ink)
                if let subtitle {
                    Text(subtitle).font(.cc(.footnote, design: mono ? .monospaced : .default)).foregroundStyle(subtitleColor)
                }
            }
            Spacer(minLength: 12)
            trailing
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
    }
}

/// Labelled form row: 12pt label (with an optional trailing link) above the control.
struct CCFormField<Control: View, Trailing: View>: View {
    let label: String
    private let control: Control
    private let trailing: Trailing

    init(_ label: String, @ViewBuilder control: () -> Control, @ViewBuilder trailing: () -> Trailing) {
        self.label = label
        self.control = control()
        self.trailing = trailing()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text(label).font(.cc(.footnote, weight: .medium)).foregroundStyle(Palette.ink2)
                Spacer(minLength: 4)
                // A link's hover inset hangs outside so its text lines up with the field's edge.
                trailing.padding(.trailing, -5)
            }
            control.environment(\.ccFieldLabel, label)
        }
    }
}

private struct CCFieldLabelKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    /// The enclosing `CCFormField`'s label: what VoiceOver reads for the field inside it.
    var ccFieldLabel: String? {
        get { self[CCFieldLabelKey.self] }
        set { self[CCFieldLabelKey.self] = newValue }
    }
}

extension CCFormField where Trailing == EmptyView {
    init(_ label: String, @ViewBuilder control: () -> Control) {
        self.init(label, control: control, trailing: { EmptyView() })
    }
}

/// The one text field: proportional (`.text`, names), monospaced (`.mono`, links) or secure (`.secure`,
/// passphrases; an inline 显示 / 隐藏 link when given the reveal binding). Accent focus ring, field radius,
/// errors in 12pt red underneath.
struct CCTextField: View {
    enum Style {
        case text
        case mono
        /// `reveal` both shows the passphrase and, when `revealToggle`, puts the 显示 / 隐藏 link in the field.
        case secure(reveal: Binding<Bool>?, revealToggle: Bool = true)
    }

    @Binding var text: String
    var placeholder: String
    var style: Style = .text
    /// A status dot at the field's right end (e.g. the node link's validity).
    var dot: Color? = nil
    var error: String? = nil
    /// Draws the red error border without rendering inline error text inside this view
    /// (used when the error message sits below an enclosing HStack row).
    var invalid: Bool = false
    /// VoiceOver name; defaults to the enclosing `CCFormField`'s label, then the placeholder.
    var accessibilityLabel: String? = nil
    /// Focuses the field and selects all prefilled text when the view first appears (e.g. RenameAccountSheet).
    var selectAllOnAppear: Bool = false
    @FocusState private var isFocused: Bool
    @Environment(\.ccFieldLabel) private var fieldLabel

    init(text: Binding<String>, placeholder: String, style: Style = .text, dot: Color? = nil, error: String? = nil,
         invalid: Bool = false, accessibilityLabel: String? = nil, selectAllOnAppear: Bool = false) {
        self._text = text
        self.placeholder = placeholder
        self.style = style
        self.dot = dot
        self.error = error
        self.invalid = invalid
        self.accessibilityLabel = accessibilityLabel
        self.selectAllOnAppear = selectAllOnAppear
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                input
                    .textFieldStyle(.plain)
                    .font(font)
                    .foregroundStyle(Palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .focused($isFocused)
                    .accessibilityLabel(accessibilityLabel ?? fieldLabel ?? placeholder)
                if let dot { StatusDot(color: dot, size: 6.5) }
                if case .secure(let reveal?, true) = style {
                    Button(reveal.wrappedValue ? "隐藏" : "显示") { reveal.wrappedValue.toggle() }
                        .buttonStyle(.ccLink)
                        .accessibilityLabel(reveal.wrappedValue ? "隐藏密码" : "显示密码")
                }
            }
            .padding(.leading, 11).padding(.trailing, trailingPadding).padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: Radius.field, style: .continuous)
                    .fill(Palette.cardSurface)
                    .shadow(color: isFocused ? Palette.accent.opacity(0.14) : .clear, radius: 4)
            )
            .hairlineBorder(RoundedRectangle(cornerRadius: Radius.field, style: .continuous),
                            isFocused ? Palette.accent.opacity(0.85) : ((invalid || error != nil) ? Palette.red.opacity(0.6) : Palette.hairline2),
                            width: isFocused ? 1.5 : 0.5)
            .animation(.easeOut(duration: 0.12), value: isFocused)
            if let error {
                Text(error).font(.cc(.footnote)).foregroundStyle(Palette.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            guard selectAllOnAppear else { return }
            DispatchQueue.main.async {
                isFocused = true
                DispatchQueue.main.async {
                    NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
                }
            }
        }
    }

    @ViewBuilder private var input: some View {
        switch style {
        case .secure(let reveal, _) where reveal?.wrappedValue != true:
            SecureField("", text: $text, prompt: prompt)
        default:
            TextField("", text: $text, prompt: prompt)
        }
    }

    /// Explicit placeholder ink: an inherited foreground style would draw the prompt as dark as typed text.
    private var prompt: Text { Text(placeholder).foregroundStyle(Palette.placeholder) }

    private var font: Font {
        switch style {
        case .text: return .cc(.body)
        case .mono, .secure: return .cc(.body, design: .monospaced)
        }
    }

    private var trailingPadding: CGFloat {
        if case .secure(_?, true) = style { return 5 }
        return 11
    }
}

/// Equal-width segmented control: `.regular30` (sheet mode tabs) or `.compact24` (preference rows).
/// Each segment is a button carrying `.isSelected` for VoiceOver.
struct CCSegmented<Value: Hashable>: View {
    enum Size { case regular30, compact24 }
    struct Option {
        var value: Value
        var title: String
        var accessibilityLabel: String? = nil
    }

    @Binding var selection: Value
    var options: [Option]
    var size: Size = .regular30
    @State private var hovered: Value?
    @Namespace private var ns

    /// Horizontal space the control itself takes: outer padding plus the gaps between segments.
    static func chrome(size: Size, count: Int) -> CGFloat { 2 * inset(size) + 2 * CGFloat(count - 1) }
    static func inset(_ size: Size) -> CGFloat { size == .regular30 ? 3 : 2.5 }

    static func segmentLabel(_ title: String, active: Bool, size: Size) -> some View {
        Text(title)
            .font(.cc(size == .regular30 ? .caption : .footnote, weight: active ? .semibold : .medium))
            .lineLimit(1).truncationMode(.tail)
            .padding(.horizontal, size == .regular30 ? 6 : 12)
    }

    var body: some View {
        let radius = size == .regular30 ? Radius.control : Radius.inline
        let segments = HStack(spacing: 2) {
            ForEach(options, id: \.value) { option in
                let active = selection == option.value
                Button {
                    withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) { selection = option.value }
                } label: {
                    Self.segmentLabel(option.title, active: active, size: size)
                        .foregroundStyle(active || hovered == option.value ? Palette.ink : Palette.ink2)
                        .frame(maxWidth: .infinity)
                        .frame(height: size == .regular30 ? 30 : 24)
                        .background {
                            if active {
                                if #available(macOS 26.0, *) {
                                    Capsule()
                                        .fill(Palette.cardSurface)
                                        .shadow(color: Palette.hairline, radius: 1.5, x: 0, y: 1)
                                        .hairlineBorder(Capsule())
                                        .matchedGeometryEffect(id: "segment", in: ns)
                                } else {
                                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                                        .fill(Palette.cardSurface)
                                        .shadow(color: Palette.hairline, radius: 1.25, x: 0, y: 1)
                                        .hairlineBorder(RoundedRectangle(cornerRadius: radius, style: .continuous))
                                        .matchedGeometryEffect(id: "segment", in: ns)
                                }
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovered = $0 ? option.value : (hovered == option.value ? nil : hovered) }
                .accessibilityLabel(option.accessibilityLabel ?? option.title)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(Self.inset(size))

        Group {
            if #available(macOS 26.0, *) {
                segments.background(Capsule().fill(Palette.segmentedTrack))
            } else {
                let trackRadius = size == .regular30 ? Radius.field : Radius.control
                segments.background(RoundedRectangle(cornerRadius: trackRadius, style: .continuous).fill(Palette.segmentedTrack))
            }
        }
        .accessibilityElement(children: .contain)
    }
}

extension View {
    @ViewBuilder func fittedSheet() -> some View {
        if #available(macOS 15.0, *) {
            self.presentationSizing(.fitted)
        } else {
            self
        }
    }
}
