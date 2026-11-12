require "test/unit"
require "carray"

# keep_axis: true with no axis keeps every axis as length 1, as sum does
# (nunique used to ignore it and give an Integer).
class TestNuniqueKeepAxisWithoutAxis < Test::Unit::TestCase
  def test_every_axis_kept
    m = CA_FLOAT64([[1, 2], [3, 3]])
    r = m.nunique(keep_axis: true)
    assert_equal [1, 1], r.shape
    assert_equal [[3]], r.to_a
    assert_equal 3, m.nunique
  end
end
