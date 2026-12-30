require 'jekyll'
require 'json'

module GoodreadsReading
  # Exposes _data/goodreads-reading.json as site.data['goodreads_reading'].
  #
  # The file is the only source: it is refreshed daily by
  # .github/scripts/update-goodreads-reading.rb, which also tracks reading history
  # that can't be re-derived from Goodreads at build time. A null `current_book`
  # means nothing is on the currently-reading shelf, not that the data is missing.
  class GoodreadsReadingGenerator < Jekyll::Generator
    safe true
    priority :low

    def generate(site)
      # Check if goodreads_reading is enabled
      return unless site.config['goodreads_reading'] && site.config['goodreads_reading']['enabled']

      data = {}
      data_file = File.join(site.source, '_data', 'goodreads-reading.json')
      if File.exist?(data_file)
        begin
          data = JSON.parse(File.read(data_file))
          Jekyll.logger.info 'Goodreads Reading:', 'Loaded from cache file'
        rescue => e
          Jekyll.logger.warn 'Goodreads Reading:', "Failed to read cache file: #{e.message}"
        end
      else
        Jekyll.logger.warn 'Goodreads Reading:', "#{data_file} not found"
      end

      site.data['goodreads_reading'] = {
        'current_book' => data['current_book'],
        'last_read_book' => data['last_read_book'],
        'previous_book_titles' => data['previous_book_titles'] || []
      }
    end
  end
end
