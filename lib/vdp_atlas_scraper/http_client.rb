# frozen_string_literal: true

require "net/http"
require "uri"
require "json"
require "time"

module VdpAtlasScraper
  # Small HTTP client with persistent keep-alive connections, per-host
  # pacing, a cookie jar, and retries on 429/5xx.
  class HttpClient
    USER_AGENT = "vdp-atlas-scraper/0.1 (+https://github.com/alfa-reza/vdp-atlas)"
    SENSITIVE_HEADERS = %w[authorization cookie x-csrf-token proxy-authorization].freeze
    MAX_REDIRECTS = 5

    Response = Struct.new(:status, :body, :headers)

    def initialize(pacing: 0.05, max_retry_wait: 120)
      @pacing = pacing
      @max_retry_wait = max_retry_wait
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
      scheme = uri.scheme&.downcase
      unless %w[http https].include?(scheme) && !uri.host.to_s.empty?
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
          if [301, 302, 303, 307, 308].include?(status) && resp["location"]
            raise "too many redirects for #{url}" if redirects >= MAX_REDIRECTS

            target_uri = resolve_redirect_uri(uri, resp["location"])
            next_method = [301, 302, 303].include?(status) ? :get : method
            next_headers = same_origin?(uri, target_uri) ? headers : strip_sensitive_headers(headers)
            return request(next_method, target_uri.to_s, body: next_method == :get ? nil : body,
                           headers: next_headers, redirects: redirects + 1)
          end
          if status == 429 || status >= 500
            delay = retry_delay(resp, attempts)
            if attempts < 3 && delay
              sleep(delay)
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

    def resolve_redirect_uri(base_uri, location)
      target = URI.join(base_uri.to_s, location.to_s.strip)
      target_scheme = target.scheme&.downcase
      unless %w[http https].include?(target_scheme) && !target.host.to_s.empty?
        raise "unsupported redirect URL: #{target}"
      end
      if base_uri.scheme.downcase == "https" && target_scheme != "https"
        raise "refusing HTTPS to #{target_scheme.upcase} redirect: #{target}"
      end

      target
    rescue URI::InvalidURIError => e
      raise "invalid redirect location: #{e.message}"
    end

    def same_origin?(a, b)
      a.scheme.downcase == b.scheme.downcase &&
        a.host.downcase == b.host.downcase &&
        a.port == b.port
    end

    def strip_sensitive_headers(headers)
      headers.reject { |k, _| SENSITIVE_HEADERS.include?(k.to_s.downcase) }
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

      host = uri.host.downcase
      jar = (@cookies[host] ||= {})
      set_cookie.each do |raw|
        parts = raw.split(";").map(&:strip)
        pair = parts.first
        next unless pair&.include?("=")

        name = pair.split("=", 2).first
        secure = parts.any? { |a| a.casecmp?("secure") }
        path_attr = parts.find { |a| a.downcase.start_with?("path=") }
        cookie_path = path_attr ? path_attr.split("=", 2)[1].to_s.strip : default_cookie_path(uri.path)
        cookie_path = "/" if cookie_path.empty?
        jar[[name, cookie_path]] = { pair: pair, secure: secure, path: cookie_path }
      end
    end

    def default_cookie_path(req_path)
      return "/" if req_path.nil? || req_path.empty? || !req_path.start_with?("/")

      idx = req_path.rindex("/")
      idx && idx.positive? ? req_path[0...idx] : "/"
    end

    def cookie_header(uri)
      jar = @cookies[uri.host.downcase]
      return nil unless jar

      req_path = uri.path.to_s.empty? ? "/" : uri.path
      is_https = uri.scheme.downcase == "https"
      pairs = jar.values.select do |c|
        (!c[:secure] || is_https) && cookie_path_matches?(req_path, c[:path])
      end.map { |c| c[:pair] }
      pairs.empty? ? nil : pairs.join("; ")
    end

    def cookie_path_matches?(req_path, cookie_path)
      return true if cookie_path == "/"
      return true if req_path == cookie_path
      return req_path.start_with?(cookie_path) if cookie_path.end_with?("/")

      req_path.start_with?("#{cookie_path}/")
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
      delay = if ra.match?(/\A\d+\z/)
                ra.to_i.to_f
              elsif !ra.empty?
                begin
                  [Time.httpdate(ra) - Time.now, 0.0].max
                rescue ArgumentError
                  exponential_backoff_with_jitter(attempts)
                end
              else
                exponential_backoff_with_jitter(attempts)
              end
      return nil if delay > @max_retry_wait

      [delay, 0.5].max
    end

    def exponential_backoff_with_jitter(attempts)
      base = 2.0**attempts
      base + rand(0.0..(base * 0.5))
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
