import SwiftUI
import AppKit
import CloudglideCore
import CloudglideProviders
import CloudglideMacOS

public struct FloatingIslandView: View {
    @ObservedObject public var vm: CloudglideViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var displayScale
    @GestureState private var dragging = false
    private var lingering = State(initialValue: false)
    public init(vm: CloudglideViewModel) { self.vm = vm }

    private var busy: Bool {
        switch vm.state {
        case .thinking, .acting, .verifying, .awaitingConfirmation: true
        default: false
        }
    }
    private var active: Bool { busy || vm.isListening || vm.microphoneStarting }
    private var compactConfirmation: PendingConfirmation? { vm.isExpanded ? nil : vm.pendingConfirmation }
    private var compactConsent: String? { (vm.isExpanded || compactConfirmation != nil) ? nil : vm.consentNotice }
    private var reply: String? { (vm.isExpanded || compactConfirmation != nil || compactConsent != nil) ? nil : vm.ambientToast }
    private var simpleDock: Bool {
        !vm.isExpanded && compactConfirmation == nil && reply == nil && compactConsent == nil
    }

    private var launcher: Bool { simpleDock && !active && !vm.sharing }
    private var resting: Bool {
        launcher && !vm.needsConsent && !vm.hovered && !vm.isDraggingIsland && !lingering.wrappedValue
    }
    private var diffused: Bool { resting && !reduceTransparency && contrast != .increased }
    private var awake: Bool { launcher && !resting }
    private var working: Bool { simpleDock && busy }

    private var label: String {
        if let compactConsent { return compactConsent }
        switch vm.state {
        case .idle: return vm.recentActivityLabel ?? (vm.isListening ? "Listening" : "Ready")
        case .listening: return vm.recentActivityLabel ?? (vm.hasAudio ? "Listening" : "Getting ready")
        case .thinking(let s): return s
        case .acting(let s): return s
        case .verifying: return "Checking"
        case .awaitingConfirmation: return "Review action"
        case .paused: return "Paused"
        case .error: return "Needs attention"
        }
    }

    // Keep the stop target still as recognition, actions and verification alternate.
    private var width: CGFloat {
        if vm.isExpanded { return 544 }
        if compactConfirmation != nil { return 524 }
        if reply != nil { return 414 }
        if compactConsent != nil { return 344 }
        if launcher { return resting ? 62 : 224 }
        return 146
    }
    private var height: CGFloat {
        if !vm.isExpanded {
            if compactConfirmation != nil { return 124 }
            if reply != nil || compactConsent != nil { return 76 }
            if launcher { return resting ? 30 : 38 }
            return 44
        }
        if vm.pendingConfirmation != nil { return 212 }
        if vm.selectedTab != .live { return 328 }
        let base: CGFloat = vm.needsConsent ? 212 : (vm.activity.isEmpty ? 128 : 176)
        return base + ComposerField.height(vm.composerText) - 30
    }

    private var cornerRadius: CGFloat {
        if vm.isExpanded { return 30 }
        if compactConfirmation != nil || reply != nil { return 26 }
        return height / 2
    }

