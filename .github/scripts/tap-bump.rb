# frozen_string_literal: true

abort "Usage: ruby tap-bump.rb <formula path> <version X.Y.Z> <sha256>" unless ARGV.size == 3
path, version, sha256 = ARGV
abort "Version must be X.Y.Z (digits only)" unless version.match?(/\A[0-9]+\.[0-9]+\.[0-9]+\z/)
abort "SHA256 must be 64 lowercase hex characters" unless sha256.match?(/\A[0-9a-f]{64}\z/)

# Match the standard Homebrew formula layout (two spaces for class-level directives).
lines = File.binread(path).lines
urls = lines.each_index.select { |i| lines[i].match?(/\A  url\b/) }
checksums = lines.each_index.select { |i| lines[i].match?(/\A  sha256\b/) }
url_pattern = %r{\A  url (["'])https?://[^"'\s]+/archive/refs/tags/([0-9]+\.[0-9]+\.[0-9]+)\.tar\.gz\1[ \t]*\r?\n?\z}
sha_pattern = /\A  sha256 (["'])([^"'\r\n]+)\1[ \t]*\r?\n?\z/
url = url_pattern.match(lines[urls.first]) if urls.one?
checksum = sha_pattern.match(lines[checksums.first]) if checksums.one?
abort "Expected exactly one top-level url ending in /archive/refs/tags/X.Y.Z.tar.gz" unless url
abort "Expected exactly one top-level sha256 string" unless checksum

bottles = lines.each_index.select { |i| lines[i].match?(/\A  bottle do[ \t]*(?:#.*)?\r?\n?\z/) }
abort "Expected at most one top-level bottle block" if bottles.size > 1

removals = lines.each_index.select { |i| lines[i].match?(/\A  revision [0-9]+[ \t]*(?:#.*)?\r?\n?\z/) }.map { |i| i..i }
if bottles.one?
  start = bottles.first
  finish = ((start + 1)...lines.size).find { |i| lines[i].match?(/\A(?: {0,2})[^\s#]/) }
  unless finish && lines[finish].match?(/\A  end[ \t]*(?:#.*)?\r?\n?\z/)
    abort "Unterminated top-level bottle block"
  end
  removals << (start..finish)
end

if (version.split(".").map(&:to_i) <=> url[2].split(".").map(&:to_i)) <= 0
  abort "New version #{version} must be strictly newer than #{url[2]}"
end

lines[urls.first][url.begin(2)...url.end(2)] = version
lines[checksums.first][checksum.begin(2)...checksum.end(2)] = sha256
removals.sort_by(&:begin).reverse_each do |range|
  lines.slice!(range)
  i = range.begin
  next unless i.positive? && lines[i - 1].strip.empty?

  lines.delete_at(i) while lines[i] && lines[i].strip.empty?
  # Nothing indented follows (the class's closing `end`, or the end of the file): the blank line
  # that separated the removed lines from what came before them would be left dangling, so drop it.
  next unless lines[i].nil? || lines[i].match?(/\A\S/)

  while i.positive? && lines[i - 1].strip.empty?
    i -= 1
    lines.delete_at(i)
  end
end
File.binwrite(path, lines.join)
