# Boox Remote Page

Reading a physical book and want the ebook open at the same spot? Tell a chat assistant
(like Grok) your page number, and KOReader on your e-reader jumps there.

```
"I'm on page 142 of Dungeon Crawler Carl"
        │
   Grok opens a link ──▶ your relay (free Cloudflare Worker) ◀── KOReader plugin checks every 10s
                                                                   └─ opens the book, jumps to print page 142
```

Built and tested on a BOOX Go Color 7 Gen II (Android 13). It should work on any
Android e-reader that runs KOReader. Nothing runs on your computer after setup,
and everything uses free tiers.

## What it does

- **Jumps to a print page.** Print page numbers don't match ebook pages, so the plugin
  maps them automatically: it finds where the story starts and ends from the table of
  contents and looks up the print edition's page count on Open Library (or estimates it
  from the text length). EPUBs that include the publisher's print page list are exact.
- **Finds exact text.** Add the first few words on the page and it searches the book for
  them, jumps there, and remembers that spot so later page numbers in that book are
  more accurate.
- **Opens any book.** Put the title first and it opens the best match from your library,
  from inside another book or from KOReader's file browser.

Messages look like this:

| Message | Result |
| --- | --- |
| `142` | Jump to print page 142 in the open book |
| `142 The box contained another torch` | Find that text near page 142 and calibrate |
| `Dungeon Crawler Carl \| 142` | Open the book, then jump to page 142 |
| `Dungeon Crawler Carl \| 142 \| The box contained` | Open, find the text, calibrate |
| `A Clash of Kings` | Just open the book |

## Setup

