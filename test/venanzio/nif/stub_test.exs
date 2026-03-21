defmodule Venanzio.NIF.StubTest do
  use ExUnit.Case, async: true

  alias Venanzio.NIF.Stub

  describe "capture_frame/3" do
    test "returns RGBA binary of correct size" do
      width = 1280
      height = 720
      expected_size = width * height * 4

      assert {:ok, frame} = Stub.capture_frame(99, width, height)
      assert is_binary(frame)
      assert byte_size(frame) == expected_size
    end

    test "returns consistent blue pixels" do
      assert {:ok, frame} = Stub.capture_frame(99, 2, 2)
      # 2x2 = 4 pixels, each <<0, 0, 255, 255>> (blue RGBA)
      assert frame == <<0, 0, 255, 255, 0, 0, 255, 255, 0, 0, 255, 255, 0, 0, 255, 255>>
    end
  end

  describe "new_encoder/3" do
    test "returns a reference" do
      assert {:ok, encoder} = Stub.new_encoder(1280, 720, 3_000_000)
      assert is_reference(encoder)
    end
  end

  describe "encode_frame/2" do
    test "returns a list of NAL unit binaries" do
      {:ok, encoder} = Stub.new_encoder(1280, 720, 3_000_000)
      {:ok, frame} = Stub.capture_frame(99, 1280, 720)

      assert {:ok, nals} = Stub.encode_frame(encoder, frame)
      assert is_list(nals)
      assert length(nals) > 0

      Enum.each(nals, fn nal ->
        assert is_binary(nal)
        # H.264 NAL units start with start code <<0, 0, 0, 1>>
        assert <<0, 0, 0, 1, _rest::binary>> = nal
      end)
    end
  end

  describe "inject_key/3" do
    test "returns :ok" do
      assert :ok = Stub.inject_key(99, 38, true)
      assert :ok = Stub.inject_key(99, 38, false)
    end
  end

  describe "inject_mouse/4" do
    test "returns :ok for motion" do
      assert :ok = Stub.inject_mouse(99, 640, 360, 0)
    end

    test "returns :ok for click" do
      assert :ok = Stub.inject_mouse(99, 100, 200, 1)
    end
  end

  describe "behaviour compliance" do
    test "impl/0 returns the configured module" do
      assert Venanzio.NIF.impl() == Venanzio.NIF.Stub
    end
  end
end
