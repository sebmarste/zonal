# ![Zonal icon](Zonal/Assets.xcassets/AppIcon.appiconset/appicon-32.png) Zonal

Zonal is a macOS window manager for keeping several windows organized on one
screen—especially an ultrawide. Divide your display into zones, stack related
windows within each zone, and switch directly to the window you need.

- **Use an ultrawide as several work areas.** Keep your main task in the center,
  references on one side, and supporting windows on the other. Each zone can hold
  multiple windows with tabs or a peek stack.
- **Switch between windows from the same app.** Use Command–Tab to select an
  individual browser, editor, or document window, or cycle through just the
  windows in your current zone.
- **Keep several windows in one area.** Put reference documents or browser windows
  in a tabbed zone beside your main work. Choose Overlap, Peek stack, Tab shelf,
  or Tab frame as a profile default and override it for individual zones.
- **Save layouts for different setups.** Keep an editor on one side and reference
  material on the other, or use overlapping zones. Save separate profiles for
  your laptop screen and external displays, with optional spacing between zones.
- **Keep window placement under control.** Fit windows to zones or retain custom
  sizes, move them between zones, and undo moves or size changes. Restore saved
  positions after your workspace gets rearranged; recovery does not reopen apps
  or documents.

Zonal is currently a **public beta**. It runs locally, without an account, analytics, or automatic crash uploads.

| Peek stacks | Tab frames |
| --- | --- |
| [![Peek stacks and the By Zone switcher](docs/images/peek.png)](docs/images/peek.png) | [![Bottom tabs with different frame widths](docs/images/frames.png)](docs/images/frames.png) |
| <ul><li>See stacked windows at a glance (Peek stack; 40 pt left, 20 pt right).</li><li>Switch between windows grouped by zone (By Zone switcher).</li></ul> | <ul><li>Select windows from tabs (Tab frame; bottom tabs).</li><li>Adjust the frame around each zone (4 pt left, 0 pt right; active-window outline off).</li></ul> |

| Overlap + tab shelf | Drag to assign |
| --- | --- |
| [![Dark mode with zone spacing, a top tab shelf, and the All Windows switcher](docs/images/overlap-panel.png)](docs/images/overlap-panel.png) | [![Dragging a Finder window over zone drop targets](docs/images/drag-to-assign.png)](docs/images/drag-to-assign.png) |
| <ul><li>Mix presentations across zones (Overlap left; Tab shelf right, tabs at the top).</li><li>Leave space between and around zones (16 pt spacing).</li><li>Switch across all windows (All Windows switcher).</li><li>Match your desktop’s appearance (dark mode; active-window outline off).</li></ul> | <ul><li>Move a window into a zone and resize it (drop on Fit to Zone).</li><li>Move a window while keeping its size (drop elsewhere in the zone).</li></ul> |

In **Profiles → Tab bar**, choose a **Status items zone** and turn on
**Clock** to display the date and time in that zone’s tab bar. It updates each minute using
the system’s locale and short time format. Horizontal bars place it at the right;
vertical bars place it at the top. It requires a nonempty stack with Tabs
presentation. Clicking the clock has no action. Set zone type, frame border,
and spacing under **Profiles → Defaults for all zones** below the layout. Select a zone
in the layout to edit its geometry, change its display, or override its appearance.
Find **Zone targets while dragging** in **General**.

## Install

