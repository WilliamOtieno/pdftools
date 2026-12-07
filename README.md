# pdftools

A PDF toolkit written in Zig with no C dependencies. It merges, splits, rotates
and stamps pages, fills and flattens forms (FDF, XFDF, JSON), extracts text,
turns images into PDFs, and includes a browser-based editor.

It replaces `pdftk`, `pdfjam` and ImageMagick's `convert` (image to PDF): their
command lines work unchanged with `pdftools` as the program, so a single binary
is all that needs to be installed.

![Web editor](screenshots/editor.png)

## Installing

| System | Command |
|---|---|
| macOS, Linux (Homebrew) | `brew install williamotieno/tap/pdftools` |
| Debian, Ubuntu | apt repository, below |
| Fedora, RHEL | dnf repository, below |
| FreeBSD | pkg repository, below |
| Android (Termux) | apt repository for Termux's pkg, below |
| Windows (Scoop) | `scoop bucket add williamotieno https://github.com/WilliamOtieno/scoop-bucket` then `scoop install pdftools` |

Debian and Ubuntu (amd64, arm64):

```sh
curl -fsSL https://williamotieno.github.io/pdftools/pdftools.gpg | sudo tee /usr/share/keyrings/pdftools.gpg > /dev/null
echo "deb [signed-by=/usr/share/keyrings/pdftools.gpg] https://williamotieno.github.io/pdftools/deb stable main" | sudo tee /etc/apt/sources.list.d/pdftools.list
sudo apt update && sudo apt install pdftools
```

Fedora, RHEL and derivatives (x86_64, aarch64):

```sh
sudo curl -fsSL -o /etc/yum.repos.d/pdftools.repo https://williamotieno.github.io/pdftools/pdftools.repo
sudo dnf install pdftools
```

FreeBSD 14 and 15 (amd64, aarch64), as root:

```sh
mkdir -p /usr/local/etc/pkg/keys /usr/local/etc/pkg/repos
fetch -o /usr/local/etc/pkg/keys/pdftools.pub https://williamotieno.github.io/pdftools/pdftools.pub
fetch -o /usr/local/etc/pkg/repos/pdftools.conf https://williamotieno.github.io/pdftools/pdftools.conf
pkg install pdftools
```

Termux on Android 11 or later (aarch64, x86_64):

```sh
mkdir -p $PREFIX/etc/apt/keyrings $PREFIX/etc/apt/sources.list.d
curl -fsSL -o $PREFIX/etc/apt/keyrings/pdftools.gpg https://williamotieno.github.io/pdftools/pdftools.gpg
echo "deb [signed-by=$PREFIX/etc/apt/keyrings/pdftools.gpg] https://williamotieno.github.io/pdftools/termux stable main" > $PREFIX/etc/apt/sources.list.d/pdftools.list
pkg install pdftools
```

