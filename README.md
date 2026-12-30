<p align="center"><img src="docs/assets/readme/hero-en.webp" width="880" alt="A Mac screen through one day: at noon the notch opens to show the song that is playing, at sunset it says that Claude finished a task, and at night it is an ordinary notch again. Headline: Your notch, finally useful."></p>

<h1 align="center">islo.</h1>

<p align="center">
  A free Mac app that turns the notch at the top of your screen into a small live panel.<br>
  It shows your song, your next meeting and what your AI agents are doing.<br>
  No notch on your Mac? islo. draws one.
</p>

<p align="center">
  <a href="https://github.com/OzdmrYsn/islo/releases/latest/download/islo.dmg"><b>Download for Mac</b></a> &nbsp;|&nbsp;
  <a href="https://ozdmrysn.github.io/islo/">Website</a> &nbsp;|&nbsp;
  <a href="https://github.com/OzdmrYsn/islo/releases">What's new</a> &nbsp;|&nbsp;
  <a href="README.tr.md">Türkçe</a>
</p>

<p align="center">
  <a href="https://github.com/OzdmrYsn/islo/releases/latest"><img alt="Latest release" src="https://img.shields.io/github/v/release/OzdmrYsn/islo?label=release&color=111111"></a>
  <img alt="macOS 13 or later" src="https://img.shields.io/badge/macOS-13%2B-111111">
  <img alt="Apple Silicon + Intel" src="https://img.shields.io/badge/Apple%20Silicon%20%2B%20Intel-universal-111111">
  <a href="LICENSE"><img alt="MIT License" src="https://img.shields.io/badge/license-MIT-111111"></a>
</p>

## A day with islo.

### 08:20, it's about to rain

When rain is less than an hour away, the notch tells you before you leave.

<p align="center"><img src="docs/assets/readme/rain-en.webp" width="880" alt="The notch says rain in 20 minutes, 80 percent chance, with a bar chart of the next two hours"></p>

### 09:41, everything in one place

Open the notch and your music, today's events and the weather are there. It works with Music, Spotify and YouTube Music in your browser, and shows synced lyrics too.

<p align="center"><img src="docs/assets/readme/music-en.webp" width="880" alt="The open notch: a song with its current lyric line and playback controls on the left; the date, weather and two events on the right"></p>

### 09:55, five minutes to your meeting

The reminder comes down by itself. Press Join and you're in the Zoom, Meet or Teams call.

<p align="center"><img src="docs/assets/readme/meeting-en.webp" width="880" alt="The notch shows Design review, in 5 minutes, with a green Join button"></p>

### 14:36, your agent has a question

Claude Code and Codex ask for permission right in the notch. When they finish, you see what they did, how long it took and how many files changed.

<p align="center"><img src="docs/assets/readme/agents-en.webp" width="880" alt="Claude asks to run a command with Allow and Deny buttons, works for a while, then reports: The cart now accepts discount codes. All 42 tests pass."></p>

### 16:10, files within reach

Drop files on the notch and take them out where you need them, or send them with AirDrop. The text and links you copy wait in the next tab.

<p align="center"><img src="docs/assets/readme/shelf-en.webp" width="880" alt="The File Shelf tab holding two pictures, a PDF and a ZIP file"></p>

### 19:05, your phone is in the other room

Answer or decline iPhone and WhatsApp calls from the notch. During the call you can mute or hang up there.

<p align="center"><img src="docs/assets/readme/call-en.webp" width="880" alt="Incoming call from Elif Kaya on the iPhone, with Decline and Accept buttons"></p>

### 23:30, nothing going on

Then it's just a notch.

<p align="center"><img src="docs/assets/readme/night-en.webp" width="880" alt="A night sky and an ordinary, empty notch"></p>

## Useful while closed

You don't have to open it to see how things are going.

<p align="center">
  <img src="docs/assets/readme/closed-music-en.webp" width="49%" alt="The closed notch with album art and a moving equalizer">
  <img src="docs/assets/readme/closed-timer-en.webp" width="49%" alt="The closed notch with a timer showing 18:23">
</p>
<p align="center">
  <img src="docs/assets/readme/closed-download-en.webp" width="49%" alt="The closed notch with a download at 62 percent">
  <img src="docs/assets/readme/closed-working-en.webp" width="49%" alt="The closed notch showing how long an AI agent has been working">
</p>

It also shows the volume, charging, your headphones' battery, and which app is using the camera or microphone.

## Install

1. [Download islo.dmg](https://github.com/OzdmrYsn/islo/releases/latest/download/islo.dmg), open it and drag **islo.** onto **Applications**.
2. Open islo. macOS will say it couldn't verify the app. Click **Done**.
3. Go to **System Settings › Privacy & Security**, scroll to the bottom and click **Open Anyway**.

You do this once. macOS asks because islo. isn't notarized by Apple yet. After that, islo. updates itself.

<details>
<summary><b>Everything it does</b></summary>

<br>

**Music**
- Music, Spotify and YouTube Music in your browser: artwork, playback controls, shuffle, repeat and progress
- Synced lyrics from LRCLIB
- Volume and a choice of audio output
- A short preview when the song changes

**Your day**
- Upcoming calendar events, an alert 5 minutes before meetings, and Join for Zoom, Meet and Teams
- Weather for the week, each day opening into its hours, and a rain alert (Open-Meteo, no location permission)
- Timer and Pomodoro, which can run your shortcuts when a focus session starts or ends

**AI agents**
- Running Claude Code and Codex sessions
- Permission requests you can allow or deny from the notch
- A summary when an agent finishes: result, time and changed files

**Calls and notifications**
- iPhone and WhatsApp calls: answer, decline, mute, hang up
- Notifications in the notch, with rules for each app and VIP people in gold

**Tools**
- File Shelf with AirDrop
- Clipboard history
- Screenshot preview: drag, copy, add to the shelf, show or delete
- Download progress for Safari, Chrome, Firefox and AirDrop
- Buttons for your macOS shortcuts
- Keep Awake, so your Mac doesn't go to sleep; press it twice and it stays awake with the lid closed too

**Your Mac**
- Volume and brightness in the notch instead of the macOS indicator
- Charging, low battery, and AirPods and headphone battery
- Which app is using the camera or microphone

**How it behaves**
- Opens on hover or click, or with a shortcut (⌥Space, and you can change it)
- Ten colors
- Turkish and English
- Works on every Space and can hide in full screen
- Lives in the menu bar with no Dock icon
- A Permissions page that shows what's missing and fixes it

</details>

## Contribute

islo. is open source, written in SwiftUI and AppKit. [CONTRIBUTING.md](CONTRIBUTING.md) explains how to run it from source and how the code is laid out. Found a bug or have an idea? [Open an issue](https://github.com/OzdmrYsn/islo/issues).

If islo. makes your notch useful, a star helps other Mac users find it.

<sub>The people, songs, files and meetings in the pictures are made up. | <a href="LICENSE">MIT License</a> | <a href="https://github.com/OzdmrYsn">Yasin Özdemir</a></sub>
