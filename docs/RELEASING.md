# Releasing

## One-time setup

1. Join the [Apple Developer Program](https://developer.apple.com/programs/) (paid) and create a **Developer ID Application** certificate. Export it with its private key as a `.p12` file.
2. In App Store Connect, under Users and Access > Integrations, create a Team API key with the Developer role. Download the `.p8` file.
3. Add these secrets to the `release` environment (repository Settings > Environments > release):

| Secret | Value |
| --- | --- |
| `DEVELOPER_ID_P12_BASE64` | `base64 -i certificate.p12` |
| `DEVELOPER_ID_P12_PASSWORD` | Password of the `.p12` file |
| `NOTARY_KEY_P8_BASE64` | `base64 -i AuthKey_XXXX.p8` |
| `NOTARY_KEY_ID` | Key ID |
| `NOTARY_ISSUER_ID` | Issuer ID |

The `release` environment accepts only `v*` tags and waits for the repository owner's approval. Pull requests never receive secrets.

## Each release

1. Update `VERSION` and `CHANGELOG.md` on `main`.
2. `git tag v0.1.0 && git push origin v0.1.0`
3. Approve the deployment when the tests have passed.

The workflow signs, notarizes, staples, checks the disk image with Gatekeeper, publishes `XeBar.dmg` with its SHA-256 file, and confirms that the README link resolves. Without credentials it stops and publishes nothing.

## Compatibility catalog

`Catalog/source.json` lists the pinned upstream files and the reviewed combinations. Each day a workflow looks for new upstream releases and opens a pull request with `"reviewed": false`. Work through its checklist, set `reviewed` to `true`, and merge. The catalog is then signed and published to the `catalog` branch, where installed copies of XeBar pick it up. It is signed again every month so that it does not expire, and it is valid for 180 days.

To withdraw a release, add its SHA-256 to `revokedSHA256` and remove the combinations that use it.

The signing key is the `CATALOG_SIGNING_KEY` secret of the `catalog` environment, which only `main` can use. To replace it, run `catalogtool keygen`, add the new public key to `CatalogEnvelope.pinnedKeys`, ship an app update, and only then sign with the new key ID.

GitHub pauses scheduled workflows in repositories without activity for 60 days. Re-enable them on the Actions page if that happens.

## First hardware test

Do this on the Dell with the first signed release, before telling anyone else to install it:

1. Export the first scan's diagnostics. Compare the boot disk, versions and AMFIPass identity with what you know about the machine.
2. Make a backup and export it to another disk.
3. Prepare a fallback USB, and **start the Dell from it once**.
4. Run the update. Between restarts, compare `kmutil showloaded` and `ioreg -r -c AMFIAnchor -l` with what XeBar reports.
5. Restore the first backup and confirm that the old versions are running. Then update again.
