import AppKit
import DigUpKit
import SwiftUI

/// Tight 4-step typography scale and restrained icon sizes shared across the app.
enum Typography {
    static let titleSize: CGFloat = 20
    static let headingSize: CGFloat = 15
    static let bodySize: CGFloat = 13
    static let captionSize: CGFloat = 11

    static let title = Font.system(size: titleSize, weight: .bold)
    static let heading = Font.system(size: headingSize, weight: .semibold)
    static let body = Font.system(size: bodySize)
    static let bodyMedium = Font.system(size: bodySize, weight: .medium)
    static let bodySemibold = Font.system(size: bodySize, weight: .semibold)
    static let caption = Font.system(size: captionSize)
    static let captionMedium = Font.system(size: captionSize, weight: .medium)
    static let captionSemibold = Font.system(size: captionSize, weight: .semibold)
    static let code = Font.system(size: captionSize, design: .monospaced)

    static let iconSmall: CGFloat = 12
    static let iconMedium: CGFloat = 16
    static let iconLarge: CGFloat = 28
}

/// The app's own solid colors, from its icon (moss tiles around an amber D, `Resources/AppIcon`): amber/ember marks
/// what DigUp finds, moss/leaf is for brand accents; selection and controls follow the system accent color.
enum Brand {
    static let amber = Color(red: 0.949, green: 0.635, blue: 0.165)    // #F2A22A, the D
    static let ember = Color(red: 0.851, green: 0.482, blue: 0.102)    // #D97B1A, holds up on light surfaces
    static let moss = Color(red: 0.208, green: 0.400, blue: 0.322)     // #356652, dark icon tile
    static let leaf = Color(red: 0.310, green: 0.502, blue: 0.345)     // #4F8058

    /// High-contrast semantic warning amber (#9C5106 light / #F5AD42 dark), matching shell/ui/tokens.css `--ember-text`.
    nonisolated static let warningNSColor = NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(srgbRed: 0.961, green: 0.678, blue: 0.259, alpha: 1)
            : NSColor(srgbRed: 0.612, green: 0.318, blue: 0.024, alpha: 1)
    }
    static let warningText = Color(nsColor: warningNSColor)

    /// Subtle adaptive amber tint for warning badges (`--ember-soft`).
    static let warningBackground = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(srgbRed: 0.910, green: 0.514, blue: 0.165, alpha: 0.16)
            : NSColor(srgbRed: 0.788, green: 0.431, blue: 0.063, alpha: 0.12)
    })

    /// Single adaptive semantic checkmark color (#265240 light / #93CF9E dark, matching `--moss-text`).
    static let success = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(srgbRed: 0.576, green: 0.812, blue: 0.620, alpha: 1)
            : NSColor(srgbRed: 0.149, green: 0.322, blue: 0.251, alpha: 1)
    })
}

/// Shared width and edge margins so windows and onboarding steps never shift horizontally.
enum LayoutMetrics {
    static let contentWidth: CGFloat = 580
    static let horizontalMargin: CGFloat = 16
}

/// Consistent floor-rounded percentage string across progress, status, and download readouts.
nonisolated func percentText(_ fraction: Double) -> String {
    guard fraction.isFinite else { return "0%" }
    let clamped = max(0, min(1, fraction))
    return "\(Int((clamped * 100).rounded(.down)))%"
}

nonisolated func percentText(done: Int, total: Int) -> String {
    guard total > 0 else { return "0%" }
    return percentText(Double(done) / Double(total))
}

/// Caches Finder/file-type icons so SwiftUI bodies don't call `NSWorkspace.shared.icon(forFile:)` on every render.
enum FileIcons {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 256
        return cache
    }()

    static func icon(forPath path: String) -> NSImage {
        let key = path as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let image = NSWorkspace.shared.icon(forFile: path)
        cache.setObject(image, forKey: key)
        return image
    }

    static func clear() {
        cache.removeAllObjects()
    }
}

/// ⇧ ⌘ Space as keycaps.
struct Keycaps: View {
    let caps: [String]
    var size: CGFloat = Typography.captionSize
    var bordered = true

    static func cornerRadius(for size: CGFloat) -> CGFloat {
        min(6, size * 0.4)
    }

