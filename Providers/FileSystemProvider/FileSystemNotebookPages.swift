import AppKit
import Foundation
import WPSKit

extension FileSystemObjectProvider {
    public func notebookPages(for object: WPObject) async -> [ProviderNotebookPage] {
        guard let url = object.uri.fileURL else { return [] }
        var pages: [ProviderNotebookPage] = []
        if object is FSVolume {
            pages.append(
                ProviderNotebookPage(
                    descriptor: NotebookPageDescriptor(
                        id: "org.wps.provider.filesystem.page.volume", title: "Volume"),
                    makeController: { VolumePageController(url: url) }))
        }
        pages.append(
            ProviderNotebookPage(
                descriptor: NotebookPageDescriptor(
                    id: "org.wps.provider.filesystem.page.permissions", title: "Permissions"),
                makeController: { PermissionsPageController(url: url) }))
        return pages
    }
}

// MARK: - Layout helpers (plugin-local)

@MainActor
private func label(_ text: String, bold: Bool = false) -> NSTextField {
    let field = NSTextField(labelWithString: text)
    field.font = bold
        ? NSFont.systemFont(ofSize: 12, weight: .bold)
        : NSFont.systemFont(ofSize: 12)
    field.textColor = .black
    return field
}

@MainActor
private func pageView(stacking views: [NSView], spacing: CGFloat = 12) -> NSView {
    let container = NSView()
    let stack = NSStackView(views: views)
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = spacing
    stack.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(stack)
    NSLayoutConstraint.activate([
        stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
        stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 4),
        stack.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -4),
    ])
    return container
}

@MainActor
private func groupBox(title: String, content: NSView) -> NSBox {
    let box = NSBox()
    box.title = title
    box.titleFont = NSFont.systemFont(ofSize: 12, weight: .bold)
    content.translatesAutoresizingMaskIntoConstraints = false
    box.contentView = NSView()
    box.contentView!.addSubview(content)
    NSLayoutConstraint.activate([
        content.topAnchor.constraint(equalTo: box.contentView!.topAnchor, constant: 6),
        content.leadingAnchor.constraint(equalTo: box.contentView!.leadingAnchor, constant: 10),
        content.trailingAnchor.constraint(equalTo: box.contentView!.trailingAnchor, constant: -10),
        content.bottomAnchor.constraint(equalTo: box.contentView!.bottomAnchor, constant: -6),
    ])
    return box
}

@MainActor
private func presentFileError(_ message: String, _ error: Error) {
    let alert = NSAlert()
    alert.messageText = message
    alert.informativeText = error.localizedDescription
    alert.alertStyle = .warning
    alert.runModal()
}

// MARK: - Permissions page

/// Editable POSIX ownership and permission bits, in the Warp 4 group-box
/// style of the File page (reference/notebook-warp4-file-page.png). Changes
/// apply instantly; a change the user lacks rights for shows an error and the
/// controls revert to what is actually on disk.
@MainActor
final class PermissionsPageController: NSObject, NotebookPageController {
    let view: NSView

    private let url: URL
    private let ownerField = NSTextField(string: "")
    private let groupField = NSTextField(string: "")
    private let ownerIDLabel = label("")
    private let groupIDLabel = label("")
    /// checkboxes[class][bit]: classes owner/group/others, bits r/w/x.
    private var checkboxes: [[NSButton]] = []

    private struct Snapshot {
        var owner: String
        var group: String
        var mode: Int
    }
    private var snapshot: Snapshot?

    init(url: URL) {
        self.url = url

        for field in [ownerField, groupField] {
            field.font = NSFont.systemFont(ofSize: 12)
            NSLayoutConstraint.activate([field.widthAnchor.constraint(equalToConstant: 140)])
        }

        let ownershipGrid = NSGridView(views: [
            [label("Owner:", bold: true), ownerField, ownerIDLabel],
            [label("Group:", bold: true), groupField, groupIDLabel],
        ])
        ownershipGrid.rowSpacing = 6
        ownershipGrid.columnSpacing = 10

        var grid: [[NSView]] = [
            [label(""), label("Read", bold: true), label("Write", bold: true),
             label("Execute", bold: true)]
        ]
        var boxes: [[NSButton]] = []
        for className in ["Owner", "Group", "Others"] {
            var row: [NSButton] = []
            for _ in 0..<3 {
                let box = NSButton(checkboxWithTitle: "", target: nil, action: nil)
                row.append(box)
            }
            boxes.append(row)
            grid.append([label(className, bold: true)] + row)
        }
        checkboxes = boxes
        let permissionsGrid = NSGridView(views: grid)
        permissionsGrid.rowSpacing = 4
        permissionsGrid.columnSpacing = 24

        view = pageView(stacking: [
            groupBox(title: "Ownership", content: ownershipGrid),
            groupBox(title: "Permissions", content: permissionsGrid),
        ])

        super.init()

        ownerField.target = self
        ownerField.action = #selector(ownerChanged(_:))
        groupField.target = self
        groupField.action = #selector(groupChanged(_:))
        for row in checkboxes {
            for box in row {
                box.target = self
                box.action = #selector(permissionToggled(_:))
            }
        }
        reloadFromDisk()
    }

