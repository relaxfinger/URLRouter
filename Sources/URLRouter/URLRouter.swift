//
//  URLRouter.swift
//  URLRouter
//
//  Copyright (c) 2026 relaxfinger
//  SPDX-License-Identifier: MIT
//

import Observation
import SwiftUI

/// A destination owned by a feature module rather than the app target.
public struct ModuleRoute: Hashable, Sendable {
    /// The Feature Package that owns this route.
    public let moduleID: String
    public let routeID: String
    public let parameters: [String: String]

    /// Creates a route value returned by a Feature Package's URL matcher.
    public init(moduleID: String, routeID: String, parameters: [String: String] = [:]) {
        self.moduleID = moduleID
        self.routeID = routeID
        self.parameters = parameters
    }
}

/// The presentation contract encoded in an internal URL's `presentation` query item.
public enum ModulePresentationStyle: String, CaseIterable, Codable, Hashable, Sendable {
    case push, tab, sheet, fullScreenCover
}

/// A module-owned destination together with the presentation requested by its URL.
public struct ResolvedModuleRoute: Hashable, Sendable {
    public let route: ModuleRoute
    public let presentation: ModulePresentationStyle

    /// Creates a route together with the presentation requested by its URL.
    public init(route: ModuleRoute, presentation: ModulePresentationStyle) {
        self.route = route
        self.presentation = presentation
    }
}

/// Errors caused by an invalid module registry or an unresolved destination.
public enum ModuleRouteRegistryError: Error, Equatable, Sendable, LocalizedError {
    /// More than one module was registered with the same identifier.
    case duplicateModuleID(String)
    /// A module resolved a route that claims to belong to another module.
    case routeModuleMismatch(expected: String, actual: String)
    /// A module resolved a route but cannot build its destination.
    case unavailableDestination(moduleID: String, routeID: String)

    public var errorDescription: String? {
        switch self {
        case .duplicateModuleID(let id): "The module identifier \(id) is registered more than once."
        case .routeModuleMismatch(let expected, let actual): "Module \(expected) returned a route owned by \(actual)."
        case .unavailableDestination(let moduleID, let routeID): "Module \(moduleID) cannot display route \(routeID)."
        }
    }
}

/// A feature module's URL grammar and destination factory.
@MainActor
public struct RouteModule {
    public let id: String
    private let resolve: (UniversalLink) throws -> ModuleRoute?
    private let destination: (ModuleRoute) -> AnyView?

    /// Creates a module registration. Return `nil` when the URL belongs to another module.
    public init(
        id: String,
        resolve: @escaping (UniversalLink) throws -> ModuleRoute?,
        destination: @escaping (ModuleRoute) -> AnyView?
    ) {
        self.id = id
        self.resolve = resolve
        self.destination = destination
    }

    fileprivate func resolve(_ link: UniversalLink) throws -> ModuleRoute? { try resolve(link) }
    fileprivate func destination(for route: ModuleRoute) -> AnyView? { destination(route) }
}

/// Registry assembled from feature packages. The app target does not parse feature URLs.
@MainActor
public final class ModuleRouteRegistry {
    private let modules: [RouteModule]
    private let modulesByID: [String: RouteModule]
    private let configurationError: ModuleRouteRegistryError?

    /// Creates a registry from every Feature Package linked into the app.
    public init(modules: [RouteModule]) {
        self.modules = modules

        var modulesByID: [String: RouteModule] = [:]
        var configurationError: ModuleRouteRegistryError?
        for module in modules {
            if modulesByID[module.id] != nil {
                configurationError = .duplicateModuleID(module.id)
                break
            }
            modulesByID[module.id] = module
        }
        self.modulesByID = modulesByID
        self.configurationError = configurationError
    }

    /// Resolves a validated URL to its owning module and presentation contract.
    public func resolve(_ link: UniversalLink) throws -> ResolvedModuleRoute {
        if let configurationError { throw configurationError }
        guard let style = link.query["presentation"].flatMap(ModulePresentationStyle.init(rawValue:)) else {
            throw UniversalLinkError.unsupportedRoute
        }
        for module in modules {
            if let route = try module.resolve(link) {
                guard route.moduleID == module.id else {
                    throw ModuleRouteRegistryError.routeModuleMismatch(expected: module.id, actual: route.moduleID)
                }
                guard style == .tab || module.destination(for: route) != nil else {
                    throw ModuleRouteRegistryError.unavailableDestination(moduleID: module.id, routeID: route.routeID)
                }
                return ResolvedModuleRoute(route: route, presentation: style)
            }
        }
        throw UniversalLinkError.unsupportedRoute
    }

