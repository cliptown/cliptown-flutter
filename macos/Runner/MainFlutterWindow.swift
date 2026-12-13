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

    super.awakeFromNib()
  }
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
