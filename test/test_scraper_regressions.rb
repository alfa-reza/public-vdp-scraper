# frozen_string_literal: true

require "minitest/autorun"
require "vdp_atlas_scraper"

class TestScraperRegressions < Minitest::Test
  def test_country_and_org_type_classifiers
    assert_equal "GLOBAL", VdpAtlasScraper::Country.derive(["sub.example.de"], website: "https://example.com")
    assert_equal "GLOBAL", VdpAtlasScraper::Country.derive(["example.io"])
    assert_equal "ID", VdpAtlasScraper::Country.derive(["example.co.id"])
    assert_equal "GLOBAL", VdpAtlasScraper::Country.derive(["com.trendyol.go"])
    assert_equal "government", VdpAtlasScraper::OrgType.derive([], website: "https://kominfo.go.id")
    assert_equal "government", VdpAtlasScraper::OrgType.derive([], website: "https://www.admin.ch")
    assert_equal "government", VdpAtlasScraper::OrgType.derive([], website: "https://gov.il")
    assert_equal "education", VdpAtlasScraper::OrgType.derive([], website: "https://ugm.ac.id")
    assert_equal "unknown", VdpAtlasScraper::OrgType.derive([], website: "https://easy.ac")
  end

  def test_raw_host_of_vs_country_host_of
    assert_equal "bugcrowd.com", VdpAtlasScraper::Country.raw_host_of("https://bugcrowd.com/example/brief")
    assert_equal "", VdpAtlasScraper::Country.host_of("https://bugcrowd.com/example/brief")

    assert_equal "play.google.com", VdpAtlasScraper::Country.raw_host_of("https://play.google.com/store/apps/details?id=com.example")
    assert_equal "", VdpAtlasScraper::Country.host_of("https://play.google.com/store/apps/details?id=com.example")

    assert_equal "apps.apple.com", VdpAtlasScraper::Country.raw_host_of("https://apps.apple.com/app/id123")
    assert_equal "github.com", VdpAtlasScraper::Country.raw_host_of("https://github.com/org/repo")
    assert_equal "", VdpAtlasScraper::Country.raw_host_of("https://bugcrowd.com:443@other.example/example/brief")
  end

  def test_bugcrowd_absolute_brief_document_url
    bc = VdpAtlasScraper::Platforms::Bugcrowd.new
    assert_equal(
      "https://bugcrowd.com/example/brief.json",
      bc.send(:brief_document_url, "https://bugcrowd.com/example/brief")
    )
    assert_raises(RuntimeError) do
      bc.send(:brief_document_url, "https://evil.example/brief")
    end
    assert_raises(RuntimeError) do
      bc.send(:brief_document_url, "https://bugcrowd.com:443@other.example/brief")
    end
  end

  def test_bugcrowd_records_failed_id_when_fetch_program_returns_nil
    bc = VdpAtlasScraper::Platforms::Bugcrowd.new
    pages = {
      "https://bugcrowd.com/engagements.json?category=bug_bounty&sort_by=promoted&sort_direction=desc&page=1" => [
        { "engagements" => [{ "briefUrl" => "/engagements/forbidden-prog" }] }.to_json,
        200
      ],
      "https://bugcrowd.com/engagements.json?category=bug_bounty&sort_by=promoted&sort_direction=desc&page=2" => [
        { "engagements" => [] }.to_json,
        200
      ],
      "https://bugcrowd.com/engagements.json?category=vdp&sort_by=promoted&sort_direction=desc&page=1" => [
        { "engagements" => [] }.to_json,
        200
      ],
      "https://bugcrowd.com/engagements/forbidden-prog" => ["Forbidden", 403]
    }
    bc.define_singleton_method(:fetch) { |url, _ctx = nil| pages.fetch(url) }

    programs = bc.scrape
    assert_equal [], programs
    assert_equal ["bc-forbidden-prog"], bc.failed_ids
  end

  def test_whitehub_accepts_store_and_github_urls_and_parses_dotted_vnd
    wh = VdpAtlasScraper::Platforms::WhiteHub.new

    play_asset = wh.send(:classify_target, "https://play.google.com/store/apps/details?id=vn.example.app", "Android")
    assert_equal "web", play_asset["type"]
    assert_equal "https://play.google.com/store/apps/details?id=vn.example.app", play_asset["target"]

    apple_asset = wh.send(:classify_target, "https://apps.apple.com/vn/app/example/id123456", "iOS")
    assert_equal "https://apps.apple.com/vn/app/example/id123456", apple_asset["target"]

    gh_asset = wh.send(:classify_target, "https://github.com/example/repo", "Source")
    assert_equal "https://github.com/example/repo", gh_asset["target"]

    policy_assets = wh.send(:extract_assets_from_line, "Mobile: https://play.google.com/store/apps/details?id=vn.example.app and https://github.com/example/repo")
    assert_equal(
      ["https://play.google.com/store/apps/details?id=vn.example.app", "https://github.com/example/repo"],
      policy_assets.map { |a| a["target"] }
    )

    amt1, cur1, ok1 = wh.send(:reward_from_text, "Up to 1.500.000 VND")
    assert ok1
    assert_equal 1_500_000.0, amt1
    assert_equal "VND", cur1

    amt2, cur2, ok2 = wh.send(:reward_from_text, "Reward: VND 1.500.000")
    assert ok2
    assert_equal 1_500_000.0, amt2
    assert_equal "VND", cur2

    amt3, cur3, ok3 = wh.send(:reward_from_text, "10.000.000 VND")
    assert ok3
    assert_equal 10_000_000.0, amt3
    assert_equal "VND", cur3
  end

  def test_bugbase_not_in_scope_and_single_url_dedup_and_bounty_flag
    bb = VdpAtlasScraper::Platforms::Bugbase.new

    blob = <<~TEXT
      In scope
      https://example.com

      Not in scope
      https://excluded.example.com
    TEXT

    scope_in, scope_out = bb.send(:parse_scope, blob)
    assert_equal ["https://example.com"], scope_in.map { |a| a["target"] }
    assert_equal ["https://excluded.example.com"], scope_out.map { |a| a["target"] }

    offers, r_min, r_max, cur = bb.send(:bounty_info, {
      program_type: "bugbounty",
      bounty_low: "",
      bounty_medium: "",
      bounty_high: "",
      bounty_critical: ""
    })
    assert_equal true, offers
    assert_nil r_min
    assert_nil r_max
    assert_nil cur
  end

  def test_secuna_scope_sections
    sec = VdpAtlasScraper::Platforms::Secuna.new
    md = <<~MD
      # Program Policy
      Reference: https://policy-ref.example.org

      ## In Scope
      ### Websites
      app.example.com

      ## Out of Scope
      legacy.example.com

      ## Rules
      Do not attack other.example.net
    MD

    in_domains, out_domains = sec.send(:parse_scope_domains, md)
    assert_equal ["app.example.com"], in_domains
    assert_equal ["legacy.example.com"], out_domains
  end

  def test_intigriti_ignores_out_of_scope_domains_for_metadata
    ig = VdpAtlasScraper::Platforms::Intigriti.new
    h = {
      "companyHandle" => "acme",
      "handle" => "prog",
      "name" => "Acme Program",
      "minBounty" => { "value" => 100, "currency" => "EUR" },
      "maxBounty" => { "value" => 1000, "currency" => "EUR" }
    }
    sp = {
      "assetsCollection" => [
        {
          "createdAt" => 1,
          "content" => {
            "assetsAndGroups" => [
              { "name" => "company.de", "typeId" => 1, "bountyTierId" => 2 },
              { "name" => "agency.gov.uk", "typeId" => 1, "bountyTierId" => 5 },
              { "name" => "council.gov.uk", "typeId" => 1, "bountyTierId" => 5 }
            ]
          }
        }
      ]
    }

    prog = ig.send(:map_program, h, sp)
    assert_equal "DE", prog["country_code"]
    assert_equal "unknown", prog["org_type"]
    assert_equal 1, prog["scope_in_count"]
    assert_equal 2, prog["scope_out_count"]
  end

  def test_signalfisher_marks_enrichment_skipped_without_api_key
    prev = ENV["FIRECRAWL_API_KEY"]
    ENV["FIRECRAWL_API_KEY"] = ""
    sf = VdpAtlasScraper::Platforms::SignalFisher.new
    sf.instance_variable_set(:@enrichment_skipped, false)
    res = sf.firecrawl_bug_bounty_programs("2026-12-12", 0)
    assert_equal [], res
    assert_equal true, sf.enrichment_skipped
  ensure
    ENV["FIRECRAWL_API_KEY"] = prev
  end

  def test_hackenproof_scrapes_bounty_and_vdp_with_caches_and_failed_ids
    hp = VdpAtlasScraper::Platforms::Hackenproof.new
    company_calls = 0
    responses = {
      "https://hackenproof.com/programs-api/programs?not_audits=true&page=1&per_page=100" => [
        {
          "programs" => [
            { "slug" => "acme-bounty", "title" => "Acme Bounty", "state" => "published", "status" => { "name" => "Active" }, "min_bounty" => "100.0", "max_bounty" => "50000.0", "managed_by_company_name" => "HackenProof" },
            { "slug" => "forbidden-prog", "title" => "Forbidden Prog" }
          ],
          "next_page" => 2
        }.to_json,
        200
      ],
      "https://hackenproof.com/programs-api/programs?not_audits=true&page=2&per_page=100" => [
        {
          "programs" => [
            { "slug" => "acme-closed", "title" => "Acme Closed", "state" => "published", "status" => { "name" => "Completed" }, "min_bounty" => "0.0", "max_bounty" => "0.0", "managed_by_company_name" => "Acme" }
          ],
          "next_page" => nil
        }.to_json,
        200
      ],
      "https://hackenproof.com/programs-api/vdp_programs?page=1&per_page=100" => [
        {
          "programs" => [
            { "slug" => "uni-vdp", "title" => "Uni VDP", "program_type" => "vdp", "state" => "paused", "status" => { "name" => nil }, "managed_by_company_name" => "Hacken" }
          ],
          "next_page" => nil
        }.to_json,
        200
      ],
      "https://hackenproof.com/programs-api/programs/acme-bounty" => [
        {
          "slug" => "acme-bounty",
          "title" => "Acme Bounty",
          "company" => { "slug" => "acme" },
          "min_bounty" => "100.0",
          "max_bounty" => "50000.0",
          "state" => "published",
          "status" => { "name" => "Active" },
          "managed_by_company_name" => "HackenProof",
          "scopes" => [
            { "target" => "app.acme.de", "out_of_scope" => false },
            { "target" => "excluded.gov.uk", "out_of_scope" => true }
          ]
        }.to_json,
        200
      ],
      "https://hackenproof.com/programs-api/programs/forbidden-prog" => ["Forbidden", 403],
      "https://hackenproof.com/programs-api/programs/acme-closed" => [
        {
          "slug" => "acme-closed",
          "title" => "Acme Closed",
          "company" => { "slug" => "acme" },
          "min_bounty" => "0.0",
          "max_bounty" => "0.0",
          "state" => "published",
          "status" => { "name" => "Completed" },
          "managed_by_company_name" => "",
          "scopes" => [
            { "target" => "legacy.acme.de", "out_of_scope" => false }
          ]
        }.to_json,
        200
      ],
      "https://hackenproof.com/programs-api/vdp_programs/uni-vdp" => [
        {
          "slug" => "uni-vdp",
          "title" => "Uni VDP",
          "program_type" => "vdp",
          "company" => { "slug" => "uni" },
          "state" => "paused",
          "status" => { "name" => nil },
          "managed_by_company_name" => "Hacken",
          "scopes" => [
            { "target" => "https://portal.uni.ac.id", "out_of_scope" => false },
            { "target" => "excluded.gov.uk", "out_of_scope" => true }
          ]
        }.to_json,
        200
      ],
      "https://hackenproof.com/programs-api/companies/acme" => [
        { "website_link" => "https://acme.example.com/" }.to_json,
        200
      ],
      "https://hackenproof.com/programs-api/companies/uni" => [
        { "website_link" => "" }.to_json,
        200
      ]
    }
    hp.define_singleton_method(:fetch) do |url|
      company_calls += 1 if url == "https://hackenproof.com/programs-api/companies/acme"
      responses.fetch(url)
    end

    programs = hp.scrape
    assert_equal ["hp-forbidden-prog"], hp.failed_ids
    assert_equal 1, company_calls
    assert_equal 3, programs.length

    bounty, closed, vdp = programs
    assert_equal "hp-acme-bounty", bounty["id"]
    assert_equal "hackenproof", bounty["platform"]
    assert_equal "https://hackenproof.com/programs/acme-bounty", bounty["program_url"]
    assert_equal "https://acme.example.com/", bounty["website"]
    assert_equal "GLOBAL", bounty["country_code"]
    assert_equal "unknown", bounty["org_type"]
    assert_equal true, bounty["offers_bounties"]
    assert_equal 100.0, bounty["reward_min"]
    assert_equal 50_000.0, bounty["reward_max"]
    assert_equal "USD", bounty["reward_currency"]
    assert_equal 1, bounty["scope_in_count"]
    assert_equal 1, bounty["scope_out_count"]
    assert_equal "open", bounty["submission_state"]
    assert_equal true, bounty["managed"]

    assert_equal "closed", closed["submission_state"]
    assert_equal false, closed["managed"]
    assert_equal true, closed["offers_bounties"]
    assert_nil closed["reward_max"]
    assert_nil closed["reward_currency"]

    assert_equal "hp-uni-vdp", vdp["id"]
    assert_equal "https://hackenproof.com/vdp-programs/uni-vdp", vdp["program_url"]
    assert_nil vdp["website"]
    assert_equal "ID", vdp["country_code"]
    assert_equal "education", vdp["org_type"]
    assert_equal false, vdp["offers_bounties"]
    assert_nil vdp["reward_max"]
    assert_equal "paused", vdp["submission_state"]
    assert_equal true, vdp["managed"]

    assert_nil hp.send(:normalize_website, "bad url with space")
    assert_nil hp.send(:normalize_website, "https://user:pass@example.com")
    assert_equal "https://example.org", hp.send(:normalize_website, "example.org")
  end
end
