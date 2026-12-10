#!/bin/bash
# Publishes the app on GitHub, and its cask in the Homebrew tap of the same owner.
#
#   ./release.sh 1.19.0-1
#
# Needs a login (gh auth login) and a pushed, clean checkout. The tap is the
# repository homebrew-tap.
set -euo pipefail
cd "$(dirname "$0")"

version="${1:?the version, for example 1.19.0-1}"
owner="$(gh api user --jq .login)"
repo="$owner/localsend"
tag="native-v$version"
zip="LocalSend-$version-arm64.zip"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

[[ "$(uname -m)" == arm64 ]] || { echo "Run this on a Mac with Apple silicon." >&2; exit 1; }
[[ -z "$(git status --porcelain)" ]] || { echo "Commit the changes first." >&2; exit 1; }

./build.sh
ditto -c -k --keepParent build/LocalSend.app "$work/$zip"
sha256="$(shasum -a 256 "$work/$zip" | cut -d ' ' -f 1)"

gh release create "$tag" "$work/$zip" --repo "$repo" --target "$(git rev-parse HEAD)" \
    --title "LocalSend for macOS $version" \
    --notes "The native macOS interface for LocalSend. See [macos-native](https://github.com/$repo/tree/native-macos/macos-native)."

git -c credential.helper= -c credential.helper='!gh auth git-credential' \
    clone --quiet "https://github.com/$owner/homebrew-tap.git" "$work/tap"
mkdir -p "$work/tap/Casks"
cat > "$work/tap/Casks/localsend-native.rb" <<CASK
cask "localsend-native" do
  version "$version"
  sha256 "$sha256"

  url "https://github.com/$repo/releases/download/native-v#{version}/LocalSend-#{version}-arm64.zip"
  name "LocalSend"
  desc "Native macOS interface for LocalSend, the app to share files between devices"
  homepage "https://github.com/$repo/tree/native-macos/macos-native"

  conflicts_with cask: "localsend"
  depends_on arch: :arm64
  depends_on macos: :tahoe

  app "LocalSend.app"

  uninstall quit: "org.localsend.localsendApp"

  caveats <<~EOS
    Apple did not notarize this app, so macOS blocks it at first. To allow it, run:
      xattr -dr com.apple.quarantine "#{appdir}/LocalSend.app"
  EOS
end
CASK
cd "$work/tap"
git add Casks
git -c user.name="$owner" -c user.email="$owner@users.noreply.github.com" \
    commit --quiet --message "localsend-native $version"
git -c credential.helper= -c credential.helper='!gh auth git-credential' push --quiet
echo "Published: brew install --cask $owner/tap/localsend-native"
