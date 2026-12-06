#!/usr/bin/env ruby
# Writes the most-listened artist of the past 7 days (rolling) from ListenBrainz
# to _data/listening.yml. ListenBrainz listens are public, so no API token is needed.

require 'net/http'
require 'json'
require 'yaml'
require 'fileutils'

USER = ENV['LISTENBRAINZ_USER'].to_s.strip
DATA_DIR = '_data'
DATA_FILE = File.join(DATA_DIR, 'listening.yml')
PREVIOUS_LIMIT = 3
WINDOW_SECONDS = 7 * 24 * 60 * 60
PAGE_SIZE = 1000 # API maximum
MAX_PAGES = 20
API = 'https://api.listenbrainz.org/1'

if USER.empty?
  STDERR.puts 'LISTENBRAINZ_USER is not set. Exiting.'
  exit 0
end

def get_json(path, params = {})
  uri = URI("#{API}#{path}")
  uri.query = URI.encode_www_form(params) unless params.empty?
  res = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 15, read_timeout: 30) do |http|
    http.get(uri.request_uri, 'User-Agent' => 'personal-website-listening-updater')
  end
  raise "HTTP #{res.code}: #{res.body.to_s[0, 200]}" unless res.is_a?(Net::HTTPSuccess)
  JSON.parse(res.body)
end

# Page backwards from now until we pass the 7-day cutoff.
cutoff = Time.now.to_i - WINDOW_SECONDS
listens = []
max_ts = nil
begin
  MAX_PAGES.times do
    params = { count: PAGE_SIZE }
    params[:max_ts] = max_ts if max_ts
    page = get_json("/user/#{URI.encode_www_form_component(USER)}/listens", params).dig('payload', 'listens') || []
    break if page.empty?
    listens.concat(page.select { |l| l['listened_at'].to_i >= cutoff })
    oldest = page.map { |l| l['listened_at'].to_i }.min
    break if oldest < cutoff || page.size < PAGE_SIZE
    max_ts = oldest
  end
rescue => e
  STDERR.puts "Warning: ListenBrainz request failed: #{e.message}"
  exit 0
end

if listens.empty?
  puts 'No listens in the past 7 days. Exiting without changes.'
  exit 0
end

# Split a listen into its individual credited artists, so a collab like
# "Ninajirachi, DJ_Dave" counts toward each artist rather than as its own name.
def credited_artists(meta)
  info = meta['additional_info'] || {}
  names = Array(info['artist_names'])
  unless names.empty?
    spotify_ids = Array(info['spotify_artist_ids'])
    return names.each_with_index.map { |n, i| { name: n, url: spotify_ids[i] } }
  end

  mapped = Array(meta.dig('mbid_mapping', 'artists'))
  unless mapped.empty?
    return mapped.map do |a|
      { name: a['artist_credit_name'], url: a['artist_mbid'] && "https://listenbrainz.org/artist/#{a['artist_mbid']}/" }
    end
  end

  [{ name: meta['artist_name'], url: nil }]
end

# Tally by artist; ties go to whoever was played most recently.
stats = Hash.new { |h, k| h[k] = { count: 0, last: 0, url: nil } }
listens.each do |l|
  credited_artists(l['track_metadata'] || {}).each do |a|
    name = a[:name].to_s.strip
    next if name.empty?
    s = stats[name]
    s[:count] += 1
    s[:last] = [s[:last], l['listened_at'].to_i].max
    s[:url] ||= a[:url]
  end
end

artist_name, top = stats.max_by { |_, s| [s[:count], s[:last]] }
if artist_name.nil?
  puts 'No artist names in recent listens. Exiting without changes.'
  exit 0
end

artist_url = top[:url] ||
             "https://musicbrainz.org/search?type=artist&query=#{URI.encode_www_form_component(artist_name)}"

existing = {}
if File.exist?(DATA_FILE)
  begin
    existing = YAML.load_file(DATA_FILE) || {}
  rescue => e
    STDERR.puts "Warning: Failed to parse #{DATA_FILE}: #{e.message}"
  end
end

previous = existing['previous_artists'] || []
old_artist = existing['artist']
if old_artist && old_artist != artist_name
  previous = ([old_artist] + previous).uniq.take(PREVIOUS_LIMIT)
end

out = {
  'artist' => artist_name,
  'url' => artist_url,
  'plays' => top[:count],
  'profile' => "https://listenbrainz.org/user/#{USER}/",
  'updated' => Time.now.utc.strftime('%Y-%m-%d'),
  'previous_artists' => previous
}

FileUtils.mkdir_p(DATA_DIR)
File.write(DATA_FILE, out.to_yaml)

puts "Top artist (past 7 days, #{listens.size} listens): #{artist_name} (#{top[:count]} plays)"
puts "Previous artists: #{previous.inspect}"
