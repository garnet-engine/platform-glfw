# Opens a hidden GLFW window, so it needs a window server. Not part of
# `scripts/check-composition unit`.
require "spec"
require "../src/garnet-platform-glfw/input"
require "../src/garnet-platform-glfw/display"

private def with_window(&)
  GLFW.run do
    GLFW.default_window_hints
    GLFW.window_hint(GLFW::WindowHint::Visible, false)
    GLFW.window_hint(GLFW::WindowHint::ClientAPI, GLFW::ClientAPI::None)
    window = GLFW::Window.new(400, 300, "garnet display spec")
    begin
      yield window
    ensure
      window.close
    end
  end
end

describe Garnet::Platform::GLFWInput do
  it "locks and releases the pointer from Devices#pointer_lock" do
    with_window do |window|
      devices = Garnet::Input::Devices.new
      input = Garnet::Platform::GLFWInput.new(window, devices)
      devices.mouse_move(10, 10)
      devices.update
      devices.pointer_lock = true
      input.sync_cursor
      input.pointer_locked?.should be_true
      window.input_mode(GLFW::InputMode::Cursor).should eq(GLFW::CursorMode::Disabled.value)
      # The jump to the locked position reports no delta; later moves do.
      devices.mouse_move(500, 500)
      devices.update
      devices.mouse.delta.x.should eq(0)
      devices.mouse_move(512, 495)
      devices.update
      {devices.mouse.dx, devices.mouse.dy}.should eq({12_f32, -5_f32})

      devices.pointer_lock = false
      input.sync_cursor
      input.pointer_locked?.should be_false
      window.input_mode(GLFW::InputMode::Cursor).should eq(GLFW::CursorMode::Normal.value)
      input.close
    end
  end
end

describe Garnet::Platform::GLFWDisplay do
  it "resizes windowed mode and sets size limits" do
    with_window do |window|
      display = Garnet::Platform::GLFWDisplay.new(window)
      display.min_size = {200, 150}
      display.apply(:windowed, 640, 480)
      window.size.should eq({640, 480})
      # Limits constrain the user's resizing; Cocoa doesn't apply them to
      # programmatic resizes, so only check that setting them succeeds.
      display.min_size = nil
      expect_raises(ArgumentError) { display.min_size = {0, 10} }
      expect_raises(ArgumentError) { display.apply(:windowed, 0, 10) }
      display.mode.windowed?.should be_true
    end
  end
end
