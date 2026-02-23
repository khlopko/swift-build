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

import SWBBuildSystem
import SWBCore
import SWBProtocol
import SWBServiceCore
import SWBTaskConstruction
import SWBTaskExecution
import SWBUtil

// MARK: - Retrieve build description

/// Message that contains enough information to load a build description
private protocol BuildDescriptionMessage: SessionMessage {
    /// The ID of the build description from which to load the configured targets
    var buildDescriptionID: BuildDescriptionID { get }

    /// The build request that was used to generate the build description with the given ID.
    var request: BuildRequestMessagePayload { get }
}

extension BuildDescriptionConfiguredTargetsRequest: BuildDescriptionMessage {}
extension BuildDescriptionSelectConfiguredTargetsForIndexRequest: BuildDescriptionMessage {}
extension BuildDescriptionConfiguredTargetSourcesRequest: BuildDescriptionMessage {}
extension IndexBuildSettingsRequest: BuildDescriptionMessage {}

fileprivate extension Request {
    struct BuildDescriptionDoesNotExistError: Error {}

    func buildDescription(for message: some BuildDescriptionMessage) async throws -> BuildDescription {
        return try await buildRequestAndDescription(for: message).description
    }

    func buildRequestAndDescription(for message: some BuildDescriptionMessage) async throws -> (request: BuildRequest, description: BuildDescription) {
        let session = try self.session(for: message)
        guard let workspaceContext = session.workspaceContext else {
            throw MsgParserError.missingWorkspaceContext
        }
        let buildRequest = try BuildRequest(from: message.request, workspace: workspaceContext.workspace)
        let buildRequestContext = BuildRequestContext(workspaceContext: workspaceContext)
        let clientDelegate = ClientExchangeDelegate(request: self, session: session)
        let operation = IndexingOperation(workspace: workspaceContext.workspace)
        let buildDescription = try await session.buildDescriptionManager.getNewOrCachedBuildDescription(
            .cachedOnly(
                message.buildDescriptionID,
                request: buildRequest,
                buildRequestContext: buildRequestContext,
                workspaceContext: workspaceContext,
                retain: false
            ), clientDelegate: clientDelegate, constructionDelegate: operation
        )?.buildDescription

        guard let buildDescription else {
            throw BuildDescriptionDoesNotExistError()
        }
        return (buildRequest, buildDescription)
    }
}

// MARK: - Message handlers

struct BuildDescriptionConfiguredTargetsMsg: MessageHandler {
    /// Compute the toolchains that can handle all Swift and clang compilation tasks in the given target.
    private func toolchainIDs(in configuredTarget: ConfiguredTarget, of buildDescription: BuildDescription) -> [String]? {
        var toolchains: [String]?

        for task in buildDescription.taskStore.tasksForTarget(configuredTarget) {
            let targetToolchains: [String]? =
                switch task.payload {
                case let payload as SwiftTaskPayload: payload.indexingPayload.toolchains
                case let payload as ClangTaskPayload: payload.indexingPayload?.toolchains
                default: nil
                }
            guard let targetToolchains else {
                continue
            }
            if let unwrappedToolchains = toolchains {
                toolchains = unwrappedToolchains.filter { targetToolchains.contains($0) }
            } else {
                toolchains = targetToolchains
            }
        }

        return toolchains
    }

