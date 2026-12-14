import AVFoundation
import CoreGraphics
import Foundation

/// Resolves a conservative output color space for a composed export. The source
/// profile is taken from decoded media frames, then weighted by approximate
/// visible area multiplied by timeline duration. Unsupported or missing source
/// metadata deliberately returns nil so callers can retain their legacy path.
public struct CompositionExportColorSpace {
    public enum Profile: Hashable {
        case sRGB
        case rec709
        case displayP3

        public var colorSpace: CGColorSpace {
            switch self {
            case .sRGB: CGColorSpace(name: CGColorSpace.sRGB)!
            case .rec709: CGColorSpace(name: CGColorSpace.itur_709)!
            case .displayP3: CGColorSpace(name: CGColorSpace.displayP3)!
            }
        }

        public var workingColorSpace: CGColorSpace {
            switch self {
            case .sRGB: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
            case .rec709: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
            case .displayP3: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
            }
        }

        public var avVideoColorProperties: [String: String] {
            switch self {
            case .sRGB:
                [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_IEC_sRGB,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
                ]
            case .rec709:
                [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
                ]
            case .displayP3:
                [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_P3_D65,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_IEC_sRGB,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
                ]
            }
        }

        fileprivate init?(colorSpace: CGColorSpace) {
            guard let name = colorSpace.name else { return nil }
            if name == CGColorSpace.sRGB { self = .sRGB }
            else if name == CGColorSpace.itur_709 { self = .rec709 }
            else if name == CGColorSpace.displayP3 { self = .displayP3 }
            else { return nil }
        }
    }

    public let profile: Profile

    private init(profile: Profile) {
        self.profile = profile
    }

    /// Resolves only when each visible raster source has a supported tagged
    /// profile. `clipSnapshots` may be supplied by immutable export callers.
    public static func resolve(
        for composition: Composition,
        backgroundMediaProvider: any BackgroundMediaProviding = BackgroundStore.shared,
        clipSnapshots: [String: SegmentedClip] = [:],
        durationLimit: TimeInterval? = nil
    ) async -> CompositionExportColorSpace? {
        var weights: [Profile: Double] = [:]
        let canvas = composition.renderRect
        let exportDuration = durationLimit.map { min(max($0, 0), composition.duration) }
            ?? composition.duration

        for element in composition.elements {
            let duration = max(0, min(element.endTime, exportDuration) - max(element.startTime, 0))
            guard duration > 0 else { continue }

            let image: CGImage?
            let area: CGFloat
            switch element.kind {
            case .clip(let clipID):
                guard let clip = clipSnapshots[clipID] ?? FrameCache.shared.clip(id: clipID),
                      let frame = clip.loadFrame(index: 0) else { return nil }
                image = frame
                area = transformedArea(
                    width: CGFloat(clip.renderedWidth),
                    height: CGFloat(clip.renderedHeight),
                    transform: element.transform,
                    within: canvas
                )
            case .background(let backgroundID):
                let settings = element.backgroundSettings ?? BackgroundElementSettings()
                guard let item = await backgroundMediaProvider.mediaAsync(named: backgroundID),
                      // AVAssetImageGenerator may convert a video frame for
                      // display. Without the source track's format description,
                      // that decoded CGImage alone cannot prove the original
                      // video color tags, so keep the legacy path.
                      item.mediaType != .video,
                      let frame = await backgroundMediaProvider.loadFrameAsync(
                        named: backgroundID,
                        at: max(element.sourceStartTime, 0)
                      ) else { return nil }
                image = frame
                let region = settings.region.rect(in: canvas).intersection(canvas)
                area = region.width * region.height
            case .collage:
                // The group container can scale/crop several child sources;
                // estimating its contribution without replaying composition
                // layout is ambiguous, so retain the legacy rendering path.
                return nil
            default:
                // Vector, text, and procedural layers do not provide a source
                // media profile and do not influence dominant-media selection.
                continue
            }

            guard let image, let colorSpace = image.colorSpace,
                  let profile = Profile(colorSpace: colorSpace),
                  area.isFinite, area > 0 else { return nil }
            weights[profile, default: 0] += Double(area) * duration
        }

        let ranked = weights.sorted { $0.value > $1.value }
        guard let winner = ranked.first,
              ranked.dropFirst().first?.value != winner.value else { return nil }
        let dominant = winner.key
        return CompositionExportColorSpace(profile: dominant)
    }

    private static func transformedArea(
        width: CGFloat,
        height: CGFloat,
        transform: ElementTransform,
        within canvas: CGRect
    ) -> CGFloat {
        let scaledWidth = width * transform.scale
        let scaledHeight = height * transform.scale
        guard scaledWidth.isFinite, scaledHeight.isFinite,
              scaledWidth > 0, scaledHeight > 0 else { return 0 }
        let cosine = abs(cos(transform.rotation))
        let sine = abs(sin(transform.rotation))
        let bounds = CGRect(
            x: transform.position.x - (scaledWidth * cosine + scaledHeight * sine) / 2,
            y: transform.position.y - (scaledWidth * sine + scaledHeight * cosine) / 2,
            width: scaledWidth * cosine + scaledHeight * sine,
            height: scaledWidth * sine + scaledHeight * cosine
        )
        let visible = bounds.intersection(canvas)
        return visible.isNull ? 0 : visible.width * visible.height
    }
}
