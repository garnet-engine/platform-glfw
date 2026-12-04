require "spec"
require "../src/garnet-platform-glfw/input"

private alias P = Garnet::Platform
private alias I = Garnet::Input

private def with_input(pen : Bool = false, &)
  GLFW.run do
    GLFW.window_hint(GLFW::WindowHint::ClientAPI, GLFW::ClientAPI::None)
    GLFW.window_hint(GLFW::WindowHint::Visible, false)
    window = GLFW::Window.new(200, 100)
    devices = I::Devices.new
    input = P::GLFWInput.new(window, devices, pen: pen)
    begin
      yield window, devices, input
    ensure
      input.close
      window.close
    end
  end
end

private def moves(devices : I::Devices) : Array(I::MouseMoveEvent)
  list = [] of I::MouseMoveEvent
  devices.update { |event| list << event if event.is_a?(I::MouseMoveEvent) }
  list
end

describe P::Win32Pen do
  it "maps POINTER_PEN_INFO to pointer info" do
    pen = LibWinPen::PenInfo.new
    pen.pointer_info.pointer_flags = 0x2_u32 | 0x4_u32 # in range, in contact
    pen.pen_mask = 0x1_u32 | 0x4_u32 | 0x8_u32
    pen.pressure = 512_u32
    pen.tilt_x = 30
    pen.tilt_y = -15
    P::Win32Pen.info(pen).should eq(I::PointerInfo.pen(0.5, 30, -15))
    pen.pen_flags = 0x4_u32 # eraser
    P::Win32Pen.info(pen).type.eraser?.should be_true
    pen.pointer_info.pointer_flags = 0x2_u32 # hovering: no pressure
    P::Win32Pen.info(pen).pressure.should eq(0_f32)
    pen.pointer_info.pointer_flags = 0x4_u32
    pen.pen_mask = 0_u32 # no pressure sensor: full pressure in contact, no tilt
    P::Win32Pen.info(pen).should eq(I::PointerInfo.pen(1, eraser: true, in_range: false))
  end

  it "recognizes pen-promoted mouse messages" do
    P::Win32Pen.pen_promoted?(0xFF515701_i64).should be_true
    P::Win32Pen.pen_promoted?(0xFF515781_i64).should be_false # touch
    P::Win32Pen.pen_promoted?(0_i64).should be_false
  end
end

describe P::GLFWInput do
  it "feeds pen samples as moves where GLFW would drop them, and pen exits as out-of-range moves" do
    with_input do |_, devices, input|
      input.pointer_info.should eq(I::PointerInfo::MOUSE)
      pen = I::PointerInfo.pen(0.5, 10, 0)
      # Off GLFW's cursor position, GLFW reports the move itself.
      input.pen_sample(pen, 20.0, 30.0)
      moves(devices).should be_empty
      input.pointer_info.should eq(pen)
      # A forced sample (a pure tablet event) is fed directly.
      input.pen_sample(pen.copy_with(pressure: 0.8_f32), 20.0, 30.0, force: true)
      fed = moves(devices)
      fed.size.should eq(1)
      fed[0].pointer.pressure.should eq(0.8_f32)
      {fed[0].x, fed[0].y}.should eq({20_f32, 30_f32})
      input.pen_left
      input.pointer_info.should eq(I::PointerInfo::MOUSE)
      input.pen_sample(nil)
      input.pointer_info.should eq(I::PointerInfo::MOUSE)
    end
  end
end

