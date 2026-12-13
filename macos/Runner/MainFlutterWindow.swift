import Cocoa
import FlutterMacOS
import ServiceManagement

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    LaunchAtLoginChannel.register(
      messenger: flutterViewController.engine.binaryMessenger)
    WindowActivationChannel.register(
      messenger: flutterViewController.engine.binaryMessenger, window: self)
    TrayMenuKeys.install()
    AppMenuChannel.register(
      messenger: flutterViewController.engine.binaryMessenger, window: self)
    QuickPastePanelChannel.register(
      messenger: flutterViewController.engine.binaryMessenger, window: self,
      controller: flutterViewController)

    super.awakeFromNib()
  }

  // The quick-paste panel is borderless; it must still take keyboard focus.
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }
}

/// Native key equivalents for the tray menu, which tray_manager cannot set:
/// Option+C on "Open ClipTown", Option+X on "Hide ClipTown" (so Option+X closes
/// the open tray menu and hides the app in one press) and Command+Q on "Quit
/// ClipTown". Applied when any menu begins tracking, and only to the first
/// three items of a menu whose items match lib/desktop/desktop_shell.dart, so a
/// clip whose text happens to read "Hide ClipTown" never gets a shortcut.
enum TrayMenuKeys {
  private static let shortcuts: [(title: String, key: String, modifiers: NSEvent.ModifierFlags)] = [
    ("Open ClipTown", "c", [.option]),
    ("Hide ClipTown", "x", [.option]),
    ("Quit ClipTown", "q", [.command]),
  ]
  private static var observer: NSObjectProtocol?

  static func install() {
    guard observer == nil else { return }
    observer = NotificationCenter.default.addObserver(
      forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main
    ) { notification in
      guard let menu = notification.object as? NSMenu,
        menu.items.count >= shortcuts.count,
        zip(menu.items, shortcuts).allSatisfy({ $0.title == $1.title })
      else { return }
      for (item, shortcut) in zip(menu.items, shortcuts) {
        item.keyEquivalent = shortcut.key
        item.keyEquivalentModifierMask = shortcut.modifiers
      }
    }
  }
}

/// `cliptown/window` `activate`: bring ClipTown to the front with keyboard focus
/// when summoned by the global shortcut, even while another app is active.
enum WindowActivationChannel {
  static func register(messenger: FlutterBinaryMessenger, window: NSWindow) {
    let channel = FlutterMethodChannel(name: "cliptown/window", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak window] call, result in
      guard call.method == "activate" else {
        result(FlutterMethodNotImplemented)
        return
      }
      NSApp.unhide(nil)
      NSApp.activate(ignoringOtherApps: true)
      window?.makeKeyAndOrderFront(nil)
      window?.orderFrontRegardless()
      result(nil)
    }
  }
}

