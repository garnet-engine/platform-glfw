# Garnet GLFW host

A minimal explicit desktop host for the standalone graphics slice. Requiring the shard performs no initialization. `GLFWHost.open(width, height, title, visible: true) { |host| ... }` owns one GLFW session/window and creates a current OpenGL 3.3 core context. Do not nest sessions or combine it with another owner of GLFW's global initialization.

Call `open` on the actual process main thread (enforced on macOS; caller requirement elsewhere). Host operations stay on that owner. `framebuffer_size`, `poll_events`, `closed?` and `swap_buffers` support the example loop. Renderers must be closed inside the block before its ensure path destroys the window and terminates GLFW, including exceptional exits.

Use `focused?` for current window focus and `on_focus` to release or suspend
input on focus changes. After `poll_events`, call `host.poll_gamepads(pads)`
to update a `Garnet::Input::Gamepads` registry with mapped controller state
and hotplug information. The backend-neutral window returned by
`GLFWPlatformHost.open` supports the same call through
`window.poll_gamepads(pads)`. It samples mapped devices on the window
thread and tracks slot reuse. Call `pads.blur` on focus loss if you stop
polling until focus returns.

The standalone `glfw` shard remains available for
applications that manage the window and input loop directly.

## Engine input adapter

`Garnet::Platform::GLFWInput.new(window, devices)` (also available alone via
`require "garnet-platform-glfw/input"`, which needs no OpenGL) owns a GLFW
window's key, character, mouse, scroll, cursor-enter and focus callbacks and
feeds a backend-neutral `Garnet::Input::Devices`. Call `poll_gamepads` once
per frame after polling events, and `sync_cursor` (to apply
`devices.cursor`) and `sync_haptics` after the frame. Pass `map_point` to convert window points to logical
coordinates (for example, a letterboxed virtual resolution). It installs a
clipboard on `devices.clipboard`. Call `close` before closing the window.

`GLFWHost` also reports `logical_size`, `content_scale` and `iconified?`;
`poll_events` returns whether the window remains open, and `wait_events`
blocks for input while the app is idle.

## Rumble

`GLFWInput#sync_haptics`, called once per frame after the frame (as
`App::Desktop` does), plays the rumble gameplay asked for
(`Gamepad#rumble`, see `garnet-input`'s README) through an
`Input::HapticsDriver`, stops effects when their duration ends or the
window loses focus, and reports each pad's `HapticFeatures`. GLFW 3.4 has
no force feedback, so the output depends on the gamepad source:

| Source | macOS | Windows | Linux |
|---|---|---|---|
| `SDLGamepads` | rumble + triggers (SDL) | rumble + triggers (SDL) | rumble (SDL evdev) |
| GLFW joysticks | rumble + Xbox triggers (`GameControllerHaptics`) | rumble (`XInputHaptics`) | none |

`XInputHaptics` loads XInput at runtime and drives XInput pads' body
motors; trigger motors need Windows.Gaming.Input, so use SDL for those.
`GameControllerHaptics` plays CoreHaptics continuous events on the
`GCController` paired with each joystick (macOS 11+; the frameworks load
at runtime). Both pair a GLFW joystick with its native controller by
matching names (or XInput GUIDs) in order (`JoystickHaptics.match`), which
is exact unless several identical pads reconnect in a different order.
A `GamepadSource` plays rumble by returning an `Input::HapticOutput` from
`#haptic_output`.

## Pens

GLFW reports a tablet pen as a mouse without pressure. `GLFWInput` (unless
created with `pen: false`) installs a native hook that adds the pen's
`Input::PointerInfo` (pressure, tilt, eraser, proximity) to the cursor moves
and tip presses it feeds:

- macOS: `CocoaPen`, a local `NSEvent` monitor on the window's tablet
  events. Pure tablet-point events (pressure or tilt changes without
  movement) become zero-delta moves; leaving proximity reports an
  out-of-range move. Tilt is NSEvent's tilt × 90 degrees, Y flipped to the
  W3C convention.
- Windows: `Win32Pen` subclasses the window procedure and reads
  `GetPointerPenInfo` from `WM_POINTER` messages before Windows promotes
  them to the mouse messages GLFW handles.
- Linux: pens report as plain mice (no X11/Wayland tablet support yet).

Both hooks feed a `Platform::PenSink` (`pen_sample(info, x, y, force:)`
and `pen_left`), which `GLFWInput` includes. Other owners of a window's
callbacks, such as `garnet-ui-glfw`'s `UI::GLFWInput`, include it too and
call `Platform.install_pen(sink, window)` after
`require "garnet-platform-glfw/pen"`, which pulls only the hooks (no OpenGL,
no gamepad or haptics backends) and returns `nil` on Linux and the web. Each
hook routes events to its own sink (the monitor block or a window property
carries it); nothing is process-wide. The specs drive
`CocoaPen` with synthetic `CGEvent` tablet events and check
`POINTER_PEN_INFO` mapping with constructed structures; real tablets have
only been exercised through those paths.

## SDL3 gamepads

Applications with SDL3 installed (`brew install sdl3`) can
`require "garnet-platform-glfw/sdl_gamepads"`. SDL's controller database
maps far more pads than GLFW's (notably on macOS), and it reports button
presses as events. Requiring the file makes `SDLGamepads` the
`GLFWInput.default_gamepad_source`, so every `GLFWInput` — including the one
`App::Desktop` creates — reads pads through SDL instead of GLFW's joysticks,
falling back to them if SDL can't start. `Input::Devices` then emits each
frame's `GamepadButtonEvent`s in SDL press order (two pads pressing Start in
one frame join in that order), and a press released before the frame's
snapshot is still seen as a one-frame press. `garnet bundle` copies
`libSDL3` into macOS app bundles with the other linked libraries.

`SDLGamepads` also works standalone with the `GLFWHost` loop:
`pads_source.poll(pads, focused: host.focused?)` updates a
`Garnet::Input::Gamepads` registry and returns the Start presses in event
order. Create, poll and close it on the main thread; it consumes SDL's event
queue, so use one source per application.

## Windows

`GLFWHost.open` installs `glfwGetProcAddress` as the `GL.load` resolver
right after making the context current, so the OpenGL commands newer than
1.1 that `opengl32.dll` doesn't export resolve through the driver. On Windows
the shard links GLFW's import library `glfw3dll.lib` (see the `glfw` shard)
and SDL3's `SDL3.lib`:

1. Download the prebuilt [GLFW 3.4 binaries](https://github.com/glfw/glfw/releases)
   (`glfw-3.4.bin.WIN64.zip`) and, for `sdl_gamepads`, the
   [SDL3 VC development package](https://github.com/libsdl-org/SDL/releases)
   (`SDL3-devel-<version>-VC.zip`).
2. Append their `lib-vc2022` and `lib\x64` folders to `CRYSTAL_LIBRARY_PATH`
   (`;`-separated, starting from `crystal env CRYSTAL_LIBRARY_PATH`).
3. Ship `glfw3.dll` (and `SDL3.dll`) beside the executable, or put their
   folders on `PATH`.

Machines without a GPU driver, such as CI runners, can use Mesa's llvmpipe
`opengl32.dll` placed beside the executable; the Windows CI job runs the
specs that way.
