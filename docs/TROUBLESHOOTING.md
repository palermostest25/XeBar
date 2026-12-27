# Troubleshooting

## The screen is black after a restart

Wait two minutes first. On Alder Lake desktops DisplayPort can be slow to start.

1. Hold the power button until the computer turns off.
2. Connect the fallback USB, turn the computer on, press F12 at the Dell logo and choose the USB drive.
3. If macOS appears, open XeBar, choose **Backups & Restore** and restore the backup made before the update.
4. If it does not, follow `RECOVERY.txt`. It is on the fallback USB in `XeBar Recovery`, and in every backup.

A boot disk copy restores the kexts and the OpenCore configuration. It cannot restore the Graphics files inside macOS, so the recovery guide covers those separately. XeBar cannot repair anything while macOS does not start.

## Messages

| Message | What to do |
| --- | --- |
| Inspection only | This is a development build. Install a signed release. |
| Waiting for your approval | System Settings > General > Login Items & Extensions, then turn on XeBar. |
| AMFIPass … matches neither build | XeBar compares file contents, because the official and modified builds both call themselves 1.4.1. Replace yours with an official copy, or send the diagnostics. |
| Choose the boot disk | OpenCore did not report its location. Set `Misc > Security > ExposeSensitiveData` to include `0x3` to avoid this question. |
| OpenCore's vault protection is on | Set `Misc > Security > Vault` to `Optional`. Changing files under a vault would stop the computer from starting. |
| SIP needs the bits in 0x803 | Set `csr-active-config` to `03080000` and restart. |
| This OpenCore build is not a known official release | The configuration can only be changed when it can be checked with the matching `ocvalidate`. Install an official OpenCore release. |
| Older graphics patch in the system volume | Revert it with the tool that installed it, usually OpenCore Legacy Patcher. |
| Newer than the newest reviewed combination | Nothing is wrong. XeBar does not downgrade. |
| Verification failed | Your backup is intact. Restore it from **Backups & Restore**. |

## The helper does not respond

Open Settings, choose **Remove Helper**, then **Install Helper**. Make sure XeBar is in the Applications folder. Backups are not affected.

## Reporting a problem

Choose **Details > Export Diagnostics** and attach the file. Read it first: serial numbers, disk identifiers, addresses and names are removed automatically, but check anyway.

## Removing XeBar

Remove the helper in Settings, then delete the app. Backups stay in `/Library/Application Support/XeBar`. The drivers stay installed.
