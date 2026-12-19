import RemoteCore
import SwiftUI

struct RemoteView: View {
    static let size = CGSize(width: 264, height: 560)

    @Bindable var model: RemoteModel
    let updates: UpdateChecker

    var body: some View {
        VStack(spacing: 14) {
            header
            if model.localNetworkDenied {
                MessageView(
                    symbol: "wifi.exclamationmark", title: "Local Network Is Off",
                    detail: "Allow Flick in Privacy & Security › Local Network.",
                    action: ("Open Settings", model.openLocalNetworkSettings))
            } else if let session = model.selected {
                screen(for: session).id(session.id)
            } else if model.appleTVs.isEmpty {
                searching(for: nil)
            } else {
                ChooserView(model: model)
            }
        }
        .padding(20)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Color(white: 0.11), in: shape)
        .overlay(shape.strokeBorder(.white.opacity(0.12)))
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 34, style: .continuous) }

    @ViewBuilder
    private func screen(for session: AppleTVSession) -> some View {
        switch session.status {
        case .connected: controls(for: session)
        case .connecting:
            ProgressView().controlSize(.regular).frame(maxWidth: .infinity, maxHeight: .infinity)
        case .searching: searching(for: session)
        case .unpaired(let message):
            MessageView(
                symbol: "appletv.fill", title: "Pair with \(model.title(of: session))",
                detail: message ?? "A code will appear on your TV.",
                action: ("Pair", {
                    model.select(session)
                    session.beginPairing()
                }))
        case .enteringCode(let message):
            CodeEntryView(session: session, message: message)
        case .failed(let message):
            MessageView(
                symbol: "exclamationmark.triangle.fill", title: "Can’t Connect", detail: message,
                action: ("Try Again", session.open))
        }
    }

    // MARK: Header

    private var header: some View {
        HStack {
            Menu {
                ForEach(Array(model.appleTVs.enumerated()), id: \.element.id) { index, session in
                    let item = Toggle(
                        menuTitle(of: session),
                        isOn: Binding(get: { session === model.selected }, set: { _ in model.select(session) }))
                    if index < 9 {
                        item.keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                    } else {
                        item
                    }
                }
                Divider()
                if let session = model.selected, session.isPaired {
                    Button("Forget “\(model.title(of: session))”", action: model.forgetSelected)
                }
                Toggle("Open at Login", isOn: $model.opensAtLogin)
                Button("Quit Flick") { NSApp.terminate(nil) }
            } label: {
                HStack(spacing: 5) {
                    Text(model.selected.map(model.title) ?? "Apple TV")
                        .font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold)).opacity(0.5)
                }
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)

            Spacer(minLength: 8)

            if let version = updates.available {
                Button(action: updates.openDownloadPage) {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 32, height: 32)
                        .background(.blue, in: Circle())
                }
                .buttonStyle(.plain)
                .help("Get Flick \(version)")
                .accessibilityLabel("Get Flick \(version)")
            }
            if let session = model.selected, session.status == .connected {
                Button(action: session.togglePower) {
                    Image(systemName: "power")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(session.isAwake ? .white : .green)
                        .frame(width: 32, height: 32)
                        .background(Color(white: 0.22), in: Circle())
                }
                .buttonStyle(.plain)
                .help(session.isAwake ? "Turn off" : "Turn on")
                .accessibilityLabel(session.isAwake ? "Turn off" : "Turn on")
            }
        }
        .frame(height: 32)
        .padding(.leading, 4)
    }

    private func menuTitle(of session: AppleTVSession) -> String {
        let title = model.title(of: session)
        if !session.isPaired { return "\(title) — Not Paired" }
        return session.endpoint == nil ? "\(title) — Not Found" : title
    }

    // MARK: Remote

    @State private var padPressed = false

    private func controls(for session: AppleTVSession) -> some View {
        VStack(spacing: 18) {
            TouchPad(model: model, isPressed: $padPressed)
                .background {
                    RoundedRectangle(cornerRadius: 26, style: .continuous)
                        .fill(Color(white: padPressed ? 0.22 : 0.17))
                        .overlay { edgeDots }
                        .animation(.easeOut(duration: 0.12), value: padPressed)
                }

            HStack(alignment: .top) {
                VStack(spacing: 14) {
                    RemoteKey("chevron.backward", "Back", model, .back)
                    RemoteKey("playpause", "Play/Pause", model, .playPause)
                    CircleKey(symbol: "speaker.slash", isOn: session.isMuted, action: session.toggleMute)
                        .disabled(!session.canMute)
                        .opacity(session.canMute ? 1 : 0.35)
                        .help(session.canMute ? "Mute" : "This TV doesn’t let the Apple TV mute it")
                        .accessibilityLabel(session.isMuted ? "Unmute" : "Mute")
                }
                Spacer()
                VStack(spacing: 14) {
                    RemoteKey("tv", "Home", model, .home)
                        .help("Home. Hold for Control Center.")
                    VStack(spacing: 0) {
                        VolumeKey("plus", "Volume Up", model, .volumeUp)
                        VolumeKey("minus", "Volume Down", model, .volumeDown)
                    }
                }
            }
            .padding(.horizontal, 26)
        }
    }

    private var edgeDots: some View {
        ZStack {
            let edges: [Alignment] = [.top, .bottom, .leading, .trailing]
            ForEach(edges.indices, id: \.self) { index in
                Circle().fill(.white.opacity(0.28)).frame(width: 5, height: 5)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: edges[index])
            }
        }
        .padding(16)
    }

    // MARK: Other states

    private func searching(for session: AppleTVSession?) -> some View {
        VStack(spacing: 12) {
            ProgressView().controlSize(.regular)
            Text("Looking for \(session.map(model.title) ?? "Apple TV")…")
                .font(.system(size: 13, weight: .medium))
            Text("Make sure it’s on the same network as this Mac.")
                .font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Keys

private let keySize: CGFloat = 66

private func keyColor(_ isPressed: Bool) -> Color { Color(white: isPressed ? 0.36 : 0.22) }

/// Thin outlines, like the markings on the Siri Remote.
private struct KeySymbol: View {
    let name: String

    var body: some View {
        Image(systemName: name)
            .symbolRenderingMode(.monochrome) // otherwise the TV's screen is shaded in
            .font(.system(size: 22, weight: .regular))
    }
}

/// Calls back on press and on release, so holding a key works like it does on the real remote.
private struct PressModifier: ViewModifier {
    @Binding var isPressed: Bool
    let onPress: () -> Void
    let onRelease: () -> Void

    func body(content: Content) -> some View {
        content
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !isPressed else { return }
                        isPressed = true
                        onPress()
                    }
                    .onEnded { _ in
                        isPressed = false
                        onRelease()
                    }
            )
            .animation(.easeOut(duration: 0.12), value: isPressed)
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                onPress()
                onRelease()
            }
    }
}

