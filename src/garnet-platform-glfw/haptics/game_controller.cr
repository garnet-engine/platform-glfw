require "../haptics"
require "../objc"

module Garnet::Platform
  # Rumble for GLFW joysticks on macOS through GameController haptics
  # (`GCController.haptics`, macOS 11+) and CoreHaptics.
  #
  # Each GLFW joystick is paired with the `GCController` of the same name
  # (see `JoystickHaptics.match`). Controllers with separate handle motors
  # (Xbox, DualShock, DualSense) play `Rumble#low` on the left handle and
  # `#high` on the right; others play the stronger of the two on their
  # default locality. Xbox trigger motors report `TriggerRumble`. Each
  # effect is a continuous CoreHaptics event lasting the rumble's duration.
  class GameControllerHaptics < JoystickHaptics
    # The engines and playing effects of one controller.
    private class Pad
      getter controller : Void*
      getter engines = {} of Symbol => Void*
      getter players = [] of Void*
      getter features = Input::HapticFeatures::None

      def initialize(@controller : Void*)
        LibGarnetObjC.retain(@controller)
        haptics = ObjC::Msg.send(@controller, ObjC.sel("haptics"))
        return if haptics.null?
        localities = ObjC::Msg.send(haptics, ObjC.sel("supportedLocalities"))
        has = ->(locality : Void*) { ObjC::Msg.send_bool_ptr(localities, ObjC.sel("containsObject:"), locality) }
        if has.call(ObjC.constant("GCHapticsLocalityLeftHandle")) && has.call(ObjC.constant("GCHapticsLocalityRightHandle"))
          engine(haptics, :low, ObjC.constant("GCHapticsLocalityLeftHandle"))
          engine(haptics, :high, ObjC.constant("GCHapticsLocalityRightHandle"))
        else
          engine(haptics, :body, ObjC.constant("GCHapticsLocalityDefault"))
        end
        if has.call(ObjC.constant("GCHapticsLocalityLeftTrigger")) && has.call(ObjC.constant("GCHapticsLocalityRightTrigger"))
          engine(haptics, :left_trigger, ObjC.constant("GCHapticsLocalityLeftTrigger"))
          engine(haptics, :right_trigger, ObjC.constant("GCHapticsLocalityRightTrigger"))
        end
        @features |= Input::HapticFeatures::Rumble if @engines.has_key?(:low) || @engines.has_key?(:body)
        @features |= Input::HapticFeatures::TriggerRumble if @engines.has_key?(:left_trigger)
      end

      private def engine(haptics : Void*, key : Symbol, locality : Void*) : Nil
        engine = ObjC::Msg.send_ptr(haptics, ObjC.sel("createEngineWithLocality:"), locality)
        return if engine.null?
        return unless ObjC::Msg.send_bool_ptr(engine, ObjC.sel("startAndReturnError:"), Pointer(Void).null)
        @engines[key] = LibGarnetObjC.retain(engine)
      end

      def play(rumble : Input::Rumble) : Nil
        stop
        return if rumble.stop?
        seconds = rumble.duration.total_seconds
        if @engines.has_key?(:body)
          start(:body, {rumble.low, rumble.high}.max, rumble.high > rumble.low ? 0.8_f32 : 0.3_f32, seconds)
        else
          start(:low, rumble.low, 0.3_f32, seconds)
          start(:high, rumble.high, 0.8_f32, seconds)
        end
        start(:left_trigger, rumble.left_trigger, 0.5_f32, seconds)
        start(:right_trigger, rumble.right_trigger, 0.5_f32, seconds)
      end

      private def start(key : Symbol, intensity : Float32, sharpness : Float32, seconds : Float64) : Nil
        return unless intensity > 0
        engine = @engines[key]? || return
        pattern = GameControllerHaptics.pattern(intensity, sharpness, seconds)
        return if pattern.null?
        player = ObjC::Msg.send_ptr_ptr(engine, ObjC.sel("createPlayerWithPattern:error:"), pattern, Pointer(Void).null)
        LibGarnetObjC.release(pattern)
        return if player.null?
        LibGarnetObjC.retain(player)
        ObjC::Msg.send_double_ptr(player, ObjC.sel("startAtTime:error:"), 0.0, Pointer(Void).null)
        @players << player
      end

      def stop : Nil
        @players.each do |player|
          ObjC::Msg.send_double_ptr(player, ObjC.sel("stopAtTime:error:"), 0.0, Pointer(Void).null)
          LibGarnetObjC.release(player)
        end
        @players.clear
      end

      def close : Nil
        stop
        @engines.each_value do |engine|
          ObjC::Msg.send(engine, ObjC.sel("stop"))
          LibGarnetObjC.release(engine)
        end
        @engines.clear
        LibGarnetObjC.release(@controller)
      end
    end

    @pads = {} of Int32 => Pad

    # GameController and CoreHaptics load at runtime, so apps that never
    # rumble don't link them.
    def self.load_frameworks : Nil
      ObjC.load_framework("GameController")
      ObjC.load_framework("CoreHaptics")
    end

    def initialize
      GameControllerHaptics.load_frameworks
    end

    # Builds a retained `CHHapticPattern` with one continuous event of
    # *intensity* and *sharpness* (0 to 1) lasting *seconds*, or null.
    def self.pattern(intensity : Float32, sharpness : Float32, seconds : Float64) : Void*
      load_frameworks
      ObjC.autorelease do
        parameter = ->(id : Void*, value : Float32) do
          allocated = ObjC::Msg.send(ObjC.cls("CHHapticEventParameter"), ObjC.sel("alloc"))
          ObjC::Msg.send_ptr_float(allocated, ObjC.sel("initWithParameterID:value:"), id, value)
        end
        values = [parameter.call(ObjC.constant("CHHapticEventParameterIDHapticIntensity"), intensity.clamp(0_f32, 1_f32)),
                  parameter.call(ObjC.constant("CHHapticEventParameterIDHapticSharpness"), sharpness.clamp(0_f32, 1_f32))]
        event = ObjC::Msg.send_event(ObjC::Msg.send(ObjC.cls("CHHapticEvent"), ObjC.sel("alloc")),
          ObjC.sel("initWithEventType:parameters:relativeTime:duration:"),
          ObjC.constant("CHHapticEventTypeHapticContinuous"), ObjC.array(values), 0.0, seconds)
        values.each { |value| LibGarnetObjC.release(value) }
        return Pointer(Void).null if event.null?
        pattern = ObjC::Msg.send_ptr_ptr_ptr(ObjC::Msg.send(ObjC.cls("CHHapticPattern"), ObjC.sel("alloc")),
          ObjC.sel("initWithEvents:parameters:error:"), ObjC.array([event]), ObjC.array([] of Void*), Pointer(Void).null)
        LibGarnetObjC.release(event)
        pattern
      end
    end

    # Names of the connected `GCController`s, in GameController's order.
    def self.controller_names : Array(String)
      load_frameworks
      names = [] of String
      ObjC.autorelease do
        ObjC.each(ObjC::Msg.send(ObjC.cls("GCController"), ObjC.sel("controllers"))) do |controller|
          names << (ObjC.string(ObjC::Msg.send(controller, ObjC.sel("vendorName"))) || "")
        end
      end
      names
    end

    def refresh(joysticks : Array(Tuple(Int32, String, String))) : Nil
      ObjC.autorelease do
        controllers = [] of Void*
        names = [] of String
        ObjC.each(ObjC::Msg.send(ObjC.cls("GCController"), ObjC.sel("controllers"))) do |controller|
          controllers << controller
          names << (ObjC.string(ObjC::Msg.send(controller, ObjC.sel("vendorName"))) || "")
        end
        pairs = JoystickHaptics.match(joysticks.map { |(id, name, _)| {id, name} }, names)
        @pads.reject! do |id, pad|
          index = pairs[id]?
          next false if index && controllers[index] == pad.controller
          pad.close
          true
        end
        pairs.each do |id, index|
          @pads[id] ||= Pad.new(controllers[index])
        end
      end
    end

    def haptic_features(device : Int32) : Input::HapticFeatures
      @pads[device]?.try(&.features) || Input::HapticFeatures::None
    end

    def rumble(device : Int32, rumble : Input::Rumble) : Nil
      pad = @pads[device]? || return
      ObjC.autorelease { pad.play(rumble) }
    end

    def close : Nil
      ObjC.autorelease { @pads.each_value(&.close) }
      @pads.clear
    end
  end
end
