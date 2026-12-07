# PrinterOTG Writer

An iOS/iPadOS word processor for Word documents, with printing to AirPrint,
network, and **USB-only printers through a USB-C OTG adapter**.

## Layout

| Path | What |
|---|---|
| `Sources/WordCore` | Platform-independent core: ZIP + inflate, DOCX reader/writer, page bitmaps, Epson ESC/P2 and PCL encoders, IPP request builder. |
| `Tests/WordCoreTests` | Unit tests for the core (`swift test`). |
| `App/Sources` | SwiftUI app: document library, Word-style ribbon editor, pagination, print sheet, print server setup. |
| `bridge/` | PrinterOTG Bridge: shares a USB printer from a PC, Mac or Raspberry Pi so iPhones can print to it. |
| `project.yml` | XcodeGen spec. Run `xcodegen` on a Mac to create the Xcode project. |

## Build

```sh
swift test          # core library, macOS or Linux
brew install xcodegen && xcodegen && open PrinterOTGWriter.xcodeproj
```

## Printing paths

| Path | How |
|---|---|
| USB printer via print server | The printer's USB cable goes into a USB print server box on the same Wi-Fi. **Print > Add Print Server** finds it (Bonjour, or a scan of port 9100 on the Wi-Fi subnet), prints a test page and saves it. The app rasterizes each page and sends Epson ESC/P2 or PCL straight to the printer through the box. No PC is involved. |
| PrinterOTG Bridge | Same as above, with a Raspberry Pi or computer instead of a box (see below). |
| AirPrint | Pages render to PDF and go to the iOS print dialog. |
| IPP by address | PDF sent with an IPP Print-Job request. |

The rasterize-on-device approach follows the way PrinterShare for Android
works: the printer only receives dots, so no printer-side driver is needed.
No PrinterShare code is used.

### Why there is no USB-cable printing

iOS does not let apps send data to USB printers, on any iPhone, through
Lightning or USB-C, and whether the app comes from the App Store or is
sideloaded as an IPA. Only a jailbreak removes that limit. A print server
box is the closest supported setup: plug it in once, then print over Wi-Fi.
When buying one, check that it supports raw printing on TCP port 9100
(often listed as "RAW", "JetDirect" or "Port 9100").

Older Epson inkjets and ESC/P2 dot-matrix printers print with
**Epson ESC/P2**. Some Epson inkjets from about 2008 onward accept only
ESC/P-R, which is not implemented yet. The test page shows which works.

### Sharing a USB printer with iPhones (PrinterOTG Bridge)

This is how App Store apps such as PrinterShare reach USB printers from an
iPhone: a computer shares the printer over Wi-Fi. Plug the printer into any
Windows, Mac, Linux or Raspberry Pi computer on the same network and run:

```sh
pip install zeroconf            # lets iPhones find the bridge automatically
python3 bridge/printotg_bridge.py --list
python3 bridge/printotg_bridge.py --printer /dev/usb/lp0 --language escp2
```

`--printer` takes a Linux device (`/dev/usb/lp0`), a CUPS or Windows queue
name (Windows also needs `pip install pywin32`), or `usb:VVVV:PPPP` to talk
to the USB printer directly with `pyusb` when no driver is installed. In the
app, choose **Print > Add Print Server**. The bridge appears by name, and
the app picks ESC/P2 or PCL from what the bridge advertises. Without
`zeroconf`, use **Scan network** or type the computer's IP address.

The bridge has no authentication: anyone on the same network can send it
print jobs. Run it on trusted networks only.

## Formats

| Format | Open | Save |
|---|---|---|
| .docx / .docm / .dotx / .dotm | Yes | Same file |
| .doc (Word 97–2003 binary) | Text, paragraphs, tables as text, page breaks; converted to .docx on import | .docx |
| Word 2003 XML (.xml) | Yes; converted to .docx on import | .docx |
| .rtf | Yes | Yes |
| .txt | Yes | Yes |
| PDF | No (shows a message) | Export |

The format is detected from the file content, not the name. Every file is
copied into the app's own folder (On My iPhone > PrinterOTG Writer) before it
is opened, so opening never depends on another app's file permission.

The editor keeps, and writes back to .docx: paragraphs, styles, alignment,
left indent, lists, bold/italic/underline/strike, superscript/subscript,
font, size, colour, highlight, hyperlinks, pictures, footnotes (endnote marks
are kept), comments, tracked changes, fields (table of contents, captions,
citations, page numbers, merge fields), Office Math (kept unchanged while its
text is unchanged), header and footer text, page numbers, watermark, page
borders, columns, line numbers, hyphenation, bibliography sources, page size,
orientation and all four margins. Text in text boxes is moved after the
paragraph that holds the box. Tables are edited as a text grid.

Saving a document that was opened from a file keeps every part this editor
does not regenerate (styles, numbering, themes, fonts, endnotes, custom XML,
glossary). Headers and footers are regenerated as text, so pictures inside an
original header are not kept.

Output is standard OOXML (`compatibilityMode` 15), so Word 2007 to 365, WPS
Office, MobiSystems OfficeSuite and LibreOffice open it. Word 2003 opens it
with Microsoft's Compatibility Pack.

## Ribbon

All eleven Word tabs: File, Home, Insert, Draw, Design, Layout, References,
Mailings, Review, View, Help. Every command works:

- **Insert**: page break, table, picture (Photos or Files), shapes, link,
  comment, header, footer, page number, date and time, symbol, equation
  (linear form).
- **Draw**: pen and eraser (PencilKit, finger or Apple Pencil), ink to text
  (handwriting recognition with Vision).
- **Design**: document font, page colour, styles, watermark, page borders.
- **Layout**: orientation, 16 paper sizes plus **custom size**, margin presets
  plus **custom margins**, columns, breaks, line numbers, hyphenation.
- **References**: table of contents, footnotes, citations with a source list,
  bibliography, captions.
- **Mailings**: mail merge from a CSV file, envelopes, labels (Avery 5160,
  5163, L7160, L7163).
- **Review**: spelling, define, word count, read aloud, comments, track
  changes (accept/reject all), compare two documents.
- **View**: read mode, page colour, print preview, navigation pane, zoom.

Columns, line numbers, header, footer, page numbers, watermark, borders and
footnotes show when printing or exporting to PDF; the editor shows one
continuous column of text.

## Testing status

- Core: `swift test` passes on Linux with Swift 6.0.3 (30 tests: ZIP,
  inflate, CRC, DOCX read/write round trips of every feature above, package
  rewrites, damaged-file recovery, Word 97 .doc reading, CSV, mail merge,
  compare, labels, envelopes, PackBits, dithering, ESC/P2, PCL, IPP). A corpus
  of files written by LibreOffice (.docx and .doc) and python-docx is read and
  re-saved.
- Interop: LibreOffice opens the rich sample written by WordCore and renders
  the header, footer, page number, watermark, page borders, line numbers,
  link, picture, tracked changes, caption and footnote. Equations could not
  be checked because LibreOffice Math is not installed in CI.
- App: built in GitHub Actions and run in the iOS Simulator by UI tests
  (create and type, open a .docx, every ribbon tab, page break, import of
  LibreOffice and python-docx files and a Word 97 .doc, custom page size,
  header, track changes). Not yet tested on a real iPhone.
- Bridge: `python3 -m unittest` in `bridge/` passes (job forwarding, large
  jobs, concurrent jobs, failures, device-file output). Bonjour advertising
  was checked with a zeroconf browser. Not yet tried with a real printer.
- Real printers: not yet tested.
