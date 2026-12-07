# PrinterOTG Writer

An iOS/iPadOS word processor for Word documents, with printing to AirPrint,
network, and **USB-only printers through a USB-C OTG adapter**.

## Layout

| Path | What |
|---|---|
| `Sources/WordCore` | Platform-independent core: ZIP + inflate, DOCX reader/writer, page bitmaps, Epson ESC/P2 and PCL encoders, IPP request builder. |
| `Tests/WordCoreTests` | Unit tests for the core (`swift test`). |
| `App/Sources` | SwiftUI app: document browser, rich-text editor, pagination, print sheet, USB client. |
| `App/PrinterDriver` | DriverKit extension that drives USB printer-class devices. |
| `bridge/` | PrinterOTG Bridge: shares a USB printer from a PC, Mac or Raspberry Pi so iPhones can print to it. |
| `project.yml` | XcodeGen spec. Run `xcodegen` on a Mac to create the Xcode project. |

## Build

```sh
swift test          # core library, macOS or Linux
brew install xcodegen && xcodegen && open PrinterOTGWriter.xcodeproj
```

## Printing paths

| Path | Devices | How |
|---|---|---|
| AirPrint | All iPhones and iPads | Pages render to PDF and go to `UIPrintInteractionController`. Also reaches USB printers shared from a Mac/PC or a CUPS box such as a Raspberry Pi. |
| USB OTG | iPads with M1 or later, iPadOS 16+ | The PrinterOTG DriverKit extension claims the USB printer interface (class 7). The app rasterizes each page, encodes it as ESC/P2 (Epson) or PCL (generic), and sends it to the bulk-out endpoint. |
| Raw 9100 | All | Same raster data over TCP, for network printers and USB-to-network print servers. |
| IPP | All | PDF sent with an IPP Print-Job request. |

The rasterize-on-device approach follows the way PrinterShare for Android
works: the printer only receives dots, so no printer-side driver is needed.
No PrinterShare code is used.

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
app, choose **Shared USB printer (Bridge)**. The bridge appears by name, and
the app picks ESC/P2 or PCL from what the bridge advertises. Without
`zeroconf`, choose **Network raw (port 9100)** and type the computer's IP
address.

The bridge has no authentication: anyone on the same network can send it
print jobs. Run it on trusted networks only.

### USB limits (read before shipping)

- **iPhone cannot do USB printing.** iOS gives apps no USB host access and
  iPhone does not run DriverKit. iPhone users print through AirPrint, a
  print server, or a computer sharing the printer.
- The `com.apple.developer.driverkit.transport.usb` entitlement must be
  requested from Apple. Until Apple grants it, the extension does not load.
- After installing, the user enables the driver in Settings.
- ESC/P2 works on ESC/P2 dot-matrix printers and older Epson Stylus inkjets.
  Some Epson inkjets from about 2008 onward accept only ESC/P-R, which is not
  implemented yet. Those need AirPrint or a computer with Epson's driver.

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

- Core: unit tests are written for ZIP, inflate, CRC, DOCX read/write round trips,
  PackBits, dithering, ESC/P2, PCL and IPP encoding. They have not been
  run yet: no Swift toolchain was available where this was written.
- Bridge: `python3 -m unittest` in `bridge/` passes (job forwarding, large
  jobs, concurrent jobs, failures, device-file output). Bonjour advertising
  was checked with a zeroconf browser. Not yet tried with a real printer.
- App, DriverKit extension and real printers: **not yet built or tested.**
  They need Xcode, an M-series iPad and the target printers.
