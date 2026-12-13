require "glfw"
require "gl"
require "garnet-input"
require "./garnet-platform-glfw/input"
require "./garnet-platform-glfw/display"

module Garnet::Platform
  # Garnet's OpenGL 3.3 policy; GLFW itself lives in the independent glfw shard.
  class GLFWHost
    getter window : ::GLFW::Window

    # Yields a host with a current OpenGL 3.3 core context and swap interval one.
    #
    # It installs GLFW's `glfwGetProcAddress` as the `GL.load` resolver while
    # the context is current, which Windows needs for every command newer than
    # OpenGL 1.1.
    #
    # The host owns its window and closes it when the block exits.
    def self.open(width : Int32, height : Int32, title : String, visible = true, &)
      ::GLFW.run do
        ::GLFW.default_window_hints
        ::GLFW.window_hint(::GLFW::WindowHint::ContextVersionMajor, 3)
        ::GLFW.window_hint(::GLFW::WindowHint::ContextVersionMinor, 3)
        ::GLFW.window_hint(::GLFW::WindowHint::OpenGLProfile, ::GLFW::OpenGLProfile::Core)
        ::GLFW.window_hint(::GLFW::WindowHint::OpenGLForwardCompat, true)
        ::GLFW.window_hint(::GLFW::WindowHint::Visible, visible)
        window = ::GLFW::Window.new(width, height, title)
        host = new(window)
        window.make_context_current
        ::GLFW.swap_interval(1)
        {% unless flag?(:wasm32) %}
          # Windows' opengl32.dll exports only OpenGL 1.1, so newer commands
          # resolve through the context's loader; elsewhere this only serves
          # `GL.proc_address`.
          ::GL.load { |name| ::GLFW.proc_address(name).pointer }
        {% end %}
        begin
          ::GL::Context.open { yield host }
        ensure
          host.close
        end
      end
    end

    @in_live_resize = false
    @live_resize : Proc(Nil)? = nil
    @last_live_fb : Tuple(Int32, Int32)? = nil

    private def initialize(@window)
    end

    # Registers a callback invoked synchronously during OS modal live-resize /
    # window-refresh loops (macOS AppKit / Win32 drag-resizing) so UI and scene
    # layout can recompute and present continuously while dragging a window edge.
    def on_live_resize(&block : -> Nil) : Nil
      @live_resize = block
      fire = ->(from_size : Bool) do
        return if @in_live_resize || closed?
        fb = window.framebuffer_size
        # Avoid double-rendering when macOS fires framebuffer_size followed immediately by refresh for the same dimensions
        return if !from_size && @last_live_fb == fb
        @last_live_fb = fb
        @in_live_resize = true
        {% if flag?(:darwin) %}
          # Avoid stalling AppKit's modal resize transaction on vsync wait
          ::GLFW.swap_interval(0)
        {% end %}
        begin
          @live_resize.try &.call
        ensure
          {% if flag?(:darwin) %}
            ::GLFW.swap_interval(1)
          {% end %}
          @in_live_resize = false
        end
      end
      window.on_framebuffer_size(immediate: true) { |_w, _h| fire.call(true) }
      window.on_refresh(immediate: true) { fire.call(false) }
    end

    # Clears any live-resize callback registered with `#on_live_resize`.
    def clear_live_resize : Nil
      @live_resize = nil
      @last_live_fb = nil
      return if window.closed?
      window.clear_refresh_callback
      window.clear_framebuffer_size_callback
    end

    {% if flag?(:wasm32) %}
      # Emscripten's GLFW never reports focus, so the web runtime asks the page.
      lib LibGarnetWebFocus
        fun focused = garnet_web_focused : Int32
      end

      @on_focus : (Bool -> Nil)?
      @was_focused : Bool? = nil
    {% end %}

    # True when the native window owns keyboard and pointer input. In a
    # browser, when the page has focus.
    def focused? : Bool
      {% if flag?(:wasm32) %}
        LibGarnetWebFocus.focused != 0
      {% else %}
        window.attribute(::GLFW::WindowHint::Focused) != 0
      {% end %}
    end

    {% if flag?(:wasm32) %}
      # Registers the handler for page focus changes; it fires from
      # `#poll_events` when the page gains or loses focus.
      def on_focus(&block : Bool -> Nil) : Nil
        @on_focus = block
      end
    {% else %}
      # Registers the handler for native keyboard and pointer focus changes.
      def on_focus(&block : Bool -> Nil) : Nil
        window.on_focus(&block)
      end
    {% end %}

    # Polls standard-mapped native pads. Prefer `Platform::GLFWInput`, which
    # feeds `Input::Devices` for the engine input plugin. and applies the host focus state.
    def poll_gamepads(pads : Input::Gamepads(T)) : Nil forall T
      samples = {} of Int32 => Input::GamepadSample
      generations = {} of Int32 => UInt64
      session = ::GLFW.session
      (0..LibGLFW::JOYSTICK_LAST).each do |id|
        if state = ::GLFW::Joystick.new(id).gamepad_state
          samples[id] = self.class.gamepad_sample(state)
          generations[id] = session.joystick_generation(id)
        end
      end
      pads.poll(samples, focused: focused?, generations: generations)
    end

    # Converts a mapped native snapshot to the backend-independent input layout.
    def self.gamepad_sample(state : ::GLFW::GamepadState) : Input::GamepadSample
      Input::GamepadSample.mapped(state.buttons, state.axes)
    end

    # Framebuffer size in pixels.
    def framebuffer_size : Tuple(Int32, Int32)
      window.framebuffer_size
    end

    # Window size in screen points (logical units).
    def logical_size : Tuple(Int32, Int32)
      window.size
    end

    # Framebuffer pixels per logical unit on each axis.
    def content_scale : Tuple(Float32, Float32)
      width, height = logical_size
      pixels_x, pixels_y = framebuffer_size
      {width > 0 ? pixels_x / width.to_f32 : 1_f32, height > 0 ? pixels_y / height.to_f32 : 1_f32}
    end

    # Reports whether the window is minimised.
    def iconified? : Bool
      window.attribute(::GLFW::WindowHint::Iconified) != 0
    end

    # Reports whether the window was closed or asked to close.
    def closed? : Bool
      window.closed? || window.should_close?
    end

    # Processes pending events and returns `true` while the window stays open.
    def poll_events : Bool
      ::GLFW.poll_events
      {% if flag?(:wasm32) %}
        focused = focused?
        if (was = @was_focused).nil?
          @was_focused = focused
        elsif was != focused
          @was_focused = focused
          @on_focus.try &.call(focused)
        end
      {% end %}
      !closed?
    end

    # Blocks for up to *timeout* waiting for events.
    def wait_events(timeout : Time::Span) : Nil
      ::GLFW.wait_events(timeout.total_seconds)
    end

    # Presents the back buffer.
    def swap_buffers
      window.swap_buffers
    end

    # Closes the window. Repeated calls have no effect.
    def close
      return if window.closed?
      clear_live_resize
      ::GLFW.detach_context
      window.close
    end
  end
end
