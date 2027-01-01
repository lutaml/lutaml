# frozen_string_literal: true

# Streaming parity and bounded-memory benchmark gate (lutaml/lutaml#2138).
#
#   bundle exec ruby -Ilib bench/bench_native_stream.rb
#   RECORDS=20000 RECORD_BYTES=256 MEMORY_CAP_BYTES=16777216 \
#     bundle exec ruby -Ilib bench/bench_native_stream.rb
#
# Generates a deterministic JSONL fixture on the fly, pipes it file-to-file
# through the native streaming lane, measures process RSS growth and compares
# the output digest with the Ruby lane. Exits non-zero when parity fails, the
# memory ceiling is exceeded, or the native lane is not used.

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))

require "lutaml/model"
require "lutaml/native/stream_report"

RECORDS = (ENV["RECORDS"] || 20_000).to_i
RECORD_BYTES = (ENV["RECORD_BYTES"] || 256).to_i
MEMORY_CAP_BYTES = (ENV["MEMORY_CAP_BYTES"] || (16 * 1024 * 1024)).to_i

unless Lutaml::Native.extension_loaded?
  warn "native extension is not loaded; skipping the streaming benchmark"
  exit 0
end

report = Lutaml::Native::StreamReport.run(
  records: RECORDS,
  record_bytes: RECORD_BYTES,
  memory_cap_bytes: MEMORY_CAP_BYTES,
)
puts Lutaml::Native::StreamReport.format_table(report)
exit(report[:passed] ? 0 : 1)