    func handle(request: Request, message: BuildDescriptionConfiguredTargetsRequest) async throws -> BuildDescriptionConfiguredTargetsResponse {
        let buildDescription = try await request.buildDescription(for: message)

        var configuredTargetIdentifiersByGUID: [String: ConfiguredTargetIdentifier] = [:]
        for configuredTarget in buildDescription.allConfiguredTargets {
            configuredTargetIdentifiersByGUID[configuredTarget.guid.stringValue] = ConfiguredTargetIdentifier(rawGUID: configuredTarget.guid.stringValue, targetGUID: TargetGUID(rawValue: configuredTarget.target.guid))
        }

        let dependencyRelationships = Dictionary(
            buildDescription.targetDependencies.map { (ConfiguredTarget.GUID(id: $0.target.guid), [$0]) },
            uniquingKeysWith: { $0 + $1 }
        )

        let session = try request.session(for: message)

        let targetInfos = buildDescription.allConfiguredTargets.map { configuredTarget in
            let toolchain: Path?
            if let toolchainID = toolchainIDs(in: configuredTarget, of: buildDescription)?.first {
                toolchain = session.core.toolchainRegistry.lookup(toolchainID)?.path
                if toolchain == nil {
                    log("Unable to find path for toolchain with identifier \(toolchainID)", isError: true)
                }
            } else {
                log("Unable to find toolchain for \(configuredTarget)", isError: true)
                toolchain = nil
            }

            let dependencyRelationships = dependencyRelationships[configuredTarget.guid]
            return BuildDescriptionConfiguredTargetsResponse.ConfiguredTargetInfo(
                identifier: ConfiguredTargetIdentifier(rawGUID: configuredTarget.guid.stringValue, targetGUID: TargetGUID(rawValue: configuredTarget.target.guid)),
                name: configuredTarget.target.name,
                dependencies: Set(dependencyRelationships?.flatMap(\.targetDependencies).compactMap { configuredTargetIdentifiersByGUID[$0.guid] } ?? []),
                toolchain: toolchain,
                artifactInfo: buildDescription.artifactInfoPerTarget[configuredTarget]
            )
        }
        return BuildDescriptionConfiguredTargetsResponse(configuredTargets: targetInfos)
    }
}

fileprivate extension SourceLanguage {
    init?(_ language: IndexingInfoLanguage?) {
        switch language {
        case nil: return nil
        case .c: self = .c
        case .cpp: self = .cpp
        case .metal: self = .metal
        case .objectiveC: self = .objectiveC
        case .objectiveCpp: self = .objectiveCpp
        case .swift: self = .swift
        }
    }
}

struct BuildDescriptionSelectConfiguredTargetsForIndexMsg: MessageHandler {
    private struct FailedToFindTargetForGUID: Error {
        var guid: String
    }

    private struct FailedToSelectConfiguredTarget: Error {
        var guid: String
    }

    func handle(request: Request, message: BuildDescriptionSelectConfiguredTargetsForIndexRequest) async throws -> BuildDescriptionSelectConfiguredTargetsForIndexResponse {
        let buildDescription = try await request.buildDescription(for: message)

        let session = try request.session(for: message)
        guard let workspaceContext = session.workspaceContext else { throw MsgParserError.missingWorkspaceContext }
        let buildRequest = try BuildRequest(from: message.request, workspace: workspaceContext.workspace)
        let buildRequestContext = BuildRequestContext(workspaceContext: workspaceContext)

        let uniqueTargets = OrderedSet(message.targets.map(\.rawValue))

        let targets: Dictionary<String, ConfiguredTarget?> = Dictionary(buildDescription.allConfiguredTargets.lazy.filter { uniqueTargets.contains($0.target.guid) }.map {
            ($0.target.guid, $0)
        }, uniquingKeysWith: {
            buildRequestContext.selectConfiguredTargetForIndex($0, $1, hasEnabledIndexBuildArena: buildRequest.enableIndexBuildArena, runDestination: message.request.parameters.activeRunDestination)
        })

        let configuredTargets = try uniqueTargets.map { target in
            guard let configuredTarget = targets[target] else {
                throw FailedToFindTargetForGUID(guid: target)
            }

            guard let configuredTarget else {
                throw FailedToSelectConfiguredTarget(guid: target)
            }

            return ConfiguredTargetIdentifier(
                rawGUID: configuredTarget.guid.stringValue,
                targetGUID: TargetGUID(rawValue: configuredTarget.target.guid)
            )
        }

        return BuildDescriptionSelectConfiguredTargetsForIndexResponse(configuredTargets: configuredTargets)
    }
}