    public var body: some View {
        let animation: Animation? = reduceMotion ? nil : .smooth(duration: 0.32)
        let morph: Animation? = reduceMotion ? nil : .interactiveSpring(
            response: resting ? 0.44 : 0.38, dampingFraction: resting ? 0.94 : 0.86)
        ZStack(alignment: .bottom) {
            Group {
                if vm.isExpanded {
                    editor
                        .frame(width: 544, height: height, alignment: .bottom)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 8)))
                } else {
                    compact.frame(width: width, height: height).transition(.opacity)
                }
            }
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .background {
                IslandSurface(radius: cornerRadius, awake: awake || active || vm.isDraggingIsland)
                    .opacity(diffused ? 0.66 : 1)
                    .overlay {
                        Capsule()
                            .fill(.linearGradient(colors: [.white.opacity(0.13), .white.opacity(0.025)],
                                                  startPoint: .top, endPoint: .bottom))
                            .opacity(diffused ? 1 : 0)
                            .allowsHitTesting(false)
                    }
                    .shadow(color: .black.opacity(simpleDock && !resting ? 0.18 : 0), radius: 7, y: 3)
            }
            .overlay(alignment: .bottom) {
                if simpleDock {
                    // This layer never changes parent as the dock contracts.
                    // The artwork can rise above the glass without clipping.
                    IslandMark(active: active || vm.sharing || awake, listening: vm.isListening,
                               level: vm.audioLevel, floating: true, working: working)
                        .scaleEffect(launcher ? (resting ? 0.64 : 0.72) : 1)
                        .blur(radius: diffused ? 0.85 : 0)
                        .opacity(diffused ? 0.74 : 1)
                        .offset(x: awake ? -90 : 0, y: working ? -46 : 32 - height / 2)
                        .animation(reduceMotion ? nil : .smooth(duration: 0.48), value: working)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .overlay(alignment: .top) {
                if vm.isDraggingIsland && vm.isSnappedToCenter {
                    Capsule()
                        .fill(.white)
                        .frame(width: (contrast == .increased ? 2 : 1) / displayScale, height: 12)
                        .shadow(color: .black.opacity(0.8), radius: 1)
                        .offset(y: working ? -72 : -15)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .offset(y: awake && !reduceMotion ? -3 : 0)
        }
        .animation(animation, value: launcher)
        .animation(morph, value: resting)
        .animation(animation, value: width)
        .animation(animation, value: height)
        .animation(animation, value: vm.selectedTab)
        .animation(animation, value: active)
        .animation(animation, value: working)
        .animation(animation, value: vm.sharing)
        .animation(animation, value: compactConfirmation?.id)
        .animation(animation, value: compactConsent)
        // Both the tracking rect and the text target stay put as the glass lifts.
        .frame(minWidth: 240, minHeight: 50, alignment: .bottom)
        .background(alignment: .bottom) {
            if launcher {
                // WindowServer passes fully clear pixels through to the app below.
                // Keep the landing area under the mark even after the lift.
                Capsule().fill(.black.opacity(0.005))
                    .frame(width: resting ? 84 : 236, height: 46)
            }
        }
        .overlay(alignment: .bottom) {
            if launcher {
                Button { vm.openComposer() } label: {
                    Color.clear.frame(width: 142, height: 46).contentShape(Rectangle())
                }
                .accessibilityLabel("Type a message")
            }
        }
        .contentShape(Rectangle())
        // Give a drag priority over both the middle Type target and the edge controls.
        .highPriorityGesture(islandDrag, including: vm.isExpanded || compactConfirmation != nil ? .subviews : .all)
        .onChange(of: dragging) { _, inProgress in
            // A cancelled gesture resets GestureState without calling onEnded.
            if !inProgress && vm.isDraggingIsland { vm.onIslandDragEnded?() }
        }
        .contextMenu {
            if !vm.isExpanded && compactConfirmation == nil {
                if vm.isListening || vm.microphoneStarting {
                    Button("Stop Listening", systemImage: "mic.slash") { vm.stopOrPause() }
                } else {
                    Button("Talk", systemImage: "mic") { vm.toggleVoiceListening() }
                }
                Button("Type", systemImage: "keyboard") { vm.openComposer() }
                Divider()
                Button("Settings…", systemImage: "gearshape") { vm.openSettings() }
                Button("Center Island", systemImage: "align.horizontal.center") { vm.centerIsland() }
            }
        }
        .onHover { inside in
            guard inside != vm.hovered else { return }
            vm.hovered = inside
            lingering.wrappedValue = !inside && launcher
        }
        .task(id: lingering.wrappedValue) {
            guard lingering.wrappedValue else { return }
            do { try await Task.sleep(for: .milliseconds(270)) } catch { return }
            lingering.wrappedValue = false
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .padding(.bottom, 6)
        .preferredColorScheme(.dark)
        .tint(.white)
        .foregroundStyle(.white)
        .buttonStyle(.plain)
    }

    private var islandDrag: some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .updating($dragging) { _, inProgress, _ in inProgress = true }
            .onChanged { value in
                if !vm.isDraggingIsland { vm.onIslandDragBegan?() }
                vm.onIslandDragChanged?(value.translation)
            }
            .onEnded { _ in vm.onIslandDragEnded?() }
    }

    private var mark: some View {
        IslandMark(active: active || vm.sharing,
                   listening: vm.isListening, level: vm.audioLevel, floating: !vm.isExpanded && compactConfirmation == nil)
    }

    @ViewBuilder
    private var statusIndicators: some View {
        if vm.isListening || vm.microphoneStarting {
            Image(systemName: "mic.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color(red: 1, green: 0.84, blue: 0.62))
                .accessibilityLabel(vm.isListening ? "Microphone on" : "Starting microphone")
        }
        if compactConsent != nil {
            Image(systemName: "display.trianglebadge.exclamationmark")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        } else if vm.sharing {
            Image(systemName: "display")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color(red: 1, green: 0.88, blue: 0.75))
                .symbolEffect(.pulse, options: .nonRepeating, value: reduceMotion ? 0 : vm.observationCount)
                .accessibilityLabel("Sharing screen with \(vm.selectedModel)")
                .help("Sharing with \(vm.activeAgentDisplayName) · \(vm.selectedModel)")
        }
    }

    @ViewBuilder
    private var compact: some View {
        if let request = compactConfirmation {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    mark
                    Text("Confirm in \(request.targetApp)")
                        .font(.system(size: 13.5, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    statusIndicators
                    icon("stop.fill", "Stop · Esc", action: vm.stopOrPause)
                }
                Text(request.action.reason.isEmpty ? request.riskReason : request.action.reason)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white.opacity(0.84))
                    .lineLimit(2)
                HStack(spacing: 14) {
                    if vm.isListening {
                        Text("Say “confirm action” or “cancel”")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Button("Cancel") { vm.respondToConfirmation(approved: false) }
                    primary("Allow") { vm.respondToConfirmation(approved: true) }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        } else {
            // Anchor the glyph independently of the controls during the spring.
            let engaged = active || vm.sharing
            let notice = reply ?? compactConsent
            let sideOffset = width / 2 - 22
            HStack(spacing: 9) {
                if let notice {
                    mark
                    Text(notice).font(.system(size: 13, weight: .medium))
                        .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                } else if launcher {
                    LauncherContents(progress: awake ? 1 : 0)
                } else {
                    Text("Working")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.89))
                        .fixedSize()
                        .opacity(working ? 1 : 0)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.1).delay(working ? 0.22 : 0), value: working)
                        .accessibilityHidden(!working)
                }
            }
                .padding(.leading, notice != nil && engaged ? 40 : 0)
                .padding(.trailing, notice != nil ? 45 : 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(LongPressGesture(minimumDuration: 0.38, maximumDistance: 6)
                    .exclusively(before: TapGesture())
                    .onEnded { value in
                        switch value {
                        case .first: vm.openComposer()
                        case .second: activateForm()
                        }
                    })
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(launcher ? "Talk to Cloudglide" : reply ?? label)
                .accessibilityHint(launcher ? "Press and hold to type." : "Open the composer.")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { activateForm() }
                .accessibilityAction(named: "Type a message") { vm.openComposer() }
                .overlay {
                    // Keep these layers mounted. A newly inserted trailing control
                    // would start at the final width and cross the clipping mask.
                    sessionControl
                        .modifier(DockEdge(offset: -sideOffset, engaged: engaged, reduced: reduceMotion))
                        .allowsHitTesting(engaged)
                        .accessibilityHidden(!engaged)
                    icon("stop.fill", "Stop · Esc", action: vm.stopOrPause)
                        .modifier(DockEdge(offset: sideOffset, engaged: engaged, reduced: reduceMotion))
                        .allowsHitTesting(engaged)
                        .accessibilityHidden(!engaged)
                    if !engaged && reply != nil {
                        icon("xmark", "Dismiss", action: vm.dismissToast)
                            .offset(x: sideOffset)
                    }
                }
                .padding(.horizontal, 4)
        }
    }

    private var sessionControl: some View {
        let mic = vm.isListening || vm.microphoneStarting
        let detail = vm.sharing ? "Sharing with " + vm.selectedModel : "Session settings"
        let description = mic ? "Microphone on. " + detail : detail
        return Button { vm.openSettings(tab: .access) } label: {
            ZStack {
                Circle().fill(.white.opacity(0.085))
                if vm.sharing {
                    Image(systemName: "display")
                        .font(.system(size: 13, weight: .medium))
                        .offset(x: mic ? -1 : 0, y: mic ? -1 : 0)
                }
                if mic {
                    Image(systemName: "mic.fill")
                        .font(.system(size: vm.sharing ? 9 : 13, weight: .semibold))
                        .foregroundStyle(Color(red: 1, green: 0.85, blue: 0.66))
                        .frame(width: 11, height: 13)
                        .background(vm.sharing ? Color(white: 0.17) : .clear, in: Capsule())
                        .offset(x: vm.sharing ? 6 : 0, y: vm.sharing ? 4 : 0)
                } else if !vm.sharing {
                    Image(systemName: "slider.horizontal.3").font(.system(size: 12, weight: .medium))
                }
            }
            .frame(width: 30, height: 30)
            .contentShape(Circle())
        }
        .accessibilityLabel(description)
        .buttonStyle(IslandControlStyle())
        .help(description)
    }

    private func activateForm() {
        if reply != nil { vm.dismissToast() }
        else if compactConsent != nil { vm.openComposer(tab: vm.needsConsent ? .live : .access) }
        else if active || vm.sharing { vm.openComposer() }
        else { vm.toggleVoiceListening() }
    }

    private var micButton: some View {
        let activeMic = vm.isListening || vm.microphoneStarting
        let title = vm.isListening
            ? "Microphone on · Stop"
            : (vm.voiceShortcut.map { "Talk · " + $0 } ?? "Talk")
        return icon(vm.isListening ? "mic.slash.fill" : "mic.fill", title, highlighted: activeMic, tint: Color(red: 1, green: 0.84, blue: 0.62), action: vm.toggleVoiceListening)
    }

    private func icon(_ symbol: String, _ title: String, highlighted: Bool = false, tint: Color = .white, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                .foregroundStyle(highlighted ? tint : .white)
                .frame(width: 30, height: 30)
                .background(highlighted ? tint.opacity(0.20) : .white.opacity(0.085), in: Circle())
                .contentShape(Circle())
        }.buttonStyle(IslandControlStyle()).accessibilityLabel(title).help(title)
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 13) {
            if let request = vm.pendingConfirmation {
                Text("Allow action in " + request.targetApp + "?").font(.headline)
                Text(request.action.reason.isEmpty ? request.riskReason : request.action.reason).lineLimit(3).foregroundStyle(.white.opacity(0.78))
                Spacer(minLength: 0)
                HStack {
                    if vm.isListening {
                        Text("Or say “confirm action”").font(.system(size: 12)).foregroundStyle(.white.opacity(0.65))
                    }
                    Spacer()
                    Button("Cancel") { vm.respondToConfirmation(approved: false) }
                    primary("Allow") { vm.respondToConfirmation(approved: true) }
                }
            } else if vm.selectedTab == .live {
                if vm.needsConsent { consent }
                else if !vm.activity.isEmpty { transcript }
                ComposerField(text: $vm.composerText, submit: vm.submitComposerText, dismiss: vm.collapseComposer)
                    .frame(height: ComposerField.height(vm.composerText))
                    .overlay(alignment: .topLeading) {
                        if vm.composerText.isEmpty {
                            Text("What would you like to do?")
                                .foregroundStyle(.white.opacity(0.54)).font(.system(size: 17))
                                .padding(.top, 4).allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                Spacer(minLength: 0)
                composerControls
            } else {
                settingsHeader
                switch vm.selectedTab {
                case .models: agentSettings
                case .position: positionSettings
                case .access:
                    ScrollView { access.padding(.horizontal, 1) }
                        .scrollBounceBehavior(.basedOnSize)
                case .memory: memorySubView
                case .live: EmptyView()
                }
            }
        }
        .padding(20)
    }

    private var composerControls: some View {
        HStack(spacing: 10) {
            icon("gearshape", "Settings") { vm.openSettings() }
                .accessibilityValue(vm.activeAgentDisplayName)
            Spacer()
            if active || vm.sharing { icon("stop.fill", "Stop", action: vm.stopOrPause) }
            icon(
                vm.sharing ? "display.and.arrow.down" : "display",
                vm.sharing ? "Screen · Sharing with " + vm.selectedModel : "Screen",
                highlighted: vm.sharing,
                tint: Color(red: 1, green: 0.88, blue: 0.75)
            ) { vm.openSettings(tab: .access) }
            icon("clock.arrow.circlepath", "Memory") { vm.openSettings(tab: .memory) }
            micButton
            if !vm.composerText.isEmpty && !vm.needsConsent {
                Button(action: vm.submitComposerText) {
                    Image(systemName: "arrow.up").font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.black).frame(width: 30, height: 30).background(.white, in: Circle())
                }.accessibilityLabel("Send")
            } else { icon("chevron.down", "Collapse", action: vm.collapseComposer) }
        }
        .font(.system(size: 12.5, weight: .medium))
    }

    private var settingsHeader: some View {
        HStack(spacing: 10) {
            icon("chevron.left", "Back to composer") { vm.openComposer() }
            Picker("Settings", selection: Binding(get: { vm.selectedTab }, set: { vm.openSettings(tab: $0) })) {
                ForEach([CloudglideTab.models, .position, .access, .memory]) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.large)
            .frame(maxWidth: .infinity)
            if active || vm.sharing { icon("stop.fill", "Stop", action: vm.stopOrPause) }
            icon("chevron.down", "Collapse", action: vm.collapseComposer)
        }
    }

    private var positionSettings: some View {
        VStack(spacing: 16) {
            HStack(spacing: 10) {
                ForEach(IslandPositionPreset.selectablePresets) { preset in
                    positionTile(preset)
                }
            }
            Text("Drag the island anywhere on screen. Snaps magnetically to center.")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            // Reserve the reset row so the tiles stay still when the selection changes.
            ZStack {
                if vm.islandPosition != .bottomCenter {
                    Button { vm.centerIsland() } label: {
                        Label("Center Island", systemImage: "align.horizontal.center")
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 14)
                            .frame(height: 30)
                            .background(.white.opacity(0.09), in: Capsule())
                    }
                    .buttonStyle(IslandControlStyle())
                }
            }
            .frame(height: 30)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: vm.islandPosition)
    }

    private func positionTile(_ preset: IslandPositionPreset) -> some View {
        let selected = vm.islandPosition == preset
        let anchor: Alignment = switch preset {
        case .bottomLeft: .bottomLeading
        case .bottomRight: .bottomTrailing
        case .topCenter: .top
        case .bottomCenter, .custom: .bottom
        }
        let tile = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let screen = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let strong = contrast == .increased
        return Button { vm.setIslandPosition(preset) } label: {
            VStack(spacing: 12) {
                screen
                    .fill(.black.opacity(0.24))
                    .overlay {
                        screen.strokeBorder(.white.opacity(selected || strong ? 0.9 : 0.48), lineWidth: 1.25)
                    }
                    .frame(width: 66, height: 44)
                    .overlay(alignment: anchor) {
                        Capsule()
                            .fill(.white)
                            .frame(width: 17, height: 5)
                            .padding(5)
                    }
                Text(preset.rawValue)
                    .font(.system(size: 12, weight: selected ? .semibold : .medium))
                    .foregroundStyle(.white.opacity(selected || strong ? 1 : 0.8))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 108)
            .background(.white.opacity(selected ? 0.14 : 0.045), in: tile)
            .overlay {
                tile.strokeBorder(.white.opacity(selected ? 0.85 : (strong ? 0.5 : 0.10)),
                                  lineWidth: selected ? 1.5 : 1)
            }
            .overlay(alignment: .topTrailing) {
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12))
                        .padding(7)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(tile)
        }
        .buttonStyle(IslandControlStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var transcript: some View {
        HStack(spacing: 8) {
            Image(systemName: busy ? "cursorarrow" : "clock").foregroundStyle(.secondary)
            Text(busy ? label : (vm.activity.last(where: { $0.role == "user" })?.text ?? ""))
                .font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary).lineLimit(2)
            Spacer()
        }.frame(height: 34)
    }

    private func primary(_ text: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text).font(.system(size: 12, weight: .semibold)).foregroundStyle(.black)
                .padding(.horizontal, 14).frame(height: 30).background(.white, in: Capsule())
        }
    }

    @ViewBuilder private var consent: some View {
        if !vm.permissions.accessibility || !vm.permissions.screenRecording {
            HStack {
                Text("Desktop access required").font(.headline)
                Spacer()
                primary("Review permissions") { vm.openSettings(tab: .access) }
            }
        } else {
            HStack(spacing: 14) {
                Text("Share screenshots and visible context with \(vm.selectedModel) for this session. Say “share screen” to continue.")
                    .font(.system(size: 13)).lineLimit(4)
                primary("Share & send", vm.allowScreenForSession)
            }
        }
    }

    private var access: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                permission("Screen Recording", vm.permissions.screenRecording, "Privacy_ScreenCapture")
                permission("Accessibility", vm.permissions.accessibility, "Privacy_Accessibility")
                permission("Microphone", vm.permissions.microphone == "authorized", "Privacy_Microphone")
            }
            if let issue = vm.accessNotice { Text(issue).foregroundStyle(.secondary) }
            HStack {
                Text("Cohere Transcribe 2 Nano").fontWeight(.medium)
                Spacer()
                if vm.sttAvailable {
                    Text("On this Mac").foregroundStyle(.secondary)
                } else {
                    Button("Open voice model folder") { vm.showModelFolder() }
                        .help("Add cohere-transcribe-2.0-nano-Q8_0.gguf here to enable voice.")
                }
            }
            HStack(spacing: 18) {
                Text(vm.voiceShortcut.map { "Voice  " + $0 } ?? "Use the microphone button")
                Text(vm.composerRegistered ? "Type  ⌘⇧J" : "Typing shortcut in use")
            }
            if vm.voiceShortcut == "⌃⌥Space" { Text("Another app is using ⌃Space.").foregroundStyle(.secondary) }
            if vm.supportsRememberedVision {
                Toggle(isOn: Binding(get: { vm.remembersVision }, set: { vm.rememberVision($0) })) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Live screen context").fontWeight(.medium)
                        Text("Keep screen ready during voice sessions so requests respond immediately.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.toggleStyle(.switch).controlSize(.small).disabled(vm.signingIn != nil)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if vm.sharing {
                HStack(spacing: 12) {
                    primary("Stop sharing", vm.revokeScreen)
                    if active {
                        Button("End session", action: vm.stopOrPause)
                        if vm.observationAttempts > 0 {
                            Spacer()
                            Text("\(vm.observationCount) of \(vm.observationAttempts) updates received")
                                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                }
            }
            else {
                if !vm.supportsRememberedVision {
                    Text("While sharing, \(vm.selectedModel) receives screenshots and visible context for visual tasks.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 14) {
                    if vm.permissions.screenRecording && vm.permissions.accessibility {
                        primary(vm.remembersVision ? "Start listening" : "Share once & listen", vm.startLive)
                    }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
                    Button("Restart", action: vm.restart)
                }
            }
        }.font(.system(size: 12.5))
    }

    private func permission(_ name: String, _ ok: Bool, _ pane: String) -> some View {
        Button { vm.requestAccess(pane) } label: {
            Label(name, systemImage: ok ? "checkmark" : "arrow.up.right")
                .foregroundStyle(ok ? Color.white.opacity(0.7) : .white).padding(.vertical, 7).padding(.horizontal, 11)
                .background(.white.opacity(0.09), in: Capsule())
        }.accessibilityLabel(name + (ok ? " allowed" : " required"))
    }

    private var agentSettings: some View {
        VStack(spacing: 8) {
            agentList
            HStack(spacing: 10) {
                Text(vm.loginMessage ?? "Active agent · " + vm.activeAgentDisplayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .help(vm.loginMessage ?? vm.activeAgentDisplayName)
                Spacer()
                icon("arrow.clockwise", "Refresh agent status") {
                    Task { await vm.refreshDiagnostics() }
                }
            }
        }
    }

    private var agentList: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(vm.subscriptionProviders) { item in
                    subscriptionRow(item)
                    Divider().opacity(0.55)
                }
                customACPRow
            }
            .padding(.horizontal, 2)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
    }

    private func subscriptionRow(_ item: CloudglideViewModel.SubscriptionProviderItem) -> some View {
        let health = vm.providerHealth(for: item.id)
        let selected = vm.selectedProviderID == item.id
        let signingIn = vm.signingIn == item.id
        let accountAction = item.id == "acp-opencode" ? "Add account" : "Switch account"
        let action = signingIn ? "Cancel" : (health?.available == true ? accountAction : "Connect")

        return HStack(spacing: 12) {
            providerName(item.title, selected: selected, status: subscriptionStatus(health, selected: selected))
                .help(health?.reason ?? item.subtitle)
            modelMenu(item, selected: selected)
            subscriptionButton(action) {
                if signingIn { vm.cancelLogin() }
                else { vm.launchSubscriptionLogin(for: item.id) }
            }
            .accessibilityLabel("\(action), \(item.title)")
            .help(item.usesTerminalLogin && !signingIn ? "Connect \(item.title) in Terminal" : "\(action) · \(item.title)")
        }
        .frame(height: 52)
    }

    private func subscriptionStatus(_ health: ProviderHealth?, selected: Bool) -> String {
        guard let health else { return "Checking" }
        if health.available { return selected ? "Active" : "Ready" }
        if health.reason.localizedCaseInsensitiveContains("CLI not found") { return "Not installed" }
        return "Signed out"
    }

    private func providerName(_ name: String, selected: Bool, status: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Text(name).font(.system(size: 13, weight: .semibold))
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11))
                        .accessibilityHidden(true)
                }
            }
            if let status {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(width: 112, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func modelMenu(_ item: CloudglideViewModel.SubscriptionProviderItem, selected: Bool) -> some View {
        let models = vm.modelsForProvider(item)
        let suggested = models.contains(item.defaultModel) ? item.defaultModel : models.first ?? item.defaultModel
        let model = selected ? vm.selectedModel : suggested
        let shortName = model.hasPrefix("opencode/") ? String(model.dropFirst("opencode/".count)) : model

        return Menu {
            ForEach(models, id: \.self) { option in
                Button {
                    vm.selectProvider(id: item.id, model: option)
                } label: {
                    if selected && option == model {
                        Label(option, systemImage: "checkmark")
                    } else {
                        Text(verbatim: option)
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(verbatim: shortName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .medium))
            }
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(.white.opacity(0.07), in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .accessibilityLabel("\(item.title) model")
        .accessibilityValue(model)
        .help(model)
    }

    private func subscriptionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .frame(width: 106, height: 28)
                .background(.white.opacity(0.10), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(IslandControlStyle())
    }

    private var customACPRow: some View {
        let selected = vm.selectedProviderID == "acp-custom"
        let valid = vm.customACPCommand.hasPrefix("/")
        return HStack(spacing: 12) {
            providerName("Custom ACP", selected: selected, status: selected ? "Active" : nil)
            TextField("Path to a signed-in ACP agent", text: $vm.customACPCommand)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .padding(.horizontal, 11)
                .frame(height: 28)
                .background(.white.opacity(0.07), in: Capsule())
                .accessibilityLabel("Custom ACP command")
                .onSubmit { if valid { useCustomACP() } }
            subscriptionButton("Use", action: useCustomACP)
                .accessibilityLabel("Use custom ACP")
                .disabled(!valid)
                .opacity(valid ? 1 : 0.45)
        }
        .frame(height: 52)
    }

    private func useCustomACP() {
        vm.selectProvider(id: "acp-custom", model: "default")
    }

    private var memorySubView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Picker("", selection: $vm.newMemoryScope) {
                    Text("Pref").tag("preference")
                    Text("Global").tag("global")
                    Text("Task").tag("task")
                }
                .labelsHidden()
                .frame(width: 68)
                .controlSize(.small)

                TextField("Name", text: $vm.newMemoryKey)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5))
                    .frame(width: 110)

                TextField("Remember…", text: $vm.newMemoryValue)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5))
                    .onSubmit { vm.addMemoryEntry() }

                Button("Add") { vm.addMemoryEntry() }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    memoryGroup("Preferences", items: vm.preferenceNotes, clearScope: .preference)
                    memoryGroup("General", items: vm.globalNotes, clearScope: .global)
                    memoryGroup("Current task", items: vm.taskNotes, clearScope: nil)
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private func memoryGroup(_ title: String, items: [MemoryRecord], clearScope: MemoryScope?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.55))
                Spacer()
                if let clearScope, !items.isEmpty {
                    Button("Clear") { vm.clearMemoryScope(clearScope) }
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.5))
                        .buttonStyle(.plain)
                }
            }
            if items.isEmpty {
                Text("No notes").font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.3))
            } else {
                ForEach(items) { rec in
                    HStack {
                        Text(rec.key).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.white)
                        Text(rec.content).font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.75)).lineLimit(2)
                        Spacer()
                        Button { vm.forgetMemory(rec) } label: {
                            Image(systemName: "trash").font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.5))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
        }
    }

}

