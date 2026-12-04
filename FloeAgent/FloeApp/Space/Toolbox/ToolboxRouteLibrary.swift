// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit) && canImport(MapKit)
import Foundation
import FloeToolboxUtilities

enum ToolboxRouteLibrary {
    static let archive = ToolboxRouteArchive(directory: URL.applicationSupportDirectory
        .appending(path: "FloeAgent/Toolbox/Navigation", directoryHint: .isDirectory))
}
#endif
