# frozen_string_literal: true
#
# An object array stored into a Face is read as the values it holds, one
# cell at a time through the Face's write hook, as a Ruby Array is and as a
# cell written by itself is.  So the values to_type(:object) gives can be
# written back, and a value the hook refuses (a Float into a time) is
# refused here too.  A plain numeric array is still the storage: integer
# cells as they are, other cells refused.

require "test/unit"
require "date"
require_relative "../../lib/carray"

class TestFaceStoreObjectArray < Test::Unit::TestCase

  class Price < CAObject
    def initialize(amounts)
      super(CA_INT64, amounts.shape, parent: amounts, face: true)
    end
  end

  def times
    CArray.time(%w[2024-01-01 2024-01-02 2024-01-03], unit: :D)
  end

  def strings(a) = a.to_a.map { |e| UNDEF.equal?(e) ? e : e.to_s }

  def test_the_values_to_type_object_gives_are_written_back
    t = times
    src = t.flip.to_type(:object)
    t[] = src
    assert_equal %w[2024-01-03 2024-01-02 2024-01-01], strings(t)

    d = CA_INT64([1, 2, 3]).timedelta(unit: :D)
    d[] = d.flip.to_type(:object)
    assert_equal %w[3D 2D 1D], strings(d)
  end

  def test_an_object_array_is_written_as_a_ruby_array_and_as_single_cells
    values = [Time.utc(2025, 1, 1), "2025-01-02", Date.new(2025, 1, 3)]
    a = times; a[] = CA_OBJECT(values)
    b = times; b[] = values
    c = times; values.each_with_index { |v, i| c[i] = v }
    assert_equal %w[2025-01-01 2025-01-02 2025-01-03], strings(a)
    assert_equal strings(b), strings(a)
    assert_equal strings(c), strings(a)
  end

  def test_an_integer_cell_is_refused_as_a_single_cell_is
    t = times
    assert_raise(TypeError) { t[] = CA_OBJECT([0, 1, 2]) }
    assert_raise(TypeError) { t[0] = 0 }
    assert_equal %w[2024-01-01 2024-01-02 2024-01-03], strings(t)
  end

  def test_a_value_the_hook_refuses_is_refused
    t = times
    assert_raise(TypeError) { t[] = CA_OBJECT([0.5, 1.5, 2.5]) }
    assert_raise(TypeError) { t[0] = 0.5 }
    assert_equal %w[2024-01-01 2024-01-02 2024-01-03], strings(t)
    assert_raise(ArgumentError) { t[] = CA_OBJECT(%w[x y z]) }
    assert_raise(TypeError) { t[] = CA_OBJECT([CA_INT64([1]).timedelta(unit: :D)[0]] * 3) }
  end

  def test_a_masked_cell_stays_masked
    t = times
    src = t.flip.to_type(:object)
    src[1] = UNDEF
    t[] = src
    assert_equal ["2024-01-03", UNDEF, "2024-01-01"], strings(t)
  end

  def test_a_part_of_a_face
    t = times
    t[1..2] = CA_OBJECT([Time.utc(2030, 1, 1), "2030-01-02"])
    assert_equal %w[2024-01-01 2030-01-01 2030-01-02], strings(t)
  end

  def test_a_two_dimensional_face
    t = CArray.time(%w[2024-01-01 2024-01-02 2024-01-03 2024-01-04], unit: :D).reshape(2, 2)
    t[] = t.transpose.to_type(:object)
    assert_equal %w[2024-01-01 2024-01-03 2024-01-02 2024-01-04], strings(t.flatten)
  end

  def test_a_ruby_face
    pr = Price.new(CA_INT64([1, 2, 3]))
    pr[] = CA_OBJECT([5, 6, 7])
    assert_equal [5, 6, 7], pr.to_a
  end

  def test_a_plain_numeric_array_is_refused_and_ticks_take_it
    t = times
    assert_raise(TypeError) { t[] = CA_INT64([0, 1, 2]) }
    assert_raise(TypeError) { t[] = CA_FLOAT64([0, 1, 2]) }
    t.ticks[] = CA_INT64([0, 1, 2])
    assert_equal %w[1970-01-01 1970-01-02 1970-01-03], strings(t)
  end
end
