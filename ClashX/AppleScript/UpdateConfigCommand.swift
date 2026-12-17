import AppKit

@objc class UpdateConfigCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        Task { @MainActor in
            await ConfigReloadManager.shared.updateConfig()
        }
        return nil
    }
}