    var body: some View {
        let radius = Self.cornerRadius(for: size)
        HStack(spacing: size * 0.3) {
            ForEach(Array(caps.enumerated()), id: \.offset) { _, cap in
                Text(cap)
                    .font(.system(size: size, weight: .medium, design: .rounded))
                    .frame(minWidth: size * 1.6)
                    .padding(.horizontal, size * 0.45)
                    .padding(.vertical, size * 0.28)
                    .background(RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(Color.primary.opacity(0.07)))
                    .overlay {
                        if bordered {
                            RoundedRectangle(cornerRadius: radius, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
                        }
                    }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(caps.joined(separator: " "))
    }
}

/// "p. 3" or "0:06" on a result: plain secondary metadata in lists, or a dark scrim pill over images/video frames.
struct PlaceBadge: View {
    let text: String
    var icon: String? = nil
    var onImage = false

    var body: some View {
        HStack(spacing: 3) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: Typography.captionSize, weight: .medium))
            }
            Text(text)
                .font((onImage ? Typography.captionSemibold : Typography.caption).monospacedDigit())
        }
        .foregroundStyle(onImage ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
        .padding(.horizontal, onImage ? 6 : 0)
        .padding(.vertical, onImage ? 2 : 0)
        .background {
            if onImage {
                Capsule().fill(Color.black.opacity(0.65))
            }
        }
    }
}

/// Where a moment sits in a recording: a track with the matched stretch lit.
struct MomentBar: View {
    let start: Double
    let end: Double
    let duration: Double
    /// Drawn over a picture: white on a dark track.
    var onImage = false
    /// Where playback is, while it plays.
    var playhead: Double?

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let safeDuration = duration.isFinite && duration > 0 ? duration : 1
            let safeStart = start.isFinite ? start : 0
            let safeEnd = end.isFinite ? end : safeStart
            let from = max(0, min(1, safeStart / safeDuration)), to = max(from, min(1, safeEnd / safeDuration))
            ZStack(alignment: .leading) {
                Capsule().fill(onImage ? Color.white.opacity(0.3) : Color.primary.opacity(0.12))
                Capsule()
                    .fill(onImage ? Color.white : Color.accentColor)
                    .frame(width: max(4, width * (to - from)))
                    .offset(x: width * from)
                if let playhead, playhead.isFinite {
                    Circle()
                        .fill(Color.primary)
                        .frame(width: 9, height: 9)
                        .offset(x: width * max(0, min(1, playhead / safeDuration)) - 4.5)
                }
            }
        }
        .frame(height: 4)
        .accessibilityLabel("At \(ResultRow.clock(start)) of \(ResultRow.clock(duration))")
    }
}

/// What a folder holds, compactly: icon + count per kind (the full wording in the tooltip).
struct KindCounts: View {
    let counts: [FileKind: Int]

    var body: some View {
        HStack(spacing: 10) {
            ForEach(FileKind.allCases.filter { (counts[$0] ?? 0) > 0 }, id: \.self) { kind in
                Label(counts[kind]!.formatted(), systemImage: kind.symbol)
                    .labelStyle(CompactLabel())
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .font(Typography.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .help(description)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(description)
    }

    /// "136 screenshots, 104 images, 25 PDFs"
    var description: String {
        FileKind.allCases.compactMap { kind in
            counts[kind].flatMap { $0 > 0 ? kind.counted($0) : nil }
        }.joined(separator: ", ")
    }
}

private struct CompactLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon.font(.system(size: Typography.captionSize))
            configuration.title
        }
    }
}

extension FileKind {
    /// "1 screenshot", "25 PDFs", "6 audio files"
    func counted(_ count: Int) -> String {
        let one = count == 1
        let noun = switch self {
        case .screenshot: one ? "screenshot" : "screenshots"
        case .image: one ? "image" : "images"
        case .pdf: one ? "PDF" : "PDFs"
        case .doc: one ? "document" : "documents"
        case .audio: one ? "audio file" : "audio files"
        case .video: one ? "video" : "videos"
        case .code: one ? "code file" : "code files"
        }
        return "\(count.formatted()) \(noun)"
    }
}

/// System Settings → Privacy & Security → Files and Folders, where a folder denied in macOS's prompt can be allowed.
func openFolderPrivacySettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
        NSWorkspace.shared.open(url)
    }
}

/// Matched words, which FTS marks with « », in bold while preserving the caller's font size and design.
func highlighted(_ text: String, size: CGFloat = Typography.captionSize,
                 design: Font.Design = .default) -> AttributedString {
    var result = AttributedString()
    var bold = false
    var piece = ""
    func flush() {
        guard !piece.isEmpty else { return }
        var run = AttributedString(piece)
        if bold {
            run.font = .system(size: size, weight: .bold, design: design)
            run.foregroundColor = .primary
        }
        result += run
        piece = ""
    }
    for character in text {
        switch character {
        case "«": flush(); bold = true
        case "»": flush(); bold = false
        default: piece.append(character)
        }
    }
    flush()
    return result
}

