//
//  URLRouterTests.swift
//  URLRouterTests
//
//  Copyright (c) 2026 relaxfinger
//  SPDX-License-Identifier: MIT
//

import XCTest
import SwiftUI
@testable import URLRouter

final class URLRouterTests: XCTestCase {

    func testParsesTrustedProductUniversalLink() throws {
        let link = try UniversalLink(
            url: try XCTUnwrap(URL(string: "https://example.com/products/sku-42?ref=mail")),
            allowedHosts: ["example.com"]
        )
        XCTAssertEqual(link.host, "example.com")
        XCTAssertEqual(link.pathComponents, ["products", "sku-42"])
        XCTAssertEqual(link.query, ["ref": "mail"])
    }

    func testRejectsPartialPathAndUntrustedHost() throws {
        XCTAssertThrowsError(try UniversalLink(
            url: try XCTUnwrap(URL(string: "https://evil.example/products/sku-42")),
            allowedHosts: ["example.com"]
        ))
        XCTAssertThrowsError(try UniversalLink(
            url: try XCTUnwrap(URL(string: "https://example.com/products#fragment")),
            allowedHosts: ["example.com"]
        ))
    }

    func testRejectsInvalidLinkSecurityAndQueryContracts() throws {
        let cases: [(String, UniversalLinkError)] = [
            ("http://example.com/products", .unsupportedScheme),
            ("https://user:password@example.com/products", .credentialsAreNotAllowed),
            ("https://example.com:444/products", .unsupportedPort),
            ("https://example.com/products/%2F", .invalidPathEncoding),
            ("https://example.com/products?ref=one&ref=two", .duplicateQueryItem("ref")),
            ("https://example.com/products?ref", .missingQueryValue("ref"))
        ]

        for (string, expectedError) in cases {
            XCTAssertThrowsError(try UniversalLink(
                url: try XCTUnwrap(URL(string: string)),
                allowedHosts: ["example.com"]
            )) { error in
                XCTAssertEqual(error as? UniversalLinkError, expectedError)
            }
        }
    }

    @MainActor
    func testModuleRouteCarriesFeatureIdentityAndParameters() {
        let route = ModuleRoute(moduleID: "products", routeID: "detail", parameters: ["id": "sku-42"])
        XCTAssertEqual(route.moduleID, "products")
        XCTAssertEqual(route.parameters["id"], "sku-42")
    }

    @MainActor
    func testRegistryResolvesRoutesFromDifferentFeatureModules() throws {
        let registry = ModuleRouteRegistry(modules: [contentModule, navigationModule])

        let article = try registry.resolve(link("https://example.com/articles/42?presentation=push"))
        XCTAssertEqual(article.route.moduleID, "content")
        XCTAssertEqual(article.route.parameters["id"], "42")
        XCTAssertEqual(article.presentation, .push)

        let settings = try registry.resolve(link("https://example.com/settings?presentation=sheet"))
        XCTAssertEqual(settings.route.moduleID, "navigation")
        XCTAssertEqual(settings.presentation, .sheet)
    }

    @MainActor
    func testRegistryRejectsMissingOrUnsupportedPresentation() throws {
        let registry = ModuleRouteRegistry(modules: [contentModule])
        XCTAssertThrowsError(try registry.resolve(link("https://example.com/articles/42")))
        XCTAssertThrowsError(try registry.resolve(link("https://example.com/articles/42?presentation=modal")))
    }

    @MainActor
    func testRegistryRejectsInvalidModuleConfiguration() throws {
        let duplicateRegistry = ModuleRouteRegistry(modules: [contentModule, contentModule])
        XCTAssertThrowsError(try duplicateRegistry.resolve(link("https://example.com/articles/42?presentation=push"))) { error in
            XCTAssertEqual(error as? ModuleRouteRegistryError, .duplicateModuleID("content"))
        }

        let mismatchedModule = RouteModule(id: "content") { _ in
            ModuleRoute(moduleID: "navigation", routeID: "settings")
        } destination: { _ in AnyView(EmptyView()) }
        let mismatchRegistry = ModuleRouteRegistry(modules: [mismatchedModule])
        XCTAssertThrowsError(try mismatchRegistry.resolve(link("https://example.com/articles/42?presentation=push"))) { error in
            XCTAssertEqual(
                error as? ModuleRouteRegistryError,
                .routeModuleMismatch(expected: "content", actual: "navigation")
            )
        }

        let missingDestinationModule = RouteModule(id: "content") { _ in
            ModuleRoute(moduleID: "content", routeID: "detail")
        } destination: { _ in nil }
        let missingDestinationRegistry = ModuleRouteRegistry(modules: [missingDestinationModule])
        XCTAssertThrowsError(try missingDestinationRegistry.resolve(link("https://example.com/articles/42?presentation=push"))) { error in
            XCTAssertEqual(
                error as? ModuleRouteRegistryError,
                .unavailableDestination(moduleID: "content", routeID: "detail")
            )
        }
    }

