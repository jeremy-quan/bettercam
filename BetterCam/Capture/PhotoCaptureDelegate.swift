import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import UniformTypeIdentifiers
import Vision

/// Collects the parts of one photo, including its Live Photo movie, and applies crop or blur.
final class PhotoCaptureDelegate: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    private let request: PhotoRequest
    private let onShutter: () -> Void
    private let onFinish: (Result<CapturedPhoto, Error>) -> Void
    private var data: Data?
    private var movie: URL?
    private var photoError: Error?

    init(request: PhotoRequest, onShutter: @escaping () -> Void,
         onFinish: @escaping (Result<CapturedPhoto, Error>) -> Void) {
        self.request = request
        self.onShutter = onShutter
        self.onFinish = onFinish
    }

    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        onShutter()
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        photoError = error
        if error == nil { data = photo.fileDataRepresentation() }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingLivePhotoToMovieFileAt outputFileURL: URL,
                     duration: CMTime, photoDisplayTime: CMTime, resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        if error == nil { movie = outputFileURL }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        guard let data else {
            onFinish(.failure(photoError ?? error ?? RigError("The photo could not be processed.")))
            return
        }
        let request = request
        let movie = movie
        DispatchQueue.global(qos: .userInitiated).async { [onFinish] in
            var result = data
            if request.portrait { result = PhotoProcessor.portrait(result) ?? result }
            if request.aspect != .fourThree { result = PhotoProcessor.crop(result, to: request.aspect) ?? result }
            onFinish(.success(CapturedPhoto(data: result, livePhotoMovie: movie)))
        }
    }
}

enum PhotoProcessor {
    private static let context = CIContext()

    /// Crops around the centre and keeps the photo's metadata, including its orientation.
    static func crop(_ data: Data, to aspect: PhotoAspect) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let long = max(width, height), short = min(width, height)
        var newLong = long, newShort = short
        if long / short > aspect.ratio {
            newLong = (short * aspect.ratio).rounded(.down)
        } else {
            newShort = (long / aspect.ratio).rounded(.down)
        }
        let size = width >= height ? CGSize(width: newLong, height: newShort) : CGSize(width: newShort, height: newLong)
        let origin = CGPoint(x: ((width - size.width) / 2).rounded(.down), y: ((height - size.height) / 2).rounded(.down))
        guard let cropped = image.cropping(to: CGRect(origin: origin, size: size)) else { return nil }
        return encode(cropped, like: source)
    }

    /// Blurs the background, using the photo's depth if it has any and finding people if it does not.
    static func portrait(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let original = CIImage(data: data) else { return nil }
        var output: CIImage?
        if hasDepth(source), let filter = context.depthBlurEffectFilter(forImageData: data, options: nil) {
            if filter.inputKeys.contains("inputAperture") { filter.setValue(4.5, forKey: "inputAperture") }
            output = filter.outputImage
        }
        guard let result = output ?? blurAroundPeople(original) else { return nil }
        let area = result.extent.isInfinite ? original.extent : result.extent
        guard let image = context.createCGImage(result, from: area, format: .RGBA8,
                                                colorSpace: original.colorSpace ?? CGColorSpace(name: CGColorSpace.displayP3)!)
        else { return nil }
        // If the effect already turned the photo upright, it must not be turned again.
        let turned = original.extent.width != original.extent.height
            && (area.width > area.height) != (original.extent.width > original.extent.height)
        return encode(image, like: source, orientation: turned ? 1 : nil)
    }

    private static func hasDepth(_ source: CGImageSource) -> Bool {
        [kCGImageAuxiliaryDataTypeDisparity, kCGImageAuxiliaryDataTypeDepth].contains {
            CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, $0) != nil
        }
    }

    private static func blurAroundPeople(_ image: CIImage) -> CIImage? {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .accurate
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let orientation = (image.properties[kCGImagePropertyOrientation as String] as? UInt32)
            .flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up
        // Vision works on the upright picture, so the result is turned back afterwards.
        let upright = image.oriented(orientation)
        guard (try? VNImageRequestHandler(ciImage: upright).perform([request])) != nil,
              let buffer = request.results?.first?.pixelBuffer else { return nil }
        let mask = CIImage(cvPixelBuffer: buffer)
        let average = CIFilter.areaAverage()
        average.inputImage = mask
        average.extent = mask.extent
        var pixel = [UInt8](repeating: 0, count: 4)
        if let value = average.outputImage {
            context.render(value, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                           format: .RGBA8, colorSpace: nil)
        }
        // With nobody in the picture, blurring everything would ruin it.
        guard pixel[0] > 2 else { return nil }

        let scaled = mask.transformed(by: CGAffineTransform(scaleX: upright.extent.width / mask.extent.width,
                                                            y: upright.extent.height / mask.extent.height))
        let blur = CIFilter.maskedVariableBlur()
        blur.inputImage = upright.clampedToExtent()
        blur.mask = scaled.applyingFilter("CIColorInvert")
        blur.radius = Float(max(upright.extent.width, upright.extent.height) * 0.006)
        return blur.outputImage?.cropped(to: upright.extent)
    }

    private static func encode(_ image: CGImage, like source: CGImageSource, orientation: Int? = nil) -> Data? {
        let type = CGImageSourceGetType(source) ?? UTType.heic.identifier as CFString
        var properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        properties[kCGImagePropertyPixelWidth] = image.width
        properties[kCGImagePropertyPixelHeight] = image.height
        properties[kCGImageDestinationLossyCompressionQuality] = 0.9
        if let orientation {
            properties[kCGImagePropertyOrientation] = orientation
            if var tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                tiff[kCGImagePropertyTIFFOrientation] = orientation
                properties[kCGImagePropertyTIFFDictionary] = tiff
            }
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}