// MARK: Hover

/// Uniform full-row hover and selection fill for clickable rows and buttons.
struct RowHoverModifier: ViewModifier {
    var selected: Bool = false
    var cornerRadius: CGFloat = 8
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(selected ? Color.accentColor.opacity(0.22)
                      : hovering ? Color.primary.opacity(0.06) : Color.clear))
            .onHover { hovering = $0 }
    }
}

extension View {
    func rowHover(selected: Bool = false, cornerRadius: CGFloat = 8) -> some View {
        modifier(RowHoverModifier(selected: selected, cornerRadius: cornerRadius))
    }
}

// MARK: Unified Skeletons

/// Single calm placeholder bar shared by every loading state across the app.
struct SkeletonBar: View {
    var width: CGFloat? = nil
    var height: CGFloat = 11
    var cornerRadius: CGFloat = 4

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color.primary.opacity(0.08))
            .frame(width: width, height: height)
            .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
            .accessibilityHidden(true)
    }
}

struct ResultRowSkeleton: View {
    var titleWidth: CGFloat = 150
    var subtitleWidth: CGFloat = 110

    var body: some View {
        HStack(spacing: 10) {
            SkeletonBar(width: ThumbnailView.side, height: ThumbnailView.side, cornerRadius: 5)
            VStack(alignment: .leading, spacing: 5) {
                SkeletonBar(width: titleWidth, height: 12)
                SkeletonBar(width: subtitleWidth, height: 10)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
    }
}

struct GridCellSkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SkeletonBar(height: 132, cornerRadius: 8)
            VStack(alignment: .leading, spacing: 4) {
                SkeletonBar(width: 120, height: 11)
                SkeletonBar(width: 84, height: 9)
            }
            .padding(.horizontal, 2)
        }
    }
}

struct CodeRowSkeleton: View {
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            SkeletonBar(width: 30, height: 30, cornerRadius: 5)
            VStack(alignment: .leading, spacing: 5) {
                SkeletonBar(width: 180, height: 12)
                SkeletonBar(width: 280, height: 10)
                SkeletonBar(width: 220, height: 10)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
    }
}

struct FolderRowSkeleton: View {
    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            SkeletonBar(width: 32, height: 32, cornerRadius: 6)
            VStack(alignment: .leading, spacing: 5) {
                SkeletonBar(width: 130, height: 12)
                SkeletonBar(width: 210, height: 10)
            }
            Spacer(minLength: 8)
            SkeletonBar(width: 90, height: 11)
        }
        .padding(.vertical, 4)
    }
}

struct PreviewSkeleton: View {
    let imageSize: CGSize

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SkeletonBar(height: imageSize.height, cornerRadius: 8)
                .frame(maxWidth: imageSize.width)
                .frame(maxWidth: .infinity)
            VStack(alignment: .leading, spacing: 6) {
                SkeletonBar(width: 180, height: 14)
                SkeletonBar(width: 140, height: 10)
                SkeletonBar(width: 210, height: 10)
            }
            .padding(.top, 12)
            VStack(alignment: .leading, spacing: 6) {
                SkeletonBar(width: 160, height: 11)
                SkeletonBar(width: 220, height: 10)
            }
            .padding(.top, 14)
            Spacer(minLength: 0)
        }
    }
}

// MARK: Shared Views

