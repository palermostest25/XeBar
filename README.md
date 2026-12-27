# XeBar

A macOS menu bar app that keeps the Intel graphics drivers on an OpenCore computer up to date. It finds the right disk, makes a full backup, installs a reviewed combination of [WhateverXe](https://github.com/b00t0x/WhateverXe) and [WhateverXe Graphics](https://github.com/b00t0x/WhateverXe-Graphics), and checks the result after each restart.

[![Download for Intel Mac](https://img.shields.io/badge/Download_for_Intel_Mac-XeBar.dmg-2f7f86?style=for-the-badge&logo=apple)](https://github.com/palermostest25/XeBar/releases/latest/download/XeBar.dmg)

> **Not released yet.** The download works once the first signed release is published. XeBar has been tested in simulation, against the real upstream files, and on real FAT disk images. It has not been run on the Dell yet.

## Install

1. Download `XeBar.dmg`, open it and drag XeBar to Applications.
2. Open XeBar. A small chip appears in the menu bar.
3. Choose **Finish Setup** and turn on XeBar when macOS shows Login Items & Extensions. This allows its helper to read the boot disk.

From then on choose **Update All**, authenticate, and restart when asked. XeBar continues after you log in.

The first update usually includes a one-time migration. XeBar explains what changes and asks for your approval. Prepare a fallback USB at that point: if the screen stays black, it is your way back in.

## Supported hardware

| | |
| --- | --- |
| Processor | 12th generation Intel Core desktop (reference: i7-12700T) |
| Graphics | UHD Graphics 770, device `4680` or `4690` |
| macOS | Tahoe 26.7 or later, before 27 |
| Boot loader | OpenCore 1.0.4 to 1.0.8, official builds, `Vault` set to `Optional` |
| SIP | Must include `0x803`. XeBar reads this setting and never changes it |

XeBar opens on any Mac with macOS 14 or later, including Apple silicon, but there it only inspects and simulates.

## What it changes

- `WhateverXe.kext`, and only when required Lilu, AMFIAnchor, AMFIAnchorInjector or AMFIPass, on the partition the computer started from
- Their entries in OpenCore's `config.plist`, and missing startup arguments the drivers need
- The WhateverXe Graphics package

It never updates macOS, OpenCore itself, firmware, other kexts, the boot order or the Mac identity. It never formats a disk, turns off AMFI or restarts without asking. Everything else in `config.plist` keeps its value and type, but comments and key order are not preserved. The original file is in the backup.

## When something goes wrong

See [Troubleshooting](docs/TROUBLESHOOTING.md). Every backup also contains a `RECOVERY.txt` with steps that work without XeBar.

## Privacy

XeBar contacts GitHub only. It sends no usage data. Backups contain serial numbers from your OpenCore configuration, so only administrators can read them. Exported diagnostics have identifiers removed.

## Build it yourself

Needs Xcode 26 or later.

```sh
swift test
scripts/build.sh
scripts/verify.sh dist/XeBar-Development-Unsigned.dmg
```

Without a Developer ID the result can inspect and simulate, and cannot change a computer. The core also builds and tests on Linux. More in [How it works](docs/DESIGN.md) and [Releasing](docs/RELEASING.md).

XeBar is [MIT licensed](LICENSE). It is not affiliated with Apple, Intel, Dell or the driver authors, and it downloads the drivers from their own release pages.
