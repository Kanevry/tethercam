// MenuBarView.swift
// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Bernhard Goetzendorfer

import SwiftUI
import TetherCamCore

struct MenuBarView: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            statusCard

            if state.showsCounters {
                Label("received \(state.status.received)  pushed \(state.status.pushed)  "
                      + "dropped \(state.status.dropped)  queue \(state.status.sinkQueueCapacity)",
                      systemImage: "arrow.right.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let debugTCP = state.debugTCP {
                Label("Debug TCP \(debugTCP)", systemImage: "network")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if state.extensionState != .enabled {
                extensionBanner
            }

            connectionSection

            if let update = state.updateAvailable {
                Button {
                    NSWorkspace.shared.open(update.url)
                } label: {
                    Label("Update available: \(Self.displayVersion(update.version))",
                          systemImage: "arrow.down.circle.fill")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            Divider()

            HStack {
                Button {
                    state.showSettings()
                } label: {
                    Label("Settings…", systemImage: "gearshape")
                }
                .keyboardShortcut(",")
                .buttonStyle(.borderless)

                Spacer()

                Button("Quit") { NSApplication.shared.terminate(nil) }
                    .keyboardShortcut("q")
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 320)
        .onAppear { state.refreshDevicePresence() }
    }

    // MARK: - Sections

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 9, height: 9)
                Text(linkTitle)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                if let transport = state.status.transport {
                    Label(transport.label, systemImage: transport == .wifi ? "wifi" : "cable.connector")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(.quaternary))
                }
            }

            Text(statusSubtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(.quinary))
    }

    @ViewBuilder
    private var extensionBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(state.extensionState.label, systemImage: extensionSymbol)
                .font(.caption.weight(.medium))
            if case .activatedNoDevice(let restartAttempted) = state.extensionState {
                Text(restartAttempted ? OnboardingStrings.noDeviceAfterRestartBody
                                      : OnboardingStrings.noDeviceBody)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(OnboardingStrings.restartExtensionButton) { state.restartExtension() }
                    .controlSize(.small)
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.14)))
    }

    private var connectionSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Connection", selection: Binding(
                get: { state.connectionMode },
                set: { state.setConnectionMode($0) }
            )) {
                Text("Auto").tag(AppState.ConnectionMode.auto)
                Text("USB").tag(AppState.ConnectionMode.usb)
                Text("Wi-Fi").tag(AppState.ConnectionMode.wifi)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if state.connectionMode != .usb {
                HStack(spacing: 6) {
                    Image(systemName: "wifi")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Menu {
                        if state.discoveredWifiDevices.isEmpty {
                            Text("No iPhone found on Wi-Fi")
                        } else {
                            Button {
                                state.selectWifiDevice(nil)
                            } label: {
                                if state.selectedWifiDevice == nil {
                                    Label("Any Wi-Fi iPhone (automatic)", systemImage: "checkmark")
                                } else {
                                    Text("Any Wi-Fi iPhone (automatic)")
                                }
                            }
                            ForEach(state.discoveredWifiDevices) { dev in
                                Button {
                                    state.selectWifiDevice(dev.name)
                                } label: {
                                    let label = "\(dev.name) (\(dev.host))"
                                    if state.selectedWifiDevice == dev.name {
                                        Label(label, systemImage: "checkmark")
                                    } else {
                                        Text(label)
                                    }
                                }
                            }
                        }
                        Divider()
                        Button(state.manualWifiHost.isEmpty
                               ? "Connect by IP address…"
                               : "Manual IP: \(state.manualWifiHost)…") {
                            promptManualWifiHost()
                        }
                        if !state.manualWifiHost.isEmpty {
                            Button("Clear manual IP") {
                                state.setManualWifiHost("")
                            }
                        }
                    } label: {
                        HStack {
                            Text(wifiTargetLabel)
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer()
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .menuStyle(.borderlessButton)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 7).fill(.quinary))
            }
        }
    }

    // MARK: - Helpers

    /// Release tags carry a leading "v" ("v0.4.0"); the menu shows the plain
    /// number so it reads like the version row right below it.
    static func displayVersion(_ tag: String) -> String {
        (tag.hasPrefix("v") || tag.hasPrefix("V")) ? String(tag.dropFirst()) : tag
    }

    private func promptManualWifiHost() {
        let alert = NSAlert()
        alert.messageText = "Connect to iPhone over Wi-Fi"
        alert.informativeText = "Enter the iPhone's IP address (shown in TetherCam Settings > Diagnostics on the iPhone). Port 7878 is used unless you append :PORT."
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        input.placeholderString = "e.g. 192.168.1.42"
        input.stringValue = state.manualWifiHost
        alert.accessoryView = input
        NSApplication.shared.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = input
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        state.setManualWifiHost(input.stringValue)
    }

    private var statusDotColor: Color {
        switch state.status.link {
        case .streaming: return .green
        case .starting, .waiting: return .orange
        case .incompatible, .busy: return .red
        case .noDevice: return .secondary
        }
    }

    private var linkTitle: String {
        switch state.status.link {
        case .noDevice:
            switch state.connectionMode {
            case .auto: return "No iPhone connected"
            case .usb: return "No iPhone on USB"
            case .wifi: return "No iPhone on Wi-Fi"
            }
        case .waiting: return "Waiting for TetherCam on iPhone"
        case .starting: return "Connecting to iPhone…"
        case .streaming: return "Streaming from iPhone"
        case .incompatible: return "iPhone app incompatible"
        case .busy: return "iPhone busy with another receiver"
        }
    }

    private var statusSubtitle: String {
        if state.status.link == .streaming {
            let fps = String(format: "%.1f", state.status.fps)
            var parts = ["\(state.status.resolution)", "\(fps) fps"]
            if state.status.noConsumer {
                parts.append("Ready — pick \"TetherCam\" in an app")
            } else if state.status.camera == .ready, state.status.pushed > 0 {
                parts.append("Sending frames")
            }
            return parts.joined(separator: " · ")
        }
        switch state.status.camera {
        case .ready: return "Virtual camera ready"
        case .extensionMissing: return "Camera extension not active"
        case .waitingForUser: return "Waiting for extension approval"
        case .error(let message): return "Camera: \(message)"
        }
    }

    private var wifiTargetLabel: String {
        if !state.manualWifiHost.isEmpty {
            return "IP: \(state.manualWifiHost)"
        }
        if let selected = state.selectedWifiDevice {
            if let match = state.discoveredWifiDevices.first(where: { $0.name == selected }) {
                return "\(match.name) (\(match.host))"
            }
            return selected
        }
        if let first = state.discoveredWifiDevices.first {
            return "Auto: \(first.name) (\(first.host))"
        }
        return "Searching Wi-Fi… or enter IP"
    }

    private var extensionSymbol: String {
        switch state.extensionState {
        case .enabled: return "checkmark.circle"
        case .waitingForUser, .requested, .verifyingDevice: return "hourglass"
        case .notInstalled: return "circle"
        case .activatedNoDevice, .error: return "exclamationmark.triangle"
        }
    }
}
