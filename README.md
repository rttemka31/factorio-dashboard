# 📊 Factorio Dashboard

A live dashboard for Factorio 2.0 (Space Age too) that you keep open on a second monitor or a phone. A small mod writes statistics from the game every 5 seconds, a tiny Node.js server serves them as a web page: what your factory produces and consumes, whether there's enough power, and how far along the research is.

## What's inside

| Section | Features |
|---|---|
| 📦 **Production** | Produced, consumed and balance per minute for every item and fluid, averaged over 1 minute, 10 minutes or 1 hour; deficits in red; search and sorting |
| 🗂️ **Categories** | Items are grouped like the in-game crafting tabs: resources, materials, intermediates, science, other planets, logistics, production, space, combat |
| ⚙️ **Machine only** | A separate tab with items that can't be crafted by hand: plates, plastic, engines and so on |
| 📈 **Charts** | A sparkline for the last 30 minutes in every row, a big chart with a scale when you click a row |
| ★ **Favorites** | Star the items you watch, and they stay at the top of the list |
| ⚡ **Electricity** | Consumption now and on average, generator load with a "not enough power" warning, a 30-minute chart, top consumers and what produces the power |
| 🔬 **Research** | Current technology, progress, time left, science packs used / required with production rates, the research queue |
| 🌍 **Planets** | Switch between Nauvis, Vulcanus, Fulgora, Gleba, Aquilo and space platforms |
| 🌐 **Languages** | English and Russian interface; item, building and technology names come from the game's own translations |
| 📱 **Phone** | Opens on any phone in the same Wi-Fi network, the layout adapts to small screens |

## 📸 Screenshots

| Desktop | Phone |
|:---:|:---:|
| ![Desktop](docs/screenshots/desktop.png) | ![Phone](docs/screenshots/phone.png) |

## Getting started

You'll need Factorio 2.0 and [Node.js](https://nodejs.org/) 18 or newer. The server has no dependencies, so there's nothing to install with npm.

```
git clone https://github.com/rttemka31/factorio-dashboard.git
cd factorio-dashboard
```

1. Copy the `mod/factorio-dashboard` folder into the Factorio mods folder: `%APPDATA%\Factorio\mods\`.
2. Start Factorio, make sure **Factorio Dashboard** is enabled in the Mods menu, and load a save.
3. Start the server:

   ```
   node server.js
   ```

4. Open http://localhost:3000.

The first numbers show up about 5 seconds after the save is loaded. Charts fill up as the game runs.

## 💻 One-click launch (Windows)

Double-click **`start.bat`**: the server starts in a console window and the dashboard opens in your browser. To stop it, close the window.

To launch from the desktop, create a shortcut to `start.bat` (you can give it the Factorio icon).

## 📱 On a phone

Click the phone button in the top right corner: it shows the address to open, something like `http://192.168.1.10:3000`. The phone has to be on the same Wi-Fi network as the computer.

The first time the server starts, Windows may ask whether Node.js can use the network. Allow it for **private networks** only, otherwise the phone won't be able to connect.

If you don't want the dashboard visible in your local network at all, start the server with `HOST=127.0.0.1`.

## Settings

The server is configured with environment variables, all of them optional:

| Variable | Default | What it does |
|---|---|---|
| `PORT` | `3000` | Port of the web page |
| `HOST` | `0.0.0.0` | `127.0.0.1` makes the dashboard reachable from this computer only |
| `FACTORIO_USER_DIR` | `%APPDATA%\Factorio` | Factorio user data folder, where `script-output` lives |
| `FACTORIO_DATA_DIR` | read from the game log | Factorio `data` folder, used for icons and translations |

## Limitations (honestly)

- Like any mod, it turns off Steam achievements for the save.
- In multiplayer every player needs the mod (the game requires the same mods for everyone), and the dashboard shows the statistics of the computer it runs on.
- Statistics are collected for the `player` force only.
- Chart history lives in the server's memory: the last 30 minutes of game time, starting over when the server restarts.
- Generator load is counted against the maximum output of all generators: a steam engine without steam still counts, solar panels count at their daytime peak.
- Electric poles and generators are rescanned once a minute, so a new generator shows up in the load with a delay.
- There's no login: anyone in your local network who knows the address can see the page (read only).

## How it works

```
Factorio + mod  ──every 5 s──▶  script-output/dashboard/stats.json  ◀──  server.js  ──▶  browser / phone
```

The mod uses the game's own production statistics (the same numbers as in the Production window) and writes them to a file. The server reads that file, keeps 30 minutes of history for charts, and serves icons and names straight from the game's `data` folder.

## Structure

Lua for the mod, Node.js with built-in modules only for the server, plain HTML, CSS and JS for the page: no bundler and no npm.

```
mod/factorio-dashboard/     the Factorio mod
    control.lua             collects production, power and research statistics, writes stats.json
    info.json               mod name, version, dependencies
    changelog.txt           version history (shown in the in-game mod manager)
    locale/                 mod name and description in English and Russian
    thumbnail.png           mod icon
server.js                   web server: the page, stats, chart history, icons and translations
public/index.html           the dashboard page
start.bat                   one-click launch on Windows
docs/screenshots/           screenshots for this README
```
