# Opens a hidden window with an OpenGL 3.3 core context, so it needs a window
# server and an OpenGL 3.3 driver (Mesa llvmpipe on the Windows CI runner).
# Not part of `scripts/check-composition unit`.
require "spec"
require "../src/garnet-platform-glfw"

describe Garnet::Platform::GLFWHost do
  it "loads OpenGL commands newer than 1.1 through GLFW" do
    Garnet::Platform::GLFWHost.open(64, 48, "garnet host spec", visible: false) do |host|
      GL.proc_address("glGenVertexArrays").null?.should be_false
      major = 0
      LibGL.get_integer_v(LibGL::MAJOR_VERSION, pointerof(major))
      major.should be >= 3
      array = 0_u32
      LibGL.gen_vertex_arrays(1, pointerof(array))
      array.should_not eq(0_u32)
      LibGL.delete_vertex_arrays(1, pointerof(array))
      width, height = host.framebuffer_size
      (width > 0 && height > 0).should be_true
    end
  end
end
