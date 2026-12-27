import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    let channel = FlutterMethodChannel(
      name: "com.k3engineering.dynamite_sampler/settings",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    channel.setMethodCallHandler { call, result in
      guard call.method == "openBluetoothSettings" else {
        result(FlutterMethodNotImplemented)
        return
      }
      let address = "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth"
      guard let url = URL(string: address), NSWorkspace.shared.open(url) else {
        result(FlutterError(code: "open_failed", message: nil, details: nil))
        return
      }
      result(nil)
    }

    super.awakeFromNib()
  }
}
