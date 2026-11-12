# frozen_string_literal: true

require "test/unit"
require_relative "../../lib/carray"

# A true / false keyword takes true, false or nil (nil reads as false).
# Another value is refused, where it used to be read as truthy: "no" kept
# the axis, header: 0 wrote the header.
class TestBooleanKeywords < Test::Unit::TestCase
  def setup
    @a = CA_INT32([[3, 1], [2, 4]])
    @f = CA_FLOAT64([1.0, 2.0, 3.0])
    @e = CA_FLOAT64([0.0, 1.5, 3.0])
    @df = CAFrame.new("a" => CA_INT32([1, 2]), "b" => CA_FLOAT64([1.0, 2.0]))
  end

  CASES = {
    "sum"        => ->(t, v) { t.instance_eval { @a.sum(axis: 0, keep_axis: v) } },
    "median"     => ->(t, v) { t.instance_eval { @a.median(axis: 0, keep_axis: v) } },
    "count"      => ->(t, v) { t.instance_eval { @a.count(1, axis: 0, keep_axis: v) } },
    "nunique"    => ->(t, v) { t.instance_eval { @a.nunique(axis: 0, keep_axis: v) } },
    "all"        => ->(t, v) { CA_BOOLEAN([true, false]).all(skip_masked: v) },
    "bin_to"     => ->(t, v) { t.instance_eval { @f.bin_to(@e, include_max: v) } },
    "histogram1d"=> ->(t, v) { t.instance_eval { @f.histogram1d(edges: @e, include_max: v) } },
    "categorize" => ->(t, v) { CA_OBJECT(%w[b a]).categorize(sort_labels: v) },
    "unique"     => ->(t, v) { t.instance_eval { @f.unique(sort: v) } },
    "meshgrid"   => ->(t, v) { t.instance_eval { CArray.meshgrid(@f, @f, sparse: v) } },
    "to_ca"      => ->(t, v) { t.instance_eval { @a.to_ca(writable: v) } },
    "rank_index" => ->(t, v) { t.instance_eval { @f.rank_index(descending: v) } },
    "to_csv"     => ->(t, v) { t.instance_eval { @df.to_csv(header: v) } },
    "from_csv"   => ->(t, v) { CAFrame.from_csv("a,b\n1,2\n", strip: v) },
  }.freeze

  CASES.each do |name, call|
    define_method("test_#{name}") do
      [true, false, nil].each { |v| assert_nothing_raised { call.(self, v) } }
      ["no", 1, 0, :yes].each do |v|
        e = assert_raise(ArgumentError) { call.(self, v) }
        assert_match(/: must be true or false \(got #{Regexp.escape(v.inspect)}\)/, e.message)
      end
    end
  end

  def test_message_names_the_method_and_keyword
    e = assert_raise(ArgumentError) { @a.sum(axis: 0, keep_axis: "no") }
    assert_equal 'sum: keep_axis: must be true or false (got "no")', e.message
  end
end
