defmodule Venanzio.Gaming.H264Payloader do
  @moduledoc false

  # Max RTP payload size (leave room for IP/UDP/RTP/SRTP overhead)
  @max_payload_size 1100

  @spec packetize(binary()) :: [binary()]
  def packetize(nal) when byte_size(nal) <= @max_payload_size do
    # Single NAL Unit packet — send as-is
    [nal]
  end

  def packetize(nal) when byte_size(nal) > @max_payload_size do
    # FU-A fragmentation (RFC 6184 section 5.8)
    <<nal_header::binary-size(1), nal_body::binary>> = nal
    <<_f::1, nri::2, nal_type::5>> = nal_header

    # FU indicator: F=0, NRI from original, Type=28 (FU-A)
    fu_indicator = <<0::1, nri::2, 28::5>>

    fragments = chunk_binary(nal_body, @max_payload_size - 2)
    last_idx = length(fragments) - 1

    fragments
    |> Enum.with_index()
    |> Enum.map(fn {fragment, idx} ->
      start_bit = if idx == 0, do: 1, else: 0
      end_bit = if idx == last_idx, do: 1, else: 0

      # FU header: S=start, E=end, R=0, Type=original NAL type
      fu_header = <<start_bit::1, end_bit::1, 0::1, nal_type::5>>

      <<fu_indicator::binary, fu_header::binary, fragment::binary>>
    end)
  end

  defp chunk_binary(<<>>, _size), do: []

  defp chunk_binary(data, size) when byte_size(data) <= size do
    [data]
  end

  defp chunk_binary(data, size) do
    <<chunk::binary-size(size), rest::binary>> = data
    [chunk | chunk_binary(rest, size)]
  end
end