/// Share the glass spring so a reversal also unwinds the stagger in place.
private struct LauncherContents: View, Animatable {
    nonisolated var progress: CGFloat
    nonisolated var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    private func reveal(from start: CGFloat, to end: CGFloat) -> CGFloat {
        let t = min(1, max(0, (progress - start) / (end - start)))
        return t * t * (3 - 2 * t)
    }

    var body: some View {
        let title = reveal(from: 0.62, to: 0.94)
        let mic = reveal(from: 0.76, to: 1)
        ZStack {
            Text("Control your Mac")
                .font(.system(size: 13, weight: .medium))
                .fixedSize()
                .scaleEffect(0.96 + 0.04 * title)
                .offset(x: 6 * (1 - title))
                .opacity(0.86 * title)
            Image(systemName: "mic")
                .font(.system(size: 14, weight: .medium))
                .frame(width: 28, height: 28)
                .background(.white.opacity(0.08), in: Circle())
                .scaleEffect(0.78 + 0.22 * mic)
                .offset(x: 90 * progress)
                .opacity(0.92 * mic)
        }
    }
}

/// Reveal the controls once there is physical room for them. Driving this
/// from position keeps a reversed or interrupted transition in sync.
private struct DockEdge: ViewModifier, Animatable {
    nonisolated var offset: CGFloat
    let engaged: Bool
    let reduced: Bool

    nonisolated var animatableData: CGFloat {
        get { offset }
        set { offset = newValue }
    }

    func body(content: Content) -> some View {
        let t = min(1, max(0, (abs(offset) - 36) / 14))
        let reveal = reduced ? 1 : t * t * (3 - 2 * t)
        content
            .scaleEffect(0.74 + 0.26 * reveal)
            .opacity(engaged ? reveal : 0)
            .offset(x: offset)
    }
}

private struct IslandControlStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.91 : 1)
            .opacity(configuration.isPressed ? 0.75 : 1)
            .animation(reduceMotion ? nil : .smooth(duration: configuration.isPressed ? 0.08 : 0.17),
                       value: configuration.isPressed)
    }
}
