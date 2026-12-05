# MDReader

> **Read Markdown like a book, not an IDE.**
> Calm, lightweight, offline native Markdown reader for **macOS**, **Windows**, and **Linux**.

[![Website](https://img.shields.io/badge/Website-GitHub%20Pages-b84427?style=flat-square)](https://alazbatu.github.io/md-reader/)
[![Release](https://img.shields.io/github/v/release/AlazBatu/md-reader?style=flat-square&color=171614)](https://github.com/AlazBatu/md-reader/releases/latest)
[![License: MIT](https://img.shields.io/badge/License-MIT-4e4b45?style=flat-square)](LICENSE)

---

## Why MDReader?

Reading long specs, READMEs, or notes inside a full IDE feels noisy. MDReader is built strictly for reading:

- **Native & tiny** — Built with Rust + Tauri v2 using your OS's built-in WebView (zero Electron overhead).
- **Default `.md` app** — Registers `.md`, `.markdown`, `.mdown`, and `.mkd` file associations across macOS, Windows, and Linux.
- **Editorial typography** — Centered 720px measure, comfortable line height, instant **Sans / Serif** switch, adjustable font size, and 4 themes (**System**, **Light**, **Sepia**, **Dark**).
- **Live reload on save** — Watches the file's directory so atomic saves from VS Code, Cursor, Neovim, or any editor refresh immediately while preserving your scroll position.
- **Quiet navigation** — Collapsible Table of Contents, fast in-document search, local relative image & Markdown link support, syntax highlighting with one-click copy, and clean print-to-PDF.
- **100% offline** — Zero telemetry, zero external CDN requests.

Try the interactive browser preview on the **[project website →](https://alazbatu.github.io/md-reader/)**

---

## Download & Install

Grab the latest installer from **[GitHub Releases](https://github.com/AlazBatu/md-reader/releases/latest)**:

| OS | Package | Set as Default `.md` Reader |
| :--- | :--- | :--- |
| **macOS** | `.dmg` (Apple Silicon & Intel) | Right-click any `.md` file → *Get Info → Open With → MDReader → Change All* |
| **Windows** | `.exe` / `.msi` | Registered automatically by installer; choose MDReader via *Open With → Always* |
| **Linux** | `.deb` / `.AppImage` | `xdg-mime default md-reader.desktop text/markdown` |

> **Bonus (macOS ultra-lightweight edition):** `macos-swift/` also contains an optional ~900 KB pure Swift + AppKit + WKWebView macOS build (`./macos-swift/scripts/build.sh` + `swift macos-swift/scripts/set_default.swift`).

---

## Keyboard Shortcuts

| Action | macOS | Windows / Linux |
| :--- | :--- | :--- |
| Open file | `⌘O` | `Ctrl+O` |
| Find in document | `⌘F` | `Ctrl+F` |
| Toggle Table of Contents | `⌘T` | `Ctrl+T` |
| Switch Sans / Serif | `⌘⇧F` | `Ctrl+Shift+F` |
| Font size (+ / − / reset) | `⌘+` / `⌘-` / `⌘0` | `Ctrl+=` / `Ctrl+-` / `Ctrl+0` |
| Reload from disk | `⌘R` | `Ctrl+R` |
| Reveal in Finder / Explorer | `⌘⇧R` | `Ctrl+Shift+R` |
| Print / Save as PDF | `⌘P` | `Ctrl+P` |

---

## Build From Source

Requires [Rust](https://rustup.rs/) (and `libwebkit2gtk-4.1-dev` on Linux).

```bash
git clone https://github.com/AlazBatu/md-reader.git
cd md-reader
npx @tauri-apps/cli build
```

Or run directly in development:

```bash
cargo run --manifest-path src-tauri/Cargo.toml -- README.md
```

---

## License

[MIT](LICENSE) © 2026 Batuhan Arslan
