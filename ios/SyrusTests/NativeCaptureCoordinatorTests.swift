import AVFoundation
import PDFKit
import UIKit
import XCTest
@testable import Syrus

@MainActor
final class NativeCaptureCoordinatorTests: XCTestCase {
    func testCameraPermissionStatesAreActionable() {
        XCTAssertEqual(NativeCaptureCoordinator.cameraPermissionDisposition(.authorized), .present)
        XCTAssertEqual(NativeCaptureCoordinator.cameraPermissionDisposition(.notDetermined), .request)
        XCTAssertEqual(NativeCaptureCoordinator.cameraPermissionDisposition(.denied), .deny)
        XCTAssertEqual(NativeCaptureCoordinator.cameraPermissionDisposition(.restricted), .deny)
    }

    func testPhotoNormalizationProducesAPlainJPEG() throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 12))
        let image = renderer.image { context in UIColor.red.setFill(); context.fill(CGRect(x: 0, y: 0, width: 16, height: 12)) }
        let data = try XCTUnwrap(NativeCaptureCoordinator.normalizedJPEG(image))
        XCTAssertEqual(data.prefix(2), Data([0xff, 0xd8]))
        XCTAssertNotNil(UIImage(data: data))
    }

    func testScannerPagesNormalizeIntoOnePDF() throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8))
        let images = [UIColor.white, UIColor.black].map { color in renderer.image { context in color.setFill(); context.fill(CGRect(x: 0, y: 0, width: 8, height: 8)) } }
        let data = try XCTUnwrap(NativeCaptureCoordinator.normalizedScan(images))
        XCTAssertEqual(PDFDocument(data: data)?.pageCount, 2)
    }

    func testScreencastLifecycleRejectsOutOfOrderEventsAndReturnsToIdleAfterCleanup() {
        var state = NativeCaptureCoordinator.ScreencastState.idle
        state = NativeCaptureCoordinator.nextScreencastState(from: state, event: .previewReady)
        XCTAssertEqual(state, .idle)
        state = NativeCaptureCoordinator.nextScreencastState(from: state, event: .started)
        XCTAssertEqual(state, .recording)
        state = NativeCaptureCoordinator.nextScreencastState(from: state, event: .stopped)
        XCTAssertEqual(state, .processing)
        state = NativeCaptureCoordinator.nextScreencastState(from: state, event: .previewReady)
        XCTAssertEqual(state, .previewing)
        XCTAssertEqual(NativeCaptureCoordinator.nextScreencastState(from: state, event: .cleanedUp), .idle)
    }
}
