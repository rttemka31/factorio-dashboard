<h1><img src="./public/icon-512.png" width="35" height="35" align="absbottom" alt="Factorio Dashboard"> Factorio Dashboard</h1>

A live dashboard for Factorio 2.0 (Space Age too) that you keep open on a second monitor or a phone. A small mod writes statistics from the game every few seconds, a tiny Node.js server serves them as a web page: what your factory produces and consumes, which machines stand idle and why, whether there's enough power, how far along the research is and what the enemies are up to. It can also beep when something goes wrong.

## What's inside

| Section | Features |
|---|---|
| 📦 **Production** | Produced, consumed and balance per minute for every item and fluid, averaged over 1 minute, 10 minutes or 1 hour; deficits in red; search and sorting |
| 🗂️ **Categories** | Items are grouped like the in-game crafting tabs: resources, materials, intermediates, science, other planets, logistics, production, space, combat |
| ⚙️ **Machine only** | A separate tab with items that can't be crafted by hand: plates, plastic, engines and so on |
| 🏭 **Idle machines** | How many assemblers, furnaces, drills and labs of every recipe are working, and how many are waiting for ingredients, have a full output or no power — the bottlenecks at a glance |
| 🔎 **Why it runs short** | Click an item to see its recipe, how many machines are working, what the idle ones wait for and what to do about it. A missing ingredient is followed down to the root cause (science pack → gear wheel → iron plate → iron ore), and if there are simply too few machines, you see roughly how many to add |
| 📈 **Charts** | A sparkline in every row, a big chart with a scale when you click a row, exact values under the mouse or finger. The period buttons switch charts between the last 30 minutes, 3 hours and 12 hours; the history survives a server restart |
| ★ **Favorites** | Star the items you watch, and they stay at the top of the list |
| ⚡ **Electricity** | Consumption now and on average, generator load with a "not enough power" warning, accumulator charge, a chart, top consumers and what produces the power |
| 🔬 **Research** | Current technology, progress, time left, science packs used / required with production rates, the research queue with an estimate for every technology |
| 👾 **Enemies and pollution** | Evolution and what drives it (time, pollution, destroyed nests), pollution in the air, emitted vs absorbed, buildings lost and where the last attack was |
| 🔔 **Alerts** | A banner, a sound and a system notification: a favorite item or a science pack in deficit for 5 minutes, the power grid at its limit, accumulators running out, research finished with an empty queue, an attack |
| 🌍 **Planets** | Switch between Nauvis, Vulcanus, Fulgora, Gleba, Aquilo and space platforms |
| 🌐 **Languages** | English and Russian interface; item, building and technology names come from the game's own translations |
| 📱 **Phone** | Opens on any phone in the same Wi-Fi network, the layout adapts to small screens |
| 🧠 **Remembers the view** | The tab, period, planet, sorting and the deficit filter stay the same after a page reload |
| 🛠️ **Mod settings** | Update interval and idle machine checks can be changed in game, without restarting |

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

The first numbers show up about 5 seconds after the save is loaded, idle machines within a minute. Charts fill up as the game runs.

## 💻 One-click launch (Windows)

Double-click **`start.bat`**: the server starts in a console window and the dashboard opens in your browser. To stop it, close the window.

To launch from the desktop, create a shortcut to `start.bat` and give it the dashboard icon: shortcut **Properties → Change Icon…** → `public\favicon.ico`.

## 📱 On a phone

Click the phone button in the top right corner: it shows the address to open, something like `http://192.168.1.10:3000`. The phone has to be on the same Wi-Fi network as the computer.

The first time the server starts, Windows may ask whether Node.js can use the network. Allow it for **private networks** only, otherwise the phone won't be able to connect.

If you don't want the dashboard visible in your local network at all, start the server with `HOST=127.0.0.1`.

## 🔔 Alerts

Click the bell in the top right corner to turn on sound and system notifications (the browser asks for permission once). The banner under the header works even with the bell off. An alert fires when:

- an item you starred, or a science pack the current research uses, has been consumed faster than produced for 5 minutes;
- the power grid is loaded to 97% or more;
- accumulators are below 10% and still giving out power;
- the research is done and the queue is empty;
- enemies destroyed some of your buildings (with coordinates).

Click an alert to jump to its planet and item, click × to hide it.

Alerts only work while the page is open (a background tab is fine). On a phone the browser doesn't allow system notifications for a plain `http://` address, so there you get the banner and the sound, and only while the screen is on.

## Settings

### Mod

In game: **Settings → Mod settings → Map**.

| Setting | Default | What it does |
|---|---|---|
| Update interval | 5 s | How often the statistics file is written. On a very large base a longer interval saves a little UPS |
| Check idle machines | on | Turn it off if you don't need the Idle machines tab |

### Server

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
- Charts are filled by the server while it runs: if the server was off, that time is a gap. The history is kept for 12 hours of game time in `script-output/dashboard/history.json`; another map starts a new one.
- Idle machines are snapshots taken every 10 seconds and averaged over a minute, so a machine that waits a moment for an inserter can show up as "waiting for ingredients" now and then.
- "Why it runs short" is an estimate from the last minute. Only a few waiting machines of every recipe are looked into, and drills are judged by what they really bring. Items made by hand, by pumps or by boilers can't be explained.
- Generator load is counted against the maximum output of all generators: a steam engine without steam still counts, solar panels count at their daytime peak.
- Buildings (poles, generators, machines) are searched for once a minute, so a new one shows up with a delay.
- Writing the statistics file takes the game a few milliseconds each time, mostly the disk itself. On a huge base raise the update interval in the mod settings.
- There's no login: anyone in your local network who knows the address can see the page (read only).

## How it works

```
Factorio + mod  ──every 5 s──▶  script-output/dashboard/stats.json  ◀──  server.js  ──▶  browser / phone
```

The mod uses the game's own production, power and pollution statistics (the same numbers as in the game windows), checks machine statuses in small batches and writes everything to a file. Work is spread over ticks, so the game doesn't stutter: one surface per tick, buildings are searched for only around the base. Recipes and item groups rarely change, so they go to a separate `recipes.json`. The server reads a file only when it has changed, keeps the chart history, estimates the research time and tracks deficits for the alerts, and serves icons and names straight from the game's `data` folder. The page asks for news every 2 seconds, but gets the numbers (compressed) only when there are new ones, and changes only what differs.

## Structure

Lua for the mod, Node.js with built-in modules only for the server, plain HTML, CSS and JS for the page: no bundler and no npm.

```
mod/factorio-dashboard/     the Factorio mod
    control.lua             collects production, power, research, machine and enemy statistics, writes stats.json and recipes.json
    settings.lua            mod settings: update interval, idle machine checks
    info.json               mod name, version, dependencies
    changelog.txt           version history (shown in the in-game mod manager)
    locale/                 mod name, description and settings in English and Russian
    thumbnail.png           mod icon
server.js                   web server: the page, stats, chart history, research estimate, icons and translations
public/index.html           the dashboard page
public/icon.svg             dashboard icon; favicon.ico, PNGs and manifest.webmanifest are made from it
start.bat                   one-click launch on Windows
docs/screenshots/           screenshots for this README
```
