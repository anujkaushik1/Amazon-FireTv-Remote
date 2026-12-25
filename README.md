# Amazon-FireTv-Remote

Fire Remote is an iPhone remote control for Amazon Fire TV and Fire TV Stick.
It has no ads, no accounts, no tracking and no third-party code.
It talks directly to the Fire TV on your Wi‑Fi network.

This project is not affiliated with Amazon. "Fire TV" is a trademark of Amazon.

## Features

- D-pad with OK, Back, Home and Menu.
- Touchpad mode: swipe to move, tap to select. A fast flick moves several steps.
- Play/pause, rewind and fast forward.
- Volume up, volume down and mute on the screen.
- The iPhone side volume buttons control the TV volume while the app is open.
- Hold a key to repeat it (D-pad and volume).
- Hold Home to open the quick settings menu on the TV.
- Push-to-talk voice search: hold the orange microphone key and speak.
- Keyboard: text that you type on the iPhone appears on the TV.
- When you select a text field on the TV, the iPhone keyboard opens by itself.
  It shows the text that is already in the field.
- Apps: a grid of the apps on the TV. Tap an app to open it.
- TV settings, live TV guide, sleep and wake.
- Cast photos and videos from the iPhone to the TV, with play, pause, seek and skip.
  Videos play from the original file with no conversion, so they start at once.
- Automatic discovery of Fire TV devices, or connection by IP address.
- If the TV gets a new IP address, the app finds it again.

## Why it is fast

- A key press is sent when your finger touches the key, not when you lift it.
- The app keeps one encrypted connection open to the TV. A key press does not wait
  for a new connection.
- Each request is prepared once and kept in memory. A key press only writes bytes.
- Requests are pipelined, so several key presses can travel at the same time.
- A repeated key is sent only when the previous one is complete. The TV does not
  get a queue of old presses, so focus stops when you lift your finger.
- Key presses older than 1.5 seconds are dropped, not replayed late.
- If the TV closes the connection, the app opens a new one at once.
- Slow requests (the app list and keyboard checks) use a second connection.
  A key press never waits behind them.
- Audio and network work never run on the main thread.
- Casting serves the file directly from the iPhone. The TV can seek to any point at once.

## Requirements

- An iPhone with iOS 17 or later.
- A Mac with Xcode 16 or later.
- The iPhone and the Fire TV on the same Wi‑Fi network.

## Install the app on your iPhone

1. Open `FireRemote.xcodeproj` in Xcode.
2. Select the `FireRemote` target, then the **Signing & Capabilities** tab.
3. In **Team**, select your Apple ID. A free Apple ID is sufficient.
4. If Xcode shows a bundle identifier error, change the bundle identifier to a unique name.
5. Connect your iPhone to the Mac with a cable, and unlock the iPhone.
6. Select your iPhone as the run destination.
7. Select **Product → Run**.
8. On the iPhone, open **Settings → Privacy & Security → Developer Mode** and turn it on, if iOS asks.
9. On the iPhone, open **Settings → General → VPN & Device Management** and trust your developer certificate.

NOTE: With a free Apple ID, the app stops after 7 days. Run it again from Xcode to renew it.

## Connect to your Fire TV

1. Turn on the Fire TV.
2. Open Fire Remote. Allow access to the local network when iOS asks.
3. Select your Fire TV in the list, or type its IP address.
4. Read the 4-digit PIN on the TV screen.
5. Type the PIN in the app.

The app keeps the pairing in the iPhone Keychain. You do this only once for each TV.

## Command-line tool

The `firetv` command does the same operations from a Mac. Use it to test the TV.

1. Build it:

   ```sh
   cd FireTVKit && swift build -c release
   ```

2. Find the TV:

   ```sh
   .build/release/firetv discover
   ```

3. Show a PIN on the TV, then send the PIN:

   ```sh
   .build/release/firetv pin 192.168.1.20
   .build/release/firetv verify 192.168.1.20 1234
   ```

4. Keep the token that `verify` prints, and send a key:

   ```sh
   export FIRETV_TOKEN=<token>
   .build/release/firetv key 192.168.1.20 volume_up
   ```

5. Measure the response time:

   ```sh
   .build/release/firetv bench 192.168.1.20
   ```

6. Cast a video that a web server on your network serves (the port comes from `firetv discover`):

   ```sh
   .build/release/firetv cast 192.168.1.20 <cast-port> http://192.168.1.50:8000/video.mp4 video/mp4 Video
   ```

Run `firetv` with no arguments to see all commands.

## Tests

- Unit tests: `cd FireTVKit && swift test`.
- Fake Fire TV for tests without a TV: `python3 scripts/fake_firetv.py --cold`.
  It listens on `127.0.0.1` and uses the PIN `1234`.

## Project layout

- `FireTVKit/`: the protocol library (Swift package), the `firetv` tool and tests.
- `FireRemote/`: the iPhone app (SwiftUI and UIKit).
- `Config/Info.plist`: the local network and microphone permission texts.
- `scripts/fake_firetv.py`: the fake Fire TV.

## Status

- The protocol comes from a study of how existing Fire TV remote apps work.
- All functions pass tests against the fake Fire TV.
- The functions are not yet tested on a real Fire TV. Some request formats can change after that test.
- Casting passes all tests against a fake receiver. It is not yet tested on a real Fire TV.
  The cast protocol is in `docs/cast-protocol.md`.
- Keep the app open while a video plays. iOS stops the file transfer soon after the app goes to the background.
