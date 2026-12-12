import SwiftUI
import UIKit

/// Sharp 0px Omarchy overlay card for On-Device Linux (MIT TinyEMU riscv64 + Arch Linux RISC-V + OpenAI Codex).
struct LocalLinuxSheet: View {
    @ObservedObject var wm: WindowManager
    @ObservedObject private var linux: OnDeviceLinuxController

    @State private var statusBanner: String?
    @State private var diskRevision = 0

    init(wm: WindowManager) {
        self.wm = wm
        self._linux = ObservedObject(wrappedValue: wm.onDeviceLinux)
    }

    private var theme: Theme { wm.theme }

    private var imageManager: OnDeviceLinuxImageManager {
        OnDeviceLinuxImageManager(documents: wm.documents)
    }

    private var isBundleInstalled: Bool {
        _ = diskRevision
        return imageManager.hasInstalledOrStagedBundle()
    }

    private var installedDiskSummary: String {
        _ = diskRevision
        let bytes = imageManager.installedDiskBytes()
        if bytes <= 0 { return "0 MiB" }
        return String(format: "%.1f MiB", Double(bytes) / (1024 * 1024))
    }

    private var installedBundleVersionLabel: String? {
        _ = diskRevision
        guard isBundleInstalled else { return nil }
        if let raw = imageManager.installedManifestVersion()?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return raw.hasPrefix("v") ? raw : "v\(raw)"
        }
        return "v0.1"
    }

    private var hasBundleUpdate: Bool {
        _ = diskRevision
        guard isBundleInstalled else { return false }
        return OnDeviceLinux.isUpdateAvailable(installedVersion: imageManager.installedManifestVersion())
    }

    private var isVMRunningOrStarting: Bool {
        switch linux.state {
        case .running, .starting: return true
        default: return false
        }
    }

    private var activeMuxBadgeLabel: String? {
        guard case .running = linux.state, linux.activeMuxKind != .unknown else { return nil }
        return linux.activeMuxKind.rawValue
    }

    private var vmStatusLabel: String {
        switch linux.state {
        case .running: return "RUNNING"
        case .starting: return "STARTING"
        case .paused: return "PAUSED"
        case .failed: return "ERROR"
        case .stopped: return isBundleInstalled ? "STOPPED" : "NOT INSTALLED"
        }
    }

    private var vmStatusColor: Color {
        switch linux.state {
        case .running: return Color(theme.ok)
        case .starting, .paused: return Color(theme.warn)
        case .failed: return Color(theme.err)
        case .stopped: return isBundleInstalled ? Color(theme.accent) : Color(theme.fgMuted)
        }
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.50)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { dismissSheet() }
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 14) {
                header
                onDeviceBody
                if let statusBanner {
                    Text(statusBanner)
                        .font(StockAppearance.font(size: 11, weight: .medium))
                        .foregroundStyle(Color(theme.accent))
                }
                footerButtons
            }
            .padding(20)
            .frame(maxWidth: 640, alignment: .leading)
            .background(Color(theme.bg))
            .overlay {
                Rectangle().strokeBorder(Color(theme.borderActive), lineWidth: ShellGeometry.borderWidth)
            }
            .padding(.horizontal, 24)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("local-linux-sheet")
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    NerdIcon(BarGlyph.g(0xF0EC0), size: 13)
                        .foregroundStyle(Color(theme.accent))
                    Text("ON-DEVICE LINUX · ARCH LINUX + CODEX")
                        .font(StockAppearance.font(size: 10, weight: .bold))
                        .foregroundStyle(Color(theme.accent))
                    Text(vmStatusLabel)
                        .font(StockAppearance.font(size: 10, weight: .bold))
                        .foregroundStyle(Color(theme.bg))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(vmStatusColor)
                        .accessibilityIdentifier("on-device-linux-status-badge")
                    if let bundleVersion = installedBundleVersionLabel {
                        Text(bundleVersion)
                            .font(StockAppearance.font(size: 10, weight: .bold))
                            .foregroundStyle(Color(theme.fg))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color(theme.surface))
                            .overlay(Rectangle().strokeBorder(Color(theme.borderInactive), lineWidth: 1))
                            .accessibilityIdentifier("on-device-linux-version-badge")
                    }
                    if let muxLabel = activeMuxBadgeLabel {
                        Text(muxLabel)
                            .font(StockAppearance.font(size: 10, weight: .bold))
                            .foregroundStyle(Color(linux.activeMuxKind == .nativeC ? theme.ok : theme.warn))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color(theme.surface))
                            .overlay(Rectangle().strokeBorder(Color(linux.activeMuxKind == .nativeC ? theme.ok : theme.warn), lineWidth: 1))
                            .accessibilityIdentifier("on-device-linux-mux-badge")
                    }
                }
                Text("Real Linux 6.12 + Arch Linux RISC-V + OpenAI Codex inside OPad (MIT TinyEMU riscv64)")
                    .font(StockAppearance.font(size: 12, weight: .regular))
                    .foregroundStyle(Color(theme.fgMuted))
            }
            Spacer()
            Button { dismissSheet() } label: {
                NerdIcon(BarGlyph.g(0xF0156), size: 13)
                    .foregroundStyle(Color(theme.fgMuted))
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close Local Linux sheet")
        }
    }

    // MARK: - On-Device Linux (MIT TinyEMU riscv64 + Arch Linux + Codex)

    private var onDeviceBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("564 KB engine · ~25–106 MiB RAM while open · 0% when closed")
                    .font(StockAppearance.font(size: 11, weight: .regular))
                    .foregroundStyle(Color(theme.fgMuted))
                Spacer(minLength: 0)
                if isBundleInstalled {
                    Text(installedDiskSummary)
                        .font(StockAppearance.font(size: 10, weight: .semibold))
                        .foregroundStyle(Color(theme.fgMuted))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(theme.surface))
            .overlay(Rectangle().strokeBorder(Color(theme.borderInactive), lineWidth: 1))

            if linux.isDownloading {
                downloadProgressCard
            } else if !isBundleInstalled {
                notInstalledCard
            } else {
                installedControlsCard
            }
        }
    }

    private var notInstalledCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Downloads bbl64.bin, Linux 6.12.121 kernel, and Arch Linux RISC-V + Codex rootfs (~380 MiB). Verified with SHA-256 and unpacked straight to iPad Documents/Linux/archlinux/.")
                .font(StockAppearance.font(size: 11, weight: .regular))
                .foregroundStyle(Color(theme.fg))
                .fixedSize(horizontal: false, vertical: true)

            if case .failed(let msg) = linux.downloadProgress.phase {
                Text(msg)
                    .font(StockAppearance.font(size: 11, weight: .medium))
                    .foregroundStyle(Color(theme.err))
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Button {
                    triggerDownloadAndBoot()
                } label: {
                    let isRetry: Bool = {
                        if case .failed = linux.downloadProgress.phase { return true }
                        return false
                    }()
                    Text(isRetry ? "Retry Download & Boot (~380 MiB)" : "Download & Boot Linux + Codex (~380 MiB)")
                        .font(StockAppearance.font(size: 12, weight: .bold))
                        .foregroundStyle(Color(theme.bg))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Color(theme.accent))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("on-device-linux-download-boot")
                Spacer()
            }
        }
        .padding(14)
        .background(Color(theme.surface))
        .overlay(Rectangle().strokeBorder(Color(theme.borderInactive), lineWidth: 1))
    }

    private var downloadProgressCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(linux.downloadProgress.summaryText)
                    .font(StockAppearance.font(size: 11, weight: .semibold))
                    .foregroundStyle(Color(theme.fg))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Text("\(Int((linux.downloadProgress.fraction * 100).rounded()))%")
                    .font(StockAppearance.font(size: 11, weight: .bold))
                    .foregroundStyle(Color(theme.accent))
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle().fill(Color(theme.bg))
                    Rectangle()
                        .fill(Color(theme.accent))
                        .frame(width: max(2, geo.size.width * linux.downloadProgress.fraction))
                }
                .overlay(Rectangle().strokeBorder(Color(theme.borderInactive), lineWidth: 1))
            }
            .frame(height: 10)

            HStack {
                Text("Streaming directly to disk · SHA-256 verified · zero RAM spike")
                    .font(StockAppearance.font(size: 10, weight: .regular))
                    .foregroundStyle(Color(theme.fgMuted))
                Spacer()
                Button {
                    linux.cancelDownload()
                } label: {
                    Text("Cancel")
                        .font(StockAppearance.font(size: 11, weight: .semibold))
                        .foregroundStyle(Color(theme.err))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color(theme.bg))
                        .overlay(Rectangle().strokeBorder(Color(theme.err), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("on-device-linux-cancel-download")
            }
        }
        .padding(14)
        .background(Color(theme.surface))
        .overlay(Rectangle().strokeBorder(Color(theme.borderActive), lineWidth: 1))
    }

    private var installedControlsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Button {
                    openOnDeviceLinuxAndDismiss()
                } label: {
                    Text("Open Linux + Codex")
                        .font(StockAppearance.font(size: 12, weight: .bold))
                        .foregroundStyle(Color(theme.bg))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Color(theme.accent))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("on-device-linux-open-terminal")

                if hasBundleUpdate {
                    Button {
                        if isVMRunningOrStarting { linux.stop() }
                        triggerDownloadAndBoot()
                    } label: {
                        Text("Update to v\(OnDeviceLinux.latestBundleVersion)")
                            .font(StockAppearance.font(size: 11, weight: .bold))
                            .foregroundStyle(Color(theme.accent))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 9)
                            .background(Color(theme.bg))
                            .overlay(Rectangle().strokeBorder(Color(theme.accent), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("on-device-linux-update-bundle")
                }

                if isVMRunningOrStarting {
                    Button {
                        linux.stop()
                        statusBanner = "Stopped on-device Linux VM."
                    } label: {
                        Text("Stop VM")
                            .font(StockAppearance.font(size: 11, weight: .semibold))
                            .foregroundStyle(Color(theme.fg))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 9)
                            .background(Color(theme.bg))
                            .overlay(Rectangle().strokeBorder(Color(theme.borderInactive), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }

                Spacer()
            }

            HStack(spacing: 12) {
                Text("VM RAM")
                    .font(StockAppearance.font(size: 11, weight: .semibold))
                    .foregroundStyle(Color(theme.fg))
                SharpChoice(
                    title: "VM RAM",
                    theme: theme,
                    options: OnDeviceLinux.ramChoices,
                    selection: Binding(
                        get: { linux.ramMiB },
                        set: { linux.setRAMMiB($0) }
                    )
                )
                .frame(maxWidth: 220)
                Spacer()
            }

            Toggle("Open new terminals in On-Device Linux", isOn: Binding(
                get: { OnDeviceLinux.defaultTerminalLocalLinux(config: wm.config) },
                set: { enabled in
                    linux.setDefaultTerminalLocalLinux(enabled)
                    var prefs = wm.config.terminal ?? TerminalPreferences()
                    prefs.defaultTerminalLocalLinux = enabled
                    wm.config.terminal = prefs
                    try? wm.saveConfig()
                }
            ))
            .font(StockAppearance.font(size: 12, weight: .medium))
            .foregroundStyle(Color(theme.fg))
            .tint(Color(theme.accent))
            .accessibilityIdentifier("on-device-linux-default-terminal")

            VStack(alignment: .leading, spacing: 4) {
                Toggle("Keep Local Linux Alive in Background", isOn: Binding(
                    get: { linux.keepAliveInBackground },
                    set: { linux.setKeepAliveInBackground($0) }
                ))
                .font(StockAppearance.font(size: 12, weight: .medium))
                .foregroundStyle(Color(theme.fg))
                .tint(Color(theme.accent))
                .accessibilityIdentifier("on-device-linux-keep-alive")

                Text("Uses mixed silent audio keepalive so Codex can finish tasks while OPad is closed or locked (uses extra battery).")
                    .font(StockAppearance.font(size: 10, weight: .regular))
                    .foregroundStyle(Color(theme.fgMuted))
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Button {
                    do {
                        let needsRedownload = try linux.resetDisk(documents: wm.documents)
                        diskRevision += 1
                        statusBanner = needsRedownload
                            ? "VM disk removed. Tap Download & Boot to install a fresh rootfs."
                            : "VM disk reset to clean Arch Linux + Codex image."
                    } catch {
                        statusBanner = "Reset failed: \(error.localizedDescription)"
                    }
                } label: {
                    Text("Reset Disk")
                        .font(StockAppearance.font(size: 11, weight: .semibold))
                        .foregroundStyle(Color(theme.fg))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color(theme.bg))
                        .overlay(Rectangle().strokeBorder(Color(theme.borderInactive), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("on-device-linux-reset-disk")

                Button {
                    do {
                        try linux.deleteImage(documents: wm.documents)
                        diskRevision += 1
                        statusBanner = "Deleted on-device Linux image."
                    } catch {
                        statusBanner = "Delete failed: \(error.localizedDescription)"
                    }
                } label: {
                    Text("Delete Image")
                        .font(StockAppearance.font(size: 11, weight: .semibold))
                        .foregroundStyle(Color(theme.err))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color(theme.bg))
                        .overlay(Rectangle().strokeBorder(Color(theme.err), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("on-device-linux-delete-image")

                Spacer()
            }
        }
        .padding(14)
        .background(Color(theme.surface))
        .overlay(Rectangle().strokeBorder(Color(theme.borderInactive), lineWidth: 1))
    }

    // MARK: - Footer

    private var footerButtons: some View {
        HStack(spacing: 10) {
            Spacer()
            Button {
                dismissSheet()
            } label: {
                Text("Done")
                    .font(StockAppearance.font(size: 11, weight: .semibold))
                    .foregroundStyle(Color(theme.fg))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Color(theme.surface))
                    .overlay(Rectangle().strokeBorder(Color(theme.borderInactive), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("local-linux-done")
        }
    }

    // MARK: - Actions

    private func triggerDownloadAndBoot() {
        statusBanner = nil
        linux.startDownload(documents: wm.documents) { _ in
            diskRevision += 1
            openOnDeviceLinuxAndDismiss()
        }
    }

    private func openOnDeviceLinuxAndDismiss() {
        wm.dismiss()
        wm.open(.terminal, OnDeviceLinux.defaultAddress)
    }

    private func dismissSheet() {
        wm.dismiss()
        NotificationCenter.default.post(name: OnDeviceLinux.stateChangedNotification, object: nil)
    }
}

/// Crisp sharp-0px inline prompt rendered right inside a `local-linux://` terminal tile
/// when the Arch Linux + Codex bundle is not downloaded yet.
struct OnDeviceLinuxInlinePrompt: View {
    @ObservedObject var wm: WindowManager
    @ObservedObject var linux: OnDeviceLinuxController
    let profile: String
    let onInstalled: () -> Void

    private var theme: Theme { wm.theme }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                NerdIcon(BarGlyph.g(0xF0EC0), size: 13)
                    .foregroundStyle(Color(theme.accent))
                Text("ON-DEVICE LINUX · ARCH LINUX + CODEX")
                    .font(StockAppearance.font(size: 11, weight: .bold))
                    .foregroundStyle(Color(theme.accent))
            }

            Text("Linux 6.12 + Arch Linux RISC-V + OpenAI Codex isn't downloaded yet (~380 MiB, SHA-256 verified, 0% battery when closed).")
                .font(StockAppearance.font(size: 12, weight: .regular))
                .foregroundStyle(Color(theme.fg))
                .fixedSize(horizontal: false, vertical: true)

            if linux.isDownloading {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(linux.downloadProgress.summaryText)
                            .font(StockAppearance.font(size: 11, weight: .semibold))
                            .foregroundStyle(Color(theme.fg))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Text("\(Int((linux.downloadProgress.fraction * 100).rounded()))%")
                            .font(StockAppearance.font(size: 11, weight: .bold))
                            .foregroundStyle(Color(theme.accent))
                    }
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(Color(theme.bg))
                            Rectangle()
                                .fill(Color(theme.accent))
                                .frame(width: max(2, geo.size.width * linux.downloadProgress.fraction))
                        }
                        .overlay(Rectangle().strokeBorder(Color(theme.borderInactive), lineWidth: 1))
                    }
                    .frame(height: 10)
                    Button {
                        linux.cancelDownload()
                    } label: {
                        Text("Cancel")
                            .font(StockAppearance.font(size: 11, weight: .semibold))
                            .foregroundStyle(Color(theme.err))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color(theme.bg))
                            .overlay(Rectangle().strokeBorder(Color(theme.err), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            } else {
                if case .failed(let msg) = linux.downloadProgress.phase {
                    Text(msg)
                        .font(StockAppearance.font(size: 11, weight: .medium))
                        .foregroundStyle(Color(theme.err))
                }
                HStack(spacing: 10) {
                    Button {
                        linux.startDownload(profile: profile, documents: wm.documents) { _ in
                            onInstalled()
                        }
                    } label: {
                        Text("Download & Boot Linux + Codex (~380 MiB)")
                            .font(StockAppearance.font(size: 12, weight: .bold))
                            .foregroundStyle(Color(theme.bg))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(Color(theme.accent))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("inline-linux-download-boot")

                    Button {
                        wm.panel = LocalLinuxCompanion.panelName
                    } label: {
                        Text("Options…")
                            .font(StockAppearance.font(size: 11, weight: .semibold))
                            .foregroundStyle(Color(theme.fg))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 9)
                            .background(Color(theme.bg))
                            .overlay(Rectangle().strokeBorder(Color(theme.borderInactive), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: 500, alignment: .leading)
        .background(Color(theme.surface))
        .overlay(Rectangle().strokeBorder(Color(theme.borderActive), lineWidth: ShellGeometry.borderWidth))
        .padding(24)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inline-linux-prompt")
    }
}
