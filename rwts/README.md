# RWTS custom client configuration

The two `.custom.txt` files are signed RustDesk custom-client configurations. They are made and signed in the private `quicksupport-server` repository and copied here as data. The public key that verifies them is the `KEY` constant in `src/common.rs`.

- `quicksupport.custom.txt`: customer application, incoming only, settings locked.
- `technician.custom.txt`: technician application, outgoing only, server locked.

To change a setting, edit the profile in the server repository, sign it there, copy the result here, and run `rwts/check-blobs.sh`.

## In-app update

Both builds check `https://quicksupport.rwts.com.au/api/version/latest` on
start (`enable-check-update` is `Y` in the blobs). The response URL ends with
the release version, which is compared with `RWTS_VERSION`, a compile-time
value set from the release tag (see `build.rs`). When a newer release exists
the home page shows a card. Nothing installs until the user clicks it
(`allow-auto-update` stays `N`).

The client uses the signed update metadata that upstream added in 1.5.1. It
fetches `<package id>-update.json` and its `.sig` file from
`/releases/<version>/`, verifies the Ed25519 signature with the key in
`src/update_metadata.rs`, and then downloads the file that the metadata names.
The size and the SHA-256 of the download must agree with the metadata. The
package ids are `au.com.rwts.quicksupport` and
`au.com.rwts.quicksupport.technician`. The `release` job of
`rwts-release.yml` writes and signs the metadata with
`res/update/generate_update_metadata.py`.

Windows portable relaunches into the new executable. Installed Windows and
macOS apps update in place. A macOS app run from the DMG is sent to the site.
