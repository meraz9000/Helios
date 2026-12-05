import AppKit
import Metal
import SwiftUI

enum HeliosQualityMode: UInt8, CaseIterable, Identifiable {
    case auto = 0
    case survivalText = 1
    case lowBandwidth = 2
    case balanced = 3
    case smooth = 4

    var id: UInt8 { rawValue }

    var shortLabel: String {
        switch self {
        case .auto: return "Auto"
        case .survivalText: return "Text"
        case .lowBandwidth: return "Low"
        case .balanced: return "Bal"
        case .smooth: return "Smooth"
        }
    }

    var fullLabel: String {
        switch self {
        case .auto: return "Auto Adaptive"
        case .survivalText: return "Survival Text (<150 kbps)"
        case .lowBandwidth: return "Low Bandwidth (720p)"
        case .balanced: return "Balanced (1080p)"
        case .smooth: return "Smooth (60 FPS)"
        }
    }
}

struct LabComputer: Codable, Identifiable, Equatable {
    let device_id: String
    var name: String
    var os: String
    var online: Bool
    var active_sessions: UInt32

    var id: String { device_id }

    var osLabel: String {
        switch os.lowercased() {
        case "windows": return "Windows"
        case "macos": return "macOS"
        case "linux": return "Linux"
        default: return os.isEmpty ? "PC" : os.capitalized
        }
    }

    var iconName: String {
        switch os.lowercased() {
        case "windows": return "pc"
        case "macos": return "laptopcomputer"
        default: return "desktopcomputer"
        }
    }
}

@MainActor
final class HeliosSessionViewModel: ObservableObject {
    @Published var relayURL: String = "wss://137-184-27-200.sslip.io/ws"
    @Published var computers: [LabComputer] = []
    @Published var activeHostID: String? = nil
    @Published var activeHostName: String = ""
    @Published var isRefreshingHosts: Bool = false
    @Published var hasCompletedInitialScan: Bool = false
    @Published var relayReachable: Bool = true
    @Published var selectedMode: HeliosQualityMode = .auto {
        didSet { bridge.setQualityMode(selectedMode.rawValue) }
    }
    @Published var mapCommandToCtrl: Bool = true
    @Published var autoReconnect: Bool = true
    @Published var hudCollapsed: Bool = false
    @Published var showServerSettings: Bool = false
    @Published var activeMonitor: UInt32 = 0
    @Published var remoteCursor: NSCursor?
    @Published var isConnected: Bool = false
    @Published var isConnecting: Bool = false
    @Published var isUsingRelay: Bool = false
    @Published var connectionPath: String = "Idle"
    @Published var rttMs: Double = 0
    @Published var bitrateKbps: Int = 0
    @Published var fps: Double = 0
    @Published var statusMessage: String = "Scanning for your computers..."
    @Published var connectionError: String? = nil

    let renderer: HeliosMetalRenderer?
    let bridge: HeliosRustBridge

    private static let relayURLDefaultsKey = "helios.relayURL"
    private static let knownComputersDefaultsKey = "helios.knownComputers"

    private var targetHostID: String = ""
    private var userRequestedDisconnect = false
    private var wantConnected = false
    private var hasConnectedCurrentSession = false
    private var reconnectDelaySecs: Double = 2.0
    private var reconnectWorkItem: DispatchWorkItem?
    private var wakeObserver: NSObjectProtocol?
    private var pollTask: Task<Void, Never>?
    private var refreshInFlight = false

