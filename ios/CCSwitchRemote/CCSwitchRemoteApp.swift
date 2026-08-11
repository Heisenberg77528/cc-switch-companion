import SwiftUI

@main
struct CCSwitchRemoteApp: App {
    @State private var store: RemoteStore

    init() {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        if let urlValue = environment["CCSWITCH_REMOTE_MOCK_URL"],
           let token = environment["CCSWITCH_REMOTE_MOCK_TOKEN"],
           let url = URL(string: urlValue),
           !token.isEmpty {
            _store = State(initialValue: RemoteStore(
                client: APIClient(baseURL: url, token: token),
                loadPersistedState: false
            ))
        } else {
            _store = State(initialValue: RemoteStore())
        }
        #else
        _store = State(initialValue: RemoteStore())
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(store)
        }
    }
}