    @MainActor
    func testRegistryAllowsTabRoutesWithoutDestinations() throws {
        let tabModule = RouteModule(id: "navigation") { _ in
            ModuleRoute(moduleID: "navigation", routeID: "favorites")
        } destination: { _ in nil }
        let registry = ModuleRouteRegistry(modules: [tabModule])

        let resolved = try registry.resolve(link("https://example.com/favorites?presentation=tab"))
        XCTAssertEqual(resolved.route.routeID, "favorites")
        XCTAssertEqual(resolved.presentation, .tab)
    }

    @MainActor
    func testRoutePolicyEnforcesContractAndAccessGovernance() throws {
        let route = ModuleRoute(moduleID: "content", routeID: "detail")
        let presentation = ResolvedModuleRoute(route: route, presentation: .push)
        let unversioned = try link("https://example.com/articles/42?presentation=push")

        let strictPolicy = ModuleRoutePolicy(
            acceptedContractVersions: ["1"],
            allowsUnversionedLinks: false
        )
        XCTAssertThrowsError(try strictPolicy.validate(unversioned, presentation: presentation)) { error in
            XCTAssertEqual(error as? ModuleRoutePolicyError, .missingContractVersion(queryItem: "version"))
        }

        let unsupportedVersion = try link("https://example.com/articles/42?presentation=push&version=2")
        XCTAssertThrowsError(try strictPolicy.validate(unsupportedVersion, presentation: presentation)) { error in
            XCTAssertEqual(error as? ModuleRoutePolicyError, .unsupportedContractVersion("2"))
        }

        let disabledPolicy = ModuleRoutePolicy(isModuleEnabled: { _ in false })
        XCTAssertThrowsError(try disabledPolicy.validate(unversioned, presentation: presentation)) { error in
            XCTAssertEqual(error as? ModuleRoutePolicyError, .moduleDisabled("content"))
        }

        let unauthorizedPolicy = ModuleRoutePolicy(isAuthorized: { _, _ in false })
        XCTAssertThrowsError(try unauthorizedPolicy.validate(unversioned, presentation: presentation)) { error in
            XCTAssertEqual(
                error as? ModuleRoutePolicyError,
                .unauthorized(moduleID: "content", routeID: "detail")
            )
        }
    }

