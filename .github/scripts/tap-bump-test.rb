# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"

class TapBumpTest < Minitest::Test
  SCRIPT = File.expand_path("tap-bump.rb", __dir__)
  SHA = "a" * 64
  NEW_SHA = "b" * 64
  FORMULA = <<~FORMULA
    class Marsdawn < Formula
      url "https://github.com/redtear1115/mars-dawn-kit/archive/refs/tags/0.7.9.tar.gz"
      sha256 "#{SHA}"
      license "Apache-2.0"

      resource "example" do
        url "https://example.com/archive/refs/tags/0.7.9.tar.gz"
        sha256 "#{SHA}"
      end
    end
  FORMULA
  BOTTLE = <<~BOTTLE.gsub(/^/, "  ").chomp
    bottle do
      root_url "https://example.com/marsdawn-0.7.9"
      sha256 cellar: :any_skip_relocation, arm64_sequoia: "#{SHA}"
    end
  BOTTLE

  def run_bump(source, version = "0.7.10", sha = NEW_SHA)
    Dir.mktmpdir do |dir|
      file = File.join(dir, "marsdawn.rb")
      File.binwrite(file, source)
      output, status = Open3.capture2e(RbConfig.ruby, SCRIPT, file, version, sha)
      yield output, status, File.binread(file)
    end
  end

  def bumped
    FORMULA.sub("0.7.9.tar.gz", "0.7.10.tar.gz").sub(SHA, NEW_SHA)
  end

  def with_bottle
    FORMULA.sub("\n  resource", "\n#{BOTTLE}\n\n  resource")
  end

  def assert_bumps(source, expected = bumped)
    run_bump(source) do |output, status, result|
      assert status.success?, output
      assert_equal expected, result
    end
  end

  def assert_refuses(source, message, version = "0.7.10", sha = NEW_SHA)
    run_bump(source, version, sha) do |output, status, result|
      refute status.success?
      assert_includes output, message
      assert_equal source, result
    end
  end

  def test_bumps_without_bottle
    assert_bumps FORMULA
  end

  def test_removes_bottle
    assert_bumps with_bottle
  end

  def test_removes_revision
    assert_bumps with_bottle.sub("\n\n  bottle", "\n\n  revision 2\n\n  bottle")
    assert_bumps FORMULA.sub("\n  license", "\n  revision 2\n  license")
  end

  def test_leaves_no_blank_line_before_the_closing_end
    last = FORMULA.delete_suffix("end\n")
    assert_bumps "#{last}\n  revision 2\nend\n"
    assert_bumps "#{last}\n#{BOTTLE}\nend\n"
    assert_bumps "#{last}\n  revision 2\n\n#{BOTTLE}\nend\n"
    assert_bumps "#{last}\n  revision 2\nend\n".gsub("\n", "\r\n"), bumped.gsub("\n", "\r\n")
  end

  def test_preserves_crlf
    assert_bumps with_bottle.gsub("\n", "\r\n"), bumped.gsub("\n", "\r\n")
  end

  def test_invalid_version
    ["v0.7.10", "0.7", "0.7.10.1", "0.7.10\n"].each do |version|
      assert_refuses FORMULA, "Version must be X.Y.Z", version
    end
  end

  def test_invalid_checksum
    ["B" * 64, "g" * 64, "a" * 63].each do |sha|
      assert_refuses FORMULA, "64 lowercase hex", "0.7.10", sha
    end
  end

  def test_missing_or_duplicate_top_level_url
    line = FORMULA.lines.find { |entry| entry.start_with?("  url ") }
    ["", line * 2, line.sub("refs/tags", "heads")].each do |replacement|
      assert_refuses FORMULA.sub(line, replacement), "exactly one top-level url"
    end
  end

  def test_missing_or_duplicate_top_level_checksum
    line = FORMULA.lines.find { |entry| entry.start_with?("  sha256 ") }
    ["", line * 2].each do |replacement|
      assert_refuses FORMULA.sub(line, replacement), "exactly one top-level sha256"
    end
  end

  def test_unterminated_bottle
    assert_refuses with_bottle.sub(BOTTLE, BOTTLE.delete_suffix("\n  end")), "Unterminated"
  end

  def test_multiple_bottle_blocks
    assert_refuses with_bottle.sub(BOTTLE, "#{BOTTLE}\n\n#{BOTTLE}"), "at most one"
  end

  def test_version_must_increase
    ["0.7.8", "0.7.9", "0.7.09"].each do |version|
      assert_refuses FORMULA, "strictly newer", version
    end
  end
end
