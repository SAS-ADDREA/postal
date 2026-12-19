# frozen_string_literal: true

module SMTPClient
  class Server

    attr_reader :hostname
    attr_reader :port
    attr_reader :username
    attr_reader :password
    attr_reader :ssl_mode

    def initialize(hostname, port: 25, ssl_mode: SSLModes::AUTO, username: nil, password: nil)
      @hostname = hostname
      @port = port
      @ssl_mode = ssl_mode == "STARTLS" ? SSLModes::STARTTLS : ssl_mode
      @username = username
      @password = password
      return unless authentication?

      raise ArgumentError, "Incomplete SMTP credentials" if username.blank? || password.blank?

      @ssl_mode = SSLModes::STARTTLS if @ssl_mode == SSLModes::AUTO
      return if [SSLModes::STARTTLS, SSLModes::TLS].include?(@ssl_mode)

      raise ArgumentError, "SMTP authentication requires TLS"
    end

    def authentication?
      !@username.nil? || !@password.nil?
    end

    def inspect
      "#<#{self.class} #{@hostname}:#{@port} ssl_mode=#{@ssl_mode} authentication=#{authentication?}>"
    end

    # Return all IP addresses for this server by resolving its hostname.
    # IPv6 addresses will be returned first.
    #
    # @return [Array<SMTPClient::Endpoint>]
    def endpoints
      ips = []

      DNSResolver.local.aaaa(@hostname).each do |ip|
        ips << Endpoint.new(self, ip)
      end

      DNSResolver.local.a(@hostname).each do |ip|
        ips << Endpoint.new(self, ip)
      end

      ips
    end

  end
end
