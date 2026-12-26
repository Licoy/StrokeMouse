import AppKit
import SwiftUI

struct PermissionsSettingsView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        Form {
            Section {
                HStack(alignment: .center) {
                    Image(systemName: appState.permissionManager.isAccessibilityTrusted ? "checkmark.seal.fill" : "xmark.seal")
                        .foregroundStyle(appState.permissionManager.isAccessibilityTrusted ? .green : .orange)
                        .font(.title2)
                        .symbolEffect(
                            .bounce,
                            value: appState.permissionManager.isAccessibilityTrusted
                        )
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L10n.string("permissions.accessibilityTitle"))
                            .font(.headline)
                        Text(L10n.string(appState.permissionManager.isAccessibilityTrusted
                                    ? "permissions.accessibilityGranted"
                                    : "permissions.accessibilityDenied"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !appState.permissionManager.isAccessibilityTrusted {
                        Button(L10n.string("permissions.authorizeWithGuide")) {
                            appState.permissionManager.authorizeAccessibility(
                                sourceFrameInScreen: clickSourceFrame()
                            )
                        }
                        .buttonStyle(.borderedProminent)

                        Button(L10n.string("permissions.grant")) {
                            appState.permissionManager.requestAccessibility()
                        }
                    } else {
                        Button(L10n.string("permissions.openSettings")) {
                            appState.permissionManager.authorizeAccessibility(
                                sourceFrameInScreen: clickSourceFrame()
                            )
                        }
                    }
                }
                if !appState.permissionManager.isAccessibilityTrusted {
                    HStack(alignment: .center) {
                        Text(L10n.string("permissions.resetAccessibilityHint"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button(L10n.string("permissions.resetAccessibility")) {
                            appState.permissionManager.resetAccessibility(
                                sourceFrameInScreen: clickSourceFrame()
                            )
                        }
                    }
                    if appState.permissionManager.didFailToResetAccessibility {
                        Text(L10n.string("permissions.resetAccessibilityFailed"))
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            } header: {
                Text(L10n.string("permissions.required"))
            } footer: {
                Text(L10n.string("permissions.accessibilityFooter"))
            }

            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.string("permissions.automationTitle"))
                        .font(.headline)
                    Text(L10n.string("permissions.automationBody"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button(L10n.string("permissions.openAutomation")) {
                        appState.permissionManager.openAutomationSettings()
                    }
                }
            } header: {
                Text(L10n.string("permissions.optional"))
            }

            Section(L10n.string("permissions.engineStatus")) {
                LabeledContent(L10n.string("permissions.enabled")) {
                    Text(appState.gestureRuntime.isEnabled
                         ? L10n.string("common.yes")
                         : L10n.string("common.no"))
                }
                LabeledContent(L10n.string("permissions.status")) {
                    Text(L10n.string(appState.gestureRuntime.statusMessageKey))
                }
                channelRow(
                    L10n.string("permissions.channel.mouse"),
                    status: appState.gestureRuntime.channelStatus.inputs.mouse
                )
                channelRow(
                    L10n.string("permissions.channel.modifier"),
                    status: appState.gestureRuntime.channelStatus.inputs.modifier
                )
                channelRow(
                    L10n.string("permissions.channel.multitouch"),
                    status: appState.gestureRuntime.channelStatus.inputs.multitouch
                )
                channelRow(
                    L10n.string("permissions.channel.trackpadClick"),
                    status: appState.gestureRuntime.channelStatus.inputs.trackpadClick
                )
                LabeledContent(L10n.string("permissions.channel.scroll")) {
                    Text(L10n.string(appState.scrollEngine.status.messageKey))
                        .foregroundStyle(scrollStatusColor)
                }
                Toggle(
                    L10n.string("trackpad.directEnabled"),
                    isOn: Binding(
                        get: {
                            UserDefaults.standard.bool(
                                forKey: PreferenceKey.directTrackpadEnabled
                            )
                        },
                        set: { setDirectTrackpadEnabled($0) }
                    )
                )
                Text(L10n.string("trackpad.experimentalWarning"))
                    .font(.caption)
                    .foregroundStyle(.orange)
                Button(L10n.string("permissions.restartEngine")) {
                    appState.retryGestureInputs()
                }
            }

            if let failure = appState.configStore.lastFailure {
                Section(L10n.string("permissions.configRecovery")) {
                    Text(failure.localizedDescription)
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Button(L10n.string("permissions.revealConfig")) {
                        NSWorkspace.shared.activateFileViewerSelecting([
                            appState.configStore.configURL
                        ])
                    }
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear {
            appState.permissionManager.refresh()
        }
    }

    private var scrollStatusColor: Color {
        switch appState.scrollEngine.status {
        case .listening: return .green
        case .failed: return .orange
        case .paused, .notNeeded: return .secondary
        }
    }

    private func clickSourceFrame() -> CGRect {
        let mouse = NSEvent.mouseLocation
        return CGRect(x: mouse.x - 16, y: mouse.y - 16, width: 32, height: 32)
    }

    private func channelRow(
        _ title: String,
        status: GestureInputChannelStatus
    ) -> some View {
        LabeledContent(title) {
            Label(
                channelStatusText(status),
                systemImage: channelStatusSymbol(status)
            )
            .foregroundStyle(channelStatusColor(status))
        }
    }

    private func setDirectTrackpadEnabled(_ enabled: Bool) {
        if enabled,
           !UserDefaults.standard.bool(
               forKey: PreferenceKey.acceptedExperimentalTrackpadRisk
           ),
           appState.configStore.gestures.contains(where: {
               guard $0.isEnabled, $0.input.isTouchSurfaceGesture else {
                   return false
               }
               return true
           })
        {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L10n.string("trackpad.consent.title")
            alert.informativeText = L10n.string("trackpad.consent.message")
            alert.addButton(
                withTitle: L10n.string("trackpad.consent.accept")
            )
            alert.addButton(withTitle: L10n.string("common.cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            UserDefaults.standard.set(
                true,
                forKey: PreferenceKey.acceptedExperimentalTrackpadRisk
            )
        }
        appState.setDirectTrackpadEnabled(enabled)
    }

    private func channelStatusText(
        _ status: GestureInputChannelStatus
    ) -> String {
        switch status {
        case .notRequested:
            return L10n.string("permissions.channel.notRequested")
        case .stopped:
            return L10n.string("permissions.channel.stopped")
        case .listening:
            return L10n.string("permissions.channel.listening")
        case .waitingForDevices:
            return L10n.string("permissions.failure.multitouchWaiting")
        case .degraded(let failure), .failed(let failure):
            return L10n.string(failure.displayKey)
        }
    }

    private func channelStatusSymbol(
        _ status: GestureInputChannelStatus
    ) -> String {
        switch status {
        case .listening: return "checkmark.circle.fill"
        case .degraded, .failed: return "exclamationmark.triangle.fill"
        case .notRequested, .stopped, .waitingForDevices: return "pause.circle"
        }
    }

    private func channelStatusColor(
        _ status: GestureInputChannelStatus
    ) -> Color {
        switch status {
        case .listening: return .green
        case .degraded, .failed: return .orange
        case .notRequested, .stopped, .waitingForDevices: return .secondary
        }
    }
}

private extension GestureInputFailure {
    var displayKey: String {
        switch self {
        case .accessibilityRequired:
            return "permissions.failure.accessibility"
        case .mouseEventTapCreationFailed:
            return "permissions.failure.mouseTap"
        case .modifierEventTapCreationFailed:
            return "permissions.failure.modifierTap"
        case .multitouchFrameworkUnavailable:
            return "permissions.failure.multitouchFramework"
        case .multitouchSymbolMissing:
            return "permissions.failure.multitouchSymbol"
        case .magicMouseSender:
            return "permissions.failure.magicMouseSender"
        case .multitouchPartial:
            return "permissions.failure.multitouchPartial"
        case .multitouchDeviceUnavailable:
            return "permissions.failure.multitouchDevice"
        case .multitouchInvalidDimensions:
            return "permissions.failure.multitouchDimensions"
        case .multitouchInvalidFrame:
            return "permissions.failure.multitouchFrame"
        case .multitouchStartFailed:
            return "permissions.failure.multitouchStart"
        case .trackpadClickTapCreationFailed:
            return "permissions.failure.trackpadClickTap"
        }
    }
}
