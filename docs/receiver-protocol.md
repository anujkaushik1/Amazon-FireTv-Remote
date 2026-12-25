# Fire Remote Receiver protocol

The Fire TV built-in cast player (`amzn.thin.pl`) plays only audio on current Fire OS.
For video and photos it returns `SimplePlayerException` "Requires ACCESS_HDMI_SERVICE_ADVANCED
permission" and goes to state ERROR. Amazon ended support for the Fling SDK.
For this reason the project has its own small receiver app for the TV.

## 1. The receiver app

- Name: "Fire Remote Receiver". Package: `com.anujkaushik1.fireremote.receiver`.
- Plain Android Java with no third-party library. The SDK command-line tools build it (`receiver/build.sh`).
- `minSdkVersion` 25 (Fire OS 6), `targetSdkVersion` 30 (Fire OS 8 is Android 11).
- A foreground service holds the server socket. It starts at boot and when the app opens.
- On `load`, the service opens the full-screen player. On Android 10 and later, a background
  start needs `SYSTEM_ALERT_WINDOW`. The install script grants it with `appops`.
- The phone can also open the app through the remote API: `POST /v1/FireTV/app/<package>`.

## 2. Transport

- TCP port **47101** on the TV, on all IPv4 interfaces. `TCP_NODELAY` on both sides.
- The receiver also announces Bonjour (NSD) `_fireremote._tcp` with TXT `v=1`.
- Each message is one JSON object in UTF-8 on one line, ended by `\n`. The largest line is 64 KiB.
  A longer line closes the connection.
- More than one phone can connect. A status message goes to every connected phone.
- Each side ignores keys and `op`/`ev` values that it does not know.

## 3. Phone to TV

| Message | Effect |
|---|---|
| `{"op":"load","id":7,"url":"http://…","kind":"video","mime":"video/mp4","title":"…","pos":0,"autoplay":true}` | Stops the current item and shows this one. `kind` is `video`, `audio` or `image`. `pos` is a start position in ms. |
| `{"op":"play"}` / `{"op":"pause"}` / `{"op":"toggle"}` | Play, pause, or change between them. |
| `{"op":"seek","ms":120000}` | Go to an absolute position in ms. |
| `{"op":"seek","by":-10000}` | Move by a signed number of ms. The result stays in `0…dur`. |
| `{"op":"stop"}` | Stop, close the player and go back to the previous screen. |
| `{"op":"status"}` | Ask for one status message now. |

## 4. TV to phone

- At connect: `{"ev":"hello","v":1,"app":"<versionName>","model":"<Build.MODEL>"}`
- Status: `{"ev":"status","id":7,"state":"playing","pos":12345,"dur":600000}`
  - `id` is the `id` of the last `load`, or 0.
  - `state`: `idle`, `loading`, `playing`, `paused`, `ended`, `showing` (a photo is on screen), `error`.
  - `pos` and `dur` are in ms. `dur` is 0 when not known (photos, live streams).
  - With `state` `error`, the key `err` holds a short reason.
- The receiver sends a status message:
  - at each change of state,
  - after each command (also when nothing changed),
  - every 1000 ms while `playing`.

## 5. TV remote keys in the player

- Select, play/pause: change between play and pause.
- Left and right, rewind and fast forward: move by 10 s.
- Back: the same as `stop`.

## 6. Performance rules

- Video and audio: `MediaPlayer` on a `SurfaceView` (hardware decode), `prepareAsync`.
- Photos: decode on a background thread with `inSampleSize` to the display size or smaller.
- A small fixed overlay (title and progress) shows for 3 s after a change, then hides.
- The screen stays on during playback.
