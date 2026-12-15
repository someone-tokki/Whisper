import QuickLook
import SwiftUI

struct FilePreviewView: View {
    let item: LibraryItem
    var loadSubtitle: (() -> Void)?
    @EnvironmentObject private var library: LibraryViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [SubtitleCue]?

    var body: some View {
        NavigationStack {
            preview
                .navigationTitle(item.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("完成") {
                            dismiss()
                        }
                    }

                    if let rows, !rows.isEmpty {
                        ToolbarItem(placement: .topBarTrailing) {
                            NavigationLink {
                                QuickLookPreview(url: item.url).ignoresSafeArea(edges: .bottom)
                            } label: {
                                Label("查看原文件", systemImage: "doc").labelStyle(.iconOnly)
                            }
                        }
                    }
                    if item.isLoadableSubtitle, let loadSubtitle {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("加载字幕") {
                                loadSubtitle()
                                dismiss()
                            }
                            .tint(.yellow)
                        }
                    }
                }
                .task(id: item.url) {
                    guard item.isLoadableSubtitle else { return }
                    let url = item.url, prefs = library.captionPreferences
                    let parsed = await Task.detached(priority: .userInitiated) {
                        try? SubtitleParser.parse(url: url, encoding: prefs.encoding(for: url).stringEncoding)
                    }.value
                    if !Task.isCancelled { rows = parsed ?? [] }
                }
        }
    }

    @ViewBuilder private var preview: some View {
        if let rows, !rows.isEmpty {
            List(rows) { row in
                VStack(alignment: .leading, spacing: 6) {
                    Text(MediaMetadataFormatter.time(row.start))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Text(row.text).textSelection(.enabled)
                }
                .padding(.vertical, 4)
            }
            .listStyle(.plain)
        } else if item.isLoadableSubtitle && rows == nil {
            ProgressView()
        } else {
            QuickLookPreview(url: item.url).ignoresSafeArea(edges: .bottom)
        }
    }
}

private struct QuickLookPreview: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator {
        Coordinator(url: url)
    }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {
        context.coordinator.url = url
        controller.reloadData()
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL

        init(url: URL) {
            self.url = url
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
            1
        }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}
