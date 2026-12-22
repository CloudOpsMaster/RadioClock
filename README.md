# RadioClock

A native SwiftUI bedside and wall clock for iPhone on iOS 15 or later. The clock runs offline. Open the app to return to the clock, tap the display to reveal controls, and rotate the device for landscape. Tap with two fingers to return to the full-screen clock from the app’s main pages. Double-tap the clock to hide its controls. Settings offers four clock faces, eight colors, and brightness. While the clock is foregrounded, it keeps the screen awake and hides the controls after eight seconds.

The app uses the supplied icon assets, theme tokens, and alarm sound. The native layouts follow the eight original screen mockups plus Wall-clock and Remote-pairing. The browser interface follows Remote-control.

## Build and run

1. Open `RadioClock.xcodeproj` in full Xcode. Select the shared **RadioClock** scheme and an iOS Simulator. Xcode 14 or later can read the generated project. Xcode 16 or newer provides Swift Testing for the logic suite.
2. To regenerate the project and asset catalog after adding Swift sources or changing the supplied art, run `python3 Scripts/generate_project.py` from the checkout. The generator uses only the Python standard library. The app has no Python runtime.
3. For a simulator build without changing signing settings, run:

   ```sh
   xcodebuild -project RadioClock.xcodeproj -scheme RadioClock \
     -destination 'generic/platform=iOS Simulator' \
     CODE_SIGNING_ALLOWED=NO build
   ```

4. For a device run, connect and trust an iPhone supported by your installed Xcode. In **Xcode → Settings → Accounts**, add an Apple Account if needed. In the RadioClock target’s **Signing & Capabilities**, select your development team, enable automatic signing, and choose a unique bundle identifier if required. On iOS 16 or later, turn on **Settings → Privacy & Security → Developer Mode** and confirm it after restarting. Select the iPhone in Xcode, then choose **Run** to install locally. Test the original 320×568-point iPhone SE on iOS 15 separately, using an Xcode version that supports debugging that OS.

Run the portable logic tests with `swift test` on a macOS Swift 6 toolchain. If SwiftPM's manifest runner cannot start under a managed sandbox, `sh Scripts/run_core_tests.sh` compiles the same tests directly on macOS using the installed Swift Testing framework. The tests cover recurrence, DST, snooze, persistence, directory parsing, fallback and retry policy, pairing, CSRF, revocation, request framing, and settings conflicts. Run `sh Scripts/smoke_test_remote.sh` for the macOS Network.framework smoke test. It uses a temporary build restricted to loopback to check HTTP authorization, request validation, revision conflicts, and listener stop/restart.

## Radio and alarms

The station picker includes the original 12 stations plus MAGIC 106.7, KISS 108, WBZ NewsRadio 1030, WBUR 90.9, and GBH 89.7 from Boston. MAGIC 106.7 may be region-restricted or temporarily unavailable. The snapshot's per-station source is recorded in `App/SeedStations.json`. Search uses the US Radio Browser catalog, sorts by votes, filters to HTTPS endpoints and caches directory responses. Use **Add HTTPS stream** to enter a direct audio URL supplied by a station. A feed can be offline, geo-restricted, or unsupported by the player. The app retries interruptions in the stream with delays of 1, 2, 4, and 8 seconds. System audio interruptions and unplugged routes have their own handling. [Radio Browser API](https://api.radio-browser.info/)

An alarm with no selected weekdays repeats daily. Alarms follow local calendar time, using the first valid time after a spring-forward gap and the first occurrence in a fall-back overlap. Snooze uses elapsed minutes. The alarm editor uses a native clock wheel in the configured 12- or 24-hour format. Morning alarms from 04:00 through 11:59 start with a complete greeting from AFN Bavaria’s The Morning Scramble before the live station. The morning-alarm test uses the greeting at any time of day. In the active app, the greeting and radio share one app volume and gradual fade; a failed or stalled station switches to WBUR, then to the bundled spoken alarm if radio is unavailable. A twelve-second stall triggers fallback. Test the app player volume and the device’s output volume before relying on the alarm.

