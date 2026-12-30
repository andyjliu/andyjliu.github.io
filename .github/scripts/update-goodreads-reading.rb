#!/usr/bin/env ruby

require 'net/http'
require 'uri'
require 'nokogiri'
require 'json'
require 'fileutils'

# Configuration
USER_ID = ENV['GOODREADS_USER_ID'] || '146493162'
DATA_DIR = '_data'
DATA_FILE = File.join(DATA_DIR, 'goodreads-reading.json')
PREVIOUS_LIMIT = 3
READ_FETCH_LIMIT = 10
FETCH_ATTEMPTS = 3

# Goodreads retired the shelf RSS feeds (review/list_rss now returns 404), so shelves
# are read from the embeddable shelf widget instead. Two quirks of that endpoint:
#
# - Responses are cached per widget_id and the cache ignores every other parameter,
#   so a reused (or missing) widget_id can return a different shelf's books. Each
#   request therefore sends a fresh widget_id.
# - Bad requests still return HTTP 200, so a response is only trusted if the widget
#   links back to the shelf that was asked for.
#
# Anything else raises: a failed fetch must never be mistaken for an empty shelf.

def clean_title(title)
  # Remove parenthetical phrases at the end of titles
  title.gsub(/\s*\([^)]+\)\s*$/, '').strip
end

def book_identity(book)
  return nil if book.nil?

  bid = book['book_id'].to_s.strip
  return bid unless bid.empty?

  book['title'].to_s.strip
end

def widget_html(body)
  js = body[/var widget_code = '(.*?)'\s*\n\s*var widget_div/m, 1]
  raise 'response is not a shelf widget' unless js

  js.gsub(/\\(.)/m) { Regexp.last_match(1) == 'n' ? "\n" : Regexp.last_match(1) }
end

def widget_shelf(doc)
  href = doc.at_css('[class^="gr_custom_header"] a')&.[]('href')
  return nil unless href

  URI.decode_www_form(URI(href).query.to_s).to_h['shelf']
rescue URI::InvalidURIError
  nil
end

def parse_book(node)
  title_link = node.at_css('[class^="gr_custom_title"] a')
  title = clean_title(title_link ? title_link.text.strip : '')
  return nil if title.empty?

  author_link = node.at_css('[class^="gr_custom_author"] a')
  author = author_link ? author_link.text.gsub(/\s+/, ' ').strip : ''

  # The widget links to the review, not the book; the book id is only exposed in the
  # cover image URL (.../books/<timestamp>l/<book_id>._SX50_.jpg).
  cover = node.at_css('img')&.[]('src').to_s
  book_id = cover[%r{/books/\d+[a-z]?/(\d+)\.}, 1]

  url = if book_id
    "https://www.goodreads.com/book/show/#{book_id}"
  else
    title_link['href'].to_s.sub(/\?.*\z/, '')
  end

  { 'title' => title, 'author' => author, 'url' => url, 'book_id' => book_id }
end

# Returns the books on a shelf, most recent first ([] if the shelf is empty).
def fetch_shelf(shelf, sort:, limit:)
  uri = URI("https://www.goodreads.com/review/custom_widget/#{USER_ID}")
  uri.query = URI.encode_www_form(
    shelf: shelf,
    sort: sort,
    order: 'd',
    num_books: limit,
    widget_id: "#{Time.now.to_i}#{rand(1000..9999)}"
  )

  response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 10, read_timeout: 20) do |http|
    http.get(uri.request_uri, 'User-Agent' => 'Ruby')
  end
  raise "HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)

  doc = Nokogiri::HTML.fragment(widget_html(response.body.to_s.force_encoding('UTF-8').scrub))
  returned_shelf = widget_shelf(doc)
  raise "asked for shelf #{shelf.inspect}, got #{returned_shelf.inspect}" unless returned_shelf == shelf

  doc.css('[class^="gr_custom_each_container"]').map { |node| parse_book(node) }.compact
end

def fetch_shelf_with_retries(shelf, **options)
  attempts = 0
  begin
    attempts += 1
    fetch_shelf(shelf, **options)
  rescue StandardError => e
    raise "Failed to fetch #{shelf} shelf: #{e.message}" if attempts >= FETCH_ATTEMPTS

    STDERR.puts "Warning: #{shelf} shelf fetch failed (#{e.message}); retrying"
    sleep 5 * attempts
    retry
  end
end

begin
  currently_reading = fetch_shelf_with_retries('currently-reading', sort: 'date_added', limit: 5)
  read_shelf = fetch_shelf_with_retries('read', sort: 'date_read', limit: READ_FETCH_LIMIT)
rescue StandardError => e
  # Leave the data file untouched and fail the workflow run so the breakage is visible.
  STDERR.puts "Error: #{e.message}"
  exit 1
end

current_book = currently_reading.first

existing_data = {}
if File.exist?(DATA_FILE)
  begin
    existing_data = JSON.parse(File.read(DATA_FILE))
  rescue => e
    STDERR.puts "Warning: Failed to parse existing data file: #{e.message}"
  end
end

previous_titles = existing_data['previous_book_titles'] || []
old_current = existing_data['current_book']
old_last_read = existing_data['last_read_book']
last_seen_read_id = existing_data['last_seen_read_id']

# "Previously read" comes from two signals:
#
# 1. The current book changed (including disappearing): the old current book is done.
# 2. Books appeared at the top of the read shelf since the last run. This catches
#    books that were finished without ever being the current book at sync time.
#    The shelf is sorted by date read, and only books above the last one we saw are
#    taken, so editing an old review doesn't reshuffle what counts as recent.
current_changed = book_identity(old_current) != book_identity(current_book)
finished_current = current_changed && old_current && !old_current['title'].to_s.strip.empty? ? old_current : nil

read_ids = read_shelf.map { |book| book_identity(book) }
newly_read = if last_seen_read_id.nil?
  read_shelf.first(1) # first run with this signal: seed with the latest read
else
  read_shelf.first(read_ids.index(last_seen_read_id) || 0)
end

last_read_book = newly_read.first || finished_current || old_last_read

current_title = current_book ? current_book['title'] : nil
previous_titles = (newly_read.map { |book| book['title'] } + [finished_current && finished_current['title'].strip] + previous_titles)
  .compact
  .uniq
  .reject { |title| title == current_title }
  .take(PREVIOUS_LIMIT)

new_data = {
  'current_book' => current_book,
  'last_read_book' => last_read_book,
  'previous_book_titles' => previous_titles,
  'last_seen_read_id' => read_ids.first || last_seen_read_id,
  'last_updated' => Time.now.utc.strftime('%Y-%m-%dT%H:%M:%SZ')
}

data_changed = (new_data.to_json != existing_data.to_json)

FileUtils.mkdir_p(DATA_DIR)
File.write(DATA_FILE, JSON.pretty_generate(new_data))

puts 'Goodreads reading data updated'
puts "Current book: #{current_book ? current_book['title'] : 'None'}"
puts "Last read book: #{last_read_book ? last_read_book['title'] : 'None'}"
puts "Previous titles: #{previous_titles.inspect}"
puts "Data changed: #{data_changed}"

exit 0
