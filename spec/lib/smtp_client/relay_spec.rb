# frozen_string_literal: true

require "rails_helper"
require "socket"
require "timeout"

# A loopback-only SMTP peer. No DNS, external credentials or public CA required.
RSpec.describe "Authenticated SMTP relays" do
  let(:mode) { "Auto" }
  let(:hostname) { "relay.example.test" }
  let(:trusted) { true }
  let(:advertise_starttls) { true }
  let(:advertise_login) { true }
  let(:reject_login) { false }
  let(:listener) { TCPServer.new("127.0.0.1", 0) }
  let(:events) { [] }
  let(:relay) do
    SMTPClient::Server.new(hostname, port: listener.addr[1], ssl_mode: mode, username: "test+user", password: "test+pass")
  end
  let(:endpoint) do
    # Keep the test trust store out of the application's cached TLS context.
    client = Class.new(SMTPClient::Endpoint)
    client.ssl_context_with_verify.cert_store.add_cert(certificate) if trusted
    client.new(relay, "127.0.0.1")
  end
  let(:sender) { SMTPSender.new("example.test") }

  before(:all) do
    @key = OpenSSL::PKey::RSA.new(2048)
    @certificate = OpenSSL::X509::Certificate.new
    @certificate.version = 2
    @certificate.serial = 1
    @certificate.subject = @certificate.issuer = OpenSSL::X509::Name.parse("/CN=relay.example.test")
    @certificate.public_key = @key.public_key
    @certificate.not_before = Time.now - 60
    @certificate.not_after = Time.now + 3600
    @certificate.add_extension(OpenSSL::X509::ExtensionFactory.new.create_extension("subjectAltName", "DNS:relay.example.test"))
    @certificate.sign(@key, OpenSSL::Digest.new("SHA256"))
  end

  attr_reader :certificate

  before do
    allow(Postal::Config.postal).to receive(:smtp_relay_domains).and_return(["example.test"])
    expect(DNSResolver.local).not_to receive(:mx)
    allow(SMTPSender).to receive(:smtp_relays).and_return([relay])
    allow(relay).to receive(:endpoints).and_return([endpoint])
    allow(Postal::Config.smtp_client).to receive(:read_timeout).and_return(3)
  end

  def encrypt(socket)
    context = OpenSSL::SSL::SSLContext.new
    context.cert = certificate
    context.key = @key
    ssl = OpenSSL::SSL::SSLSocket.new(socket, context)
    ssl.accept
    events << :tls
    ssl
  end

  def serve
    socket = listener.accept
    io = mode == "TLS" ? encrypt(socket) : socket
    io.write("220 relay.example.test ESMTP\r\n")
    while (line = io.gets)
      case line.chomp
      when /\AEHLO /
        io.write("250-relay.example.test\r\n")
        io.write("250-STARTTLS\r\n") if io == socket && advertise_starttls
        io.write("250-AUTH LOGIN\r\n") if advertise_login
        io.write("250 OK\r\n")
      when "STARTTLS"
        events << :starttls
        io.write("220 Ready\r\n")
        io = encrypt(socket)
      when "AUTH LOGIN"
        events << :login
        io.write("334 VXNlcm5hbWU6\r\n")
        raise "Unexpected username" unless io.gets.chomp == Base64.strict_encode64("test+user")

        io.write("334 UGFzc3dvcmQ6\r\n")
        raise "Unexpected password" unless io.gets.chomp == Base64.strict_encode64("test+pass")

        io.write(reject_login ? "535 rejected test+pass\r\n" : "235 OK\r\n")
      when "MAIL FROM:<sender@example.test>", "RCPT TO:<recipient@example.test>"
        io.write("250 OK\r\n")
      when "DATA"
        io.write("354 Send data\r\n")
        body = io.gets("\r\n.\r\n")
        raise "Missing synthetic message" unless body&.include?("Subject: relay test")

        events << :data
        io.write("250 Queued\r\n")
      when "QUIT"
        io.write("221 Bye\r\n")
        break
      else
        raise "Unexpected SMTP command"
      end
    end
  rescue OpenSSL::SSL::SSLError
    events << :tls_rejected
  ensure
    socket&.close
  end

  def exercise_relay
    peer = Thread.new { serve }
    Timeout.timeout(10) do
      result = sender.start
      yield result if block_given?
      sender.finish
      peer.value
      result
    end
  ensure
    listener.close
    peer&.kill
    peer&.join
  end

  it "submits a managed message with the private connection and charges one recipient" do
    url = "smtp://test+user:test+pass@relay.example.test:#{listener.addr[1]}?ssl_mode=STARTTLS"
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with("POSTAL_SMTP_PROVIDER_LOCAL", nil).and_return(url)
    allow(DNSResolver.local).to receive(:a).with(hostname).and_return(["127.0.0.1"])
    allow(DNSResolver.local).to receive(:aaaa).with(hostname).and_return([])
    allow(SMTPClient::Endpoint).to receive(:ssl_context_with_verify).and_return(endpoint.class.ssl_context_with_verify)
    allow(SMTPSender).to receive(:smtp_relays).and_return(nil)
    provider = SMTPProvider.create!(name: "Test", connection_key: "LOCAL", updated_by_id: 1, all_domains: true, enabled: true)
    SMTPRoutingPolicy.create!(id: 1, updated_by_id: 1, mode: "providers", domain_list: "example.test")
    message = double("Message", id: 2, bounce: false, raw_message: "Subject: relay test\r\n\r\nTest",
                                rcpt_to: "recipient@example.test", server: double("Server", token: "sender", id: 1),
                                domain: double("Domain", return_path_status: "OK", return_path_domain: "example.test"))
    exercise_relay do |session|
      expect(session.server.port).to eq(listener.addr[1])
      expect(sender.send_message(message).type).to eq("Sent")
    end
    expect(events).to eq [:starttls, :tls, :login, :data]
    expect(provider.reload.used_today).to eq(1)
  end

  it "delivers a synthetic message to the local relay after authentication" do
    exercise_relay do |session|
      receipt = session.send_message("Subject: relay test\r\n\r\nTest", "sender@example.test", "recipient@example.test")
      expect(receipt.status).to eq "250"
    end
    expect(events).to eq [:starttls, :tls, :login, :data]
  end

  it "requires STARTTLS before LOGIN in Auto mode" do
    expect(exercise_relay).to eq(endpoint)
    expect(events).to eq [:starttls, :tls, :login]
  end

  context "with implicit TLS" do
    let(:mode) { "TLS" }

    it "negotiates TLS before the greeting" do
      expect(exercise_relay).to eq(endpoint)
      expect(events).to eq [:tls, :login]
    end
  end

  shared_examples "no authentication" do
    it "does not send credentials or retry in cleartext" do
      expect(endpoint).to receive(:start_smtp_session).once.and_call_original
      expect(exercise_relay).to be(false)
      expect(events).not_to include(:login)
    end
  end

  context "without STARTTLS" do
    let(:advertise_starttls) { false }
    include_examples "no authentication"
  end

  context "without LOGIN" do
    let(:advertise_login) { false }
    include_examples "no authentication"
  end

  context "with an untrusted certificate" do
    let(:trusted) { false }
    include_examples "no authentication"
  end

  context "with a valid chain for the wrong host" do
    let(:hostname) { "wrong.example.test" }
    include_examples "no authentication"
  end

  context "with rejected credentials" do
    let(:reject_login) { true }

    it "reports a temporary failure without storing the server's AUTH reply" do
      expect(exercise_relay).to be(false)
      expect(events).to eq [:starttls, :tls, :login]
      result = sender.send_message(nil)
      expect(result).to have_attributes(type: "SoftFail", retry: true, output: "SMTP relay authentication failed")
    end
  end
end
