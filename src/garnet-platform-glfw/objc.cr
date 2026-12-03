{% skip_file unless flag?(:darwin) %}

# The Objective-C runtime calls the macOS backends need. Each `objc_msgSend`
# binding has the exact C signature of the methods it calls.
@[Link("objc")]
@[Link(framework: "Foundation")]
lib LibGarnetObjC
  struct Point
    x : Float64
    y : Float64
  end

  # An Objective-C block whose invoke function receives this literal, so
  # `context` reaches the owning Crystal object without any global.
  struct Block
    isa : Void*
    flags : Int32
    reserved : Int32
    invoke : Void*
    descriptor : BlockDescriptor*
    context : Void*
  end

  struct BlockDescriptor
    reserved : UInt64
    size : UInt64
  end

  fun get_class = objc_getClass(name : UInt8*) : Void*
  fun selector = sel_registerName(name : UInt8*) : Void*
  fun retain = objc_retain(object : Void*) : Void*
  fun release = objc_release(object : Void*)
  fun pool_push = objc_autoreleasePoolPush : Void*
  fun pool_pop = objc_autoreleasePoolPop(pool : Void*)
end

module Garnet::Platform
  # :nodoc:
  module ObjC
    # Typed `objc_msgSend` calls. The one C symbol takes every method's own
    # signature, so it is called through a function pointer per signature.
    module Msg
      SEND = LibC.dlsym(Pointer(Void).new(-2_i64.unsafe_as(UInt64)), "objc_msgSend")

      def self.send(receiver : Void*, selector : Void*) : Void*
        Proc(Void*, Void*, Void*).new(SEND, Pointer(Void).null).call(receiver, selector)
      end

      def self.send_ptr(receiver : Void*, selector : Void*, argument : Void*) : Void*
        Proc(Void*, Void*, Void*, Void*).new(SEND, Pointer(Void).null).call(receiver, selector, argument)
      end

      def self.send_ptr_ptr(receiver : Void*, selector : Void*, first : Void*, second : Void*) : Void*
        Proc(Void*, Void*, Void*, Void*, Void*).new(SEND, Pointer(Void).null).call(receiver, selector, first, second)
      end

      def self.send_ptr_ptr_ptr(receiver : Void*, selector : Void*, first : Void*, second : Void*, third : Void*) : Void*
        Proc(Void*, Void*, Void*, Void*, Void*, Void*).new(SEND, Pointer(Void).null).call(receiver, selector, first, second, third)
      end

      def self.send_u64(receiver : Void*, selector : Void*) : UInt64
        Proc(Void*, Void*, UInt64).new(SEND, Pointer(Void).null).call(receiver, selector)
      end

      def self.send_index(receiver : Void*, selector : Void*, index : UInt64) : Void*
        Proc(Void*, Void*, UInt64, Void*).new(SEND, Pointer(Void).null).call(receiver, selector, index)
      end

      def self.send_bool(receiver : Void*, selector : Void*) : Bool
        Proc(Void*, Void*, Bool).new(SEND, Pointer(Void).null).call(receiver, selector)
      end

      def self.send_bool_ptr(receiver : Void*, selector : Void*, argument : Void*) : Bool
        Proc(Void*, Void*, Void*, Bool).new(SEND, Pointer(Void).null).call(receiver, selector, argument)
      end

      def self.send_float(receiver : Void*, selector : Void*) : Float32
        Proc(Void*, Void*, Float32).new(SEND, Pointer(Void).null).call(receiver, selector)
      end

      def self.send_point(receiver : Void*, selector : Void*) : LibGarnetObjC::Point
        Proc(Void*, Void*, LibGarnetObjC::Point).new(SEND, Pointer(Void).null).call(receiver, selector)
      end

      def self.send_double_ptr(receiver : Void*, selector : Void*, time : Float64, error : Void*) : Bool
        Proc(Void*, Void*, Float64, Void*, Bool).new(SEND, Pointer(Void).null).call(receiver, selector, time, error)
      end

      def self.send_mask_block(receiver : Void*, selector : Void*, mask : UInt64, block : LibGarnetObjC::Block*) : Void*
        Proc(Void*, Void*, UInt64, LibGarnetObjC::Block*, Void*).new(SEND, Pointer(Void).null).call(receiver, selector, mask, block)
      end

      def self.send_ptrs_count(receiver : Void*, selector : Void*, objects : Void**, count : UInt64) : Void*
        Proc(Void*, Void*, Void**, UInt64, Void*).new(SEND, Pointer(Void).null).call(receiver, selector, objects, count)
      end

      def self.send_ptr_float(receiver : Void*, selector : Void*, id : Void*, value : Float32) : Void*
        Proc(Void*, Void*, Void*, Float32, Void*).new(SEND, Pointer(Void).null).call(receiver, selector, id, value)
      end

      def self.send_event(receiver : Void*, selector : Void*, type : Void*, parameters : Void*, time : Float64, duration : Float64) : Void*
        Proc(Void*, Void*, Void*, Void*, Float64, Float64, Void*).new(SEND, Pointer(Void).null).call(receiver, selector, type, parameters, time, duration)
      end
    end

    def self.sel(name : String) : Void*
      LibGarnetObjC.selector(name)
    end

    def self.cls(name : String) : Void*
      LibGarnetObjC.get_class(name)
    end

    # The value of an exported `NSString *` (or other pointer) constant, or
    # null when no loaded image exports *name*.
    def self.constant(name : String) : Void*
      address = LibC.dlsym(Pointer(Void).new(-2_i64.unsafe_as(UInt64)), name) # RTLD_DEFAULT
      address.null? ? address : address.as(Void**).value
    end

    # Loads the system framework *name* (idempotent).
    def self.load_framework(name : String) : Nil
      LibC.dlopen("/System/Library/Frameworks/#{name}.framework/#{name}", LibC::RTLD_LAZY | LibC::RTLD_GLOBAL)
    end

    # The address of an exported symbol (such as `_NSConcreteGlobalBlock`).
    def self.symbol(name : String) : Void*
      LibC.dlsym(Pointer(Void).new(-2_i64.unsafe_as(UInt64)), name)
    end

    def self.string(value : Void*) : String?
      return if value.null?
      utf8 = ObjC::Msg.send(value, sel("UTF8String")).as(UInt8*)
      utf8.null? ? nil : String.new(utf8)
    end

    # An `NSArray`'s elements.
    def self.each(array : Void*, & : Void* ->) : Nil
      return if array.null?
      count = ObjC::Msg.send_u64(array, sel("count"))
      count.times { |index| yield ObjC::Msg.send_index(array, sel("objectAtIndex:"), index) }
    end

    # Builds an autoreleased `NSArray`.
    def self.array(objects : Array(Void*)) : Void*
      ObjC::Msg.send_ptrs_count(cls("NSArray"), sel("arrayWithObjects:count:"), objects.to_unsafe, objects.size.to_u64)
    end

    def self.autorelease(&)
      pool = LibGarnetObjC.pool_push
      begin
        yield
      ensure
        LibGarnetObjC.pool_pop(pool)
      end
    end
  end
end
