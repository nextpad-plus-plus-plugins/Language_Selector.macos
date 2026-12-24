# Language Selector for Nextpad++ (macOS)

macOS port of the Windows Notepad++ plugin
[Language Selector](https://github.com/hassaine-abdellah/npp-language-selector/)
(Abdellah Hassaine, MIT). Pops a language picker on new/extensionless tabs so
syntax highlighting can be set without saving the file; favourite languages are
pinned on top of the list (MRU-evicted, size configurable 1–10).

Menu: Plugins ▸ Language Selector — Select Language / Settings / About.
Settings: max favourites, auto-show on new tabs. Config in
`plugins/Config/LanguageSelector.ini` (same keys as Windows).

## Host version note

Setting a buffer's language needs **Nextpad++ 1.1.5** (`NPPM_SETCURRENTLANGTYPE`
is dispatched from 1.1.5; public 1.1.4 defines it but ignores it). On 1.1.4 the
picker still works but applying is a no-op with a one-time status notice.
Everything is gated in code.

## Port notes

- The language list is built live from the host via `NPPM_GETLANGUAGENAME`
  (Windows hardcodes 96 entries) — it can never drift from what the host knows.
- The owner-drawn Win32 dialogs become NSPanels (grouped NSPopUpButton with
  disabled headers + Favourite checkbox; Settings panel).
- Shown-buffer bookkeeping uses intptr_t buffer ids and also evicts on
  `NPPN_FILECLOSED`; shutdown suppression via `NPPN_BEFORESHUTDOWN` (in 1.1.4).

## Build

```sh
cmake -B build -DCMAKE_BUILD_TYPE=Release
make -C build -j8
make -C build install   # → ~/Library/Application Support/Nextpad++/plugins/LanguageSelector/
```
