import AppKit
import SwiftUI
import XCTest
@testable import KaggleMenuBar

/// Lays out the whole panel with sample data. With `PANEL_GALLERY` set to a
/// folder, also writes each one as a PNG for review.
@MainActor
final class PanelRenderingTests: XCTestCase {
    func testPanelShowsQueueHistoryAtItsFixedWidth() throws {
        for scenario in ["mixed", "idle", "error"] {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let view = NSHostingView(rootView: StatusPopover(store: NotebookStore(demo: scenario), onOpen: { _ in })
                    .background(Color(nsColor: .windowBackgroundColor)))
                view.appearance = NSAppearance(named: appearance)
                view.frame.size = view.fittingSize
                XCTAssertEqual(view.frame.width, StatusPopover.width)
                guard let folder = ProcessInfo.processInfo.environment["PANEL_GALLERY"] else { continue }
                let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
                window.appearance = view.appearance
                window.contentView = view
                RunLoop.main.run(until: Date().addingTimeInterval(0.2))
                let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * 2),
                    pixelsHigh: Int(view.bounds.height * 2), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                    isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                bitmap.size = view.bounds.size
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: folder).appending(path: "\(scenario)-\(appearance.rawValue).png"))
            }
        }
    }

    /// The panel follows its content's height, so a caption that changed it
    /// would make the whole panel jump as the pointer crosses the week.
    func testPointingAtTheQueueKeepsThePanelTheSameSize() {
        func height(_ hovered: QueueSection.Spot?) -> CGFloat {
            NSHostingView(rootView: QueueSection(history: .demo, hovered: hovered)
                .frame(width: StatusPopover.width).fixedSize(horizontal: false, vertical: true)).fittingSize.height
        }
        let resting = height(nil)
        for day in 0..<7 {
            XCTAssertEqual(height(.day(day)), resting, "day \(day)")
            for hour in stride(from: 0, to: 24, by: 3) {
                XCTAssertEqual(height(.week(QueueBlock.weekID(day, hour))), resting, "day \(day), hour \(hour)")
            }
        }
        XCTAssertEqual(height(.hour(9)), resting)
    }
}
