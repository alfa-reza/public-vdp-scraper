# frozen_string_literal: true

require "json"
require "uri"

module VdpAtlasScraper
  # Shared GraphQL session, cursor pagination, URL normalization, and GID
  # decoding helpers for HackerOne platform adapters.
  module HackerOneBase
    DIRECTORY_PAGE_URL = "https://hackerone.com/directory/programs"
    GRAPHQL_URL = "https://hackerone.com/graphql"
    CSRF_RE = /name="csrf-token"\s+content="([^"]+)"/
    B64_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

    attr_reader :failed_ids

    def initialize(http: nil)
      @injected_http = http
    end

    private

    def new_session
      @http = @injected_http || HttpClient.new
      resp = @http.get(DIRECTORY_PAGE_URL)
      raise "#{self.class.platform_name} directory page: status #{resp.status}" unless resp.status == 200

      csrf = resp.body.to_s[CSRF_RE, 1]
      raise "#{self.class.platform_name}: csrf token not found on directory page" if csrf.nil?

      @csrf = csrf
    end

    def graphql(query, vars)
      resp = @http.post_json(
        GRAPHQL_URL,
        { "query" => query, "variables" => vars },
        headers: { "X-Csrf-Token" => @csrf }
      )
      raise "#{self.class.platform_name} graphql: status #{resp.status}" unless resp.status == 200

      begin
        envelope = JSON.parse(resp.body)
      rescue JSON::ParserError => e
        raise "#{self.class.platform_name} graphql: #{e.message}"
      end
      raise "#{self.class.platform_name} graphql: invalid response envelope" unless envelope.is_a?(Hash)

      errors = envelope["errors"]
      raise "#{self.class.platform_name} graphql errors: #{JSON.generate(errors)}" if errors && !errors.empty?

      data = envelope["data"]
      raise "#{self.class.platform_name} graphql: missing data object" unless data.is_a?(Hash)

      data
    end

    def validate_connection_page!(node, seen_cursors:, context:)
      raise "#{self.class.platform_name}: #{context}: missing connection object" unless node.is_a?(Hash)

      nodes = node["nodes"]
      raise "#{self.class.platform_name}: #{context}: missing nodes array" unless nodes.is_a?(Array)

      page_info = node["pageInfo"]
      raise "#{self.class.platform_name}: #{context}: missing pageInfo" unless page_info.is_a?(Hash)

      has_next = page_info["hasNextPage"]
      unless [true, false].include?(has_next)
        raise "#{self.class.platform_name}: #{context}: invalid hasNextPage (#{has_next.inspect})"
      end

      return [nodes, nil] unless has_next

      end_cursor = page_info["endCursor"]
      cursor_str = end_cursor.is_a?(String) ? end_cursor.strip : ""
      raise "#{self.class.platform_name}: #{context}: missing endCursor with hasNextPage=true" if cursor_str.empty?
      raise "#{self.class.platform_name}: #{context}: repeated cursor #{cursor_str.inspect}" if seen_cursors[cursor_str]

      seen_cursors[cursor_str] = true
      [nodes, cursor_str]
    end

    def fetch_directory(query)
      teams = []
      after = nil
      seen_cursors = {}
      loop do
        data = graphql(query, { "after" => after })
        nodes, next_cursor = validate_connection_page!(
          data["teams"],
          seen_cursors: seen_cursors,
          context: "directory teams"
        )
        teams.concat(nodes)
        break if next_cursor.nil?

        after = next_cursor
      end
      teams.each_with_index.sort_by { |t, i| [numeric_gid(t["id"]), i] }.map(&:first)
    end

    def normalize_http_url(raw)
      val = raw.to_s.strip
      return nil if val.empty? || val.match?(/\s/)

      uri = URI.parse(val)
      return nil unless %w[http https].include?(uri.scheme&.downcase) && !uri.host.to_s.empty?

      val
    rescue URI::InvalidURIError
      nil
    end

    # Decodes HackerOne global IDs (e.g. gid://hackerone/Engagements::Legacy/<n>,
    # gid://hackerone/ExternalProgram/<n>); undecodable IDs return 0.
    def numeric_gid(gid)
      raw = decode_base64(gid.to_s)
      return 0 if raw.nil?

      rest = raw.sub(%r{\Agid://hackerone/[^/]+/}, "")
      rest.match?(/\A-?\d+\z/) ? rest.to_i : 0
    end

    # StdEncoding base64 decode without external gem dependency.
    def decode_base64(s)
      s = s.delete("\r\n")
      return nil unless (s.length % 4).zero?
      return nil unless s.match?(/\A[A-Za-z0-9+\/]*={0,2}\z/)

      padding = s.end_with?("==") ? 2 : (s.end_with?("=") ? 1 : 0)
      core = padding.positive? ? s[0...-padding] : s
      out = String.new(encoding: Encoding::BINARY)
      acc = 0
      nbits = 0
      core.each_char do |c|
        v = B64_ALPHABET.index(c)
        return nil if v.nil?

        acc = (acc << 6) | v
        nbits += 6
        next unless nbits >= 8

        nbits -= 8
        out << ((acc >> nbits) & 0xff)
        acc &= (1 << nbits) - 1 if nbits.positive?
      end
      out
    end
  end
end
