import SwiftUI

struct RootView: View {
    @State private var app = AppModel.shared
    @State private var tasks = TaskStore.shared

    var body: some View {
        @Bindable var app = app
        TabView(selection: $app.tab) {
            Tab("Aufnahme", systemImage: "record.circle", value: AppTab.record) { RecordView() }
            Tab("Aufgaben", systemImage: "checklist", value: AppTab.tasks) { TasksView() }
                .badge(urgent)
            Tab("Transkripte", systemImage: "text.quote", value: AppTab.library) { LibraryView() }
            Tab("Assistent", systemImage: "sparkles", value: AppTab.assistant) { AssistantView() }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .overlay(alignment: .bottom) {
            if let toast = app.toast {
                ToastView(toast: toast) { withAnimation(.snappy) { app.toast = nil } }
                    .padding(.bottom, 96)
            }
        }
        .sheet(item: $app.pairing) { request in PairingView(prefill: request) }
        .sheet(isPresented: $app.showSettings) { SettingsView() }
        .sheet(isPresented: $app.showDictation) { DictationReadyView() }
    }

    /// Overdue or due today.
    private var urgent: Int {
        tasks.items.filter { $0.task.isMine && !$0.task.isDone && [.over, .today].contains(TaskStore.dueInfo($0.task).1) }.count
    }
}
