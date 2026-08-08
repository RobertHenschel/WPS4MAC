import Foundation

/// Where the real-folder desktop lives, and the well-known folders the shell
/// bootstraps inside it.
///
/// V2's desktop is a real filesystem folder (founding decision #1), so both the
/// shell and providers occasionally need its path. Before this existed the rule
/// lived only in `WorkspaceController.init`; the People provider's directory
/// index (`40 §4.1`) is the first code outside the shell that must resolve the
/// same folder, and two copies of the rule would silently diverge the first
/// time `WPS_DESKTOP_PATH` is used in a test.
public enum WPSDesktopLocation {
    /// `$WPS_DESKTOP_PATH` when set (tests and alternate desktops), else
    /// `~/WPDesktop`.
    public static var desktopURL: URL {
        if let path = ProcessInfo.processInfo.environment["WPS_DESKTOP_PATH"],
           !path.isEmpty
        {
            return URL(filePath: path)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("WPDesktop", isDirectory: true)
    }

    /// The People convenience folder the shell seeds at startup, and the
    /// **directory boundary**: a person file here is a "known person" that
    /// colors mail green; one anywhere else is a fully functional person that
    /// simply is not in the directory (`40 §2`).
    public static var peopleFolderURL: URL {
        desktopURL.appendingPathComponent("People", isDirectory: true)
    }
}
