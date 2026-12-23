import Foundation

/// A metadata category the user can keep or remove independently.
public enum MetadataCategory: String, Codable, Sendable, CaseIterable, Identifiable, Hashable {
    case location
    case cameraDetails
    case embeddedThumbnails
    case commentsAndHistory
    case copyrightAndAuthorship

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .location: "Location"
        case .cameraDetails: "Camera and capture details"
        case .embeddedThumbnails: "Embedded thumbnails"
        case .commentsAndHistory: "Comments and editing history"
        case .copyrightAndAuthorship: "Copyright and authorship"
        }
    }

    public var explanation: String {
        switch self {
        case .location:
            "GPS coordinates and place names that can reveal where a photo was taken."
        case .cameraDetails:
            "Camera and lens model, serial numbers, exposure settings, capture time and maker notes."
        case .embeddedThumbnails:
            "Small preview images stored inside the file. They can show an earlier, uncropped version."
        case .commentsAndHistory:
            "Text comments, editing software, and application history."
        case .copyrightAndAuthorship:
            "Creator, copyright notice, and usage terms."
        }
    }

    public var symbolName: String {
        switch self {
        case .location: "location"
        case .cameraDetails: "camera"
        case .embeddedThumbnails: "photo.stack"
        case .commentsAndHistory: "text.bubble"
        case .copyrightAndAuthorship: "c.circle"
        }
    }
}

public enum OrientationPolicy: String, Codable, Sendable, CaseIterable, Hashable {
    /// Keep the orientation flag. Pixels are never rotated.
    case keep
    /// Rotate pixels to the upright orientation when it can be done losslessly (or
    /// when the output is re-encoded anyway), then drop the flag.
    case normalize

    public var title: String {
        switch self {
        case .keep: "Keep orientation flag"
        case .normalize: "Rotate pixels upright when lossless"
        }
    }
}

public enum ColorProfilePolicy: String, Codable, Sendable, CaseIterable, Hashable {
    /// Keep embedded ICC profiles and color chunks exactly.
    case keep
    /// Remove an embedded profile only if it is a standard sRGB profile whose
    /// removal is verified to render identically. Any other profile is kept.
    case removeRedundantSRGB

    public var title: String {
        switch self {
        case .keep: "Always keep color profiles"
        case .removeRedundantSRGB: "Remove redundant sRGB profiles (verified)"
        }
    }
}

public enum PNGAncillaryPolicy: String, Codable, Sendable, CaseIterable, Hashable {
    /// Keep physical size (pHYs) and color chunks; drop time stamps, palettes
    /// suggestions and private chunks.
    case keepEssential
    /// Keep every ancillary chunk that is not covered by another category.
    case keepAll

    public var title: String {
        switch self {
        case .keepEssential: "Keep essential chunks (color, pixel density)"
        case .keepAll: "Keep all ancillary chunks"
        }
    }
}

public enum ExtendedAttributePolicy: String, Codable, Sendable, CaseIterable, Hashable {
    case preserveAll
    case preserveFinderTagsOnly
    case removeAll

    public var title: String {
        switch self {
        case .preserveAll: "Preserve all"
        case .preserveFinderTagsOnly: "Preserve Finder tags and labels only"
        case .removeAll: "Remove all"
        }
    }
}

/// Complete metadata policy. Every category is controlled separately — there is
/// intentionally no single "strip everything" flag.
public struct MetadataPolicy: Codable, Sendable, Hashable {
    public var removedCategories: Set<MetadataCategory>
    public var orientation: OrientationPolicy
    public var colorProfile: ColorProfilePolicy
    public var pngAncillary: PNGAncillaryPolicy
    public var extendedAttributes: ExtendedAttributePolicy
    /// Remove HDR gain maps and secondary images appended to JPEGs. When false,
    /// files carrying them are optimized only where the data can be preserved.
    public var removeSecondaryImages: Bool

    public init(
        removedCategories: Set<MetadataCategory>,
        orientation: OrientationPolicy = .keep,
        colorProfile: ColorProfilePolicy = .keep,
        pngAncillary: PNGAncillaryPolicy = .keepEssential,
        extendedAttributes: ExtendedAttributePolicy = .preserveAll,
        removeSecondaryImages: Bool = false
    ) {
        self.removedCategories = removedCategories
        self.orientation = orientation
        self.colorProfile = colorProfile
        self.pngAncillary = pngAncillary
        self.extendedAttributes = extendedAttributes
        self.removeSecondaryImages = removeSecondaryImages
    }

    public func removes(_ category: MetadataCategory) -> Bool { removedCategories.contains(category) }
    public func keeps(_ category: MetadataCategory) -> Bool { !removedCategories.contains(category) }

    /// True when every removable category is removed (copyright may be kept).
    public var removesAllDescriptiveMetadata: Bool {
        removes(.location) && removes(.cameraDetails) && removes(.embeddedThumbnails)
            && removes(.commentsAndHistory)
    }

    public var keepsEverything: Bool { removedCategories.isEmpty }

    /// Default: strip privacy-sensitive metadata and descriptive clutter, keep
    /// orientation and color appearance. Copyright is not preserved by default
    /// but can be enabled separately.
    public static let standard = MetadataPolicy(
        removedCategories: [.location, .cameraDetails, .embeddedThumbnails, .commentsAndHistory, .copyrightAndAuthorship]
    )

    /// Privacy preset: remove location and capture-device information while
    /// retaining authorship, comments and required color information.
    public static let privacy = MetadataPolicy(
        removedCategories: [.location, .cameraDetails, .embeddedThumbnails]
    )

    /// Keep all metadata; only image data is optimized.
    public static let keepAll = MetadataPolicy(removedCategories: [], pngAncillary: .keepAll)

    public var summary: String {
        if keepsEverything { return "Keeps all metadata" }
        if self == .privacy { return "Privacy: removes location and camera details" }
        let removed = MetadataCategory.allCases.filter { removes($0) }.map { $0.title.lowercased() }
        return "Removes " + ListFormatter.localizedString(byJoining: removed)
    }
}