private struct RemoteKey: View {
    let symbol: String, label: String, model: RemoteModel, button: RemoteButton
    @State private var isPressed = false

    init(_ symbol: String, _ label: String, _ model: RemoteModel, _ button: RemoteButton) {
        (self.symbol, self.label, self.model, self.button) = (symbol, label, model, button)
    }

    var body: some View {
        KeySymbol(name: symbol)
            .frame(width: keySize, height: keySize)
            .background(keyColor(isPressed), in: Circle())
            .contentShape(Circle())
            .modifier(PressModifier(
                isPressed: $isPressed, onPress: { model.press(button) }, onRelease: { model.release(button) }))
            .accessibilityLabel(label)
    }
}

/// Repeats while held.
private struct VolumeKey: View {
    let symbol: String, label: String, model: RemoteModel, button: RemoteButton
    @State private var isPressed = false
    @State private var repeating: Task<Void, Never>?

    init(_ symbol: String, _ label: String, _ model: RemoteModel, _ button: RemoteButton) {
        (self.symbol, self.label, self.model, self.button) = (symbol, label, model, button)
    }

    var body: some View {
        KeySymbol(name: symbol)
            .frame(width: keySize, height: keySize + 7)
            .background(keyColor(isPressed), in: shape)
            .contentShape(shape)
            .modifier(PressModifier(isPressed: $isPressed, onPress: start, onRelease: stop))
            .onDisappear(perform: stop)
            .accessibilityLabel(label)
    }

