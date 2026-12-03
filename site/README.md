# SilentSync website

The site serves static assets on the apex domain. It uses the app's S icon and requires no runtime services. The contribution intake uses its own hostname and Worker.

```sh
python3 site/build.py
wrangler deploy --dry-run --config site/wrangler.jsonc
wrangler deploy --config site/wrangler.jsonc
```

The default build explains the prototype and shows that the Mac download is pending. With a Silent Sync LLC Developer ID Application identity and a Notary service Keychain profile, package a copy of the standalone app. This signs with the hardened runtime and camera entitlement, submits to Apple's Notary service, staples the accepted ticket, and emits a ZIP and SHA-256 sidecar. [Apple distribution guide](https://developer.apple.com/developer-id/)

```sh
bash site/package-mac.sh "$PWD/.local/SilentSync.app" "$NOTARY_PROFILE" "$PWD/.local/release"
```

Test the downloaded artifact on a fresh Mac with Gatekeeper enabled. Supply the public release asset URL, version, and SHA-256 to the site builder. Use `--source-url` to link the approved public source repo.

```sh
python3 site/build.py --source-url 'https://github.com/silentsync-io/REPO' \
  --download-url 'https://github.com/silentsync-io/REPO/releases/download/v0.2.0/SilentSync.zip' \
  --version 0.2.0 --sha256 "$ZIP_SHA256"
wrangler deploy --config site/wrangler.jsonc
```
