import Foundation
import ImageIO

/// Builds an `ImageAnalysis` from container properties. It never decodes full
/// images (thumbnails and previews are handled by `ThumbnailPipeline`).
public enum ImageInspector {
    public static func analyze(url: URL, format: ImageFormat, fileSize: Int64) throws -> ImageAnalysis {
        if format == .svg { return try SVGAnalyzer.analyze(url: url, fileSize: fileSize) }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              CGImageSourceGetStatus(source) == .statusComplete || CGImageSourceGetCount(source) > 0 else {
            throw ItemFailure(kind: .corrupt, message: "The file couldn't be read as an image.",
                              recovery: "It may be damaged or incomplete. Open it in Preview to check.")
        }
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            throw ItemFailure(kind: .corrupt, message: "The image data is damaged or truncated.",
                              recovery: "Re-export the image from its original application.")
        }
        let container = CGImageSourceCopyProperties(source, nil) as? [CFString: Any] ?? [:]
        var analysis = ImageAnalysis(format: format, fileSize: fileSize)
        analysis.pixelWidth = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        analysis.pixelHeight = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        analysis.frameCount = CGImageSourceGetCount(source)
        analysis.hasAlpha = properties[kCGImagePropertyHasAlpha] as? Bool ?? false
        analysis.bitsPerComponent = properties[kCGImagePropertyDepth] as? Int ?? 8
        analysis.colorModel = properties[kCGImagePropertyColorModel] as? String ?? "RGB"
        analysis.colorProfileName = properties[kCGImagePropertyProfileName] as? String
        analysis.orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        analysis.hasOrientationTag = properties[kCGImagePropertyOrientation] != nil
        analysis.presentMetadata = MetadataClassifier.categories(inProperties: properties)
        if let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil) {
            let (categories, orientation) = MetadataClassifier.categories(in: metadata)
            analysis.presentMetadata.formUnion(categories)
            analysis.hasOrientationTag = analysis.hasOrientationTag || orientation
        }
        guard analysis.pixelWidth > 0, analysis.pixelHeight > 0 else {
            throw ItemFailure(kind: .corrupt, message: "The image has no readable dimensions.",
                              recovery: "The file may be truncated. Re-export it from its original application.")
        }

        let data = try? Data(contentsOf: url, options: .mappedIfSafe)
        switch format {
        case .jpeg:
            if let jfif = properties[kCGImagePropertyJFIFDictionary] as? [CFString: Any] {
                analysis.isProgressiveOrInterlaced = jfif[kCGImagePropertyJFIFIsProgressive] as? Bool ?? false
            }
            if let data {
                do {
                    let segments = try JPEGSegments(data: data)
                    analysis.isProgressiveOrInterlaced = analysis.isProgressiveOrInterlaced || segments.isProgressive
                    analysis.hasEmbeddedProfile = !segments.segments(of: .iccProfile).isEmpty
                    analysis.hasSecondaryImages = segments.hasTrailingData || segments.hasMultiPictureFormat
                    if !segments.segments(of: .comment).isEmpty { analysis.presentMetadata.insert(.commentsAndHistory) }
                    if segments.segments(of: .exif).contains(where: { ExifSummary(app1Payload: $0.payload)?.hasThumbnail == true }) {
                        analysis.presentMetadata.insert(.embeddedThumbnails)
                    }
                    if !segments.segments(of: .photoshopIRB).isEmpty { analysis.presentMetadata.insert(.commentsAndHistory) }
                    if segments.componentCount == 4 { analysis.colorModel = "CMYK" }
                } catch {
                    throw ItemFailure(kind: .corrupt, message: "The JPEG data is damaged or truncated.",
                                      recovery: "Re-export the image from its original application.")
                }
            }
            analysis.isLosslessEncoding = false
        case .png:
            if let data {
                do {
                    let chunks = try PNGChunks(data: data)
                    analysis.isProgressiveOrInterlaced = chunks.isInterlaced
                    analysis.hasEmbeddedProfile = chunks.chunks.contains { $0.type == "iCCP" }
                    analysis.presentMetadata.formUnion(chunks.presentCategories)
                    if chunks.isAnimated { analysis.frameCount = max(analysis.frameCount, 2) }
                } catch {
                    throw ItemFailure(kind: .corrupt, message: "The PNG data is damaged or truncated.",
                                      recovery: "Re-export the image from its original application.")
                }
            }
            analysis.isLosslessEncoding = true
            if let png = container[kCGImagePropertyPNGDictionary] as? [CFString: Any] {
                analysis.loopCount = png[kCGImagePropertyAPNGLoopCount] as? Int
            }
        case .gif:
            if let gif = container[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
                analysis.loopCount = gif[kCGImagePropertyGIFLoopCount] as? Int
            }
            analysis.totalDuration = frameDelays(source: source, format: .gif).reduce(0, +)
            analysis.isLosslessEncoding = true
            analysis.hasAlpha = analysis.hasAlpha || (properties[kCGImagePropertyGIFDictionary] != nil && analysis.hasAlpha)
        case .webp:
            if let data, let container = try? WebPContainer(data: data) {
                analysis.isLosslessEncoding = container.isLossless
                analysis.hasEmbeddedProfile = container.hasICC
                analysis.hasAlpha = analysis.hasAlpha || container.hasAlpha
                if container.isAnimated { analysis.frameCount = max(analysis.frameCount, container.frameCount, 2) }
                if container.hasEXIF { analysis.presentMetadata.insert(.cameraDetails) }
            }
        case .heic, .avif:
            analysis.isLosslessEncoding = false
            analysis.hasEmbeddedProfile = analysis.colorProfileName != nil
            analysis.auxiliaryDataTypes = auxiliaryTypes(source: source)
        case .tiff:
            analysis.hasEmbeddedProfile = analysis.colorProfileName != nil
            if let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                let compression = tiff[kCGImagePropertyTIFFCompression] as? Int ?? 1
                analysis.isLosslessEncoding = compression != 6 && compression != 7
            }
        case .jxl:
            // Animation and extra channels are reported by ImageIO (frame count)
            // and checked again by the engine, which refuses to drop either.
            analysis.hasEmbeddedProfile = analysis.colorProfileName != nil
        case .svg:
            break
        }
        return analysis
    }

    static func auxiliaryTypes(source: CGImageSource) -> [String] {
        var types: [CFString] = [kCGImageAuxiliaryDataTypeDepth, kCGImageAuxiliaryDataTypeDisparity,
                                 kCGImageAuxiliaryDataTypePortraitEffectsMatte, kCGImageAuxiliaryDataTypeHDRGainMap,
                                 kCGImageAuxiliaryDataTypeSemanticSegmentationSkinMatte,
                                 kCGImageAuxiliaryDataTypeSemanticSegmentationHairMatte,
                                 kCGImageAuxiliaryDataTypeSemanticSegmentationTeethMatte]
        types.append(kCGImageAuxiliaryDataTypeISOGainMap)
        return types.compactMap { type in
            CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, type) != nil ? type as String : nil
        }
    }

    /// Per-frame delays in seconds for animated formats.
    public static func frameDelays(source: CGImageSource, format: ImageFormat) -> [Double] {
        let count = CGImageSourceGetCount(source)
        var delays: [Double] = []
        delays.reserveCapacity(count)
        for index in 0..<count {
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
            var delay = 0.0
            switch format {
            case .gif:
                if let gif = properties[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
                    delay = gif[kCGImagePropertyGIFUnclampedDelayTime] as? Double
                        ?? gif[kCGImagePropertyGIFDelayTime] as? Double ?? 0
                }
            case .png:
                if let png = properties[kCGImagePropertyPNGDictionary] as? [CFString: Any] {
                    delay = png[kCGImagePropertyAPNGUnclampedDelayTime] as? Double
                        ?? png[kCGImagePropertyAPNGDelayTime] as? Double ?? 0
                }
            case .webp:
                if let webp = properties[kCGImagePropertyWebPDictionary] as? [CFString: Any] {
                    delay = webp[kCGImagePropertyWebPUnclampedDelayTime] as? Double
                        ?? webp[kCGImagePropertyWebPDelayTime] as? Double ?? 0
                }
            default:
                break
            }
            delays.append(delay)
        }
        return delays
    }

    /// Loop count for animated formats (nil when the container has none).
    public static func loopCount(source: CGImageSource, format: ImageFormat) -> Int? {
        let container = CGImageSourceCopyProperties(source, nil) as? [CFString: Any] ?? [:]
        switch format {
        case .gif:
            return (container[kCGImagePropertyGIFDictionary] as? [CFString: Any])?[kCGImagePropertyGIFLoopCount] as? Int
        case .png:
            return (container[kCGImagePropertyPNGDictionary] as? [CFString: Any])?[kCGImagePropertyAPNGLoopCount] as? Int
        case .webp:
            return (container[kCGImagePropertyWebPDictionary] as? [CFString: Any])?[kCGImagePropertyWebPLoopCount] as? Int
        default:
            return nil
        }
    }
}