/// Consistent empty state across the search panel and search window.
struct EmptyStateView: View {
    let symbol: String
    let title: String
    var message: String? = nil
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: Typography.iconLarge, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(Typography.heading)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
            if let message {
                Text(message)
                    .font(Typography.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
            }
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Shared code-search prompt when code search is off or no code query has been typed yet.
struct CodePromptView: View {
    let isOff: Bool
    var examples: [String] = []
    let chooseFolders: () -> Void
    var tryExample: ((String) -> Void)? = nil

    static let panelExamples = [
        "code: retry a request with backoff",
        "code: where the settings are saved",
        "code: parse the command line options",
    ]
    static let windowExamples = [
        "retry a request with backoff",
        "where the settings are saved",
        "parse the command line options",
    ]

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: FileKind.code.symbol)
                .font(.system(size: Typography.iconLarge, weight: .medium))
                .foregroundStyle(.secondary)
            if isOff {
                Text("Code search is off")
                    .font(Typography.heading)
                Text("Search code by behavior or symbol name in a separate index.")
                    .font(Typography.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
                Button("Choose code folders…", action: chooseFolders)
                    .padding(.top, 4)
            } else {
                Text("Search your code")
                    .font(Typography.heading)
                Text("Describe what the code does, or type a symbol name.")
                    .font(Typography.body)
                    .foregroundStyle(.secondary)
                if !examples.isEmpty, let tryExample {
                    VStack(spacing: 6) {
                        ForEach(examples, id: \.self) { example in
                            CodeExampleButton(text: example) { tryExample(example) }
                        }
                    }
                    .padding(.top, 6)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct CodeExampleButton: View {
    let text: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(text)
                .font(Typography.code)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.primary.opacity(hovering ? 0.1 : 0.06)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// Full-width clickable fold for weaker search matches, shared by the search panel and window.
struct WeakerMatchesRow: View {
    let count: Int
    let expanded: Bool
    var selected: Bool = false
    var cornerRadius: CGFloat = 8
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: "chevron.right")
                    .font(.system(size: Typography.captionSize, weight: .semibold))
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                Text(expanded ? "Weaker matches" : "\(count.formatted()) weaker \(count == 1 ? "match" : "matches")")
                    .font(Typography.captionMedium.monospacedDigit())
                Spacer(minLength: 0)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            .rowHover(selected: selected, cornerRadius: cornerRadius)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

/// Shared minus-circle remove button with hover feedback for folder rows.
struct RemoveIconButton: View {
    let help: String
    let accessibilityLabel: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "minus.circle.fill")
                .font(.system(size: Typography.iconMedium))
                .foregroundStyle(hovering ? .primary : .secondary)
                .frame(width: 22, height: 22)
                .background(Circle().fill(hovering ? Color.primary.opacity(0.08) : Color.clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(accessibilityLabel)
    }
}

/// Shared row for an excluded/skipped folder across Settings (Folders & Code) and Onboarding.
struct SkippedFolderRow: View {
    let path: String
    let help: String
    var iconSide: CGFloat = 18
    var iconSlotWidth: CGFloat? = nil
    var spacing: CGFloat = 8
    let remove: () -> Void

    var body: some View {
        HStack(spacing: spacing) {
            Image(nsImage: FileIcons.icon(forPath: path))
                .resizable()
                .frame(width: iconSide, height: iconSide)
                .frame(width: iconSlotWidth ?? iconSide, alignment: .center)
            Text(tildePath(path))
                .font(iconSide <= 16 ? Typography.caption : Typography.body)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            RemoveIconButton(help: help,
                             accessibilityLabel: "Stop skipping \((path as NSString).lastPathComponent)",
                             action: remove)
        }
    }
}

/// Shared "Open code in" editor selector used in Onboarding and Settings → Code.
struct CodeEditorPicker: View {
    let selectedID: String?
    var inForm: Bool = true
    let onChange: (String) -> Void
    @State private var installedEditors: [CodeEditor] = []
    @State private var chosenEditorID = CodeEditor.defaultApp.id

    var body: some View {
        Group {
            if inForm {
                picker
            } else {
                HStack(spacing: 8) {
                    Text("Open code in")
                        .font(Typography.body)
                    picker
                        .labelsHidden()
                        .fixedSize()
                    Spacer(minLength: 0)
                }
            }
        }
        .onAppear { syncEditors() }
        .onChange(of: selectedID) { _, newValue in
            chosenEditorID = CodeEditor.chosen(newValue, from: installedEditors).id
        }
    }

    private var picker: some View {
        Picker("Open code in", selection: Binding(get: { chosenEditorID }, set: {
            chosenEditorID = $0
            onChange($0)
        })) {
            ForEach(installedEditors) { editor in Text(editor.name).tag(editor.id) }
            Text(CodeEditor.defaultApp.name).tag(CodeEditor.defaultApp.id)
        }
    }

    private func syncEditors() {
        let editors = CodeEditor.installed
        installedEditors = editors
        chosenEditorID = CodeEditor.chosen(selectedID, from: editors).id
    }
}

/// Shared boolean setting row: native Form toggle in Settings, or full-row clickable toggle in Onboarding.
struct SettingToggleRow: View {
    let title: String
    var detail: String? = nil
    var detailIsError: Bool = false
    @Binding var isOn: Bool
    var inForm: Bool = false

    var body: some View {
        if inForm {
            Toggle(isOn: $isOn) { label }
        } else {
            HStack(alignment: .center, spacing: 16) {
                label
                Spacer(minLength: 0)
                Toggle(title, isOn: $isOn)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .rowHover(cornerRadius: 8)
            .onTapGesture { isOn.toggle() }
        }
    }

    private var label: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(inForm ? Typography.body : Typography.bodyMedium)
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(Typography.caption)
                    .foregroundStyle(detailIsError ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: Shortcut Recorder

/// Click, then press the new shortcut; Esc cancels. While it listens, the global hotkey steps aside (`listening`) so
/// that pressing the current one lands here instead of opening the panel.
struct ShortcutRecorder: View {
    let combo: KeyCombo?
    /// Tries a combination: nil when it's set, else why it can't be used.
    let apply: (KeyCombo) -> String?
    let listening: (Bool) -> Void
    var capSize: CGFloat = Typography.headingSize
    @State private var recording = false
    @State private var problem: String?
    @State private var hovering = false

    var body: some View {
        let outerRadius = Keycaps.cornerRadius(for: capSize) + 5
        VStack(spacing: 6) {
            Button { setRecording(!recording) } label: {
                Group {
                    if recording {
                        Text("Press shortcut, Esc to cancel")
                            .foregroundStyle(.secondary)
                    } else if let combo {
                        Keycaps(caps: combo.caps, size: capSize, bordered: false)
                    } else {
                        Text("Set shortcut")
                            .foregroundStyle(.secondary)
                    }
                }
                .font(Typography.body)
                .frame(minWidth: 190, minHeight: capSize * 2.4)
                .padding(.horizontal, 12)
                .contentShape(Rectangle())
                .background(RoundedRectangle(cornerRadius: outerRadius, style: .continuous)
                    .fill(Color.primary.opacity(recording ? 0.03 : hovering ? 0.08 : 0.05)))
                .overlay(RoundedRectangle(cornerRadius: outerRadius, style: .continuous)
                    .strokeBorder(recording ? Color.accentColor : Color.primary.opacity(0.15),
                                  lineWidth: recording ? 2 : 1))
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .background(KeyCatcher(active: recording, onKey: handle, onResign: { setRecording(false) }))
            .accessibilityLabel(recording ? "Recording a new shortcut" : "Shortcut \(combo?.display ?? "none"), click to change")
            if let problem {
                Text(problem)
                    .font(Typography.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }
        }
        .onDisappear { setRecording(false) }
    }

    private func setRecording(_ on: Bool) {
        guard on != recording else { return }
        recording = on
        if !on { problem = nil }
        listening(on)
    }

    private func handle(_ event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .function,
                                                                                               .numericPad])
        if event.keyCode == 53, flags.isEmpty { return setRecording(false) }   // Esc
        guard let combo = KeyCombo(keyCode: event.keyCode, flags: flags) else {
            problem = "Use ⌘, ⌥ or ⌃ with a key"
            return
        }
        if let why = apply(combo) {
            problem = why
        } else {
            setRecording(false)
        }
    }
}

/// Takes key presses (⌘-combinations too, before any menu sees them) while `active`. `onResign`: the window or the
/// view lost the keyboard, so listening must stop (the global hotkey is off meanwhile).
private struct KeyCatcher: NSViewRepresentable {
    let active: Bool
    let onKey: (NSEvent) -> Void
    let onResign: () -> Void

    func makeNSView(context: Context) -> KeyCatcherView { KeyCatcherView() }

    func updateNSView(_ view: KeyCatcherView, context: Context) {
        view.onKey = onKey
        view.onResign = onResign
        guard view.active != active else { return }
        view.active = active
        view.activationToken += 1
        let token = view.activationToken
        DispatchQueue.main.async {
            guard view.activationToken == token else { return }
            if active {
                view.window?.makeFirstResponder(view)
            } else if view.window?.firstResponder === view {
                view.window?.makeFirstResponder(nil)
            }
        }
    }
}

private final class KeyCatcherView: NSView {
    var active = false
    var activationToken = 0
    var onKey: (NSEvent) -> Void = { _ in }
    var onResign: () -> Void = {}
    nonisolated(unsafe) private var resignObserver: NSObjectProtocol?

    deinit {
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
    }

    override var acceptsFirstResponder: Bool { active }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
        guard let window else { return }
        resignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
                                                                object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.active else { return }
                self.onResign()
            }
        }
    }

    override func resignFirstResponder() -> Bool {
        let resigning = super.resignFirstResponder()
        if active, resigning {
            let token = activationToken
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active, self.activationToken == token,
                      self.window?.firstResponder !== self else { return }
                self.onResign()
            }
        }
        return resigning
    }

    override func keyDown(with event: NSEvent) {
        if active { onKey(event) } else { super.keyDown(with: event) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard active, window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        onKey(event)
        return true
    }
}
