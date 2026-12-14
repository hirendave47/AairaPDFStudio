import AppKit
import PDFKit
import SwiftUI

/// PDFView subclass that paints non-destructive target overlays for proposed plan operations.
final class HighlightOverlayPDFView: PDFView {
    private let lock = NSLock()
    private nonisolated(unsafe) var highlightsByPage: [Int: [PDFTargetHighlight]] = [:]
    private nonisolated(unsafe) var rawHighlights: [PDFTargetHighlight] = []
    private nonisolated(unsafe) var activeOperationID: String?
    private nonisolated(unsafe) var cachedScale: CGFloat = 1.0

    nonisolated static func pdfPageRect(fromTopLeft rect: CGRect, on page: PDFPage) -> CGRect {
        let displaySize = OCRService.displayPageSize(for: page)
        let upright = CGRect(
            x: rect.minX,
            y: displaySize.height - rect.maxY,
            width: rect.width,
            height: rect.height
        )
        return upright.applying(page.transform(for: .mediaBox).inverted()).standardized
    }

    func updateHighlights(_ items: [PDFTargetHighlight], selectedID: String?) {
        let scale = max(0.5, scaleFactor)
        lock.lock()
        let changed = (rawHighlights != items) || (activeOperationID != selectedID)
        cachedScale = scale
        if changed {
            rawHighlights = items
            activeOperationID = selectedID
            highlightsByPage = Dictionary(grouping: items, by: \.page)
        }
        lock.unlock()

        if changed {
            needsDisplay = true
            documentView?.needsDisplay = true
        }
    }

    override func draw(_ page: PDFPage, to context: CGContext) {
        super.draw(page, to: context)
        guard let doc = page.document else { return }
        let pageNumber = doc.index(for: page) + 1

        lock.lock()
        let items = highlightsByPage[pageNumber]
        let focusedID = activeOperationID
        let scale = cachedScale
        lock.unlock()

        guard let items, !items.isEmpty else { return }
        let baseWidth = CGFloat(min(2.4, max(0.7, 1.35 / scale)))

        context.saveGState()
        for item in items {
            let pageRect = item.isTopLeftSpace
                ? Self.pdfPageRect(fromTopLeft: item.rect, on: page)
                : item.rect.standardized
            guard pageRect.width > 0.5, pageRect.height > 0.5 else { continue }
            let isFocused = (item.operationID == focusedID)
            let tint: NSColor
            switch item.kind {
            case .destructive: tint = .systemRed
            case .annotation: tint = .systemOrange
            case .edit: tint = .systemBlue
            }
            let drawRect = pageRect.insetBy(dx: -1.5, dy: -1.5)
            let path = CGPath(roundedRect: drawRect, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil)
            context.setFillColor(tint.withAlphaComponent(isFocused ? 0.26 : 0.12).cgColor)
            context.addPath(path)
            context.fillPath()
            context.setStrokeColor(tint.withAlphaComponent(isFocused ? 0.95 : 0.62).cgColor)
            context.setLineWidth(isFocused ? baseWidth * 1.65 : baseWidth)
            context.addPath(path)
            context.strokePath()
        }
        context.restoreGState()
    }
}

/// Lightweight handle so toolbar controls can drive the AppKit PDFView instances.
@MainActor
final class PDFViewProxy: ObservableObject {
    weak var primary: PDFView?
    weak var secondary: PDFView?

    func zoomIn() {
        primary?.zoomIn(nil)
        secondary?.zoomIn(nil)
    }

    func zoomOut() {
        primary?.zoomOut(nil)
        secondary?.zoomOut(nil)
    }

    func fitWidth() {
        for view in [primary, secondary].compactMap({ $0 }) {
            guard let page = view.currentPage ?? view.document?.page(at: 0) else { continue }
            let bounds = page.bounds(for: .cropBox)
            let rotated = abs(page.rotation) % 180 != 0
            let pageWidth = max(1, rotated ? bounds.height : bounds.width)
            let visibleWidth = PDFScrollSync.scrollView(of: view)?.contentView.bounds.width ?? view.bounds.width
            let available = max(40, visibleWidth - 24)
            let targetScale = available / pageWidth
            view.autoScales = false
            view.scaleFactor = min(view.maxScaleFactor, max(view.minScaleFactor, targetScale))
        }
    }

    func fitPage() {
        for view in [primary, secondary].compactMap({ $0 }) {
            view.autoScales = true
        }
    }

    func goToPage(_ number: Int) {
        if let primary, let document = primary.document, document.pageCount > 0 {
            let clamped = min(max(1, number), document.pageCount)
            if let page = document.page(at: clamped - 1) {
                primary.go(to: page)
            }
        }
        if let secondary, let secondaryDocument = secondary.document, secondaryDocument.pageCount > 0 {
            let clamped = min(max(1, number), secondaryDocument.pageCount)
            if let secondaryPage = secondaryDocument.page(at: clamped - 1) {
                secondary.go(to: secondaryPage)
            }
        }
    }

