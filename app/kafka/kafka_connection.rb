# frozen_string_literal: true

# Broker address and authentication, shared by every rdkafka and Karafka client.
#
# With `KAFKA_API_KEY` set, clients authenticate with SASL/PLAIN over TLS, which Confluent Cloud
# requires. Without it they connect in plaintext, which is what local Redpanda expects. Each
# process is given its own key, so the same variable names carry different credentials.
module KafkaConnection
  DEFAULT_BROKERS = "localhost:19092"

  def self.settings(env = ENV)
    brokers = { "bootstrap.servers": env.fetch("KAFKA_BROKERS", DEFAULT_BROKERS) }
    key = env["KAFKA_API_KEY"].presence
    secret = env["KAFKA_API_SECRET"].presence
    return brokers if key.nil? && secret.nil?
    raise KeyError, "KAFKA_API_KEY and KAFKA_API_SECRET must be set together" if key.nil? || secret.nil?

    brokers.merge(
      "security.protocol": "SASL_SSL",
      "sasl.mechanisms": "PLAIN",
      "sasl.username": key,
      "sasl.password": secret
    )
  end
end
