import AppKit
import PDFKit
import SwiftUI

struct Badge: View {
    let text: String
    var color: Color = .secondary

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.16), in: Capsule())
            .foregroundStyle(color)
    }
}

struct SectionHeader: View {
    let title: String
    var systemImage: String?
    var trailing: AnyView?

    init(_ title: String, systemImage: String? = nil) {
        self.title = title
        self.systemImage = systemImage
        self.trailing = nil
    }

    init<T: View>(_ title: String, systemImage: String? = nil, @ViewBuilder trailing: () -> T) {
        self.title = title
        self.systemImage = systemImage
        self.trailing = AnyView(trailing())
    }

    var body: some View {
        HStack(spacing: 6) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.7)
                .foregroundStyle(.secondary)
            Spacer()
            if let trailing { trailing }
        }
    }
}

struct StatusDot: View {
    let color: Color
    var pulsing = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 7, height: 7)
            .shadow(color: color.opacity(0.6), radius: pulsing ? 3 : 0)
    }
}

struct EmptyWorkspaceView: View {
    @Binding var isTargeted: Bool
    let onOpen: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: isTargeted ? "arrow.down.doc.fill" : "doc.richtext")
                .font(.system(size: 52, weight: .light))
                .foregroundStyle(isTargeted ? Color.accentColor : Color.secondary)
            VStack(spacing: 6) {
                Text(isTargeted ? "Drop to open" : "Open a PDF to begin")
                    .font(.title2.weight(.semibold))
                Text("Everything runs on this Mac. Documents never leave the machine.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Button(action: onOpen) {
                Label("Open PDF…", systemImage: "folder")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .accessibilityLabel("Open a PDF document")
            Text("⌘O")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(isTargeted ? Color.accentColor : Color.secondary.opacity(0.25),
                              style: StrokeStyle(lineWidth: 2, dash: [7]))
                .padding(24)
        )
    }
}

// MARK: - Thumbnails

@MainActor
final class ThumbnailProvider {
    static let shared = ThumbnailProvider()

    private let cache: NSCache<NSString, NSImage> = {
        let store = NSCache<NSString, NSImage>()
        store.countLimit = 150
        store.totalCostLimit = 64 * 1_048_576
        return store
    }()

    func thumbnail(for document: PDFDocument, page: Int, width: CGFloat = 150) -> NSImage? {
        let docKey: String
        if let url = document.documentURL {
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate?.timeIntervalSince1970) ?? 0
            docKey = "\(url.path)#\(Int(mtime))"
        } else {
            docKey = "mem-\(ObjectIdentifier(document).hashValue)"
        }
        let cacheKey = "\(docKey)-p\(page)-w\(Int(width))" as NSString
        if let cached = cache.object(forKey: cacheKey) {
            return cached
        }
        guard let pdfPage = document.page(at: page - 1) else { return nil }
        let bounds = pdfPage.bounds(for: .cropBox)
        let rotated = abs(pdfPage.rotation) % 180 != 0
        let displayWidth = max(1, rotated ? bounds.height : bounds.width)
        let displayHeight = max(1, rotated ? bounds.width : bounds.height)
        let scale = width / displayWidth
        let size = NSSize(width: width, height: displayHeight * scale)
        let image = pdfPage.thumbnail(of: size, for: .cropBox)
        let cost = max(1, Int(size.width * size.height * 4))
        cache.setObject(image, forKey: cacheKey, cost: cost)
        return image
    }

    func removeAll() {
        cache.removeAllObjects()
    }
}

struct PageThumbnail: View {
    let document: PDFDocument
    let pageNumber: Int
    let width: CGFloat
    var isSelected = false

    @State private var image: NSImage?

    private var taskKey: String {
        "\(document.documentURL?.path ?? "mem")-\(ObjectIdentifier(document).hashValue)-\(pageNumber)-\(Int(width))"
    }

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                Rectangle().fill(Color(nsColor: .controlBackgroundColor))
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .padding(2)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(width: width, height: width * 1.35)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(isSelected ? Color.accentColor : Color.secondary.opacity(0.2),
                                  lineWidth: isSelected ? 2 : 0.5)
            )
            Text("\(pageNumber)")
                .font(.system(size: 9, weight: isSelected ? .bold : .regular))
                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Page \(pageNumber)\(isSelected ? ", selected" : "")")
        .task(id: taskKey) {
            image = ThumbnailProvider.shared.thumbnail(for: document, page: pageNumber, width: width)
        }
    }
}

// MARK: - Feature rows

struct KeyValueRow: View {
    let key: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(key)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 82, alignment: .leading)
            Text(value)
                .font(.caption)
                .textSelection(.enabled)
                .lineLimit(3)
            Spacer(minLength: 0)
        }
    }
}

struct InfoBanner: View {
    let text: String
    var color: Color = .orange
    var icon: String = "exclamationmark.triangle.fill"

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: icon).foregroundStyle(color)
            Text(text)
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
    }
}
