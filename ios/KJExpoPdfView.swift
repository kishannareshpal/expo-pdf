import CoreGraphics
import ExpoModulesCore
import PDFKit
import SwiftUI

class KJExpoPdfView: ExpoView {
  // MARK: - Defaults
  static let DEFAULT_PAGING_ENABLED = false
  static let DEFAULT_DOUBLE_TAP_ZOOM_ENABLED = true
  static let DEFAULT_HORIZONTAL_MODE_ENABLED = false
  static let DEFAULT_PAGE_GAP = 0
  static let DEFAULT_CONTENT_PADDING = UIEdgeInsets.zero
  static let DEFAULT_FIT_MODE = FitMode.both
  static let DEFAULT_AUTO_SCALE_ENABLED = true
  static let DEFAULT_PAGE_COLOR_INVERTED_ENABLED = false
  static let DEFAULT_CROP_MARGINS_ENABLED = false
  static let DEFAULT_SCROLLS_TO_TOP = true

  let onLoadComplete = EventDispatcher()
  let onPageChanged = EventDispatcher()
  let onError = EventDispatcher()

  enum ErrorCode: String, Codable {
    case invalidUri = "invalid_uri"
    case invalidDocument = "invalid_document"
    case passwordRequired = "password_required"
    case passwordIncorrect = "password_incorrect"
  }

  private let pdfView = PDFView()

  private var lastLayoutBounds: CGRect = .zero
  private var isFirstLayoutComplete: Bool = false

  // - MARK: Props
  private var documentURL: URL? = nil
  private var password: String? = nil
  private var isPagingEnabled: Bool = DEFAULT_PAGING_ENABLED
  private var isDoubleTapZoomEnabled: Bool = DEFAULT_DOUBLE_TAP_ZOOM_ENABLED
  private var isHorizontalModeEnabled: Bool = DEFAULT_HORIZONTAL_MODE_ENABLED
  private var pageGap: Int = DEFAULT_PAGE_GAP
  private var contentPadding: UIEdgeInsets = DEFAULT_CONTENT_PADDING
  private var fitMode: FitMode = DEFAULT_FIT_MODE
  private var isAutoScaleEnabled: Bool = DEFAULT_AUTO_SCALE_ENABLED
  private var isPageColorInverted: Bool = DEFAULT_PAGE_COLOR_INVERTED_ENABLED
  private var isCropMarginsEnabled: Bool = DEFAULT_CROP_MARGINS_ENABLED
  private var scrollsToTop: Bool = DEFAULT_SCROLLS_TO_TOP

  private var needsReload: Bool = false
  /// Tells a load that is still measuring margins that a newer one has replaced it.
  private var currentLoad: Int = 0

  required init(appContext: AppContext? = nil) {
    super.init(appContext: appContext)

    clipsToBounds = true

    // Set the primitive PdfView's content background to transparent so that it inherits
    // the color from the React Native view (ExpoView), as defined by the
    // style prop in the component (`style={{ backgroundColor: '#eee' }}`).
    self.pdfView.backgroundColor = .clear

    // We calculate the scaling manually via PDFView.scaleToFit(contentPadding:) and don't rely
    // on native autoscaling because it doesn't take into account the content padding.
    // - TODO: Maybe allow native autoscaling if no content padding is set? as that's the only reason we need the manual method.
    self.pdfView.autoScales = false

    addSubview(pdfView)
    setupListeners()
  }

  override func layoutSubviews() {
    // This method sometimes gets called with either one of bounds.height or bounds.width set as 0 initially
    // so we defer until both values are available.
    // - By delaying calling until the size in both dimensions are correct we are able to prevent duplicate measurements
    // and detect the initial layout action.
    let bothNewBoundsAreSet = bounds.width > 0 && bounds.height > 0
    let previousBoundsAreSet = self.lastLayoutBounds.width > 0 || self.lastLayoutBounds.height > 0
    let finishedInitialLayout = bothNewBoundsAreSet || previousBoundsAreSet
    if !finishedInitialLayout {
      return
    }

    super.layoutSubviews()
    self.pdfView.frame = bounds
    self.lastLayoutBounds = bounds

    // Force auto scale the document to fit the view on the intial layout by default
    // - Do not autoscale on subsequent layouts if the consumer has manually disabled it
    if !self.isFirstLayoutComplete || self.isAutoScaleEnabled {
      // Maintain insets on rotation and reset the reading position (current scroll position) only on
      // the first layout.
      self.autoScale(resetScrollOffset: !self.isFirstLayoutComplete)
    }

    self.isFirstLayoutComplete = true
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
  }

