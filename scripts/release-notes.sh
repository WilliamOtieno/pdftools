#!/usr/bin/env bash
# Prints the GitHub release notes: how to install with each package manager.
# The AUR and winget are listed once pdftools is published there.
#   scripts/release-notes.sh [site-url]
# shellcheck disable=SC2016 # the backticks are Markdown code spans
set -euo pipefail

site=${1:-https://williamotieno.github.io/pdftools}

on_aur() {
  grep -q '"resultcount":1' <<< "$(curl -fsS 'https://aur.archlinux.org/rpc/v5/info?arg[]=pdftools-bin' || true)"
}

in_winget() {
  gh api repos/microsoft/winget-pkgs/contents/manifests/w/WilliamOtieno/pdftools --silent 2> /dev/null
}

echo 'Install with a package manager:'
echo
echo '| | |'
echo '|---|---|'
echo '| Homebrew (macOS, Linux) | `brew install williamotieno/tap/pdftools` |'
echo "| Debian, Ubuntu, Fedora, RHEL | signed apt and dnf repositories: $site |"
echo "| FreeBSD, Termux on Android | signed pkg and Termux repositories: $site |"
if on_aur; then
  echo '| Arch Linux (AUR) | `yay -S pdftools-bin` |'
fi
echo '| Scoop (Windows) | `scoop bucket add williamotieno https://github.com/WilliamOtieno/scoop-bucket` then `scoop install pdftools` |'
if in_winget; then
  echo '| winget (Windows) | `winget install WilliamOtieno.pdftools` |'
fi
echo
echo 'Or download an archive below. SHA256SUMS has their checksums, and SHA256SUMS.asc is its'
echo "signature with the repositories' signing key ($site/pdftools.asc)."
echo "This checks that a file was built by this repository's release workflow:"
echo
echo '```sh'
echo 'gh attestation verify FILE --repo WilliamOtieno/pdftools --signer-workflow WilliamOtieno/pdftools/.github/workflows/release.yml'
echo '```'
