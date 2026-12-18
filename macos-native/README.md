# LocalSend for macOS

This folder contains a native macOS user interface for LocalSend. It looks and works like AirDrop. It replaces the Flutter app on the Mac and uses the same protocol code, `packages/core`.

The app keeps the name, the bundle identifier, and the data of LocalSend. Only the icon is new.

- **Data:** The app reads and writes the same settings, favorites, history, and device identity.
- **Other devices:** They see the same device. They need no change.

The LocalSend project does not accept AI-generated contributions, so do not send this code upstream.

## Install

You need a Mac with Apple silicon and macOS 26 or later.

1. If the official app is installed, remove it. Your settings stay.

   ```sh
   brew uninstall --cask localsend
   ```

2. Install this app.

   ```sh
   brew install --cask Argent/tap/localsend-native
   ```

3. Apple did not notarize this app, so macOS blocks it at first. Allow it.

   ```sh
   xattr -dr com.apple.quarantine /Applications/LocalSend.app
   ```

4. Open LocalSend. If macOS asks for access to the data of LocalSend or to the local network, click Allow.

To update the app, run `brew upgrade --cask localsend-native`. Do step 3 again if macOS blocks the new version.

## Use

- **Send at once:** Drop items on a device. LocalSend sends them immediately.
- **Collect:** Drop items anywhere else on the window, paste them, or click +. They stay on the shelf. Click one or more devices, then click Send.
- **Receive:** A request appears in the main window, and in a panel when you use another app. What you received stays in the main window until you close it. You can drag it from there.
- **Text:** The notification has Copy and Save. Save writes the text to a file in the folder for received files.
- **Single images:** The request has Decline, Copy and Save. Copy puts the image on the clipboard and moves the file to the Trash. Save keeps the file. After you receive an image, you can also copy it from the notification.
- **Finder:** Right-click an item and choose "Send to LocalSend". Click a device in the window that opens. The click sends the item.
- **Dock and menu bar:** Drop items on one of the icons to open the same window.
- **Share menu:** Choose LocalSend to open the same window.
- **Link:** Share items with a browser, or receive files from a browser.

Items can be files, folders, images, links or text. Hold Command to select more than one device.

## Build

You need macOS 26 or later, Xcode 26 or later, and Rust.

```sh
./build.sh             # build/LocalSend.app
./build.sh --install   # replaces /Applications/LocalSend.app
```

The app has an ad-hoc signature and runs in the App Sandbox. The bundle identifier and the sandbox let it use the data of the official app.

macOS protects this data from apps with a different signature. At the first start, macOS asks for permission. Click Allow. If you do not allow it, macOS closes the app. macOS can ask again after each build.

To return to the official app, remove this one and run `brew install --cask localsend`.

To publish a version on GitHub and in the Homebrew tap, push all commits and run `./release.sh VERSION`.

### Finder menu

Two parts add "Send to LocalSend" to Finder:

- The Finder extension adds it to the top level of the context menu. macOS can require you to enable it in System Settings, under General > Login Items & Extensions.
- The macOS service adds it to the Services menu. It also works for selected text, and in folders where Finder extensions do not run.

To enable the extension from the command line:

```sh
pluginkit -a /Applications/LocalSend.app/Contents/PlugIns/FinderExtension.appex
pluginkit -e use -i org.localsend.localsendApp.FinderExtension
```

## Structure

| Folder | Contents |
| --- | --- |
| `Sources/LocalSend` | Windows and views (SwiftUI and AppKit) |
| `Sources/LocalSendCore` | The state of the app, without views |
| `bridge` | Rust library that connects the app to `packages/core` |
| `FinderExtension` | The context menu entry in Finder |
| `ShareExtension` | The entry in the share menu |

The bridge has a small C interface. Commands and events are JSON messages. `packages/core` is unchanged.

## Test

```sh
cargo test --release --package localsend-bridge
swift test             # after one run of build.sh, which builds the bridge
./build.sh --harness   # a copy of the app that a script can control
```

The harness copy has its own bundle identifier, so it does not touch the data of the real app.

## Not included

- Translations. The app is in English only.
- Transfers over the internet (WebRTC).
- The setting that turns encryption off.