    /// Returns the destination view supplied by the route's owning module.
    public func destination(for route: ModuleRoute) -> AnyView {
        guard let destination = modulesByID[route.moduleID]?.destination(for: route) else {
            assertionFailure(ModuleRouteRegistryError.unavailableDestination(moduleID: route.moduleID, routeID: route.routeID).localizedDescription)
            return AnyView(Text("Route unavailable"))
        }
        return destination
    }
}

/// How a router treats a modal route requested while another modal route is on screen.
public enum ModuleModalPolicy: Hashable, Sendable {
    /// One modal route at a time: a new modal route replaces the current one, and a push
    /// route dismisses it and pushes onto the root stack. This is the default.
    case single
    /// Modal routes stack: a new modal route is presented over the current one, and a push
    /// route is pushed inside the top modal route, which owns its own navigation path.
    case stacked
}

/// One modal route on screen, together with the routes pushed inside it.
public struct ModuleModalLayer: Identifiable, Hashable, Sendable {
    /// Identifies this presentation; presenting the same route again creates a new layer.
    public let id: UUID
    /// The route at the bottom of this layer and how it was presented.
    public let presentation: ResolvedModuleRoute
    /// Routes pushed inside this layer. Only a `.stacked` router fills it.
    public var path: [ModuleRoute]

    public init(id: UUID = UUID(), presentation: ResolvedModuleRoute, path: [ModuleRoute] = []) {
        self.id = id
        self.presentation = presentation
        self.path = path
    }
}

/// The single source of truth for one app scene's navigation state.
@available(iOS 17.0, macOS 14.0, tvOS 17.0, watchOS 10.0, *)
@MainActor
@Observable
public final class ModuleRouter {
    /// Bind this to `NavigationStack(path:)`.
    public var path: [ModuleRoute] = []
    /// Bind this to a `TabView` selection when the app uses tabs.
    public var selectedTab: ModuleRoute?
    /// How this router treats a modal route requested while another one is on screen.
    public let modalPolicy: ModuleModalPolicy
    /// The modal routes on screen, bottom first. A `.single` router holds at most one.
    public private(set) var modalLayers: [ModuleModalLayer] = []

    /// The top modal route.
    public var modalPresentation: ResolvedModuleRoute? { modalLayers.last?.presentation }
    public var sheet: ModuleRoute? {
        modalPresentation?.presentation == .sheet ? modalPresentation?.route : nil
    }
    public var fullScreenCover: ModuleRoute? {
        modalPresentation?.presentation == .fullScreenCover ? modalPresentation?.route : nil
    }

    /// Creates independent navigation state for one SwiftUI scene.
    public init() {
        self.modalPolicy = .single
    }

    /// Creates independent navigation state for one SwiftUI scene with the given modal policy.
    public init(modalPolicy: ModuleModalPolicy) {
        self.modalPolicy = modalPolicy
    }

    /// Applies a route using a deterministic presentation policy.
    ///
    /// A tab route always dismisses every modal route. With the `.single` policy a push
    /// route does too, and a new modal route replaces the current one. With the `.stacked`
    /// policy a push route goes inside the top modal route and a new modal route is
    /// presented over it.
    func apply(_ presentation: ResolvedModuleRoute) {
        switch presentation.presentation {
        case .push:
            if modalPolicy == .stacked, let top = modalLayers.indices.last {
                guard modalLayers[top].path.last != presentation.route else { return }
                modalLayers[top].path.append(presentation.route)
                return
            }
            dismissAllModals()
            guard path.last != presentation.route else { return }
            path.append(presentation.route)
        case .tab:
            dismissAllModals()
            selectedTab = presentation.route
            path.removeAll()
        case .sheet, .fullScreenCover:
            if let top = modalLayers.last, top.presentation == presentation, top.path.isEmpty { return }
            let layer = ModuleModalLayer(presentation: presentation)
            switch modalPolicy {
            case .single: modalLayers = [layer]
            case .stacked: modalLayers.append(layer)
            }
        }
    }

