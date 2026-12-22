import SwiftUI

enum CreateAction: CaseIterable, Hashable {
    case post, drop, edit, studio, audio

    var title: String {
        switch self {
        case .post: return "Post to Feed"
        case .drop: return "New Collab Drop (Extra Key)"
        case .edit: return "Edit Track & Lyrics"
        case .studio: return "Mix & Stems Studio"
        case .audio: return "Import Audio Files"
        }
    }

    var caption: String {
        switch self {
        case .post: return "Publish an audio preview with an optional Extra Key"
        case .drop: return "Share selected tracks with artists privately"
        case .edit: return "Update title, artist, cover art, and .lrc lyrics"
        case .studio: return "EQ, reverb, pitch/speed, looping & AI stems"
        case .audio: return "Add WAV, FLAC, ALAC, or MP3 from Files"
        }
    }

    var icon: String {
        switch self {
        case .post: return "sparkles"
        case .drop: return "key.fill"
        case .edit: return "square.and.pencil"
        case .studio: return "slider.horizontal.3"
        case .audio: return "folder.badge.plus"
        }
    }
}

struct CreateHubSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.signature) private var colors
    @EnvironmentObject private var store: SauceAppStore
    let choose: (CreateAction) -> Void

    private var libraryBusy: Bool { store.scanning || store.savingID != nil || store.changingLibrary }

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text("Create").font(.largeTitle.bold()).tracking(-1.3)
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.subheadline.bold()).frame(width: 38, height: 38)
                        .background(Ink.recessed, in: Circle())
                }.accessibilityLabel("Close")
            }
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(CreateAction.allCases, id: \.self) { action in
                        let waiting = action == .audio && libraryBusy
                        Button { choose(action) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: action.icon).font(.body.weight(.medium))
                                    .foregroundStyle(colors.accent).frame(width: 40, height: 40)
                                    .background(colors.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 13))
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(action.title).font(.subheadline.bold())
                                    Text(waiting ? "Library update in progress…" : action.caption)
                                        .font(.caption).foregroundStyle(Ink.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(Ink.muted)
                            }
                            .multilineTextAlignment(.leading)
                            .padding(.horizontal, 12).padding(.vertical, 11)
                            .contentShape(Rectangle())
                        }.disabled(waiting)
                        if action != .audio { Divider().padding(.leading, 64) }
                    }
                }
                .background(Ink.glass, in: RoundedRectangle(cornerRadius: 22))
                .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(Ink.stroke))
                .padding(.bottom, 16)
            }.scrollBounceBehavior(.basedOnSize)
        }
        .buttonStyle(.plain).foregroundStyle(Ink.primary)
        .padding(.horizontal, 18).padding(.top, 22)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(.ultraThinMaterial)
    }
}