    init() {
        let device = MTLCreateSystemDefaultDevice()
        self.renderer = device.flatMap { HeliosMetalRenderer(device: $0) }
        self.bridge = HeliosRustBridge(renderer: self.renderer)

        if let savedRelay = UserDefaults.standard.string(forKey: Self.relayURLDefaultsKey),
           !savedRelay.isEmpty
        {
            self.relayURL = savedRelay
        }

        self.computers = Self.loadKnownComputers()

        self.bridge.onTelemetry = { [weak self] t in
            DispatchQueue.main.async {
                guard let self else { return }
                self.rttMs = Double(t.rtt_ms)
                self.bitrateKbps = Int(t.video_kbps)
                self.fps = Double(t.fps)
                self.isUsingRelay = t.using_relay
                self.connectionPath = t.using_relay ? "Relay" : "Direct P2P"
            }
        }

        self.bridge.onCursorShape = { [weak self] cursor in
            DispatchQueue.main.async {
                self?.remoteCursor = cursor
            }
        }

        self.bridge.onClipboardReceived = { [weak self] text in
            DispatchQueue.main.async {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
                self?.statusMessage = "Pulled \(text.count) clipboard chars from Windows"
            }
        }

        self.bridge.onStateChange = { [weak self] code, msg in
            DispatchQueue.main.async {
                guard let self else { return }
                self.statusMessage = msg
                switch code {
                case 2:
                    self.isConnected = true
                    self.isConnecting = false
                    self.hasConnectedCurrentSession = true
                    self.isUsingRelay = false
                    self.connectionError = nil
                    self.reconnectDelaySecs = 2.0
                    self.connectionPath = "Direct P2P"
                    UserDefaults.standard.set(self.relayURL, forKey: Self.relayURLDefaultsKey)
                case 3:
                    self.isConnected = true
                    self.isConnecting = false
                    self.hasConnectedCurrentSession = true
                    self.isUsingRelay = true
                    self.connectionError = nil
                    self.reconnectDelaySecs = 2.0
                    self.connectionPath = "Relay"
                    UserDefaults.standard.set(self.relayURL, forKey: Self.relayURLDefaultsKey)
                case 1:
                    self.isConnecting = true
                    self.connectionError = nil
                    self.connectionPath = "Connecting..."
                default:
                    self.isConnected = false
                    self.remoteCursor = nil
                    self.connectionPath = "Idle"
                    self.rttMs = 0
                    self.bitrateKbps = 0
                    self.fps = 0
                    if self.hasConnectedCurrentSession && self.autoReconnect && self.wantConnected && !self.userRequestedDisconnect {
                        self.isConnecting = true
                        self.scheduleReconnect()
                    } else {
                        self.isConnecting = false
                        self.wantConnected = false
                        self.activeHostID = nil
                        if code == 4 && !msg.isEmpty {
                            self.connectionError = msg
                        }
                        self.refreshHosts(silent: true)
                    }
                }
            }
        }

        // Auto-reconnect when macOS wakes from sleep (or rescan lobby computers)
        self.wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.hasConnectedCurrentSession && self.autoReconnect && self.wantConnected {
                    self.statusMessage = "macOS woke from sleep — reconnecting..."
                    self.reconnectNow()
                } else if !self.isConnected && !self.isConnecting {
                    self.refreshHosts(silent: true)
                }
            }
        }

        startLobbyPolling()
    }

    deinit {
        pollTask?.cancel()
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
    }

    private static func loadKnownComputers() -> [LabComputer] {
        guard let data = UserDefaults.standard.data(forKey: knownComputersDefaultsKey),
              let decoded = try? JSONDecoder().decode([LabComputer].self, from: data)
        else {
            return []
        }
        return decoded
            .map {
                LabComputer(
                    device_id: $0.device_id,
                    name: $0.name,
                    os: $0.os,
                    online: false,
                    active_sessions: 0
                )
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func saveKnownComputers() {
        let toStore = computers.map {
            LabComputer(
                device_id: $0.device_id,
                name: $0.name,
                os: $0.os,
                online: false,
                active_sessions: 0
            )
        }
        if let data = try? JSONEncoder().encode(toStore) {
            UserDefaults.standard.set(data, forKey: Self.knownComputersDefaultsKey)
        }
    }

    private func startLobbyPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            while !Task.isCancelled {
                let shouldContinue: Bool = {
                    guard let self else { return false }
                    if !self.isConnected && !self.isConnecting && !self.wantConnected {
                        self.refreshHosts(silent: self.hasCompletedInitialScan)
                    }
                    return true
                }()
                if !shouldContinue { return }
                try? await Task.sleep(nanoseconds: 4_000_000_000)
            }
        }
    }

    func refreshHosts(silent: Bool = false) {
        guard !refreshInFlight else { return }
        refreshInFlight = true
        let url = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !silent {
            isRefreshingHosts = true
            statusMessage = "Scanning for your computers..."
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let hosts = HeliosRustBridge.listOnlineHosts(relayURL: url)
            DispatchQueue.main.async {
                self.refreshInFlight = false
                self.isRefreshingHosts = false
                self.hasCompletedInitialScan = true

                guard let onlineHosts = hosts else {
                    self.relayReachable = false
                    self.computers = self.computers.map { comp in
                        LabComputer(
                            device_id: comp.device_id,
                            name: comp.name,
                            os: comp.os,
                            online: false,
                            active_sessions: 0
                        )
                    }
                    if !self.isConnecting {
                        self.statusMessage = "Can't reach relay server — retrying..."
                    }
                    return
                }

                self.relayReachable = true
                var mergedByID: [String: LabComputer] = [:]
                for known in self.computers {
                    mergedByID[known.device_id] = LabComputer(
                        device_id: known.device_id,
                        name: known.name,
                        os: known.os,
                        online: false,
                        active_sessions: 0
                    )
                }
                for host in onlineHosts {
                    mergedByID[host.device_id] = LabComputer(
                        device_id: host.device_id,
                        name: host.name,
                        os: host.os,
                        online: true,
                        active_sessions: host.active_sessions
                    )
                }

                let sorted = mergedByID.values.sorted { lhs, rhs in
                    if lhs.online != rhs.online {
                        return lhs.online && !rhs.online
                    }
                    let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                    if cmp != .orderedSame {
                        return cmp == .orderedAscending
                    }
                    return lhs.device_id < rhs.device_id
                }

                self.computers = sorted
                self.saveKnownComputers()

                if !self.isConnecting {
                    let onlineCount = onlineHosts.count
                    self.statusMessage = onlineCount == 0
                        ? "No computers online yet"
                        : "\(onlineCount) computer\(onlineCount == 1 ? "" : "s") ready"
                }
            }
        }
    }

    func applyRelayURL() {
        relayURL = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        UserDefaults.standard.set(relayURL, forKey: Self.relayURLDefaultsKey)
        connectionError = nil
        refreshHosts(silent: false)
    }

    func forgetComputer(_ computer: LabComputer) {
        computers.removeAll { $0.device_id == computer.device_id }
        saveKnownComputers()
    }

    func connect(to computer: LabComputer) {
        guard computer.online else { return }
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil

        targetHostID = computer.device_id
        activeHostID = computer.device_id
        activeHostName = computer.name
        connectionError = nil
        userRequestedDisconnect = false
        wantConnected = true
        hasConnectedCurrentSession = false
        reconnectDelaySecs = 2.0
        UserDefaults.standard.set(relayURL, forKey: Self.relayURLDefaultsKey)
        startConnection()
    }

    func disconnect() {
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        userRequestedDisconnect = true
        wantConnected = false
        hasConnectedCurrentSession = false
        isConnecting = false
        bridge.disconnect()
        isConnected = false
        activeHostID = nil
        remoteCursor = nil
        connectionPath = "Idle"
        rttMs = 0
        bitrateKbps = 0
        fps = 0
        connectionError = nil
        statusMessage = "Disconnected"
        refreshHosts(silent: true)
    }

    func connectOrDisconnect() {
        if isConnected || isConnecting || wantConnected {
            disconnect()
            return
        }
        if let firstOnline = computers.first(where: { $0.online }) {
            connect(to: firstOnline)
        } else {
            refreshHosts(silent: false)
        }
    }

    private func startConnection() {
        guard !targetHostID.isEmpty else { return }
        isConnecting = true
        let ok = bridge.connect(
            relayURL: relayURL,
            hostID: targetHostID,
            modeRaw: selectedMode.rawValue
        )
        if ok {
            let label = activeHostName.isEmpty ? "computer" : activeHostName
            statusMessage = "Connecting to \(label)..."
        } else {
            isConnecting = false
            connectionError = "Failed to start Helios QUIC client"
            statusMessage = "Failed to start Helios QUIC client"
            if hasConnectedCurrentSession && autoReconnect && wantConnected {
                scheduleReconnect()
            } else {
                wantConnected = false
                activeHostID = nil
            }
        }
    }

    private func scheduleReconnect() {
        reconnectWorkItem?.cancel()
        let delay = reconnectDelaySecs
        reconnectDelaySecs = min(reconnectDelaySecs * 2.0, 15.0)
        statusMessage = "Connection dropped — reconnecting in \(Int(delay))s..."

        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.wantConnected, !self.userRequestedDisconnect else { return }
                self.startConnection()
            }
        }
        reconnectWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    func reconnectNow() {
        reconnectWorkItem?.cancel()
        reconnectDelaySecs = 2.0
        bridge.disconnect()
        startConnection()
    }

    func syncClipboardToWindows() {
        if let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
            bridge.sendClipboard(text)
            statusMessage = "Pushed \(text.count) clipboard chars to Windows"
        }
    }

    func pullClipboardFromWindows() {
        bridge.requestClipboard()
    }

    func cycleMonitor() {
        activeMonitor = (activeMonitor + 1) % 4
        bridge.switchMonitor(activeMonitor)
        statusMessage = "Switched to Windows Monitor #\(activeMonitor)"
    }
}