    /// Half of the volume pill.
    private var shape: UnevenRoundedRectangle {
        let top = button == .volumeUp ? keySize / 2 : 0, bottom = keySize / 2 - top
        return UnevenRoundedRectangle(
            topLeadingRadius: top, bottomLeadingRadius: bottom, bottomTrailingRadius: bottom, topTrailingRadius: top)
    }

    private func start() {
        model.tap(button)
        repeating = Task {
            try? await Task.sleep(for: .milliseconds(400))
            while !Task.isCancelled {
                model.tap(button)
                try? await Task.sleep(for: .milliseconds(130))
            }
        }
    }

    private func stop() {
        repeating?.cancel()
        repeating = nil
    }
}

private struct CircleKey: View {
    let symbol: String, isOn: Bool, action: () -> Void

    private struct Style: ButtonStyle {
        let isOn: Bool
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .foregroundStyle(isOn ? .black : .white)
                .background(isOn ? .white : keyColor(configuration.isPressed), in: Circle())
                .contentShape(Circle())
        }
    }

    var body: some View {
        Button(action: action) {
            KeySymbol(name: symbol).frame(width: keySize, height: keySize)
        }
        .buttonStyle(Style(isOn: isOn))
    }
}

// MARK: - Messages and pairing

private struct PillButton: View {
    let title: String, action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 14, weight: .semibold))
                .padding(.horizontal, 22).padding(.vertical, 9)
                .background(Color(white: 0.26), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

private struct MessageView: View {
    let symbol: String, title: String, detail: String, action: (title: String, run: () -> Void)

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 40)).foregroundStyle(.secondary).padding(.bottom, 8)
            Text(title).font(.system(size: 16, weight: .semibold))
            Text(detail).font(.system(size: 13)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            PillButton(title: action.title, action: action.run).padding(.top, 12)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Shown when there are several Apple TVs and none has been picked yet.
private struct ChooserView: View {
    let model: RemoteModel

    var body: some View {
        VStack(spacing: 16) {
            Text("Choose an Apple TV").font(.system(size: 16, weight: .semibold))
            ViewThatFits(in: .vertical) {
                list
                ScrollView { list }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var list: some View {
        VStack(spacing: 8) {
            ForEach(model.appleTVs) { session in
                Button { model.select(session) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "appletv.fill").foregroundStyle(.secondary)
                        Text(model.title(of: session)).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .font(.system(size: 14, weight: .medium))
                    .padding(.horizontal, 14)
                    .frame(height: 46)
                    .background(Color(white: 0.2), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

private struct CodeEntryView: View {
    let session: AppleTVSession
    let message: String?
    @State private var code = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(spacing: 8) {
            Text("Enter Code").font(.system(size: 16, weight: .semibold))
            Text(message ?? "Type the code shown on your TV.")
                .font(.system(size: 13)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ZStack {
                // Takes the typing; the boxes below show it.
                TextField("Code", text: $code)
                    .textFieldStyle(.plain)
                    .focused($isFocused)
                    .opacity(0.01)
                HStack(spacing: 8) {
                    ForEach(0..<4, id: \.self) { index in
                        Text(index < code.count ? String(Array(code)[index]) : "")
                            .font(.system(size: 26, weight: .medium, design: .rounded))
                            .frame(width: 44, height: 54)
                            .background(Color(white: 0.2), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(.white.opacity(index == code.count ? 0.6 : 0), lineWidth: 1.5)
                            }
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 14)
            .disabled(session.checkingCode)
            .opacity(session.checkingCode ? 0.5 : 1)

            PillButton(title: "Cancel", action: session.cancelPairing)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { isFocused = true }
        .onChange(of: code) {
            let digits = String(code.filter { $0.isASCII && $0.isNumber }.prefix(4))
            if digits != code { code = digits }
            if digits.count == 4 { session.submit(code: digits) }
        }
    }
}
