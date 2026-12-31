import Config

config :logger, level: :none

config :engine,
  edit_window_millis: 10,
  search_store_quiescent_period_ms: 10

config :stream_data, initial_size: 50
