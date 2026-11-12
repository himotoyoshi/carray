# spec_ai/test_rng_stable_sequence.rb
#
# What a CArray::Rng seed repeats.  For a given seed, #bits and #random
# give the same sequence in every version and on every machine (the
# published xoshiro256++ sequence is pinned in test_carray_random.rb).
# A fill with `rng:` takes its draws in the row-major order of the cells,
# the real part of a complex cell first, and uses only exact arithmetic,
# so random! and shuffle! fill the same values everywhere.  The values
# below are that promise: a change to them is a change to the sequence,
# to be named in the CHANGELOG.  randomn is not pinned to the bit, since
# it goes through log, sqrt and cos, which may differ between machines in
# the last place.

require "test/unit"
require "carray"

class TestRngStableSequence < Test::Unit::TestCase

  def rng = CArray::Rng.new(seed: 2026)

  def test_a_float_fill
    assert_equal [0.4270010221773205, 0.6140892676704854, 0.7219597607395053],
                 CArray.float64(3).random!(rng: rng).to_a
  end

  def test_fills_continue_one_sequence
    r = rng
    CArray.float64(3).random!(rng: r)
    assert_equal [1, 1, 2, 5, 5, 3], CArray.int32(6).random!(1..6, rng: r).to_a
    assert_equal [true, false, false, false, false, true],
                 CArray.boolean(6).random!(rng: r).to_a
    assert_equal [326180914162, 961511545957, 315964340449],
                 CArray.int64(3).random!(-10**12, 10**12, rng: r).to_a
    assert_equal [7, 5, 4, 6, 1, 2, 3, 0],
                 CArray.int32(8).seq!.shuffle!(rng: r).to_a
    assert_equal [[0, 1, 2, 3], [4, 6, 5, 7], [9, 11, 8, 10]],
                 CArray.int32(3, 4).seq!.shuffle!(axis: 1, rng: r).to_a
    assert_equal 2590161698072870190, r.bits
  end

  def test_a_fill_is_its_single_draws_in_row_major_order
    a = CArray.float64(2, 3).random!(rng: rng)
    r = rng
    assert_equal Array.new(6) { r.random }, a.to_a.flatten
  end

  def test_a_view_is_filled_in_its_own_row_major_order
    base = CArray.float64(3, 4)
    base[nil, (1..2)].random!(rng: rng)
    r = rng
    assert_equal Array.new(6) { r.random }, base[nil, (1..2)].to_a.flatten
  end

  def test_the_real_part_of_a_complex_cell_is_drawn_first
    r = rng
    u = Array.new(4) { r.random }
    assert_equal [Complex(u[0], u[1]), Complex(u[2], u[3])],
                 CArray.cmplx128(2).random!(rng: rng).to_a
    assert_equal [Complex(-1 + 2 * u[0], -1 + 2 * u[1]),
                  Complex(-1 + 2 * u[2], -1 + 2 * u[3])],
                 CArray.cmplx128(2).random!(-1.0, 1.0, rng: rng).to_a
    c64 = CArray.cmplx64(2).random!(rng: rng).to_a
    assert_equal [u[0], u[2]].map { |x| [x].pack("f").unpack1("f") },
                 c64.map(&:real)
    assert_equal [u[1], u[3]].map { |x| [x].pack("f").unpack1("f") },
                 c64.map(&:imaginary)
  end
end
