import Config

# An application that depends on this library does not read this file.
if config_env() == :test do
  config :http_client, :sleeper, HTTPClientTest.Sleeper
end
