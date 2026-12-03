require "../haptics"

lib LibXInputHaptics
  struct Vibration
    left_motor : UInt16
    right_motor : UInt16
  end

  struct State
    packet : UInt32
    gamepad : StaticArray(UInt8, 12)
  end

  alias GetState = UInt32, State* -> UInt32
  alias SetState = UInt32, Vibration* -> UInt32

  fun load_library = LoadLibraryW(name : UInt16*) : Void*
  fun free_library = FreeLibrary(module : Void*) : Int32
  fun get_proc_address = GetProcAddress(module : Void*, name : UInt8*) : Void*
end

module Garnet::Platform
  # Rumble for GLFW's XInput joysticks on Windows through `XInputSetState`.
  #
  # XInput loads at runtime (`xinput1_4.dll`, else `xinput9_1_0.dll`), as
  # GLFW does, so nothing extra links. XInput drives the two body motors
  # only: trigger motors need Windows.Gaming.Input, so `TriggerRumble` is
  # never reported (use `SDLGamepads` for trigger rumble). XInput effects
  # have no duration; `HapticsDriver` stops them when theirs ends.
  class XInputHaptics < JoystickHaptics
    # GLFW names XInput joysticks' GUIDs "xinput" in hex, as SDL does.
    XINPUT_GUID = "78696e707574"

    @module : Void*
    @get_state : LibXInputHaptics::GetState?
    @set_state : LibXInputHaptics::SetState?
    @slots = {} of Int32 => UInt32

    def initialize
      @module = Pointer(Void).null
      {"xinput1_4.dll", "xinput9_1_0.dll"}.each do |name|
        @module = LibXInputHaptics.load_library(name.to_utf16)
        break unless @module.null?
      end
      return if @module.null?
      get = LibXInputHaptics.get_proc_address(@module, "XInputGetState")
      set = LibXInputHaptics.get_proc_address(@module, "XInputSetState")
      @get_state = LibXInputHaptics::GetState.new(get, Pointer(Void).null) unless get.null?
      @set_state = LibXInputHaptics::SetState.new(set, Pointer(Void).null) unless set.null?
    end

    # Reports whether XInput loaded.
    def available? : Bool
      !@set_state.nil?
    end

    def refresh(joysticks : Array(Tuple(Int32, String, String))) : Nil
      @slots.clear
      get = @get_state || return
      connected = (0_u32...4_u32).select do |slot|
        state = LibXInputHaptics::State.new
        get.call(slot, pointerof(state)) == 0
      end
      pads = joysticks.select { |(_, _, guid)| guid.starts_with?(XINPUT_GUID) }.map { |(id, _, _)| {id, "xinput"} }
      JoystickHaptics.match(pads, connected.map { "xinput" }).each { |id, index| @slots[id] = connected[index] }
    end

    def haptic_features(device : Int32) : Input::HapticFeatures
      @slots.has_key?(device) && available? ? Input::HapticFeatures::Rumble : Input::HapticFeatures::None
    end

    def rumble(device : Int32, rumble : Input::Rumble) : Nil
      set = @set_state || return
      slot = @slots[device]? || return
      vibration = LibXInputHaptics::Vibration.new
      unless rumble.stop?
        vibration.left_motor = JoystickHaptics.motor(rumble.low)
        vibration.right_motor = JoystickHaptics.motor(rumble.high)
      end
      set.call(slot, pointerof(vibration))
    end

    def close : Nil
      if set = @set_state
        @slots.each_value do |slot|
          vibration = LibXInputHaptics::Vibration.new
          set.call(slot, pointerof(vibration))
        end
      end
      @slots.clear
      @get_state = @set_state = nil
      LibXInputHaptics.free_library(@module) unless @module.null?
      @module = Pointer(Void).null
    end
  end
end
