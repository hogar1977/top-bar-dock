# Identity fixtures

These rows must stay green. The matcher lives in `Identity.js`; do not replace
it with AppSearch / heuristicLookup-only.

| Window (Hyprland) | Must resolve to | Must not resolve to |
|---|---|---|
| Vivaldi browser, class `vivaldi-stable` | `vivaldi-stable` | Photocrowd, YouTube, Gemini |
| Photocrowd web-app (`__` / `.webview` / photocrowd class or title) | Photocrowd pin / desktop id | `vivaldi-stable` |
| YouTube web-app | YouTube pin / desktop id | `vivaldi-stable` |
| Gemini web-app | Gemini pin / desktop id | `vivaldi-stable` |
| Steam client | `steam` | `steam-friends`, `steam-app-*` |
| Friends List / Friends & Chat | `steam-friends` | `steam` |
| Steam Settings | `steam-settings` | `steam` |
| `steam_app_<id>` game | that game / `steam-app-<id>` | `steam` |
| `steam_proton` / Wine app with matching desktop file (e.g. Sequator) | that app's desktop id / name | `steam` |
| Bottles-run app pin `com.usebottles.bottles.App_<hash>` | that app | bare `com.usebottles.bottles` / Bottles container |
| Bare `com.usebottles.bottles` window | unpinned tail chip, never merged into a Bottles-app pin | any `com.usebottles.bottles.App_*` pin |
| `steam_proton` / Wine app without desktop file | distinct chip by window title | `steam` |
| Stremio (`Stremio` class, GIO `stremio.desktop`) | `stremio` + desktop icon | letter `S` fallback |
| `org.omarchy.agent` running opencode (child `opencode`) | `opencode` pin | `opencode` chip lighting for gemini/other |
| `org.omarchy.agent` running another TUI (child e.g. `gemini`) | that tool's chip, never `opencode` | `opencode` |
| Plain terminal (child shell only) | terminal entry | TUI chip |
| Vivaldi web-app (`--app=<url>` + `__` class) | that web-app pin via Exec URL | `vivaldi-stable` |
| Pinned app alive only in tray (no window) | pinned chip, minimized-style dot, desktop icon, tray menu appended | second chip / generic icon |
| Wine system helpers (`explorer.exe`, `services.exe`, `winedevice.exe`, etc.) | not relevant | any chip |
| Steam "Launching…" or untitled floating helper | not relevant | any chip |
| Two windows of one desktop id | one chip | two chips |
