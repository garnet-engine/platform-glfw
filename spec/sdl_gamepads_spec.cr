require "spec"
require "../src/garnet-platform-glfw/sdl_gamepads"

lib LibSDLVirtual
  struct Descriptor
    version : UInt32
    type : UInt16
    padding : UInt16
    vendor : UInt16
    product : UInt16
    axes : UInt16
    buttons : UInt16
    balls : UInt16
    hats : UInt16
    touchpads : UInt16
    sensors : UInt16
    padding2 : StaticArray(UInt16, 2)
    button_mask : UInt32
    axis_mask : UInt32
    name : UInt8*
    callbacks : StaticArray(Void*, 11)
  end

  fun attach = SDL_AttachVirtualJoystick(desc : Descriptor*) : UInt32
  fun detach = SDL_DetachVirtualJoystick(id : UInt32) : Bool
  fun open_joystick = SDL_OpenJoystick(id : UInt32) : Void*
  fun close_joystick = SDL_CloseJoystick(joystick : Void*) : Void
  fun set_button = SDL_SetJoystickVirtualButton(joystick : Void*, button : Int32, down : Bool) : Bool
  fun set_axis = SDL_SetJoystickVirtualAxis(joystick : Void*, axis : Int32, value : Int16) : Bool
  fun update = SDL_UpdateJoysticks : Void
end

it "forwards SDL Start presses in event order, regardless of device discovery order" do
  input = Garnet::Platform::SDLGamepads.new
  pads = Garnet::Input::Gamepads(Garnet::Input::Gamepad).new
  ids = [] of UInt32
  sticks = [] of Void*
  2.times do
    desc = LibSDLVirtual::Descriptor.new
    desc.version = sizeof(LibSDLVirtual::Descriptor).to_u32
    desc.type = 1_u16 # SDL_JOYSTICK_TYPE_GAMEPAD
    desc.buttons = 15_u16
    desc.axes = 6_u16
    ids << LibSDLVirtual.attach(pointerof(desc))
    ids.last.should be > 0_u32
    sticks << LibSDLVirtual.open_joystick(ids.last)
    sticks.last.null?.should be_false
  end
  input.poll(pads, focused: true).should be_empty
  sticks.reverse_each do |stick|
    LibSDLVirtual.set_button(stick, 6, true).should be_true # SDL_GAMEPAD_BUTTON_START
    LibSDLVirtual.update
  end
  input.poll(pads, focused: true).should eq(ids.reverse.map(&.to_i))
  ids.each { |id| pads[id.to_i].pressed?(Garnet::Input::GamepadButton::Start).should be_true }
  LibSDLVirtual.set_axis(sticks.first, 3, 32767_i16).should be_true # SDL_GAMEPAD_AXIS_RIGHTY
  LibSDLVirtual.set_axis(sticks.last, 3, -32768_i16).should be_true
  input.poll(pads, focused: true).should be_empty
  pads[ids.first.to_i].look.should eq({0.0, -1.0})
  pads[ids.last.to_i].look.should eq({0.0, 1.0})
ensure
  sticks.try &.each { |stick| LibSDLVirtual.close_joystick(stick) unless stick.null? }
  ids.try &.each { |id| LibSDLVirtual.detach(id) unless id.zero? }
  input.try &.close
end

it "reports every button press in event order and becomes GLFWInput's gamepad source" do
  Garnet::Platform::GLFWInput.default_gamepad_source.should_not be_nil
  input = Garnet::Platform::SDLGamepads.new
  desc = LibSDLVirtual::Descriptor.new
  desc.version = sizeof(LibSDLVirtual::Descriptor).to_u32
  desc.type = 1_u16
  desc.buttons = 15_u16
  desc.axes = 6_u16
  id = LibSDLVirtual.attach(pointerof(desc))
  stick = LibSDLVirtual.open_joystick(id)
  input.poll(true)[1].should be_empty
  # A complete tap of B, then A held: both arrive, in order.
  LibSDLVirtual.set_button(stick, 1, true)
  LibSDLVirtual.update
  LibSDLVirtual.set_button(stick, 1, false)
  LibSDLVirtual.update
  LibSDLVirtual.set_button(stick, 0, true)
  LibSDLVirtual.update
  samples, presses = input.poll(true)
  presses.should eq([{id.to_i, Garnet::Input::GamepadButton::B}, {id.to_i, Garnet::Input::GamepadButton::A}])
  samples[id.to_i].buttons.should eq(1_u16)
  # Presses while unfocused are dropped.
  LibSDLVirtual.set_button(stick, 2, true)
  LibSDLVirtual.update
  input.poll(false)[1].should be_empty