/// `cliptown/launch_at_login`: login-item registration via
/// `SMAppService.mainApp` (macOS 13+, App Sandbox compatible) and whether this
/// process was started by the login item.
enum LaunchAtLoginChannel {
  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(
      name: "cliptown/launch_at_login", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "launchedAtLogin":
        result(AppDelegate.launchedAsLoginItem)
      case "isEnabled":
        if #available(macOS 13.0, *) {
          // requiresApproval: registered, waiting for the user in System
          // Settings. Report it as on so the toggle matches the request.
          let status = SMAppService.mainApp.status
          result(status == .enabled || status == .requiresApproval)
        } else {
          result(false)
        }
      case "setEnabled":
        guard #available(macOS 13.0, *) else {
          result(
            FlutterError(
              code: "unsupported", message: "Open at login requires macOS 13 or later",
              details: nil))
          return
        }
        let arguments = call.arguments as? [String: Any]
        let enabled = arguments?["enabled"] as? Bool ?? false
        do {
          if enabled {
            try SMAppService.mainApp.register()
            if SMAppService.mainApp.status == .requiresApproval {
              SMAppService.openSystemSettingsLoginItems()
              result(
                FlutterError(
                  code: "requires_approval",
                  message: "Approve ClipTown in System Settings > Login Items", details: nil))
              return
            }
          } else if SMAppService.mainApp.status != .notRegistered {
            try SMAppService.mainApp.unregister()
          }
          result(nil)
        } catch {
          result(
            FlutterError(
              code: "login_item_failed", message: error.localizedDescription, details: nil))
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

/// `cliptown/app_menu`: wires the application menu's "Settings…" item (⌘,).
/// The template's "Preferences…" item had no action; it is renamed to the
/// current macOS wording and asks Flutter to open the Settings page.
final class AppMenuChannel: NSObject {
  private static var shared: AppMenuChannel?
  private let channel: FlutterMethodChannel
  private weak var window: NSWindow?

  private init(channel: FlutterMethodChannel, window: NSWindow) {
    self.channel = channel
    self.window = window
  }

  static func register(messenger: FlutterBinaryMessenger, window: NSWindow) {
    let target = AppMenuChannel(
      channel: FlutterMethodChannel(name: "cliptown/app_menu", binaryMessenger: messenger),
      window: window)
    shared = target
    // The main menu is loaded from MainMenu.xib before or just after the
    // window; attach on the next main-queue turn so it exists either way.
    DispatchQueue.main.async { target.installSettingsItem() }
  }

  private func installSettingsItem() {
    guard let appMenu = NSApp.mainMenu?.items.first?.submenu else { return }
    let existing = appMenu.items.first {
      $0.keyEquivalent == "," || $0.title.hasPrefix("Preferences") || $0.title.hasPrefix("Settings")
    }
    let item = existing ?? NSMenuItem()
    item.title = "Settings…"
    item.keyEquivalent = ","
    item.keyEquivalentModifierMask = [.command]
    item.target = self
    item.action = #selector(openSettings(_:))
    item.isEnabled = true
    if existing == nil {
      appMenu.insertItem(item, at: min(2, appMenu.items.count))
    }
  }

  @objc private func openSettings(_ sender: Any?) {
    NSApp.unhide(nil)
    NSApp.activate(ignoringOtherApps: true)
    window?.makeKeyAndOrderFront(nil)
    channel.invokeMethod("openSettings", arguments: nil)
  }
}

/// `cliptown/quick_paste` (items 5 and 6): turns the main window into a
/// small borderless, transparent, floating panel over the current app, and
/// back. The app is sandboxed, so it cannot type ⌘V into another app; on
/// exit it re-activates the app that was frontmost, so one ⌘V pastes there.
enum QuickPastePanelChannel {
  private struct Saved {
    let frame: NSRect
    let style: NSWindow.StyleMask
    let level: NSWindow.Level
    let opaque: Bool
    let background: NSColor
    let shadow: Bool
    let minSize: NSSize
    let behavior: NSWindow.CollectionBehavior
    let titleVisibility: NSWindow.TitleVisibility
    let titlebarTransparent: Bool
    let visible: Bool
    let viewBackground: NSColor?
  }

  private static var saved: Saved?
  private static var previousApp: NSRunningApplication?

  static func register(
    messenger: FlutterBinaryMessenger, window: NSWindow,
    controller: FlutterViewController
  ) {
    let channel = FlutterMethodChannel(name: "cliptown/quick_paste", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak window, weak controller] call, result in
      guard let window = window else {
        result(false)
        return
      }
      switch call.method {
      case "enter":
        result(enter(window: window, controller: controller))
      case "exit":
        let args = call.arguments as? [String: Any]
        exit(
          window: window, controller: controller,
          returnFocus: args?["returnFocus"] as? Bool ?? true)
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private static func enter(window: NSWindow, controller: FlutterViewController?) -> Bool {
    let ownPid = ProcessInfo.processInfo.processIdentifier
    let front = NSWorkspace.shared.frontmostApplication
    let wasFocused =
      front?.processIdentifier == ownPid && window.isVisible && window.isKeyWindow
    previousApp = (front?.processIdentifier == ownPid) ? nil : front
    if saved == nil {
      saved = Saved(
        frame: window.frame, style: window.styleMask, level: window.level,
        opaque: window.isOpaque, background: window.backgroundColor,
        shadow: window.hasShadow, minSize: window.minSize,
        behavior: window.collectionBehavior,
        titleVisibility: window.titleVisibility,
        titlebarTransparent: window.titlebarAppearsTransparent,
        visible: window.isVisible, viewBackground: controller?.backgroundColor)
    }
    let size = NSSize(width: 780, height: 230)
    let mouse = NSEvent.mouseLocation
    let screen =
      NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
      ?? NSScreen.main
    let area = screen?.visibleFrame ?? window.frame
    let origin = NSPoint(
      x: area.midX - size.width / 2, y: area.midY - size.height / 2 + area.height / 6)
    window.styleMask = [.borderless, .fullSizeContentView]
    window.isOpaque = false
    window.backgroundColor = .clear
    window.hasShadow = true
    window.minSize = size
    window.level = .floating
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    controller?.backgroundColor = .clear
    window.setFrame(NSRect(origin: origin, size: size), display: true)
    NSApp.unhide(nil)
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
    window.orderFrontRegardless()
    return wasFocused
  }

  private static func exit(
    window: NSWindow, controller: FlutterViewController?, returnFocus: Bool
  ) {
    guard let state = saved else { return }
    saved = nil
    if returnFocus || !state.visible { window.orderOut(nil) }
    window.styleMask = state.style
    window.level = state.level
    window.isOpaque = state.opaque
    window.backgroundColor = state.background
    window.hasShadow = state.shadow
    window.collectionBehavior = state.behavior
    window.titleVisibility = state.titleVisibility
    window.titlebarAppearsTransparent = state.titlebarTransparent
    window.minSize = state.minSize
    if let background = state.viewBackground { controller?.backgroundColor = background }
    window.setFrame(state.frame, display: false)
    if returnFocus {
      if state.visible { window.orderBack(nil) }
      previousApp?.activate(options: [])
    } else if state.visible {
      window.makeKeyAndOrderFront(nil)
    }
    previousApp = nil
  }
}
