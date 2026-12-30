import SwiftUI

// Papar log sync.
struct LogView: View {
    let logs: [SyncLogEntry]

    var body: some View {
        List(logs) { entry in
            HStack(alignment: .top, spacing: 8) {
                Text(entry.kind.rawValue)
                    .font(.caption2.weight(.semibold))
                    .frame(width: 58, alignment: .leading)
                    .foregroundStyle(color(for: entry.kind))

                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.message)
                        .font(.caption)
                        .textSelection(.enabled)
                    Text(Self.timeFormatter.string(from: entry.date))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)
        }
        .listStyle(.plain)
        .overlay {
            if logs.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "doc.text")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("No log yet")
                        .font(.headline)
                    Text("Press Sync to start.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding()
            }
        }
    }

    private func color(for kind: SyncLogEntry.Kind) -> Color {
        switch kind {
        case .pulled: return .blue
        case .pushed: return .green
        case .skipped: return .secondary
        case .conflict: return .orange
        case .info: return .primary
        case .error: return .red
        case .folder: return .teal
        case .deleted: return .purple
        }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .medium
        return f
    }()
}
