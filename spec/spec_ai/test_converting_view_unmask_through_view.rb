require 'test/unit'
require 'carray'

# A value written into the masked cells of a converting view (a fake, a
# writable cast, a byte swap, a bitfield) reaches the root and clears the mask, also
# when the view sits on a parent whose mask is a view (a transpose, a
# grid, a stepped block).
class TestConvertingViewUnmaskThroughView < Test::Unit::TestCase

  VIEWS = {
    "transpose"     => ->(x) { x.transpose },
    "index array"   => ->(x) { x[CA_INT32([1, 0]), nil] },
    "stepped block" => ->(x) { x[nil, (0..2).step(2)] },
  }

  CONVERTERS = {
    "fake"       => [->(x) { x.fake(:uint32) },                     99],
    "cast"       => [->(x) { CArray.wrap_writable(x, CA_FLOAT64) }, 99],
    "swap_bytes" => [->(x) { x.swap_bytes },                        [99].pack("l").reverse.unpack1("l")],
    "bitfield"   => [->(x) { x.bitfield(0..7) },                    99],
  }

  def root
    r = CArray.int32(2, 3).seq!
    r[1, 1] = UNDEF
    r[0, 2] = UNDEF
    r
  end

  # The same unmask through the view alone, with the stored value replaced
  # by what the converter writes for 99.
  def expected (view, stored)
    e = root
    view.call(e).unmask(99)
    e.to_a.map { |row| row.map { |c| c == 99 ? stored : c } }
  end

  def test_unmask_with_a_value
    CONVERTERS.each do |cname, (conv, stored)|
      VIEWS.each do |vname, view|
        r = root
        conv.call(view.call(r)).unmask(99)
        assert_equal expected(view, stored), r.to_a, "#{cname} over #{vname}"
      end
    end
  end

  # A write that leaves the masked cells alone keeps them masked.
  def test_map_keeps_the_mask
    CONVERTERS.each do |cname, (conv, _)|
      VIEWS.each do |vname, view|
        r = root
        conv.call(view.call(r)).map! { |x| x }
        assert_equal root.to_a, r.to_a, "#{cname} over #{vname}"
      end
    end
  end

  # Two converters stacked: the outer one's mask reaches the root past the
  # inner one's mask buffer, and the inner one still sends back the values
  # written into the cells it had masked.
  def test_stacked_casts_fill_the_masked_cells
    VIEWS.each do |vname, view|
      r = root
      view.call(r).as_type(:int64).as_type(:float64).map! { 7 }
      want = root
      view.call(want).map! { 7 }
      assert_equal want.to_a, r.to_a, "map! over #{vname}"
      r = root
      view.call(r).as_type(:int64).as_type(:float64).unmask(99)
      assert_equal expected(view, 99), r.to_a, "unmask over #{vname}"
      r = root
      view.call(r).swap_bytes.fake(:uint32).swap_bytes.unmask(99)
      assert_equal expected(view, 99), r.to_a, "swap over fake over #{vname}"
    end
  end
end
