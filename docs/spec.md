# Holdfast

A Mac app that knows where every copy of your files is, and whether each copy is still good.

One engine (a catalog of what every file contains, by SHA-256) answers four questions:

1. **Can I delete this?** Point it at a folder or an old drive. It reads every file, then re-reads a copy
   elsewhere, and says what exists only here. It can copy just those files somewhere safe, verified.
2. **Is anything silently damaged?** Verify re-reads files and flags contents that changed while the
   modification date did not.
3. **Can it be fixed?** From another good copy, or from recovery data (Reed-Solomon) kept for folders that
   have no second copy.
4. **Where did my space go?** Identical files on one APFS drive can share storage. Every file stays put.

## Rules the code must keep

- Never delete or overwrite the only instance of any content. Damaged originals are renamed, not removed.
- "Safe" is only said when every file was read just now, and a copy on another physical drive was also read just now.
- Anything that could not be read, or compared in full, prevents a "safe" answer. Unknown is never safe.
- A missing or swapped drive never looks like deleted files.
- No network. The app is sandboxed without the network entitlement, so macOS enforces it.
- No third-party dependencies. Apple frameworks and the system SQLite only.

## Parts

| Part | Where |
|---|---|
| Galois-field kernel, clone/private-size attributes | `Sources/CHoldfast` |
| Catalog, scanning, checking, sharing, repair, recovery data | `Sources/HoldfastCore` |
| SwiftUI app | `Sources/Holdfast` |

## Left out on purpose

Deleting files, cloud accounts, background agents, similar-image matching, file versioning.
