# frozen_string_literal: true

require "time"

module Lutaml
  module Model
    module Type
      class TimeWithoutDate < Value
        def self.cast(value, _options = {})
          return super if Utils.uninitialized?(value)
          return nil if value.nil?

          time = parse_time(value)
          return nil unless time

          # Neutral date so values do not depend on the day they were
          # parsed; only the time-of-day components are significant.
          ::Time.new(1, 1, 1, time.hour, time.min,
                     time.sec + time.subsec, time.utc_offset)
        rescue ArgumentError
          nil
        end

        def self.parse_time(value)
          case value
          when ::Time then value
          when ::DateTime then value.to_time
          else
            # Check if input has invalid hour format (24:00:00 or higher)
            if value.to_s =~ /^(\d+):/
              hour = ::Regexp.last_match(1).to_i
              return nil if hour >= 24
            end

            ::Time.parse(value.to_s)
          end
        end
        private_class_method :parse_time

        def self.serialize(value)
          return nil if value.nil?

          value = cast(value)
          value.strftime("%H:%M:%S") # Format as HH:MM:SS
        end

        # XSD type for TimeWithoutDate
        #
        # @return [String] xs:time
        def self.default_xsd_type
          "xs:time"
        end
      end
    end
  end
end
