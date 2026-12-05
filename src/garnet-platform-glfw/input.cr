require "glfw"
require "garnet-input"
require "./haptics"
require "./pen"

module Garnet::Platform
  # A gamepad backend that replaces GLFW's joystick API in `GLFWInput`
  # (see `SDLGamepads`). Poll and close it on the GLFW session thread.
  abstract class GamepadSource
    # Snapshots every connected pad and returns the samples with the button
    # presses since the last poll, as `{device, button}` in event order.
    # *focused* is the window's focus: presses while unfocused are dropped.
    abstract def poll(focused : Bool) : Tuple(Hash(Int32, Input::GamepadSample), Array(Tuple(Int32, Input::GamepadButton)))

    # Releases the backend.
    abstract def close : Nil

    # Plays rumble on this source's pads, or `nil` when it can't.
    def haptic_output : Input::HapticOutput?
      nil
    end

    # Feeds per-gamepad metadata (`GamepadInfo`, `GamepadMotion`) into *devices*.
    def sync_metadata(devices : Input::Devices) : Nil
    end
  end

  # Feeds one GLFW window's input into backend-neutral `Input::Devices`.
  #
  # It owns the window's key, character, mouse, scroll, cursor-enter and
  # focus callbacks, so gameplay and UI both read `Input::Devices` instead of
  # competing for callback slots. Works with any GLFW window (OpenGL or
  # Vulkan) and needs no graphics API. Use on the GLFW session thread.
  #
  # Pens: GLFW reports a tablet pen as a mouse, without pressure. With *pen*
  # (the default) a native hook adds the pen's `Input::PointerInfo` to the
  # cursor moves and button presses it feeds: `CocoaPen` on macOS and
  # `Win32Pen` on Windows. Linux reports pens as plain mice.
  #
  # Rumble: `#sync_haptics`, called after each frame, plays the rumble that
  # gameplay asked `devices.haptics` for, through the gamepad source's
  # `GamepadSource#haptic_output` or, for GLFW's joysticks, the platform's
  # `JoystickHaptics`.
  class GLFWInput
    include PenSink

    # Converts window coordinates (screen points) to logical coordinates.
    property map_point : Proc(Float64, Float64, Tuple(Float32, Float32))
    # Builds the gamepad source of each new `GLFWInput`; `nil` (the
    # default) polls GLFW's joysticks. Requiring
    # `garnet-platform-glfw/sdl_gamepads` installs SDL3's, so every app on
    # `App::Desktop` reads pads through SDL.
    class_property default_gamepad_source : Proc(GamepadSource?)? = nil
    # The source `#poll_gamepads` reads, or `nil` for GLFW's joysticks.
    # `#close` closes it.
    property gamepad_source : GamepadSource? = nil
    @closed = false
    @locked = false
    @applied = Input::Cursor::Arrow
    @cursors = {} of Input::Cursor => ::GLFW::Cursor
    @base_cursor : ::GLFW::Cursor?
    # The pen sample from the native hook, or `nil` for a mouse.
    @pen : Input::PointerInfo? = nil
    # GLFW's last cursor position in window coordinates.
    @raw_cursor : Tuple(Float64, Float64)? = nil
    @pen_hook : PenHook? = nil
    @pad_ids = [] of Int32
    @joystick_haptics : JoystickHaptics? = nil
    @haptics_driver : Input::HapticsDriver? = nil
    @haptics_output : Input::HapticOutput? = nil

    private class Clipboard < Input::Clipboard
      def initialize(@window : ::GLFW::Window)
      end

      def text : String?
        @window.clipboard
      rescue error : ::GLFW::Error
        raise error unless error.code == LibGLFW::FORMAT_UNAVAILABLE
        nil
      end

      def text=(value : String)
        @window.clipboard = value
      end
    end

    # Installs callbacks on *window* that feed *devices*.
    def initialize(@window : ::GLFW::Window, @devices : Input::Devices,
                   map_point : Proc(Float64, Float64, Tuple(Float32, Float32))? = nil, *, pen : Bool = true)
      @map_point = map_point || ->(x : Float64, y : Float64) { {x.to_f32, y.to_f32} }
      @gamepad_source = GLFWInput.default_gamepad_source.try(&.call)
      @base_cursor = @window.cursor
      @devices.clipboard = Clipboard.new(@window)
      @window.on_key do |key, _scancode, action, mods|
        @devices.key(self.class.key(key), self.class.transition(action), self.class.modifiers(mods))
      end
      @window.on_char { |character| @devices.text(character) }
      @window.on_mouse_button do |button, action, mods|
        if mapped = Input::MouseButton.from_value?(button.value)
          @devices.mouse_button(mapped, self.class.transition(action), self.class.modifiers(mods), pointer_info)
        end
      end
      @window.on_cursor_position do |x, y|
        @raw_cursor = {x, y}
        mx, my = @map_point.call(x, y)
        @devices.mouse_move(mx, my, pointer_info)
      end
      @window.on_cursor_enter { |entered| @devices.mouse_leave unless entered }
      @window.on_scroll { |dx, dy| @devices.scroll(dx, dy) }
      @window.on_focus { |focused| @devices.focus(focused) }
      @window.on_drop { |paths| @devices.file_drop(paths) }
      @pen_hook = Platform.install_pen(self, @window) if pen
    end

    # The device behind GLFW's pointer events: the pen sample the native
    # hook last read, or a mouse.
    def pointer_info : Input::PointerInfo
      @pen || Input::PointerInfo::MOUSE
    end

    # Records the pen sample of the native event about to reach GLFW
    # (`nil` for a mouse event) at window position *x*, *y*.
    #
    # GLFW drops a cursor move to its current position, so a pen that only
    # changed pressure or tilt is fed here as a zero-delta move; *force*
    # feeds the move regardless (for native events GLFW never sees).
    def pen_sample(info : Input::PointerInfo?, x : Float64? = nil, y : Float64? = nil, *, force : Bool = false) : Nil
      return if @closed
      @pen = info
      return unless info && x && y
      return unless force || @raw_cursor == {x, y}
      mx, my = @map_point.call(x, y)
      @devices.mouse_move(mx, my, info)
    end

    # Reports that the pen left the tablet: one out-of-range move at the
    # pointer, then mouse input again.
    def pen_left : Nil
      return if @closed
      pen = @pen || return
      @pen = nil
      raw = @raw_cursor || return
      mx, my = @map_point.call(raw[0], raw[1])
      @devices.mouse_move(mx, my, pen.copy_with(pressure: 0_f32, in_range: false))
    end

    # Converts a GLFW key to the neutral key, or `Key::Unknown`.
    def self.key(key : ::GLFW::Key) : Input::Key
      Input::Key.from_value?(key.value) || Input::Key::Unknown
    end

    # Converts GLFW modifier flags.
    def self.modifiers(mods : ::GLFW::Modifiers) : Input::Modifiers
      Input::Modifiers.new(mods.value)
    end

    # Converts a GLFW action.
    def self.transition(action : ::GLFW::Action) : Input::Transition
      case action
      when .press?   then Input::Transition::Press
      when .release? then Input::Transition::Release
      else                Input::Transition::Repeat
      end
    end

    # Snapshots every standard-mapped joystick (or the `#gamepad_source`'s
    # pads, with their press order) into the devices. Call once per
    # frame after polling events.
    def poll_gamepads : Nil
      return if @closed
      if source = @gamepad_source
        samples, presses = source.poll(@window.attribute(::GLFW::WindowHint::Focused) != 0)
        @devices.poll_gamepads(samples, nil, presses)
        source.sync_metadata(@devices)
        @pad_ids = samples.keys
        return
      end
      samples = {} of Int32 => Input::GamepadSample
      generations = {} of Int32 => UInt64
      session = ::GLFW.session
      (0..LibGLFW::JOYSTICK_LAST).each do |id|
        joystick = ::GLFW::Joystick.new(id)
        if state = joystick.gamepad_state
          samples[id] = Input::GamepadSample.mapped(state.buttons, state.axes)
          generations[id] = session.joystick_generation(id)
          if @devices.gamepad_info?(id).nil?
            name = joystick.gamepad_name || joystick.name || ""
            @devices.gamepad_info(id, Input::GamepadInfo.new(name: name, kind: Input::DeviceKind.detect(name)))
          end
        end
      end
      @devices.poll_gamepads(samples, generations)
      @pad_ids = samples.keys
    end

    # Plays the rumble gameplay recorded on `devices.haptics` since the last
    # call, stops effects whose duration ended (or all of them while the
    # window is unfocused) and reports each pad's `Input::HapticFeatures`.
    # Call once per frame after the frame, on the GLFW thread.
    #
    # *focused* defaults to the window's focus.
    def sync_haptics(now : Time::Instant = Time.instant, *, focused : Bool? = nil) : Nil
      return if @closed
      output = haptics_output || return
      if joysticks = @joystick_haptics
        list = @pad_ids.map do |id|
          joystick = ::GLFW::Joystick.new(id)
          {id, joystick.name || "", joystick.guid || ""}
        end
        joysticks.refresh(list)
      end
      driver = @haptics_driver ||= Input::HapticsDriver.new(output)
      focused = @window.attribute(::GLFW::WindowHint::Focused) != 0 if focused.nil?
      driver.sync(@devices.haptics, @pad_ids, focused: focused, now: now)
    end

    private def haptics_output : Input::HapticOutput?
      @haptics_output ||= if source = @gamepad_source
                            source.haptic_output
                          else
                            @joystick_haptics = JoystickHaptics.native
                          end
    end

    # Applies `Input::Devices#cursor` and `#pointer_lock?` to the window.
    #
    # A locked pointer uses GLFW's disabled cursor mode (hidden, held in the
    # window, unbounded virtual positions) with raw motion where the platform
    # supports it, so `Mouse#delta` keeps reporting relative movement. The
    # first movement after locking or unlocking reports no delta, so the
    # cursor's jump isn't read as motion.
    def sync_cursor : Nil
      return if @closed
      lock = @devices.pointer_lock?
      if lock != @locked
        @locked = lock
        if lock
          @window.set_input_mode(::GLFW::InputMode::Cursor, ::GLFW::CursorMode::Disabled)
          @window.set_input_mode(::GLFW::InputMode::RawMouseMotion, true) if ::GLFW.raw_mouse_motion_supported?
        else
          @window.set_input_mode(::GLFW::InputMode::RawMouseMotion, false) if ::GLFW.raw_mouse_motion_supported?
          @window.set_input_mode(::GLFW::InputMode::Cursor, ::GLFW::CursorMode::Normal)
          @applied = Input::Cursor::Arrow
          @window.cursor = @base_cursor
        end
        @devices.mouse_leave
      end
      return if lock
      shape = @devices.cursor
      return if shape == @applied
      if shape.hidden?
        @window.set_input_mode(::GLFW::InputMode::Cursor, ::GLFW::CursorMode::Hidden)
      else
        @window.set_input_mode(::GLFW::InputMode::Cursor, ::GLFW::CursorMode::Normal) if @applied.hidden?
        @window.cursor = shape.arrow? ? @base_cursor : (@cursors[shape] ||= ::GLFW::Cursor.new(native(shape)))
      end
      @applied = shape
    end

    # Removes the callbacks and restores the cursor. Call before closing the window.
    def close : Nil
      return if @closed
      @closed = true
      @haptics_driver.try(&.stop)
      @haptics_driver = nil
      @joystick_haptics.try(&.close)
      @joystick_haptics = nil
      @haptics_output = nil
      @pen_hook.try(&.close)
      @pen_hook = nil
      @gamepad_source.try(&.close)
      @gamepad_source = nil
      @window.clear_key_callback
      @window.clear_char_callback
      @window.clear_mouse_button_callback
      @window.clear_cursor_position_callback
      @window.clear_cursor_enter_callback
      @window.clear_scroll_callback
      @window.clear_focus_callback
      @window.clear_drop_callback
      if @locked
        @window.set_input_mode(::GLFW::InputMode::Cursor, ::GLFW::CursorMode::Normal)
        @locked = false
      end
      @window.cursor = @base_cursor
      @cursors.each_value(&.close)
      @cursors.clear
      @devices.clipboard = nil
    end

    # Reports whether `#close` has run.
    def closed? : Bool
      @closed
    end

    # Reports whether the pointer is locked, as last applied by `#sync_cursor`.
    def pointer_locked? : Bool
      @locked
    end

    private def native(shape : Input::Cursor) : ::GLFW::CursorShape
      case shape
      in .hand?              then ::GLFW::CursorShape::PointingHand
      in .text?              then ::GLFW::CursorShape::Ibeam
      in .crosshair?         then ::GLFW::CursorShape::Crosshair
      in .resize_horizontal? then ::GLFW::CursorShape::ResizeEw
      in .resize_vertical?   then ::GLFW::CursorShape::ResizeNs
      in .move?              then ::GLFW::CursorShape::ResizeAll
      in .forbidden?         then ::GLFW::CursorShape::NotAllowed
      in .arrow?, .hidden?   then ::GLFW::CursorShape::Arrow
      end
    end
  end
end
