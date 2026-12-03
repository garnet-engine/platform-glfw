require "garnet-input"

module Garnet::Platform
  # Rumble for GLFW's own joysticks. GLFW 3.4 has no force feedback, so each
  # platform drives the native controller behind a GLFW joystick id: XInput
  # on Windows (`XInputHaptics`) and GameController on macOS
  # (`GameControllerHaptics`). Linux has no native backend here; use
  # `SDLGamepads`, whose evdev driver rumbles.
  #
  # GLFW doesn't say which native controller a joystick is, so backends
  # match them with `.match`: joysticks and controllers that share a name
  # pair up in the order each side lists them. That is exact with one pad of
  # each model, and with several identical pads it follows connection order,
  # which can pair the wrong two after a reconnect shuffles slots.
  abstract class JoystickHaptics
    include Input::HapticOutput

    # Builds the backend for this platform, or `nil` where there is none.
    def self.native : JoystickHaptics?
      {% if flag?(:win32) %}
        XInputHaptics.new
      {% elsif flag?(:darwin) %}
        GameControllerHaptics.new
      {% else %}
        nil
      {% end %}
    end

    # Re-reads the connected joysticks, as `{id, name, guid}`, before a
    # `HapticsDriver#sync`. Call once per frame on the GLFW thread.
    abstract def refresh(joysticks : Array(Tuple(Int32, String, String))) : Nil

    # Releases native resources and stops all rumble.
    abstract def close : Nil

    # Pairs joystick ids with native controller indices. *joysticks* are
    # `{id, key}` in id order and *controllers* are keys in native order; a
    # key is whatever both sides know (a name, or an XInput marker). Each
    # key's joysticks take that key's controllers in order.
    def self.match(joysticks : Array(Tuple(Int32, String)), controllers : Array(String)) : Hash(Int32, Int32)
      pending = {} of String => Array(Int32)
      controllers.each_with_index { |key, index| (pending[key] ||= [] of Int32) << index }
      pairs = {} of Int32 => Int32
      joysticks.sort_by(&.[0]).each do |(id, key)|
        if index = pending[key]?.try(&.shift?)
          pairs[id] = index
        end
      end
      pairs
    end

    # Converts a 0..1 strength to a 16-bit motor speed.
    def self.motor(value : Float32) : UInt16
      (value.clamp(0_f32, 1_f32) * 65535).round.to_u16
    end
  end
end

{% if flag?(:win32) %}
  require "./haptics/xinput"
{% elsif flag?(:darwin) %}
  require "./haptics/game_controller"
{% end %}
