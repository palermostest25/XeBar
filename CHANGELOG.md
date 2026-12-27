# Changelog

## 0.2.0

- Personal build: one Terminal command installs, updates or removes XeBar. The app and its helper recognise each other by the owner's own certificate, which does not have to be added to the Mac
- XeBar tells you when the install command offers a newer version

## 0.1.0 (unsigned preview)

First version.

- Finds the OpenCore boot partition from boot evidence and asks when the evidence is unclear
- Installs reviewed combinations from a signed compatibility catalog
- Migrates from the modified AMFIPass to AMFIAnchor after explicit approval
- Makes complete, verified backups of the boot partition and the Graphics files
- Resumes across restarts, and undoes interrupted or failed changes
- Verifies loaded versions, installed files, Metal and the picture before calling an update good
- Restores any backup, and prepares a fallback USB
- Simulation mode for trying an update without changing the computer
