# WPS4MAC

An **OS/2 Warp 4 Workplace Shell for macOS.**

Not an OS/2-*inspired* file manager — an attempt at the real thing: the SOM-style
object class tree, a desktop that is a genuine filesystem folder, per-object
metadata carried in extended attributes the way OS/2 carried it in `.CLASSINFO`
EAs, an `OS2.INI`-analog store for abstract objects and the handle registry, and
the dormant → awake object lifecycle with an `HOBJECT`-style handle map.

Objects come from **providers**: separately-compiled plugin bundles the shell
discovers at launch and registers by URI scheme. This first public release ships
**the shell and the FileSystem provider only.**

---

## Requirements

| | |
|---|---|
| **macOS** | 26.0 or later (the deployment target is 26.0 — it will not run on 15 or earlier) |
| **Xcode** | 26 or later, with the macOS 26 SDK. Swift 6 with `SWIFT_STRICT_CONCURRENCY=complete`. |
| **XcodeGen** | Required. `WPS.xcodeproj` is *generated* from `project.yml` and is deliberately not committed. Install with `brew install xcodegen`. |
| **Apple Developer account** | **Not needed.** The project signs ad-hoc ("Sign to Run Locally") out of the box. |
| **Disk** | ~1 GB for build intermediates; the built `WPS.app` is about 14 MB. |
| **Network** | None to build. No packages are fetched and no runtime is downloaded. |

To build and run the shell there is no Python, no CocoaPods, no SwiftPM
dependency, and no third-party code of any kind — it is Swift, AppKit, and the
system SQLite.

Two **optional** features reach outside that, and only if you deliberately turn
them on from a notebook page: the local-LLM pages shell out to a Python
interpreter you point them at (`mlx-lm` and friends, see
`WPS/LLM/Resources/llm-requirements.txt`), and the Frontier-model pages invoke a
vendor CLI you have already installed and authenticated. Untouched, neither runs
and neither is needed.

---

## How to install

```bash
git clone git@github.com:RobertHenschel/WPS4MAC.git
cd WPS4MAC
```

```bash
brew install xcodegen
```

**1. Generate the Xcode project** (re-run this any time `project.yml` changes):

```bash
xcodegen
```

**2. Build:**

```bash
xcodebuild -project WPS.xcodeproj -scheme WPS -configuration Debug -derivedDataPath build build
```

**3. Install the app** — either copy it into `/Applications`:

```bash
cp -R build/Build/Products/Debug/WPS.app /Applications/
```

...or just run it where it was built:

```bash
open build/Build/Products/Debug/WPS.app
```

**4. First launch** creates `~/WPDesktop` — a real directory that *is* the WPS
desktop — and populates it with `Templates`, `Drives`, `Tags`, and `People`
folders. Everything you put on the desktop is an ordinary file or folder you can
also reach from Finder or the shell.

### Running the tests

```bash
xcodebuild -project WPS.xcodeproj -scheme WPS -configuration Debug -derivedDataPath build test
```

775 tests, ~2 seconds. They cover the kit's runtime spine and the shell's pure
decision logic; the view code is verified by hand.

### Signing with your own identity (optional)

Ad-hoc signatures change on every build, so macOS treats each rebuild as a new
app and re-prompts for Keychain access. Nothing in this build uses the Keychain
except the optional Frontier-model API keys, so it rarely matters. If you want a
stable identity anyway, replace these two lines in `project.yml` under
`settings: base:` and re-run `xcodegen`:

```yaml
    CODE_SIGN_IDENTITY: "Apple Development"
    DEVELOPMENT_TEAM: YOURTEAMID
```

---

## How to delete

Nothing here uses an installer, a daemon, or a privileged helper, so removal is
just deleting files. **Step 3 deletes your desktop contents** — read it before
running it.

**1. Quit WPS.**

**2. Remove the app:**

```bash
rm -rf /Applications/WPS.app
```

**3. Remove the desktop — this is real data.** `~/WPDesktop` holds every file and
folder you put on the WPS desktop. Look inside first; move anything you want to
keep out of it.

