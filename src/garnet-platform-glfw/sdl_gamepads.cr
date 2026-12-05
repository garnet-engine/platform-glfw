require "garnet-input"
require "./input"

# On Windows, SDL3.lib is the import library; naming SDL3.dll lets Crystal
# copy it beside the executable.
{% if flag?(:win32) %}
  @[Link("SDL3", dll: "SDL3.dll")]
{% else %}
  @[Link("SDL3", pkg_config: "sdl3")]
{% end %}
lib LibSDLGamepads
  INIT_GAMEPAD = 0x2000_u32
  BUTTON_DOWN  =  0x651_u32
  SENSOR_ACCEL =          1
  SENSOR_GYRO  =          2

  struct ButtonEvent
    type : UInt32
    reserved : UInt32
    timestamp : UInt64
    device : UInt32
    button : UInt8
  end

  union Event
    type : UInt32
    button : ButtonEvent
    padding : StaticArray(UInt64, 16)
  end

  fun init = SDL_InitSubSystem(flags : UInt32) : Bool
  fun quit = SDL_QuitSubSystem(flags : UInt32) : Void
  fun error = SDL_GetError : UInt8*
  fun set_hint = SDL_SetHint(name : UInt8*, value : UInt8*) : Bool
  fun get_gamepads = SDL_GetGamepads(count : Int32*) : UInt32*
  fun free = SDL_free(pointer : Void*) : Void
  fun open_gamepad = SDL_OpenGamepad(id : UInt32) : Void*
  fun close_gamepad = SDL_CloseGamepad(pad : Void*) : Void
  fun poll_event = SDL_PollEvent(event : Event*) : Bool
  fun button = SDL_GetGamepadButton(pad : Void*, index : Int32) : Bool
  fun axis = SDL_GetGamepadAxis(pad : Void*, index : Int32) : Int16
  fun name = SDL_GetGamepadName(pad : Void*) : UInt8*
  fun vendor = SDL_GetGamepadVendor(pad : Void*) : UInt16
  fun product = SDL_GetGamepadProduct(pad : Void*) : UInt16
  fun num_touchpads = SDL_GetNumGamepadTouchpads(pad : Void*) : Int32
  fun has_sensor = SDL_GamepadHasSensor(pad : Void*, sensor_type : Int32) : Bool
  fun set_sensor_enabled = SDL_SetGamepadSensorEnabled(pad : Void*, sensor_type : Int32, enabled : Bool) : Bool
  fun get_sensor_data = SDL_GetGamepadSensorData(pad : Void*, sensor_type : Int32, data : Float32*, num_values : Int32) : Bool
  fun properties = SDL_GetGamepadProperties(pad : Void*) : UInt32
  fun boolean_property = SDL_GetBooleanProperty(properties : UInt32, name : UInt8*, default : Bool) : Bool
  fun rumble = SDL_RumbleGamepad(pad : Void*, low : UInt16, high : UInt16, milliseconds : UInt32) : Bool
  fun rumble_triggers = SDL_RumbleGamepadTriggers(pad : Void*, left : UInt16, right : UInt16, milliseconds : UInt32) : Bool
  fun set_led = SDL_SetGamepadLED(pad : Void*, red : UInt8, green : UInt8, blue : UInt8) : Bool
end