You need a computer for setup only, with [Node.js](https://nodejs.org) and
[adb](https://developer.android.com/tools/releases/platform-tools)
(`brew install --cask android-platform-tools` on a Mac).

### 1. Deploy the relay (free)

The relay is a tiny [Cloudflare Worker](https://workers.cloudflare.com) that stores
messages until your e-reader picks them up. It speaks a subset of the
[ntfy](https://ntfy.sh) API.

```sh
cd relay
npm install
npx wrangler login     # free Cloudflare account, no card needed
npx wrangler deploy    # prints your relay URL, e.g. https://boox-relay.<you>.workers.dev
```

Then pick a secret topic name. Anyone who knows it can send your reader page numbers:

```sh
echo "page-$(openssl rand -hex 12)"
```

> **Why not just use ntfy.sh?** The plugin works with it (set `server = "https://ntfy.sh"`),
> but ntfy.sh rate-limits free use per IP address. Chat assistants send requests from
> shared servers, so their messages often hit someone else's quota and fail with HTTP 429.
> A free ntfy account doesn't help; only paid ntfy plans get their own quota.

### 2. Configure the plugin

```sh
cp remotepage.koplugin/config.example.lua remotepage.koplugin/config.lua
```

Edit `config.lua` and fill in `server` (your relay URL) and `topic`.

### 3. Install KOReader and the plugin

1. On the e-reader, turn on **USB debugging** (Settings → About → tap *Build number* or
   *Serial number* 7 times, then Developer options → USB debugging), connect it by USB,
   and accept the prompt.
2. Download the KOReader APK for your device from
   [KOReader releases](https://github.com/koreader/koreader/releases)
   (`koreader-android-arm64-*.apk` for most current devices).
3. Install it, open KOReader once, then install the plugin:

   ```sh
   ./install.sh koreader-android-arm64-vXXXX.XX.apk   # installs KOReader, then the plugin
   # open KOReader on the device and allow storage access, then:
   ./install.sh
   ```

   Without adb, copy the `remotepage.koplugin` folder into `koreader/plugins/` on the
   device's storage with any USB file transfer tool.
4. Restart KOReader. You'll find **Remote page** in the first (bookmark) menu tab, on page 2.

### 4. Tell your chat assistant

Add this to Grok's custom instructions (Settings → Customize), with your relay URL and topic:

> When I tell you where I am in a book, open this URL with your browse tool, URL-encoding the message:
> `https://<your-relay>/<your-topic>/publish?message=<book title> | <page number> | <first words on the page>`
> Leave out the title if I didn't name a book, and leave out the first words if I didn't give any.

Any assistant that can open URLs should work, and so does opening the link yourself
(for example from a phone shortcut). Only Grok has been tested.

### 5. E-reader settings

- **BOOX:** turn off **Auto freeze** for KOReader (Settings → Apps). Otherwise BOOX can
  disable KOReader right after install and when it's in the background.
- Keep **Wi-Fi** on while reading.
- When the device sleeps, Android pauses KOReader, so the plugin alone can't hear
  messages. Install the waker app (next step) to wake the device when one arrives.

### 6. Wake from sleep (optional)

`waker/` is a small Android app that keeps one idle connection to your relay. When a
message arrives it turns the screen on, clears the lock screen and opens KOReader, even if
KOReader was closed; the plugin then opens the book. The device sleeps normally in between.

Download `waker.apk` from the [latest release](https://github.com/leonnoel/boox-remote-page/releases/latest)
into the `waker/` folder, then run the installer again:

```sh
./install.sh        # installs the waker with your relay and topic, and grants its permissions
```

To build the APK yourself instead (no Gradle needed):

```sh
brew install openjdk@17 && brew install --cask android-commandlinetools
export JAVA_HOME="$(brew --prefix openjdk@17)" PATH="$(brew --prefix openjdk@17)/bin:$PATH"
export ANDROID_HOME="$(brew --prefix)/share/android-commandlinetools"
sdkmanager "platforms;android-33" "build-tools;34.0.0"
waker/build.sh      # builds waker/waker.apk
```

Without adb, install the APK by hand, open **Remote page waker**, and enter your relay address
and topic. It still needs one adb command to be allowed to open KOReader from the background:
`adb shell appops set org.booxremotepage.waker SYSTEM_ALERT_WINDOW allow`.

Then, on the device:

- **BOOX:** turn off **Auto freeze** for both *Remote page waker* and KOReader.
- Turn off KOReader's **Keep screen on** (gear tab → Screen → Screen timeout) and set a
  system screen timeout, or the device never goes back to sleep.
- Don't set a PIN or password: the waker can't get past one.
- Keep Wi-Fi on during sleep.

## Using it

- Send a page number. If the jump lands a little off, send the same page again with the
  first few words at the top of that page. After one or two of those, the book is calibrated.
- KOReader's **Back** key returns to where you were before a jump.
- **Remote page → Status** shows the topic, the last message, the print page count and
  where it came from, and the number of calibration points. **Reset calibration** starts over.
- **Calibrate: this is print page…** sets a calibration point by hand.

## Limitations

- Without the waker app, KOReader has to be open, in a book or the file browser. If it's
  closed or the device sleeps, messages wait for up to 10 minutes and are applied when
  KOReader is back.
- Messages take up to about 10 seconds to arrive, longer right after Wi-Fi reconnects.
- Number-only jumps are estimates. They can be off by several pages, especially near the
  start of a book, until you send a message with the first words.
- KOReader can't open AZW3 files. Convert them to EPUB (for example with Calibre).
- Book titles are matched against file names in `/sdcard/Books`, `Download`, `Documents`
  and KOReader's home folder.

## How it works

- `remotepage.koplugin/` is a KOReader plugin in Lua. Network requests run in a forked
  subprocess so a slow connection can't freeze the reader.
- `relay/` is a Cloudflare Worker with one Durable Object (SQLite) per topic. It keeps the
  last 100 messages for 12 hours. Endpoints: `GET|POST /<topic>/publish?message=…` (also
  `/send`, `/trigger`), `GET /<topic>/json?poll=1&since=<unix time|message id|all>`, and a
  WebSocket at `/<topic>/ws?since=<message id>` for the waker app.
- `waker/` is a dependency-free Java app: a foreground service with a WebSocket and a
  5-minute heartbeat alarm. BOOX firmware only allows wake-ups tagged as hardware keys, so
  the app's wake lock uses the `android.policy:WAKEKEY` tag.

## License

MIT
