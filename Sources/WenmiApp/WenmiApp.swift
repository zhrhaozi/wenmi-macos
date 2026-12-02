import SwiftUI
import AppKit
import WenmiCore

@MainActor final class AppDelegate:NSObject,NSApplicationDelegate {
    var model:AppModel?
    var openMainWindow:(()->Void)?
    func applicationDidFinishLaunching(_ notification:Notification) {NSApp.setActivationPolicy(.regular);NSApp.activate(ignoringOtherApps:true)}
    func applicationWillTerminate(_ notification:Notification) {MainActor.assumeIsolated {model?.stop()}}
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool {false}
    func applicationShouldHandleReopen(_ sender:NSApplication,hasVisibleWindows flag:Bool)->Bool {
        guard openMainWindow != nil else {return true}
        // A closed SwiftUI window may already be gone from NSApp.windows.
        // Reopen the named scene instead of only activating the running process.
        DispatchQueue.main.async {[weak self] in self?.showMainWindow()}
        return false
    }
    func showMainWindow() {openMainWindow?()}
}

private struct MainWindowContent:View {
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject private var model:AppModel
    let delegate:AppDelegate
    var body:some View {
        ContentView().frame(minWidth:1080,minHeight:680).onAppear {
            delegate.model=model
            // Keep the scene action available after this view closes. The app's
            // StateObject continues to own the search state and background indexer.
            delegate.openMainWindow = {[openWindow] in
                openWindow(id:WenmiApp.mainWindowID)
                // openWindow reuses an existing scene, including a minimized
                // NSWindow. Restore it explicitly before bringing it forward.
                for window in NSApp.windows where window.identifier?.rawValue==WenmiApp.mainWindowID {
                    if window.isMiniaturized {window.deminiaturize(nil)}
                    window.makeKeyAndOrderFront(nil)
                }
                NSApp.activate(ignoringOtherApps:true)
            }
        }
    }
}
@main struct WenmiApp:App {
    static let mainWindowID="wenmi-main-window"
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model:AppModel

    init() {
        do {
            let initial=try AppModel.makeValidated()
            _model=StateObject(wrappedValue:initial)
        } catch {
            Self.failStartup(error)
        }
    }

    private static func shouldShowStartupAlert()->Bool {
        let env=ProcessInfo.processInfo.environment
        if env["WENMI_NO_STARTUP_ALERT"]=="1" {return false}
        if env["XPC_SERVICE_NAME"]?.hasPrefix("application.")==true {return true}
        return CommandLine.arguments.contains {$0.hasPrefix("-psn_")}
    }

    private static func failStartup(_ error:Error)->Never {
        let msg=error.localizedDescription
        fputs(msg+"\n",stderr)
        if shouldShowStartupAlert() {
            let app=NSApplication.shared
            app.setActivationPolicy(.regular)
            app.activate(ignoringOtherApps:true)
            let alert=NSAlert()
            alert.alertStyle = .critical
            alert.messageText="无法启动文觅"
            alert.informativeText=msg
            alert.addButton(withTitle:"退出")
            alert.runModal()
        }
        Foundation.exit(1)
    }

    var body:some Scene {
        Window("文觅",id:Self.mainWindowID) {MainWindowContent(delegate:delegate).environmentObject(model)}
        .defaultSize(width:1380,height:880)
        .commands {
            CommandGroup(replacing:.newItem) {
                Button("显示主窗口") {delegate.showMainWindow()}.keyboardShortcut("1")
                Divider()
                Button("添加索引文件夹…") {model.addFolder()}.keyboardShortcut("o",modifiers:[.command,.shift])
            }
            CommandGroup(after:.textEditing) {Button("下一个命中") {model.moveHit(1)}.keyboardShortcut("g");Button("上一个命中") {model.moveHit(-1)}.keyboardShortcut("g",modifiers:[.command,.shift])}
            CommandGroup(replacing:.appSettings) {Button("索引设置…") {delegate.showMainWindow();model.showSettings=true}.keyboardShortcut(",")}
        }
    }
}
