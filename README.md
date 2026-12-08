# Flipper Now Playing for iOS

An iPhone companion for the **Now Playing** Flipper Zero app
([lab.flipper.net/apps/now_playing](https://lab.flipper.net/apps/now_playing)).
The Flipper app is unchanged: install it from the catalog as usual. This app takes
the place of the Mac companion.

```
 iPhone (this app)                                   Flipper Zero ("NP")
 ─────────────────                                   ───────────────────
 Music app ──► MusicSource ──► PlaybackStore         GATT server, service 8f9a1000-…
                                   │                    RX 8f9a1001  (write, encrypted)
                     BluetoothLink (BLE central) ──────► frames in 20-byte writes
                                   ◄──────────────────  TX 8f9a1002  (indicate)
 MPVolumeView ◄── volume ◄─┐       │
 Music player ◄── play/skip┴── COMMAND frames from Flipper buttons
```

## How the original works (what I reverse engineered)

* **Transport:** the Flipper exposes a custom BLE service and advertises as `NP`.
  Its pairing is separate from the Flipper's normal Bluetooth (MAC + 2) and needs
  a confirmation code on both devices.
* **Framing (FNP/1):** `"FNP1"`, then version 1, type, u16 length, u32 session,
  u32 id, payload, and a CRC-32 (zlib) over bytes 4…end of payload. All values are
  little-endian. Frames go out in 20-byte chunks.
* **Session:** phone sends HELLO (versions 1–3). Flipper replies HELLO_ACK with the
  version it picked: v2 adds artwork, v3 adds Cyrillic text. Then the phone sends a
  SNAPSHOT (state + title/artist/album/app), the Flipper acks with
  SNAPSHOT_APPLIED, and the phone sends ARTWORK.
* **Ongoing:** STATE frames (36 bytes: epoch, revision, seq, play state, flags,
  speed, position ms, duration ms, capability bits). The Flipper extrapolates
  position on its own. PING every 15 s. The Flipper drops the session after 35 s of
  silence.
* **Buttons:** the Flipper sends COMMAND frames (1 play/pause, 2 prev, 3 next,
  4/5 volume, with hold-to-repeat). The phone answers with COMMAND_RESULT.
* **Artwork:** 45×45 1-bit, 6 bytes per row, LSB first, 1 = black. Each image is
  blurred and then thresholded between its 12th and 88th brightness percentiles.

## What's different on iOS

| | Mac companion | iOS app |
|---|---|---|
| Source | Any app via private MediaRemote | **Music app only** (Apple Music + library) |
| Play/pause, skip | Any app | Music app |
| Volume | CoreAudio | Hidden `MPVolumeView` slider (works, but not an official API) |
| Background | Always running | `bluetooth-central` + a silent mixable audio loop |

iOS doesn't let third-party apps read or control other apps' Now Playing sessions,
so Spotify, YouTube and podcasts can't be shown here. Two ways to get them:

1. **Spotify:** add the Spotify iOS SDK (App Remote) as a second source. It
   provides metadata, artwork and controls, but needs a Spotify developer client ID.
2. **Everything, with no phone app:** iOS already publishes the **Apple Media
   Service** (AMS, `89D3502B-…`) over BLE for any accessory. It covers every app,
   including volume. The Flipper would need to act as an AMS GATT client, but
   firmware 1.4.3 doesn't give FAPs GATT client APIs. That needs custom firmware.

## Build

```sh
cd FlipperNowPlayingiOS
xcodegen            # makes FlipperNowPlaying.xcodeproj
open FlipperNowPlaying.xcodeproj
```

Select your team under Signing & Capabilities, then run on your iPhone. Bluetooth
doesn't work in the Simulator. A free Apple ID works, but the app expires after
7 days.

Tests: `xcodebuild test -scheme FlipperNowPlaying -destination 'platform=iOS Simulator,name=iPhone 17'`.
The tests compile the Flipper's own `np_protocol.c`, so every frame the app builds
is checked by the decoder that runs on the device.

## Use

1. On the Flipper: **Apps › Bluetooth › Now Playing**.
2. Open this app and allow Bluetooth and Apple Music access.
3. Accept the pairing code on both devices.
4. Play something in Music.

After that, the app reconnects whenever the Flipper app is opened.

## License

GPL-3.0. This is a derivative of
[Vchekryzhov/mac-media-remote](https://github.com/Vchekryzhov/mac-media-remote).
The protocol logic is ported from its Mac companion, and `Tests/FlipperC` holds
its unmodified `np_protocol.c/.h`.
