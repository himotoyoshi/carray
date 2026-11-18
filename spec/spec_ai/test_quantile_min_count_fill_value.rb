require "test/unit"
require "carray"

# quantile is percentile at 0, 25, 50, 75 and 100, and takes the keywords
# percentile takes: min_count: and fill_value:, on an array, on each
# iterator, and on a frame.
class TestQuantileMinCountFillValue < Test::Unit::TestCase

  def setup
    @a = CA_FLOAT64([1, 2, 3, 4])
    @k = CA_INT32([0, 0, 1, 1])
  end

  def five (x) = [x] * 5

  def test_array
    assert_equal five(UNDEF), @a.quantile(min_count: 5)
    assert_equal five(0.0), @a.quantile(min_count: 5, fill_value: 0.0)
    assert_equal [1.0, 1.75, 2.5, 3.25, 4.0], @a.quantile(min_count: 4)
    m = CA_FLOAT64([[1, 2], [3, 4]])
    assert_equal five([UNDEF, UNDEF]), m.quantile(axis: 0, min_count: 3).map(&:to_a)
    assert_raise(ArgumentError) { @a.quantile(zzz: 1) }
  end

  def test_iterators_agree_with_percentile
    its = {
      "blocks"   => @a.blocks(2),
      "windows"  => @a.windows(-1..1),
      "slab"     => CA_FLOAT64([[1, 2], [3, 4]])[:>, nil],
      "category" => @a.group_by_category(@k.categorize),
      "segments" => @a.segments(lengths: [2, 2]),
      "group"    => CA_FLOAT64([[1, 2], [3, 4]])[CA_INT32([0, 1]).categorize, nil],
      "key"      => @a.windows(on: CA_FLOAT64([0, 1, 2, 3]), before: 1),
    }
    its.each do |name, it|
      [{ min_count: 2 }, { min_count: 3, fill_value: -1.0 }].each do |kw|
        want = [0, 25, 50, 75, 100].map { |p| it.percentile(p, **kw) }
        got = it.quantile(**kw)
        assert_equal want.map { |x| x.respond_to?(:to_a) ? x.to_a : x },
                     got.map { |x| x.respond_to?(:to_a) ? x.to_a : x }, "#{name} #{kw}"
      end
    end
  end

  def test_frames
    df = CAFrame.new("a" => @a, "k" => @k)
    assert_equal [UNDEF], df.quantile("a", min_count: 5)["a_p50"].to_a
    assert_equal [0.0], df.quantile("a", min_count: 5, fill_value: { "a" => 0.0 })["a_p50"].to_a
    assert_equal [2.5], df.quantile("a")["a_p50"].to_a
    assert_equal [-1.0, -1.0],
                 df.group_by("k").quantile("a", min_count: 3, fill_value: -1.0)["a_p50"].to_a
    w = df.windows(on: "a", before: 1).quantile("a", min_count: 3)
    assert_equal [UNDEF] * 4, w["a_p50"].to_a
    assert_raise(ArgumentError) { df.quantile("a", zzz: 1) }
  end
end
