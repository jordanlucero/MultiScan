import SwiftUI

struct ProgressPopover: View {
    let donePageCount: Int
    let totalPageCount: Int
    /// `false` when there is no project to show progress for (the Progress window with no project in front): the counts give way to "No active project".
    var hasProject: Bool = true

    private var progress: Double {
        guard totalPageCount > 0 else { return 0 }
        return Double(donePageCount) / Double(totalPageCount)
    }

    var body: some View {
        VStack(spacing: 8) {
            ProgressView(value: progress)
                .progressViewStyle(.linear)
                // Only the bar: the text is all there is to read then.
                .opacity(hasProject ? 1 : 0.5)
                // The texts say the same, and what it is a percentage of.
                .accessibilityHidden(true)

            HStack {
                if hasProject {
                    Text("\(donePageCount) of \(totalPageCount) pages completed", comment: "Progress indicator showing amount of reviewed pages that are considered 'completed'")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)

                    Spacer()

                    Text(Document.percentReviewed(donePageCount, of: totalPageCount), format: .percent)
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                } else {
                    Text("No active project", comment: "Progress window: shown in place of the page counts when no project is open in any window")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)

                    Spacer()
                }
            }
        }
        .accessibilityElement(children: .combine)
        .padding()
        .frame(idealWidth: 280)
    }
}

#Preview("English") {
    ProgressPopover(donePageCount: 1, totalPageCount: 100)
        .environment(\.locale, Locale(identifier: "en"))
}

#Preview("es-419") {
    ProgressPopover(donePageCount: 1, totalPageCount: 100)
        .environment(\.locale, Locale(identifier: "es-419"))
}
