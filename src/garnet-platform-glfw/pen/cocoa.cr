require "../objc"

module Garnet::Platform
  # Reads tablet pressure, tilt and proximity from the AppKit events of one
  # GLFW window through a local `NSEvent` monitor. GLFW 3.4 drops them.
  #
  # The monitor's block carries this object, so events reach the owning
  # `PenSink` without any process-wide state. AppKit calls local monitors
  # as `glfwPollEvents` dequeues each event, before GLFW's callbacks, so the
  # pen sample is current when GLFW reports the matching cursor move or tip
  # press.
  class CocoaPen
    include PenHook

    # Mouse, tablet-point and tablet-proximity events.
    MASK = (1_u64 << 1) | (1_u64 << 2) | (1_u64 << 3) | (1_u64 << 4) | (1_u64 << 5) | (1_u64 << 6) |
           (1_u64 << 7) | (1_u64 << 23) | (1_u64 << 24) | (1_u64 << 25) | (1_u64 << 26) | (1_u64 << 27)
    TABLET_POINT     = 23_u64
    TABLET_PROXIMITY = 24_u64
    ERASER_DEVICE    =  3_u64

    @block = Pointer(LibGarnetObjC::Block).null
    @descriptor = Pointer(LibGarnetObjC::BlockDescriptor).null
    @monitor = Pointer(Void).null
    @eraser = false

    def initialize(@sink : PenSink, @window : ::GLFW::Window)
      @ns_window = @window.cocoa_window
      # A global block is never copied, so AppKit calls this GC-scanned
      # literal, whose context keeps pointing at this object.
      @descriptor = Pointer(LibGarnetObjC::BlockDescriptor).malloc(1)
      @descriptor.value = LibGarnetObjC::BlockDescriptor.new(reserved: 0, size: sizeof(LibGarnetObjC::Block))
      @block = Pointer(LibGarnetObjC::Block).malloc(1)
      invoke = ->(block : LibGarnetObjC::Block*, event : Void*) do
        Box(CocoaPen).unbox(block.value.context).handle(event)
        event
      end
      @block.value = LibGarnetObjC::Block.new(isa: ObjC.symbol("_NSConcreteGlobalBlock"), flags: 1 << 28,
        reserved: 0, invoke: invoke.pointer, descriptor: @descriptor, context: Box.box(self))
      monitor = ObjC::Msg.send_mask_block(ObjC.cls("NSEvent"), ObjC.sel("addLocalMonitorForEventsMatchingMask:handler:"), MASK, @block)
      @monitor = monitor.null? ? monitor : LibGarnetObjC.retain(monitor)
    end

    # Handles one AppKit event. *any_window* also accepts events that carry
    # no window, as synthetic events built from a `CGEvent` do.
    def handle(event : Void*, any_window : Bool = false) : Nil
      type = ObjC::Msg.send_u64(event, ObjC.sel("type"))
      if type == TABLET_PROXIMITY
        entering = ObjC::Msg.send_bool(event, ObjC.sel("isEnteringProximity"))
        @eraser = entering && ObjC::Msg.send_u64(event, ObjC.sel("pointingDeviceType")) == ERASER_DEVICE
        @sink.pen_left unless entering
        return
      end
      window = ObjC::Msg.send(event, ObjC.sel("window"))
      return unless window == @ns_window || (any_window && window.null?)
      tablet = type == TABLET_POINT || ObjC::Msg.send_u64(event, ObjC.sel("subtype")) & 0xFFFF == 1
      unless tablet
        @sink.pen_sample(nil)
        return
      end
      pressure = ObjC::Msg.send_float(event, ObjC.sel("pressure"))
      tilt = ObjC::Msg.send_point(event, ObjC.sel("tilt"))
      location = ObjC::Msg.send_point(event, ObjC.sel("locationInWindow"))
      height = @window.size[1]
      info = Input::PointerInfo.pen(pressure, tilt.x * 90, -tilt.y * 90, eraser: @eraser)
      # Pure tablet-point events never reach GLFW's cursor callback.
      @sink.pen_sample(info, location.x, height - location.y, force: type == TABLET_POINT)
    rescue ex
      STDERR.puts "CocoaPen: #{ex.message}"
    end

    def close : Nil
      return if @monitor.null?
      ObjC::Msg.send_ptr(ObjC.cls("NSEvent"), ObjC.sel("removeMonitor:"), @monitor)
      LibGarnetObjC.release(@monitor)
      @monitor = Pointer(Void).null
    end
  end
end
