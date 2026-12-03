import Testing
import UIKit
@testable import EasyListing

/// `maxDimension` is pixels. Rendering at the screen scale once made a "1400"
/// photo 4200px wide on device, and the memory that took crashed eBay posting.
@Suite("Resizing photos")
struct ImageResizeTests {
    private func image(width: CGFloat, height: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
            .image { ctx in
                UIColor.red.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            }
    }

    @Test func resizesToPixelsNotPoints() throws {
        let resized = image(width: 4000, height: 3000).resized(maxDimension: 1400)
        let cg = try #require(resized.cgImage)
        #expect(cg.width == 1400)
        #expect(cg.height == 1050)
        #expect(resized.scale == 1)
    }

    @Test func leavesSmallImagesAlone() throws {
        let resized = image(width: 800, height: 600).resized(maxDimension: 1400)
        let cg = try #require(resized.cgImage)
        #expect(cg.width == 800)
    }
}
