import SwiftUI
import AppKit
import WenmiCore

final class AppDelegate:NSObject,NSApplicationDelegate {
    var model:AppModel?
    func applicationDidFinishLaunching(_ notification:Notification) {NSApp.setActivationPolicy(.regular);NSApp.activate(ignoringOtherApps:true)}
    func applicationWillTerminate(_ notification:Notification) {MainActor.assumeIsolated {model?.stop()}}
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool {false}
}
@main struct WenmiApp:App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model=AppModel()
    var body:some Scene {
        WindowGroup("文觅") {ContentView().environmentObject(model).frame(minWidth:1080,minHeight:680).onAppear {delegate.model=model}}
        .defaultSize(width:1380,height:880)
        .commands {
            CommandGroup(replacing:.newItem) {Button("添加索引文件夹…") {model.addFolder()}.keyboardShortcut("o",modifiers:[.command,.shift])}
            CommandGroup(after:.textEditing) {Button("下一个命中") {model.moveHit(1)}.keyboardShortcut("g");Button("上一个命中") {model.moveHit(-1)}.keyboardShortcut("g",modifiers:[.command,.shift])}
            CommandGroup(replacing:.appSettings) {Button("索引设置…") {model.showSettings=true}.keyboardShortcut(",")}
        }
    }
}