// MARK: - Computer Row Card

private struct LabComputerRow: View {
    let computer: LabComputer
    let isConnectingThis: Bool
    let isBusyOther: Bool
    let onConnect: () -> Void
    let onCancel: () -> Void
    let onForget: () -> Void

    @State private var isHovered = false

    private var canClickRow: Bool {
        computer.online && !isConnectingThis && !isBusyOther
    }

    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(
                        computer.online
                            ? Color.orange.opacity(isHovered || isConnectingThis ? 0.28 : 0.18)
                            : Color.white.opacity(0.06)
                    )
                    .frame(width: 42, height: 42)
                Image(systemName: computer.iconName)
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(computer.online ? Color.orange : Color.secondary)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(computer.name)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(computer.online ? Color.primary : Color.secondary)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    Circle()
                        .fill(computer.online ? Color.green : Color.gray.opacity(0.5))
                        .frame(width: 7, height: 7)
                    Text(statusSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            if isConnectingThis {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.orange)
                    Button("Cancel") {
                        onCancel()
                    }
                    .buttonStyle(HeliosGlassButtonStyle())
                }
            } else if computer.online {
                Button {
                    onConnect()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "bolt.fill")
                        Text("Connect")
                    }
                    .frame(minWidth: 88)
                }
                .buttonStyle(HeliosGlassButtonStyle(prominent: true, tint: .orange))
                .disabled(isBusyOther)
            } else {
                HStack(spacing: 8) {
                    Text("Offline")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.06), in: Capsule())

                    Button {
                        onForget()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .background(Color.white.opacity(0.06), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Remove offline computer from list")
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .heliosGlassCard(
            cornerRadius: 16,
            tint: isConnectingThis ? .orange : (isHovered && canClickRow ? .orange : nil)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(
                    isConnectingThis
                        ? Color.orange.opacity(0.85)
                        : (isHovered && canClickRow ? Color.orange.opacity(0.45) : Color.clear),
                    lineWidth: 1.5
                )
        }
        .opacity(computer.online ? (isBusyOther ? 0.55 : 1.0) : 0.72)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.14)) {
                isHovered = hovering
            }
        }
        .onTapGesture {
            if canClickRow {
                onConnect()
            }
        }
        .contextMenu {
            if computer.online {
                Button("Connect") { onConnect() }
            } else {
                Button("Remove from List", role: .destructive) { onForget() }
            }
        }
    }

    private var statusSubtitle: String {
        if isConnectingThis {
            return "Connecting · \(computer.osLabel)"
        }
        if computer.online {
            if computer.active_sessions > 0 {
                return "Online · In Session · \(computer.osLabel)"
            }
            return "Online · Ready · \(computer.osLabel)"
        }
        return "Offline · \(computer.osLabel)"
    }
}

