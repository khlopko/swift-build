# AGENTS.md

This repository is the open-sourced Swift Build system used by Xcode and now being adapted for broader Swift tooling. Treat it as a layered build stack, not a single flat build engine.

## Architecture

- `Sources/SwiftBuild` is the client-facing API layer. `SWBBuildService`, `SWBBuildServiceSession`, and `SWBBuildServer` live here.
- `Sources/SWBBuildService` and `Sources/SWBServiceCore` implement the long-lived service process, session management, and message dispatch.
- `Sources/SWBBuildSystem` orchestrates build operations on top of planning and execution.
- `Sources/SWBTaskConstruction` is the planning layer that turns a workspace/PIF plus build request into a `BuildPlan`.
- `Sources/SWBTaskExecution` is the execution layer. `BuildDescription` and llbuild manifest generation live here.
- `Sources/SWBCore` holds the core domain model: PIF loading, settings, specs, SDK/platform registries, and shared build concepts.
- `Sources/SWBProtocol` and `Sources/SWBProjectModel` define wire types and project model types shared across client/service boundaries.
- `Sources/SWBMacro`, `Sources/SWBUtil`, and `Sources/SWBCSupport` are lower-level support layers.

Keep these boundaries intact. Do not move planning logic into the public API layer or describe service-side behavior as if it were local in-process state.

## Critical Concepts

- Client and service are separate. `SwiftBuild` is the API/client side; `SWBBuildService` is the service side.
- Build descriptions are cached. Do not assume task planning runs on every build.
- PIF is only part of the model boundary. Toolchains, SDKs, environment, and system info are session/build inputs, not part of PIF.
- Dynamic work exists at execution time. Read `SwiftBuild.docc/Architecture/dynamic-tasks.md` and `SwiftBuild.docc/Architecture/swift-driver.md` before changing compile-task behavior.
- Platform support is extensible and split across plugin/platform targets such as `SWBApplePlatform`, `SWBWindowsPlatform`, `SWBAndroidPlatform`, and peers. Do not assume Apple-only behavior is global.

## Best Entry Points

- `README.md` for supported workflows and local debugging entry points.
- `SwiftBuild.docc/Architecture/build-system-architecture.md` for the repo-wide layering map.
- `SwiftBuild.docc/Core/project-interchange-format.md` for the client/service model boundary.
- `Sources/SwiftBuild/SWBBuildService.swift` and `Sources/SwiftBuild/SWBBuildServiceSession.swift` for public session APIs.
- `Sources/SwiftBuild/SWBBuildServer.swift` and `Tests/SwiftBuildTests/BuildServerTests.swift` for BSP/SourceKit-LSP integration.
- `Sources/SWBBuildService/BuildService.swift` and `Sources/SWBBuildService/Session.swift` for service-side session behavior.
- `Sources/SWBTaskConstruction/ProductPlanning/ProductPlanner.swift` for planning flow.
- `Sources/SWBTaskExecution/BuildDescription.swift` for execution artifacts and cached build descriptions.

## Working In This Repo

- Prefer reading the matching `SwiftBuild.docc` page before changing a subsystem with existing documentation.
- When working on BSP or indexing behavior, inspect both `Sources/SwiftBuild/SWBBuildServer.swift` and the SourceKit-specific protocol types in `.build/checkouts/swift-tools-protocols/Sources/BuildServerProtocol`.
- Use tests as the most concrete behavioral spec for public integration surfaces. `Tests/SwiftBuildTests/BuildServerTests.swift` is the canonical reference for `SWBBuildServer`.
- Be careful with generated or derived-data assumptions. Indexing paths, build arenas, and output paths are often derived from `SWBBuildRequest.parameters.arenaInfo`.
- When changing `SWBBuildServer` dependency resolution or `BuildServerTests`, run `realProjectAccountantDependenciesResolve` and `realProjectTransactionsStoreDependenciesResolve`.
- These use `../CroogeApp/CroogeApp.xcodeproj` by default; override with `SWIFT_BUILD_REAL_PROJECT_PATH`.
- Treat unresolved imports in `Accountant.swift` (`IResult`, `Dummy`, `Outline`, `ViewKit`) and `TransactionsStore.swift` (`GRDB`) as the primary validation signal.
- See `SWBBuildServer_Investigation_Handoff.md` for the longer investigation context and fixture notes.

## Commands

- `swift test`
- `swift test --filter BuildServerTests`
- `swift test --filter BuildDescriptionLifecycleTests`
- `swift package --disable-sandbox launch-xcode`
- `swift package --disable-sandbox run-xcodebuild -- <xcodebuild args>`

## Documentation Added For This Investigation

- `SwiftBuild.docc/Architecture/build-server-sourcekit-lsp.md` explains how `SWBBuildServer` works today and how it appears intended to pair with SourceKit-LSP.
