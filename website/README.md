# TrayNook landing page

The static Astro site lets visitors try TrayNook’s dropdown, arrange five icons, and copy the Homebrew install command. It uses local assets, system fonts, and plain browser JavaScript.

## Develop and verify

Use Node.js 22.23.4 or later and npm 9.6.5 or later. Run these commands from the repository root.

```sh
npm --prefix website ci
npm --prefix website run dev
```

Open <http://localhost:4173>. If the port is busy, pass `-- --port 4180` to the dev command. Press **Ctrl+C** to stop it.

```sh
npm --prefix website run build
npm --prefix website test
python3 website/check.py
```

The Node tests cover layout changes, temporary icon visibility, dropdown positioning, language selection, translations, appearance preferences, GitHub counts, and the copy buttons. The offline checker inspects all three built pages, their links and metadata, accessible labels, the original screenshots, and the installation instructions.

With Google Chrome installed, run `npm --prefix website run test:demo` after building. It checks the introductory hint, window resizing, menu bar pixels, icon selection and movement, and the localized Homebrew buttons before and after the first stable release. It serves the build from disk inside Playwright and blocks external requests.

## Page and preferences

- Edit the shared layout in `src/components/Landing.astro` and the English and Russian copy in `src/i18n/`. The native app currently ships in English. Keep its controls recognizable in Russian instructions.
- `/en/` and `/ru/` serve their chosen language. At `/`, a saved language choice takes priority over the browser's supported language, with English as the fallback. Without JavaScript, the root serves English and the language links still work.
- The appearance selector follows the system by default. Light and Dark persist in `traynook.theme` when storage is available. Without JavaScript, presentation follows the system through CSS.
- The header groups the GitHub repository link with Stars and Forks. Counts come from a single unauthenticated GitHub API request per page load. The links stay usable when the request fails.

## Interactive demo

The demo opens on **Settings → Layout** with five running apps across three sections.
While Layout is open, a curved arrow and a localized prompt invite visitors to
drag an icon. When the Telegram row comes into view, its icon lifts once.
Interacting with the demo cancels the animation.
Settings keeps its top and sides fixed as the bottom edge adjusts to the content.
Reduce Motion keeps the arrow static, skips the hint and makes resizing instant.

**View dropdown** opens the tray. Its gear and **Open Settings** return to the
editor. Edits last until reset or reload. Permission grants, login preferences,
and app menus are simulated locally and never affect macOS.

Keep the demo in sync with [SettingsView and DropdownView](../Sources/TrayNook/Views.swift),
[LayoutPreviewView](../Sources/TrayNook/LayoutPreviewView.swift),
[PreviewMove](../Sources/TrayNook/LayoutPresentation.swift), and
[PreviewDropTarget](../Sources/TrayNook/PreviewDropTarget.swift). The demo includes
only the settings relevant to the example.

After presentation changes, check narrow and wide screens in both languages and appearances.

1. Choose a destination beside an app or drag its row. With the app name focused,
   use ↑ and ↓ to reorder or ← and → to change sections. Verify Undo and Redo.
2. **Show system and offline items** reveals protected controls and a saved app.
   **Show All Temporarily** shows all running apps until the tray opens again.
3. In **General**, check that **Launch at Login** starts checked. Change the number
   of controls per row and choose **View dropdown**. The first slot is always the gear.
4. Open an app from the dropdown. Only its icon should reappear in the menu bar
   until Escape or a click outside the menu. **Reset** restores all demo defaults.

## Product images

The owner supplied the two original PNGs in `public/assets/native-ui/`. The 532 × 234 dropdown shows the launcher, gear and four app icons. The 1597 × 2000 Settings capture shows the complete Layout window. Both languages and appearances use the same files. Dimensions and original file hashes are recorded in [provenance.json](public/assets/native-ui/provenance.json).

Both full-size screenshots are linked under **Where icons go**. With JavaScript disabled, the hero shows the same five apps in a static preview and links to the original screenshots. The mountain wallpaper in `public/assets/alpine.webp` is an AI-generated illustration for the demo.

The app icon and favicon derivatives come from [Support/AppIcon.png](../Support/AppIcon.png). The localized 1200 × 630 social cards use the same artwork. Navigation icons and the recolored Spotify and Discord marks are Tabler Icons v3.35.0, distributed under their [MIT notice](public/assets/tabler-LICENSE.txt).

## Installation status

**Install with Homebrew** links to the installation section. It and the FAQ share
`src/components/HomebrewCommands.astro`. The copy buttons use the same fixed command
in both languages. If the clipboard is unavailable, the page selects the command
for manual copying. With JavaScript off, visitors can still select the text.

The component checks the public [tap tree](https://github.com/TrayNook/homebrew-tap)
once per page load, without credentials or a referrer. Finding `Casks/traynook.rb`
switches both notes to Terminal instructions. The versions link goes directly to
the Casks directory as soon as one exists, even for prereleases. Network failures
leave the static instructions intact. No command text comes from the network.

## Publishing

The configured GitHub Pages target is <https://traynook.mahenzon.ru/>. Astro builds the custom domain into canonical links, language alternates, and social metadata. It also copies `public/CNAME` and `public/.nojekyll` into its output so branch-based Pages publishing preserves the domain and `_astro/` assets.

1. Select **GitHub Actions** as the Pages source. On pushes to `master` or manual runs on `master`, [Build and test](../.github/workflows/ci.yaml) deploys `website/dist/` after the website checks pass.
2. Configure `traynook.mahenzon.ru` in the repository's **Settings → Pages**. Point the `traynook` CNAME in the `mahenzon.ru` DNS zone to `traynook.github.io`.
3. Enable **Enforce HTTPS** once Pages issues the certificate. Check both locale routes, the installation links, and a social preview against the public domain.