// MARK: - Lobby View (Liquid Glass Landing Screen)

private struct HeliosLobbyView: View {
    @ObservedObject var vm: HeliosSessionViewModel

    var body: some View {
        ZStack {
            // Deep obsidian-indigo ambient backdrop with soft warm solar radiance
            LinearGradient(
                colors: [
                    Color(red: 0.05, green: 0.07, blue: 0.12),
                    Color(red: 0.08, green: 0.10, blue: 0.17),
                    Color(red: 0.04, green: 0.05, blue: 0.09),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color.orange.opacity(0.26),
                            Color.amberGlow.opacity(0.10),
                            Color.clear,
                        ],
                        center: .center,
                        startRadius: 10,
                        endRadius: 340
                    )
                )
                .frame(width: 680, height: 680)
                .offset(x: -220, y: -170)
                .blur(radius: 28)

            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color.cyan.opacity(0.18),
                            Color.blue.opacity(0.08),
                            Color.clear,
                        ],
                        center: .center,
                        startRadius: 10,
                        endRadius: 320
                    )
                )
                .frame(width: 640, height: 640)
                .offset(x: 240, y: 180)
                .blur(radius: 34)

            // Main floating Liquid Glass card
            VStack(alignment: .leading, spacing: 20) {
                // Header
                HStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(
                                LinearGradient(
                                    colors: [Color.orange, Color(red: 0.96, green: 0.45, blue: 0.15)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 44, height: 44)
                            .shadow(color: .orange.opacity(0.45), radius: 12, y: 4)
                        Image(systemName: "sun.max.fill")
                            .font(.system(size: 21, weight: .bold))
                            .foregroundStyle(.white)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Helios")
                            .font(.system(size: 24, weight: .bold, design: .rounded))
                        Text("Private Lab Remote Desktop")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Button {
                        vm.refreshHosts(silent: false)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.clockwise")
                                .rotationEffect(.degrees(vm.isRefreshingHosts ? 360 : 0))
                                .animation(
                                    vm.isRefreshingHosts
                                        ? .linear(duration: 0.9).repeatForever(autoreverses: false)
                                        : .default,
                                    value: vm.isRefreshingHosts
                                )
                            Text("Refresh")
                        }
                    }
                    .buttonStyle(HeliosGlassButtonStyle())
                }

                // Lab Computers List
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("YOUR COMPUTERS")
                            .font(.system(size: 11, weight: .semibold))
                            .tracking(0.8)
                            .foregroundStyle(.secondary)
                        Spacer()
                        HStack(spacing: 6) {
                            if vm.isConnecting {
                                ProgressView()
                                    .controlSize(.mini)
                                    .tint(.orange)
                            }
                            Text(vm.statusMessage)
                                .font(.caption)
                                .foregroundStyle(vm.relayReachable ? Color.secondary : Color.orange)
                                .lineLimit(1)
                        }
                    }

                    if vm.computers.isEmpty {
                        HStack(spacing: 14) {
                            if !vm.hasCompletedInitialScan {
                                ProgressView()
                                    .controlSize(.regular)
                                    .tint(.orange)
                                    .frame(width: 28, height: 28)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Looking for your computers...")
                                        .font(.headline)
                                    Text("Connecting to your private relay server.")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } else {
                                Image(systemName: "desktopcomputer")
                                    .font(.system(size: 24))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 28, height: 28)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Waiting for Lab Computers...")
                                        .font(.headline)
                                    Text("Run helios-host.exe on your Windows PCs — they will appear here automatically, ready to connect.")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                        }
                        .padding(16)
                        .heliosGlassCard(cornerRadius: 16)
                    } else if vm.computers.count > 4 {
                        ScrollView(.vertical, showsIndicators: false) {
                            computerListStack
                        }
                        .frame(maxHeight: 310)
                    } else {
                        computerListStack
                    }

                    if let error = vm.connectionError, !vm.isConnecting {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.primary.opacity(0.9))
                                .lineLimit(2)
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }

                // Quality Preset + Collapsible Relay Server Settings
                HStack(spacing: 12) {
                    HStack(spacing: 10) {
                        Text("Starting Mode")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .fixedSize()

                        Picker("", selection: $vm.selectedMode) {
                            ForEach(HeliosQualityMode.allCases) { mode in
                                Text(mode.shortLabel).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 260)
                    }

                    Spacer()

                    Button {
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                            vm.showServerSettings.toggle()
                        }
                    } label: {
                        Label(
                            vm.showServerSettings ? "Hide Server" : "Relay Server",
                            systemImage: "server.rack"
                        )
                    }
                    .buttonStyle(HeliosGlassButtonStyle())
                }

                if vm.showServerSettings {
                    HStack(spacing: 10) {
                        Text("Relay WSS:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("wss://137-184-27-200.sslip.io/ws", text: $vm.relayURL)
                            .textFieldStyle(.plain)
                            .font(.caption.monospaced())
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .heliosGlassCard(cornerRadius: 10)
                            .onSubmit { vm.applyRelayURL() }
                        Button("Apply") {
                            vm.applyRelayURL()
                        }
                        .buttonStyle(HeliosGlassButtonStyle())
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(28)
            .frame(maxWidth: 660)
            .heliosGlassCard(cornerRadius: 26)
            .padding(32)
        }
    }

    private var computerListStack: some View {
        VStack(spacing: 10) {
            ForEach(vm.computers) { computer in
                LabComputerRow(
                    computer: computer,
                    isConnectingThis: vm.isConnecting && vm.activeHostID == computer.device_id,
                    isBusyOther: vm.isConnecting && vm.activeHostID != computer.device_id,
                    onConnect: { vm.connect(to: computer) },
                    onCancel: { vm.disconnect() },
                    onForget: { vm.forgetComputer(computer) }
                )
            }
        }
    }
}

