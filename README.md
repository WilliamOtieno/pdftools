# pdftools

A PDF toolkit in a single binary, written in Zig with no C dependencies. It
merges, splits, rotates and stamps pages, fills and flattens forms, extracts
text, turns images into PDFs, and includes a browser-based editor.

It also runs `pdftk`, `pdfjam` and ImageMagick `convert` (image to PDF)
command lines unchanged, so it can replace all three.

![Web editor](screenshots/editor.png)

## Installing

| System | |
|---|---|
| macOS, Linux | `brew install williamotieno/tap/pdftools` |
| Windows | `scoop bucket add williamotieno https://github.com/WilliamOtieno/scoop-bucket` then `scoop install pdftools` |
| Debian, Ubuntu, Fedora, RHEL, FreeBSD, Termux | signed apt, dnf and pkg repositories: [setup](https://williamotieno.github.io/pdftools/) |

Archives for every platform are on the
[releases page](https://github.com/WilliamOtieno/pdftools/releases).
The package repositories, and `SHA256SUMS.asc` in the releases, are signed
with the key `64311D117FE2C61573EC63672149B3772ED07FFF`.

## Usage

```sh
pdftools merge -o out.pdf a.pdf b.pdf:1-3,5east c.pdf:r1
pdftools split book.pdf --every 10 -o part_%02d.pdf
pdftools rotate scan.pdf 90 --pages 2-end -o fixed.pdf
pdftools stamp letter.pdf signature.png --pages 1 --rect '400 80 150 50' -o signed.pdf
pdftools fill form.pdf data.json -o filled.pdf --flatten
pdftools encrypt in.pdf -o locked.pdf --user secret --allow print
pdftools text report.pdf --pages 1-3
pdftools convert photo1.jpg photo2.png --page a4 --margin 36 -o photos.pdf
```

`pdftools help` lists the commands and `pdftools help <command>` shows their
options.

| Command | What it does |
|---|---|
| `info`, `meta` | Document information, page sizes, metadata |
| `merge`, `split`, `pages`, `rotate` | Combine, split, select, reorder and rotate pages |
| `stamp`, `background` | Put a PDF page or image on top of or behind pages |
| `fields`, `fill`, `fdf`, `flatten` | Form fields, filled from FDF, XFDF or JSON |
| `xfa` | XFA form data as XML; `fill` fills XFA forms too, running their calculations and validations |
| `encrypt`, `decrypt` | AES-256, AES-128 and RC4 passwords |
| `sign`, `signatures`, `timestamp` | Digital signatures (PAdES): sign, time-stamp, and verify existing ones with revocation checks |
| `attach`, `unpack` | File attachments |
| `compress`, `uncompress` | Compressed or decoded streams |
| `text` | Text extraction |
| `content` | List, move, delete and retype the text, shapes and images of a page |
| `render` | Pages to PNG images, with ICC colour management |
| `convert` | PNG and JPEG images to PDF, and PDF pages to PNG |
| `jam` | Scale and n-up pages (pdfjam) |
| `serve` | The web editor |

### pdftk, pdfjam and convert

When the first argument is not a pdftools command, it is read as a pdftk,
pdfjam or convert command line:

```sh
pdftools in.pdf cat 1-3 output out.pdf                   # pdftk
pdftools A=a.pdf B=b.pdf cat A1 B2-end output out.pdf    # pdftk handles
pdftools --nup 2x1 --landscape in.pdf --outfile out.pdf  # pdfjam
pdftools - -alpha off pdf:- < sig.png > sig.pdf          # convert
pdftools -density 150 in.pdf page-%d.png                 # convert
```

Most pdftk operations are supported, and on the test corpus the `dump_data`
reports match pdftk-java byte for byte. Page placement agrees with pdfjam to
within a few thousandths of a point. `convert` turns PNG and JPEG images into
PDFs, and PDF pages into PNG images.

## Web editor

```sh
pdftools serve --open document.pdf
```

The editor runs at <http://127.0.0.1:8080/>, with PDF.js built into the binary,
so it works offline. It reorders, rotates, inserts and deletes pages, fills
forms and adds form fields, adds comments, highlights, signatures and images,
changes the text and graphics already on a page (retype a line, move a logo),
signs documents and checks their digital signatures, and edits metadata, with
undo and redo. The reference for the CLI, the editor and the HTTP API is at
<http://127.0.0.1:8080/docs>.

| Preparing a form | Comments and a signature |
|---|---|
| ![Form fields](screenshots/forms.png) | ![Annotations](screenshots/annotate.png) |

| Checking a digital signature | Dark theme |
|---|---|
| ![Digital signature](screenshots/signatures.png) | ![Dark theme](screenshots/editor-dark.png) |

The server has no authentication and listens on `127.0.0.1`; use
`--host 0.0.0.0` only on a trusted network.

## Form scripts

The editor and `pdftools fill` run a form's scripts, as a viewer does:
JavaScript (ECMAScript 2015) in AcroForm fields and XFA forms, and FormCalc in
XFA forms; `fill --no-scripts` fills without them. They run in a sandbox that
sees only the document, with limits on steps, memory and call depth. Nothing a
script does reaches outside the document, by design:

- submitting a form, sending mail and opening URLs or other files are reported,
  not performed, and FormCalc's Get, Post and Put are refused;
- XFA scripts marked `runAt="server"` do not run, as in Adobe Reader;
- XFA template fragments come only from local files, under the PDF's folder or
  `--fragments DIR`, or from files uploaded in the editor, never from the
  network; files that declare XML entities are refused.

## Stability

pdftools follows [semantic versioning](https://semver.org/) from 1.0. Within
1.x, what the reference documents keeps working as documented:

- the commands, their options and exit statuses;
- the `pdftk`, `pdfjam` and `convert` command lines;
- the editor's HTTP API: its endpoints, their parameters, the JSON they take
  and return, and the error codes.

New commands, options, endpoints and fields in JSON replies can come in any
1.x release. The bytes of the files written, how pages are drawn, and the
wording of messages are not covered: they change when a bug is fixed or the
output improves.

## Building

Requires [Zig 0.17.1](https://ziglang.org/download/).

```sh
zig build test                     # unit tests
zig build -Doptimize=ReleaseSafe   # zig-out/bin/pdftools
zig build release                  # binaries for every platform in zig-out/release/
bash scripts/smoke.sh              # end-to-end checks of zig-out/bin/pdftools
```

With make, `make check` runs the unit tests, smoke tests and linters as CI
does, and `make help` lists the other tasks.

## License

MIT, see [LICENSE](LICENSE). The bundled PDF.js is under the Apache License 2.0.