struct BuildDescriptionConfiguredTargetSourcesMsg: MessageHandler {
    private struct UnknownConfiguredTargetIDError: Error, CustomStringConvertible {
        let configuredTarget: ConfiguredTargetIdentifier
        var description: String { "Unknown configured target: \(configuredTarget)" }
    }

    typealias SourceFileInfo = BuildDescriptionConfiguredTargetSourcesResponse.SourceFileInfo
    typealias ConfiguredTargetSourceFilesInfo = BuildDescriptionConfiguredTargetSourcesResponse.ConfiguredTargetSourceFilesInfo

    func handle(request: Request, message: BuildDescriptionConfiguredTargetSourcesRequest) async throws -> BuildDescriptionConfiguredTargetSourcesResponse {
        let buildDescription = try await request.buildDescription(for: message)

        let configuredTargetsByID = Dictionary(
            buildDescription.allConfiguredTargets.map { ($0.guid, $0) }
        ) { lhs, rhs in
            log("Found conflicting targets for the same ID: \(lhs.guid)", isError: true)
            return lhs
        }

        let indexingInfoInput = TaskGenerateIndexingInfoInput(requestedSourceFile: nil, outputPathOnly: true, enableIndexBuildArena: false)
        let sourcesItems = try message.configuredTargets.map { configuredTargetIdentifier in
            guard let target = configuredTargetsByID[ConfiguredTarget.GUID(id: configuredTargetIdentifier.rawGUID)] else {
                throw UnknownConfiguredTargetIDError(configuredTarget: configuredTargetIdentifier)
            }
            let sourceFiles = buildDescription.taskStore.tasksForTarget(target).flatMap { task in
                task.generateIndexingInfo(input: indexingInfoInput).compactMap { (entry) -> SourceFileInfo? in
                    return SourceFileInfo(
                        path: entry.path,
                        language: SourceLanguage(entry.indexingInfo.language),
                        outputPath: entry.indexingInfo.indexOutputFile
                    )
                }
            }
            return ConfiguredTargetSourceFilesInfo(configuredTarget: configuredTargetIdentifier, sourceFiles: sourceFiles)
        }
        return BuildDescriptionConfiguredTargetSourcesResponse(targetSourceFileInfos: sourcesItems)
    }
}

struct IndexBuildSettingsMsg: MessageHandler {
    private struct AmbiguousIndexingInfoError: Error, CustomStringConvertible {
        var description: String { "Found multiple indexing informations for the same source file" }
    }

    private struct FailedToGetCompilerArgumentsError: Error {}

    private typealias CompilerSearchPaths = (includePaths: Set<String>, frameworkPaths: Set<String>)

    func handle(request: Request, message: IndexBuildSettingsRequest) async throws -> IndexBuildSettingsResponse {
        let (buildRequest, buildDescription) = try await request.buildRequestAndDescription(for: message)

        let configuredTarget = buildDescription.allConfiguredTargets.filter { $0.guid.stringValue == message.configuredTarget.rawGUID }.only

        let indexingInfoInput = TaskGenerateIndexingInfoInput(
            requestedSourceFile: message.file,
            outputPathOnly: false,
            enableIndexBuildArena: buildRequest.enableIndexBuildArena
        )
        // First find all the tasks that declare the requested source file as an input file. This should narrow the list
        // of targets down significantly.
        let taskForSourceFile = buildDescription.taskStore.tasksForTarget(configuredTarget)
            .filter { $0.inputPaths.contains(message.file) }
        // Now get the indexing info for the targets that might be relevant and perform another check to ensure they
        // actually represent the requested source file.
        let indexingInfos =
            taskForSourceFile
            .flatMap { $0.generateIndexingInfo(input: indexingInfoInput) }
            .filter({ $0.path == message.file })
        guard let indexingInfo = indexingInfos.only else {
            throw AmbiguousIndexingInfoError()
        }
        guard let compilerArguments = indexingInfo.indexingInfo.compilerArguments else {
            throw FailedToGetCompilerArgumentsError()
        }
        let augmentedCompilerArguments = augmentCompilerArgumentsWithDependencySearchPaths(
            compilerArguments,
            sourceConfiguredTarget: configuredTarget,
            buildDescription: buildDescription,
            buildRequest: buildRequest
        )
        return IndexBuildSettingsResponse(compilerArguments: augmentedCompilerArguments)
    }