    /// Dismisses the top modal route, together with the routes pushed inside it.
    public func dismissModal() {
        guard !modalLayers.isEmpty else { return }
        modalLayers.removeLast()
    }

    /// Dismisses every modal route, returning to the root stack.
    public func dismissAllModals() {
        guard !modalLayers.isEmpty else { return }
        modalLayers.removeAll()
    }

    /// Dismisses one modal route and every route presented over it. Does nothing when the
    /// layer has already left the screen.
    public func dismissModal(id: ModuleModalLayer.ID) {
        guard let index = modalLayers.firstIndex(where: { $0.id == id }) else { return }
        modalLayers.removeSubrange(index...)
    }

    func dismissSheet() {
        guard modalPresentation?.presentation == .sheet else { return }
        dismissModal()
    }

    func dismissFullScreenCover() {
        guard modalPresentation?.presentation == .fullScreenCover else { return }
        dismissModal()
    }

    func layer(at depth: Int, presentedAs style: ModulePresentationStyle) -> ModuleModalLayer? {
        guard modalLayers.indices.contains(depth), modalLayers[depth].presentation.presentation == style else { return nil }
        return modalLayers[depth]
    }

    func path(ofLayer id: ModuleModalLayer.ID) -> [ModuleRoute] {
        modalLayers.first { $0.id == id }?.path ?? []
    }

    func setPath(_ path: [ModuleRoute], ofLayer id: ModuleModalLayer.ID) {
        guard let index = modalLayers.firstIndex(where: { $0.id == id }) else { return }
        modalLayers[index].path = path
    }
}

@available(iOS 17.0, macOS 14.0, tvOS 17.0, watchOS 10.0, *)
@MainActor
public struct ModuleLinkRoutingModifier: ViewModifier {
    private let router: ModuleRouter
    private let registry: ModuleRouteRegistry
    private let allowedHosts: Set<String>
    private let policy: ModuleRoutePolicy
    private let policyStore: ModuleRoutePolicyStore?
    private let observability: ModuleRouteObservability?
    private let onFailure: (URL, Error) -> Void
    private let onEvent: (ModuleRouteEvent) -> Void

    /// Creates the root URL handler for trusted Universal Links and in-app `openURL` actions.
    public init(
        router: ModuleRouter,
        registry: ModuleRouteRegistry,
        allowedHosts: Set<String>,
        policy: ModuleRoutePolicy = .permissive,
        policyStore: ModuleRoutePolicyStore? = nil,
        observability: ModuleRouteObservability? = nil,
        onFailure: @escaping (URL, Error) -> Void = { _, _ in },
        onEvent: @escaping (ModuleRouteEvent) -> Void = { _ in }
    ) {
        self.router = router
        self.registry = registry
        self.allowedHosts = allowedHosts
        self.policy = policy
        self.policyStore = policyStore
        self.observability = observability
        self.onFailure = onFailure
        self.onEvent = onEvent
    }

    public func body(content: Content) -> some View {
        content
            .environment(\.openURL, OpenURLAction { route($0) })
            .onOpenURL { _ = route($0) }
    }

    private func route(_ url: URL) -> OpenURLAction.Result {
        guard let host = URLComponents(url: url, resolvingAgainstBaseURL: false)?.host?.lowercased(),
              allowedHosts.contains(where: { $0.lowercased() == host }) else {
            emit(outcome: .systemAction, host: nil)
            return .systemAction
        }
        do {
            var link = try UniversalLink(url: url, allowedHosts: allowedHosts)
            var presentation = try registry.resolve(link)
            if let target = policyStore?.redirected(from: presentation, registry: registry, allowedHosts: allowedHosts) {
                (link, presentation) = target
            }
            if let policyStore {
                try policyStore.validate(link, presentation: presentation)
            } else {
                try policy.validate(link, presentation: presentation)
            }
            router.apply(presentation)
            emit(outcome: .handled, host: host, presentation: presentation)
            return .handled
        } catch {
            onFailure(url, error)
            // Marketing / legal pages often share the Universal Link host but are not
            // registered app routes (e.g. https://example.com/privacy). Hand them to
            // the system browser instead of swallowing in-app Link / openURL taps.
            if error as? UniversalLinkError == .unsupportedRoute {
                emit(outcome: .systemAction, host: host, failure: error)
                return .systemAction
            }
            emit(outcome: .discarded, host: host, failure: error)
            return .discarded
        }
    }