The repositories and packages are signed with the key
`6431 1D11 7FE2 C615 73EC  6367 2149 B377 2ED0 7FFF`; the FreeBSD
repositories with its RSA key, `pdftools.pub`.
Static binaries for every platform are on the
[releases page](https://github.com/WilliamOtieno/pdftools/releases).

## Building

Requires [Zig 0.17.1](https://ziglang.org/download/).

```sh
zig build                          # debug build: zig-out/bin/pdftools
zig build -Doptimize=ReleaseFast   # optimized build
zig build test                     # unit tests
zig build run -- help              # build and run
```

### Release binaries for all platforms

```sh
zig build release
```

This cross-compiles stripped ReleaseFast binaries into `zig-out/release/`:

| Directory         | Target                  |
|-------------------|-------------------------|
| `linux-x86_64`    | x86_64-linux-musl (static) |
| `linux-aarch64`   | aarch64-linux-musl (static) |
| `macos-x86_64`    | x86_64-macos            |
| `macos-aarch64`   | aarch64-macos           |
| `windows-x86_64`  | x86_64-windows-gnu      |
| `windows-aarch64` | aarch64-windows-gnu     |

Any other target works the usual way, e.g.
`zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseFast`.

## Usage

```sh
pdftools help                 # list commands
pdftools help <command>       # options of one command
```

| Command | What it does |
|---|---|
| `info` | Document information, metadata and page sizes |
| `merge` | Concatenate PDFs or page ranges |
| `split` | Split into single pages or chunks |
| `pages` | Select, reorder or delete pages |
| `rotate` | Rotate pages |
| `stamp`, `background` | Overlay a PDF page or image on top of / behind pages |
| `meta` | Get or set metadata |
| `attach`, `unpack` | Add or extract file attachments |
| `compress`, `uncompress` | Rewrite with compressed or decoded streams |
| `encrypt`, `decrypt` | Password protection (AES-256, AES-128, RC4) |
| `fields`, `fill`, `fdf`, `flatten` | List, fill, export and flatten form fields |
| `text` | Extract text |
| `convert` | Images (PNG, JPEG) to PDF |
| `jam` | Scale pages onto paper, n-up (pdfjam options) |
| `pdftk` | pdftk command-line syntax |
| `serve` | Start the web editor |

Examples:

```sh
pdftools merge -o out.pdf a.pdf b.pdf:1-3,5east c.pdf:r1
pdftools split book.pdf --every 10 -o part_%02d.pdf
pdftools rotate scan.pdf 90 --pages 2-end -o fixed.pdf
pdftools stamp letter.pdf signature.png --pages 1 --rect '400 80 150 50' -o signed.pdf
pdftools fill form.pdf data.json -o filled.pdf --flatten
pdftools encrypt in.pdf -o locked.pdf --user secret --allow print
pdftools text report.pdf --pages 1-3
pdftools convert photo1.jpg photo2.png --page a4 --margin 36 -o photos.pdf
pdftools jam --nup 2x1 --landscape slides.pdf --outfile handout.pdf
```

Form data for `fill` can be FDF, XFDF or JSON; the format is detected from the
content. JSON maps field names to values:

```json
{ "name": "Ada Lovelace", "agree": true, "languages": ["en", "fr"] }
```

Page ranges follow pdftk: `1-5`, `end`, `r1` (last page), `1-endodd`,
`3-1` (reversed), `1-end~3-5` (exclusions), with an optional rotation suffix
(`north`, `east`, `south`, `west`, `left`, `right`, `down`).

## Replacing pdftk, pdfjam and convert

When the first argument is not a pdftools command, the arguments are read as a
pdftk, pdfjam or ImageMagick command line:

```sh
pdftools in.pdf cat 1-3 output out.pdf                   # pdftk
pdftools A=a.pdf B=b.pdf cat A1 B2-end output out.pdf    # pdftk handles
pdftools --nup 2x1 --landscape in.pdf --outfile out.pdf  # pdfjam (--options)
pdftools - -alpha off pdf:- < sig.png > sig.pdf          # convert (-options, pdf:)
pdftools photo.jpg photo.pdf                             # convert (image input)
```

The explicit forms `pdftools pdftk ...`, `pdftools jam ...` and
`pdftools convert ...` work too.

Programs that run these tools through a configurable path only need that path
changed. For pdfgin:

```sh
export PDFTK_BIN=/usr/local/bin/pdftools
export PDFJAM_BIN=/usr/local/bin/pdftools
export CONVERT_BIN=/usr/local/bin/pdftools
```

What is covered:

- **pdftk**: `cat`, `shuffle`, `burst`, `rotate`, `stamp`, `multistamp`,
  `background`, `multibackground`, `fill_form` (with `flatten`,
  `need_appearances`, `drop_xfa`), `generate_fdf`, `dump_data`,
  `dump_data_utf8`, `dump_data_fields`, `dump_data_annots`, `update_info`,
  `update_info_utf8`, `attach_files`, `unpack_files`, `compress`,
  `uncompress`, plus `input_pw`, `encrypt_*`, `owner_pw`, `user_pw` and
  `allow`. The `dump_data*` reports match pdftk-java 3.3.3 byte for byte
  on a corpus of 62 test files, and filled, stamped and concatenated
  output renders to the same pixels.
- **pdfjam**: paper sizes, `--landscape`, `--scale`, `--offset`, `--nup`,
  `--delta`, `--fitpaper`, `--noautoscale`, `--angle`, `--frame`,
  `--column`. Page placement uses pdfpages' TeX arithmetic, so positions
  agree with pdfjam to within a few thousandths of a point.
- **convert**: image to PDF only (`pdftools in.png -alpha off out.pdf`,
  `pdftools - pdf:-`), with `-alpha`, `-background`, `-flatten`, `-density`,
  `-units` and `-page`. It does not render PDFs to images.

## Web editor

```sh
pdftools serve --open document.pdf
```

Opens the editor at <http://127.0.0.1:8080/>. Pages are rendered in the browser
with PDF.js (bundled in the binary, no network access needed); every edit is an
operation on the server, with undo and redo.

- Pages: reorder by dragging thumbnails, rotate, delete, duplicate, insert
  blank pages or other PDFs (drop them on the thumbnails)
- Forms: fill fields, or add text, multi-line, check box, radio, dropdown,
  list and signature fields with the Prepare form tool (`P`) and edit their
  properties in the side panel
- Fields, comments, images and signatures can be dragged to move them and
  resized with their handles; arrow keys nudge (Shift for 10 pt), Delete
  removes, and Flatten draws them into the page
- Comments: sticky notes, text boxes, rectangles, ellipses, freehand ink,
  highlight, underline and strike-out
- Signatures drawn, typed or uploaded, and images dropped on a page
- Metadata editing, bookmark navigation, file attachments and text search
- Light and dark theme, following the system setting until changed
- Download with optional encryption and object streams

| Preparing a form | Comments and a signature |
|---|---|
| ![Form fields](screenshots/forms.png) | ![Annotations](screenshots/annotate.png) |

| Dark theme | Documentation |
|---|---|
| ![Dark theme](screenshots/editor-dark.png) | ![Docs page](screenshots/docs-dark.png) |

Documentation for the CLI, the editor and the HTTP API is served at
<http://127.0.0.1:8080/docs>, and the same reference is printed by
`pdftools help <command>`.

The server binds to `127.0.0.1` and has no authentication. Use `--host 0.0.0.0`
only on a trusted network.

## Development

```
src/pdf/      PDF library (parser, writer, encryption, forms, text, images, page ops)
src/cli/      command-line front ends (native commands, pdftk, pdfjam, convert)
src/server/   web editor: HTTP server, JSON API, embedded UI in assets/
scripts/      test scripts and generators for font tables and fixtures
tests/        fixtures used by the unit tests
```

Tests:

```sh
zig build test            # unit tests
scripts/smoke.sh          # end-to-end checks of zig-out/bin/pdftools
scripts/compat.sh         # compare with pdftk-java and Ghostscript (both needed)
```

CI runs the unit and smoke tests on Linux, macOS and Windows (x86_64 and
arm64), and the pdftk comparison on Linux.

`pdftools serve --dev-assets src/server/assets` serves the UI files from disk,
so changes to the HTML, CSS and JavaScript show up on reload without a rebuild.

### Releasing

The version lives in `build.zig.zon`. Bump it, commit, then tag and push:

```sh
git tag v0.2.0 && git push origin v0.2.0
```

The release workflow builds the archives, `.deb` and `.rpm` packages, publishes
the GitHub release and the signed apt and dnf repositories (GitHub Pages), and
updates the Homebrew tap, Scoop bucket, AUR package and winget. It needs these
repository secrets: `PACKAGE_SIGNING_KEY` (armored private GPG key),
`TAP_TOKEN` (token that can push to the tap and bucket repositories),
`AUR_SSH_KEY` and `WINGET_TOKEN`. The packaging workflow installs every package
with each package manager on every push.

## Limitations

- No rendering: PDFs cannot be converted to images.
- Digital signatures are not created or verified; signature fields can be
  added but not signed.
- XFA form data is dropped on fill (as `pdftk drop_xfa` does), not filled.
- Text extraction of CJK fonts without a ToUnicode map covers ASCII only.

## License

MIT, see [LICENSE](LICENSE). The bundled PDF.js (`src/server/assets/pdfjs/`) is
under the Apache License 2.0.
