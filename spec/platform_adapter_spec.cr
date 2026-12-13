require "spec"
require "../src/garnet-platform-glfw/platform"

describe Garnet::Platform::GLFWPlatformHost do
  it "opens a GLFWWindow implementing Garnet::Platform::Window" do
    options = Garnet::Platform::WindowOptions.new(
      width: 200, height: 140, title: "GLFW Platform Spec", visible: false,
      graphics_api: Garnet::Platform::GraphicsAPI::None,
    )
    Garnet::Platform::GLFWPlatformHost.open(options) do |window|
      window.host_kind.should eq Garnet::Platform::HostKind::GLFW
      window.on_live_resize { window.framebuffer_size }
      window.clear_live_resize
      window.clear_live_resize
      window.closed?.should be_false
      window.logical_size.should eq({200, 140})
      window.closed?.should be_false
      window.cursor = Garnet::Input::Cursor::Hand
      window.cursor = Garnet::Input::Cursor::Arrow
      window.wake_events
      window.poll_events.should be_true
      window.close_requested = true
      window.closed?.should be_true
    end
  end

  {% if flag?(:darwin) %}
    it "attaches a CAMetalLayer when opened with GraphicsAPI::Metal on macOS" do
      options = Garnet::Platform::WindowOptions.new(
        width: 160, height: 120, title: "GLFW Metal Spec", visible: false,
        graphics_api: Garnet::Platform::GraphicsAPI::Metal,
      )
      Garnet::Platform::GLFWPlatformHost.open(options) do |window|
        handles = window.native_handles
        handles.metal_layer.null?.should be_false
        handles.ns_window.null?.should be_false
        fb_w, fb_h = window.framebuffer_size
        window.sync_metal_layer(fb_w, fb_h, window.content_scale[0].to_f64)
      end
    end
  {% end %}
end
