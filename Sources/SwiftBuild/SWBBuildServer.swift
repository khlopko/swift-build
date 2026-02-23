//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift open source project
//
// Copyright (c) 2025 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See http://swift.org/LICENSE.txt for license information
// See http://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//
#if !os(iOS)
import BuildServerProtocol
public import LanguageServerProtocol
public import LanguageServerProtocolTransport
public import ToolsProtocolsSwiftExtensions
import SWBProtocol
import SWBUtil
import Foundation

/// Wraps a `SWBBuildServiceSession` to expose Build Server Protocol functionality.
public actor SWBBuildServer: QueueBasedMessageHandler {
    public struct BehaviorOptions: Sendable {
        public var autoPrepareBeforeSourceKitOptions: Bool
        public var deduplicateBuildLogNotifications: Bool

        public init(
            autoPrepareBeforeSourceKitOptions: Bool = false,
            deduplicateBuildLogNotifications: Bool = false
        ) {
            self.autoPrepareBeforeSourceKitOptions = autoPrepareBeforeSourceKitOptions
            self.deduplicateBuildLogNotifications = deduplicateBuildLogNotifications
        }
    }

    /// The session used for underlying build system functionality.
    private let session: SWBBuildServiceSession
    enum PIFSource {
        // PIF should be loaded from the container at the given path
        case container(String)
        // PIF will be transferred to the session externally
        case session
    }
    /// The source of PIF describing the workspace for this build server.
    private let pifSource: PIFSource
    /// The build request representing preparation.
    private let buildRequest: SWBBuildRequest
    /// Embedded behavior toggles for optional server features.
    private let behaviorOptions: BehaviorOptions
    /// The currently planned build description used to fulfill requests.
    private var buildDescriptionID: SWBBuildDescriptionID? = nil
    /// Tracks targets that have already been prepared since the last invalidation.
    private var preparedTargets: Set<BuildTargetIdentifier> = []
    /// Cached BSP target metadata snapshots used by embedded behaviors and diagnostics.
    private var cachedBuildTargetsByID: [String: BuildServerProtocol.BuildTarget] = [:]
    /// Cached BSP source file lists by target identifier.
    private var cachedSourceFilePathsByTargetID: [String: [String]] = [:]
    /// Deduplicates identical consecutive build log notifications.
    private var lastBuildLogFingerprint: String? = nil

    private var indexStorePath: String? {
        buildRequest.parameters.arenaInfo?.indexDataStoreFolderPath.map {
            Path($0).dirname.join("index-store").str
        }
    }
    private var indexDatabasePath: String? {
        buildRequest.parameters.arenaInfo?.indexDataStoreFolderPath
    }

    public let messageHandlingHelper = QueueBasedMessageHandlerHelper(
        signpostLoggingCategory: "build-server-message-handling",
        createLoggingScope: false
    )
    public let messageHandlingQueue = AsyncQueue<BuildServerMessageDependencyTracker>()
    /// Used to serialize workspace loading.
    private let workspaceLoadingQueue = AsyncQueue<Serial>()
    /// Used to serialize preparation builds, which cannot run concurrently.
    private let preparationQueue = AsyncQueue<Serial>()
    /// Connection used to send messages to the client of the build server (an LSP or higher-level BSP implementation).
    private let connectionToClient: any Connection

    /// Represents the lifetime of the build server implementation..
    enum ServerState: CustomStringConvertible {
        case waitingForInitializeRequest
        case waitingForInitializedNotification
        case running
        case shutdown

        var description: String {
            switch self {
            case .waitingForInitializeRequest:
                "waiting for initialization request"
            case .waitingForInitializedNotification:
                "waiting for initialization notification"
            case .running:
                "running"
            case .shutdown:
                "shutdown"
            }
        }
    }
    var state: ServerState = .waitingForInitializeRequest
    /// Allows customization of server exit behavior.
    var exitHandler: (Int) async -> Void

    public static let sessionPIFURI = DocumentURI(.init(string: "swift-build://session-pif")!)

    public init(session: SWBBuildServiceSession, containerPath: String, buildRequest: SWBBuildRequest, connectionToClient: any Connection, exitHandler: @escaping (Int) async -> Void) {
        self.init(
            session: session,
            containerPath: containerPath,
            buildRequest: buildRequest,
            behaviorOptions: BehaviorOptions(),
            connectionToClient: connectionToClient,
            exitHandler: exitHandler
        )
    }

    public init(
        session: SWBBuildServiceSession,
        containerPath: String,
        buildRequest: SWBBuildRequest,
        behaviorOptions: BehaviorOptions,
        connectionToClient: any Connection,
        exitHandler: @escaping (Int) async -> Void
    ) {
        self.init(
            session: session,
            pifSource: .container(containerPath),
            buildRequest: buildRequest,
            behaviorOptions: behaviorOptions,
            connectionToClient: connectionToClient,
            exitHandler: exitHandler
        )
    }

    public init(session: SWBBuildServiceSession, buildRequest: SWBBuildRequest, connectionToClient: any Connection, exitHandler: @escaping (Int) async -> Void) {
        self.init(
            session: session,
            buildRequest: buildRequest,
            behaviorOptions: BehaviorOptions(),
            connectionToClient: connectionToClient,
            exitHandler: exitHandler
        )
    }

    public init(
        session: SWBBuildServiceSession,
        buildRequest: SWBBuildRequest,
        behaviorOptions: BehaviorOptions,
        connectionToClient: any Connection,
        exitHandler: @escaping (Int) async -> Void
    ) {
        self.init(
            session: session,
            pifSource: .session,
            buildRequest: buildRequest,
            behaviorOptions: behaviorOptions,
            connectionToClient: connectionToClient,
            exitHandler: exitHandler
        )
    }

    private init(
        session: SWBBuildServiceSession,
        pifSource: PIFSource,
        buildRequest: SWBBuildRequest,
        behaviorOptions: BehaviorOptions,
        connectionToClient: any Connection,
        exitHandler: @escaping (Int) async -> Void
    ) {
        self.session = session
        self.pifSource = pifSource
        self.buildRequest = Self.preparationRequest(for: buildRequest)
        self.behaviorOptions = behaviorOptions
        self.connectionToClient = connectionToClient
        self.exitHandler = exitHandler
    }

    /// Derive a request suitable from preparation from one suitable for a normal build.
    private static func preparationRequest(for buildRequest: SWBBuildRequest) -> SWBBuildRequest {
        var updatedBuildRequest = buildRequest
        updatedBuildRequest.buildCommand = .prepareForIndexing(
            buildOnlyTheseTargets: nil,
            enableIndexBuildArena: true
        )
        updatedBuildRequest.enableIndexBuildArena = true
        updatedBuildRequest.continueBuildingAfterErrors = true

        updatedBuildRequest.parameters.action = "indexbuild"
        var overridesTable = buildRequest.parameters.overrides.commandLine ?? SWBSettingsTable()
        overridesTable.set(value: "YES", for: "ONLY_ACTIVE_ARCH")
        updatedBuildRequest.parameters.overrides.commandLine = overridesTable
        for targetIndex in updatedBuildRequest.configuredTargets.indices {
            updatedBuildRequest.configuredTargets[targetIndex].parameters?.action = "indexbuild"
            var overridesTable = updatedBuildRequest.configuredTargets[targetIndex].parameters?.overrides.commandLine ?? SWBSettingsTable()
            overridesTable.set(value: "YES", for: "ONLY_ACTIVE_ARCH")
            updatedBuildRequest.configuredTargets[targetIndex].parameters?.overrides.commandLine = overridesTable
        }

        return updatedBuildRequest
    }

    public func handle(notification: some NotificationType) async {
        switch notification {
        case is OnBuildExitNotification:
            clearEmbeddedCaches()
            if state == .shutdown {
                await exitHandler(0)
            } else {
                await exitHandler(1)
            }
        case is OnBuildInitializedNotification:
            guard state == .waitingForInitializedNotification else {
                logToClient(.error, "Build initialized notification received while the build server is \(state.description)")
                break
            }
            clearEmbeddedCaches()
            state = .running
        case let notification as OnWatchedFilesDidChangeNotification:
            if state != .running {
                logToClient(.error, "Watched files changed notification received while the build server is \(state.description)")
            }
            clearPreparedTargetCache()
            for change in notification.changes {
                switch pifSource {
                case .container(let containerPath):
                    if change.uri == DocumentURI(.init(filePath: containerPath)) {
                        scheduleRegeneratingBuildDescription()
                        return
                    }
                case .session:
                    if change.uri == Self.sessionPIFURI {
                        scheduleRegeneratingBuildDescription()
                        return
                    }
                }
            }
        default:
            logToClient(.error, "Unknown notification type received")
            break
        }
    }

    public func handle<Request: RequestType>(
        request: Request,
        id: RequestID,
        reply: @Sendable @escaping (LSPResult<Request.Response>) -> Void
    ) async {
        let request = RequestAndReply(request, reply: reply)
        if !(request.params is InitializeBuildRequest) {
            let state = self.state
            guard state == .running else {
                await request.reply { throw ResponseError.unknown("Request received while the build server is \(state.description)") }
                return
            }
        }
        switch request {
        case let request as RequestAndReply<BuildShutdownRequest>:
            await request.reply { await shutdown() }
        case let request as RequestAndReply<BuildTargetPrepareRequest>:
            await request.reply { try await prepare(request: request.params) }
        case let request as RequestAndReply<BuildTargetSourcesRequest>:
            await request.reply { try await buildTargetSources(request: request.params) }
        case let request as RequestAndReply<InitializeBuildRequest>:
            await request.reply { try await self.initialize(request: request.params) }
        case let request as RequestAndReply<TextDocumentSourceKitOptionsRequest>:
            await request.reply { try await sourceKitOptions(request: request.params) }
        case let request as RequestAndReply<WorkspaceBuildTargetsRequest>:
            await request.reply { try await buildTargets(request: request.params) }
        case let request as RequestAndReply<WorkspaceWaitForBuildSystemUpdatesRequest>:
            await request.reply { await waitForBuildSystemUpdates(request: request.params) }
        default:
            await request.reply { throw ResponseError.methodNotFound(Request.method) }
        }
    }

    private func initialize(request: InitializeBuildRequest) throws -> InitializeBuildResponse {
        guard state == .waitingForInitializeRequest else {
            throw ResponseError.unknown("Received initialization request while the build server is \(state)")
        }
        state = .waitingForInitializedNotification
        scheduleRegeneratingBuildDescription()
        return InitializeBuildResponse(
            displayName: "Swift Build Server (Session: \(session.uid))",
            version: "",
            bspVersion: "2.2.0",
            capabilities: BuildServerCapabilities(),
            dataKind: .sourceKit,
            data: SourceKitInitializeBuildResponseData(
                indexDatabasePath: indexDatabasePath,
                indexStorePath: indexStorePath,
                outputPathsProvider: true,
                prepareProvider: true,
                sourceKitOptionsProvider: true,
                watchers: []
            ).encodeToLSPAny()
        )
    }

    private func shutdown() -> LanguageServerProtocol.VoidResponse {
        clearEmbeddedCaches()
        state = .shutdown
        return VoidResponse()
    }

    private func waitForBuildSystemUpdates(request: WorkspaceWaitForBuildSystemUpdatesRequest) async -> LanguageServerProtocol.VoidResponse {
        await workspaceLoadingQueue.async {}.valuePropagatingCancellation
        return VoidResponse()
    }

    private func waitForBuildDescriptionIfNeeded() async {
        guard buildDescriptionID == nil else {
            return
        }
        await workspaceLoadingQueue.async {}.valuePropagatingCancellation
    }

    private func clearPreparedTargetCache() {
        preparedTargets.removeAll()
    }

    private func clearEmbeddedCaches() {
        preparedTargets.removeAll()
        cachedBuildTargetsByID.removeAll()
        cachedSourceFilePathsByTargetID.removeAll()
        lastBuildLogFingerprint = nil
    }

    private func isPrepared(target: BuildTargetIdentifier) -> Bool {
        preparedTargets.contains(target)
    }

    private func markPrepared(targets: [BuildTargetIdentifier]) {
        preparedTargets.formUnion(targets)
    }

    private func scheduleRegeneratingBuildDescription() {
        workspaceLoadingQueue.async {
            do {
                try await self.logTaskToClient(name: "Generating build description") { log in
                    switch self.pifSource {
                    case .container(let containerPath):
                        try await self.session.loadWorkspace(containerPath: containerPath)
                    case .session:
                        break
                    }
                    try await self.session.setSystemInfo(.default())
                    let buildDescriptionOperation = try await self.session.createBuildOperationForBuildDescriptionOnly(
                        request: self.buildRequest,
                        delegate: PlanningOperationDelegate()
                    )
                    var buildDescriptionID: BuildDescriptionID?
                    for try await event in try await buildDescriptionOperation.start() {
                        guard case .reportBuildDescription(let info) = event else {
                            continue
                        }
                        guard buildDescriptionID == nil else {
                            throw ResponseError.unknown("Unexpectedly reported multiple build descriptions")
                        }
                        buildDescriptionID = BuildDescriptionID(info.buildDescriptionID)
                    }
                    guard let buildDescriptionID else {
                        throw ResponseError.unknown("Failed to get build description ID")
                    }
                    self.buildDescriptionID = SWBBuildDescriptionID(buildDescriptionID)
                    self.connectionToClient.send(OnBuildTargetDidChangeNotification(changes: nil))
                }
            } catch {
                self.logToClient(.error, "Error generating build description: \(error)")
            }
        }
    }

    private func buildTargets(request: WorkspaceBuildTargetsRequest) async throws -> WorkspaceBuildTargetsResponse {
        func logBuildTargets(_ message: String) {
            let formattedMessage = "[workspace/buildTargets] \(message)"
            logToClient(.log, formattedMessage)
            appendDebugLogLineToFile(formattedMessage)
        }

        func logBuildTargetsDump(_ label: String, _ value: some Any) {
            let dump = String(reflecting: value)
            if dump.isEmpty {
                logBuildTargets("\(label): <empty>")
                return
            }
            for line in dump.split(separator: "\n", omittingEmptySubsequences: false) {
                logBuildTargets("\(label): \(line)")
            }
        }

        func variantSignature(for configuredTargetRawGUID: String) -> String {
            guard let range = configuredTargetRawGUID.range(of: "-SDKROOT:") else {
                return "<none>"
            }
            return String(configuredTargetRawGUID[range.upperBound...])
        }

        func variantPreferenceRank(_ variantSignature: String) -> Int {
            let preferredPrefixes = [
                "iphoneos:",
                "iphonesimulator:",
                "macosx:SDK_VARIANT:macos:",
                "macosx:SDK_VARIANT:iosmac:",
                "xros:",
                "xrsimulator:",
            ]
            return preferredPrefixes.firstIndex(where: { variantSignature.hasPrefix($0) }) ?? preferredPrefixes.count
        }

        func isPreferredRepresentative(_ lhs: SWBConfiguredTargetInfo, than rhs: SWBConfiguredTargetInfo) -> Bool {
            let lhsVariantSignature = variantSignature(for: lhs.identifier.rawGUID)
            let rhsVariantSignature = variantSignature(for: rhs.identifier.rawGUID)
            let lhsRank = variantPreferenceRank(lhsVariantSignature)
            let rhsRank = variantPreferenceRank(rhsVariantSignature)
            if lhsRank != rhsRank {
                return lhsRank < rhsRank
            }
            if lhsVariantSignature != rhsVariantSignature {
                return lhsVariantSignature < rhsVariantSignature
            }
            return lhs.identifier.rawGUID < rhs.identifier.rawGUID
        }

        func isPackageProductTargetGUID(_ targetGUID: String) -> Bool {
            targetGUID.hasPrefix("PACKAGE-PRODUCT:")
        }

        func shouldIncludeAsBSPDependency(_ dependency: SWBConfiguredTargetIdentifier) -> Bool {
            // Keep the BSP graph focused on target-level relationships.
            // Package resource nodes (e.g. PACKAGE-RESOURCE:GRDB) are implementation details.
            !dependency.targetGUID.rawValue.hasPrefix("PACKAGE-RESOURCE:")
        }

        func shouldIncludeAsBSPTarget(_ targetInfo: SWBConfiguredTargetInfo) -> Bool {
            let targetGUID = targetInfo.identifier.targetGUID.rawValue

            if targetGUID.hasPrefix("PACKAGE-PRODUCT:") || targetGUID.hasPrefix("PACKAGE-RESOURCE:") {
                return false
            }

            let name = targetInfo.name
            if name.hasSuffix("UITests") || name.hasSuffix("Tests") {
                return false
            }

            return true
        }

        func baseNonDynamicPackageTargetGUID(for targetGUID: String) -> String? {
            let prefix = "PACKAGE-TARGET:"
            guard targetGUID.hasPrefix(prefix) else {
                return nil
            }

            let body = String(targetGUID.dropFirst(prefix.count))
            let dynamicSuffix = "-dynamic"
            guard body.hasSuffix(dynamicSuffix) else {
                return nil
            }

            let bodyWithoutDynamicSuffix = String(body.dropLast(dynamicSuffix.count))
            guard let hashSeparatorIndex = bodyWithoutDynamicSuffix.lastIndex(of: "-") else {
                return nil
            }

            let hashSegmentStart = bodyWithoutDynamicSuffix.index(after: hashSeparatorIndex)
            let hashSegment = bodyWithoutDynamicSuffix[hashSegmentStart...]
            guard !hashSegment.isEmpty else {
                return nil
            }
            guard hashSegment.allSatisfy({ character in
                character.isHexDigit
            }) else {
                return nil
            }

            let baseBody = bodyWithoutDynamicSuffix[..<hashSeparatorIndex]
            guard !baseBody.isEmpty else {
                return nil
            }

            return prefix + baseBody
        }

        func removeDynamicPackageTargetDuplicates(
            from selectedTargets: [SWBConfiguredTargetInfo]
        ) -> [SWBConfiguredTargetInfo] {
            let selectedTargetKeys = Set(selectedTargets.map { targetInfo in
                "\(targetInfo.identifier.targetGUID.rawValue)||\(variantSignature(for: targetInfo.identifier.rawGUID))"
            })

            var droppedSummaries: [String] = []
            let filteredTargets = selectedTargets.filter { targetInfo in
                let targetGUID = targetInfo.identifier.targetGUID.rawValue
                guard let baseTargetGUID = baseNonDynamicPackageTargetGUID(for: targetGUID) else {
                    return true
                }

                let targetVariantSignature = variantSignature(for: targetInfo.identifier.rawGUID)
                let baseKey = "\(baseTargetGUID)||\(targetVariantSignature)"
                guard selectedTargetKeys.contains(baseKey) else {
                    return true
                }

                droppedSummaries.append(
                    "drop configuredTargetGUID=\(targetInfo.identifier.rawGUID) targetGUID=\(targetGUID) baseTargetGUID=\(baseTargetGUID) variantSignature=\(targetVariantSignature)"
                )
                return false
            }

            if !droppedSummaries.isEmpty {
                logBuildTargets(
                    "filtered dynamic package target duplicates: dropped=\(droppedSummaries.count) details=\(droppedSummaries.sorted())"
                )
            }

            return filteredTargets
        }

        if buildDescriptionID == nil {
            logBuildTargets("buildDescriptionID missing; waiting for build system updates")
            await waitForBuildDescriptionIfNeeded()
        }

        guard let buildDescriptionID else {
            throw ResponseError.unknown("No build description")
        }

        logBuildTargets("request received")
        logBuildTargetsDump("request", request)
        logBuildTargetsDump("buildRequest.buildCommand", buildRequest.buildCommand)
        logBuildTargetsDump("buildDescriptionID", buildDescriptionID)

        var configuredTargets = try await session.configuredTargets(
            buildDescription: buildDescriptionID,
            buildRequest: buildRequest
        )
        logBuildTargets("configured targets fetched: count=\(configuredTargets.count)")

        for (index, targetInfo) in configuredTargets.enumerated() {
            let dependencySummary = targetInfo.dependencies.map {
                "\($0.rawGUID) (targetGUID=\($0.targetGUID.rawValue))"
            }
            let targetVariantSignature = variantSignature(for: targetInfo.identifier.rawGUID)
            logBuildTargets(
                "configured[\(index)] name=\(targetInfo.name) configuredTargetGUID=\(targetInfo.identifier.rawGUID) targetGUID=\(targetInfo.identifier.targetGUID.rawValue) deps.count=\(targetInfo.dependencies.count)"
            )
            logBuildTargets("configured[\(index)] variantSignature=\(targetVariantSignature)")
            logBuildTargets("configured[\(index)] toolchain=\(targetInfo.toolchain?.pathString ?? "<nil>")")
            logBuildTargets("configured[\(index)] deps=\(dependencySummary)")
            logBuildTargetsDump("configured[\(index)] raw", targetInfo)
        }

        func displayNameForBackfilledTargetGUID(_ targetGUID: String) -> String {
            if let name = targetGUID.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                .last,
                !name.isEmpty
            {
                return String(name)
            }
            return targetGUID
        }

        func logConfiguredTargetGroups(_ configuredTargets: [SWBConfiguredTargetInfo]) {
            let configuredTargetsByTargetGUID = Dictionary(grouping: configuredTargets) { targetInfo in
                targetInfo.identifier.targetGUID.rawValue
            }
            logBuildTargets("configured targetGUID groups: count=\(configuredTargetsByTargetGUID.count)")
            for targetGUID in configuredTargetsByTargetGUID.keys.sorted() {
                guard let variants = configuredTargetsByTargetGUID[targetGUID] else {
                    continue
                }
                let names = Set(variants.map(\.name)).sorted()
                let variantSummaries = variants
                    .map { targetInfo in
                        "configuredTargetGUID=\(targetInfo.identifier.rawGUID), variantSignature=\(variantSignature(for: targetInfo.identifier.rawGUID))"
                    }
                    .sorted()
                logBuildTargets(
                    "configured-group targetGUID=\(targetGUID) names=\(names) variants.count=\(variants.count)"
                )
                logBuildTargets("configured-group targetGUID=\(targetGUID) variants=\(variantSummaries)")
            }
        }

        var configuredTargetsByTargetGUID = Dictionary(grouping: configuredTargets) { targetInfo in
            targetInfo.identifier.targetGUID.rawValue
        }
        var configuredTargetsByRawGUID = Dictionary(
            uniqueKeysWithValues: configuredTargets.map { ($0.identifier.rawGUID, $0) }
        )
        var configuredTargetsByTargetGUIDAndVariant = Dictionary(grouping: configuredTargets) { targetInfo in
            "\(targetInfo.identifier.targetGUID.rawValue)||\(variantSignature(for: targetInfo.identifier.rawGUID))"
        }
        var inferredConfiguredDependenciesBySourceRawGUID = [String: Set<SWBConfiguredTargetIdentifier>]()
        logConfiguredTargetGroups(configuredTargets)

        let graphSeedTargetGUIDs = configuredTargetsByTargetGUID.keys.sorted().map(SWBTargetGUID.init(rawValue:))
        logBuildTargets(
            "computing dependency graph: seeds.count=\(graphSeedTargetGUIDs.count), includeImplicitDependencies=\(buildRequest.useImplicitDependencies), dependencyScope=\(buildRequest.dependencyScope.rawValue), buildParameters.action=\(buildRequest.parameters.action ?? "<nil>")"
        )
        do {
            let dependencyGraph = try await session.computeDependencyGraph(
                targetGUIDs: graphSeedTargetGUIDs,
                buildParameters: buildRequest.parameters,
                includeImplicitDependencies: buildRequest.useImplicitDependencies,
                dependencyScope: buildRequest.dependencyScope
            )
            logBuildTargets("dependency graph computed: adjacencySources.count=\(dependencyGraph.count)")

            let dependencyGraphByTargetGUID = Dictionary(
                uniqueKeysWithValues: dependencyGraph.map { source, dependencies in
                    (source.rawValue, dependencies.map(\.rawValue))
                }
            )
            let dedupedDependencyGraphByTargetGUID = Dictionary(
                uniqueKeysWithValues: dependencyGraphByTargetGUID.map { sourceTargetGUID, dependencies in
                    (sourceTargetGUID, Array(Set(dependencies)).sorted())
                }
            )
            let graphTargetGUIDs = Set(dependencyGraphByTargetGUID.keys)
                .union(dedupedDependencyGraphByTargetGUID.values.flatMap { $0 })
            let missingPackageTargetGUIDs = graphTargetGUIDs
                .filter { targetGUID in
                    targetGUID.hasPrefix("PACKAGE-TARGET:")
                        && configuredTargetsByTargetGUID[targetGUID] == nil
                }
                .sorted()

            if !missingPackageTargetGUIDs.isEmpty {
                logBuildTargets(
                    "backfilling configured targets for missing package target GUIDs: \(missingPackageTargetGUIDs)"
                )
                do {
                    let selectedConfiguredTargetIdentifiers = try await session.selectConfiguredTargetsForIndex(
                        targets: missingPackageTargetGUIDs.map(SWBTargetGUID.init(rawValue:)),
                        buildDescription: buildDescriptionID,
                        buildRequest: buildRequest
                    )

                    let existingRawGUIDs = Set(configuredTargetsByRawGUID.keys)
                    let newConfiguredTargets = selectedConfiguredTargetIdentifiers
                        .filter { !existingRawGUIDs.contains($0.rawGUID) }
                        .map { identifier in
                            SWBConfiguredTargetInfo(
                                identifier: identifier,
                                name: displayNameForBackfilledTargetGUID(identifier.targetGUID.rawValue),
                                dependencies: [],
                                toolchain: nil,
                                artifactInfo: nil
                            )
                        }

                    if newConfiguredTargets.isEmpty {
                        logBuildTargets(
                            "backfill returned no new configured targets for missing package target GUIDs"
                        )
                    } else {
                        configuredTargets.append(contentsOf: newConfiguredTargets)
                        configuredTargetsByTargetGUID = Dictionary(grouping: configuredTargets) { targetInfo in
                            targetInfo.identifier.targetGUID.rawValue
                        }
                        configuredTargetsByRawGUID = Dictionary(
                            uniqueKeysWithValues: configuredTargets.map { ($0.identifier.rawGUID, $0) }
                        )
                        configuredTargetsByTargetGUIDAndVariant = Dictionary(grouping: configuredTargets) { targetInfo in
                            "\(targetInfo.identifier.targetGUID.rawValue)||\(variantSignature(for: targetInfo.identifier.rawGUID))"
                        }
                        let addedSummaries = newConfiguredTargets
                            .map { targetInfo in
                                "configuredTargetGUID=\(targetInfo.identifier.rawGUID), targetGUID=\(targetInfo.identifier.targetGUID.rawValue), name=\(targetInfo.name)"
                            }
                            .sorted()
                        logBuildTargets(
                            "backfilled configured targets count=\(newConfiguredTargets.count) details=\(addedSummaries)"
                        )
                        logConfiguredTargetGroups(configuredTargets)
                    }
                } catch {
                    logBuildTargets(
                        "backfill selectConfiguredTargetsForIndex failed for missing package target GUIDs: \(error)"
                    )
                }
            }

            let graphSourceGUIDs = dependencyGraphByTargetGUID.keys.sorted()

            for sourceTargetGUID in graphSourceGUIDs {
                let dependencyTargetGUIDs = (dependencyGraphByTargetGUID[sourceTargetGUID] ?? []).sorted()
                let sourceVariants = configuredTargetsByTargetGUID[sourceTargetGUID] ?? []
                let sourceNames = Set(sourceVariants.map(\.name)).sorted()
                let sourceVariantSignatures = Set(sourceVariants.map { variantSignature(for: $0.identifier.rawGUID) }).sorted()

                logBuildTargets(
                    "graph[source] targetGUID=\(sourceTargetGUID) names=\(sourceNames) configuredVariants.count=\(sourceVariants.count) variantSignatures=\(sourceVariantSignatures) deps.count=\(dependencyTargetGUIDs.count)"
                )
                logBuildTargets("graph[source] targetGUID=\(sourceTargetGUID) deps.targetGUIDs=\(dependencyTargetGUIDs)")

                for dependencyTargetGUID in dependencyTargetGUIDs {
                    let dependencyVariants = configuredTargetsByTargetGUID[dependencyTargetGUID] ?? []
                    let dependencyNames = Set(dependencyVariants.map(\.name)).sorted()
                    let dependencyVariantSignatures = Set(dependencyVariants.map { variantSignature(for: $0.identifier.rawGUID) }).sorted()

                    logBuildTargets(
                        "graph[edge] \(sourceTargetGUID) -> \(dependencyTargetGUID) depNames=\(dependencyNames) depConfiguredVariants.count=\(dependencyVariants.count) depVariantSignatures=\(dependencyVariantSignatures)"
                    )

                    for sourceVariant in sourceVariants.sorted(by: { $0.identifier.rawGUID < $1.identifier.rawGUID }) {
                        let sourceVariantSignature = variantSignature(for: sourceVariant.identifier.rawGUID)
                        let sameVariantCandidateKey = "\(dependencyTargetGUID)||\(sourceVariantSignature)"
                        let sameVariantCandidates = (configuredTargetsByTargetGUIDAndVariant[sameVariantCandidateKey] ?? [])
                            .map { candidate in
                                "configuredTargetGUID=\(candidate.identifier.rawGUID), name=\(candidate.name)"
                            }
                            .sorted()

                        logBuildTargets(
                            "graph[map] sourceConfiguredTargetGUID=\(sourceVariant.identifier.rawGUID) sourceVariantSignature=\(sourceVariantSignature) depTargetGUID=\(dependencyTargetGUID) sameVariantConfiguredCandidates=\(sameVariantCandidates)"
                        )
                    }
                }
            }

            let graphEdgeCount = dependencyGraphByTargetGUID.values.reduce(0) { partialResult, dependencies in
                partialResult + dependencies.count
            }
            logBuildTargets("dependency graph summary: sources.count=\(dependencyGraphByTargetGUID.count), edges.count=\(graphEdgeCount)")

            let dedupedGraphEdgeCount = dedupedDependencyGraphByTargetGUID.values.reduce(0) { partialResult, dependencies in
                partialResult + dependencies.count
            }
            logBuildTargets("dependency graph deduped summary: sources.count=\(dedupedDependencyGraphByTargetGUID.count), uniqueEdges.count=\(dedupedGraphEdgeCount)")

            for (index, sourceTargetInfo) in configuredTargets.enumerated() {
                let sourceConfiguredTargetGUID = sourceTargetInfo.identifier.rawGUID
                let sourceTargetGUID = sourceTargetInfo.identifier.targetGUID.rawValue
                let sourceVariantSignature = variantSignature(for: sourceConfiguredTargetGUID)
                let actualConfiguredDependencyRawGUIDs = Set(sourceTargetInfo.dependencies.map(\.rawGUID))
                let directGraphDependencyTargetGUIDs = dedupedDependencyGraphByTargetGUID[sourceTargetGUID] ?? []

                if directGraphDependencyTargetGUIDs.isEmpty && actualConfiguredDependencyRawGUIDs.isEmpty {
                    continue
                }

                var packageProductExpansions = [String: [String]]()
                var inferredReasonByConfiguredTargetGUID = [String: Set<String>]()

                func addConfiguredCandidates(for targetGUID: String, reason: String) {
                    let key = "\(targetGUID)||\(sourceVariantSignature)"
                    for candidate in configuredTargetsByTargetGUIDAndVariant[key] ?? [] {
                        inferredReasonByConfiguredTargetGUID[candidate.identifier.rawGUID, default: []].insert(reason)
                    }
                }

                for dependencyTargetGUID in directGraphDependencyTargetGUIDs {
                    addConfiguredCandidates(
                        for: dependencyTargetGUID,
                        reason: "direct targetGUID=\(dependencyTargetGUID)"
                    )

                    guard isPackageProductTargetGUID(dependencyTargetGUID) else {
                        continue
                    }

                    let expandedTargetGUIDs = dedupedDependencyGraphByTargetGUID[dependencyTargetGUID] ?? []
                    packageProductExpansions[dependencyTargetGUID] = expandedTargetGUIDs
                    for expandedTargetGUID in expandedTargetGUIDs {
                        addConfiguredCandidates(
                            for: expandedTargetGUID,
                            reason: "via packageProduct=\(dependencyTargetGUID) -> \(expandedTargetGUID)"
                        )
                    }
                }

                let inferredConfiguredDependencyRawGUIDs = inferredReasonByConfiguredTargetGUID.keys.sorted()
                let inferredAdditionalConfiguredDependencyRawGUIDs = inferredConfiguredDependencyRawGUIDs.filter {
                    !actualConfiguredDependencyRawGUIDs.contains($0)
                }
                inferredConfiguredDependenciesBySourceRawGUID[sourceConfiguredTargetGUID] = Set(
                    inferredConfiguredDependencyRawGUIDs.compactMap { configuredTargetsByRawGUID[$0]?.identifier }
                )

                let inferredAdditionalDetails = inferredAdditionalConfiguredDependencyRawGUIDs.map { configuredTargetGUID in
                    let candidateName = configuredTargetsByRawGUID[configuredTargetGUID]?.name ?? "<unknown>"
                    let reasons = Array(inferredReasonByConfiguredTargetGUID[configuredTargetGUID] ?? []).sorted()
                    return "configuredTargetGUID=\(configuredTargetGUID), name=\(candidateName), reasons=\(reasons)"
                }

                let packageProductExpansionSummaries = packageProductExpansions.keys.sorted().map { packageProductTargetGUID in
                    "\(packageProductTargetGUID) -> \(packageProductExpansions[packageProductTargetGUID] ?? [])"
                }

                logBuildTargets(
                    "inferred[\(index)] source name=\(sourceTargetInfo.name) configuredTargetGUID=\(sourceConfiguredTargetGUID) targetGUID=\(sourceTargetGUID) variantSignature=\(sourceVariantSignature)"
                )
                logBuildTargets(
                    "inferred[\(index)] actualConfiguredDeps=\(Array(actualConfiguredDependencyRawGUIDs).sorted())"
                )
                logBuildTargets(
                    "inferred[\(index)] directGraphTargetGUIDs=\(directGraphDependencyTargetGUIDs)"
                )
                if !packageProductExpansionSummaries.isEmpty {
                    logBuildTargets(
                        "inferred[\(index)] packageProductExpansions=\(packageProductExpansionSummaries)"
                    )
                }
                logBuildTargets(
                    "inferred[\(index)] inferredConfiguredDeps=\(inferredConfiguredDependencyRawGUIDs)"
                )
                logBuildTargets(
                    "inferred[\(index)] inferredAdditionalConfiguredDeps=\(inferredAdditionalConfiguredDependencyRawGUIDs)"
                )
                if !inferredAdditionalDetails.isEmpty {
                    logBuildTargets(
                        "inferred[\(index)] inferredAdditionalDetails=\(inferredAdditionalDetails)"
                    )
                }
            }
        } catch {
            logBuildTargets("dependency graph compute failed: \(error)")
        }

        let selectedConfiguredTargetsByTargetGUID = configuredTargetsByTargetGUID.compactMapValues { variants in
            variants.min { lhs, rhs in
                isPreferredRepresentative(lhs, than: rhs)
            }
        }
        let selectedConfiguredTargetsAll = selectedConfiguredTargetsByTargetGUID.values.sorted {
            $0.identifier.rawGUID < $1.identifier.rawGUID
        }
        let selectedConfiguredTargetsPreDedup = selectedConfiguredTargetsAll.filter(shouldIncludeAsBSPTarget)
        let selectedConfiguredTargets = removeDynamicPackageTargetDuplicates(
            from: selectedConfiguredTargetsPreDedup
        )
        let selectedConfiguredTargetIdentifierByTargetGUID = Dictionary(
            uniqueKeysWithValues: selectedConfiguredTargets.map {
                ($0.identifier.targetGUID.rawValue, $0.identifier)
            }
        )
        logBuildTargets(
            "variant collapse summary: configuredTargets.count=\(configuredTargets.count), selectedTargets.count=\(selectedConfiguredTargetsAll.count), filteredTargets.count=\(selectedConfiguredTargetsPreDedup.count), finalTargets.count=\(selectedConfiguredTargets.count)"
        )
        for targetGUID in selectedConfiguredTargetsByTargetGUID.keys.sorted() {
            guard let selected = selectedConfiguredTargetsByTargetGUID[targetGUID] else {
                continue
            }
            let variantsCount = configuredTargetsByTargetGUID[targetGUID]?.count ?? 0
            let included = shouldIncludeAsBSPTarget(selected)
            logBuildTargets(
                "variant collapse selected targetGUID=\(targetGUID) configuredTargetGUID=\(selected.identifier.rawGUID) name=\(selected.name) variantSignature=\(variantSignature(for: selected.identifier.rawGUID)) variants.count=\(variantsCount) included=\(included)"
            )
        }

        let targets = try await selectedConfiguredTargets.asyncMap { targetInfo in
            let mergedDependencies = Set(targetInfo.dependencies)
                .union(inferredConfiguredDependenciesBySourceRawGUID[targetInfo.identifier.rawGUID] ?? [])
            let mergedDependenciesSorted = mergedDependencies
                .filter(shouldIncludeAsBSPDependency)
                .compactMap { dependency in
                    selectedConfiguredTargetIdentifierByTargetGUID[dependency.targetGUID.rawValue]
                }
                .reduce(into: Set<SWBConfiguredTargetIdentifier>()) { partialResult, dependency in
                    partialResult.insert(dependency)
                }
                .sorted { lhs, rhs in
                    lhs.rawGUID < rhs.rawGUID
                }
            let tags = try await session.evaluateMacroAsStringList(
                "BUILD_SERVER_PROTOCOL_TARGET_TAGS",
                level: .target(targetInfo.identifier.targetGUID.rawValue),
                buildParameters: buildRequest.parameters,
                overrides: nil
            ).filter {
                !$0.isEmpty
            }.map {
                BuildTargetTag(rawValue: $0)
            }
            let toolchain: DocumentURI? =
            if let toolchain = targetInfo.toolchain {
                DocumentURI(filePath: toolchain.pathString, isDirectory: true)
            } else {
                nil
            }

            return BuildTarget(
                id: try BuildTargetIdentifier(configuredTargetIdentifier: targetInfo.identifier),
                displayName: targetInfo.name,
                baseDirectory: nil,
                tags: tags,
                capabilities: BuildTargetCapabilities(),
                languageIds: [.c, .cpp, .objective_c, .objective_cpp, .swift],
                dependencies: try mergedDependenciesSorted.map {
                    try BuildTargetIdentifier(configuredTargetIdentifier: $0)
                },
                dataKind: .sourceKit,
                data: SourceKitBuildTarget(toolchain: toolchain).encodeToLSPAny()
            )
        }

        for (index, target) in targets.enumerated() {
            let dependencyURIs = target.dependencies.map { String(describing: $0.uri) }
            logBuildTargets(
                "response[\(index)] id=\(target.id.uri) name=\(String(describing: target.displayName)) deps.count=\(dependencyURIs.count)"
            )
            logBuildTargets("response[\(index)] deps=\(dependencyURIs)")
            logBuildTargetsDump("response[\(index)] tags", target.tags)
            logBuildTargetsDump("response[\(index)] data", target.data as Any)
        }

        let dependencyEdgeCount = targets.reduce(0) { partialResult, target in
            partialResult + target.dependencies.count
        }
        logBuildTargets("response summary: targets.count=\(targets.count), dependencyEdges=\(dependencyEdgeCount)")

        cacheBuildTargets(targets)
        return WorkspaceBuildTargetsResponse(targets: targets)
    }

    private func buildTargetSources(request: BuildTargetSourcesRequest) async throws -> BuildTargetSourcesResponse {
        try await logTaskToClient(name: "Computing sources list") { _ in
            await self.waitForBuildDescriptionIfNeeded()
            guard let buildDescriptionID else {
                throw ResponseError.unknown("No build description")
            }
            let response = try await session.sources(
                of: request.targets.map { try $0.configuredTargetIdentifier },
                buildDescription: buildDescriptionID,
                buildRequest: buildRequest
            )
            let sourcesItems = try response.compactMap { (swbSourcesItem) -> SourcesItem? in
                let sources = swbSourcesItem.sourceFiles.map { sourceFile in
                    SourceItem(
                        uri: DocumentURI(URL(filePath: sourceFile.path.pathString)),
                        kind: .file,
                        // Should `generated` check if the file path is a descendant of OBJROOT/DERIVED_SOURCES_DIR?
                        // SourceKit-LSP doesn't use this currently.
                        generated: false,
                        dataKind: .sourceKit,
                        data: SourceKitSourceItemData(
                            language: Language(sourceFile.language),
                            outputPath: sourceFile.indexOutputPath
                        ).encodeToLSPAny()
                    )
                }
                return SourcesItem(
                    target: try BuildTargetIdentifier(configuredTargetIdentifier: swbSourcesItem.configuredTarget),
                    sources: sources
                )
            }
            self.cacheBuildTargetSources(sourcesItems)
            return BuildTargetSourcesResponse(items: sourcesItems)
        }
    }

    private func sourceKitOptions(request: TextDocumentSourceKitOptionsRequest) async throws -> TextDocumentSourceKitOptionsResponse? {
        try await logTaskToClient(name: "Computing compiler options") { _ in
            if self.behaviorOptions.autoPrepareBeforeSourceKitOptions {
                await self.autoPrepareTargetIfNeeded(request.target)
            }
            await self.waitForBuildDescriptionIfNeeded()
            guard let buildDescriptionID else {
                throw ResponseError.unknown("No build description")
            }
            guard let fileURL = request.textDocument.uri.fileURL else {
                throw ResponseError.unknown("Text document is not a file")
            }
            let configuredTargetIdentifier = try request.target.configuredTargetIdentifier
            logToClient(
                .log,
                """
                [sourceKitOptions] request file=\(fileURL.path) \
                configuredTargetGUID=\(configuredTargetIdentifier.rawGUID) \
                targetGUID=\(configuredTargetIdentifier.targetGUID.rawValue) \
                action=\(buildRequest.parameters.action ?? "<nil>") \
                dependencyScope=\(buildRequest.dependencyScope.rawValue) \
                activeArchitecture=\(buildRequest.parameters.activeArchitecture ?? "<nil>") \
                hasRunDestination=\(buildRequest.parameters.activeRunDestination != nil)
                """
            )
            let response = try await session.indexCompilerArguments(
                of: AbsolutePath(validating: fileURL.filePath.str),
                in: request.target.configuredTargetIdentifier,
                buildDescription: buildDescriptionID,
                buildRequest: buildRequest
            )
            await logSourceKitOptionsDiagnostics(
                request: request,
                fileURL: fileURL,
                buildDescriptionID: buildDescriptionID,
                compilerArguments: response
            )
            return TextDocumentSourceKitOptionsResponse(compilerArguments: response)
        }
    }

    private func autoPrepareTargetIfNeeded(_ target: BuildTargetIdentifier) async {
        guard isPrepared(target: target) == false else {
            return
        }

        do {
            _ = try await prepare(request: BuildTargetPrepareRequest(targets: [target]))
        } catch {
            logToClient(.error, "Auto-prepare failed for \(target): \(error)")
        }
    }

    private func cacheBuildTargets(_ targets: [BuildServerProtocol.BuildTarget]) {
        cachedBuildTargetsByID = Dictionary(
            uniqueKeysWithValues: targets.map { ($0.id.uri.stringValue, $0) }
        )
    }

    private func cacheBuildTargetSources(_ items: [SourcesItem]) {
        for item in items {
            cachedSourceFilePathsByTargetID[item.target.uri.stringValue] = item.sources.compactMap { source in
                guard source.kind == .file else {
                    return nil
                }
                return source.uri.fileURL?.standardizedFileURL.path()
            }
        }
    }

    private func logSourceKitOptionsDiagnostics(
        request: TextDocumentSourceKitOptionsRequest,
        fileURL: URL,
        buildDescriptionID: SWBBuildDescriptionID,
        compilerArguments: [String]
    ) async {
        func log(_ message: String) {
            logToClient(.log, "[sourceKitOptions] \(message)")
        }

        let argPaths = sourceKitCompilerPathDetails(compilerArguments)
        log(
            """
            response args.count=\(compilerArguments.count) \
            includes=\(argPaths.includePaths.count) frameworks=\(argPaths.frameworkPaths.count) \
            modulemaps=\(argPaths.moduleMapFiles.count) \
            paths=\(sourceKitCompilerPathsSummary(argPaths))
            """
        )

        do {
            let sourceConfiguredTarget = try request.target.configuredTargetIdentifier
            let configuredTargets = try await session.configuredTargets(
                buildDescription: buildDescriptionID,
                buildRequest: buildRequest
            )
            let configuredTargetsByRawGUID = Dictionary(
                uniqueKeysWithValues: configuredTargets.map { ($0.identifier.rawGUID, $0) }
            )
            let configuredTargetsByTargetGUID = Dictionary(grouping: configuredTargets) { targetInfo in
                targetInfo.identifier.targetGUID.rawValue
            }

            guard let sourceTargetInfo = configuredTargetsByRawGUID[sourceConfiguredTarget.rawGUID] else {
                log(
                    """
                    configured source target not found in configuredTargets \
                    rawGUID=\(sourceConfiguredTarget.rawGUID) targetGUID=\(sourceConfiguredTarget.targetGUID.rawValue) \
                    configuredTargets.count=\(configuredTargets.count) file=\(fileURL.path)
                    """
                )
                return
            }

            let sourceVariantSignature = variantSignature(forConfiguredTargetRawGUID: sourceTargetInfo.identifier.rawGUID)
            let directConfiguredDeps = sourceTargetInfo.dependencies
                .map { dep in "\(dep.targetGUID.rawValue)[\(dep.rawGUID)]" }
                .sorted()

            log(
                """
                configured source name=\(sourceTargetInfo.name) \
                rawGUID=\(sourceTargetInfo.identifier.rawGUID) \
                targetGUID=\(sourceTargetInfo.identifier.targetGUID.rawValue) \
                variantSignature=\(sourceVariantSignature) \
                configuredDeps=\(directConfiguredDeps)
                """
            )

            let dependencyGraph = try await session.computeDependencyGraph(
                targetGUIDs: [sourceTargetInfo.identifier.targetGUID],
                buildParameters: buildRequest.parameters,
                includeImplicitDependencies: buildRequest.useImplicitDependencies,
                dependencyScope: buildRequest.dependencyScope
            )

            let directGraphTargetGUIDs = (dependencyGraph[sourceTargetInfo.identifier.targetGUID] ?? [])
                .map(\.rawValue)
                .sorted()
            log("graph direct targetGUIDs=\(directGraphTargetGUIDs)")

            var packageProductExpansions: [String] = []
            var expandedPackageProductDeps = Set<String>()
            for depTargetGUID in directGraphTargetGUIDs where depTargetGUID.hasPrefix("PACKAGE-PRODUCT:") {
                let expanded = (dependencyGraph[SWBTargetGUID(rawValue: depTargetGUID)] ?? [])
                    .map(\.rawValue)
                    .sorted()
                if expanded.isEmpty == false {
                    packageProductExpansions.append("\(depTargetGUID) -> \(expanded)")
                    for expandedGUID in expanded {
                        expandedPackageProductDeps.insert(expandedGUID)
                    }
                }
            }
            if !packageProductExpansions.isEmpty {
                log("graph packageProductExpansions=\(packageProductExpansions)")
            }

            let relevantTargetGUIDs = Set(directGraphTargetGUIDs)
                .union(expandedPackageProductDeps)
                .filter { targetGUID in
                    targetGUID.hasPrefix("PACKAGE-PRODUCT:")
                        || targetGUID.hasPrefix("PACKAGE-TARGET:")
                        || targetGUID.hasPrefix("PACKAGE-RESOURCE:")
                }
                .sorted()

            let packageTargetDiagnostics = relevantTargetGUIDs.map { depTargetGUID -> String in
                let candidates = (configuredTargetsByTargetGUID[depTargetGUID] ?? [])
                    .sorted { lhs, rhs in
                        lhs.identifier.rawGUID < rhs.identifier.rawGUID
                    }
                let sameVariantCandidates = candidates.filter {
                    variantSignature(forConfiguredTargetRawGUID: $0.identifier.rawGUID) == sourceVariantSignature
                }
                let preferredCandidates = sameVariantCandidates.isEmpty ? candidates : sameVariantCandidates

                let candidateSummaries = preferredCandidates.map { candidate -> String in
                    let artifactInfo = candidate.artifactInfo.map {
                        "\($0.kind):\($0.path)"
                    } ?? "<nil>"
                    let artifactCovered = candidate.artifactInfo.map { artifact -> String in
                        let artifactPath = artifact.path
                        let artifactDir = URL(fileURLWithPath: artifactPath).deletingLastPathComponent().path
                        if compilerArguments.contains(artifactPath) {
                            return "artifactPath"
                        }
                        if argPaths.frameworkPaths.contains(artifactDir) {
                            return "frameworkDir"
                        }
                        if argPaths.includePaths.contains(artifactDir) {
                            return "includeDir"
                        }
                        return "none"
                    } ?? "n/a"
                    return """
                        \(candidate.name)[\(candidate.identifier.rawGUID)] \
                        variant=\(variantSignature(forConfiguredTargetRawGUID: candidate.identifier.rawGUID)) \
                        artifact=\(artifactInfo) covered=\(artifactCovered)
                        """
                }

                let packageProductAliasCandidates: [SWBConfiguredTargetInfo]
                if depTargetGUID.hasPrefix("PACKAGE-PRODUCT:") {
                    packageProductAliasCandidates = configuredTargets
                        .filter { candidate in
                            let candidateTargetGUID = candidate.identifier.targetGUID.rawValue
                            return candidateTargetGUID.hasPrefix(depTargetGUID + "-")
                        }
                        .sorted { lhs, rhs in
                            lhs.identifier.rawGUID < rhs.identifier.rawGUID
                        }
                } else {
                    packageProductAliasCandidates = []
                }
                let aliasCandidateSummaries = packageProductAliasCandidates.map { candidate in
                    let artifactInfo = candidate.artifactInfo.map {
                        "\($0.kind):\($0.path)"
                    } ?? "<nil>"
                    return """
                        \(candidate.name)[\(candidate.identifier.targetGUID.rawValue)] \
                        rawGUID=\(candidate.identifier.rawGUID) \
                        variant=\(variantSignature(forConfiguredTargetRawGUID: candidate.identifier.rawGUID)) \
                        artifact=\(artifactInfo)
                        """
                }

                return """
                    depTargetGUID=\(depTargetGUID) \
                    configuredVariants=\(candidates.count) \
                    sameVariant=\(sameVariantCandidates.count) \
                    candidates=\(candidateSummaries) \
                    aliasCandidates=\(aliasCandidateSummaries)
                    """
            }

            if !packageTargetDiagnostics.isEmpty {
                for diagnostic in packageTargetDiagnostics {
                    log(diagnostic)
                }
            }

            let packageModuleMapCoverage = argPaths.moduleMapFiles
                .filter { $0.localizedCaseInsensitiveContains("SourcePackages") }
                .sorted()
            if !packageModuleMapCoverage.isEmpty {
                log("source package modulemaps in args=\(packageModuleMapCoverage)")
            }
        } catch {
            log("diagnostics failed: \(error)")
        }
    }

    private func variantSignature(forConfiguredTargetRawGUID configuredTargetRawGUID: String) -> String {
        guard let range = configuredTargetRawGUID.range(of: "-SDKROOT:") else {
            return "<none>"
        }
        return String(configuredTargetRawGUID[range.upperBound...])
    }

    private struct SourceKitCompilerPathDetails {
        var includePaths: Set<String>
        var frameworkPaths: Set<String>
        var moduleMapFiles: Set<String>
    }

    private func sourceKitCompilerPathDetails(_ args: [String]) -> SourceKitCompilerPathDetails {
        var includePaths = Set<String>()
        var frameworkPaths = Set<String>()
        var moduleMapFiles = Set<String>()

        func recordCCArg(_ arg: String, nextArg: String?) {
            if arg == "-I", let nextArg {
                includePaths.insert(nextArg)
                return
            }
            if arg.hasPrefix("-I"), arg.count > 2 {
                includePaths.insert(String(arg.dropFirst(2)))
                return
            }
            if arg == "-F", let nextArg {
                frameworkPaths.insert(nextArg)
                return
            }
            if arg.hasPrefix("-F"), arg.count > 2 {
                frameworkPaths.insert(String(arg.dropFirst(2)))
                return
            }
            let moduleMapPrefix = "-fmodule-map-file="
            if arg.hasPrefix(moduleMapPrefix) {
                moduleMapFiles.insert(String(arg.dropFirst(moduleMapPrefix.count)))
                return
            }
            if arg == "-fmodule-map-file", let nextArg {
                moduleMapFiles.insert(nextArg)
            }
        }

        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg == "-Xcc", index + 1 < args.count {
                let ccArg = args[index + 1]
                let ccNextArg = index + 2 < args.count ? args[index + 2] : nil
                recordCCArg(ccArg, nextArg: ccNextArg)

                if (ccArg == "-I" || ccArg == "-F" || ccArg == "-fmodule-map-file"), index + 2 < args.count {
                    index += 3
                } else {
                    index += 2
                }
                continue
            }

            let nextArg = index + 1 < args.count ? args[index + 1] : nil
            recordCCArg(arg, nextArg: nextArg)
            if arg == "-I" || arg == "-F" || arg == "-fmodule-map-file" {
                index += 2
            } else {
                index += 1
            }
        }

        return SourceKitCompilerPathDetails(
            includePaths: includePaths,
            frameworkPaths: frameworkPaths,
            moduleMapFiles: moduleMapFiles
        )
    }

    private func sourceKitCompilerPathsSummary(_ details: SourceKitCompilerPathDetails, limit: Int = 8) -> String {
        func preview(_ values: Set<String>) -> String {
            let sorted = values.sorted()
            let head = sorted.prefix(limit)
            let suffix = sorted.count > limit ? ", ...(+\(sorted.count - limit) more)" : ""
            return "[\(head.joined(separator: ", "))\(suffix)]"
        }

        return """
            includes=\(preview(details.includePaths)) \
            frameworks=\(preview(details.frameworkPaths)) \
            modulemaps=\(preview(details.moduleMapFiles))
            """
    }

    private func prepare(request: BuildTargetPrepareRequest) async throws -> LanguageServerProtocol.VoidResponse {
        try await preparationQueue.asyncThrowing {
            var updatedBuildRequest = self.buildRequest
            let targetGUIDs = try request.targets.map {
                try $0.configuredTargetIdentifier.targetGUID.rawValue
            }
            updatedBuildRequest.buildCommand = .prepareForIndexing(
                buildOnlyTheseTargets: targetGUIDs,
                enableIndexBuildArena: true
            )
            let buildOperation = try await self.session.createBuildOperation(
                request: updatedBuildRequest,
                delegate: PlanningOperationDelegate()
            )
            try await self.logTaskToClient(name: "Preparing targets") { taskID in
                let events = try await buildOperation.start()
                await self.reportEventStream(events)
                await buildOperation.waitForCompletion()
            }
        }.valuePropagatingCancellation
        markPrepared(targets: request.targets)
        return VoidResponse()
    }

    private func reportEventStream(_ events: AsyncStream<SwiftBuildMessage>) async {
        for try await event in events {
            switch event {
            case .planningOperationStarted(_):
                logToClient(.log, "Planning Build", .begin(.init(title: "Planning Build")))
            case .planningOperationCompleted(_):
                logToClient(.info, "Build Planning Complete", .end(.init()))
            case .buildStarted(_):
                logToClient(.log, "Building", .begin(.init(title: "Building")))
            case .buildDiagnostic(let info):
                logToClient(.log, info.message, .report(.init()))
            case .buildCompleted(let info):
                switch info.result {
                case .ok:
                    logToClient(.log, "Build Complete", .end(.init()))
                case .failed:
                    logToClient(.log, "Build Failed", .end(.init()))
                case .cancelled:
                    logToClient(.log, "Build Cancelled", .end(.init()))
                case .aborted:
                    logToClient(.log, "Build Aborted", .end(.init()))
                }
            case .preparationComplete(_):
                logToClient(.log, "Build Preparation Complete", .end(.init()))
            case .didUpdateProgress(_):
                break
            case .taskStarted(let info):
                logToClient(.log, info.executionDescription, .begin(.init(title: info.executionDescription)))
            case .taskDiagnostic(let info):
                logToClient(.log, info.message, .report(.init()))
            case .taskComplete(_):
                break
            case .targetDiagnostic(let info):
                logToClient(.log, info.message, .report(.init()))
            case .diagnostic(let info):
                logToClient(.log, info.message, .report(.init()))
            case .backtraceFrame, .reportPathMap, .reportBuildDescription, .preparedForIndex, .buildOutput, .targetStarted, .targetComplete, .targetOutput, .targetUpToDate, .taskUpToDate, .taskOutput, .output:
                break
            }
        }
    }

    private func logToClient(_ kind: BuildServerProtocol.MessageType, _ message: String, _ structure: BuildServerProtocol.StructuredLogKind? = nil) {
        if behaviorOptions.deduplicateBuildLogNotifications {
            let fingerprint = "\(String(describing: kind))|\(message)"
            if lastBuildLogFingerprint == fingerprint {
                return
            }
            lastBuildLogFingerprint = fingerprint
        }
        connectionToClient.send(
            OnBuildLogMessageNotification(type: kind, message: "\(message)", structure: structure)
        )
    }

    private func appendDebugLogLineToFile(_ message: String) {
        let logURL = URL(fileURLWithPath: "/tmp/xcode-bsp/swift-build.log")
        let fileManager = FileManager.default
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let line = "\(timestamp) \(message)\n"
        let data = Data(line.utf8)

        do {
            try fileManager.createDirectory(
                at: logURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )

            if fileManager.fileExists(atPath: logURL.path) {
                let handle = try FileHandle(forWritingTo: logURL)
                defer {
                    try? handle.close()
                }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } else {
                try data.write(to: logURL)
            }
        } catch {
            connectionToClient.send(
                OnBuildLogMessageNotification(
                    type: .error,
                    message: "[workspace/buildTargets] Failed to append debug log file \(logURL.path): \(error)"
                )
            )
        }
    }

    private func logTaskToClient<T>(name: String, _ perform: (String) async throws -> T) async throws -> T {
        let taskID = UUID().uuidString
        logToClient(.log, name, .begin(.init(title: name)))
        defer {
            logToClient(.log, name, .end(.init()))
        }
        return try await perform(taskID)
    }
}

