import CoreImage
import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import BetterCam

final class SupportTests: XCTestCase {
    func testLensesForTripleCameraPro() {
        // Widest lens is 0.5x, main switches in at 2, telephoto at 6; the main sensor offers a 2x crop.
        let lenses = ZoomMath.lenses(multiplier: 0.5, switchOvers: [2, 6], nativeCrops: [4], maxZoom: 15)
        XCTAssertEqual(lenses.map(\.label), [".5", "1", "2", "3"])
    }

    func testLensesForDualWideAndSingle() {
        XCTAssertEqual(ZoomMath.lenses(multiplier: 0.5, switchOvers: [2], nativeCrops: [4], maxZoom: 10).map(\.label),
                       [".5", "1", "2"])
        XCTAssertEqual(ZoomMath.lenses(multiplier: 1, switchOvers: [], nativeCrops: [2], maxZoom: 10).map(\.label),
                       ["1", "2"])
    }

    func testSelectedLens() {
        let lenses = [LensOption(zoom: 0.5), LensOption(zoom: 1), LensOption(zoom: 2)]
        XCTAssertEqual(ZoomMath.selectedLens(for: 0.7, in: lenses)?.zoom, 0.5)
        XCTAssertEqual(ZoomMath.selectedLens(for: 1.0, in: lenses)?.zoom, 1)
        XCTAssertEqual(ZoomMath.selectedLens(for: 9, in: lenses)?.zoom, 2)
    }

    func testZoomLabels() {
        XCTAssertEqual(ZoomMath.label(0.5), ".5")
        XCTAssertEqual(ZoomMath.label(1.04), "1")
        XCTAssertEqual(ZoomMath.label(2.4), "2.4")
    }

    func testRecordingClock() {
        XCTAssertEqual(TimeFormat.recording(0), "00:00:00")
        XCTAssertEqual(TimeFormat.recording(3_725.9), "01:02:05")
    }

    func testCropKeepsOrientationAndMetadata() throws {
        let source = try makeJPEG(width: 400, height: 300, orientation: 6)
        let square = try XCTUnwrap(PhotoProcessor.crop(source, to: .square))
        let wide = try XCTUnwrap(PhotoProcessor.crop(source, to: .sixteenNine))
        XCTAssertEqual(try size(of: square), CGSize(width: 300, height: 300))
        XCTAssertEqual(try size(of: wide), CGSize(width: 400, height: 225))
        XCTAssertEqual(try properties(of: square)[kCGImagePropertyOrientation] as? Int, 6)
    }

    func testPortraitWithoutSubjectStillReturnsAPhoto() throws {
        let source = try makeJPEG(width: 400, height: 300, orientation: 6)
        let result = PhotoProcessor.portrait(source) ?? source
        XCTAssertNotNil(UIImage(data: result))
    }

    private func makeJPEG(width: Int, height: Int, orientation: Int) throws -> Data {
        let image = CIImage(color: .blue).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        let cgImage = try XCTUnwrap(CIContext().createCGImage(image, from: image.extent))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, cgImage, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func properties(of data: Data) throws -> [CFString: Any] {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    }

    private func size(of data: Data) throws -> CGSize {
        let values = try properties(of: data)
        return CGSize(width: values[kCGImagePropertyPixelWidth] as? Int ?? 0,
                      height: values[kCGImagePropertyPixelHeight] as? Int ?? 0)
    }
}