    private func augmentCompilerArgumentsWithDependencySearchPaths(
        _ compilerArguments: [String],
        sourceConfiguredTarget: ConfiguredTarget?,
        buildDescription: BuildDescription,
        buildRequest: BuildRequest
    ) -> [String] {
        guard let sourceConfiguredTarget else {
            return compilerArguments
        }

        let dependencySearchPaths = dependencySearchPaths(
            for: sourceConfiguredTarget,
            buildDescription: buildDescription,
            buildRequest: buildRequest
        )
        guard dependencySearchPaths.includePaths.isEmpty == false
                || dependencySearchPaths.frameworkPaths.isEmpty == false
        else {
            return compilerArguments
        }

        let existingSearchPaths = compilerSearchPaths(from: compilerArguments)
        var existingIncludePaths = existingSearchPaths.includePaths
        var existingFrameworkPaths = existingSearchPaths.frameworkPaths
        var augmentedCompilerArguments = compilerArguments

        for frameworkPath in dependencySearchPaths.frameworkPaths where existingFrameworkPaths.contains(frameworkPath) == false {
            existingFrameworkPaths.insert(frameworkPath)
            augmentedCompilerArguments.append("-F")
            augmentedCompilerArguments.append(frameworkPath)
        }

        for includePath in dependencySearchPaths.includePaths where existingIncludePaths.contains(includePath) == false {
            existingIncludePaths.insert(includePath)
            augmentedCompilerArguments.append("-I")
            augmentedCompilerArguments.append(includePath)
        }

        return augmentedCompilerArguments
    }

    private func dependencySearchPaths(
        for sourceConfiguredTarget: ConfiguredTarget,
        buildDescription: BuildDescription,
        buildRequest: BuildRequest
    ) -> (includePaths: [String], frameworkPaths: [String]) {
        let configuredTargetsByGUID = Dictionary(
            uniqueKeysWithValues: buildDescription.allConfiguredTargets.map { ($0.guid, $0) }
        )
        let dependencyRelationships = Dictionary(
            buildDescription.targetDependencies.map { (ConfiguredTarget.GUID(id: $0.target.guid), [$0]) },
            uniquingKeysWith: { $0 + $1 }
        )

        var visited = Set<ConfiguredTarget.GUID>([sourceConfiguredTarget.guid])
        var dependencyGUIDQueue: [ConfiguredTarget.GUID] = []
        var queueIndex = 0

        func enqueueDependencies(of configuredTargetGUID: ConfiguredTarget.GUID) {
            let directDependencyGUIDs = (dependencyRelationships[configuredTargetGUID] ?? [])
                .flatMap(\.targetDependencies)
                .map { ConfiguredTarget.GUID(id: $0.guid) }

            for dependencyGUID in directDependencyGUIDs where visited.contains(dependencyGUID) == false {
                visited.insert(dependencyGUID)
                dependencyGUIDQueue.append(dependencyGUID)
            }
        }

        enqueueDependencies(of: sourceConfiguredTarget.guid)

        var includePaths = Set<String>()
        var frameworkPaths = Set<String>()

        while queueIndex < dependencyGUIDQueue.count {
            let dependencyGUID = dependencyGUIDQueue[queueIndex]
            queueIndex += 1
            enqueueDependencies(of: dependencyGUID)

            guard let dependencyConfiguredTarget = configuredTargetsByGUID[dependencyGUID] else {
                continue
            }

            if let artifactInfo = buildDescription.artifactInfoPerTarget[dependencyConfiguredTarget] {
                let searchPath = artifactInfo.path.dirname
                if localFS.exists(searchPath), localFS.isDirectory(searchPath) {
                    switch artifactInfo.kind {
                    case .framework:
                        frameworkPaths.insert(searchPath.str)
                    case .staticLibrary, .dynamicLibrary:
                        includePaths.insert(searchPath.str)
                    case .executable:
                        break
                    }
                }
            }

            appendPackageDependencyFallbackSearchPaths(
                for: dependencyConfiguredTarget,
                buildDescription: buildDescription,
                buildRequest: buildRequest,
                includePaths: &includePaths,
                frameworkPaths: &frameworkPaths
            )
        }

        return (includePaths: includePaths.sorted(), frameworkPaths: frameworkPaths.sorted())
    }