ensure
  LibSDLVirtual.close_joystick(stick) if stick && !stick.null?
  LibSDLVirtual.detach(id) if id && !id.zero?
  input.try &.close
end

# Motor levels and LED colors a virtual pad's callbacks received.
private class RumbleLog
  getter body = [] of Tuple(UInt16, UInt16)
  getter triggers = [] of Tuple(UInt16, UInt16)
  getter leds = [] of Tuple(UInt8, UInt8, UInt8)
end

it "rumbles SDL pads, triggers included, sets LEDs, and detects DeviceKind metadata" do
  log = RumbleLog.new
  input = Garnet::Platform::SDLGamepads.new
  input.haptic_output.should be(input)
  desc = LibSDLVirtual::Descriptor.new
  desc.version = sizeof(LibSDLVirtual::Descriptor).to_u32
  desc.type = 1_u16
  desc.vendor = 0x054C_u16 # Sony PlayStation
  desc.product = 0x0CE6_u16
  desc.buttons = 15_u16
  desc.axes = 6_u16
  desc.callbacks[2] = Box.box(log) # userdata
  desc.callbacks[5] = ->(data : Void*, low : UInt16, high : UInt16) {
    Box(RumbleLog).unbox(data).body << {low, high}
    true
  }.pointer
  desc.callbacks[6] = ->(data : Void*, left : UInt16, right : UInt16) {
    Box(RumbleLog).unbox(data).triggers << {left, right}
    true
  }.pointer
  desc.callbacks[7] = ->(data : Void*, red : UInt8, green : UInt8, blue : UInt8) {
    Box(RumbleLog).unbox(data).leds << {red, green, blue}
    true
  }.pointer
  id = LibSDLVirtual.attach(pointerof(desc))
  input.poll(true)
  device = id.to_i
  expected_features = Garnet::Input::HapticFeatures::Rumble |
                      Garnet::Input::HapticFeatures::TriggerRumble |
                      Garnet::Input::HapticFeatures::LED
  input.haptic_features(device).should eq(expected_features)
  input.haptic_features(device + 1000).none?.should be_true

  info = input.gamepad_info?(device)
  info.should_not be_nil
  info.try(&.kind).should eq(Garnet::Input::DeviceKind::PlayStation)
  info.try(&.has_led).should be_true

  devices = Garnet::Input::Devices.new
  input.sync_metadata(devices)
  devices.gamepad_info?(device).try(&.kind).should eq(Garnet::Input::DeviceKind::PlayStation)

  driver = Garnet::Input::HapticsDriver.new(input)
  driver.sync(devices.haptics, [device])
  devices.haptics.rumble(device, 1, 0.5, 200.milliseconds, right_trigger: 0.25).should be_true
  devices.haptics.set_led(device, 30_u8, 120_u8, 255_u8).should be_true
  driver.sync(devices.haptics, [device])
  log.body.last.should eq({65535_u16, 32768_u16})
  log.triggers.last.should eq({0_u16, 16384_u16})
  log.leds.last.should eq({30_u8, 120_u8, 255_u8})
  devices.haptics.stop(device)
  driver.sync(devices.haptics, [device])
  log.body.last.should eq({0_u16, 0_u16})
  log.triggers.last.should eq({0_u16, 0_u16})
ensure
  LibSDLVirtual.detach(id) if id && !id.zero?
  input.try &.close
end
