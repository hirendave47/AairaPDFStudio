import AppKit
import PDFKit
import SwiftUI

/// Lightweight handle so toolbar controls can drive the AppKit PDFView.
@MainActor
final class PDFViewProxy: ObservableObject {
    weak var primary: PDFView?
    weak var secondary: PDFView?

    func zoomIn() { primary?.zoomIn(nil); secondary?.zoomIn(nil) }
    func zoomOut() { primary?.zoomOut(nil); secondary?.zoomOut(nil) }
    func fitWidth() {
        [primary, secondary].compactMap { $0 }.forEach { view in
            view.autoScales = false
            view.scaleFactor = view.scaleFactorForSizeToFit
        }
    }
    func fitPage() {
        [primary, secondary].compactMap { $0 }.forEach { $0.autoScales = true }
    }
    func goToPage(_ number: Int) {
        guard let view = primary, let document = view.document,
              number >= 1, number <= document.pageCount,
              let page = document.page(at: number - 1) else { return }
        view.go(to: page)
        secondary?.go(to: page)
    }
    func jump(toPage page: Int, rect: CGRect? = nil, zoom: Bool = false) {
        guard let view = primary, let document = view.document,
              page >= 1, page <= document.pageCount,
              let pdfPage = document.page(at: page - 1) else { return }
        if let rect {
            view.go(to: PDFDestination(page: pdfPage, at: CGPoint(x: rect.midX, y: rect.midY)))
        } else {
            view.go(to: pdfPage)
        }
        if zoom { view.scaleFactor = min(4, view.scaleFactor * 1.8) }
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

    private static func scrollView(of view: PDFView) -> NSScrollView? {
        if let scroll = view.documentView?.enclosingScrollView { return scroll }
        for subview in view.subviews {
            if let scroll = subview as? NSScrollView { return scroll }
            if let scroll = subview.subviews.compactMap({ $0 as? NSScrollView }).first { return scroll }
        }
        return nil
    }

    private func attach(source: PDFView, target: PDFView) {
        guard let sourceScroll = Self.scrollView(of: source),
              let sourceClip = Optional(sourceScroll.contentView) else { return }
        sourceClip.postsBoundsChangedNotifications = true
        let observer = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: sourceClip,
            queue: .main) { [weak self, weak source, weak target] _ in
                guard let self, !self.isSyncing,
                      let source, let target,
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

    enum PDFViewProxyRole { case primary, secondary }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.displaysPageBreaks = showPageBreaks
        view.pageShadowsEnabled = false
        view.backgroundColor = .windowBackgroundColor
        view.document = document
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.pageChanged(_:)),
            name: .PDFViewPageChanged,
            object: view)
        register(view)
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        context.coordinator.parent = self
        if view.document !== document {
            view.document = document
        }
        register(view)
        if let document, currentPage >= 1, currentPage <= document.pageCount,
           context.coordinator.lastReportedPage != currentPage {
            if let page = document.page(at: currentPage - 1),
               view.currentPage?.pageRef?.pageNumber != currentPage {
                view.go(to: page)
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

    static func dismantleNSView(_ nsView: PDFView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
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
                  let number = view.document?.index(for: page) else { return }
            lastReportedPage = number + 1
            let target = number + 1
            DispatchQueue.main.async {
                if self.parent.currentPage != target {
                    self.parent.currentPage = target
                }
            }
        }
    }
}
