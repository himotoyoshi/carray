# Every iterator takes p in the forms CArray#percentile takes, and answers in
# the form p was written in: one p gives one answer, an Array of p an Array
# of answers, several p (or a CArray of p) one CArray with the p axes in
# front.  quantile takes no p.

require "test/unit"
require "carray"

class TestIteratorPercentileForms < Test::Unit::TestCase
  def iterators
    v = CArray.float64(6).seq!(1)
    cat = CA_INT32([0, 1, 0, 1, 0, 1]).categorize
    h = CArray.float64(3, 6).seq!(1)
    mon = CA_INT32([0, 1, 0]).categorize
    {
      "blocks"             => [v.blocks(2), {}],
      "windows"            => [v.windows(-1..1), {}],
      "slab"               => [h[nil, :>], {}],
      "categorical"        => [v.group_by_category(cat), {}],
      "categorical axis:"  => [h.group_by_category(cat), { axis: 1 }],
      "segments"           => [v.segments(lengths: [2, 4]), {}],
      "key windows"        => [v.windows(on: CA_INT64([0, 1, 2, 3, 4, 5]), before: 1), {}],
      "group"              => [h[mon, nil], { axis: :group }],
    }
  end

  def test_forms_of_p
    iterators.each do |name, (it, kw)|
      p25 = it.percentile(25, **kw)
      p75 = it.percentile(75, **kw)
      assert_kind_of CArray, p25, name
      two = it.percentile(25, 75, **kw)
      assert_equal [2] + p25.shape, two.shape, name
      assert_equal p25.to_a, two[0, false].to_a, name
      assert_equal p75.to_a, two[1, false].to_a, name
      list = it.percentile([25, 75], **kw)
      assert_equal [p25.to_a, p75.to_a], list.map(&:to_a), name
      grid = it.percentile(CA_FLOAT64([[25], [75]]), **kw)
      assert_equal [2, 1] + p25.shape, grid.shape, name
      assert_equal p75.to_a, grid[1, 0, false].to_a, name
    end
  end

  def test_quantile_takes_no_p
    iterators.each do |name, (it, kw)|
      e = assert_raise(ArgumentError, name) { it.quantile(50, **kw) }
      assert_match(/\Aquantile: takes no positional arguments \(got 1\); .*use percentile\(p\)/, e.message, name)
      assert_equal 5, it.quantile(**kw).size, name
    end
  end

  # A CScalar p is one p, as an operator takes a CScalar as a scalar.
  def test_a_cscalar_p_is_one_p
    a = CA_FLOAT64([1, 2, 3, 4])
    s = CScalar.new(:float64)
    s[0] = 50.0
    assert_equal 2.5, a.percentile(s)
    assert_equal [1.5, 3.5], CA_FLOAT64([[1, 2], [3, 4]]).percentile(s, axis: 1).to_a
    assert_equal [2.5, 3.25], a.percentile(s, 75).to_a
    assert_equal [1.5, 3.5], a.blocks(2).percentile(s).to_a
    u = CScalar.new(:float64)
    u[0] = UNDEF
    assert_raise(ArgumentError) { a.percentile(u) }
  end
end
