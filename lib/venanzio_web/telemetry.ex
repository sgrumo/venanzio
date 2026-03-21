defmodule VenanzioWeb.Telemetry do
  use Supervisor
  import Telemetry.Metrics

  @spec start_link(term()) :: Supervisor.on_start()
  def start_link(arg) do
    Supervisor.start_link(__MODULE__, arg, name: __MODULE__)
  end

  @impl true
  def init(_arg) do
    children = [
      # Telemetry poller will execute the given period measurements
      # every 10_000ms. Learn more here: https://hexdocs.pm/telemetry_metrics
      {:telemetry_poller, measurements: periodic_measurements(), period: 10_000},
      {Telemetry.Metrics.ConsoleReporter, metrics: metrics()}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics do
    [
      # Phoenix Metrics
      summary("phoenix.endpoint.start.system_time",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.endpoint.stop.duration",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.start.system_time",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.exception.duration",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.stop.duration",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.socket_connected.duration",
        unit: {:native, :millisecond}
      ),
      sum("phoenix.socket_drain.count"),
      summary("phoenix.channel_joined.duration",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.channel_handled_in.duration",
        tags: [:event],
        unit: {:native, :millisecond}
      ),

      # Database Metrics
      summary("venanzio.repo.query.total_time",
        unit: {:native, :millisecond},
        description: "The sum of the other measurements"
      ),
      summary("venanzio.repo.query.decode_time",
        unit: {:native, :millisecond},
        description: "The time spent decoding the data received from the database"
      ),
      summary("venanzio.repo.query.query_time",
        unit: {:native, :millisecond},
        description: "The time spent executing the query"
      ),
      summary("venanzio.repo.query.queue_time",
        unit: {:native, :millisecond},
        description: "The time spent waiting for a database connection"
      ),
      summary("venanzio.repo.query.idle_time",
        unit: {:native, :millisecond},
        description:
          "The time the connection spent waiting before being checked out for the query"
      ),

      # Gaming Metrics
      counter("venanzio.session.start.system_time",
        description: "Number of game sessions started"
      ),
      counter("venanzio.session.stop.duration",
        description: "Number of game sessions stopped"
      ),
      summary("venanzio.frame.capture.duration",
        unit: :microsecond,
        description: "Frame capture duration in microseconds"
      ),
      summary("venanzio.frame.encode.duration",
        unit: :microsecond,
        description: "Frame encode duration in microseconds"
      ),
      counter("venanzio.frame.drop.count",
        description: "Number of dropped frames",
        event_name: [:venanzio, :frame, :drop],
        measurement: fn _measurements -> 1 end
      ),

      # Audio Metrics
      summary("venanzio.audio.encode.duration",
        unit: :microsecond,
        description: "Opus audio encode duration in microseconds"
      ),

      # RTCP / ABR Metrics
      counter("venanzio.rtcp.pli.count",
        event_name: [:venanzio, :rtcp, :pli],
        measurement: fn _m -> 1 end,
        description: "Number of PLI requests received"
      ),
      sum("venanzio.rtcp.nack.nacked_count",
        description: "Total NACKed packet count"
      ),
      summary("venanzio.rtcp.receiver_report.fraction_lost",
        description: "Fraction lost from receiver reports (0-255)"
      ),
      summary("venanzio.rtcp.receiver_report.rtt_ms",
        description: "Round-trip time in milliseconds from receiver reports"
      ),
      counter("venanzio.rtcp.bitrate_change.count",
        event_name: [:venanzio, :rtcp, :bitrate_change],
        measurement: fn _m -> 1 end,
        description: "Number of adaptive bitrate changes"
      ),

      # VM Metrics
      summary("vm.memory.total", unit: {:byte, :kilobyte}),
      summary("vm.total_run_queue_lengths.total"),
      summary("vm.total_run_queue_lengths.cpu"),
      summary("vm.total_run_queue_lengths.io")
    ]
  end

  defp periodic_measurements do
    [
      {__MODULE__, :count_active_sessions, []}
    ]
  end

  @spec count_active_sessions() :: :ok
  def count_active_sessions do
    case Process.whereis(Venanzio.SessionSupervisor) do
      nil ->
        :ok

      _pid ->
        %{active: count} = DynamicSupervisor.count_children(Venanzio.SessionSupervisor)

        :telemetry.execute(
          [:venanzio, :sessions, :active],
          %{count: count},
          %{}
        )
    end
  end
end
