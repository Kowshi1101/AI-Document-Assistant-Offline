//
//  AIDocumentAssistantOfflineApp.swift
//  AIDocumentAssistantOffline
//
//  Created by Kowshimani on 05/12/26.
//

import SwiftUI

@main
struct AIDocumentAssistantOfflineApp: App {
    @State private var appState: AppState
    @State private var homeViewModel: HomeViewModel
    @State private var showSplash = true

    init() {
        let appState = AppState()
        _appState = State(initialValue: appState)
        _homeViewModel = State(initialValue: HomeViewModel(assistant: appState.assistant))
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                HomeView(viewModel: homeViewModel)
                    .environment(appState)

                if showSplash {
                    SplashView { showSplash = false }
                        .zIndex(1)
                }
            }
        }
    }
}