    private func emit(
        outcome: ModuleRouteEventOutcome,
        host: String?,
        presentation: ResolvedModuleRoute? = nil,
        failure: Error? = nil
    ) {
        let event = ModuleRouteEvent(
            outcome: outcome,
            host: host,
            moduleID: presentation?.route.moduleID,
            routeID: presentation?.route.routeID,
            presentation: presentation?.presentation,
            failureCode: failure.map(moduleRouteFailureCode),
            failureDescription: failure?.localizedDescription
        )
        observability?.record(event)
        onEvent(event)
    }

}

@available(iOS 17.0, macOS 14.0, tvOS 17.0, watchOS 10.0, *)
public extension View {
    @MainActor
    /// Installs URLRouter once at the root of a scene.
    func moduleLinkRouting(
        router: ModuleRouter,
        registry: ModuleRouteRegistry,
        allowedHosts: Set<String>,
        policy: ModuleRoutePolicy = .permissive,
        policyStore: ModuleRoutePolicyStore? = nil,
        observability: ModuleRouteObservability? = nil,
        onFailure: @escaping (URL, Error) -> Void = { _, _ in },
        onEvent: @escaping (ModuleRouteEvent) -> Void = { _ in }
    ) -> some View {
        modifier(ModuleLinkRoutingModifier(
            router: router,
            registry: registry,
            allowedHosts: allowedHosts,
            policy: policy,
            policyStore: policyStore,
            observability: observability,
            onFailure: onFailure,
            onEvent: onEvent
        ))
    }

    @MainActor
    /// Installs a scene-level coordinator that serializes concurrent route requests.
    func moduleLinkRouting(coordinator: ModuleRouteCoordinator) -> some View {
        modifier(ModuleRouteCoordinatorModifier(coordinator: coordinator))
    }
}

@available(iOS 17.0, macOS 14.0, tvOS 17.0, watchOS 10.0, *)
@MainActor
private struct ModuleRouteCoordinatorModifier: ViewModifier {
    let coordinator: ModuleRouteCoordinator

    func body(content: Content) -> some View {
        content
            .environment(\.openURL, OpenURLAction { coordinator.route($0) })
            .onOpenURL { _ = coordinator.route($0) }
    }
}

func moduleRouteFailureCode(_ error: Error) -> String {
    if let error = error as? ModuleRouteCoordinatorError {
        return switch error {
        case .requestExpired: "queue.request_expired"
        case .queueFull: "queue.full"
        }
    }
    if let error = error as? ModuleRoutePolicyError {
        return switch error {
        case .missingContractVersion: "policy.missing_contract_version"
        case .unsupportedContractVersion: "policy.unsupported_contract_version"
        case .presentationNotAllowed: "policy.presentation_not_allowed"
        case .moduleDisabled: "policy.module_disabled"
        case .unauthorized: "policy.unauthorized"
        case .routingSuspended: "policy.routing_suspended"
        }
    }
    if let error = error as? ModuleRouteRegistryError {
        return switch error {
        case .duplicateModuleID: "registry.duplicate_module_id"
        case .routeModuleMismatch: "registry.module_mismatch"
        case .unavailableDestination: "registry.unavailable_destination"
        }
    }
    if let error = error as? UniversalLinkError {
        return switch error {
        case .invalidURL: "link.invalid_url"
        case .unsupportedScheme: "link.unsupported_scheme"
        case .untrustedHost: "link.untrusted_host"
        case .credentialsAreNotAllowed: "link.credentials_not_allowed"
        case .unsupportedPort: "link.unsupported_port"
        case .fragmentIsNotAllowed: "link.fragment_not_allowed"
        case .invalidPathEncoding: "link.invalid_path_encoding"
        case .duplicateQueryItem: "link.duplicate_query_item"
        case .missingQueryValue: "link.missing_query_value"
        case .unsupportedRoute: "link.unsupported_route"
        }
    }
    return "route.unknown_failure"
}

