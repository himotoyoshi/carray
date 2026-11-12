# spec_ai/test_real_imag_views.rb
#
# `real` and `imag` of a complex array return a new view on every call.
# Writing through any of them updates the array; freezing one, or giving it
# attributes, reaches neither the array nor later calls.  A copy made by
# `dup` or `clone` writes to itself.
#
# For a real array `imag` is a new array of zeros on every call.

require "test/unit"
require "carray"

class TestRealImagViews < Test::Unit::TestCase

  def complex
    CArray.cmplx128(3) { |i| Complex(i, 10 + i) }
  end

  def test_new_view_on_each_call
    a = complex
    assert_not_same a.real, a.real
    assert_not_same a.imag, a.imag
    a.real[0] = 5
    a.imag[0] = 6
    assert_equal Complex(5, 6), a[0]
  end

  def test_freezing_a_view_leaves_the_array_writable
    a = complex
    a.real.freeze
    a.imag.freeze
    a.real = 7
    a.imag[1] = 8
    assert_equal [Complex(7, 10), Complex(7, 8), Complex(7, 12)], a.to_a
    assert_false a.real.frozen?
  end

  def test_dup_writes_to_itself
    a = complex
    a.real ; a.imag
    b = a.dup
    b.real = 100
    b.imag = -1
    assert_equal [Complex(0, 10), Complex(1, 11), Complex(2, 12)], a.to_a
    assert_equal [Complex(100, -1)] * 3, b.to_a
  end

  def test_clone_writes_to_itself
    a = complex
    a.real ; a.imag
    c = a.clone
    c.real = 100
    c.imag = -1
    assert_equal [Complex(0, 10), Complex(1, 11), Complex(2, 12)], a.to_a
    assert_equal [Complex(100, -1)] * 3, c.to_a
  end

  def test_dup_of_a_view
    a = complex
    v = a[0..1]
    v.real
    w = v.dup
    assert_not_same v.real, w.real
    w.real = 7                      # a view's dup shares the parent, by design
    assert_equal [7.0, 7.0, 2.0], a.real.to_a
  end

  def test_real_array
    x = CArray.float64(3).seq!
    x.real ; x.imag
    y = x.dup
    y.real[0] = 9.0
    assert_equal [0.0, 1.0, 2.0], x.to_a
    assert_equal [9.0, 1.0, 2.0], y.to_a
  end

  def test_imag_of_a_real_array_is_new_each_time
    x = CArray.float64(3).seq!
    i = x.imag
    assert_not_same i, x.imag
    i[0] = 9.0
    assert_equal [0.0, 0.0, 0.0], x.imag.to_a
    assert_equal :float64, x.imag.data_type
  end

  def test_no_instance_variables
    a = complex
    a.real ; a.imag
    assert_equal [], a.instance_variables
  end

end