  func setUri(_ uri: String) {
    guard let parsedURL = URL(string: uri) else {
      reportError(.invalidUri, "Invalid URI provided: \(uri)")
      return
    }

    self.documentURL = parsedURL
    self.needsReload = true
  }

  func setPassword(_ password: String?) {
    self.password = password

    // Reload the PDF as it needs to perform the unlock attempt
    // if password has been set, or lock if password's been removed
    if self.pdfView.document?.isLocked == true {
      self.needsReload = true
    }
  }

  func setCropMarginsEnabled(_ enabled: Bool?) {
    let isEnabled = enabled ?? Self.DEFAULT_CROP_MARGINS_ENABLED
    guard isEnabled != self.isCropMarginsEnabled else { return }

    self.isCropMarginsEnabled = isEnabled
    self.needsReload = true
  }

  func setScrollsToTop(_ enabled: Bool?) {
    self.scrollsToTop = enabled ?? Self.DEFAULT_SCROLLS_TO_TOP
    self.pdfView.applyScrollsToTop(self.scrollsToTop)
  }

  /// Loads once all the props are set, as more than one of them can need it.
  func didUpdateProps() {
    guard self.needsReload else { return }

    self.needsReload = false
    self.reloadPdf()
  }

  func setPagingEnabled(_ enabled: Bool?) {
    self.isPagingEnabled = enabled ?? Self.DEFAULT_PAGING_ENABLED
    self.pdfView.displayMode = self.isPagingEnabled ? .singlePage : .singlePageContinuous
  }

  func setDoubleTapZoomEnabled(_ enabled: Bool?) {
    self.isDoubleTapZoomEnabled = enabled ?? Self.DEFAULT_DOUBLE_TAP_ZOOM_ENABLED
    self.pdfView.toggleDoubleTapToZoom(self.isDoubleTapZoomEnabled)
  }

  func setHorizontalModeEnabled(_ enabled: Bool?) {
    self.isHorizontalModeEnabled = enabled ?? Self.DEFAULT_HORIZONTAL_MODE_ENABLED
    self.pdfView.displayDirection = self.isHorizontalModeEnabled ? .horizontal : .vertical
  }

  func setPageGap(_ gap: Int?) {
    self.pageGap = gap ?? Self.DEFAULT_PAGE_GAP
    self.pdfView.pageBreakMargins = UIEdgeInsets(
      top: 0,
      left: 0,
      bottom: isHorizontalModeEnabled ? 0 : CGFloat(pageGap),
      right: isHorizontalModeEnabled ? CGFloat(pageGap) : 0
    )

    // PDFView pageBreakMargins not only apply insets between the pages, but also around the pages
    // which is not what we always want - expo-pdf only uses pageBreakMargins for inter page spacing
    // and we use our contentPadding for the spacing around the document.
    // - Subtract the PDFView pageBreakMargins to prevent double spacing
    var padding = self.contentPadding
    let margins = self.pdfView.pageBreakMargins

    padding = UIEdgeInsets(
      top: padding.top - margins.top,
      left: padding.left - margins.left,
      bottom: padding.bottom - margins.bottom,
      right: padding.right - margins.right
    )
    self.pdfView.scaleToFit(
      contentPadding: self.contentPadding, fitMode: self.fitMode, resetScrollOffset: false)
  }

  func setContentPadding(_ padding: UIEdgeInsets?) {
    self.contentPadding = padding ?? Self.DEFAULT_CONTENT_PADDING

    // PDFView pageBreakMargins not only apply insets between the pages, but also around the pages
    // which is not what we always want - expo-pdf only uses pageBreakMargins for inter page spacing
    // and we use our contentPadding for the spacing around the document.
    // - Subtract the PDFView pageBreakMargins to prevent double spacing
    var padding = self.contentPadding
    let margins = self.pdfView.pageBreakMargins

    padding = UIEdgeInsets(
      top: padding.top - margins.top,
      left: padding.left - margins.left,
      bottom: padding.bottom - margins.bottom,
      right: padding.right - margins.right
    )
    self.pdfView.scaleToFit(
      contentPadding: self.contentPadding, fitMode: self.fitMode, resetScrollOffset: false)
  }

