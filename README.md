# ScrcpyPad

Mirror and control an Android phone from an iPad or a Mac, over Wi-Fi. Uses [scrcpy](https://github.com/Genymobile/scrcpy).

## Install

You need Xcode, and iPadOS 18 or macOS 15 or later.

1. Create `Config/Local.xcconfig`:

   ```
   DEVELOPMENT_TEAM = YOURTEAMID
   PRODUCT_BUNDLE_IDENTIFIER = com.example.ScrcpyPad
   ```

2. Open `ScrcpyPad.xcodeproj` and run it on the iPad, or on **My Mac (Mac Catalyst)**.

With a free Apple account, the app stops after 7 days. Run it again from Xcode.

## Connect

You need Android 11 or later.

1. On the phone, turn on **Wireless debugging** in Developer options.
2. Tap **Pair device with pairing code**. Enter the code in the app.
3. Select the phone and tap **Connect**.

## Phone settings

The app sets "Simulate secondary displays" during a session, then clears it. If a display stays, run:

```
adb shell settings delete global overlay_display_devices
```

Other options that change phone settings are off by default.

## Test

You need Go. Run `Tools/test.sh`.

## Licences

Contains the scrcpy 5.2 server (Apache 2.0), and code from BoringSSL and Fiat. The licences are next to the files.