extension BuildTargetIdentifier {
    static let swiftBuildBuildServerTargetScheme = "swift-build"

    init(configuredTargetIdentifier: SWBConfiguredTargetIdentifier) throws {
        var components = URLComponents()
        components.scheme = Self.swiftBuildBuildServerTargetScheme
        components.host = "configured-target"
        components.queryItems = [
            URLQueryItem(name: "configuredTargetGUID", value: configuredTargetIdentifier.rawGUID),
            URLQueryItem(name: "targetGUID", value: configuredTargetIdentifier.targetGUID.rawValue),
        ]

        struct FailedToConvertSwiftBuildTargetToUrlError: Swift.Error, CustomStringConvertible {
            var configuredTargetIdentifier: SWBConfiguredTargetIdentifier

            var description: String {
                return "Failed to generate URL for configured target '\(configuredTargetIdentifier.rawGUID)'"
            }
        }

        guard let url = components.url else {
            throw FailedToConvertSwiftBuildTargetToUrlError(configuredTargetIdentifier: configuredTargetIdentifier)
        }

        self.init(uri: URI(url))
    }

    var isSwiftBuildBuildServerTargetID: Bool {
        uri.scheme == Self.swiftBuildBuildServerTargetScheme
    }

    var configuredTargetIdentifier: SWBConfiguredTargetIdentifier {
        get throws {
            struct InvalidTargetIdentifierError: Swift.Error, CustomStringConvertible {
                var target: BuildTargetIdentifier

                var description: String {
                    return "Invalid target identifier \(target)"
                }
            }
            guard let components = URLComponents(url: self.uri.arbitrarySchemeURL, resolvingAgainstBaseURL: false) else {
                throw InvalidTargetIdentifierError(target: self)
            }
            guard let configuredTargetGUID = components.queryItems?.last(where: { $0.name == "configuredTargetGUID" })?.value else {
                throw InvalidTargetIdentifierError(target: self)
            }
            guard let targetGUID = components.queryItems?.last(where: { $0.name == "targetGUID" })?.value else {
                throw InvalidTargetIdentifierError(target: self)
            }

            return SWBConfiguredTargetIdentifier(rawGUID: configuredTargetGUID, targetGUID: SWBTargetGUID(TargetGUID(rawValue: targetGUID)))
        }
    }
}

private final class PlanningOperationDelegate: SWBPlanningOperationDelegate, Sendable {
    func provisioningTaskInputs(targetGUID: String, provisioningSourceData: SWBProvisioningTaskInputsSourceData) async -> SWBProvisioningTaskInputs {
        return SWBProvisioningTaskInputs()
    }

    func executeExternalTool(commandLine: [String], workingDirectory: String?, environment: [String : String]) async throws -> SWBExternalToolResult {
        .deferred
    }
}

fileprivate extension Language {
  init?(_ language: SWBSourceLanguage?) {
    switch language {
    case nil: return nil
    case .c: self = .c
    case .cpp: self = .cpp
    case .metal: return nil
    case .objectiveC: self = .objective_c
    case .objectiveCpp: self = .objective_cpp
    case .swift: self = .swift
    }
  }
}
#endif
