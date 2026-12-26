# Omarchy Clipboard (Raycast-style)

A replacement for Omarchy's built-in clipboard picker, styled after Raycast's
clipboard history: filter tabs, link and image previews, search through the
text inside screenshots, and pins.

![The picker on the All tab, with a copied image selected and previewed](screenshot.png)

## Install

Needs Omarchy 4 (the shell with `omarchy plugin`).

```bash
omarchy plugin add https://github.com/JohnC0de/omarchy-clipboard.git --enable
```

Enabling it switches off the built-in `omarchy.clipboard`. `Super + Ctrl + V`
opens this one instead. The history file is the same one the built-in uses, so
the entries you already have stay.

Update with `omarchy plugin update johnc0de.clipboard`. To go back to the
built-in (it keeps 500 entries and drops previews and pins, so the history
shrinks the moment it loads):

```bash
omarchy plugin disable johnc0de.clipboard
omarchy plugin remove johnc0de.clipboard
```

## What it adds

- **Opens where you need it.** `Ctrl + V` already pastes the newest copy, so the
  cursor starts on the one before it.
- **Recent copies are large.** The last 10 minutes show up to four lines of text
  and a big thumbnail. Older entries take one line each, grouped by day, back to
  the first entry in the history.
- **Titles that tell entries apart.** Images are titled with the text inside
  them. When two texts start the same, the shared part is dimmed and the part
  that differs stays visible.
- **Tabs.** Pinned, All, Text, Links, Images, Files and Colors. It opens on All,
  so `←` goes straight to Pinned. A single `http(s)` URL is a link, `file://`
  lines are files, and one CSS color (`#hex`, `rgb()`, `hsl()`) is a color.
- **Pins.** Each pin has a name and a fixed place. Hold `Ctrl` in any tab to see
  them, and add the number to paste one. Pins stay out of the other tabs unless
  a search matches them. Overflow never removes them, and `Shift + Delete` keeps
  them when it clears the history.
- **Preview.** The whole image, the link card (Open Graph image, title and
  description, or the YouTube thumbnail), a color swatch, or the text, with one
  line below for the app, time and size.
- **Search.** Covers the text, the source app, link titles, descriptions and
  sites, pin names, and the OCR text of images, and shows the passage that
  matched.
- **Larger history.** 5000 entries instead of 500. Copies that differ only in
  surrounding whitespace or line endings count as one entry. Image files are
  deleted when their entry leaves the history.

## Keys

| Key | Action |
|---|---|
| `Enter` | Paste |
| `Shift + Enter` | Copy |
| `Alt + Enter` | Open the link, file or image |
| `→` / `←` or `Tab` / `Shift + Tab` | Next or previous tab |
| `Ctrl + 1` to `Ctrl + 9` | Paste that pin |
| `Ctrl + ↓` / `Ctrl + ↑` | Next or previous day |
| `Shift + ↓` / `Shift + ↑` | Scroll the preview |
| `Ctrl + P` | Pin and name, or unpin |
| `Ctrl + E` | Rename a pin |
| `Alt + ↑` / `Alt + ↓` | Reorder pins |
| `Ctrl + R` | Fetch or refresh the preview |
| `Delete` | Remove the entry |
| `Shift + Delete` | Clear the history, except pins |
| `Esc` | Clear the search, then the tab, then close |

## Previews

`clipboard-meta` builds the previews. It is a Perl script that uses only what
Omarchy already installs (Perl, `curl` and `tesseract`), and the picker runs
one job at a time at low priority.

- **Links.** YouTube through its oEmbed endpoint. Other pages through the Open
  Graph and Twitter tags in their `<head>`. The preview image and favicon are
  saved to `~/.cache/omarchy-clipboard/`, so the picker never loads a remote
  URL.
- **Images.** Dimensions, size and OCR text. OCR reads every installed
  `tesseract` language (`pacman -S tesseract-data-por` adds Portuguese, for
  example). Set `OMARCHY_CLIPBOARD_OCR_LANGS=eng+por` to choose.
- **When.** A new copy gets its preview right away. An older entry gets one
  when the cursor rests on it for 300 ms.
- **Links that work only once.** Sign-in, reset, verify, invite and links with
  `token=`, `code=` or similar are never fetched on their own, because one GET
  can spend them. `Ctrl + R` fetches them on request.

## Files

- `~/.local/state/omarchy/clipboard-history.json`: the history, shared with the
  built-in picker. The extra fields (`meta`, `app`, `copiedAt`, `pinned`,
  `pinName`, `pinOrder`) are ignored by Omarchy's paste helpers.
- `~/.local/state/omarchy/clipboard-images/`: copied images.
- `~/.cache/omarchy-clipboard/`: link previews and favicons.

Capture still runs Omarchy's own `capture.sh`, so capture fixes from Omarchy
updates apply. Changes to the built-in picker's QML do not: this is a fork of
`/usr/share/omarchy/shell/plugins/clipboard/`.

## License

MIT, like Omarchy, which this plugin is forked from. See [LICENSE](LICENSE).