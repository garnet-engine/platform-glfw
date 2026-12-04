require "glfw"
require "garnet-input"
require "./pen/sink"
require "./pen/win32"
{% if flag?(:darwin) %}
  require "./pen/cocoa"
{% end %}

module Garnet::Platform
  # Installs the platform's native pen hook on *window*, feeding *sink*:
  # `CocoaPen` on macOS, `Win32Pen` on Windows. Returns `nil` where GLFW's
  # mouse is all there is (Linux, the web). Close the hook before the window.
  def self.install_pen(sink : PenSink, window : ::GLFW::Window) : PenHook?
    {% if flag?(:darwin) %}
      CocoaPen.new(sink, window)
    {% elsif flag?(:win32) %}
      Win32Pen.new(sink, window)
    {% else %}
      nil
    {% end %}
  end
end