// MARK: - Floating Liquid Glass HUD Overlay (Connected Mode)

private struct HeliosFloatingHudBar: View {
    @ObservedObject var vm: HeliosSessionViewModel

    var body: some View {
        VStack(spacing: 6) {
            if vm.hudCollapsed {
                Button {
                    withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
                        vm.hudCollapsed = false
                    }
                } label: {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(vm.isUsingRelay ? Color.orange : Color.green)
                            .frame(width: 7, height: 7)
                        if !vm.activeHostName.isEmpty {
                            Text(vm.activeHostName)
                                .font(.system(size: 11, weight: .semibold))
                        }
                        Text(String(format: "%.0fms · %dk", vm.rttMs, vm.bitrateKbps))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .bold))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .heliosGlassPill(interactive: true)
                }
                .buttonStyle(.plain)
            } else {
                HStack(spacing: 10) {
                    // Live Connection Telemetry Badge
                    HStack(spacing: 6) {
                        Circle()
                            .fill(vm.isUsingRelay ? Color.orange : Color.green)
                            .frame(width: 8, height: 8)
                        if !vm.activeHostName.isEmpty {
                            Text(vm.activeHostName)
                                .font(.system(size: 11.5, weight: .semibold))
                            Text("·")
                                .foregroundStyle(.secondary)
                        }
                        Text(vm.connectionPath)
                            .font(.system(size: 11.5, weight: .medium))
                        Text("·")
                            .foregroundStyle(.secondary)
                        Text(String(format: "%.0fms", vm.rttMs))
                        Text(String(format: "%d kbps", vm.bitrateKbps))
                        Text(String(format: "%.0f fps", vm.fps))
                    }
                    .font(.system(size: 11, design: .monospaced))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.08), in: Capsule())

                    Divider()
                        .frame(height: 18)

                    // Instant Low-Bandwidth Mode Switcher
                    Picker("", selection: $vm.selectedMode) {
                        ForEach(HeliosQualityMode.allCases) { mode in
                            Text(mode.shortLabel).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 245)
                    .help("Switch quality preset (choose Text for razor-sharp <150 kbps Survival Mode)")

                    Divider()
                        .frame(height: 18)

                    // Quick Action Glass Icons
                    HeliosHudIconButton(
                        systemImage: "display.2",
                        helpText: "Switch Windows Monitor (Current: #\(vm.activeMonitor))"
                    ) { vm.cycleMonitor() }

                    HeliosHudIconButton(
                        systemImage: "arrow.up.doc",
                        helpText: "Push Mac Clipboard to Windows"
                    ) { vm.syncClipboardToWindows() }

                    HeliosHudIconButton(
                        systemImage: "arrow.down.doc",
                        helpText: "Pull Windows Clipboard to Mac"
                    ) { vm.pullClipboardFromWindows() }

                    HeliosHudIconButton(
                        systemImage: "command",
                        helpText: "Map Command → Ctrl (\(vm.mapCommandToCtrl ? "On" : "Off"))",
                        active: vm.mapCommandToCtrl,
                        tint: .orange
                    ) { vm.mapCommandToCtrl.toggle() }

                    HeliosHudIconButton(
                        systemImage: "lock.shield",
                        helpText: "Send Ctrl+Alt+Del (Unlock Windows)"
                    ) { vm.bridge.sendCtrlAltDel() }

                    HeliosHudIconButton(
                        systemImage: "chevron.up",
                        helpText: "Minimize HUD Bar"
                    ) {
                        withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
                            vm.hudCollapsed = true
                        }
                    }

                    Button {
                        vm.disconnect()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 26, height: 26)
                            .background(Color.red.opacity(0.82), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Disconnect")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .heliosGlassPill(interactive: true)
            }
        }
        .padding(.top, 10)
    }
}