module Garnet::Platform
  # An opt-in SDL3 gamepad source for desktop applications with a separate
  # window host. Create, poll and close it on the main thread. It consumes the
  # SDL event queue, so use one source in an application that owns SDL input.
  #
  # SDL maps far more controllers than GLFW's database (notably on macOS),
  # keeps a unique id per connection, and reports button presses as events,
  # so presses keep their order across pads and a tap between two frames is
  # never lost. Requiring this file makes it the gamepad source of every
  # `GLFWInput` (and so of `App::Desktop`); `Input::Devices` then emits each
  # frame's `GamepadButtonEvent`s in press order. Without SDL3 at runtime,
  # input falls back to GLFW's joysticks.
  #
  # It is also the source's `Input::HapticOutput`: `SDL_RumbleGamepad` and
  # `SDL_RumbleGamepadTriggers` on every desktop platform (GameController or
  # HIDAPI on macOS, XInput, Windows.Gaming.Input or HIDAPI on Windows, evdev
  # force feedback on Linux), with features from SDL's capability
  # properties.
  class SDLGamepads < GamepadSource
    include Input::HapticOutput
    # SDL's indices arranged in Garnet::Input::GamepadButton order.
    private BUTTONS = {0, 1, 2, 3, 9, 10, 4, 6, 5, 7, 8, 11, 14, 12, 13}
    @devices = {} of Int32 => Void*
    @infos = {} of Int32 => Input::GamepadInfo
    @focused = false
    @closed = false

    def initialize
      # SDL has no window here. The external host controls input focus.
      LibSDLGamepads.set_hint("SDL_JOYSTICK_ALLOW_BACKGROUND_EVENTS", "1")
      unless LibSDLGamepads.init(LibSDLGamepads::INIT_GAMEPAD)
        raise "Could not initialize SDL gamepads: #{String.new(LibSDLGamepads.error)}"
      end
    end

    # Updates *pads* and returns Start press device IDs in SDL event order.
    # Pass the external window's *focused* state to preserve release guards.
    def poll(pads : Input::Gamepads(T), *, focused : Bool) : Array(Int32) forall T
      samples, presses = poll(focused)
      pads.poll(samples, focused: focused)
      presses.compact_map { |(id, button)| id if button.start? }
    end

    # Snapshots the connected pads and returns them with the presses since
    # the last poll, in SDL event order (see `GamepadSource#poll`).
    def poll(focused : Bool) : Tuple(Hash(Int32, Input::GamepadSample), Array(Tuple(Int32, Input::GamepadButton)))
      raise "SDL gamepads are closed" if @closed
      presses = [] of Tuple(Int32, Input::GamepadButton)
      accept_presses = @focused && focused
      @focused = focused
      event = uninitialized LibSDLGamepads::Event
      while LibSDLGamepads.poll_event(pointerof(event))
        next unless accept_presses && event.type == LibSDLGamepads::BUTTON_DOWN
        id = event.button.device.to_i32!
        next unless @devices.has_key?(id)
        if index = BUTTONS.index(event.button.button.to_i)
          presses << {id, Input::GamepadButton.new(index)}
        end
      end

      samples = {} of Int32 => Input::GamepadSample
      native_ids = LibSDLGamepads.get_gamepads(out count)
      begin
        raise "Could not list SDL gamepads: #{String.new(LibSDLGamepads.error)}" if native_ids.null?
        count.times do |index|
          native_id = native_ids[index]
          id = native_id.to_i32!
          pad = @devices[id]?
          unless pad
            pad = LibSDLGamepads.open_gamepad(native_id)
            next if pad.null?
            @devices[id] = pad
            @infos[id] = inspect_pad(pad)
          end
          samples[id] = sample(pad)
        end
      ensure
        LibSDLGamepads.free(native_ids)
      end
      @devices.reject! do |id, pad|
        next false if samples.has_key?(id)
        LibSDLGamepads.close_gamepad(pad)
        @infos.delete(id)
        true
      end
      {samples, presses.select { |(id, _)| samples.has_key?(id) }}
    end

    # Returns hardware identity and sensor capabilities for connected pad *device*, or `nil`.
    def gamepad_info?(device : Int32) : Input::GamepadInfo?
      @infos[device]?
    end

    # Reads the latest gyroscope and accelerometer sample for *device*, or `nil` if unsupported.
    def gamepad_motion?(device : Int32) : Input::GamepadMotion?
      pad = @devices[device]? || return
      info = @infos[device]? || return
      return unless info.has_gyro || info.has_accel
      gyro = read_sensor(pad, LibSDLGamepads::SENSOR_GYRO, info.has_gyro)
      accel = read_sensor(pad, LibSDLGamepads::SENSOR_ACCEL, info.has_accel)
      Input::GamepadMotion.new(gyro, accel)
    end

    # Feeds each connected pad's `GamepadInfo` and IMU `GamepadMotion` into *devices*.
    def sync_metadata(devices : Input::Devices) : Nil
      @infos.each do |id, info|
        devices.gamepad_info(id, info)
        if motion = gamepad_motion?(id)
          devices.gamepad_motion(id, motion)
        end
      end
    end

    def haptic_output : Input::HapticOutput?
      self
    end

    def haptic_features(device : Int32) : Input::HapticFeatures
      pad = @devices[device]? || return Input::HapticFeatures::None
      properties = LibSDLGamepads.properties(pad)
      features = Input::HapticFeatures::None
      features |= Input::HapticFeatures::Rumble if LibSDLGamepads.boolean_property(properties, "SDL.joystick.cap.rumble", false)
      features |= Input::HapticFeatures::TriggerRumble if LibSDLGamepads.boolean_property(properties, "SDL.joystick.cap.trigger_rumble", false)
      features |= Input::HapticFeatures::LED if LibSDLGamepads.boolean_property(properties, "SDL.joystick.cap.rgb_led", false)
      features
    end

    def rumble(device : Int32, rumble : Input::Rumble) : Nil
      pad = @devices[device]? || return
      # SDL stops each effect itself after the duration (capped at UInt32 ms).
      milliseconds = rumble.stop? ? 0_u32 : rumble.duration.total_milliseconds.clamp(1.0, UInt32::MAX.to_f64).to_u32
      level = ->(value : Float32) { rumble.stop? ? 0_u16 : JoystickHaptics.motor(value) }
      LibSDLGamepads.rumble(pad, level.call(rumble.low), level.call(rumble.high), milliseconds)
      LibSDLGamepads.rumble_triggers(pad, level.call(rumble.left_trigger), level.call(rumble.right_trigger), milliseconds)
    end

    def set_led(device : Int32, color : Input::ControllerLED) : Nil
      pad = @devices[device]? || return
      LibSDLGamepads.set_led(pad, color.r, color.g, color.b)
    end

    def close : Nil
      return if @closed
      @closed = true
      @devices.each_value { |pad| LibSDLGamepads.close_gamepad(pad) }
      @devices.clear
      @infos.clear
      LibSDLGamepads.quit(LibSDLGamepads::INIT_GAMEPAD)
    end

    private def inspect_pad(pad : Void*) : Input::GamepadInfo
      raw_name = LibSDLGamepads.name(pad)
      pad_name = raw_name.null? ? "" : String.new(raw_name)
      vendor = LibSDLGamepads.vendor(pad)
      product = LibSDLGamepads.product(pad)
      has_gyro = LibSDLGamepads.has_sensor(pad, LibSDLGamepads::SENSOR_GYRO)
      has_accel = LibSDLGamepads.has_sensor(pad, LibSDLGamepads::SENSOR_ACCEL)
      LibSDLGamepads.set_sensor_enabled(pad, LibSDLGamepads::SENSOR_GYRO, true) if has_gyro
      LibSDLGamepads.set_sensor_enabled(pad, LibSDLGamepads::SENSOR_ACCEL, true) if has_accel
      properties = LibSDLGamepads.properties(pad)
      has_led = LibSDLGamepads.boolean_property(properties, "SDL.joystick.cap.rgb_led", false)
      has_touchpad = LibSDLGamepads.num_touchpads(pad) > 0
      Input::GamepadInfo.new(
        name: pad_name,
        kind: Input::DeviceKind.detect(pad_name, vendor, product),
        vendor_id: vendor,
        product_id: product,
        has_gyro: has_gyro,
        has_accel: has_accel,
        has_touchpad: has_touchpad,
        has_led: has_led
      )
    end

    private def read_sensor(pad : Void*, sensor_type : Int32, enabled : Bool) : Tuple(Float32, Float32, Float32)
      return {0_f32, 0_f32, 0_f32} unless enabled
      values = StaticArray(Float32, 3).new(0_f32)
      return {0_f32, 0_f32, 0_f32} unless LibSDLGamepads.get_sensor_data(pad, sensor_type, values.to_unsafe, 3)
      {values[0], values[1], values[2]}
    end

    private def sample(pad : Void*) : Input::GamepadSample
      mask = 0_u16
      BUTTONS.each_with_index do |button, index|
        mask |= 1_u16 << index if LibSDLGamepads.button(pad, button)
      end
      axes = StaticArray(Float32, 6).new do |index|
        raw = LibSDLGamepads.axis(pad, index)
        if index >= 4
          raw.to_f32 * (2_f32 / 32767_f32) - 1_f32
        else
          raw.to_f32 / (raw < 0 ? 32768_f32 : 32767_f32)
        end
      end
      Input::GamepadSample.new(mask, axes)
    end
  end
end

# Every `GLFWInput` (and so `App::Desktop`) reads pads through SDL3 once this
# file is required, falling back to GLFW's joysticks if SDL can't start.
Garnet::Platform::GLFWInput.default_gamepad_source = -> do
  Garnet::Platform::SDLGamepads.new.as(Garnet::Platform::GamepadSource?)
    rescue ex
      STDERR.puts "SDL gamepads unavailable, using GLFW joysticks: #{ex.message}"
      nil
end
