defmodule Venanzio.Gaming.NetworkMonitorTest do
  use ExUnit.Case, async: true

  alias Venanzio.Gaming.NetworkMonitor

  @default_config %{
    min_bitrate: 500_000,
    max_bitrate: 5_000_000,
    loss_threshold_increase: 1.0,
    loss_threshold_decrease: 5.0,
    increase_factor: 1.05,
    decrease_factor: 0.7
  }

  describe "compute_target_bitrate/2" do
    test "decreases bitrate when loss exceeds threshold" do
      # fraction_lost 20 = 7.8% loss (above 5% threshold)
      metrics = %{fraction_lost: 20, jitter: 10, rtt_ms: 50, current_bitrate: 3_000_000}
      result = NetworkMonitor.compute_target_bitrate(metrics, @default_config)
      assert result < 3_000_000
      assert result == trunc(3_000_000 * 0.7)
    end

    test "increases bitrate when loss is below threshold and RTT is low" do
      # fraction_lost 1 = 0.4% loss (below 1% threshold), RTT < 150
      metrics = %{fraction_lost: 1, jitter: 5, rtt_ms: 50, current_bitrate: 3_000_000}
      result = NetworkMonitor.compute_target_bitrate(metrics, @default_config)
      assert result > 3_000_000
      assert result == trunc(3_000_000 * 1.05)
    end

    test "holds bitrate steady in moderate conditions" do
      # fraction_lost 5 = 1.95% loss (between thresholds)
      metrics = %{fraction_lost: 5, jitter: 10, rtt_ms: 50, current_bitrate: 3_000_000}
      result = NetworkMonitor.compute_target_bitrate(metrics, @default_config)
      assert result == 3_000_000
    end

    test "does not increase when RTT is high" do
      metrics = %{fraction_lost: 0, jitter: 5, rtt_ms: 200, current_bitrate: 3_000_000}
      result = NetworkMonitor.compute_target_bitrate(metrics, @default_config)
      assert result == 3_000_000
    end

    test "clamps to min_bitrate" do
      metrics = %{fraction_lost: 200, jitter: 100, rtt_ms: 300, current_bitrate: 600_000}
      result = NetworkMonitor.compute_target_bitrate(metrics, @default_config)
      assert result == 500_000
    end

    test "clamps to max_bitrate" do
      metrics = %{fraction_lost: 0, jitter: 1, rtt_ms: 10, current_bitrate: 4_900_000}
      result = NetworkMonitor.compute_target_bitrate(metrics, @default_config)
      assert result == 5_000_000
    end
  end

  describe "compute_rtt_ms/2" do
    test "returns 0 when last_sr is 0" do
      assert NetworkMonitor.compute_rtt_ms(0, 0) == 0
    end

    test "returns 0 for negative RTT values" do
      # Future last_sr would produce negative; should clamp to 0
      assert NetworkMonitor.compute_rtt_ms(0xFFFFFFFF, 0) == 0
    end
  end
end
