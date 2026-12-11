# public-vdp-scraper

Scrapes public bug bounty and vulnerability disclosure programs from
bug bounty platforms and writes them as normalized JSON, one file per
platform, for the [VDP Atlas](https://github.com/alfa-reza/vdp-atlas)
platform dataset.

Written in Ruby, modeled on
[arkadiyt/bounty-targets](https://github.com/arkadiyt/bounty-targets):
one scraper class per platform under
`lib/public_vdp_scraper/platforms/`, shared HTTP and normalization
helpers, and a small CLI.

## Platforms

HackerOne, Bugcrowd (bug bounty and VDP categories), Intigriti,
YesWeHack, Immunefi, Bug Bounty CH (SignalFisher), GoBugFree, WhiteHub,
Bugbase, RedStorm, and Secuna.

RedStorm sits behind a Cloudflare bot check and Secuna pages are
JS-rendered, so both are fetched through the
[Firecrawl](https://docs.firecrawl.dev/sdks/ruby) Ruby SDK with the
stealth proxy when `FIRECRAWL_API_KEY` is set. SignalFisher uses the
same key to also list bug bounty programs that its public API omits.

## Usage

```sh
bundle install
bundle exec ruby bin/public-vdp-scraper --platform all --out data/platforms
bundle exec ruby bin/public-vdp-scraper --platform hackerone --limit 3 --out /tmp/out
```

Each run writes `<platform>.json` files whose records match the VDP
Atlas platform schema: id, platform, name, program URL, website,
country (derived passively from domains), bounty range, safe harbor
status as stated by the platform, in/out scope assets, submission
state, and sync date.

## License

Apache-2.0. The Firecrawl Ruby SDK dependency is MIT-licensed.