```bash
rm -rf ~/WPDesktop
```

**4. Remove the object store** (the `OS2.INI` analog: handle registry, abstract
objects, tags, saved searches, LLM settings, and any provider bundles you
installed by hand):

```bash
rm -rf ~/Library/Application\ Support/WPS2
```

**5. Remove preferences and saved window state:**

```bash
defaults delete org.wps.app 2>/dev/null; rm -rf ~/Library/Saved\ Application\ State/org.wps.app.savedState
```

**6. Remove the extended attributes.** This is the step people forget. WPS writes
its per-object metadata onto the files and folders themselves — `org.wps.classinfo`
(class and handle), `org.wps.folder` (view mode, sort, background, child icon
positions), and `org.wps.icon` (custom icon). Deleting `~/WPDesktop` takes the
xattrs inside it along with it, but **any folder you opened through Drives keeps
its xattrs**, anywhere on disk. To strip them from a directory tree:

```bash
xattr -r -d org.wps.classinfo ~/ 2>/dev/null; xattr -r -d org.wps.folder ~/ 2>/dev/null; xattr -r -d org.wps.icon ~/ 2>/dev/null
```

To see what is actually out there before deleting anything:

```bash
xattr -r -l ~ 2>/dev/null | grep -c "^org.wps"
```

**7. Keychain (only if you used the Frontier-model pages):** open Keychain
Access and delete any item named for WPS. Nothing else in this build stores
credentials.

**8. To re-test the install from scratch,** also clear the generated project and
build output from your clone:

```bash
rm -rf WPS.xcodeproj build
```

After steps 1–8 the machine is back to where it was before the clone.

---

## What is in this repo

```
WPSKit/                  The object kit: class tree, runtime, handles, xattr and
                         INI stores, provider protocol, search, drag/drop
WPS/                     The shell: workspace, container windows (icon and
                         Details views), notebooks, tags, search folders,
                         calendar view, analysis, detections, LLM plumbing
Providers/
  FileSystemProvider/    The one shipped provider — five files, no dependencies
WarpCenter/              The Warp Center strip, plus a standalone target that
                         builds it without the kit
WPSTests/                775 unit tests
Support/                 Info.plists
icons/                   The icons the shipped code loads
project.yml              The single source of truth for the build
```

## What is not in this repo

The full build carries sixteen more providers — IMAP mail (with a knowledge-graph
variant), SSH, Slack, Notion, Google and Exchange calendars, Request Tracker,
Slurm, reMarkable, agent chats, people, photos, bookmarks and others. They are
not here.

That has a visible consequence worth stating plainly: **the shell still contains
the features those providers feed.** Mail view, the calendar view, tag grouping,
search folders, the analysis and detection panes and the LLM integration are all
present and all compile, but with only the FileSystem provider loaded there is
nothing behind several of them. They are affordances waiting for a provider, not
broken code.

Source comments frequently cite internal design documents by number (`ADR-0062`,
`49 §5.1`, `plan 33 §20.1`). Those documents are not published. The comments
still say what the code does; only the cross-reference is missing.

## How providers plug in

There is no compile-time coupling between the shell and any provider — no import,
no link, no registry entry in source. A provider is a `.wpsprovider` bundle whose
`Info.plist` names a principal class and the URI schemes it claims:

```xml
<key>NSPrincipalClass</key>       <string>FileSystemProvider.FileSystemPlugin</string>
<key>WPSProviderID</key>          <string>org.wps.provider.filesystem</string>
<key>WPSProviderURISchemes</key>  <array><string>file</string></array>
<key>WPSProviderAPIVersion</key>  <integer>9</integer>
```

At launch the shell scans its own `Contents/PlugIns` and
`~/Library/Application Support/WPS2/Providers`, refuses any bundle whose API
version does not match the kit exactly, and registers the rest by scheme.
`Providers/FileSystemProvider/` is the reference implementation, and
`Providers/README.md` documents the error contract a provider must honour.
