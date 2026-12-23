import Foundation
import ImageIO

/// Maps individual metadata tags (XMP paths, EXIF/TIFF/IPTC property keys) to
/// the user-facing categories. Shared by analysis, filtering and validation so
/// "what we report" and "what we remove" can never disagree.
public enum MetadataClassifier {
    public enum Classification: Sendable, Hashable {
        case category(MetadataCategory)
        case orientation
        case color
        case structural
    }

    /// Classifies an XMP tag by namespace prefix and name, e.g. ("exif", "GPSLatitude").
    public static func classify(prefix: String, name: String) -> Classification {
        let lowerName = name.lowercased()
        switch prefix {
        case "exif":
            if name.hasPrefix("GPS") { return .category(.location) }
            if ["ColorSpace", "PixelXDimension", "PixelYDimension", "ExifVersion", "FlashpixVersion",
                "ComponentsConfiguration"].contains(name) { return .structural }
            if name == "UserComment" { return .category(.commentsAndHistory) }
            return .category(.cameraDetails)
        case "exifEX", "aux":
            return .category(.cameraDetails)
        case "tiff":
            switch name {
            case "Orientation": return .orientation
            case "Make", "Model", "DateTime": return .category(.cameraDetails)
            case "Copyright", "Artist": return .category(.copyrightAndAuthorship)
            case "Software", "ImageDescription", "HostComputer": return .category(.commentsAndHistory)
            case "XResolution", "YResolution", "ResolutionUnit", "ImageWidth", "ImageLength", "BitsPerSample",
                 "PhotometricInterpretation", "SamplesPerPixel", "PlanarConfiguration", "YCbCrSubSampling",
                 "YCbCrPositioning", "Compression": return .structural
            case "DocumentName", "PageName": return .category(.commentsAndHistory)
            default: return .structural
            }
        case "dc":
            switch name {
            case "rights", "creator", "publisher", "contributor": return .category(.copyrightAndAuthorship)
            case "format": return .structural
            default: return .category(.commentsAndHistory)
            }
        case "xmpRights", "plus", "cc":
            return .category(.copyrightAndAuthorship)
        case "photoshop":
            if ["City", "State", "Country"].contains(name) { return .category(.location) }
            if ["Credit", "Source", "AuthorsPosition", "CaptionWriter"].contains(name) {
                return .category(.copyrightAndAuthorship)
            }
            if name == "ICCProfile" || name == "ColorMode" { return .color }
            return .category(.commentsAndHistory)
        case "Iptc4xmpCore", "Iptc4xmpExt":
            if lowerName.contains("location") || ["CountryCode", "City", "Sublocation", "ProvinceState", "CountryName"].contains(name) {
                return .category(.location)
            }
            if lowerName.contains("creator") || lowerName.contains("rights") || lowerName.contains("copyright") {
                return .category(.copyrightAndAuthorship)
            }
            return .category(.commentsAndHistory)
        case "iptc":
            if ["City", "ProvinceState", "CountryPrimaryLocationName", "CountryPrimaryLocationCode", "SubLocation"].contains(name) {
                return .category(.location)
            }
            if ["CopyrightNotice", "Byline", "BylineTitle", "Credit", "Source", "Contact", "RightsUsageTerms"].contains(name) {
                return .category(.copyrightAndAuthorship)
            }
            return .category(.commentsAndHistory)
        case "xmp":
            if name == "Rating" || name == "Label" { return .category(.commentsAndHistory) }
            return .category(.commentsAndHistory)
        case "xmpMM", "stEvt", "stRef", "xmpDM", "crs", "lr", "photoshopHistory", "xmpBJ", "xmpTPg", "pdf", "pdfx":
            return .category(.commentsAndHistory)
        case "GPano", "GImage", "GAudio", "GDepth", "GCamera", "apple-fi", "HDRGainMap", "hdrgm":
            return .structural
        default:
            return .category(.commentsAndHistory)
        }
    }

    /// Categories present in a CGImageMetadata tree.
    public static func categories(in metadata: CGImageMetadata) -> (Set<MetadataCategory>, hasOrientation: Bool) {
        var categories = Set<MetadataCategory>()
        var orientation = false
        guard let tags = CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag] else { return ([], false) }
        for tag in tags {
            guard let prefix = CGImageMetadataTagCopyPrefix(tag) as String?,
                  let name = CGImageMetadataTagCopyName(tag) as String? else { continue }
            switch classify(prefix: prefix, name: name) {
            case .category(let category): categories.insert(category)
            case .orientation: orientation = true
            case .color, .structural: break
            }
        }
        return (categories, orientation)
    }

    /// Categories present according to ImageIO's property dictionaries.
    public static func categories(inProperties properties: [CFString: Any]) -> Set<MetadataCategory> {
        var result = Set<MetadataCategory>()
        if let gps = properties[kCGImagePropertyGPSDictionary] as? [CFString: Any], !gps.isEmpty {
            result.insert(.location)
        }
        if let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            let structural: Set<CFString> = [kCGImagePropertyExifColorSpace, kCGImagePropertyExifPixelXDimension,
                                             kCGImagePropertyExifPixelYDimension, kCGImagePropertyExifVersion,
                                             kCGImagePropertyExifFlashPixVersion,
                                             kCGImagePropertyExifComponentsConfiguration]
            if exif.keys.contains(where: { !structural.contains($0) && $0 != kCGImagePropertyExifUserComment }) {
                result.insert(.cameraDetails)
            }
            if exif[kCGImagePropertyExifUserComment] != nil { result.insert(.commentsAndHistory) }
        }
        if properties[kCGImagePropertyExifAuxDictionary] != nil || properties[kCGImagePropertyMakerAppleDictionary] != nil {
            result.insert(.cameraDetails)
        }
        if let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            if tiff[kCGImagePropertyTIFFMake] != nil || tiff[kCGImagePropertyTIFFModel] != nil { result.insert(.cameraDetails) }
            if tiff[kCGImagePropertyTIFFCopyright] != nil || tiff[kCGImagePropertyTIFFArtist] != nil {
                result.insert(.copyrightAndAuthorship)
            }
            if tiff[kCGImagePropertyTIFFSoftware] != nil || tiff[kCGImagePropertyTIFFImageDescription] != nil
                || tiff[kCGImagePropertyTIFFHostComputer] != nil {
                result.insert(.commentsAndHistory)
            }
        }
        if let iptc = properties[kCGImagePropertyIPTCDictionary] as? [CFString: Any], !iptc.isEmpty {
            if iptc[kCGImagePropertyIPTCCopyrightNotice] != nil || iptc[kCGImagePropertyIPTCByline] != nil {
                result.insert(.copyrightAndAuthorship)
            }
            if iptc[kCGImagePropertyIPTCCity] != nil || iptc[kCGImagePropertyIPTCCountryPrimaryLocationName] != nil {
                result.insert(.location)
            }
            if iptc[kCGImagePropertyIPTCCaptionAbstract] != nil || iptc[kCGImagePropertyIPTCKeywords] != nil {
                result.insert(.commentsAndHistory)
            }
        }
        if let png = properties[kCGImagePropertyPNGDictionary] as? [CFString: Any] {
            if png[kCGImagePropertyPNGCopyright] != nil || png[kCGImagePropertyPNGAuthor] != nil {
                result.insert(.copyrightAndAuthorship)
            }
            if png[kCGImagePropertyPNGComment] != nil || png[kCGImagePropertyPNGDescription] != nil
                || png[kCGImagePropertyPNGSoftware] != nil || png[kCGImagePropertyPNGTitle] != nil {
                result.insert(.commentsAndHistory)
            }
        }
        return result
    }
}
