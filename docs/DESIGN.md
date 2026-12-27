# How it works

## Parts

| Target | Role |
| --- | --- |
| `XeBarCore` | All decisions and file operations. No macOS-only code, so the same engine runs in tests on temporary folders. |
| `XeBarSystem` | macOS probes, mounting, the installer, XPC, authorization and the Metal test. |
| `XeBarUI`, `XeBar` | The app. Runs without privileges. |
| `XeBarHelper` | Privileged launch daemon, started on demand and stopped after 90 idle seconds. |
| `catalogtool`, `Tools/catalog.py` | Build and sign the compatibility catalog. |

## Trust

The app downloads files. The helper decides whether to use them.

1. The helper accepts connections only from a program with XeBar's identifier and the same signer: either the same Developer ID team, or exactly the owner's certificate whose fingerprint is built into both programs. Without a known signer it exits. The owner's certificate never has to be trusted by the system. In that build the app and the helper belong to root, in `/Applications` and `/Library/PrivilegedHelperTools`.
2. Every request that changes something needs administrator authorization, checked again in the helper. Requests are a fixed list. None carries a command or a file path.
3. The helper verifies the signed catalog itself. Each release in it is bound to a repository, tag, asset ID, size, SHA-256 and the hash of every file inside. The digest was reviewed earlier, so it does not depend on what the download server says today.
4. When you approve a plan, the app sends its digest. The helper inspects the computer again, computes its own plan and stops if the digest differs.

The catalog carries a sequence number and an expiry date. Older catalogs are refused. After expiry XeBar still detects and backs up, and does not install.

## Finding the boot partition

In order: OpenCore's `boot-path` variable, then the firmware's `BootCurrent` entry. If both exist and disagree, or neither exists, you choose once. That choice is checked on every run: the partition must still hold the WhateverXe version that is running. Disk numbers, names and the macOS disk are never used as evidence.

## An update

1. **Back up.** The whole boot partition, the installed Graphics files, receipts and a manifest go to `/Library/Application Support/XeBar/Backups`. Every byte is read back.
2. **Prepare.** The complete new boot folder is built on the internal disk, checked for order, duplicates, paths and architecture, and passed through the `ocvalidate` that belongs to the installed OpenCore version. Issues that were already in your configuration do not stop the update. New ones do.
3. **Swap.** Files are staged on the boot partition, then renamed into place one by one, with `config.plist` last. FAT cannot replace several files at once, so the journal is written first. After an interruption the helper compares hashes, not journal claims, and puts back the originals. It does this at the next start, before anything else.
4. **Restart**, and check the boot session, partition, WhateverXe, Lilu, graphics processor and AMFIAnchor registration.
5. **Install Graphics.** It runs once per update. If it fails, the previous files return and the kernel collection is rebuilt.
6. **Restart**, and check versions, receipts, every installed file, a Metal calculation and drawing, and your answer about the picture. Only then is the setup marked as working.

If power is lost in the middle of step 3 the computer can fail to start, because the helper needs macOS to run. That is what the fallback USB is for.

## Known limits

- A pending macOS update is recognized by the staged update volume that macOS mounts. An update that was only downloaded is not noticed.
- Backups are on the startup disk. Export a copy to survive a disk failure.
- Restoring removes OpenCore entries that the update added and leaves the unused kext folders on the disk.
