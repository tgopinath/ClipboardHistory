# Clipboard History

A small clipboard history app for macOS (menu bar) and Windows (system tray). It keeps your last 200 copies by default, up to 1000.

## Download

[Download ClipboardHistory.dmg](https://github.com/tgopinath/ClipboardHistory/releases/latest/download/ClipboardHistory.dmg) (macOS 14+). Open it, drag the app onto Applications, then right-click the app and choose Open the first time (it isn't notarized).

**Windows:** [Download ClipboardHistory-Setup.exe](https://github.com/tgopinath/ClipboardHistory/releases/latest/download/ClipboardHistory-Setup.exe) (Windows 10/11, 64-bit). Run it; no admin rights needed. The installer isn't code-signed, so Windows SmartScreen may show "Windows protected your PC". Click **More info → Run anyway**. Once installed, the app sits in the system tray (it may be under the **^** overflow arrow) and starts with Windows. Press **Ctrl+Alt+H** to open your history.

## Build and install

```bash
./build.sh --install
```

This builds `Clipboard History.app`, copies it to `~/Applications` and launches it. It needs macOS 14 or later and the Xcode command line tools.

If your keychain has an **Apple Development** signing identity (a free Apple ID added in Xcode is enough; no provisioning profile is needed), the build signs with it and adds the **desktop widget**. The widget reads its clips from a team-prefixed App Group folder, which needs a real signing identity. Without one the app is ad-hoc signed and has no widget. `SIGN_ID=- ./build.sh` forces ad-hoc.

To make a disk image instead, run `./build.sh --dmg`. It creates `build/ClipboardHistory.dmg`; open it and drag the app onto Applications. The app isn't notarized, so on another Mac the first launch needs right-click → Open.

### Windows build

The Windows version is in `windows/` (C# / WinForms, .NET 8). GitHub Actions builds it on every push to `windows/`; run the **Windows build** workflow manually with a release tag to attach `ClipboardHistory-Setup.exe` to that release.

On Windows the shortcuts use Ctrl instead of ⌘: **Ctrl+Alt+H** opens it, **Ctrl+1–9**, **Ctrl+Shift+C** (Copy All), **Ctrl+P** (pin), **Ctrl+Delete**. Copy All on Windows includes all text plus the newest image, because the Windows clipboard holds one image at a time.

## Use

- Click the clipboard icon in the menu bar, or press **⌃⌘V** anywhere.
- Type to search. **↑ ↓** to move, **↩** to copy the item, **⌘1–9** to pick one of the first nine. **Tab** switches between History and Snippets.
- Hover an item and click the copy icon to copy just that one. **Copy All** (top right, or **⇧⌘C**) copies every item in the list — or only the search matches — with text joined line by line. Private items are always left out.
- **Merge several clips:** **⌘-click** clips to choose them (a number shows the order), or **⇧-click** to choose a run. While choosing, a plain click adds or removes a clip. The bar at the bottom picks how they're joined (new line, blank line, space, comma, tab, bulleted list, numbered list or your own separator, where `\n` is a new line), shows a preview, then **Merge & Copy** (**⌘M**) copies the result, or **Save as clip** also keeps it in your history. Images join with the text read from them; private items join only while they're shown. **Esc** clears the choice.
- **⌘P** pins the selected item; pinned items stay at the top and never drop off. **⌘⌫** deletes it.
- Right-click the menu bar icon to pause recording, clear history or quit.

### Floating panel and button

**Open as floating panel** (gear menu) shows the same panel in a small window that floats above other apps, on every Space and over full-screen apps. Drag it anywhere; it remembers where. It takes your typing without pulling focus from the app you're in, so picking a clip (with auto-paste on) pastes straight into that app. It closes after a pick unless **Keep floating panel open after picking** is on.

**Show floating button** puts a round clipboard button on screen. Drag it to any edge; click it to open or close the floating panel next to it.

### Desktop widget

Add **Recent clips** from the macOS widget gallery (small, medium or large). It shows your newest copies; click one to put it back on the clipboard, or click the header to open the panel. Private clips are never written to the widget. **Show recent clips in desktop widget** in the gear menu turns its contents off. The widget needs a build signed with an Apple Development identity (see Build and install).

### Lists

File clips under named lists (Work, Addresses, Replies…) from an item's **⋯** menu or right-click → **Move to list**. The filter menu next to the tabs shows one list, or just pinned, image or private items. Items in a list are never dropped when history fills up.

### Snippets

The **Snippets** tab keeps text you reuse. Click **New** (or **⌘N**), or choose **Save as snippet…** on any text clip. These placeholders are filled in when you paste: `{date}`, `{time}`, `{day}`, `{iso}` (2026-12-15) and `{clipboard}` (whatever you copied last).

### Private items

**Make private** (or **⌘L**) hides an item's text as ••••, leaves it out of search and Copy All, and asks for Touch ID or your Mac password before it is copied. The lock button next to the filter shows private items until the panel closes. A private item is marked as concealed on the clipboard, so other clipboard tools skip it too.

### Text in images and smart actions

Text in copied images is read on the Mac (Apple Vision, nothing is uploaded), so screenshots are searchable and **Copy text from image** gives you the words. Text clips that hold a link, email address, phone number or street address get a one-click button to open, write, call or show it on a map.

### Backup and sync

The gear menu has **Back up history…** (one JSON file, images included), **Restore from backup…** (adds anything missing, keeps what you have) and **Export text…**. **Sync through a folder…** keeps history, lists and snippets the same on every Mac that points at the same iCloud Drive or Dropbox folder; deletions sync too.

The gear menu also sets how many items to keep, launch at login (turned on the first time you run it), pause, and "Paste automatically after picking". That last option needs Accessibility permission, which macOS asks for when you turn it on.

Text and images are saved. Items that password managers mark as secret are skipped. History is stored in `~/Library/Application Support/ClipboardHistory/`.

Lists, snippets, private items, text in images, smart actions, backup and sync (1.1), plus merging, the floating panel and button and the desktop widget (1.2), are in the macOS app. The Windows app has the 1.0 features for now.

## Screenshots

`tools/selftest.sh` checks the history store (old files, snippets, smart actions, text in images, backup, sync, merging and the widget file) in a throwaway home folder.


`tools/make-shots.sh` renders `prototype/shots/` from the app's own SwiftUI views with sample data in a throwaway home folder, so your real history is never read. `prototype/index.html` is the screens page used by the portfolio.
