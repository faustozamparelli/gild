import AVFoundation
import SwiftUI

/// Full-window list of the saved projects (one level above the editor):
/// open, rename or delete a project, start a new one, and choose the folder
/// where projects are kept. Projects save themselves as you work, and Gild
/// reopens the last one at launch.
struct ProjectsHome: View {
    let editor: Editor
    let theme: Theme

    @ViewState private var projects: [Project] = []
    @ViewState private var renamingID: UUID?
    @ViewState private var renameText = ""
    @ViewState private var confirmingDelete: Project?
    @FocusState private var isRenameFocused: Bool

    private var state: AppState { editor.state }
    private let columns = [GridItem(.adaptive(minimum: 230, maximum: 320), spacing: 16)]

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(theme.divider).frame(height: 1)
            if projects.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "film.stack")
                        .font(.system(size: 34))
                        .foregroundStyle(.tertiary)
                    Text("No projects yet")
                        .font(.title3.weight(.semibold))
                    Text("Click New Project, press Record, or drop a video on the window.")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 16) {
                        ForEach(projects) { project in
                            card(project)
                        }
                    }
                    .padding(20)
                }
            }
            Rectangle().fill(theme.divider).frame(height: 1)
            folderBar
        }
        .background(theme.canvas)
        .onAppear(perform: reload)
        .onChange(of: state.project?.id) { _, _ in reload() }
        .onChange(of: state.store.root) { _, _ in reload() }
        // A recording started by a global shortcut needs the editor's Stop button.
        .onChange(of: state.phase) { _, phase in
            if phase == .recording { editor.showsProjects = false }
        }
        .alert(
            "Delete \"\(confirmingDelete?.name ?? "")\"?",
            isPresented: Binding(get: { confirmingDelete != nil }, set: { if !$0 { confirmingDelete = nil } }),
            presenting: confirmingDelete
        ) { project in
            Button("Delete", role: .destructive) {
                editor.deleteProjectCompletely(id: project.id)
                reload()
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Its clips, transcripts and edits are removed from your Mac. Videos you exported stay where you saved them.")
        }
    }

    private func reload() { projects = state.availableProjects() }

    // MARK: Header and folder

    private var header: some View {
        HStack(spacing: 10) {
            if state.project != nil {
                Button {
                    editor.showsProjects = false
                } label: {
                    Label("Back to Editor", systemImage: "chevron.left")
                }
                .help("Back to the open project (Esc)")
                .keyboardShortcut(.cancelAction)
            }
            Text("Projects")
                .font(.title2.weight(.semibold))
            Spacer()
            Button {
                if state.createNewProject() != nil {
                    editor.showsProjects = false
                }
            } label: {
                Label("New Project", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .disabled(editor.exportProgress != nil)
            .help("Start an empty project (⌘N)")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .padding(.top, 22)  // below the window's traffic lights
        .background(WindowDragArea())
    }

    private var folderBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "folder")
                .foregroundStyle(.secondary)
            Text("Projects are saved in")
                .foregroundStyle(.secondary)
            Button {
                state.revealProjectsFolder()
            } label: {
                Text(state.store.displayPath)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .buttonStyle(.link)
            .help("Show the projects folder in Finder")
            Spacer()
            if state.hasCustomProjectsFolder {
                Button("Use Default") {
                    state.resetProjectsFolder()
                    reload()
                }
                .help("Keep projects in Gild's Application Support folder")
            }
            Button("Change Folder…") {
                state.chooseProjectsFolder()
                reload()
            }
            .help("Choose the folder where Gild keeps all projects")
        }
        .font(.callout)
        .controlSize(.small)
        .disabled(editor.exportProgress != nil)
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    // MARK: Cards

    private func card(_ project: Project) -> some View {
        let isActive = state.project?.id == project.id
        let clipCount = project.editedClips.count
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                open(project)
            } label: {
                ProjectThumbnail(project: project, store: state.store)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(alignment: .topLeading) {
                        if project.exportedAt != nil {
                            Label("Exported", systemImage: "checkmark.circle.fill")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .background(.black.opacity(0.7), in: Capsule())
                                .foregroundStyle(.white)
                                .padding(6)
                        }
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(isActive ? Color.accentColor : theme.border, lineWidth: isActive ? 2 : 1)
                    }
            }
            .buttonStyle(.plain)
            .help("Open \(project.name)")

            if renamingID == project.id {
                TextField("Project name", text: $renameText)
                    .textFieldStyle(.roundedBorder)
                    .focused($isRenameFocused)
                    .onAppear { isRenameFocused = true }
                    .onSubmit { commitRename(project.id) }
                    .onExitCommand { renamingID = nil }
            } else {
                HStack(alignment: .top, spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(project.name)
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text("\(clipCount) \(clipCount == 1 ? "clip" : "clips") · \(formatTime(project.editedDuration)) · \(project.modifiedAt.formatted(.relative(presentation: .named)))")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Button {
                        renameText = project.name
                        renamingID = project.id
                    } label: {
                        Image(systemName: "pencil")
                    }
                    .buttonStyle(.borderless)
                    .help("Rename project")
                    Button {
                        confirmingDelete = project
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help("Delete project and all its files")
                }
                .foregroundStyle(.primary)
            }
        }
    }

    private func open(_ project: Project) {
        if state.project?.id != project.id { state.switchProject(to: project.id) }
        if state.project?.id == project.id { editor.showsProjects = false }
    }

    private func commitRename(_ id: UUID) {
        state.renameProject(id: id, to: renameText)
        renamingID = nil
        reload()
    }
}

/// First frame of a project's first clip (its screen, else its camera).
private struct ProjectThumbnail: View {
    let project: Project
    let store: ProjectStore
    @ViewState private var image: CGImage?

    var body: some View {
        ZStack {
            Rectangle().fill(Color.black.opacity(0.85))
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: "film")
                    .font(.system(size: 24))
                    .foregroundStyle(.white.opacity(0.35))
            }
        }
        .task(id: project.editedClips.first?.fileName) {
            image = await Self.load(project: project, store: store)
        }
    }

    private static func load(project: Project, store: ProjectStore) async -> CGImage? {
        guard let clip = project.editedClips.first,
              let index = clip.tracks.firstIndex(of: .screen) ?? clip.tracks.firstIndex(of: .camera) else { return nil }
        let asset = AVURLAsset(url: store.clipURL(clip, in: project))
        guard let track = try? await asset.loadTrack(withTrackID: CMPersistentTrackID(index + 1)),
              let range = try? await track.load(.timeRange) else { return nil }
        // One video track only: a clip file holds screen and camera tracks.
        let composition = AVMutableComposition()
        guard let target = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              (try? target.insertTimeRange(range, of: track, at: .zero)) != nil else { return nil }
        let generator = AVAssetImageGenerator(asset: composition)
        generator.maximumSize = CGSize(width: 640, height: 360)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
        let time = CMTime(seconds: min(clip.sourceTime(atEditedOffset: 0) + 0.2, max(0, range.duration.seconds - 0.05)),
                          preferredTimescale: 600)
        return try? await generator.image(at: time).image
    }
}
