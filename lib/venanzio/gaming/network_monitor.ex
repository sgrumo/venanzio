defmodule Venanzio.Gaming.NetworkMonitor do
  @spec compute_target_bitrate(map(), map()) :: non_neg_integer()
  def compute_target_bitrate(metrics, config) do
    loss_pct = metrics.fraction_lost / 256.0 * 100.0
    current = metrics.current_bitrate

    cond do
      loss_pct > config.loss_threshold_decrease ->
        new = trunc(current * config.decrease_factor)
        max(new, config.min_bitrate)

      loss_pct < config.loss_threshold_increase and metrics.rtt_ms < 150 ->
        new = trunc(current * config.increase_factor)
        min(new, config.max_bitrate)

      true ->
        current
    end
  end

  @spec compute_rtt_ms(non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  def compute_rtt_ms(0, _delay), do: 0

  def compute_rtt_ms(last_sr, delay) do
    # NTP compact timestamp: seconds in top 16 bits, fraction in bottom 16 bits
    # Both last_sr and delay are in 1/65536 second units
    now_ntp = ntp_compact_now()
    rtt_units = now_ntp - last_sr - delay

    if rtt_units > 0 do
      # Convert from 1/65536 seconds to milliseconds
      trunc(rtt_units / 65.536)
    else
      0
    end
  end

  @spec ntp_compact_now() :: non_neg_integer()
  defp ntp_compact_now do
    # NTP epoch offset from Unix epoch (1900-01-01 to 1970-01-01)
    ntp_offset = 2_208_988_800

    {mega, sec, micro} = :os.timestamp()
    unix_sec = mega * 1_000_000 + sec
    ntp_sec = unix_sec + ntp_offset
    fraction = trunc(micro / 1_000_000 * 0x10000)

    # Compact NTP: middle 32 bits of full 64-bit NTP timestamp
    rem(ntp_sec, 0x10000) * 0x10000 + fraction
  end
end