    func pageDidLoad() {
        snapshot = readDisk()
    }

    func undoToSnapshot() {
        guard let snapshot else { return }
        do {
            try FileManager.default.setAttributes(
                [
                    .posixPermissions: NSNumber(value: snapshot.mode),
                    .ownerAccountName: snapshot.owner,
                    .groupOwnerAccountName: snapshot.group,
                ], ofItemAtPath: url.path)
        } catch {
            presentFileError("Could not restore permissions", error)
        }
        reloadFromDisk()
    }

    func restoreDefaults() {
        // Permissions have no application default; Default reverts like Undo.
        undoToSnapshot()
    }

    // MARK: State

    private func readDisk() -> Snapshot? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        else { return nil }
        return Snapshot(
            owner: attributes[.ownerAccountName] as? String ?? "",
            group: attributes[.groupOwnerAccountName] as? String ?? "",
            mode: (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0)
    }

    private func reloadFromDisk() {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        else { return }
        ownerField.stringValue = attributes[.ownerAccountName] as? String ?? ""
        groupField.stringValue = attributes[.groupOwnerAccountName] as? String ?? ""
        let ownerID = (attributes[.ownerAccountID] as? NSNumber)?.stringValue ?? "?"
        let groupID = (attributes[.groupOwnerAccountID] as? NSNumber)?.stringValue ?? "?"
        ownerIDLabel.stringValue = "(uid \(ownerID))"
        groupIDLabel.stringValue = "(gid \(groupID))"

        let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        for (classIndex, row) in checkboxes.enumerated() {
            let shift = (2 - classIndex) * 3
            for (bitIndex, box) in row.enumerated() {
                let mask = (0b100 >> bitIndex) << shift
                box.state = mode & mask != 0 ? .on : .off
            }
        }
    }

    private var modeFromCheckboxes: Int {
        var mode = 0
        for (classIndex, row) in checkboxes.enumerated() {
            let shift = (2 - classIndex) * 3
            for (bitIndex, box) in row.enumerated() where box.state == .on {
                mode |= (0b100 >> bitIndex) << shift
            }
        }
        return mode
    }

    // MARK: Actions (instant apply, revert on failure)

    @objc private func permissionToggled(_ sender: Any?) {
        apply([.posixPermissions: NSNumber(value: modeFromCheckboxes)],
              errorMessage: "Could not change permissions")
    }

    @objc private func ownerChanged(_ sender: Any?) {
        apply([.ownerAccountName: ownerField.stringValue],
              errorMessage: "Could not change the owner")
    }

    @objc private func groupChanged(_ sender: Any?) {
        apply([.groupOwnerAccountName: groupField.stringValue],
              errorMessage: "Could not change the group")
    }

    private func apply(_ attributes: [FileAttributeKey: Any], errorMessage: String) {
        do {
            try FileManager.default.setAttributes(attributes, ofItemAtPath: url.path)
        } catch {
            presentFileError(errorMessage, error)
        }
        reloadFromDisk()
    }
}

// MARK: - Volume page

/// Read-only volume facts: capacity, free space, filesystem format.
@MainActor
final class VolumePageController: NSObject, NotebookPageController {
    let view: NSView

    init(url: URL) {
        let values = try? url.resourceValues(forKeys: [
            .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
            .volumeLocalizedFormatDescriptionKey, .volumeNameKey,
        ])
        let formatter = ByteCountFormatter()
        let capacity = values?.volumeTotalCapacity.map {
            formatter.string(fromByteCount: Int64($0))
        } ?? "Unknown"
        let available = values?.volumeAvailableCapacity.map {
            formatter.string(fromByteCount: Int64($0))
        } ?? "Unknown"
        let format = values?.volumeLocalizedFormatDescription ?? "Unknown"
        let name = values?.volumeName ?? url.lastPathComponent

        let grid = NSGridView(views: [
            [label("Volume:", bold: true), label(name)],
            [label("Capacity:", bold: true), label(capacity)],
            [label("Available:", bold: true), label(available)],
            [label("Format:", bold: true), label(format)],
            [label("Mount point:", bold: true), label(url.path)],
        ])
        grid.rowSpacing = 6
        grid.columnSpacing = 12
        view = pageView(stacking: [grid])
        super.init()
    }

    func pageDidLoad() {}
    func undoToSnapshot() {}
    func restoreDefaults() {}
}