/// A reusable SwiftUI shell for push, sheet, and full-screen-cover routes.
@available(iOS 17.0, macOS 14.0, tvOS 17.0, watchOS 10.0, *)
@MainActor
public struct RouterHost<Root: View, Destination: View>: View {
    @Bindable private var router: ModuleRouter
    private let root: () -> Root
    private let destination: (ModuleRoute) -> Destination

    /// Creates the SwiftUI host that renders module destinations.
    public init(
        router: ModuleRouter,
        @ViewBuilder root: @escaping () -> Root,
        @ViewBuilder destination: @escaping (ModuleRoute) -> Destination
    ) {
        self.router = router
        self.root = root
        self.destination = destination
    }

    public var body: some View {
        switch router.modalPolicy {
        case .single: singleModalBody
        case .stacked: stackedModalBody
        }
    }

    private var stackedModalBody: some View {
        NavigationStack(path: $router.path) {
            root().navigationDestination(for: ModuleRoute.self, destination: destination)
        }
        .modifier(ModalLayerPresenter(router: router, depth: 0, destination: destination))
    }

    @ViewBuilder
    private var singleModalBody: some View {
#if os(macOS)
        NavigationStack(path: $router.path) {
            root().navigationDestination(for: ModuleRoute.self, destination: destination)
        }
        .sheet(isPresented: sheetIsPresented) {
            if let route = router.sheet { destination(route) }
        }
        // SwiftUI does not offer fullScreenCover on macOS. Preserve the route
        // contract by presenting that destination in a sheet on this platform.
        .sheet(isPresented: fullScreenCoverIsPresented) {
            if let route = router.fullScreenCover { destination(route) }
        }
#else
        NavigationStack(path: $router.path) {
            root().navigationDestination(for: ModuleRoute.self, destination: destination)
        }
        .sheet(isPresented: sheetIsPresented) {
            if let route = router.sheet { destination(route) }
        }
        .fullScreenCover(isPresented: fullScreenCoverIsPresented) {
            if let route = router.fullScreenCover { destination(route) }
        }
#endif
    }

    private var sheetIsPresented: Binding<Bool> {
        Binding(get: { router.sheet != nil }, set: { if !$0 { router.dismissSheet() } })
    }

    private var fullScreenCoverIsPresented: Binding<Bool> {
        Binding(get: { router.fullScreenCover != nil }, set: { if !$0 { router.dismissFullScreenCover() } })
    }
}

/// Presents the modal layer at `depth` from the view below it, and installs the presenter
/// for the next layer inside that layer's own navigation stack.
@available(iOS 17.0, macOS 14.0, tvOS 17.0, watchOS 10.0, *)
@MainActor
private struct ModalLayerPresenter<Destination: View>: ViewModifier {
    @Bindable var router: ModuleRouter
    let depth: Int
    let destination: (ModuleRoute) -> Destination

    func body(content: Content) -> some View {
#if os(macOS)
        // SwiftUI does not offer fullScreenCover on macOS; both styles use a sheet there.
        content
            .sheet(item: layer(.sheet)) { layerContent($0) }
            .sheet(item: layer(.fullScreenCover)) { layerContent($0) }
#else
        content
            .sheet(item: layer(.sheet)) { layerContent($0) }
            .fullScreenCover(item: layer(.fullScreenCover)) { layerContent($0) }
#endif
    }

    private func layerContent(_ layer: ModuleModalLayer) -> some View {
        NavigationStack(path: path(of: layer.id)) {
            destination(layer.presentation.route)
                .navigationDestination(for: ModuleRoute.self, destination: destination)
        }
        .modifier(ModalLayerPresenter(router: router, depth: depth + 1, destination: destination))
    }

    private func layer(_ style: ModulePresentationStyle) -> Binding<ModuleModalLayer?> {
        Binding(
            get: { router.layer(at: depth, presentedAs: style) },
            set: { newValue in
                // SwiftUI clears the binding when the person dismisses the layer.
                guard newValue == nil, let current = router.layer(at: depth, presentedAs: style) else { return }
                router.dismissModal(id: current.id)
            }
        )
    }

    private func path(of id: ModuleModalLayer.ID) -> Binding<[ModuleRoute]> {
        Binding(get: { router.path(ofLayer: id) }, set: { router.setPath($0, ofLayer: id) })
    }
}
