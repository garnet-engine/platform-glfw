require "glfw"

module Garnet::Platform
  # Applies a window mode, size and size limits to a GLFW window, for any
  # GLFW backend (OpenGL or Vulkan). Use on the GLFW session thread.
  #
  # - `Windowed`: a decorated window of the requested size, back where it
  #   was before it went full screen.
  # - `Fullscreen`: exclusive full screen on the chosen monitor, at the
  #   video mode closest to the requested full-screen size, or at its current
  #   mode (no display mode switch) without one.
  # - `Borderless`: an undecorated window covering the chosen monitor.
  class GLFWDisplay
    enum Mode
      Windowed
      Fullscreen
      Borderless
    end

    # The mode last applied.
    getter mode = Mode::Windowed
    # Windowed placement to restore when leaving full screen or borderless.
    @restore : Tuple(Int32, Int32)? = nil

    def initialize(@window : ::GLFW::Window)
    end

    # Applies *mode*. *width* and *height* (screen points) size the windowed
    # mode. A positive *monitor* indexes `GLFW.monitors`; 0 (or an index out
    # of range) means the monitor showing the window, else the primary one.
    #
    # *fullscreen_size* picks the closest video mode for `Fullscreen`.
    def apply(mode : Mode, width : Int32, height : Int32, monitor : Int32 = 0, *,
              fullscreen_size : Tuple(Int32, Int32)? = nil) : Nil
      raise ArgumentError.new("Window size must be positive") unless width > 0 && height > 0
      @restore = @window.position if @mode.windowed? && !mode.windowed?
      case mode
      in .windowed?
        @window.set_attribute(::GLFW::WindowHint::Decorated, true)
        x, y = @restore || @window.position
        if @window.monitor || !@mode.windowed?
          @window.set_monitor(nil, x, y, width, height)
        elsif @window.size != {width, height}
          @window.size = {width, height}
        end
        @restore = nil
      in .fullscreen?
        screen = target(monitor) || return
        video = screen.video_mode
        if wanted = fullscreen_size
          video = screen.video_modes.min_by? do |candidate|
            ({(candidate.width - wanted[0]).abs + (candidate.height - wanted[1]).abs, -candidate.refresh_rate}).as(Tuple(Int32, Int32))
          end || video
        end
        unless @window.monitor && @window.size == {video.width, video.height}
          @window.set_monitor(screen, 0, 0, video.width, video.height, video.refresh_rate)
        end
      in .borderless?
        screen = target(monitor) || return
        @window.set_monitor(nil, 0, 0, width, height) if @window.monitor
        @window.set_attribute(::GLFW::WindowHint::Decorated, false)
        x, y = screen.position
        video = screen.video_mode
        @window.position = {x, y}
        @window.size = {video.width, video.height}
      end
      @mode = mode
    end

    # Sets the smallest size (screen points) the user can resize the window
    # to, or removes the limit with `nil`.
    def min_size=(size : Tuple(Int32, Int32)?) : Tuple(Int32, Int32)?
      if size
        raise ArgumentError.new("Minimum window size must be positive") unless size[0] > 0 && size[1] > 0
        @window.size_limits(size[0], size[1], LibGLFW::DONT_CARE, LibGLFW::DONT_CARE)
      else
        @window.size_limits(LibGLFW::DONT_CARE, LibGLFW::DONT_CARE, LibGLFW::DONT_CARE, LibGLFW::DONT_CARE)
      end
      size
    end

    # The monitor at *index*, else the one showing most of the window, else
    # the primary monitor; `nil` when GLFW reports none.
    private def target(index : Int32) : ::GLFW::Monitor?
      monitors = ::GLFW.monitors
      return monitors[index] if 0 < index < monitors.size
      if current = @window.monitor
        return current
      end
      x, y = @window.position
      w, h = @window.size
      monitors.find do |screen|
        left, top, width, height = screen.workarea
        left <= x + w // 2 < left + width && top <= y + h // 2 < top + height
      end || ::GLFW.primary_monitor
    end
  end
end