{% if flag?(:darwin) %}
  @[Link(framework: "CoreGraphics")]
  @[Link(framework: "CoreFoundation")]
  lib LibTablet
    fun create_mouse = CGEventCreateMouseEvent(source : Void*, type : UInt32, x : Float64, y : Float64, button : UInt32) : Void*
    fun create = CGEventCreate(source : Void*) : Void*
    fun set_type = CGEventSetType(event : Void*, type : UInt32)
    fun set_int = CGEventSetIntegerValueField(event : Void*, field : UInt32, value : Int64)
    fun set_double = CGEventSetDoubleValueField(event : Void*, field : UInt32, value : Float64)
    fun release = CFRelease(object : Void*)
  end

  private def ns_event(cg : Void*) : Void*
    P::ObjC::Msg.send_ptr(P::ObjC.cls("NSEvent"), P::ObjC.sel("eventWithCGEvent:"), cg)
  ensure
    LibTablet.release(cg)
  end

  # A tablet sample as a Wacom driver posts it (no window: synthetic).
  private def tablet(type : UInt32, x : Float64, y : Float64, pressure : Float64, tilt_x : Float64, tilt_y : Float64) : Void*
    cg = LibTablet.create_mouse(nil, type == 23 ? 5_u32 : type, x, y, 0_u32)
    LibTablet.set_type(cg, type)
    LibTablet.set_int(cg, 7, 1) # tablet-point subtype
    LibTablet.set_double(cg, 2, pressure)
    LibTablet.set_double(cg, 19, pressure)
    LibTablet.set_double(cg, 20, tilt_x)
    LibTablet.set_double(cg, 21, tilt_y)
    ns_event(cg)
  end

  private def proximity(entering : Bool, eraser : Bool) : Void*
    cg = LibTablet.create(nil)
    LibTablet.set_type(cg, 24_u32)
    LibTablet.set_int(cg, 37, eraser ? 3 : 1)
    LibTablet.set_int(cg, 38, entering ? 1 : 0)
    ns_event(cg)
  end

  describe P::CocoaPen do
    it "reads pressure, tilt, the eraser and proximity from AppKit tablet events" do
      with_input do |window, devices, input|
        pen = P::CocoaPen.new(input, window)
        P::ObjC.autorelease do
          pen.handle(proximity(true, false))
          pen.handle(tablet(6_u32, 40.0, 60.0, 0.4, 0.5, -0.25), any_window: true) # left dragged
          info = input.pointer_info
          info.type.pen?.should be_true
          info.pressure.should be_close(0.4, 1e-3)
          info.tilt_x.should be_close(45, 0.1)
          info.tilt_y.should be_close(22.5, 0.1)
          # A pure tablet-point event (pressure only) becomes a move.
          pen.handle(tablet(23_u32, 40.0, 60.0, 0.9, 0.0, 0.0), any_window: true)
          fed = moves(devices)
          fed.size.should eq(1)
          fed[0].pointer.pressure.should be_close(0.9, 1e-3)
          pen.handle(proximity(true, true))
          pen.handle(tablet(6_u32, 41.0, 60.0, 0.2, 0.0, 0.0), any_window: true)
          input.pointer_info.type.eraser?.should be_true
          # A plain mouse event switches back to the mouse.
          pen.handle(ns_event(LibTablet.create_mouse(nil, 5_u32, 10.0, 10.0, 0_u32)), any_window: true)
          input.pointer_info.should eq(I::PointerInfo::MOUSE)
          # Events of other windows are ignored.
          pen.handle(tablet(6_u32, 41.0, 60.0, 0.2, 0.0, 0.0))
          input.pointer_info.should eq(I::PointerInfo::MOUSE)
        end
        pen.close
      end
    end

    it "installs a monitor on GLFWInput's window by default" do
      with_input(pen: true) do |_, _, input|
        input.pen_sample(I::PointerInfo.pen(0.5))
        # AppKit runs the monitor block as GLFW dequeues the event.
        P::ObjC.autorelease do
          app = P::ObjC::Msg.send(P::ObjC.cls("NSApplication"), P::ObjC.sel("sharedApplication"))
          post = Proc(Void*, Void*, Void*, Bool, Nil).new(P::ObjC::Msg::SEND, Pointer(Void).null)
          post.call(app, P::ObjC.sel("postEvent:atStart:"), proximity(false, false), true)
        end
        GLFW.poll_events
        input.pointer_info.should eq(I::PointerInfo::MOUSE)
      end
    end
  end
{% end %}

{% if flag?(:win32) %}
  lib LibPenSpec
    fun send_message = SendMessageW(hwnd : Void*, message : UInt32, wparam : UInt64, lparam : Int64) : Int64
  end

  describe "Win32Pen hook" do
    it "keeps GLFW's mouse input working and ignores pointer ids that are not pens" do
      with_input(pen: true) do |window, devices, input|
        hwnd = window.win32_window
        LibPenSpec.send_message(hwnd, 0x0245_u32, 12345_u64, 0_i64)               # WM_POINTERUPDATE, unknown id
        LibPenSpec.send_message(hwnd, 0x0200_u32, 0_u64, (30_i64 << 16) | 20_i64) # WM_MOUSEMOVE (20, 30)
        GLFW.poll_events                                                          # GLFW queues its callbacks until events are polled
        fed = moves(devices)
        fed.size.should eq(1)
        {fed[0].x, fed[0].y}.should eq({20_f32, 30_f32})
        fed[0].pointer.type.mouse?.should be_true
        input.close
        # The original window procedure is back: GLFW still gets messages.
        LibPenSpec.send_message(hwnd, 0x0200_u32, 0_u64, (31_i64 << 16) | 21_i64)
        GLFW.poll_events
      end
    end
  end
{% end %}

# Any `PenSink` can take a hook, not only `GLFWInput`.
private class RecordingSink
  include P::PenSink

  getter samples = [] of Tuple(I::PointerInfo?, Float64?, Float64?, Bool)
  getter exits = 0

  def pen_sample(info : I::PointerInfo?, x : Float64? = nil, y : Float64? = nil, *, force : Bool = false) : Nil
    @samples << {info, x, y, force}
  end

  def pen_left : Nil
    @exits += 1
  end
end

describe "Platform.install_pen" do
  it "installs the platform's hook on a window for any pen sink" do
    GLFW.run do
      GLFW.window_hint(GLFW::WindowHint::ClientAPI, GLFW::ClientAPI::None)
      GLFW.window_hint(GLFW::WindowHint::Visible, false)
      window = GLFW::Window.new(200, 100)
      sink = RecordingSink.new
      hook = P.install_pen(sink, window)
      begin
        {% if flag?(:darwin) %}
          hook.should be_a(P::CocoaPen)
          pen = hook.as(P::CocoaPen)
          P::ObjC.autorelease do
            pen.handle(proximity(true, false))
            pen.handle(tablet(23_u32, 40.0, 60.0, 0.6, 0.0, 0.0), any_window: true)
            pen.handle(proximity(false, false))
          end
          sink.samples.size.should eq(1)
          info, _, _, force = sink.samples[0]
          info.not_nil!.pressure.should be_close(0.6, 1e-3)
          force.should be_true
          sink.exits.should eq(1)
        {% elsif flag?(:win32) %}
          hook.should be_a(P::Win32Pen)
          LibPenSpec.send_message(window.win32_window, 0x0200_u32, 0_u64, 0_i64) # a plain mouse move
          sink.samples.should eq([{nil, nil, nil, false}])
        {% else %}
          hook.should be_nil
        {% end %}
      ensure
        hook.try &.close
        hook.try &.close
        window.close
      end
    end
  end
end