Download the latest **Zonal DMG** from [GitHub Releases](https://github.com/sebmarste/zonal/releases).
Open the disk image, drag **Zonal** onto **Applications**, then eject the disk image
and open Zonal from Applications. Release builds
are signed and notarized. Accept the normal macOS downloaded-app confirmation;
if macOS blocks it with a security error, report that message.

Zonal requires **macOS 26+**. Live testing has used Apple silicon on macOS 27.2
beta; macOS 26 and Intel runtime behavior remain unverified.

Setup asks for Accessibility and Input Monitoring permissions. Zonal handles
Command–Tab by default; choose **macOS Apps** in **Switching & Shortcuts** to opt out.

To update, quit Zonal before replacing it. Keep the old app and a copy of
`~/Library/Application Support/Zonal` for rollback: beta data formats can change,
and rollback needs the matching app and data. Invalid or unsupported data is
preserved rather than silently reset.

To uninstall, turn off **General → Launch Zonal at login**, quit, and remove the
app. Your layouts remain in Application Support unless you remove that folder too.

## Build and contribute

You need Xcode 27 with the macOS 27 SDK and Python 3.9+. No paid Apple account or
private signing credentials are required.

```sh
./scripts/build-dev
./scripts/check
```

Open `Zonal.xcodeproj` and run the **Zonal** scheme to launch. Quit the installed
copy first. Debug uses separate development data, but still controls real windows.

When tabs sit at the top of a display with an auto-hidden menu bar, you can
click a tab all the way up to the screen edge. Zonal respects zone spacing
and the camera cutout. As the native bar slides into view, uncovered tabs
stay usable. Zonal only puts complete controls above the bar in gaps confirmed
by two matching Accessibility readings on that display. If those readings
disagree or expire, the native bar has priority. This works independently
of status item mirroring. When a focused full-screen window matches one display,
tabs on separate displays stay available. Zonal hides tabs everywhere if the
full-screen display is uncertain.

Top tabs in the auto-hidden menu bar area share a blurred copy of each
display’s wallpaper. Zonal reads the desktop image file macOS provides,
applies the display’s scaling and crop, and keeps the blur in memory.
Changing the window below a tab leaves the tint alone. This works without
Screen Recording permission. Animated wallpapers use a still image when
available. Zonal uses a neutral background when it can’t read the image or
when Reduce Transparency is on.

On macOS 27, open **Settings → Profiles → Status items** and turn on
**Mirror macOS menu bar items** to show native items in the configured status
zone with either an auto-hidden or an always-visible macOS menu bar. Live
previews need a window in the active profile’s selected tab group. Zonal
clears them when the host changes or the readings are more than five seconds old.
A brief Space switch preserves the strip. Session-only visibility and order
survive longer gaps when Zonal can still identify the same items on return.
When the visible bar stays unchanged, capture slows from once every 0.4 seconds
to once every 1.6 seconds.
Zonal samples the hidden bar about once a second when macOS still draws its items.
When the bar appears, Zonal keeps the last hidden artwork for up to four
seconds from capture. A live graph can pause during a brief reveal. Capture
resumes when the bar hides or the four seconds elapse. Zonal waits for a
second matching read before removing a missing item
so a partial read won't move its neighbors into or out of the overflow menu.
Reveal the native bar if an item has no usable capture. Drag live previews between
**Visible** and **Hidden** in that profile, hover to see item details, or click a
preview to move it between groups. Use
Option–Left and Option–Right on a focused visible item to reorder it. Items with a
unique app or item identity keep their settings across launches. Items that do not
fit remain available under the ellipsis. Narrow strips shorten the date to
the time and then move the clock into the ellipsis to preserve space for a tab.
Zonal draws the time as localized text, including in the native clock’s slot.

Captures require Screen Recording permission and stay in memory. Zonal saves
item identifiers, order and visibility. Live Accessibility descriptions stay
in memory. Hovering can prepare a menu, and clicking verifies the original item
before sending an action. Simple menus preserve checked and mixed states.
Submenus and custom marks use the app’s own menu. If a toggle changes while
its menu is open, reopen the menu to see the new state before acting.
When a third-party item exposes no commands, Zonal checks the indexed
Accessibility list and then tries the app's own Show Menu action if available.
If neither is available and the bar is hidden, macOS 27 and later can briefly
reveal the bar on that display for one more read. Only this last step uses
a private macOS API. It requires a verified display and a readable override.
Some apps update commands and checkmarks only when their own menu opens.
A mirrored menu can show the previous state even after Zonal checks it again.
For these apps and apps with custom popovers, expand **Open the app’s own menu**
in the profile’s status item settings and select the app. Its icon still
appears in the strip.
If the item is unavailable, a short message beside the control explains how
to reach the original. Zonal announces the message to VoiceOver and avoids
retrying an action with an uncertain outcome.

With native mirroring enabled, **Match macOS menu bar appearance** uses the clock’s
captured ink to choose light or dark material for the entire strip. A brief reveal
keeps the last hidden clock color. A change in appearance takes two matching
clock samples to apply. Mirrored items
retain the colors macOS supplies for each frame. Screen captures with a solid
background use their slot margins to remove the bar behind the artwork.

Bug fixes, useful regression tests, and documentation improvements are welcome.
For larger changes, open an issue first to discuss the problem. See
[contributing](CONTRIBUTING.md) for development, testing, and release details.

## System controls

Open **Settings → Profiles → Tab bar** and select a tabbed zone.
Turn on Volume, Bluetooth, Network, Battery, or Clock individually. The strip
uses that order. Settings belong to each profile. Narrow or vertical
strips collect remaining controls under an ellipsis; desktops omit the internal battery.
With mirroring enabled, Volume, Bluetooth, Network, and Battery use captured macOS
artwork when available and open their Zonal panels. The clock uses the native capture
when it fits. The built-in controls and clock remain available as fallbacks.

Right-click blank tab-strip space or a zone icon to open the Zonal menu.

Under **Settings → Profiles → macOS menu bar**, choose **Use macOS
setting**, **Always show on desktop**, or **Auto-hide on desktop**. The display-matched profile
controls this macOS desktop setting across all displays. Top tabs can use the
space while the bar is hidden. **Apply now** applies a window layout, and the
menu bar still follows the display match. Changes made in macOS while an override
is active take effect until the next profile activation. Choosing the system
setting, leaving the override, or quitting Zonal releases it.

Controls open anchored Zonal panels with background refresh while open. Use the
header gear to open the matching macOS settings. Panels grow and shrink with
their content; scrolling is reserved for content taller than the screen. Escape,
another click on the anchor, or clicking outside dismisses them.

Network offers Wi-Fi power and IP copy actions; Volume offers supported
volume/mute and output switching. Click a disconnected Bluetooth device row to
connect it; a small trailing disconnect icon disconnects a connected device.
Blue icon circles indicate connected devices, with inline battery readings when
available. Battery shows power source, charging status and Low Power Mode.
Pairing, network authentication and energy-mode changes stay in Settings.

Bluetooth device discovery starts only when its panel opens and may request
Bluetooth access. Wi-Fi names depend on macOS privacy permissions; connection
status still works when the name is unavailable. Battery/audio notifications
update visible indicators immediately, with a 15-second fallback. Bluetooth
power uses an availability-checked private macOS API. Device battery readings
are best-effort, matched by address when available; supported earbud/case
readings appear in the battery tooltip. Unavailable values are omitted.
Third-party items are available through **Mirror macOS menu bar items**.

Battery charge uses a solid fill with percentage text inverted over the filled
area. A bolt appears in the right-hand digit position while charging below 100%.

## Bugs and privacy

For a delay, choose **Settings → Troubleshooting → Record for 15 Seconds**,
then repeat the slow action. The timing summary shows counts, the 95th
percentile and maximum for timed operations. **Copy Trace** includes the
event timeline. App and window numbers are local to the recording. The
recorder omits names, paths, titles and screenshots. It keeps up to 4,096
events in memory until you clear it, start another recording or quit.
WindowServer timing measures the first sampled match after a placement
request, so it includes the sampling delay. A gap on the main run loop
means the 20 ms timer waited at least 50 ms between callbacks.

Use **Settings → Troubleshooting → Create Bug Report** to prepare a GitHub issue
with basic debug information. Review the draft, optionally append detailed
diagnostics, and submit it yourself. You can also [open an issue directly](https://github.com/sebmarste/zonal/issues/new).

Detailed diagnostics and crash reports may contain personal paths or window
information. Review them before sharing; never upload your entire Zonal data
folder. Opening a GitHub draft sends its text to GitHub and your browser history;
long drafts use the clipboard. Nothing is submitted automatically.

For private security or conduct reports, email **zonal@sebmarste.de**.
See the [security policy](SECURITY.md) and [code of conduct](CODE_OF_CONDUCT.md).

## License

[MIT](LICENSE). Free to use, modify, and share.

The disconnect and Ethernet icons adapt Lucide vectors (ISC); see [third-party notices](Zonal/ThirdPartyNotices.txt).
