require "test/unit"
require "carray"

# CAFrame#unmask takes the fill as CArray#unmask does: a value after the
# columns, or the method as method:. A positional Symbol is a value, so an
# object column can be filled with one; a method name given as a value is
# refused with a pointer to method:.
class TestCAFrameUnmaskMethodKeyword < Test::Unit::TestCase

  def frame
    a = CA_FLOAT64([1, 2, 3]); a[1] = UNDEF
    o = CA_OBJECT([:p, nil, :q]); o[1] = UNDEF
    CAFrame.new("a" => a, "o" => o, "k" => CA_INT32([1, 1, 2]))
  end

  def test_method_keyword
    assert_equal [1.0, 1.0, 3.0], frame.unmask("a", method: :forward)["a"].to_a
    assert_equal [1.0, 3.0, 3.0], frame.unmask("a", method: :backward)["a"].to_a
    assert_equal [1.0, 2.0, 3.0], frame.unmask("a", method: :linear)["a"].to_a
    df = frame.unmask(method: :forward)
    assert_equal [1.0, 1.0, 3.0], df["a"].to_a
    assert_equal [:p, :p, :q], df["o"].to_a
  end

  def test_a_positional_symbol_is_a_value
    assert_equal [:p, :forward, :q], frame.unmask("o", :forward)["o"].to_a
    e = assert_raise(TypeError) { frame.unmask("a", :forward) }
    assert_match(/to fill by a method, pass method: :forward/, e.message)
  end

  def test_hashes_of_values_and_of_methods
    df = frame.unmask("a" => 0.0, "o" => :z)
    assert_equal [1.0, 0.0, 3.0], df["a"].to_a
    assert_equal [:p, :z, :q], df["o"].to_a
    df = frame.unmask(method: { "a" => :linear, "o" => :backward })
    assert_equal [1.0, 2.0, 3.0], df["a"].to_a
    assert_equal [:p, :q, :q], df["o"].to_a
  end

  def test_refusals
    assert_raise(ArgumentError) { frame.unmask("a", method: :ffill) }
    assert_raise(ArgumentError) { frame.unmask(method: { "a" => :ffill }) }
    assert_raise(ArgumentError) { frame.unmask("a" => 0.0, method: :forward) }
    assert_raise(ArgumentError) { frame.unmask("a", method: { "a" => :forward }) }
  end

  def test_grouped
    df = frame
    df.group_by("k").unmask("a", method: :forward)
    assert_equal [1.0, 1.0, 3.0], df["a"].to_a
    df = frame
    df.group_by("k").unmask("o", :z)
    assert_equal [:p, :z, :q], df["o"].to_a
    df = frame
    df.group_by("k").unmask(method: { "o" => :forward })
    assert_equal [:p, :p, :q], df["o"].to_a
  end
end
