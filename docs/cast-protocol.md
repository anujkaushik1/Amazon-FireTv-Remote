# Cast protocol (Fire TV built-in media player)

This file records how the original app sends a photo or video to the Fire TV.
It comes from a static study of the original app (WhisperPlay 2.5.0, Fling SDK 1.3.4,
statically linked). It is not yet tested against a real Fire TV.

Labels: [B] from the binary, [W] from Amazon public documents, [I] inference.

## 1. Find the player

1. Browse Bonjour `_amzn-wplay._tcp`. [B]
2. Use the IPv4 address and the SRV port. The SRV port is the plain (unsecure) port.
   The TXT key `sp` is the TLS port. [B]
3. The media player service ID is `amzn.thin.pl`. Its name is `AmazonSimpleMediaPlayer`. [B, W]

## 2. Open the channel

1. Open a plain TCP connection to `<tv-ip>:<srv-port>`. [I: TLS on `sp` is the fallback]
2. Send a text header. Use CRLF line ends. The keys go out in sorted order: [B]

   ```text
   POST /whisperlink HTTP/1.0
   x-amzn-account-hint:
   x-amzn-amzn-dev-type: AMAZONFLINGDEV
   x-amzn-channel: inet
   x-amzn-connection-id: ios_<random 0..8191>
   x-amzn-connection-version: 0
   x-amzn-dev-name: <phone name>
   x-amzn-dev-type: <integer, value not known>
   x-amzn-dev-uuid: <phone uuid>
   x-amzn-dev-version: 1
   x-amzn-svc-hash:
   x-amzn-svc-name: AmazonSimpleMediaPlayer
   x-amzn-svc-uuid: amzn.thin.pl
   x-amzn-svc-version: <value not known>

   ```

3. Read the reply up to the empty line. Any status 200–299 is accepted. [B]
4. After that, the same socket carries raw Thrift: `TBinaryProtocol`, strict write
   (`80 01 00 01`), no framing, sequence ID 0. [B]

## 3. Service `SimplePlayer`

Each method can throw `SimplePlayerException { 1:i32 error, 2:string message }`. No method is oneway. [B]

```thrift
enum SimplePlayerMediaState { NO_MEDIA=0, PREPARING_MEDIA=1, READY_TO_PLAY=2, PLAYING=3, PAUSED=4, SEEKING=5, DONE=6, ERROR=7 }
enum SimplePlayerMediaCondition { GOOD=0, WARN_BANDWIDTH=1, WARN_CONTENT=2, ERROR_CONTENT=3, ERROR_CHANNEL=4, ERROR_UNKNOWN=5 }
enum SimplePlayerSeekMode { ABSOLUTE=0, RELATIVE=1 }
struct SimplePlayerStatus { 1:i32 state, 2:i32 condition, 3:bool mute, 4:double volume }

service SimplePlayer {
  double getVolume(); void setVolume(1:double volume); bool isMute(); void setMute(1:bool mute);
  i64 getPosition(); i64 getDuration(); SimplePlayerStatus getStatus();
  bool isMimeTypeSupported(1:string mimeType); void pause(); void play(); void stop();
  void seek(1:i32 seekMode, 2:i64 positionMilliseconds);
  void setMediaSource(1:string source, 2:string metadataJson, 3:bool autoPlay, 4:bool playInBg, 5:string info);
  void setPlayerStyle(1:string styleJson); void setPositionUpdateInterval(1:i64 freqMs);
  void sendCommand(1:string command);
}
```

Status callbacks need a server on the phone. Poll `getStatus` and `getPosition` instead.

## 4. Cast one file

1. Serve the file over HTTP from the phone. The original app uses port 1010 and
   `http://<phone-ip>:1010/download?path=images/img<unixtime>.jpeg`. [B]
2. Call `setMediaSource` with: [B]
   - `source`: the HTTP URL.
   - `metadataJson`: `{"type":"video/mp4","title":"…","description":"…"}`. Optional keys: `poster`, `noreplay`, `tracks`. [W]
   - `autoPlay`: true. `playInBg`: false.
   - `info`: `{"Manufacturer":"Apple","DeviceModel":…,"PackageName":…,"OSVersion":…,"FlingSDKVersion":"iOS-1.3.4","Uuid":…}`.
3. The bytes of a call start like this:

   ```text
   80 01 00 01  00 00 00 0e "setMediaSource"  00 00 00 00
   0b 00 01  <len32> <url>
   0b 00 02  <len32> <metadata json>
   02 00 03 01        (autoPlay = true)
   02 00 04 00        (playInBg = false)
   0b 00 05  <len32> <info json>
   00                 (end of arguments)
   ```

4. A good reply is `80 01 00 02 | 00 00 00 0e "setMediaSource" | 00 00 00 00 | 00`.
   A field `0c 00 01` in the reply is a `SimplePlayerException`.

## 5. Not known yet

- The TV-side check of the headers. The values marked "not known" need a live test.
- Whether plain TCP is enough, or the TV needs TLS on the `sp` port.
- Whether the TV needs a call to the device manager service `amzn.dmgr` first.
