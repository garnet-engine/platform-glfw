require "glfw"
require "garnet-input"

module Garnet::Platform
  # Shared by the standalone OpenGL host and the platform window. Both own
  # the GLFW session, so they can sample without installing input callbacks.
  module GLFWGamepads
    def self.poll(pads : Input::Gamepads, focused : Bool) : Nil
      samples = {} of Int32 => Input::GamepadSample
      generations = {} of Int32 => UInt64
      session = ::GLFW.session
      (0..LibGLFW::JOYSTICK_LAST).each do |id|
        if state = ::GLFW::Joystick.new(id).gamepad_state
          samples[id] = Input::GamepadSample.mapped(state.buttons, state.axes)
          generations[id] = session.joystick_generation(id)
        end
      end
      pads.poll(samples, focused: focused, generations: generations)
    end
  end
end
