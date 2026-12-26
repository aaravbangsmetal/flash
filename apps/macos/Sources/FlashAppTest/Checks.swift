import AppKit
import CoreGraphics
import Design
import Foundation
import Shared
import SwiftUI

struct CheckFailure: Error, CustomStringConvertible, Sendable {
    let description: String
    init(_ description: String) {
        self.description = description
    }
}

@MainActor
struct AppCheck {
    let name: String
    let run: @MainActor () async throws -> Void
}

@MainActor
struct RenderSurface {
    let name: String
    let size: CGSize
    let view: @MainActor () -> AnyView
}

/// Every area's checks and render surfaces. Each area file registers itself
/// from `registerAllChecks`.
@MainActor
final class CheckRegistry {
    private(set) var checks: [AppCheck] = []
    private(set) var surfaces: [RenderSurface] = []

    func add(_ name: String, _ run: @escaping @MainActor () async throws -> Void) {
        checks.append(AppCheck(name: name, run: run))
    }

    func addSurface(
        _ name: String,
        size: CGSize = CGSize(
            width: Tokens.Notch.cardWidth + Tokens.Spacing.xl * 2,
            height: Tokens.Notch.cardMaxHeight
        ),
        _ view: @escaping @MainActor () -> AnyView
    ) {
        surfaces.append(RenderSurface(name: name, size: size, view: view))
    }
}

@MainActor
func registerAllChecks(in registry: CheckRegistry) {
    NotchChecks.register(in: registry)
    OverlayChecks.register(in: registry)
    SessionChecks.register(in: registry)
    VoiceChecks.register(in: registry)
    ToolsChecks.register(in: registry)
    SettingsChecks.register(in: registry)
    OnboardingChecks.register(in: registry)
    IntegrationChecks.register(in: registry)
    UpdaterChecks.register(in: registry)
    AccessibilityChecks.register(in: registry)
}

@MainActor
func runAppTests(registry: CheckRegistry, renderDirectory: String?) async -> Int32 {
    if let renderDirectory {
        do {
            try renderSurfaces(
                registry: registry,
                into: URL(fileURLWithPath: renderDirectory, isDirectory: true)
            )
        } catch {
            print("render failed: \(error)")
            return 1
        }
    }
    var failures = 0
    for check in registry.checks {
        do {
            try await check.run()
            print("ok \(check.name)")
        } catch {
            failures += 1
            print("FAIL \(check.name): \(error)")
        }
    }
    if failures > 0 {
        print("flash-app-test: \(failures) failed")
        return 1
    }
    print("flash-app-test: all checks passed")
    return 0
}

/// Renders each registered SwiftUI surface offscreen with `ImageRenderer`, in
/// light and dark at 2×, as PNGs (docs/design.md › Evidence for UI changes).
@MainActor
private func renderSurfaces(registry: CheckRegistry, into directory: URL) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let schemes: [(String, ColorScheme)] = [("light", .light), ("dark", .dark)]
    for surface in registry.surfaces {
        for (name, scheme) in schemes {
            let content = surface.view()
                .environment(\.colorScheme, scheme)
                .frame(width: surface.size.width, height: surface.size.height)
            let renderer = ImageRenderer(content: content)
            renderer.scale = 2
            renderer.proposedSize = ProposedViewSize(surface.size)
            guard let cgImage = renderer.cgImage else {
                throw CheckFailure("renderer returned no image for \(surface.name)-\(name)")
            }
            let bitmap = NSBitmapImageRep(cgImage: cgImage)
            guard let data = bitmap.representation(using: .png, properties: [:]) else {
                throw CheckFailure("could not encode PNG for \(surface.name)-\(name)")
            }
            let url = directory.appendingPathComponent("\(surface.name)-\(name).png")
            try data.write(to: url)
            print("rendered \(url.path)")
        }
    }
}
