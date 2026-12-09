OpenScribe v0.8.2 keeps your permissions across updates.

### Permissions that stay put

- **One last time, then never again.** Versions 0.8.0 and 0.8.1 had a signature tied to each individual build, so macOS treated every update as a new app and asked for Accessibility, Microphone and Screen Recording again. Sometimes the switches in System Settings looked on but didn't work. From this release on, OpenScribe is signed with the same identity every time, so permissions you grant now carry over to every later update.
- **Easier to fix if permissions go missing.** If permissions still look on but dictation won't paste or shortcuts don't fire, quit OpenScribe and run `open -a OpenScribe --args --request-permissions` in Terminal. OpenScribe adds itself back to the Accessibility and Screen Recording lists and asks for the microphone, so all that's left is to flip the switches.

### Install

OpenScribe 0.6.0 and later update themselves: choose **Install and relaunch** when it's offered, or quit the app to install on the way out. On older versions, download the DMG or ZIP below and replace the app in Applications. Settings, keys, notes and meetings stay where they are.

**After this update, macOS asks for permissions one more time.** Turn OpenScribe back on in System Settings → Privacy & Security → **Accessibility** and **Screen & System Audio Recording**, and allow the microphone when asked. If OpenScribe is listed but the switch doesn't help, remove it with **−** and add it again. Later updates won't ask again.

Opening a freshly downloaded copy: if macOS says it can't verify the app, go to System Settings → Privacy & Security and click **Open Anyway**.

Requires an Apple silicon Mac running macOS 14 or later. The app is not notarized.
