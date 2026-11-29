import LOFTCore

/// The Disks tab's editing state: the selected disk and its unsaved draft. It lives above the tab
/// view, so switching tabs keeps unsaved edits. The draft is replaced only when the user picks
/// another disk, the selected disk disappears, or a save hands back the profile exactly as stored.
/// It never re-reads the disk list after a save, because that list may not have caught up yet.
struct DiskEditor: Equatable {
    private(set) var selection: ProfileID?
    var draft: DiskDraft

    init(selection: ProfileID?, disks: [DiskPresentation]) {
        let selected = selection.flatMap { id in disks.first { $0.id == id } }
        self.selection = selected?.id
        draft = selected.map { DiskDraft($0.profile) } ?? DiskDraft()
    }

    /// Picking the disk already being edited keeps its unsaved changes.
    mutating func select(_ id: ProfileID?, in disks: [DiskPresentation]) {
        guard id != selection else { return }
        self = DiskEditor(selection: id, disks: disks)
    }

    mutating func didSave(_ profile: NASProfile) {
        selection = profile.id
        draft = DiskDraft(profile)
    }

    /// Follows a removed disk to the first remaining one. Any other list change leaves the draft alone.
    mutating func disksChanged(_ disks: [DiskPresentation]) {
        guard let selection, !disks.contains(where: { $0.id == selection }) else { return }
        self = DiskEditor(selection: disks.first?.id, disks: disks)
    }
}
