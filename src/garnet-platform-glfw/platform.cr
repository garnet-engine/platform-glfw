require "glfw"
require "garnet-platform"
require "./pen"
require "./gamepads"
{% if flag?(:darwin) %}
  require "./objc"
{% end %}

{% if flag?(:darwin) %}
  @[Link(framework: "QuartzCore")]
  @[Link(framework: "CoreGraphics")]
  lib LibGLFWMetalLayer
    struct CGSize
      width : Float64
      height : Float64
    end

    fun color_space_create = CGColorSpaceCreateWithName(name : Void*) : Void*
    fun color_space_release = CGColorSpaceRelease(space : Void*) : Void
  end
{% end %}

module Garnet::Platform
  # Implements the backend-neutral `Garnet::Platform::Window` contract on top
  # of GLFW 3.4, supporting OpenGL, Metal (`CAMetalLayer` on macOS), Vulkan,
  # and Direct3D 12 (`HWND` on Windows), plus tablet pens, file drops, cursors,
  # clipboard, and cross-thread event wakeups.
  class GLFWWindow < Window
    include PenSink

    MODIFIER_KEYS = {
      {::GLFW::Key::LeftShift, Garnet::Input::Modifiers::Shift},
      {::GLFW::Key::RightShift, Garnet::Input::Modifiers::Shift},
      {::GLFW::Key::LeftControl, Garnet::Input::Modifiers::Control},
      {::GLFW::Key::RightControl, Garnet::Input::Modifiers::Control},
      {::GLFW::Key::LeftAlt, Garnet::Input::Modifiers::Alt},
      {::GLFW::Key::RightAlt, Garnet::Input::Modifiers::Alt},
      {::GLFW::Key::LeftSuper, Garnet::Input::Modifiers::Super},
      {::GLFW::Key::RightSuper, Garnet::Input::Modifiers::Super},
    }

    getter window : ::GLFW::Window
    @events = Deque(WindowEvent).new
    @cursors = {} of Garnet::Input::Cursor => ::GLFW::Cursor
    @pen_hook : PenHook? = nil
    @pen : Garnet::Input::PointerInfo? = nil
    @raw_cursor : Tuple(Float64, Float64)? = nil
    @metal_layer : Void* = Pointer(Void).null
    @content_view : Void* = Pointer(Void).null
    @last_metal_size = {0, 0, 0.0}
    @has_gl : Bool
    @closed = false

    def initialize(@window : ::GLFW::Window, options : WindowOptions)
      @has_gl = options.graphics_api.open_gl?
      @base_cursor = @window.cursor
      install_callbacks
      @pen_hook = Platform.install_pen(self, @window)
      if options.graphics_api.metal?
        setup_metal_layer(options.vsync)
      elsif @has_gl
        @window.make_context_current
        ::GLFW.swap_interval(options.vsync ? 1 : 0)
      end
    end

    def host_kind : HostKind
      HostKind::GLFW
    end

    def poll_events(& : WindowEvent ->) : Bool
      return false if @closed
      ::GLFW.poll_events
      until @events.empty?
        yield @events.shift
      end
      if @window.should_close?
        yield WindowEvent.close_requested
        return false
      end
      !@window.closed?
    end

    def wait_events(timeout : Time::Span) : Nil
      return if @closed || !@events.empty?
      ::GLFW.wait_events(timeout.total_seconds)
    end

    def wake_events : Nil
      ::GLFW.post_empty_event unless @closed
    end

    def framebuffer_size : Tuple(Int32, Int32)
      return {0, 0} if @closed || @window.closed?
      @window.framebuffer_size
    end

    def logical_size : Tuple(Int32, Int32)
      return {0, 0} if @closed || @window.closed?
      @window.size
    end

    def focused? : Bool
      !@closed && !@window.closed? && @window.attribute(::GLFW::WindowHint::Focused) != 0
    end

    # Sample mapped controllers after poll_events on the window thread.
    def poll_gamepads(gamepads : Input::Gamepads) : Nil
      return if closed?
      GLFWGamepads.poll(gamepads, focused?)
    end

    def iconified? : Bool
      !@closed && !@window.closed? && @window.attribute(::GLFW::WindowHint::Iconified) != 0
    end

    def close_requested? : Bool
      @closed || @window.closed? || @window.should_close?
    end

    def close_requested=(close_requested : Bool)
      @window.should_close = close_requested unless @closed || @window.closed?
    end

    def closed? : Bool
      @closed || @window.closed? || @window.should_close?
    end

    def title=(title : String)
      @window.title = title unless @closed || @window.closed?
    end

    def visible=(visible : Bool)
      return if @closed || @window.closed?
      visible ? @window.show : @window.hide
    end

    def toggle_maximize : Nil
      return if @closed || @window.closed?
      if @window.attribute(::GLFW::WindowHint::Maximized) != 0
        @window.restore
      else
        @window.maximize
      end
    end

    def minimize : Nil
      return if @closed || @window.closed?
      @window.iconify
    end

    def cursor=(cursor : Garnet::Input::Cursor)
      return if @closed || @window.closed?
      if cursor.hidden?
        @window.set_input_mode(::GLFW::InputMode::Cursor, ::GLFW::CursorMode::Hidden)
        return
      end
      @window.set_input_mode(::GLFW::InputMode::Cursor, ::GLFW::CursorMode::Normal)
      @window.cursor = if cursor.arrow?
                         @base_cursor
                       else
                         @cursors[cursor] ||= ::GLFW::Cursor.new(map_cursor(cursor))
                       end
    end

    def clipboard : String?
      return if @closed || @window.closed?
      @window.clipboard
    rescue error : ::GLFW::Error
      raise error unless error.code == LibGLFW::FORMAT_UNAVAILABLE
      nil
    end

    def clipboard=(clipboard : String)
      @window.clipboard = clipboard unless @closed || @window.closed?
    end

    def query_modifiers : Garnet::Input::Modifiers
      return Garnet::Input::Modifiers::None if @closed || @window.closed?
      mods = Garnet::Input::Modifiers::None
      MODIFIER_KEYS.each { |(key, flag)| mods |= flag if @window.key(key).press? }
      mods
    end

    def pointer_lock=(locked : Bool) : Bool
      unless @closed || @window.closed?
        mode = locked ? ::GLFW::CursorMode::Disabled : ::GLFW::CursorMode::Normal
        @window.set_input_mode(::GLFW::InputMode::Cursor, mode)
      end
      locked
    end

    def native_handles : NativeHandles
      ns_win = {% if flag?(:darwin) %} @window.closed? ? Pointer(Void).null : @window.cocoa_window {% else %} Pointer(Void).null {% end %}
      hwnd = {% if flag?(:win32) %} @window.closed? ? Pointer(Void).null : @window.win32_window {% else %} Pointer(Void).null {% end %}
      vk_exts = begin
        ::GLFW.required_instance_extensions
      rescue
        [] of String
      end
      NativeHandles.new(
        ns_window: ns_win,
        ns_view: @content_view,
        metal_layer: @metal_layer,
        hwnd: hwnd,
        vulkan_extensions: vk_exts,
      )
    end

    def sync_metal_layer(width : Int32, height : Int32, scale : Float64) : Nil
      {% if flag?(:darwin) %}
        return if @closed || @metal_layer.null? || width <= 0 || height <= 0
        key = {width, height, scale}
        return if @last_metal_size == key
        @last_metal_size = key
        ObjC.autorelease do
          if scale > 0.0
            Proc(Void*, Void*, Float64, Nil).new(ObjC::Msg::SEND, Pointer(Void).null).call(
              @metal_layer, ObjC.sel("setContentsScale:"), scale
            )
          end
          size = LibGLFWMetalLayer::CGSize.new(width: width.to_f64, height: height.to_f64)
          Proc(Void*, Void*, LibGLFWMetalLayer::CGSize, Nil).new(ObjC::Msg::SEND, Pointer(Void).null).call(
            @metal_layer, ObjC.sel("setDrawableSize:"), size
          )
        end
      {% end %}
    end

    def make_gl_context_current : Nil
      raise UnsupportedError.new("GLFW window was not created with GraphicsAPI::OpenGL") unless @has_gl
      @window.make_context_current
    end

    def detach_gl_context : Nil
      ::GLFW.detach_context if @has_gl
    end

    def swap_gl_buffers : Nil
      raise UnsupportedError.new("GLFW window was not created with GraphicsAPI::OpenGL") unless @has_gl
      @window.swap_buffers
    end

    def gl_swap_interval=(interval : Int32) : Int32
      ::GLFW.swap_interval(interval) if @has_gl
      interval
    end

    def create_vulkan_surface(instance : Void*) : UInt64
      result = LibGLFW.create_window_surface(instance, @window.to_unsafe, nil, out surface)
      raise Error.new("glfwCreateWindowSurface failed (#{result})") unless result == 0
      surface
    end

    def pen_sample(info : Garnet::Input::PointerInfo?, x : Float64? = nil, y : Float64? = nil, *, force : Bool = false) : Nil
      return if @closed
      @pen = info
      return unless info && x && y
      return unless force || @raw_cursor == {x, y}
      @events << WindowEvent.mouse_move(x.to_f32, y.to_f32, 0_f32, 0_f32, info)
    end

    def pen_left : Nil
      return if @closed
      pen = @pen || return
      @pen = nil
      raw = @raw_cursor || return
      @events << WindowEvent.mouse_move(raw[0].to_f32, raw[1].to_f32, 0_f32, 0_f32,
        pen.copy_with(pressure: 0_f32, in_range: false))
    end

    def close : Nil
      return if @closed
      @closed = true
      @pen_hook.try &.close
      @pen_hook = nil
      detach_metal_layer
      unless @window.closed?
        clear_callbacks
        @window.cursor = @base_cursor
      end
      @cursors.each_value(&.close)
      @cursors.clear
      @window.close unless @window.closed?
    end

    private def install_callbacks : Nil
      install_pointer_callbacks
      install_keyboard_callbacks
      @window.on_focus { |focused| @events << WindowEvent.focus(focused) }
      @window.on_cursor_enter { |entered| @events << WindowEvent.cursor_enter(entered) }
      @window.on_drop do |paths|
        x, y = @window.cursor_position
        @events << WindowEvent.drop_files(paths, x.to_f32, y.to_f32)
      end
      @window.on_framebuffer_size(immediate: true) do |fb_w, fb_h|
        lw, lh = @window.size
        @events << WindowEvent.resize(lw, lh, fb_w, fb_h)
        dispatch_live_resize(from_size: true)
      end
      @window.on_refresh(immediate: true) do
        dispatch_live_resize(from_size: false)
      end
    end

    @live_resize : Proc(Nil)? = nil
    @in_live_resize = false
    @last_live_fb : Tuple(Int32, Int32)? = nil

    def on_live_resize(&block : -> Nil) : Nil
      @live_resize = block
    end

    def clear_live_resize : Nil
      @live_resize = nil
      @last_live_fb = nil
    end

    private def dispatch_live_resize(*, from_size : Bool) : Nil
      cb = @live_resize
      return unless cb
      return if @in_live_resize || closed?
      fb = @window.framebuffer_size
      return if !from_size && @last_live_fb == fb
      @last_live_fb = fb
      @in_live_resize = true
      begin
        cb.call
      ensure
        @in_live_resize = false
      end
    end

    private def install_pointer_callbacks : Nil
      @window.on_cursor_position do |x, y|
        prev = @raw_cursor || {x, y}
        @raw_cursor = {x, y}
        @events << WindowEvent.mouse_move(x.to_f32, y.to_f32, (x - prev[0]).to_f32, (y - prev[1]).to_f32,
          @pen || Garnet::Input::PointerInfo::MOUSE)
      end
      @window.on_mouse_button do |button, action, mods|
        next if action.repeat?
        if routed = Garnet::Input::MouseButton.from_value?(button.value)
          x, y = @window.cursor_position
          @raw_cursor = {x, y}
          @events << WindowEvent.mouse_button(routed, action.press?, x.to_f32, y.to_f32,
            Garnet::Input::Modifiers.new(mods.value), @pen || Garnet::Input::PointerInfo::MOUSE)
        end
      end
      @window.on_scroll do |horizontal, vertical|
        x, y = @window.cursor_position
        @events << WindowEvent.mouse_scroll(x.to_f32, y.to_f32, horizontal.to_f32, vertical.to_f32)
      end
    end

    private def install_keyboard_callbacks : Nil
      @window.on_char do |character|
        next if character.ord < 32 || character.ord == 127
        @events << WindowEvent.text(character.to_s)
      end
      @window.on_key do |key, _scancode, action, mods|
        tr = if action.release?
               Garnet::Input::Transition::Release
             elsif action.press?
               Garnet::Input::Transition::Press
             else
               Garnet::Input::Transition::Repeat
             end
        neutral = Garnet::Input::Key.from_value?(key.value) || Garnet::Input::Key::Unknown
        @events << WindowEvent.key(neutral, tr, Garnet::Input::Modifiers.new(mods.value))
      end
    end

    private def clear_callbacks : Nil
      @window.clear_key_callback
      @window.clear_char_callback
      @window.clear_cursor_enter_callback
      @window.clear_focus_callback
      @window.clear_scroll_callback
      @window.clear_mouse_button_callback
      @window.clear_cursor_position_callback
      @window.clear_drop_callback
      @window.clear_framebuffer_size_callback
      @window.clear_refresh_callback
      @live_resize = nil
    end

    private def map_cursor(cursor : Garnet::Input::Cursor) : ::GLFW::CursorShape
      case cursor
      in .arrow?, .hidden?   then ::GLFW::CursorShape::Arrow
      in .hand?              then ::GLFW::CursorShape::PointingHand
      in .text?              then ::GLFW::CursorShape::Ibeam
      in .crosshair?         then ::GLFW::CursorShape::Crosshair
      in .resize_horizontal? then ::GLFW::CursorShape::ResizeEw
      in .resize_vertical?   then ::GLFW::CursorShape::ResizeNs
      in .move?              then ::GLFW::CursorShape::ResizeAll
      in .forbidden?         then ::GLFW::CursorShape::NotAllowed
      end
    end

    private def setup_metal_layer(vsync : Bool) : Nil
      {% if flag?(:darwin) %}
        ObjC.autorelease do
          ObjC.load_framework("QuartzCore")
          layer_cls = ObjC.cls("CAMetalLayer")
          raise Error.new("CAMetalLayer class unavailable") if layer_cls.null?
          raw = ObjC::Msg.send(layer_cls, ObjC.sel("layer"))
          raise Error.new("Failed to create CAMetalLayer") if raw.null?
          @metal_layer = LibGarnetObjC.retain(raw)

          # MTLPixelFormatBGRA8Unorm_sRGB = 81
          Proc(Void*, Void*, UInt64, Nil).new(ObjC::Msg::SEND, Pointer(Void).null).call(
            @metal_layer, ObjC.sel("setPixelFormat:"), 81_u64
          )
          Proc(Void*, Void*, Bool, Nil).new(ObjC::Msg::SEND, Pointer(Void).null).call(
            @metal_layer, ObjC.sel("setFramebufferOnly:"), true
          )
          Proc(Void*, Void*, Bool, Nil).new(ObjC::Msg::SEND, Pointer(Void).null).call(
            @metal_layer, ObjC.sel("setOpaque:"), true
          )
          Proc(Void*, Void*, Bool, Nil).new(ObjC::Msg::SEND, Pointer(Void).null).call(
            @metal_layer, ObjC.sel("setDisplaySyncEnabled:"), vsync
          )
          srgb_name = ObjC.constant("kCGColorSpaceSRGB")
          unless srgb_name.null?
            cs = LibGLFWMetalLayer.color_space_create(srgb_name)
            unless cs.null?
              Proc(Void*, Void*, Void*, Nil).new(ObjC::Msg::SEND, Pointer(Void).null).call(
                @metal_layer, ObjC.sel("setColorspace:"), cs
              )
              LibGLFWMetalLayer.color_space_release(cs)
            end
          end

          ns_window = @window.cocoa_window
          @content_view = ObjC::Msg.send(ns_window, ObjC.sel("contentView"))
          raise Error.new("NSWindow has no contentView") if @content_view.null?
          Proc(Void*, Void*, Bool, Nil).new(ObjC::Msg::SEND, Pointer(Void).null).call(
            @content_view, ObjC.sel("setWantsLayer:"), true
          )
          Proc(Void*, Void*, Void*, Nil).new(ObjC::Msg::SEND, Pointer(Void).null).call(
            @content_view, ObjC.sel("setLayer:"), @metal_layer
          )
        end
        fb_w, fb_h = framebuffer_size
        sync_metal_layer(fb_w, fb_h, content_scale[0].to_f64)
      {% else %}
        raise UnsupportedError.new("Metal surfaces require macOS")
      {% end %}
    end

    private def detach_metal_layer : Nil
      {% if flag?(:darwin) %}
        return if @metal_layer.null? && @content_view.null?
        ObjC.autorelease do
          unless @content_view.null? || @window.closed?
            Proc(Void*, Void*, Void*, Nil).new(ObjC::Msg::SEND, Pointer(Void).null).call(
              @content_view, ObjC.sel("setLayer:"), Pointer(Void).null
            )
          end
          unless @metal_layer.null?
            LibGarnetObjC.release(@metal_layer)
            @metal_layer = Pointer(Void).null
          end
        end
        @content_view = Pointer(Void).null
      {% end %}
    end
  end

  # Scoped `WindowHost` opening a `GLFWWindow` implementing `garnet-platform`.
  class GLFWPlatformHost
    include WindowHost

    def self.open(options : WindowOptions, & : GLFWWindow ->)
      ::GLFW.run do
        ::GLFW.default_window_hints
        if options.graphics_api.open_gl?
          ::GLFW.window_hint(::GLFW::WindowHint::ContextVersionMajor, 3)
          ::GLFW.window_hint(::GLFW::WindowHint::ContextVersionMinor, 3)
          ::GLFW.window_hint(::GLFW::WindowHint::OpenGLProfile, ::GLFW::OpenGLProfile::Core)
          {% if flag?(:darwin) %}
            ::GLFW.window_hint(::GLFW::WindowHint::OpenGLForwardCompat, true)
          {% end %}
        else
          ::GLFW.window_hint(::GLFW::WindowHint::ClientAPI, ::GLFW::ClientAPI::None)
        end
        ::GLFW.window_hint(::GLFW::WindowHint::Visible, options.visible)
        ::GLFW.window_hint(::GLFW::WindowHint::Resizable, options.resizable)
        glfw_window = ::GLFW::Window.new(options.width, options.height, options.title)
        window = GLFWWindow.new(glfw_window, options)
        begin
          yield window
        ensure
          window.close
        end
      end
    end

    def open(options : WindowOptions, & : Window ->)
      GLFWPlatformHost.open(options) { |window| yield window }
    end
  end
end