    private func appendPackageDependencyFallbackSearchPaths(
        for dependencyConfiguredTarget: ConfiguredTarget,
        buildDescription: BuildDescription,
        buildRequest: BuildRequest,
        includePaths: inout Set<String>,
        frameworkPaths: inout Set<String>
    ) {
        let dependencyTargetGUID = dependencyConfiguredTarget.target.guid
        guard dependencyTargetGUID.hasPrefix("PACKAGE-") else {
            return
        }

        let configurationName = buildRequest.parameters.packageConfigurationOverride
            ?? buildRequest.parameters.configuration

        for outputRootPath in buildDescription.outputRootPaths(for: dependencyConfiguredTarget) {
            var includeCandidates: [Path] = []
            var frameworkCandidates: [Path] = []

            includeCandidates.append(outputRootPath)
            frameworkCandidates.append(outputRootPath.join("PackageFrameworks"))

            if let configurationName, configurationName.isEmpty == false {
                let configuredRoot = outputRootPath.join(configurationName)
                includeCandidates.append(configuredRoot)
                frameworkCandidates.append(configuredRoot.join("PackageFrameworks"))
            }

            for path in includeCandidates where localFS.exists(path) && localFS.isDirectory(path) {
                includePaths.insert(path.str)
            }
            for path in frameworkCandidates where localFS.exists(path) && localFS.isDirectory(path) {
                frameworkPaths.insert(path.str)
            }
        }
    }

    private func compilerSearchPaths(from args: [String]) -> CompilerSearchPaths {
        var includePaths = Set<String>()
        var frameworkPaths = Set<String>()

        var index = 0
        while index < args.count {
            let arg = args[index]

            if arg == "-Xcc", index + 1 < args.count {
                let consumed = consumeSearchPathArgument(
                    args,
                    startIndex: index + 1,
                    includePaths: &includePaths,
                    frameworkPaths: &frameworkPaths
                )
                if consumed > 0 {
                    index += 1 + consumed
                    continue
                }
            }

            let consumed = consumeSearchPathArgument(
                args,
                startIndex: index,
                includePaths: &includePaths,
                frameworkPaths: &frameworkPaths
            )
            if consumed > 0 {
                index += consumed
            } else {
                index += 1
            }
        }

        return (includePaths: includePaths, frameworkPaths: frameworkPaths)
    }

    private func consumeSearchPathArgument(
        _ args: [String],
        startIndex: Int,
        includePaths: inout Set<String>,
        frameworkPaths: inout Set<String>
    ) -> Int {
        guard let arg = args[safe: startIndex] else {
            return 0
        }

        if arg == "-I" {
            guard let path = args[safe: startIndex + 1] else {
                return 0
            }
            includePaths.insert(path)
            return 2
        }

        if arg == "-F" {
            guard let path = args[safe: startIndex + 1] else {
                return 0
            }
            frameworkPaths.insert(path)
            return 2
        }

        if arg.hasPrefix("-I"), arg.count > 2 {
            includePaths.insert(String(arg.dropFirst(2)))
            return 1
        }

        if arg.hasPrefix("-F"), arg.count > 2 {
            frameworkPaths.insert(String(arg.dropFirst(2)))
            return 1
        }

        return 0
    }
}

struct ReleaseBuildDescriptionMsg: MessageHandler {
    func handle(request: Request, message: ReleaseBuildDescriptionRequest) async throws -> VoidResponse {
        let session = try request.session(for: message)
        session.buildDescriptionManager.releaseBuildDescription(id: message.buildDescriptionID)
        return VoidResponse()
    }
}