    func jump(toPage page: Int, rect: CGRect? = nil, isTopLeftSpace: Bool = false, zoom: Bool = false) {
        guard let view = primary, let document = view.document,
              page >= 1, page <= document.pageCount,
              let pdfPage = document.page(at: page - 1) else { return }
        if let rect {
            let pageRect = isTopLeftSpace
                ? HighlightOverlayPDFView.pdfPageRect(fromTopLeft: rect, on: pdfPage)
                : rect
            let destinationPoint = CGPoint(x: max(0, pageRect.minX - 24), y: pageRect.maxY + 48)
            view.go(to: PDFDestination(page: pdfPage, at: destinationPoint))
        } else {
            view.go(to: pdfPage)
        }
        if zoom { view.scaleFactor = min(view.maxScaleFactor, view.scaleFactor * 1.8) }
    }
}

/// Mirrors vertical scroll position between the original and modified viewers.
@MainActor
final class PDFScrollSync: ObservableObject {
    private var observers: [NSObjectProtocol] = []
    private var isSyncing = false

    func bind(_ first: PDFView, _ second: PDFView) {
        unbind()
        attach(source: first, target: second)
        attach(source: second, target: first)
    }

    static func scrollView(of view: PDFView) -> NSScrollView? {
        if let scroll = view.documentView?.enclosingScrollView { return scroll }
        for subview in view.subviews {
            if let scroll = subview as? NSScrollView { return scroll }
            if let scroll = subview.subviews.compactMap({ $0 as? NSScrollView }).first { return scroll }
        }
        return nil
    }

    private func attach(source: PDFView, target: PDFView) {
        guard let sourceScroll = Self.scrollView(of: source) else { return }
        let sourceClip = sourceScroll.contentView
        sourceClip.postsBoundsChangedNotifications = true
        let observer = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: sourceClip,
            queue: .main
        ) { [weak self, weak source, weak target] _ in
            guard let self, let source, let target else { return }
            MainActor.assumeIsolated {
                guard !self.isSyncing,
                      let sourceScroll = Self.scrollView(of: source),
                      let targetScroll = Self.scrollView(of: target) else { return }
                let sourceClip = sourceScroll.contentView
                let targetClip = targetScroll.contentView
                let sourceHeight = max(1, (sourceClip.documentView?.frame.height ?? 0) - sourceClip.bounds.height)
                let targetHeight = max(0, (targetClip.documentView?.frame.height ?? 0) - targetClip.bounds.height)
                let fraction = min(1, max(0, sourceClip.bounds.origin.y / sourceHeight))
                self.isSyncing = true
                targetClip.scroll(to: NSPoint(x: targetClip.bounds.origin.x,
                                              y: fraction * targetHeight))
                targetScroll.reflectScrolledClipView(targetClip)
                DispatchQueue.main.async { self.isSyncing = false }
            }
        }
        observers.append(observer)
    }

    func unbind() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
    }
}

struct PDFKitView: NSViewRepresentable {
    let document: PDFDocument?
    @Binding var currentPage: Int
    var sync: PDFScrollSync?
    var proxy: PDFViewProxy?
    var role: PDFViewProxyRole = .primary
    var showPageBreaks = true
    var highlights: [PDFTargetHighlight] = []
    var selectedOperationID: String?

    enum PDFViewProxyRole { case primary, secondary }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> HighlightOverlayPDFView {
        let view = HighlightOverlayPDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.displaysPageBreaks = showPageBreaks
        view.pageShadowsEnabled = false
        view.backgroundColor = .windowBackgroundColor
        view.document = document
        view.updateHighlights(highlights, selectedID: selectedOperationID)
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.pageChanged(_:)),
            name: .PDFViewPageChanged,
            object: view
        )
        register(view)
        return view
    }

    func updateNSView(_ view: HighlightOverlayPDFView, context: Context) {
        context.coordinator.parent = self
        if view.document !== document {
            view.document = document
        }
        view.updateHighlights(highlights, selectedID: selectedOperationID)
        register(view)
        if let document, document.pageCount > 0,
           context.coordinator.lastReportedPage != currentPage {
            let clamped = min(max(1, currentPage), document.pageCount)
            if let page = document.page(at: clamped - 1) {
                let visibleIndex = view.currentPage.map { document.index(for: $0) + 1 }
                if visibleIndex != clamped {
                    view.go(to: page)
                }
            }
        }
    }

    private func register(_ view: PDFView) {
        guard let proxy else { return }
        switch role {
        case .primary: proxy.primary = view
        case .secondary: proxy.secondary = view
        }
        if let sync, let primary = proxy.primary, let secondary = proxy.secondary {
            sync.bind(primary, secondary)
        }
    }

    static func dismantleNSView(_ nsView: HighlightOverlayPDFView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
        if let proxy = coordinator.parent.proxy {
            switch coordinator.parent.role {
            case .primary:
                if proxy.primary === nsView { proxy.primary = nil }
            case .secondary:
                if proxy.secondary === nsView { proxy.secondary = nil }
            }
        }
    }

    final class Coordinator: NSObject {
        var parent: PDFKitView
        var lastReportedPage: Int?

        init(_ parent: PDFKitView) {
            self.parent = parent
        }

        @objc func pageChanged(_ notification: Notification) {
            guard let view = notification.object as? PDFView,
                  let page = view.currentPage,
                  let index = view.document?.index(for: page) else { return }
            let target = index + 1
            lastReportedPage = target
            DispatchQueue.main.async {
                if self.parent.currentPage != target {
                    self.parent.currentPage = target
                }
            }
        }
    }
}