private extension Color {
    static let amberGlow = Color(red: 1.0, green: 0.68, blue: 0.25)
}

// MARK: - App Entrypoint & macOS Menu Commands

@main
struct HeliosMacOSApp: App {
    @StateObject private var vm = HeliosSessionViewModel()

    var body: some Scene {
        WindowGroup("Helios") {
            ZStack(alignment: .top) {
                if vm.isConnected {
                    MetalViewportRepresentable(
                        renderer: vm.renderer,
                        remoteCursor: vm.remoteCursor,
                        mapCommandToCtrl: vm.mapCommandToCtrl,
                        onMouseMoveAbs: { x, y in vm.bridge.sendMouseAbs(x: x, y: y) },
                        onMouseButton: { btn, pressed in vm.bridge.sendMouseButton(button: btn, pressed: pressed) },
                        onMouseWheel: { dx, dy in vm.bridge.sendMouseWheel(dx: dx, dy: dy) },
                        onKey: { vk, pressed in vm.bridge.sendKey(vk: vk, pressed: pressed) }
                    )
                    .ignoresSafeArea()

                    HeliosFloatingHudBar(vm: vm)
                        .transition(.move(edge: .top).combined(with: .opacity))
                } else {
                    HeliosLobbyView(vm: vm)
                }
            }
            .frame(minWidth: 960, minHeight: 620)
            .preferredColorScheme(.dark)
            .animation(.easeInOut(duration: 0.22), value: vm.isConnected)
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandMenu("Session") {
                Button(vm.isConnected || vm.isConnecting ? "Disconnect" : "Connect") {
                    vm.connectOrDisconnect()
                }
                .keyboardShortcut("k", modifiers: [.command, .shift])

                Button("Refresh Computers") {
                    vm.refreshHosts(silent: false)
                }
                .keyboardShortcut("r", modifiers: .command)

                Divider()

                Button("Push Mac Clipboard to Windows") {
                    vm.syncClipboardToWindows()
                }
                .disabled(!vm.isConnected)

                Button("Pull Windows Clipboard to Mac") {
                    vm.pullClipboardFromWindows()
                }
                .disabled(!vm.isConnected)

                Button("Switch Windows Monitor") {
                    vm.cycleMonitor()
                }
                .disabled(!vm.isConnected)

                Button("Send Ctrl+Alt+Del") {
                    vm.bridge.sendCtrlAltDel()
                }
                .disabled(!vm.isConnected)

                Divider()

                ForEach(HeliosQualityMode.allCases) { mode in
                    Button(mode.fullLabel) {
                        vm.selectedMode = mode
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(mode.rawValue + 1)")), modifiers: .command)
                }
            }
        }
    }
}
