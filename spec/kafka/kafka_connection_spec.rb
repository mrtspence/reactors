# frozen_string_literal: true

require "rails_helper"

RSpec.describe KafkaConnection do
  it "connects in plaintext to local brokers with no credentials" do
    expect(described_class.settings({})).to eq("bootstrap.servers": "localhost:19092")
  end

  it "authenticates with SASL/PLAIN over TLS when given a key and secret" do
    settings = described_class.settings(
      "KAFKA_BROKERS" => "broker.example:9092", "KAFKA_API_KEY" => "key", "KAFKA_API_SECRET" => "secret"
    )

    expect(settings).to eq(
      "bootstrap.servers": "broker.example:9092",
      "security.protocol": "SASL_SSL",
      "sasl.mechanisms": "PLAIN",
      "sasl.username": "key",
      "sasl.password": "secret"
    )
  end

  it "refuses half a credential rather than connecting unauthenticated" do
    expect { described_class.settings("KAFKA_API_KEY" => "key") }.to raise_error(KeyError)
    expect { described_class.settings("KAFKA_API_SECRET" => "secret", "KAFKA_API_KEY" => "") }.to raise_error(KeyError)
  end

  it "is what every client is built from" do
    env = { "KAFKA_API_KEY" => "key", "KAFKA_API_SECRET" => "secret" }
    stub_const("ENV", env)

    [ CommandProducer, EventProducer, CommandConsumer ].each do |client|
      expect(client.default_config[:"sasl.username"]).to eq("key"), client.name
    end
  end
end
