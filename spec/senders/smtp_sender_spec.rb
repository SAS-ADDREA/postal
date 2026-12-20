# frozen_string_literal: true

require "rails_helper"

RSpec.describe SMTPSender do
  subject(:sender) { described_class.new("example.com") }

  let(:smtp_start_error) { nil }
  let(:smtp_send_message_error) { nil }
  let(:smtp_send_message_result) { double("Result", string: "accepted") }

  before do
    # Mock the SMTP client endpoint so that we can avoid making any actual
    # SMTP connections but still mock things as appropriate.
    allow(SMTPClient::Endpoint).to receive(:new).and_wrap_original do |original, *args, **kwargs|
      endpoint = original.call(*args, **kwargs)

      allow(endpoint).to receive(:start_smtp_session) do |**ikwargs|
        if error = smtp_start_error&.call(endpoint, ikwargs[:allow_ssl])
          raise error
        end
      end

      allow(endpoint).to receive(:send_message) do |message|
        if error = smtp_send_message_error&.call(endpoint, message)
          raise error
        end

        smtp_send_message_result
      end
      allow(endpoint).to receive(:finish_smtp_session)
      allow(endpoint).to receive(:reset_smtp_session)
      allow(endpoint).to receive(:smtp_client) do
        client = Net::SMTP.new(endpoint.ip_address, endpoint.server.port)
        allow(client).to receive(:started?).and_return(true)
        client
      end
      endpoint
    end
  end

  before do
    # Override the DNS resolver to return empty arrays by default for A and AAAA
    # DNS lookups to avoid making requests to public servers.
    allow(DNSResolver.local).to receive(:aaaa).and_return([])
    allow(DNSResolver.local).to receive(:a).and_return([])
  end

  describe "#start" do
    context "with a recipient domain filter" do
      let(:relay) { SMTPClient::Server.new("relay.example.org", port: 587, username: "test", password: "example") }
      let(:mx) { "business.mail.protection.outlook.com" }

      before do
        allow(Postal::Config.postal).to receive(:smtp_relay_domains).and_return(%w[outlook.com hotmail.com])
        allow(described_class).to receive(:smtp_relays).and_return([relay])
        allow(DNSResolver.local).to receive(:a).with(relay.hostname).and_return(["192.0.2.1"])
        allow(DNSResolver.local).to receive(:a).with(mx).and_return(["192.0.2.2"])
      end

      it "loads an admin override for each new session and leaves the current session alone" do
        policy = SMTPRoutingPolicy.create!(id: 1, mode: "direct", updated_by_id: 1)
        expect(DNSResolver.local).to receive(:mx).once.with("hotmail.com", raise_timeout_errors: true).and_return([[5, mx]])
        first = described_class.new("hotmail.com")
        expect(first.start.server.hostname).to eq(mx)
        allow(Postal::Config.postal).to receive(:smtp_relays).and_return([relay])
        policy.update!(mode: "selected", domain_list: "hotmail.com")
        expect(described_class.new("hotmail.com").start.server).to be(relay)
        expect(first.endpoints.first.server.hostname).to eq(mx)
      end

      it "never treats a failed policy lookup as permission to use a default route" do
        allow(SMTPRoutingPolicy).to receive(:find_by).and_raise(ActiveRecord::ConnectionNotEstablished)
        expect(DNSResolver.local).not_to receive(:mx)
        expect(relay).not_to receive(:endpoints)
        expect { sender.start }.to raise_error(ActiveRecord::ConnectionNotEstablished)
      end

      it "selects exact envelope domains without resolving their MX records" do
        expect(DNSResolver.local).not_to receive(:mx)
        %w[OUTLOOK.com. hotmail.com].each do |domain|
          expect(described_class.new(domain).start.server).to be(relay)
        end
      end

      it "keeps unrelated domains direct even with a Microsoft-hosted MX" do
        %w[business.test gmail.com sub.outlook.com notoutlook.com outlook.com.example.org].each do |domain|
          expect(DNSResolver.local).to receive(:mx).with(domain, raise_timeout_errors: true).and_return([[5, mx]])
          server = described_class.new(domain).start.server
          expect(server.hostname).to eq(mx)
          expect(server.authentication?).to be(false)
        end
      end

      it "respects forced servers including an empty server list" do
        expect(DNSResolver.local).not_to receive(:mx)
        server = SMTPClient::Server.new(mx)
        expect(described_class.new("outlook.com", servers: [server]).start.server).to be(server)
        expect(described_class.new("outlook.com", servers: []).start).to be(false)
      end

      it "keeps cached sessions separate by recipient domain" do
        state = MessageDequeuer::State.new
        expect(DNSResolver.local).to receive(:mx).once.with("business.test", raise_timeout_errors: true).and_return([[5, mx]])
        first = state.sender_for(described_class, "hotmail.com")
        second = state.sender_for(described_class, "business.test")
        expect(first.endpoints.first.server).to be(relay)
        expect(second.endpoints.first.server.hostname).to eq(mx)
        expect(state.sender_for(described_class, "hotmail.com")).to be(first)
        state.finished
      end

      it "does not route malformed domains or missing relay pools directly" do
        expect(DNSResolver.local).not_to receive(:mx)
        expect(described_class.new("outlook.com..").start).to be(false)
        allow(described_class).to receive(:smtp_relays).and_return(nil)
        expect(described_class.new("hotmail.com").start).to be(false)
      end

      it "defers delivery when the selected relay has no addresses" do
        allow(relay).to receive(:endpoints).and_return([])
        expect(DNSResolver.local).not_to receive(:mx)
        routed = described_class.new("outlook.com")
        expect(routed.start).to be(false)
        expect(routed.send_message(nil)).to have_attributes(type: "SoftFail", retry: true, connect_error: true)
      end

      context "when the first relay refuses the connection" do
        let(:smtp_start_error) { proc { |ep, _ssl| Errno::ECONNREFUSED.new if ep.server == relay } }

        it "uses the next configured relay without trying direct delivery" do
          backup = SMTPClient::Server.new("backup.example.org")
          allow(described_class).to receive(:smtp_relays).and_return([relay, backup])
          allow(DNSResolver.local).to receive(:a).with(backup.hostname).and_return(["192.0.2.3"])
          expect(DNSResolver.local).not_to receive(:mx)
          routed = described_class.new("outlook.com")
          expect(routed.start.server).to be(backup)
          expect(routed.endpoints.map(&:server)).to eq([relay, backup])
        end

        it "defers instead of falling back to direct delivery" do
          expect(DNSResolver.local).not_to receive(:mx)
          routed = described_class.new("outlook.com")
          expect(routed.start).to be(false)
          expect(routed.send_message(nil)).to have_attributes(type: "SoftFail", retry: true)
        end
      end
    end

    context "when no servers are provided to the class and there are no SMTP relays" do
      context "when there are MX records" do
        before do
          allow(DNSResolver.local).to receive(:mx).and_return([[5, "mx1.example.com"], [10, "mx2.example.com"]])
          allow(DNSResolver.local).to receive(:a).with("mx1.example.com").and_return(["1.2.3.4"])
          allow(DNSResolver.local).to receive(:a).with("mx2.example.com").and_return(["6.7.8.9"])
        end

        it "attempts to create an SMTP connection for each endpoint for each MX server for them" do
          endpoint = sender.start
          expect(endpoint).to be_a SMTPClient::Endpoint
          expect(endpoint).to have_attributes(
            ip_address: "1.2.3.4",
            server: have_attributes(hostname: "mx1.example.com", port: 25, ssl_mode: SMTPClient::SSLModes::AUTO)
          )
        end
      end

      context "when there are no MX records" do
        before do
          allow(DNSResolver.local).to receive(:mx).and_return([])
          allow(DNSResolver.local).to receive(:a).with("example.com").and_return(["1.2.3.4"])
        end

        it "attempts to create an SMTP connection for the domain itself" do
          endpoint = sender.start
          expect(endpoint).to be_a SMTPClient::Endpoint
          expect(endpoint).to have_attributes(
            ip_address: "1.2.3.4",
            server: have_attributes(hostname: "example.com", port: 25, ssl_mode: SMTPClient::SSLModes::AUTO)
          )
        end
      end

      context "when the MX lookup times out" do
        before do
          allow(DNSResolver.local).to receive(:mx).and_raise(Resolv::ResolvError.new("DNS resolv timeout: example.com"))
          allow(DNSResolver.local).to receive(:a).with("example.com").and_return(["1.2.3.4"])
        end

        it "raises an error" do
          expect { sender.start }.to raise_error Resolv::ResolvError
        end
      end
    end

    context "when there are no servers provided to the class but there are SMTP relays" do
      before do
        allow(SMTPSender).to receive(:smtp_relays).and_return([SMTPClient::Server.new("relay.example.com", port: 2525, ssl_mode: SMTPClient::SSLModes::TLS)])
        allow(DNSResolver.local).to receive(:a).with("relay.example.com").and_return(["1.2.3.4"])
      end

      it "attempts to use the relays" do
        endpoint = sender.start
        expect(endpoint).to be_a SMTPClient::Endpoint
        expect(endpoint).to have_attributes(
          ip_address: "1.2.3.4",
          server: have_attributes(hostname: "relay.example.com", port: 2525, ssl_mode: SMTPClient::SSLModes::TLS)
        )
      end
    end

    context "when there are servers provided to the class" do
      let(:server) { SMTPClient::Server.new("custom.example.com") }

      subject(:sender) { described_class.new("example.com", servers: [server]) }

      before do
        allow(DNSResolver.local).to receive(:a).with("custom.example.com").and_return(["1.2.3.4"])
      end

      it "uses the provided servers" do
        endpoint = sender.start
        expect(endpoint).to be_a SMTPClient::Endpoint
        expect(endpoint).to have_attributes(
          ip_address: "1.2.3.4",
          server: server
        )
      end
    end

    context "when a source IP is given without IPv6 and an endpoint is IPv6 enabled" do
      let(:source_ip_address) { create(:ip_address, ipv6: nil) }
      let(:server) { SMTPClient::Server.new("custom.example.com") }
      subject(:sender) { described_class.new("example.com", source_ip_address, servers: [server]) }

      before do
        allow(DNSResolver.local).to receive(:aaaa).with("custom.example.com").and_return(["2a00:67a0:a::1"])
        allow(DNSResolver.local).to receive(:a).with("custom.example.com").and_return(["1.2.3.4"])
      end

      it "returns the IPv4 version" do
        endpoint = sender.start
        expect(endpoint).to be_a SMTPClient::Endpoint
        expect(endpoint).to have_attributes(
          ip_address: "1.2.3.4",
          server: server
        )
      end
    end

    context "when there are no servers to connect to" do
      it "returns false" do
        expect(sender.start).to be false
      end
    end

    context "when the first server tried cannot be connected to" do
      let(:server1) { SMTPClient::Server.new("custom1.example.com") }
      let(:server2) { SMTPClient::Server.new("custom2.example.com") }

      let(:smtp_start_error) do
        proc do |endpoint|
          Errno::ECONNREFUSED if endpoint.ip_address == "1.2.3.4"
        end
      end

      before do
        allow(DNSResolver.local).to receive(:a).with("custom1.example.com").and_return(["1.2.3.4"])
        allow(DNSResolver.local).to receive(:a).with("custom2.example.com").and_return(["2.3.4.5"])
      end

      subject(:sender) { described_class.new("example.com", servers: [server1, server2]) }

      it "tries the second" do
        endpoint = sender.start
        expect(endpoint).to be_a SMTPClient::Endpoint
        expect(endpoint).to have_attributes(
          ip_address: "2.3.4.5",
          server: have_attributes(hostname: "custom2.example.com")
        )
      end

      it "includes both endpoints in the array of endpoints tried" do
        sender.start
        expect(sender.endpoints).to match([
                                            have_attributes(ip_address: "1.2.3.4"),
                                            have_attributes(ip_address: "2.3.4.5"),
                                          ])
      end
    end

    context "when the server returns an SSL error and SSL mode is Auto" do
      let(:server) { SMTPClient::Server.new("custom.example.com") }

      let(:smtp_start_error) do
        proc do |endpoint, allow_ssl|
          OpenSSL::SSL::SSLError if allow_ssl && endpoint.server.ssl_mode == "Auto"
        end
      end

      before do
        allow(DNSResolver.local).to receive(:aaaa).with("custom.example.com").and_return([])
        allow(DNSResolver.local).to receive(:a).with("custom.example.com").and_return(["1.2.3.4"])
      end

      subject(:sender) { described_class.new("example.com", servers: [server]) }

      it "attempts to reconnect without SSL" do
        endpoint = sender.start
        expect(endpoint).to be_a SMTPClient::Endpoint
        expect(endpoint).to have_attributes(ip_address: "1.2.3.4")
      end
    end
  end

  context "with managed providers" do
    let(:server) { create(:server) }
    let(:domain) { create(:domain, server: server) }
    let(:message) { MessageFactory.outgoing(server, domain: domain) }
    let(:attributes) { { updated_by_id: 1, enabled: true, daily_limit: 1, all_domains: true } }
    let!(:primary) { SMTPProvider.create!(**attributes, name: "Primary", connection_key: "ONE", priority: 10) }
    let!(:backup) { SMTPProvider.create!(**attributes, name: "Backup", connection_key: "TWO", priority: 20) }

    prepend_before do
      allow(ENV).to receive(:fetch).and_call_original
      allow(ENV).to receive(:fetch).with("POSTAL_SMTP_PROVIDER_ONE", nil).and_return("smtp://a:b@primary.test:587")
      allow(ENV).to receive(:fetch).with("POSTAL_SMTP_PROVIDER_TWO", nil).and_return("smtp://x:y@backup.test:465?ssl_mode=TLS")
    end

    before do
      SMTPRoutingPolicy.create!(id: 1, mode: "providers", updated_by_id: 1, domain_list: "example.com")
      allow(DNSResolver.local).to receive(:a).with("primary.test").and_return(["192.0.2.1"])
      allow(DNSResolver.local).to receive(:a).with("backup.test").and_return(["192.0.2.2"])
      expect(DNSResolver.local).not_to receive(:mx)
    end

    context "when the dequeuer processes scoped deliveries in the same batch" do
      let(:state) { MessageDequeuer::State.new }
      let(:application) { create(:credential, server: server) }
      let(:scope) { SMTPRoutingScope.for(server.organization, server, application) }

      before do
        primary.update!(daily_limit: 10)
        backup.update!(daily_limit: 10)
        SMTPRoutingScope.for(server.organization).update!(allowed_provider_ids: [primary.id, backup.id], updated_by_id: 1)
        scope.update!(rules: { "example.com" => [backup.id] }, updated_by_id: 1)
      end

      after { state.finished }

      def deliver(credential)
        outgoing = MessageFactory.outgoing(server, domain: domain, credential: credential)
        queued = create(:queued_message, :locked, message: outgoing)
        MessageDequeuer::OutgoingMessageProcessor.process(queued, logger: TestLogger.new, state: state)
        outgoing
      end

      it "selects different providers and counts successes for each identity, despite matching domain and IP" do
        other = create(:credential, server: server, type: "SMTP")
        expect(deliver(other).deliveries.last.details).to include("primary.test")
        expect(deliver(application).deliveries.last.details).to include("backup.test")
        expect(SMTPProviderStatistic.where(server_id: server.id).order(:smtp_provider_id)
                 .pluck(:credential_id, :smtp_provider_id, :accepted)).to eq([[other.id, primary.id, 1], [application.id, backup.id, 1]])
      end

      it "rechecks the policy for the same credential, ignoring the batch's old connection error" do
        state.send_result = SendResult.new { |result| result.type = "SoftFail" }
        expect(deliver(application).deliveries.last.details).to include("backup.test")
        scope.update!(rules: { "example.com" => [primary.id] })
        expect(deliver(application).deliveries.last.details).to include("primary.test")
      end

      context "when the primary connection initially fails" do
        let(:smtp_start_error) do
          failures = [SocketError]
          proc { |endpoint| failures.shift if endpoint.server.hostname == "primary.test" }
        end

        it "retries the primary for the next delivery despite a live backup session" do
          other = create(:credential, server: server)
          expect(deliver(other).deliveries.last.details).to include("backup.test")
          expect(deliver(other).deliveries.last.details).to include("primary.test")
          expect([primary.reload.used_today, backup.reload.used_today]).to eq([1, 1])
        end
      end

      it "defers an exhausted scope without charging the recipient or falling back to an unassigned relay" do
        scope.update!(daily_limit: 1)
        expect(deliver(application).deliveries.last.status).to eq("Sent")
        second = deliver(application)
        expect(second.deliveries.last.status).to eq("SoftFail")
        expect(second.queued_message.attempts).to eq(0)
        expect([primary.reload.used_today, backup.reload.used_today]).to eq([0, 1])
        expect(SMTPProviderStatistic.find_by!(credential_id: application.id, smtp_provider_id: 0).deferred).to eq(1)
      end
    end

    it "counts each completed submission on a reused connection" do
      primary.update!(daily_limit: 2)
      sender.start
      expect(SMTPProviderStatistic.count).to eq(0)
      2.times { sender.send_message(message) }
      expect(SMTPProviderStatistic.sole).to have_attributes(smtp_provider_id: primary.id, accepted: 2, backup: 0)
    end

    it "preserves acceptance if the statistics database write fails" do
      allow(SMTPProviderStatistic).to receive(:upsert).and_raise(ActiveRecord::StatementInvalid, "private data")
      expect(Postal.logger).to receive(:error).with("SMTP provider statistics unavailable (ActiveRecord::StatementInvalid)")
      sender.start
      expect(sender.send_message(message)).to have_attributes(type: "Sent", retry: nil)
    end

    it "attributes a backup when the first matching provider has already reached its quota" do
      primary.reserve_attempt!
      sender.start
      sender.send_message(message)
      expect(SMTPProviderStatistic.sole).to have_attributes(smtp_provider_id: backup.id, backup: 1, accepted: 1)
    end

    it "reserves per submission, switching providers mid-session and deferring when full" do
      expect(sender.start.server.hostname).to eq("primary.test")
      expect(primary.reload.used_today).to eq(0)
      expect(sender.send_message(message).type).to eq("Sent")
      expect(sender.send_message(message).type).to eq("Sent")
      expect(sender.endpoints.last.server.ssl_mode).to eq("TLS")
      expect(sender.send_message(message)).to have_attributes(type: "SoftFail", retry: 900, provider_deferred: true)
      expect([primary.reload.used_today, backup.reload.used_today]).to eq([1, 1])
      expect(SMTPProviderStatistic.find_by!(smtp_provider_id: primary.id)).to have_attributes(accepted: 1, backup: 0)
      expect(SMTPProviderStatistic.find_by!(smtp_provider_id: backup.id)).to have_attributes(accepted: 1, backup: 1)
      expect(SMTPProviderStatistic.find_by!(smtp_provider_id: 0)).to have_attributes(attempts: 0, deferred: 1)
    end

    it "checks paused providers before each submission and respects restricted backup coverage" do
      backup.update!(all_domains: false, domain_list: "other.example")
      expect(sender.start.server.hostname).to eq("primary.test")
      primary.update!(enabled: false)
      expect(sender.send_message(message).provider_deferred).to be(true)
      expect(primary.reload.used_today).to eq(0)
      expect(sender.endpoints.size).to eq(1)
    end

    it "never silently falls back to global relays or direct delivery after credential loss" do
      allow(ENV).to receive(:fetch).with("POSTAL_SMTP_PROVIDER_ONE", nil).and_return(nil)
      allow(ENV).to receive(:fetch).with("POSTAL_SMTP_PROVIDER_TWO", nil).and_return("smtp://a:b@test.invalid?ssl_mode=None")
      allow(described_class).to receive(:smtp_relays).and_return([SMTPClient::Server.new("primary.test")])
      expect(sender.start).to be(false)
      expect(sender.send_message(nil).provider_deferred).to be(true)
    end

    it "uses priority and exact domains without charging previews" do
      backup.update!(priority: 1, all_domains: false, domain_list: "EXAMPLE.com.")
      policy = SMTPRoutingPolicy.current
      expect(policy.provider_candidates("example.com").map(&:id)).to eq([backup.id, primary.id])
      expect(policy.route_for("sub.example.com")).to eq(:direct)
      expect(sender.start.server.hostname).to eq("backup.test")
      expect(backup.reload.used_today).to eq(0)
    end

    it "uses a distinct UTC day and leaves the settings revision unchanged" do
      Timecop.freeze(Time.utc(2026, 12, 19, 23, 59, 59)) do
        expect(primary.reserve_attempt!).to be(true)
        expect(primary.reserve_attempt!).to be(false)
      end
      Timecop.freeze(Time.utc(2026, 12, 20, 0, 0, 0)) do
        expect(primary.reserve_attempt!).to be(true)
        expect(primary.reload.used_today).to eq(1)
        expect(primary.lock_version).to eq(0)
      end
    end

    context "with a connection failure" do
      let(:smtp_start_error) { proc { |ep, _ssl| Errno::ECONNREFUSED.new if ep.server.hostname == "primary.test" } }

      it "selects the backup without charging the failed login" do
        expect(sender.start.server.hostname).to eq("backup.test")
        expect(sender.send_message(message).type).to eq("Sent")
        expect([primary.reload.used_today, backup.reload.used_today]).to eq([0, 1])
        expect(SMTPProviderStatistic.find_by!(smtp_provider_id: primary.id)).to have_attributes(connection_failures: 1, attempts: 0)
        expect(SMTPProviderStatistic.find_by!(smtp_provider_id: backup.id)).to have_attributes(accepted: 1, backup: 1)
      end
    end

    {
      Net::SMTPServerBusy => :temporary,
      Net::SMTPFatalError => :permanent,
      Net::ReadTimeout => :uncertain
    }.each do |error, counter|
      context "with #{error} during submission" do
        let(:smtp_send_message_error) { proc { error.new("synthetic") } }

        it "records one #{counter} outcome without using the backup" do
          sender.start
          sender.send_message(message)
          row = SMTPProviderStatistic.sole
          expect(row.smtp_provider_id).to eq(primary.id)
          expect(row.attempts).to eq(1)
          expect(row[counter]).to eq(1)
          expect(row.backup).to eq(0)
        end
      end
    end

    context "when submission may have reached the first provider" do
      let(:smtp_send_message_error) { proc { Errno::EPIPE.new } }

      it "keeps the reservation and does not replay via a backup" do
        endpoint = sender.start
        expect(endpoint).to receive(:send_message).with(anything, anything, anything, retry_on_connection_error: false).once.and_raise(Errno::EPIPE)
        expect(sender.send_message(message).type).to eq("SoftFail")
        expect([primary.reload.used_today, backup.reload.used_today]).to eq([1, 0])
        expect(SMTPProviderStatistic.sole).to have_attributes(uncertain: 1, temporary: 0, attempts: 1)
        expect(sender.endpoints.size).to eq(1)
      end
    end
  end

  describe "#send_message" do
    let(:server) { create(:server) }
    let(:domain) { create(:domain, server: server) }
    let(:dns_result) { [] }
    let(:message) { MessageFactory.outgoing(server, domain: domain) }

    let(:smtp_client_server) { SMTPClient::Server.new("mx1.example.com") }
    subject(:sender) { described_class.new("example.com", servers: [smtp_client_server]) }

    before do
      allow(DNSResolver.local).to receive(:a).with("mx1.example.com").and_return(dns_result)
      sender.start
    end

    context "when there is no current endpoint to use" do
      it "returns a SoftFail" do
        result = sender.send_message(message)
        expect(result).to be_a SendResult
        expect(result).to have_attributes(
          type: "SoftFail",
          retry: true,
          output: "",
          details: /No SMTP servers were available for example.com. No hosts to try./,
          connect_error: true
        )
      end
    end

    context "when there is an endpoint" do
      let(:dns_result) { ["1.2.3.4"] }

      context "it sends the message to the endpoint" do
        context "if the message is a bounce" do
          let(:message) { MessageFactory.outgoing(server, domain: domain) { |m| m.bounce = true } }

          it "sends an empty MAIL FROM" do
            sender.send_message(message)
            expect(sender.endpoints.last).to have_received(:send_message).with(
              kind_of(String),
              "",
              ["john@example.com"]
            )
          end
        end

        context "if the domain has a valid custom return path" do
          let(:domain) { create(:domain, return_path_status: "OK") }

          it "sends the custom return path as MAIL FROM" do
            sender.send_message(message)
            expect(sender.endpoints.last).to have_received(:send_message).with(
              kind_of(String),
              "#{server.token}@#{domain.return_path_domain}",
              ["john@example.com"]
            )
          end
        end

        context "if the domain has no valid custom return path" do
          it "sends the server default return path as MAIL FROM" do
            sender.send_message(message)
            expect(sender.endpoints.last).to have_received(:send_message).with(
              kind_of(String),
              "#{server.token}@#{Postal::Config.dns.return_path_domain}",
              ["john@example.com"]
            )
          end
        end

        context "if the sender has specified an RCPT TO" do
          subject(:sender) { described_class.new("example.com", servers: [smtp_client_server], rcpt_to: "custom@example.com") }

          it "sends the specified RCPT TO" do
            sender.send_message(message)
            expect(sender.endpoints.last).to have_received(:send_message).with(
              kind_of(String),
              kind_of(String),
              ["custom@example.com"]
            )
          end
        end

        context "if the sender has not specified an RCPT TO" do
          it "uses the RCPT TO from the message" do
            sender.send_message(message)
            expect(sender.endpoints.last).to have_received(:send_message).with(
              kind_of(String),
              kind_of(String),
              ["john@example.com"]
            )
          end
        end

        context "if the configuration says to add the Resent-Sender header" do
          it "adds the resent-sender header" do
            sender.send_message(message)
            expect(sender.endpoints.last).to have_received(:send_message).with(
              "Resent-Sender: #{server.token}@#{Postal::Config.dns.return_path_domain}\r\n#{message.raw_message}",
              kind_of(String),
              kind_of(Array)
            )
          end
        end

        context "if the configuration says to not add the Resent-From header" do
          before do
            allow(Postal::Config.postal).to receive(:use_resent_sender_header?).and_return(false)
          end

          it "does not add the resent-from header" do
            sender.send_message(message)
            expect(sender.endpoints.last).to have_received(:send_message).with(
              message.raw_message,
              kind_of(String),
              kind_of(Array)
            )
          end
        end
      end

      context "when the message is accepted" do
        it "returns a Sent result" do
          result = sender.send_message(message)
          expect(result).to be_a SendResult
          expect(result).to have_attributes(
            type: "Sent",
            details: "Message for john@example.com accepted by 1.2.3.4:25 (mx1.example.com)",
            output: "accepted"
          )
        end
      end

      context "when SMTP server is busy" do
        let(:smtp_send_message_error) { proc { Net::SMTPServerBusy.new("SMTP server was busy") } }

        it "returns a SoftFail" do
          result = sender.send_message(message)
          expect(result).to be_a SendResult
          expect(result).to have_attributes(
            type: "SoftFail",
            retry: true,
            details: /Temporary SMTP delivery error when sending/
          )
        end

        it "resets the endpoint SMTP sesssion" do
          sender.send_message(message)
          expect(sender.endpoints.last).to have_received(:reset_smtp_session)
        end
      end

      context "when the SMTP server returns an error if a retry time in seconds" do
        let(:smtp_send_message_error) { proc { Net::SMTPServerBusy.new("Try again in 30 seconds") } }

        it "returns a SoftFail with the retry time from the error" do
          result = sender.send_message(message)
          expect(result).to be_a SendResult
          expect(result).to have_attributes(
            type: "SoftFail",
            retry: 40
          )
        end
      end

      context "when the SMTP server returns an error if a retry time in minutes" do
        let(:smtp_send_message_error) { proc { Net::SMTPServerBusy.new("Try again in 5 minutes") } }

        it "returns a SoftFail with the retry time from the error" do
          result = sender.send_message(message)
          expect(result).to be_a SendResult
          expect(result).to have_attributes(
            type: "SoftFail",
            retry: 310
          )
        end
      end

      context "when there is an SMTP authentication error" do
        let(:smtp_send_message_error) { proc { Net::SMTPAuthenticationError.new("Denied") } }

        it "returns a SoftFail" do
          result = sender.send_message(message)
          expect(result).to be_a SendResult
          expect(result).to have_attributes(
            type: "SoftFail",
            details: /Temporary SMTP delivery error when sending/
          )
        end

        it "resets the endpoint SMTP sesssion" do
          sender.send_message(message)
          expect(sender.endpoints.last).to have_received(:reset_smtp_session)
        end
      end

      context "when there is a timeout" do
        let(:smtp_send_message_error) { proc { Net::ReadTimeout.new } }

        it "returns a SoftFail" do
          result = sender.send_message(message)
          expect(result).to be_a SendResult
          expect(result).to have_attributes(
            type: "SoftFail",
            details: /Temporary SMTP delivery error when sending/
          )
        end

        it "resets the endpoint SMTP sesssion" do
          sender.send_message(message)
          expect(sender.endpoints.last).to have_received(:reset_smtp_session)
        end
      end

      context "when there is an SMTP syntax error" do
        let(:smtp_send_message_error) { proc { Net::SMTPSyntaxError.new("Syntax error") } }

        it "returns a SoftFail" do
          result = sender.send_message(message)
          expect(result).to be_a SendResult
          expect(result).to have_attributes(
            type: "SoftFail",
            output: "Syntax error",
            details: /Temporary SMTP delivery error when sending/
          )
        end

        it "resets the endpoint SMTP sesssion" do
          sender.send_message(message)
          expect(sender.endpoints.last).to have_received(:reset_smtp_session)
        end
      end

      context "when there is an unknown SMTP error" do
        let(:smtp_send_message_error) { proc { Net::SMTPUnknownError.new("unknown error") } }

        it "returns a SoftFail" do
          result = sender.send_message(message)
          expect(result).to be_a SendResult
          expect(result).to have_attributes(
            type: "SoftFail",
            output: "unknown error",
            details: /Temporary SMTP delivery error when sending/
          )
        end

        it "resets the endpoint SMTP sesssion" do
          sender.send_message(message)
          expect(sender.endpoints.last).to have_received(:reset_smtp_session)
        end
      end

      context "when there is an fatal SMTP error" do
        let(:smtp_send_message_error) { proc { Net::SMTPFatalError.new("fatal error") } }

        it "returns a HardFail" do
          result = sender.send_message(message)
          expect(result).to be_a SendResult
          expect(result).to have_attributes(
            type: "HardFail",
            output: "fatal error",
            details: /Permanent SMTP delivery error when sending/
          )
        end

        it "resets the endpoint SMTP sesssion" do
          sender.send_message(message)
          expect(sender.endpoints.last).to have_received(:reset_smtp_session)
        end
      end

      context "when there is an unexpected error" do
        let(:smtp_send_message_error) { proc { ZeroDivisionError.new("divided by 0") } }

        it "returns a SoftFail" do
          result = sender.send_message(message)
          expect(result).to be_a SendResult
          expect(result).to have_attributes(
            type: "SoftFail",
            output: "divided by 0",
            details: /An error occurred while sending the message/
          )
        end

        it "resets the endpoint SMTP sesssion" do
          sender.send_message(message)
          expect(sender.endpoints.last).to have_received(:reset_smtp_session)
        end
      end
    end
  end

  describe "#finish" do
    let(:server) { SMTPClient::Server.new("custom.example.com") }

    subject(:sender) { described_class.new("example.com", servers: [server]) }

    let(:smtp_start_error) do
      proc do |endpoint|
        Errno::ECONNREFUSED if endpoint.ip_address == "1.2.3.4"
      end
    end

    before do
      allow(DNSResolver.local).to receive(:a).with("custom.example.com").and_return(["1.2.3.4", "2.3.4.5"])
      sender.start
    end

    it "calls finish_smtp_session on all endpoints" do
      sender.finish
      expect(sender.endpoints.size).to eq 2
      expect(sender.endpoints).to all have_received(:finish_smtp_session).at_least(:once)
    end
  end

  describe ".smtp_relays" do
    before do
      if described_class.instance_variable_defined?("@smtp_relays")
        described_class.remove_instance_variable("@smtp_relays")
      end
    end

    it "returns nil if smtp relays is nil" do
      allow(Postal::Config.postal).to receive(:smtp_relays).and_return(nil)
      expect(described_class.smtp_relays).to be nil
    end

    it "returns nil if there are no smtp relays" do
      allow(Postal::Config.postal).to receive(:smtp_relays).and_return([])
      expect(described_class.smtp_relays).to be nil
    end

    it "does not return relays where the host is nil" do
      allow(Postal::Config.postal).to receive(:smtp_relays).and_return([
                                                                         Hashie::Mash.new(host: nil, port: 25, ssl_mode: "Auto"),
                                                                         Hashie::Mash.new(host: "test.example.com", port: 25, ssl_mode: "Auto"),
                                                                       ])
      expect(described_class.smtp_relays).to match [kind_of(SMTPClient::Server)]
    end

    it "returns relays with options" do
      allow(Postal::Config.postal).to receive(:smtp_relays).and_return([
                                                                         Hashie::Mash.new(host: "test.example.com", port: 25, ssl_mode: "Auto"),
                                                                         Hashie::Mash.new(host: "test2.example.com", port: 2525, ssl_mode: "TLS"),
                                                                       ])
      expect(described_class.smtp_relays).to match [
        have_attributes(hostname: "test.example.com", port: 25, ssl_mode: "Auto"),
        have_attributes(hostname: "test2.example.com", port: 2525, ssl_mode: "TLS"),
      ]
    end

    it "returns relays with credentials when configured" do
      allow(Postal::Config.postal).to receive(:smtp_relays).and_return([
                                                                         Hashie::Mash.new(host: "relay.example.com", port: 587, ssl_mode: "STARTTLS", username: "relay-user", password: "relay-pass"),
                                                                       ])
      expect(described_class.smtp_relays).to match [
        have_attributes(hostname: "relay.example.com", port: 587, ssl_mode: "STARTTLS", username: "relay-user", password: "relay-pass"),
      ]
    end
  end
end
