//
//  URLRouterDemoApp.swift
//  URLRouterDemo
//
//  Copyright (c) 2026 relaxfinger
//  SPDX-License-Identifier: MIT
//

import SwiftUI
import Observation
import URLRouter // Core routing types and the SwiftUI router host.
import URLRouterPolicyProvider // Optional cache-first remote policy lifecycle.
import ContentFeature
import NavigationFeature

@main
/// The demo composes the same `RouterHost` API available to every supported platform.
struct URLRouterDemoApp: App {
    @State private var router: ModuleRouter // One URLRouter navigation state per scene.
    @State private var policySession: DemoPolicySession // Owns URLRouter's local and remote route policy.
    @State private var routeObserver: DemoRouteObserver // Receives URLRouter route telemetry events.
    @State private var routeCoordinator: ModuleRouteCoordinator // Serializes simultaneous route requests for this scene.

    init() {
        // Modal routes stack, and RouterHost gives each one its own NavigationStack.
        let router = ModuleRouter(modalPolicy: .stacked)
        let policySession = DemoPolicySession()
        let routeObserver = DemoRouteObserver()
        _router = State(initialValue: router)
        _policySession = State(initialValue: policySession)
        _routeObserver = State(initialValue: routeObserver)
        _routeCoordinator = State(initialValue: ModuleRouteCoordinator(
            router: router,
            registry: DemoModules.registry,
            allowedHosts: ["example.com"],
            policyStore: policySession.store,
            // Forward privacy-safe queue and routing events to the demo observer.
            observability: ModuleRouteObservability(observers: [routeObserver])
        ))
    }

    var body: some Scene {
        WindowGroup {
            // RouterHost renders URLRouter push, sheet, and full-screen destinations.
            RouterHost(router: router) {
                DemoTabs(
                    router: router,
                    policySession: policySession,
                    latestRouteEvent: routeObserver.latestEvent
                )
            } destination: { route in
                // Ask URLRouter's registry for the Feature-owned destination view.
                DemoModules.registry.destination(for: route)
            }
            // Install the coordinator once; it queues simultaneous openURL and Universal Link requests.
            .moduleLinkRouting(coordinator: routeCoordinator)
            // Destinations read these; modal routes inherit them.
            .environment(router)
            .environment(policySession)
            // Restore cached policy first, then refresh the demo's remote policy.
            .task { await policySession.bootstrapAndRefresh() }
        }
    }

}

@MainActor
enum DemoModules {
    // Register every Feature Package with URLRouter; Features keep their own URL parsing.
    static let registry = ModuleRouteRegistry(modules: [
        ContentFeature.module,
        NavigationFeatureRoutes.module,
        DemoAppRoutes.module // This route intentionally belongs to the App, not a Feature Package.
    ])
    static func makePolicyStore() -> ModuleRoutePolicyStore {
        // Keep URLRouter's trusted local rules separate from replaceable remote restrictions.
        ModuleRoutePolicyStore(
            localPolicy: ModuleRoutePolicy(
                acceptedContractVersions: ["1"],
                allowsUnversionedLinks: false
            ),
            remotePolicy: ModuleRouteRemotePolicy() // Demo starts with routing enabled.
        )
    }
}

/// Demonstrates a route owned directly by the App shell when a UI has not been
/// extracted into its own Feature Package.
@MainActor
enum DemoAppRoutes {
    static let id = "app"
    static let diagnostics = ModuleRoute(moduleID: id, routeID: "diagnostics")

    static let module = RouteModule(id: id) { link in
        switch link.pathComponents {
        case ["diagnostics"]: return diagnostics
        default: return nil
        }
    } destination: { route in
        switch route.routeID {
        case "diagnostics": AnyView(DemoDiagnosticsView())
        default: nil
        }
    }
}

enum DemoAppLinks {
    static let diagnostics = URL(string: "https://example.com/diagnostics?presentation=sheet&version=1")!
}

