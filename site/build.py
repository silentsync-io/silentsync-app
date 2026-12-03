"""Build the public website from its audited static assets."""

import argparse
from html import escape
from pathlib import Path
import re
import shutil
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-url", default="https://github.com/silentsync-io")
    parser.add_argument("--download-url")
    parser.add_argument("--version")
    parser.add_argument("--sha256")
    args = parser.parse_args()

    github = "https://github.com/silentsync-io"
    github_pattern = re.escape(github)
    repo_path = r"[A-Za-z0-9._-]+"
    if not re.fullmatch(github_pattern + rf"(?:/{repo_path})?", args.source_url):
        parser.error("the source URL must belong to the SilentSync GitHub organization")
    if any((args.download_url, args.version, args.sha256)):
        asset_path = rf"/{repo_path}/releases/download/{repo_path}/{repo_path}\.zip"
        if not args.download_url or not re.fullmatch(github_pattern + asset_path, args.download_url):
            parser.error("provide the HTTPS GitHub release asset URL for a SilentSync ZIP")
        if not args.version or not re.fullmatch(r"[A-Za-z0-9.-]+", args.version):
            parser.error("provide the release version")
        if not args.sha256 or not re.fullmatch(r"[a-f0-9]{64}", args.sha256):
            parser.error("provide the ZIP's lowercase SHA-256 checksum")
        download = (
            f'<a class="button" href="{escape(args.download_url, quote=True)}">Download for Mac ↓</a>'
            f'<p class="release-note">Version {escape(args.version)}</p>'
            f'<p>SHA-256 <code class="checksum">{args.sha256}</code></p>'
        )
        download_label = "Download for Mac"
    else:
        download = "<strong>Mac download pending</strong><p>The preview build is still in local testing.</p>"
        download_label = "Mac download status"
        if args.source_url != github:
            archive = escape(f"{args.source_url}/archive/refs/heads/main.zip", quote=True)
            download += f'<a class="source-download" href="{archive}">Download source ZIP ↓</a>'

    site = Path(__file__).resolve().parent
    output = site.parent / ".local" / "silentsync-site"
    output.mkdir(parents=True, exist_ok=True)
    html = (site / "index.html").read_text(encoding="utf-8")
    source_label = "Source on GitHub" if args.source_url != github else "GitHub organization"
    source = f'<a href="{escape(args.source_url, quote=True)}">{source_label}</a>'
    html = html.replace("<!-- download-status -->", download)
    html = html.replace("<!-- download-label -->", download_label).replace("<!-- source-link -->", source)
    (output / "index.html").write_text(html, encoding="utf-8")
    for name in ("styles.css", "_headers"):
        shutil.copyfile(site / name, output / name)
    subprocess.run(
        ["sips", "-z", "256", "256", str(site.parent / "assets" / "silentsync-logo.png"),
         "--out", str(output / "logo.png")],
        check=True,
        stdout=subprocess.DEVNULL,
    )
    print(output)


if __name__ == "__main__":
    main()
