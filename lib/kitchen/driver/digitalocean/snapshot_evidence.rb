# frozen_string_literal: true

require "time" unless defined?(Time.now.iso8601)

module Kitchen
  module Driver
    class Digitalocean
      # Strict comparisons for identifiers and dates received as JSON.
      module SnapshotEvidence
        private

        # @return [Boolean] true only for a positive integer, never a float
        def valid_id?(id)
          id.is_a?(Integer) && id > 0
        end

        # @return [Time] provider or receipt timestamp with an explicit zone
        def timestamp(value)
          unless value.is_a?(String) && value.match?(/(?:Z|[+-]\d\d:\d\d)\z/)
            raise ActionFailed, "Missing or invalid snapshot timestamp"
          end

          Time.iso8601(value)
        rescue ArgumentError
          raise ActionFailed, "Invalid snapshot timestamp", cause: nil
        end

        # @return [Boolean] both region representations agree when reported
        def matching_region?(expected, slug, nested_slug)
          [slug, nested_slug].compact.all? { |reported| reported == expected }
        end
      end
    end
  end
end
