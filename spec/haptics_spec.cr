require "spec"
require "../src/garnet-platform-glfw/input"

private alias P = Garnet::Platform

describe P::JoystickHaptics do
  it "pairs joysticks with same-named controllers in order" do
    joysticks = [{3, "Xbox Wireless Controller"}, {0, "DualSense Wireless Controller"}, {1, "Xbox Wireless Controller"}, {5, "Generic"}]
    controllers = ["Xbox Wireless Controller", "DualSense Wireless Controller", "Xbox Wireless Controller"]
    P::JoystickHaptics.match(joysticks, controllers).should eq({0 => 1, 1 => 0, 3 => 2})
    P::JoystickHaptics.match([{0, "a"}], [] of String).should be_empty
  end

  it "converts strengths to 16-bit motor speeds" do
    P::JoystickHaptics.motor(0_f32).should eq(0_u16)
    P::JoystickHaptics.motor(0.5_f32).should eq(32768_u16)
    P::JoystickHaptics.motor(2_f32).should eq(65535_u16)
  end

  it "has a native backend on Windows and macOS only" do
    native = P::JoystickHaptics.native
    {% if flag?(:win32) || flag?(:darwin) %}
      native.should_not be_nil
    {% else %}
      native.should be_nil
    {% end %}
    native.try &.close
  end
end

{% if flag?(:win32) %}
  describe P::XInputHaptics do
    it "loads XInput and drives only joysticks with XInput GUIDs" do
      haptics = P::XInputHaptics.new
      haptics.available?.should be_true
      # CI runners have no controllers: no slot is connected, so nothing pairs.
      haptics.refresh([{0, "Xbox Controller", "78696e70757401000000000000000000"}, {1, "Wheel", "030000006d04000000000000"}])
      haptics.haptic_features(0).none?.should be_true
      haptics.haptic_features(1).none?.should be_true
      haptics.rumble(0, Garnet::Input::Rumble.clamped(1, 1, 1.second))
      haptics.close
      haptics.available?.should be_false
    end
  end
{% end %}

{% if flag?(:darwin) %}
  describe P::GameControllerHaptics do
    it "builds CoreHaptics patterns" do
      pattern = P::GameControllerHaptics.pattern(0.7_f32, 0.3_f32, 0.25)
      pattern.null?.should be_false
      duration = Proc(Void*, Void*, Float64).new(P::ObjC::Msg::SEND, Pointer(Void).null).call(pattern, P::ObjC.sel("duration"))
      duration.should be_close(0.25, 1e-6)
      LibGarnetObjC.release(pattern)
    end

    it "lists GameController pads and reports no features for unpaired joysticks" do
      haptics = P::GameControllerHaptics.new
      names = P::GameControllerHaptics.controller_names
      haptics.refresh([{0, "No Such Controller #{Random.rand}", ""}])
      haptics.haptic_features(0).none?.should be_true
      names.should be_a(Array(String))
      haptics.close
    end
  end
{% end %}

private class FakeOutput
  include Garnet::Input::HapticOutput
  getter played = [] of Tuple(Int32, Garnet::Input::Rumble)

  def haptic_features(device : Int32) : Garnet::Input::HapticFeatures
    Garnet::Input::HapticFeatures::Rumble
  end

  def rumble(device : Int32, rumble : Garnet::Input::Rumble) : Nil
    @played << {device, rumble}
  end
end

private class FakeSource < P::GamepadSource
  getter output = FakeOutput.new

  def poll(focused : Bool) : Tuple(Hash(Int32, Garnet::Input::GamepadSample), Array(Tuple(Int32, Garnet::Input::GamepadButton)))
    { {7 => Garnet::Input::GamepadSample::NEUTRAL}, [] of Tuple(Int32, Garnet::Input::GamepadButton) }
  end

  def close : Nil
  end

  def haptic_output : Garnet::Input::HapticOutput?
    @output
  end
end

describe P::GLFWInput do
  it "plays recorded rumble through the gamepad source after the frame" do
    GLFW.run do
      GLFW.window_hint(GLFW::WindowHint::ClientAPI, GLFW::ClientAPI::None)
      GLFW.window_hint(GLFW::WindowHint::Visible, false)
      window = GLFW::Window.new(64, 64)
      devices = Garnet::Input::Devices.new
      input = P::GLFWInput.new(window, devices, pen: false)
      source = FakeSource.new
      input.gamepad_source = source
      input.poll_gamepads
      devices.update
      start = Time.instant
      input.sync_haptics(start, focused: true)
      devices.gamepads[7].haptic_features.rumble?.should be_true
      devices.gamepads[7].rumble(0.5, 0.25, 100.milliseconds).should be_true
      input.sync_haptics(start, focused: true)
      source.output.played.should eq([{7, Garnet::Input::Rumble.new(0.5_f32, 0.25_f32, 0_f32, 0_f32, 100.milliseconds)}])
      input.sync_haptics(start + 150.milliseconds, focused: true)
      source.output.played.last.should eq({7, Garnet::Input::Rumble::NONE})
      devices.gamepads[7].rumble(1, 1, 1.second)
      input.sync_haptics(start + 200.milliseconds, focused: true)
      input.close
      source.output.played.last.should eq({7, Garnet::Input::Rumble::NONE})
      window.close
    end
  end
end
