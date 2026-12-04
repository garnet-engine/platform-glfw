require "garnet-input"

module Garnet::Platform
  # Receives the pen samples a native pen hook (`CocoaPen`, `Win32Pen`)
  # reads from one GLFW window. `GLFWInput` is one; UI adapters that own a
  # window's callbacks, such as `Garnet::UI::GLFWInput`, are others.
  #
  # The hooks run as GLFW polls events, just before GLFW reports the matching
  # cursor move or button press, so a sink keeps the sample and attaches it
  # to the pointer events that follow.
  module PenSink
    # Records the pen sample of the native event about to reach GLFW (`nil`
    # for a mouse event) at window position *x*, *y* (screen points, top
    # left origin). GLFW drops a cursor move to its current position, so a
    # sink feeds a sample at the cursor's position as a zero-delta move;
    # *force* asks for the move regardless, for native events GLFW never
    # sees.
    abstract def pen_sample(info : Input::PointerInfo?, x : Float64? = nil, y : Float64? = nil, *, force : Bool = false) : Nil

    # Reports that the pen left the tablet's proximity.
    abstract def pen_left : Nil
  end

  # A native pen hook installed on a window (see `Platform.install_pen`).
  module PenHook
    # Removes the hook. Repeated calls have no effect.
    abstract def close : Nil
  end
end
