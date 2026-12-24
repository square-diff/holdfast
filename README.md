# Holdfast

A Mac app that knows where the copies of your files are, and whether each copy is still good. It needs macOS 14 or later.

**This is a pre-release.** Separate drives have only been simulated in tests, and network drives have not been tried. Until you have seen it work with your own drives, check its "Yes" yourself before you delete anything that matters.

## What it answers

You add places: folders or drives where copies of your files are kept. Holdfast records what every file in them contains (its SHA-256).

1. **Can I delete this?** Choose a folder or an old drive. Holdfast reads every file, then reads a copy of each one elsewhere, and lists what exists only there. It can copy those files to one of your places, read the copies back and check again. You can also drop a folder on the Dock icon. It only answers yes when every file, and a copy of it on another physical drive, was read during that check.
2. **Is anything silently damaged?** Verify reads files again and flags contents that changed while the modification date did not.
3. **Can it be fixed?** From another good copy, or from recovery data (Reed-Solomon) that you can turn on for a place with no second copy. The damaged file is kept beside the repaired one under a new name.
4. **Where did my space go?** Identical files on one APFS drive can share storage. Every file stays where it is.

Holdfast has no command that deletes your files.

## Install

1. Download `Holdfast-1.0.1.zip` and `Holdfast-1.0.1.zip.sha256` from the [releases page](https://github.com/square-diff/holdfast/releases) into the same folder.
2. Optionally, in Terminal, in that folder: `shasum -c Holdfast-1.0.1.zip.sha256`. This detects a broken download. It does not prove who made the file.
3. Unzip and move `Holdfast.app` to Applications.

The app is signed ad hoc and is not notarized by Apple, so the first time you open it macOS will refuse:

- On macOS 15 and later, a dialog says "Holdfast" was not opened because Apple could not verify it is free of malware. Click **Done** (not Move to Trash). Open **System Settings > Privacy & Security**, scroll to Security, click **Open Anyway** next to the message about Holdfast, then confirm with your password or Touch ID.
- On macOS 14, the dialog says it cannot be opened because Apple cannot check it for malicious software. Use the same **Open Anyway** button in System Settings.

If you would rather not trust a download, build it yourself.

## Build and test

You need a recent Xcode; this was built with 27.3. There are no third-party dependencies.

```sh
scripts/test.sh
scripts/build-app.sh
```

The build script writes `dist/Holdfast.app`, the zip and its checksum. It signs ad hoc unless `HOLDFAST_IDENTITY` names a signing identity. A Developer ID identity puts its owner's name in the app.

To notarize a build signed with a Developer ID, submit the zip with `xcrun notarytool submit --wait`, run `xcrun stapler staple dist/Holdfast.app`, and zip the app again.

## Privacy

Holdfast runs in the App Sandbox without the network entitlement, so macOS does not let it open network connections. It can reach only its own container and the folders and files you choose. It has no account, analytics or update check.

To check this on the app you have:

```sh
codesign -d --entitlements - /Applications/Holdfast.app
```

You should see `app-sandbox`, `files.user-selected.read-write` and `files.bookmarks.app-scope`, and nothing that mentions the network.

The catalog (file names, sizes, dates and hashes) and any recovery data stay on your Mac, in `~/Library/Containers/app.holdfast.Holdfast`. They are not encrypted by Holdfast.

## Limits

- It compares file contents, not Finder tags or comments.
- Files with resource forks are not compared in full, so a folder that holds any is never called safe.
- Files that share storage also share damage. Sharing does not replace a copy on another drive.
- macOS puts a quarantine mark on every file a sandboxed app writes, so files that Holdfast copies, repairs or makes share storage carry it. Documents open as usual. If macOS refuses to run a copied or repaired program, remove the mark with `xattr -d com.apple.quarantine <file>`. Holdfast never touches programs, installers or disk images when sharing storage.
- Damage is recognised by contents that changed while the modification date did not. Software that edits a file and puts the old date back looks the same; you can mark such a change as intended. On exFAT and FAT drives, a file cut short by damage looks edited.
- Recovery data is not a backup. It repairs small damage. It cannot replace a lost file or drive.
- Disk images never count as separate drives.
- A network share is counted by its server: two shares on one server are one place to lose. Folders shared by this Mac and mounts made by apps, such as encrypted vaults, never count as separate drives.
- Files stored only in the cloud are not downloaded, and anything that could not be read prevents a safe answer.
- A safe answer covers the files as they were when the check finished.

## License

MIT. See [LICENSE](LICENSE).
