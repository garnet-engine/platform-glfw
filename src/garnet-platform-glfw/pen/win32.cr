# Structures are portable so the pen mapping specs run everywhere.
lib LibWinPen
  struct Point
    x : Int32
    y : Int32
  end

  struct PointerInfo
    pointer_type : UInt32
    pointer_id : UInt32
    frame_id : UInt32
    pointer_flags : UInt32
    source_device : Void*
    hwnd_target : Void*
    pixel_location : Point
    himetric_location : Point
    pixel_location_raw : Point
    himetric_location_raw : Point
    time : UInt32
    history_count : UInt32
    input_data : Int32
    key_states : UInt32
    performance_count : UInt64
    button_change_type : UInt32
  end

  struct PenInfo
    pointer_info : PointerInfo
    pen_flags : UInt32
    pen_mask : UInt32
    pressure : UInt32
    rotation : UInt32
    tilt_x : Int32
    tilt_y : Int32
  end
end

{% if flag?(:win32) %}
  @[Link("user32")]
  lib LibWinPen
    fun get_pointer_type = GetPointerType(id : UInt32, type : UInt32*) : Int32
    fun get_pointer_pen_info = GetPointerPenInfo(id : UInt32, info : PenInfo*) : Int32
    fun set_window_long_ptr = SetWindowLongPtrW(hwnd : Void*, index : Int32, value : Void*) : Void*
    fun get_window_long_ptr = GetWindowLongPtrW(hwnd : Void*, index : Int32) : Void*
    fun call_window_proc = CallWindowProcW(proc : Void*, hwnd : Void*, message : UInt32, wparam : UInt64, lparam : Int64) : Int64
    fun set_prop = SetPropW(hwnd : Void*, name : UInt16*, data : Void*) : Int32
    fun get_prop = GetPropW(hwnd : Void*, name : UInt16*) : Void*
    fun remove_prop = RemovePropW(hwnd : Void*, name : UInt16*) : Void*
    fun screen_to_client = ScreenToClient(hwnd : Void*, point : Point*) : Int32
    fun get_message_extra_info = GetMessageExtraInfo : Int64
  end
{% end %}

module Garnet::Platform
  # Reads pen pressure, tilt and the eraser from `WM_POINTER` messages of one
  # GLFW window. GLFW 3.4 ignores them; Windows then promotes pen input to
  # mouse messages, which GLFW turns into the cursor moves and tip presses
  # that carry this pen sample.
  #
  # It subclasses the window procedure and keeps this object in a window
  # property, so each window's messages reach its own `PenSink` without
  # any process-wide state. Close it before another subclass of the same
  # window is removed.
  class Win32Pen
    GWLP_WNDPROC = -4
    # The window property holding this object (a constant name, not state).
    PROPERTY = "GarnetPen".to_utf16

    WM_POINTERUPDATE = 0x0245_u32
    WM_POINTERDOWN   = 0x0246_u32
    WM_POINTERUP     = 0x0247_u32
    WM_POINTERENTER  = 0x0249_u32
    WM_POINTERLEAVE  = 0x024A_u32
    WM_NCDESTROY     = 0x0082_u32
    PT_PEN           =          3

    # Converts a `POINTER_PEN_INFO` to pointer info.
    def self.info(pen : LibWinPen::PenInfo) : Input::PointerInfo
      flags = pen.pointer_info.pointer_flags
      contact = flags & 0x4 != 0 # POINTER_FLAG_INCONTACT
      pressure = if !contact
                   0
                 elsif pen.pen_mask & 0x1 != 0 # PEN_MASK_PRESSURE
                   pen.pressure / 1024
                 else
                   1
                 end
      tilt_x = pen.pen_mask & 0x4 != 0 ? pen.tilt_x : 0
      tilt_y = pen.pen_mask & 0x8 != 0 ? pen.tilt_y : 0
      eraser = pen.pen_flags & 0x6 != 0 # PEN_FLAG_INVERTED | PEN_FLAG_ERASER
      Input::PointerInfo.pen(pressure, tilt_x, tilt_y, eraser: eraser, in_range: flags & 0x2 != 0)
    end

    # Reports whether mouse message extra info marks pen-promoted input.
    def self.pen_promoted?(extra : Int64) : Bool
      extra & 0xFFFFFF80 == 0xFF515700
    end

    {% if flag?(:win32) %}
      include PenHook

      @hwnd : Void*
      @original = Pointer(Void).null
      @procedure = Pointer(Void).null

      def initialize(@sink : PenSink, window : ::GLFW::Window)
        @hwnd = window.win32_window
        LibWinPen.set_prop(@hwnd, PROPERTY, Box.box(self))
        procedure = ->(hwnd : Void*, message : UInt32, wparam : UInt64, lparam : Int64) do
          owner = LibWinPen.get_prop(hwnd, Win32Pen::PROPERTY)
          return 0_i64 if owner.null?
          Box(Win32Pen).unbox(owner).message(hwnd, message, wparam, lparam)
        end
        @procedure = procedure.pointer
        @original = LibWinPen.set_window_long_ptr(@hwnd, GWLP_WNDPROC, @procedure)
      end

      protected def message(hwnd : Void*, message : UInt32, wparam : UInt64, lparam : Int64) : Int64
        begin
          case message
          when WM_POINTERUPDATE, WM_POINTERDOWN, WM_POINTERUP, WM_POINTERENTER, WM_POINTERLEAVE
            pointer(message, (wparam & 0xFFFF).to_u32)
          when 0x0200_u32..0x020D_u32 # mouse messages
            @sink.pen_sample(nil) unless Win32Pen.pen_promoted?(LibWinPen.get_message_extra_info)
          end
        rescue ex
          STDERR.puts "Win32Pen: #{ex.message}"
        end
        original = @original
        if message == WM_NCDESTROY
          LibWinPen.set_window_long_ptr(hwnd, GWLP_WNDPROC, original)
          LibWinPen.remove_prop(hwnd, PROPERTY)
        end
        LibWinPen.call_window_proc(original, hwnd, message, wparam, lparam)
      end

      private def pointer(message : UInt32, id : UInt32) : Nil
        return unless LibWinPen.get_pointer_type(id, out type) != 0 && type == PT_PEN
        return unless LibWinPen.get_pointer_pen_info(id, out pen) != 0
        if message == WM_POINTERLEAVE
          @sink.pen_left
          return
        end
        point = pen.pointer_info.pixel_location
        LibWinPen.screen_to_client(@hwnd, pointerof(point))
        @sink.pen_sample(Win32Pen.info(pen), point.x.to_f64, point.y.to_f64)
      end

      def close : Nil
        return if @original.null?
        if LibWinPen.get_window_long_ptr(@hwnd, GWLP_WNDPROC) == @procedure
          LibWinPen.set_window_long_ptr(@hwnd, GWLP_WNDPROC, @original)
        end
        LibWinPen.remove_prop(@hwnd, PROPERTY)
        @original = Pointer(Void).null
      end
    {% end %}
  end
end