private struct DemoDiagnosticsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(DemoPolicySession.self) private var policySession

    var body: some View {
        @Bindable var policySession = policySession
        List {
            Section {
                Toggle("Disable article route", isOn: $policySession.isArticleDisabled)
                Toggle("Redirect articles to Settings", isOn: $policySession.isArticleRedirected)
                Toggle("Disable Favorites tab", isOn: $policySession.isFavoritesDisabled)
            } header: {
                Text("Remote policy")
            } footer: {
                Text("With both article switches on, the redirect wins and articles open Settings.")
            }
            Section("Stacked modal routes") {
                Button("Present Settings over this sheet") { openURL(NavigationFeature.NavigationLinks.settings) }
            }
            Section("App-owned route") {
                Text("This sheet is declared by URLRouterDemo, not by a Feature Package.")
            }
            Section("Route catalog") {
                Text("The generator lists this route in the App section.")
            }
        }
        .navigationTitle("Diagnostics")
        .toolbar { Button("Done") { dismiss() } }
    }
}

@MainActor
@Observable
final class DemoPolicySession {
    let store = DemoModules.makePolicyStore() // The store used by moduleLinkRouting.
    private let provider: RoutePolicyProvider
    private(set) var status = "Using local policy"

    init() {
        // RoutePolicyProvider demonstrates URLRouter's cache-first policy refresh flow.
        provider = RoutePolicyProvider(
            store: store,
            source: DemoPolicySource(),
            cache: InMemoryRoutePolicyCache(),
            strategy: .standard
        )
    }

    /// Simulates the backend's circuit breaker.
    var isRoutingEnabled: Bool {
        get { !remotePolicy.isCircuitBreakerOpen }
        set { replacePolicy(isCircuitBreakerOpen: !newValue) }
    }

    /// Disables one route while the rest of its module stays open.
    var isArticleDisabled: Bool {
        get { remotePolicy.disabledRoutes.contains(Self.articleID) }
        set { setDisabled(newValue, routeID: Self.articleID) }
    }

    /// Opens Settings wherever a link asks for an article.
    var isArticleRedirected: Bool {
        get { remotePolicy.redirects[Self.articleID] != nil }
        set { replacePolicy(redirects: newValue ? [Self.articleID: NavigationFeature.NavigationLinks.settings] : [:]) }
    }

    /// Disables a route that is also reached without a URL, by tapping its tab.
    var isFavoritesDisabled: Bool {
        get { remotePolicy.disabledRoutes.contains(NavigationFeatureRoutes.favorites.policyID) }
        set { setDisabled(newValue, routeID: NavigationFeatureRoutes.favorites.policyID) }
    }

    // Remote policies name a route "module/route".
    private static let articleID = "\(ContentFeature.id)/article"

    private var remotePolicy: ModuleRouteRemotePolicy { store.remotePolicy ?? ModuleRouteRemotePolicy() }

    private func setDisabled(_ isDisabled: Bool, routeID: String) {
        var routes = remotePolicy.disabledRoutes
        if isDisabled { routes.insert(routeID) } else { routes.remove(routeID) }
        replacePolicy(disabledRoutes: routes)
    }

    /// Replaces the whole policy, as a backend response would, keeping the switches not passed.
    private func replacePolicy(
        isCircuitBreakerOpen: Bool? = nil,
        disabledRoutes: Set<String>? = nil,
        redirects: [String: URL]? = nil
    ) {
        let current = remotePolicy
        store.replaceRemotePolicy(with: ModuleRouteRemotePolicy(
            isCircuitBreakerOpen: isCircuitBreakerOpen ?? current.isCircuitBreakerOpen,
            disabledRoutes: disabledRoutes ?? current.disabledRoutes,
            redirects: redirects ?? current.redirects
        ))
    }

    func bootstrapAndRefresh() async {
        let bootstrap = await provider.bootstrap() // Apply a verified cached policy, if any.
        let refresh = await provider.refresh() // Then fetch and atomically apply the newest policy.
        status = "Policy \(bootstrap) · \(refresh)"
    }
}

private struct DemoPolicySource: RoutePolicyRemoteSource {
    func fetchPolicyData() async throws -> Data {
        // Real apps fetch a signed payload from their own backend or config service.
        try JSONEncoder().encode(ModuleRouteRemotePolicy())
    }
}

@MainActor
@Observable
final class DemoRouteObserver: ModuleRouteObserving {
    private(set) var latestEvent: ModuleRouteEvent?

    func record(_ event: ModuleRouteEvent) {
        // URLRouter emits a privacy-safe event after every routing attempt.
        latestEvent = event
    }
}
