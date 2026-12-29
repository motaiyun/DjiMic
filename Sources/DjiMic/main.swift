import AppKit
import DjiMicCore
import Foundation
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private let quickMenu = NSMenu()
    private let controller = AppController()
    private var viewModel: DjiMicViewModel!

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        if let appIcon = AppIconLoader.load() {
            NSApp.applicationIconImage = appIcon
        }

        viewModel = DjiMicViewModel(controller: controller)
        let hostingController = NSHostingController(rootView: DjiMicPopoverView(vm: viewModel))
        hostingController.sizingOptions = [.preferredContentSize]

        popover.contentViewController = hostingController
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        quickMenu.delegate = self

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(handleStatusButtonClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        updateStatusIcon()

        controller.onUIUpdate = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.updateStatusIcon()
                if self.popover.isShown {
                    self.viewModel.syncFromController()
                }
            }
        }

        controller.onLiveMeterTick = { [weak self] db in
            Task { @MainActor [weak self] in
                guard let self, self.popover.isShown else { return }
                self.viewModel.updateMeter(db: db)
            }
        }

        controller.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.setPopoverOpen(false)
        controller.shutdown()
    }

    private func updateStatusIcon() {
        guard let button = statusItem.button else { return }
        let symbolName: String
        let tint: NSColor?

        if controller.isPaused {
            symbolName = "pause.circle"
            tint = nil
        } else if controller.isSpeakingActive {
            symbolName = "waveform.circle.fill"
            tint = .systemOrange
        } else {
            switch controller.bluetooth.state {
            case .live:
                symbolName = "mic.fill"
                tint = nil
            case .connecting, .retrying:
                symbolName = "mic.badge.ellipsis"
                tint = nil
            case .stopped, .waitingForDevice, .needsBluetoothPermission:
                symbolName = "mic.slash"
                tint = nil
            }
        }

        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "DjiMic") {
            img.isTemplate = (tint == nil)
            button.image = img
            button.contentTintColor = tint
        } else {
            button.title = controller.isSpeakingActive ? "🎙●" : "🎙"
        }
    }

    @objc private func handleStatusButtonClick(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let isRightClick = (event?.type == .rightMouseUp) || (event?.modifierFlags.contains(.control) == true)
        if isRightClick {
            if popover.isShown {
                popover.performClose(sender)
            }
            showQuickContextMenu(from: sender)
            return
        }

        if popover.isShown {
            popover.performClose(sender)
        } else {
            viewModel.syncFromController()
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func showQuickContextMenu(from button: NSStatusBarButton) {
        quickMenu.removeAllItems()

        let pauseItem = NSMenuItem(
            title: controller.isPaused ? "▶ 恢复监听" : "⏸ 暂停监听",
            action: #selector(quickTogglePause),
            keyEquivalent: ""
        )
        pauseItem.target = self
        quickMenu.addItem(pauseItem)

        let reconnItem = NSMenuItem(title: "↻ 重新连接 DJI Mic", action: #selector(quickReconnect), keyEquivalent: "")
        reconnItem.target = self
        quickMenu.addItem(reconnItem)

        let logItem = NSMenuItem(title: "查看运行日志", action: #selector(quickOpenLogs), keyEquivalent: "")
        logItem.target = self
        quickMenu.addItem(logItem)

        quickMenu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 DjiMic", action: #selector(quickQuit), keyEquivalent: "q")
        quitItem.target = self
        quickMenu.addItem(quitItem)

        statusItem.menu = quickMenu
        button.performClick(nil)
    }

    // MARK: - NSPopoverDelegate

    func popoverWillShow(_ notification: Notification) {
        viewModel.syncFromController()
        controller.setPopoverOpen(true)
    }

    func popoverDidClose(_ notification: Notification) {
        controller.setPopoverOpen(false)
    }

    // MARK: - NSMenuDelegate

    func menuDidClose(_ menu: NSMenu) {
        if menu === quickMenu {
            statusItem.menu = nil
        }
    }

    // MARK: - Right-Click Menu Actions

    @objc private func quickTogglePause() {
        controller.togglePause()
    }

    @objc private func quickReconnect() {
        controller.bluetooth.reconnectNow()
    }

    @objc private func quickOpenLogs() {
        NSWorkspace.shared.activateFileViewerSelecting([Log.logFileURL])
    }

    @objc private func quickQuit() {
        NSApp.terminate(nil)
    }
}

// Hidden headless preview mode (`--render-preview <pngPath>`) used strictly to capture
// a pixel-accurate PNG snapshot of the SwiftUI Popover without touching Bluetooth or CoreAudio.
if let flagIdx = CommandLine.arguments.firstIndex(of: "--render-preview"),
   flagIdx + 1 < CommandLine.arguments.count {
    let outPath = CommandLine.arguments[flagIdx + 1]
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    if let appIcon = AppIconLoader.load() {
        app.applicationIconImage = appIcon
    }
    let ok = MainActor.assumeIsolated {
        PopoverPreviewRenderer.renderToPNG(path: outPath)
    }
    exit(ok ? 0 : 1)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