    func testRemotePolicyDecodesWithMissingFields() throws {
        let policy = try JSONDecoder().decode(
            ModuleRouteRemotePolicy.self, from: Data(#"{"disabledModuleIDs":["checkout"]}"#.utf8)
        )
        XCTAssertEqual(policy, ModuleRouteRemotePolicy(disabledModuleIDs: ["checkout"]))
        XCTAssertEqual(
            try JSONDecoder().decode(ModuleRouteRemotePolicy.self, from: Data("{}".utf8)),
            ModuleRouteRemotePolicy()
        )
    }

    @MainActor
    func testRemotePolicyDisablesOneRoute() throws {
        let registry = ModuleRouteRegistry(modules: [contentModule, navigationModule])
        let article = try link("https://example.com/articles/42?presentation=push")
        let presentation = try registry.resolve(article)
        let store = ModuleRoutePolicyStore()
        XCTAssertTrue(store.isAvailable(presentation.route))

        let id = presentation.route.policyID
        store.replaceRemotePolicy(with: ModuleRouteRemotePolicy(disabledRoutes: [id]))
        XCTAssertFalse(store.isAvailable(presentation.route))
        XCTAssertTrue(store.isAvailable(ModuleRoute(moduleID: "content", routeID: "another")))
        XCTAssertThrowsError(try store.validate(article, presentation: presentation)) { error in
            XCTAssertEqual(error as? ModuleRoutePolicyError, .moduleDisabled(id))
        }
    }

    @MainActor
    func testRemotePolicyRedirectsOnceAndIgnoresUnusableTargets() throws {
        let registry = ModuleRouteRegistry(modules: [contentModule, navigationModule])
        let hosts: Set<String> = ["example.com"]
        let article = try registry.resolve(link("https://example.com/articles/42?presentation=push"))
        let store = ModuleRoutePolicyStore()
        func target(_ url: String) throws -> ResolvedModuleRoute? {
            store.replaceRemotePolicy(with: ModuleRouteRemotePolicy(
                disabledRoutes: [], redirects: [article.route.policyID: try XCTUnwrap(URL(string: url))]
            ))
            return store.redirected(from: article, registry: registry, allowedHosts: hosts)?.presentation
        }
        XCTAssertEqual(try target("https://example.com/settings?presentation=sheet")?.route.moduleID, "navigation")
        XCTAssertNil(try target("https://evil.example/settings?presentation=sheet"))
        XCTAssertNil(try target("https://example.com/unknown?presentation=push"))
        XCTAssertNil(try target("https://example.com/articles/42?presentation=push"))
    }

    @MainActor
    func testRemotePolicyStoreSupportsCircuitBreakingAndModuleFlags() throws {
        let route = ModuleRoute(moduleID: "content", routeID: "article")
        let presentation = ResolvedModuleRoute(route: route, presentation: .push)
        let versionedLink = try link("https://example.com/articles/42?presentation=push&version=1")
        let store = ModuleRoutePolicyStore(
            localPolicy: ModuleRoutePolicy(
                acceptedContractVersions: ["1"],
                allowsUnversionedLinks: false
            ),
            remotePolicy: ModuleRouteRemotePolicy(disabledModuleIDs: ["content"])
        )

        XCTAssertThrowsError(try store.validate(versionedLink, presentation: presentation)) { error in
            XCTAssertEqual(error as? ModuleRoutePolicyError, .moduleDisabled("content"))
        }

        store.replaceRemotePolicy(with: ModuleRouteRemotePolicy(isCircuitBreakerOpen: true))
        XCTAssertThrowsError(try store.validate(versionedLink, presentation: presentation)) { error in
            XCTAssertEqual(error as? ModuleRoutePolicyError, .routingSuspended)
        }

        store.replaceRemotePolicy(with: ModuleRouteRemotePolicy(allowedPresentationStyles: [.sheet]))
        XCTAssertThrowsError(try store.validate(versionedLink, presentation: presentation)) { error in
            XCTAssertEqual(error as? ModuleRoutePolicyError, .presentationNotAllowed(.push))
        }

        let remotePolicy = ModuleRouteRemotePolicy(
            isCircuitBreakerOpen: true,
            acceptedContractVersions: ["1"],
            allowsUnversionedLinks: false,
            disabledModuleIDs: ["navigation"],
            enabledModuleIDs: ["content"],
            allowedPresentationStyles: [.push]
        )
        let decoded = try JSONDecoder().decode(
            ModuleRouteRemotePolicy.self,
            from: JSONEncoder().encode(remotePolicy)
        )
        XCTAssertEqual(decoded, remotePolicy)
    }

    @MainActor
    func testObservabilityFansOutPrivacySafeEvents() {
        let observer = RouteObserver()
        let observability = ModuleRouteObservability(observers: [observer])
        let event = ModuleRouteEvent(
            traceID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            timestamp: Date(timeIntervalSince1970: 0),
            outcome: .discarded,
            host: "example.com",
            moduleID: "content",
            routeID: "article",
            presentation: .push,
            failureCode: "policy.routing_suspended"
        )

        observability.record(event)
        XCTAssertEqual(observer.events, [event])
        XCTAssertNil(event.failureDescription)
    }

    @MainActor
    func testModuleRouterAppliesEveryPresentationStyle() {
        let router = ModuleRouter()
        let route = ModuleRoute(moduleID: "content", routeID: "article")

        router.apply(ResolvedModuleRoute(route: route, presentation: .push))
        XCTAssertEqual(router.path, [route])

        router.apply(ResolvedModuleRoute(route: route, presentation: .push))
        XCTAssertEqual(router.path, [route])

        router.apply(ResolvedModuleRoute(route: route, presentation: .tab))
        XCTAssertEqual(router.selectedTab, route)
        XCTAssertTrue(router.path.isEmpty)

        router.apply(ResolvedModuleRoute(route: route, presentation: .sheet))
        XCTAssertEqual(router.sheet, route)
        router.apply(ResolvedModuleRoute(route: route, presentation: .fullScreenCover))
        XCTAssertNil(router.sheet)
        XCTAssertEqual(router.fullScreenCover, route)
        router.apply(ResolvedModuleRoute(route: route, presentation: .push))
        XCTAssertNil(router.fullScreenCover)
        XCTAssertEqual(router.path, [route])
    }

    @MainActor
    func testStackedPolicyPresentsModalRoutesOverEachOtherAndPushesInsideTheTopOne() {
        let router = ModuleRouter(modalPolicy: .stacked)
        let lesson = ModuleRoute(moduleID: "study", routeID: "lesson")
        let paywall = ModuleRoute(moduleID: "store", routeID: "paywall")
        let detail = ModuleRoute(moduleID: "study", routeID: "detail")
        let home = ModuleRoute(moduleID: "navigation", routeID: "home")

        router.apply(ResolvedModuleRoute(route: lesson, presentation: .fullScreenCover))
        router.apply(ResolvedModuleRoute(route: paywall, presentation: .sheet))
        XCTAssertEqual(router.modalLayers.map(\.presentation.route), [lesson, paywall])
        XCTAssertEqual(router.sheet, paywall)

        // The same modal route requested again is not presented twice.
        router.apply(ResolvedModuleRoute(route: paywall, presentation: .sheet))
        XCTAssertEqual(router.modalLayers.count, 2)

        router.apply(ResolvedModuleRoute(route: detail, presentation: .push))
        router.apply(ResolvedModuleRoute(route: detail, presentation: .push))
        XCTAssertEqual(router.modalLayers.last?.path, [detail])
        XCTAssertTrue(router.path.isEmpty)

        router.dismissModal()
        XCTAssertEqual(router.modalLayers.map(\.presentation.route), [lesson])
        XCTAssertEqual(router.fullScreenCover, lesson)

        router.apply(ResolvedModuleRoute(route: paywall, presentation: .sheet))
        router.dismissModal(id: router.modalLayers[0].id)
        XCTAssertTrue(router.modalLayers.isEmpty)

        router.apply(ResolvedModuleRoute(route: detail, presentation: .push))
        XCTAssertEqual(router.path, [detail])

        router.apply(ResolvedModuleRoute(route: lesson, presentation: .sheet))
        router.apply(ResolvedModuleRoute(route: home, presentation: .tab))
        XCTAssertTrue(router.modalLayers.isEmpty)
        XCTAssertEqual(router.selectedTab, home)
        XCTAssertTrue(router.path.isEmpty)
    }

    @MainActor
    func testSinglePolicyKeepsOneModalRoute() {
        let router = ModuleRouter()
        let first = ModuleRoute(moduleID: "study", routeID: "lesson")
        let second = ModuleRoute(moduleID: "store", routeID: "paywall")

        router.apply(ResolvedModuleRoute(route: first, presentation: .sheet))
        router.apply(ResolvedModuleRoute(route: second, presentation: .sheet))
        XCTAssertEqual(router.modalLayers.map(\.presentation.route), [second])

        router.dismissAllModals()
        XCTAssertNil(router.modalPresentation)
    }

    @MainActor
    func testCoordinatorExecutesConcurrentRequestsByPriorityThenArrivalOrder() async throws {
        let router = ModuleRouter()
        let coordinator = ModuleRouteCoordinator(
            router: router,
            registry: ModuleRouteRegistry(modules: [contentModule]),
            allowedHosts: ["example.com"],
            configuration: ModuleRouteCoordinatorConfiguration(transitionDelay: .zero)
        )

        _ = coordinator.route(URL(string: "https://example.com/articles/background?presentation=push")!, priority: .background)
        _ = coordinator.route(URL(string: "https://example.com/articles/tap?presentation=push")!, priority: .userInitiated)
        _ = coordinator.route(URL(string: "https://example.com/articles/link?presentation=push")!, priority: .external)
        _ = coordinator.route(URL(string: "https://example.com/articles/critical?presentation=push")!, priority: .critical)

        await waitForCoordinatorToBecomeIdle(coordinator)

        XCTAssertEqual(router.path.map { $0.parameters["id"] }, ["critical", "link", "tap", "background"])
        XCTAssertEqual(coordinator.pendingRequestCount, 0)
    }

    @MainActor
    func testCoordinatorMergesDuplicatesAndEvictsLowerPriorityRequestsWhenFull() async throws {
        let router = ModuleRouter()
        var events: [ModuleRouteEvent] = []
        let coordinator = ModuleRouteCoordinator(
            router: router,
            registry: ModuleRouteRegistry(modules: [contentModule]),
            allowedHosts: ["example.com"],
            configuration: ModuleRouteCoordinatorConfiguration(maximumPendingRequests: 1, transitionDelay: .zero),
            onEvent: { events.append($0) }
        )
        let background = URL(string: "https://example.com/articles/background?presentation=push")!

        _ = coordinator.route(background, priority: .background)
        _ = coordinator.route(background, priority: .background)
        XCTAssertEqual(coordinator.pendingRequestCount, 1)
        _ = coordinator.route(
            URL(string: "https://example.com/articles/critical?presentation=push")!,
            priority: .critical
        )

        await waitForCoordinatorToBecomeIdle(coordinator)

        XCTAssertEqual(router.path.map { $0.parameters["id"] }, ["critical"])
        XCTAssertTrue(events.contains { $0.failureCode == "queue.duplicate_merged" })
        XCTAssertTrue(events.contains { $0.failureCode == "queue.full" })
    }

    @MainActor
    func testCoordinatorDiscardsExpiredRequests() throws {
        var failures: [Error] = []
        let coordinator = ModuleRouteCoordinator(
            router: ModuleRouter(),
            registry: ModuleRouteRegistry(modules: [contentModule]),
            allowedHosts: ["example.com"],
            onFailure: { _, error in failures.append(error) }
        )

        _ = coordinator.route(
            URL(string: "https://example.com/articles/old?presentation=push")!,
            expiresAt: Date().addingTimeInterval(-1)
        )

        XCTAssertEqual(failures.first as? ModuleRouteCoordinatorError, .requestExpired)
    }

    @MainActor
    func testCoordinatorHandsUnsupportedWebsitePathsToSystemAction() {
        var events: [ModuleRouteEvent] = []
        let router = ModuleRouter()
        let coordinator = ModuleRouteCoordinator(
            router: router,
            registry: ModuleRouteRegistry(modules: [contentModule]),
            allowedHosts: ["example.com"],
            onEvent: { events.append($0) }
        )

        // Legal / marketing pages share the app host but are not deep links.
        // OpenURLAction.Result is not Equatable; assert via observability events.
        _ = coordinator.route(URL(string: "https://example.com/privacy")!)

        XCTAssertTrue(router.path.isEmpty)
        XCTAssertTrue(events.contains {
            $0.outcome == .systemAction && $0.failureCode == "link.unsupported_route"
        })
        XCTAssertFalse(events.contains { $0.outcome == .discarded })
    }

    @MainActor
    private var contentModule: RouteModule {
        RouteModule(id: "content") { link in
            guard link.pathComponents.count == 2, link.pathComponents[0] == "articles" else { return nil }
            return ModuleRoute(moduleID: "content", routeID: "article", parameters: ["id": link.pathComponents[1]])
        } destination: { _ in AnyView(EmptyView()) }
    }

    @MainActor
    private var navigationModule: RouteModule {
        RouteModule(id: "navigation") { link in
            guard link.pathComponents == ["settings"] else { return nil }
            return ModuleRoute(moduleID: "navigation", routeID: "settings")
        } destination: { _ in AnyView(EmptyView()) }
    }

    private func link(_ string: String) throws -> UniversalLink {
        try UniversalLink(url: try XCTUnwrap(URL(string: string)), allowedHosts: ["example.com"])
    }

    @MainActor
    private func waitForCoordinatorToBecomeIdle(_ coordinator: ModuleRouteCoordinator) async {
        for _ in 0..<100 {
            if coordinator.pendingRequestCount == 0 {
                await Task.yield()
                return
            }
            await Task.yield()
        }
        XCTFail("The route coordinator did not drain its queue.")
    }

    @MainActor
    private final class RouteObserver: ModuleRouteObserving {
        var events: [ModuleRouteEvent] = []

        func record(_ event: ModuleRouteEvent) {
            events.append(event)
        }
    }
}
