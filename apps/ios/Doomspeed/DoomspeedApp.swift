import DoomCore
import SwiftUI

@main
struct DoomspeedApp: App {
    @State private var app = AppModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            ChatView(thread: app.workspace.current)
                .environment(app)
                .tint(Theme.ink)
                .sheet(item: $app.sheet) { sheet in
                    SheetView(sheet: sheet).environment(app).tint(Theme.ink)
                }
                .alert(app.workspace.problem ?? "", isPresented: Binding(get: { app.workspace.problem != nil }, set: { if !$0 { app.workspace.problem = nil } })) {
                    Button("OK") { app.workspace.problem = nil }
                }
                .onOpenURL { app.open($0) }
        }
        .onChange(of: phase, initial: true) { _, phase in
            switch phase {
            case .active: app.workspace.resume()
            case .background: app.workspace.pause()
            default: break
            }
        }
    }
}
