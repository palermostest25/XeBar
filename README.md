# XeBar

A macOS menu bar app that keeps the Intel graphics drivers on an OpenCore computer up to date. It finds the right disk, makes a full backup, installs a reviewed combination of [WhateverXe](https://github.com/b00t0x/WhateverXe) and [WhateverXe Graphics](https://github.com/b00t0x/WhateverXe-Graphics), and checks the result after each restart.

## Install

Open Terminal on the computer, paste this line and press Return:

```sh
curl -fsSL https://raw.githubusercontent.com/palermostest25/XeBar/main/install.sh | bash
```

Enter your administrator password when asked. XeBar opens and a small chip appears in the menu bar. Run the same line again to update XeBar.

The command downloads the [personal build](https://github.com/palermostest25/XeBar/releases/tag/personal-0.2.0), checks its SHA-256 and signature, and sets up the helper. It adds no certificate to the Mac and changes no security setting.

> **Before the first update.** XeBar has been tested in simulation, against the real upstream files, and on real FAT disk images, and the installer on Intel and Apple silicon Macs. It has not updated a real Dell yet. Make a backup, prepare the fallback USB **and start the computer from it once** before you choose **Update All**.

The personal build is signed with the owner's own certificate. Apple has not checked it, and it is not notarized. Install it only if you trust this repository.

Then choose **Update All**, authenticate, and restart when asked. XeBar continues after you log in if **Open XeBar when I log in** is on in Settings.

The first update usually includes a one-time migration. XeBar explains what changes and asks for your approval. If the screen stays black afterwards, the fallback USB is your way back in.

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

## Remove

```sh
curl -fsSL https://raw.githubusercontent.com/palermostest25/XeBar/main/install.sh | bash -s -- --uninstall
```

The drivers and your backups stay.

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

An unsigned result can inspect and simulate, and cannot change a computer. The core also builds and tests on Linux. More in [How it works](docs/DESIGN.md) and [Releasing](docs/RELEASING.md).

XeBar is [MIT licensed](LICENSE). It is not affiliated with Apple, Intel, Dell or the driver authors, and it downloads the drivers from their own release pages.
