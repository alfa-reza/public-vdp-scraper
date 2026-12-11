# frozen_string_literal: true

require "net/http"
require "uri"
require "json"

module VdpAtlasScraper
  # Small HTTP client with persistent keep-alive connections, per-host
  # pacing, a cookie jar, and retries on 429/5xx.
  class HttpClient
    USER_AGENT = "vdp-atlas-scraper/0.1 (+https://github.com/alfa-reza/vdp-atlas)"

    Response = Struct.new(:status, :body, :headers)

    def initialize(pacing: 0.05)
      @pacing = pacing
      @last_request = {}
      @cookies = {}
      @connections = {}
    end

    def get(url, headers: {})
      request(:get, url, headers: headers)
    end

    def post_json(url, payload, headers: {})
      request(:post, url, body: JSON.generate(payload),
              headers: { "Content-Type" => "application/json" }.merge(headers))
    end

    def get_json(url, headers: {})
      resp = get(url, headers: headers)
      raise "GET #{url}: status #{resp.status}" unless resp.status == 200

      JSON.parse(resp.body)
    end

    private

    TRANSIENT_ERRORS = [
      Errno::ECONNRESET, Errno::ETIMEDOUT, Errno::ECONNREFUSED,
      Errno::EPIPE, Errno::EHOSTUNREACH, Net::OpenTimeout,
      Net::ReadTimeout, Net::HTTPBadResponse, SocketError, EOFError,
      OpenSSL::SSL::SSLError
    ].freeze

    def request(method, url, body: nil, headers: {}, redirects: 0)
      uri = URI.parse(url)
      unless %w[http https].include?(uri.scheme) && uri.host
        raise ArgumentError, "unsupported URL: #{url}"
      end

      attempts = 0
      loop do
        attempts += 1
        begin
          pace(uri.host)
          req = build_request(method, uri, body, headers)
          resp = perform_request(uri, req)
          store_cookies(uri, resp)
          status = resp.code.to_i
          if [301, 302, 303, 307, 308].include?(status) && resp["location"] && redirects < 5
            target = URI.join(url, resp["location"]).to_s
            next_method = [301, 302, 303].include?(status) ? :get : method
            return request(next_method, target, body: next_method == :get ? nil : body,
                           headers: headers, redirects: redirects + 1)
          end
          if status == 429 || status >= 500
            if attempts < 3
              sleep(retry_delay(resp, attempts))
              next
            end
            raise "GET #{url}: status #{status} after #{attempts} attempts"
          end
          return Response.new(status, resp.body.to_s, resp.each_header.to_h)
        rescue *TRANSIENT_ERRORS
          close_connection(uri)
          raise if attempts >= 3

          sleep(2**attempts)
        end
      end
    end

    def build_request(method, uri, body, headers)
      req = method == :post ? Net::HTTP::Post.new(uri) : Net::HTTP::Get.new(uri)
      req["User-Agent"] = USER_AGENT
      req["Accept"] = "application/json, text/html;q=0.9, */*;q=0.8"
      cookie = cookie_header(uri)
      req["Cookie"] = cookie if cookie
      headers.each { |k, v| req[k] = v }
      req.body = body if body
      req
    end

    def store_cookies(uri, resp)
      set_cookie = resp.get_fields("set-cookie")
      return unless set_cookie

      jar = (@cookies[uri.host] ||= {})
      set_cookie.each do |raw|
        parts = raw.split(";").map(&:strip)
        pair = parts.first
        next unless pair&.include?("=")

        name = pair.split("=").first
        secure = parts.any? { |a| a.casecmp?("secure") }
        jar[name] = { pair: pair, secure: secure }
      end
    end

    def cookie_header(uri)
      jar = @cookies[uri.host]
      return nil unless jar

      pairs = jar.values.reject { |c| c[:secure] && uri.scheme != "https" }.map { |c| c[:pair] }
      pairs.empty? ? nil : pairs.join("; ")
    end

    def perform_request(uri, req)
      key = connection_key(uri)
      conn = @connections[key]
      if conn.nil? || !conn.started?
        conn = Net::HTTP.new(uri.host, uri.port)
        conn.use_ssl = uri.scheme == "https"
        conn.open_timeout = 20
        conn.read_timeout = 60
        conn.keep_alive_timeout = 30
        conn.start
        @connections[key] = conn
      end
      conn.request(req)
    end

    def close_connection(uri)
      key = connection_key(uri)
      conn = @connections.delete(key)
      conn&.finish if conn&.started?
    rescue StandardError
      nil
    end

    def connection_key(uri)
      [uri.scheme, uri.host, uri.port]
    end

    def retry_delay(resp, attempts)
      ra = resp["retry-after"].to_s.strip
      if ra.match?(/\A\d+\z/)
        [ra.to_i, 30].min.clamp(1, 30)
      else
        2**attempts
      end
    end

    def pace(host)
      last = @last_request[host]
      if last
        wait = @pacing - (Time.now - last)
        sleep(wait) if wait.positive?
      end
      @last_request[host] = Time.now
    end
  end
end