  func setFitMode(_ mode: FitMode?) {
    self.fitMode = mode ?? Self.DEFAULT_FIT_MODE

    self.pdfView.scaleToFit(
      contentPadding: self.contentPadding, fitMode: self.fitMode, resetScrollOffset: false)
  }
  
  func setPageColorInverted(_ enabled: Bool?) {
    self.isPageColorInverted = enabled ?? Self.DEFAULT_PAGE_COLOR_INVERTED_ENABLED
    
    self.pdfView.layer.compositingFilter = self.isPageColorInverted ? "differenceBlendMode" : nil
  }

  func setAutoScaleEnabled(_ enabled: Bool?) {
    self.isAutoScaleEnabled = enabled ?? Self.DEFAULT_AUTO_SCALE_ENABLED

    // Re-scale because a consumer will always expect a change when changing this prop.
    if enabled == true {
      self.pdfView.scaleToFit(
        contentPadding: self.contentPadding, fitMode: self.fitMode, resetScrollOffset: true)
    }
  }

  @objc private func handlePageChange() {
    guard
      let page = pdfView.currentPage,
      let document = pdfView.document
    else { return }

    onPageChanged([
      "pageIndex": document.index(for: page),
      "pageCount": document.pageCount,
    ])
  }

  @objc private func handleDocumentChanged() {
    guard 
      let document = pdfView.document 
    else { return }
    
    DispatchQueue.main.async {
      self.onLoadComplete([
        "pageCount": document.pageCount
      ])
    }
  }

  private func reloadPdf() {
    self.currentLoad += 1

    guard let document = self.loadDocument() else {
      return
    }

    if document.isLocked {
      if let password = self.password {
        let unlocked = document.unlock(withPassword: password)
        if !unlocked {
          reportError(
            .passwordIncorrect,
            "The provided password was incorrect"
          )
        }
      } else {
        reportError(
          .passwordRequired,
          "PDF requires a password, but no password was provided"
        )
      }
    }

    guard self.isCropMarginsEnabled, !document.isLocked, let documentURL else {
      self.show(document)
      return
    }

    let load = self.currentLoad
    let password = self.password
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let cropBoxes = MarginCropper.cropBoxes(url: documentURL, password: password)
      DispatchQueue.main.async {
        guard let self, load == self.currentLoad else { return }
        for (index, cropBox) in cropBoxes {
          document.page(at: index)?.setBounds(cropBox, for: .cropBox)
        }
        self.show(document)
      }
    }
  }

  private func show(_ document: PDFDocument) {
    self.pdfView.document = document
    self.pdfView.applyScrollsToTop(self.scrollsToTop)

    self.autoScale(resetScrollOffset: true)
  }

  private func loadDocument() -> PDFDocument? {
    guard let documentURL else {
      return nil
    }

    guard ["file"].contains(self.documentURL?.scheme?.lowercased()) else {
      reportError(
        .invalidUri,
        "URL scheme '\(self.documentURL?.scheme ?? "unknown")' is not supported"
      )
      return nil
    }

    guard let document: PDFDocument = PDFDocument(url: documentURL) else {
      self.reportError(
        .invalidDocument,
        "Failed to load the PDF document"
      )
      return nil
    }

    return document
  }

  private func autoScale(resetScrollOffset: Bool) {
    // Dispatch async to allow PDFView to finish its initial layout
    DispatchQueue.main.async {
      self.pdfView.scaleToFit(
        contentPadding: self.contentPadding,
        fitMode: self.fitMode,
        resetScrollOffset: resetScrollOffset
      )
    }
  }

  private func setupListeners() {
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handlePageChange),
      name: .PDFViewPageChanged,
      object: pdfView
    )
    
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handleDocumentChanged),
      name: .PDFViewDocumentChanged,
      object: pdfView
    )
  }

  private func reportError(_ code: ErrorCode, _ message: String) {
    onError([
      "code": code.rawValue,
      "message": message,
    ])
  }
}
