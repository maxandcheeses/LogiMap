# LogiMap

A small menu bar app that remaps the buttons of a Logitech MX Master 3 (USB receiver or Bluetooth): thumb, back,
forward, middle and wheel mode. Each button can have a click action and four hold + move actions:
desktop switching, Mission Control, media keys, shortcuts or apps. No dependencies.

Only the thumb button is customized at first; the others keep their normal behaviour until you turn
on "Customize this button".

## Tested with

- MX Master 3 on a Logitech Unifying USB receiver
- macOS 27.3 on a Mac with Apple silicon

LogiMap is written to support these too, but they haven't been tried on real hardware:

- Bluetooth, Logi Bolt receivers and other MX mice
- macOS 14 to 26, and Intel Macs
- multiple displays and full-screen desktops
- the "Keyboard shortcuts" desktop method

Desktop switching without permissions relies on private parts of macOS, so a macOS update could break it. If that
happens, choose the "Keyboard shortcuts" method in Settings › General.

## Install

    ./scripts/install.sh

This checks for an Apple Development certificate, walks you through getting one if needed, then builds,
signs, installs and opens LogiMap. Use `--check` to only check, or `--ad-hoc` to go without a certificate.

With a USB receiver and the default actions, no permissions are needed. LogiMap asks only when required:

- **Input Monitoring**: read the mouse buttons (Bluetooth only; not needed with a USB receiver)
- **Accessibility**: only for the "Keyboard shortcuts" desktop method and actions that press keys or click for you (keyboard shortcuts, back/forward,
  middle click, play/pause and track keys)

Without a certificate the build is signed ad hoc, and macOS forgets these permissions after each
rebuild. A free Apple account fixes that: in Xcode › Settings, add your Apple account, open Manage
Certificates for your Personal Team, and add an Apple Development certificate. `install.sh` guides you through it. If a permission looks granted but doesn't work, remove LogiMap from the
list and add it again.

## Mouse settings

The Mouse tab shows battery, sensitivity (DPI), scroll wheel mode (automatic, ratchet or free spin)
and thumb wheel direction from the mouse, plus the macOS tracking speed,
scrolling speed, double-click speed and natural scrolling. The macOS ones are the same settings System Settings uses and
apply to every mouse. What you choose for the mouse is stored in LogiMap and re-applied when the mouse reconnects.

## Running in the background

**Show menu bar icon** can be Always, With any connected mouse, With specific mice, or
Never, to run with no visible icon. Open LogiMap again while it is running
to get back to settings, where there is also a Quit button. Turn on **Open at login** to start it
automatically.

Under General › Menu bar icon › Customize…, the icon color can follow the mouse's battery: always, or only once it is low. By default it turns
yellow below 40% and red below 15%, and blue while charging, when it also shows a bolt (grey to suit a light or dark menu bar, or a color you pick). The percentages
(a dropdown of the mouse's own levels if it only reports a few, as the MX Master 3 does)
and colors are adjustable, and the plugged-in colors (charging and fully charged) can be turned off. Each color has its own **Pulse** switch;
the icon stays steady when Reduce Motion is on.

## How it works

The thumb button isn't a normal mouse button, so the app asks the mouse over Logitech's HID++ 2.0
protocol to send customized buttons, and movement while one is held, to the app. The setting lives in the
mouse's volatile memory: it is re-applied on reconnect and undone when the app quits.

macOS changes desktop when an app activates a window on another one, so LogiMap puts an invisible
window on the target desktop, activates it, then passes focus to the frontmost app there. This and
Mission Control use undocumented macOS calls (see `Desktops.swift`), which an update could change;
a test checks they still exist. "When switching to an application, switch to a Space with open
windows" must stay on in System Settings › Desktop & Dock.

General › Switch desktops using can be set to "Keyboard shortcuts" instead. That presses the shortcuts
from System Settings › Keyboard (including custom ones) and needs Accessibility.

## Limits

- Don't run it alongside Logi Options+, which controls the same buttons.
- Left and right click can't be remapped.
- Customizing the wheel mode button replaces its ratchet / free-spin switch.

## Icon

`scripts/make-icon.swift` draws it. After editing:

    swift scripts/make-icon.swift /tmp/AppIcon.iconset
    iconutil -c icns /tmp/AppIcon.iconset -o Resources/AppIcon.icns

## Tests

    swift test

## License

[MIT](LICENSE). LogiMap is an independent app; it is not made or endorsed by Logitech.
