import CoreGraphics
import PDFKit

/// Finds the blank margins around the content of a document's pages.
enum MarginCropper {
  /// Any smaller, and the thin lines of scanned tables go missing.
  private static let sampleWidth = 640
  private static let darkestBlank: UInt8 = 245
  /// Relative to the width of the page.
  private static let keptMargin: CGFloat = 0.02

  /// Relative to the size of the page as displayed, that is, after its rotation.
  private struct Margins {
    var top: CGFloat
    var left: CGFloat
    var bottom: CGFloat
    var right: CGFloat
  }

  /// The crop box for each page index, without the pages that have nothing to crop.
  /// Opens the document again, because a `PDFDocument` can't be read from several threads.
  static func cropBoxes(url: URL, password: String?) -> [Int: CGRect] {
    guard let pageCount = open(url, password: password)?.numberOfPages, pageCount > 0 else {
      return [:]
    }

    var margins = [Margins?](repeating: nil, count: pageCount)
    let lock = NSLock()
    DispatchQueue.concurrentPerform(iterations: pageCount) { index in
      guard let page = open(url, password: password)?.page(at: index + 1) else { return }
      let pageMargins = autoreleasepool { Self.margins(of: page) }
      lock.withLock { margins[index] = pageMargins }
    }

    // Every page loses the same width, as they are all shown at one scale.
    let found = margins.compactMap { $0 }
    guard
      let left = found.map(\.left).min(),
      let right = found.map(\.right).min(),
      let document = open(url, password: password)
    else { return [:] }

    var cropBoxes: [Int: CGRect] = [:]
    for index in 0..<pageCount {
      guard let page = document.page(at: index + 1) else { continue }
      let vertical = margins[index]
      let cropped = Margins(
        top: vertical?.top ?? 0, left: left, bottom: vertical?.bottom ?? 0, right: right)
      cropBoxes[index] = cropBox(of: page, without: cropped)
    }
    return cropBoxes
  }

  private static func open(_ url: URL, password: String?) -> CGPDFDocument? {
    guard let document = CGPDFDocument(url as CFURL) else { return nil }
    if !document.isUnlocked, !document.unlockWithPassword(password ?? "") { return nil }
    return document
  }

  /// Nothing for a blank page.
  private static func margins(of page: CGPDFPage) -> Margins? {
    let box = page.getBoxRect(.cropBox)
    guard box.width > 0, box.height > 0 else { return nil }

    let scale = CGFloat(sampleWidth) / box.width
    let width = sampleWidth
    let height = max(1, Int((box.height * scale).rounded()))
    var pixels = [UInt8](repeating: 255, count: width * height)

    let isDrawn = pixels.withUnsafeMutableBytes { buffer in
      guard
        let context = CGContext(
          data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
          bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
          bitmapInfo: CGImageAlphaInfo.none.rawValue)
      else { return false }
      context.interpolationQuality = .low
      context.scaleBy(x: scale, y: scale)
      context.translateBy(x: -box.minX, y: -box.minY)
      context.drawPDFPage(page)
      return true
    }
    guard isDrawn else { return nil }

    var (firstColumn, lastColumn, firstRow, lastRow) = (width, -1, height, -1)
    for row in 0..<height {
      for column in 0..<width where pixels[row * width + column] < darkestBlank {
        firstColumn = min(firstColumn, column)
        lastColumn = max(lastColumn, column)
        firstRow = min(firstRow, row)
        lastRow = max(lastRow, row)
      }
    }
    guard lastColumn >= 0 else { return nil }

    let unrotated = Margins(
      top: CGFloat(firstRow) / CGFloat(height),
      left: CGFloat(firstColumn) / CGFloat(width),
      bottom: CGFloat(height - 1 - lastRow) / CGFloat(height),
      right: CGFloat(width - 1 - lastColumn) / CGFloat(width))
    return rotated(unrotated, clockwiseBy: page.rotationAngle)
  }

  private static func cropBox(of page: CGPDFPage, without margins: Margins) -> CGRect {
    let box = page.getBoxRect(.cropBox)
    let isSideways = quarterTurns(page.rotationAngle) % 2 == 1
    let shownWidth = isSideways ? box.height : box.width
    let shownHeight = isSideways ? box.width : box.height
    let kept = shownWidth * keptMargin

    let shown = Margins(
      top: max(0, margins.top * shownHeight - kept),
      left: max(0, margins.left * shownWidth - kept),
      bottom: max(0, margins.bottom * shownHeight - kept),
      right: max(0, margins.right * shownWidth - kept))
    let insets = rotated(shown, clockwiseBy: -page.rotationAngle)

    return CGRect(
      x: box.minX + insets.left,
      y: box.minY + insets.bottom,
      width: box.width - insets.left - insets.right,
      height: box.height - insets.top - insets.bottom)
  }

  private static func quarterTurns(_ angle: Int32) -> Int {
    ((Int(angle) / 90) % 4 + 4) % 4
  }

  private static func rotated(_ margins: Margins, clockwiseBy angle: Int32) -> Margins {
    (0..<quarterTurns(angle)).reduce(margins) { turned, _ in
      Margins(top: turned.left, left: turned.bottom, bottom: turned.right, right: turned.top)
    }
  }
}
