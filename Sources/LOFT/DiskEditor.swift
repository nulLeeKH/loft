import LOFTCore

/// The disk editor sheet's state: the disk being edited and its unsaved draft. It lives above the
/// sheet, so the window can size itself to the draft. The draft is replaced only when another disk
/// is picked, the edited disk disappears, or a save hands back the profile exactly as stored.
/// It never re-reads the disk list after a save, because that list may not have caught up yet.
struct DiskEditor: Equatable {
    private(set) var selection: ProfileID?
    var draft: DiskDraft

    init(selection: ProfileID?, disks: [DiskPresentation]) {
        let selected = selection.flatMap { id in disks.first { $0.id == id } }
        self.selection = selected?.id
        draft = selected.map { DiskDraft($0.profile, keepConnected: $0.keepConnected) } ?? DiskDraft()
    }

    /// Picking the disk already being edited keeps its unsaved changes.
    mutating func select(_ id: ProfileID?, in disks: [DiskPresentation]) {
        guard id != selection else { return }
        self = DiskEditor(selection: id, disks: disks)
    }

    mutating func didSave(_ profile: NASProfile) {
        let keepConnected = draft.keepConnected
        selection = profile.id
        draft = DiskDraft(profile, keepConnected: keepConnected)
    }

    /// Follows a removed disk to the first remaining one. Any other list change leaves the draft alone.
    mutating func disksChanged(_ disks: [DiskPresentation]) {
        guard let selection, !disks.contains(where: { $0.id == selection }) else { return }
        self = DiskEditor(selection: disks.first?.id, disks: disks)
    }
}