Radio needs the app open and active to start at alarm time. While locked, suspended, or force-quit, iOS can present the independently scheduled notification with the bundled spoken alarm at gradually increasing levels when notifications and sounds are permitted. Silent mode, Focus, and notification settings can affect delivery or sound. RadioClock schedules the next 60 notification occurrences and replenishes them while active. After prolonged inactivity or a time-zone change while the app was closed, reopen it to refresh that schedule. [Apple notification sound requirements](https://developer.apple.com/documentation/usernotifications/unnotificationsound)

Choose a weather city in RadioClock Settings. Weather shows temperature in Celsius, wind in km/h, and current conditions. The clock remains available offline. At the top of Settings, Christmas tree and Snow have independent on/off switches. Use the Auto button beside either switch to follow the winter season. The winter season is December through February, or June through August for a city in the Southern Hemisphere. [Open-Meteo data and terms](https://open-meteo.com/en/terms)

Protected clock uses iOS Local Authentication (Touch ID, Face ID, or the iPhone passcode) to reveal the app controls. It locks the controls again when they hide or the app goes to the background. The normal iPhone Lock Screen remains system-controlled. Guided Access can protect the exit with a Guided Access passcode or Touch ID. While Guided Access is active, RadioClock hides its navigation controls and keeps alarm controls available when ringing. Keep the phone connected to a charger for overnight operation. To pin the clock on screen, enable **Settings → Accessibility → Guided Access**, open RadioClock, and triple-click the Home button. Reopen RadioClock manually after reboot.

## Private Wi-Fi remote

1. Open **Settings → Wi-Fi remote** in RadioClock, enable it, and grant Local Network permission if prompted.
2. Join the same private Wi-Fi with the controlling device. Use the shown HTTP address or scan the QR code. Generate and enter the one-time code within five minutes. If pairing is rate-limited, wait one minute and try again.
3. Save edits from the browser. The remote can also snooze or stop an active alarm. If settings changed on the iPhone or in another browser tab, reload and apply your changes against the new values. Play uses the saved station. Volume adjusts the app player only.

Remote HTTP is unencrypted. Use only trusted private Wi-Fi and never port forward. The listener is restricted to the active iPhone app’s private Wi-Fi IPv4 address and local subnet. The clock continues working offline. If the browser loses access, check Local Network permission, Wi-Fi client isolation, and the current address. Leaving the active app, changing its network address, or revoking sessions requires pairing again. A future encrypted remote-access design could use an authenticated VPN and a dedicated gateway with TLS. Internet access to the embedded HTTP server is outside this design. [Apple local network privacy](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)

## Acceptance checks on iOS

| Check | Procedure and expected result |
| --- | --- |
| Small-screen layout | On the 320×568-point iPhone SE, open every screen in portrait and landscape. Verify time and controls fit, forms scroll, VoiceOver labels are meaningful, and clock controls hide and return on tap. |
| Stationary use | Plug in overnight. Confirm idle sleep is disabled only in clock mode, dimming and pixel shift remain active, navigation returns to the clock, and relaunch opens it. |
| Radio alarm and snooze | Set a near-term alarm with a known playable station. Confirm fade, snooze, stop, and the next occurrence. Repeat with an unavailable HTTPS stream and with radio offline. Verify the bundled sound. |
| Locked, suspended, and force-quit | Schedule a new near-term alarm for each case. First lock, then separately return to the Home Screen, then force-quit. Record notification behavior and sound with notifications allowed. |
| Notification denial and Focus | Repeat with permission denied, sounds disabled, silent switch on, and Focus enabled. Verify the onboarding explanation and the independent active-app alarm. |
| Network and routes | While playing, toggle Wi-Fi, test an unavailable feed, interrupt with a call, unplug headphones, and reconnect. Check the retry limit, the playback status, and sleep timer expiration. |
| Private network and reconnect | Pair a second device. Deny and re-enable Local Network access, try an isolated guest Wi-Fi, foreground and background the clock, change its IP, then pair again. Verify the clock continues offline throughout. |
| Remote authorization and changes | Confirm a second unpaired browser cannot read or mutate state. Pair, verify a consumed or expired code fails, revoke, and verify re-pairing. Save changes in two paired browsers against the same revision and confirm the stale update is rejected. Confirm malformed settings fail and valid edits persist and appear on both screens. |
