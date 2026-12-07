# PrinterOTG Writer

An iOS/iPadOS word processor for Word documents, with printing to AirPrint,
network, and **USB-only printers through a USB-C OTG adapter**.

## Layout

| Path | What |
|---|---|
| `Sources/WordCore` | Platform-independent core: ZIP + inflate, DOCX reader/writer, page bitmaps, Epson ESC/P2 and PCL encoders, IPP request builder. |
| `Tests/WordCoreTests` | Unit tests for the core (`swift test`). |
| `App/Sources` | SwiftUI app: document browser, rich-text editor, pagination, print sheet, print server setup. |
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
| .docx / .dotx / .docm | Yes | .docx |
| .rtf | Yes | Yes |
| .txt | Yes | Yes |
| .doc (Word 97–2003 binary) | No: the app asks the user to convert it | No |
| .doc that is really RTF or DOCX | Yes | — |

Saving a .docx keeps every original part (styles, images, headers and
footers, comments, numbering, custom XML). Only the main document part is
regenerated. The editor models paragraphs, styles, alignment, lists,
bold/italic/underline/strike, font, size, colour, tables (as text grid),
page breaks and page size. Content it does not model inside the body (images
inline in text, fields, tracked changes, footnote references, content
controls, SmartArt, equations) is **dropped from the body when you save an
edited file**. Fixing that needs an element-preserving body model.

Output is standard OOXML (`compatibilityMode` 15), so Word 2007 to 365, WPS
Office, MobiSystems OfficeSuite and LibreOffice open it. Word 2003 opens it
with Microsoft's Compatibility Pack.

## Testing status

- Core: `swift test` passes on Linux with Swift 6.0.3 (16 tests: ZIP,
  inflate, CRC, DOCX read/write round trips, PackBits, dithering, ESC/P2,
  PCL, IPP).
- Interop: a .docx written by WordCore opens in LibreOffice with styles,
  lists, table and page break intact, and a .docx re-saved by LibreOffice
  reads back correctly. The `docx-interop` CI job repeats this check.
- Bridge: `python3 -m unittest` in `bridge/` passes (job forwarding, large
  jobs, concurrent jobs, failures, device-file output). Bonjour advertising
  was checked with a zeroconf browser. Not yet tried with a real printer.
- App and real printers: **not yet built or tested.** They need Xcode (or
  the GitLab macOS job), an iPhone, a print server and the target printers.
