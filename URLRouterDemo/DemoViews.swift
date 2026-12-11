//
//  DemoViews.swift
//  URLRouterDemo
//
//  Copyright (c) 2026 relaxfinger
//  SPDX-License-Identifier: MIT
//

import SwiftUI
import URLRouter // ModuleRouter drives this tab shell.
import NavigationFeature

struct DemoTabs: View {
    @Environment(\.openURL) private var openURL
    @Bindable private var router: ModuleRouter // URLRouter owns the selected tab state.
    @Bindable private var policySession: DemoPolicySession // Its store is read on the next link.
    private let latestRouteEvent: ModuleRouteEvent?

    init(
        router: ModuleRouter,
        policySession: DemoPolicySession,
        latestRouteEvent: ModuleRouteEvent?
    ) {
        self.router = router
        self.policySession = policySession
        self.latestRouteEvent = latestRouteEvent
    }

    var body: some View {
        // Bind SwiftUI tab selection to URLRouter's tab route state.
        TabView(selection: $router.selectedTab) {
            HomeView()
                .tabItem { Label("Home", systemImage: "house") }
                .tag(Optional(NavigationFeatureRoutes.home))

            // Tapping a tab never goes through a URL, so ask the policy store directly.
            if policySession.store.isAvailable(NavigationFeatureRoutes.favorites) {
                NavigationFeature.FavoritesView()
                    .tabItem { Label("Favorites", systemImage: "heart") }
                    .tag(Optional(NavigationFeatureRoutes.favorites))
            }
        }
        .onChange(of: policySession.isFavoritesDisabled) { _, isDisabled in
            if isDisabled, router.selectedTab == NavigationFeatureRoutes.favorites {
                router.selectedTab = NavigationFeatureRoutes.home
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 6) {
                Toggle("Routing enabled", isOn: $policySession.isRoutingEnabled)
                    .font(.caption)
                    .padding(.horizontal)
                Button("Open App Diagnostics") { openURL(DemoAppLinks.diagnostics) }
                    .font(.caption)
                Text(policySession.status)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if let latestRouteEvent {
                    Label(
                        "Route \(latestRouteEvent.outcome.rawValue) · \(latestRouteEvent.failureCode ?? "success") · trace \(latestRouteEvent.traceID.uuidString.prefix(8))",
                        systemImage: latestRouteEvent.outcome == .handled ? "checkmark.circle" : "exclamationmark.triangle"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 6)
        }
    }
}
