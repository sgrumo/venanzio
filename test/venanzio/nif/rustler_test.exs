defmodule Venanzio.NIF.RustlerTest do
  use ExUnit.Case, async: false

  alias Venanzio.NIF.Rustler

  @width 1280
  @height 720

  describe "capture_frame/3" do
    @describetag :docker

    test "captures RGBA frame from Xvfb" do
      assert {:ok, frame} = Rustler.capture_frame(99, @width, @height)
      assert is_binary(frame)
      assert byte_size(frame) == @width * @height * 4
    end

    test "fails for invalid display" do
      assert {:error, _reason} = Rustler.capture_frame(999, @width, @height)
    end
  end

  describe "new_encoder/3 and encode_frame/2" do
    @describetag :docker

    test "creates encoder and encodes a frame" do
      assert {:ok, encoder} = Rustler.new_encoder(@width, @height, 3_000_000)

      # Capture a real frame from Xvfb :99
      {:ok, frame} = Rustler.capture_frame(99, @width, @height)
      assert {:ok, nals} = Rustler.encode_frame(encoder, frame)
      assert is_list(nals)
      assert length(nals) > 0

      Enum.each(nals, fn nal ->
        assert is_binary(nal)
        assert byte_size(nal) > 0
      end)
    end

    test "encode_frame rejects wrong-sized input" do
      {:ok, encoder} = Rustler.new_encoder(@width, @height, 3_000_000)
      assert {:error, _reason} = Rustler.encode_frame(encoder, <<0, 1, 2, 3>>)
    end
  end

  describe "inject_key/3" do
    @describetag :docker

    test "injects key press and release" do
      # keycode 38 = 'a' on most X11 layouts
      assert :ok = Rustler.inject_key(99, 38, true)
      assert :ok = Rustler.inject_key(99, 38, false)
    end
  end

  describe "inject_mouse/4" do
    @describetag :docker

    test "injects mouse motion" do
      assert :ok = Rustler.inject_mouse(99, 640, 360, 0)
    end

    test "injects mouse click" do
      assert :ok = Rustler.inject_mouse(99, 640, 360, 1)
    end
  end
end
