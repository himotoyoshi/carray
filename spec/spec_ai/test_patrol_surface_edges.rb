require "test/unit"
require "carray"
require "tmpdir"

# Edge inputs next to the 3.0.8 / 3.0.9 surface work that answered wrong or
# raised an internal error.
class TestPatrolSurfaceEdges < Test::Unit::TestCase

  G = CATime::Grid
  S = CArray.struct { int32 :a; int32 :b }
  T = CArray.struct { int32 :a; int32 :b; int32 :c }

  def days (*s) = CArray.time(s, unit: :D)
  def strings (t) = t.to_a.map(&:to_s)

  # A calendar grid keeps an origin its unit's ticks cannot hold, and
  # answers as the (unit:, origin:) pair does.
  def test_calendar_grid_keeps_its_origin
    g = G.new("3 months", "2024-02-01")
    assert_equal "3 months since 2024-02-01 00:00:00", g.to_s
    d = days("2024-01-15", "2024-03-15", "2024-06-15")
    pair = d.floor(unit: "3 months", origin: "2024-02-01")
    assert_equal ["2023-11-01", "2024-02-01", "2024-05-01"], strings(pair)
    assert_equal strings(pair), strings(d.floor(unit: g))
    assert_equal [-1, 0, 1], d.timesteps(unit: g).to_a
    assert_equal ["2023-11", "2024-02", "2024-05"], strings(g.at(CA_INT64([-1, 0, 1])))
    assert_equal g, G.parse(g.to_s)
    assert_equal "years since 2024-03-01 00:00:00", G.new("1 year", "2024-03-01").to_s
    assert_raise(ArgumentError) { G.new("1 month", "2024-02-15") }
  end

  def test_calendar_grid_on_its_unit_keeps_the_unit_storage
    assert_equal CATime::Resolution.parse("3 months"), G.new("3 months", "2024-01-01").storage
  end

  # from_timesteps takes the calendar origins timesteps and floor take.
  def test_from_timesteps_takes_an_origin_off_the_unit_grid
    r = CATime.from_timesteps(CA_INT64([0, 1]), unit: "3 months", origin: "2024-02-01")
    assert_equal ["2024-02", "2024-05"], strings(r)
    r = CATime.from_timesteps(CA_INT64([0, 1]), unit: "1 year", origin: "2024-03-01")
    assert_equal ["2024-03", "2025-03"], strings(r)
    d = days("2024-01-15", "2024-03-15")
    k = d.timesteps(unit: "3 months", origin: "2024-02-01")
    back = CATime.from_timesteps(k, unit: "3 months", origin: "2024-02-01")
    assert_equal strings(d.floor(unit: "3 months", origin: "2024-02-01")).map { |s| s[0, 7] }, strings(back)
  end

  def test_resample_takes_a_grid_with_keep_empty
    f = CAFrame.new("t" => CArray.time(%w[2024-01-01T03 2024-01-01T05 2024-01-03T07], unit: :h),
                    "v" => CA_FLOAT64([1, 2, 3]))
    g = G.new("1 day", "2024-01-01T02:00")
    r = f.resample("t", g, keep_empty: true).aggregate("v" => ["v", :sum])
    assert_equal [3.0, 0.0, 3.0], r["v"].to_a
    assert_equal 2, f.resample("t", g).aggregate("v" => ["v", :sum]).nrow
    assert_raise(ArgumentError) { f.resample("t", G.new("1 day"), origin: "2024-01-01") }
  end

  def test_segment_percentile_refuses_what_is_not_a_number
    a = CArray.float64(6).seq!
    [a.segments(offsets: CA_INT64([0, 3])),
     a.group_by_category(CA_INT32([0, 0, 1, 1, 1, 2]).categorize)].each do |it|
      [nil, "abc", true].each do |p|
        e = assert_raise(ArgumentError) { it.percentile(p) }
        assert_match(/p must be Numeric/, e.message)
      end
    end
    assert_equal [1.0], a.segments(offsets: CA_INT64([0, 3])).percentile(50).to_a
  end

  def test_object_to_records_checks_each_cell
    assert_equal [1, 3], CA_OBJECT([S.new(1, 2), S.new(3, 4)]).to_type(S).to_a.map(&:a)
    [CA_OBJECT([T.new(1, 0, 0)]), CA_OBJECT(["ab"]), CA_OBJECT([S.new(1, 2), nil]),
     CA_OBJECT([1])].each do |o|
      assert_raise(TypeError, o.to_a.inspect) { o.to_type(S) }
    end
    o = CA_OBJECT([S.new(1, 2), S.new(3, 4)])
    o[1] = UNDEF
    r = o.to_type(S)
    assert_equal [false, true], r.is_masked.to_a
    assert_equal 1, r[0].a
    assert_equal [1, 2], CA_OBJECT([[1, 2].pack("l2")]).to_type(S).to_a.map { |s| [s.a, s.b] }.first
  end

  def test_mask_of_a_stack_or_meld_shows_no_attributes
    x = CArray.float64(3).seq!
    x[1] = UNDEF
    x.set_attrs("u" => "m")
    [CArray.stack([x, x]), CArray.meld(x, x)].each do |v|
      assert_equal({ "u" => "m" }, v.attrs)
      assert_equal({}, v.mask.attrs)
      assert_false v.mask.has_attr?
      assert_kind_of String, v.mask.inspect
    end
  end

  def test_per_fiber_categorical_iterator_says_so_for_each_and_reduce
    it = CArray.float64(3, 4).seq!.group_by_category(CA_INT32([0, 1, 0]).categorize)
    [-> { it.each { |v| v } }, -> { it.reduce { |v| v.sum } }, -> { it.accumulate }].each do |f|
      e = assert_raise(ArgumentError) { f.call }
      assert_match(/per-fiber form/, e.message)
    end
    assert_equal [[8.0, 10.0, 12.0, 14.0], [4.0, 5.0, 6.0, 7.0]], it.sum(axis: 0).to_a
  end

  def test_object_weighted_sum_refuses_a_second_positional
    o = CA_OBJECT([1, 2, 3])
    w = CA_OBJECT([1, 1, 1])
    %i[wsum wmean].each do |m|
      e = assert_raise(ArgumentError) { o.send(m, w, w) }
      assert_match(/takes no positional arguments/, e.message)
    end
    assert_equal 6, o.wsum(w)
  end

  def test_serializer_stays_private_after_a_save
    path = File.join(Dir.tmpdir, "carray_patrol_#{Process.pid}.ca")
    CArray.save(CArray.float64(3).seq!, path)
    assert_equal [0.0, 1.0, 2.0], CArray.load(path).to_a
    assert_raise(NameError) { CArray::Serializer }
  ensure
    File.delete(path) if path && File.exist?(path)
  end

  def test_group_iterator_inspect_is_one_line
    a = CArray.float64(4, 3).seq!
    s = a[CA_INT32([0, 1, 0, 1]).categorize, nil].inspect
    assert_equal "#<CAGroupIterator shape=[2, 3] #<CAAxisGroup ndim=2 slots=[g2, band]>>", s
  end

  def test_internal_helpers_are_private
    b = CAStruct::Builder
    %i[check_keys! endian_needs_swap? shareable validate_endian! build_bitfield_dispatcher
       build_nested_struct_dispatcher build_carray_template_dispatcher
       build_primitive_dispatcher build_fast_bitfield_entry].each do |m|
      assert_false b.respond_to?(m), m.to_s
    end
    assert_true b.respond_to?(:build_dispatch_table)
    assert_false b.public_method_defined?(:flush_bit_offset)
    assert_false CAKeyWindowIterator.public_method_defined?(:for_value)
  end
# A week array counts its ticks from the epoch Thursday; a week bucket on
# it counts from the ISO Monday, as on a day array, and is answered on days.
def test_week_bucket_on_a_week_array_counts_from_monday
  w = CArray.time(%w[2024-02-29 2024-03-07], unit: :W)
  d = w.to_unit(:D)
  assert_equal d.timesteps(unit: :W).to_a, w.timesteps(unit: :W).to_a
  assert_equal ["2024-02-26", "2024-03-04"],
               strings(CATime.from_timesteps(w.timesteps(unit: :W), unit: :W))
  assert_equal strings(d.floor(unit: :W)), strings(w.floor(unit: :W))
  assert_equal strings(d.ceil(unit: :W)), strings(w.ceil(unit: :W))
  assert_equal [false, false], w.is_righttime(unit: :W).to_a
  assert_equal [2826, 2827], w.timesteps.to_a
  assert_equal [2826, 2827], w.timesteps(unit: w.grid).to_a
  assert_equal CATime::Resolution.parse(:W), w.floor(unit: :W, origin: "1970-01-01").unit
  assert_equal [0, 1], w.timesteps(unit: :W, origin: "2024-02-26").to_a
  assert_equal ["2024-02-29", "2024-03-07"], strings(w.end_of(unit: :W))
end
# An edge tile's min_index / max_index is a position in the full tile,
# the tile each yields.
def test_blocks_index_an_edge_tile_as_a_full_tile
  a = CArray.float64(5, 7).seq!
  a[4, 6] = UNDEF
  b = a.blocks(2, 3)
  yielded = []
  b.each { |t| yielded << t.max_index }
  assert_equal yielded, b.max_index.to_a.flatten
  assert_equal [[5, 5, 3], [5, 5, 3], [2, 2, UNDEF]], b.max_index.to_a
  assert_equal [[5, 5, 3], [5, 5, 3], [2, 2, -1]], b.max_index(fill_value: -1).to_a
  assert_equal [[9, 12, 13], [23, 26, 27], [30, 33, UNDEF]], b.max_addr.to_a
end
# A member named like an existing method, private ones included, has no
# accessor; it is read by its String name, and the Symbol refusal does
# not point at an accessor that is not there.
def test_struct_member_named_like_a_method_is_read_by_name
  u = CArray.struct { int32 :format; int32 :size; int32 :a }
  r = u.new(1, 2, 3)
  assert_equal [1, 2, 3], [r["format"], r["size"], r.a]
  assert_raise(NoMethodError) { r.format }
  e = assert_raise(TypeError) { r[:format] }
  assert_no_match(/accessor/, e.message)
  e = assert_raise(TypeError) { r[:a] }
  assert_match(/accessor \(s\.a\)/, e.message)
end# A value no time cell can be matches nothing in is_in and locate_addr,
# as such a value matches nothing in a numeric array; an Integer (raw
# ticks) and a String that does not read are refused as before, and so
# are the set operations, whose results hold the values.
def test_lookup_of_a_value_no_time_cell_can_be
  t = CArray.time(%w[2024-01-01 2024-01-02], unit: :D)
  assert_equal [false, true], t.is_in([1.5, "2024-01-02"]).to_a
  assert_equal [false, false], t.is_in([nil]).to_a
  assert_equal [false, false], t.is_in(:x).to_a
  assert_equal [false, false], t.is_in(CA_OBJECT([1.5, :x])).to_a
  assert_equal [UNDEF, 1], t.locate_addr(CA_OBJECT([:x, "2024-01-02"])).to_a
  assert_equal [UNDEF, UNDEF], t.locate_addr(1.5).to_a
  a = CA_FLOAT64([1.5, 2, 3])
  a[2] = UNDEF
  assert_equal [false, false, UNDEF], a.is_in(t).to_a
  assert_equal [false, true], CA_OBJECT([:x, Time.utc(2024, 1, 2)]).is_in(t).to_a
  assert_equal [UNDEF, UNDEF], CA_FLOAT64([1.5, 2]).locate_addr(t).to_a
  d = CA_INT64([1, 2]).timedelta(unit: :D)
  assert_equal [false, true], d.is_in([1.5, :x, "2 days"]).to_a
  assert_raise(TypeError) { t.is_in([5]) }
  assert_raise(ArgumentError) { t.is_in(["abc"]) }
  %i[intersection union difference].each do |m|
    assert_raise(TypeError, m.to_s) { t.send(m, [1.5]) }
  end
  assert_raise(TypeError) { t.bsearch(1.5) }
end# A boolean array computes as its 0 / 1 int64 numbers, so an Integer that
# int64 can not hold is taken beside it as beside an int64 array: + - *
# answer modulo 2 ** 64, / and % refuse it, pmin brings it to the bound.
def test_boolean_arithmetic_takes_an_integer_as_int64_does
  b = CA_BOOLEAN([true, false])
  i = CA_INT64([1, 0])
  %i[+ - *].each do |op|
    assert_equal i.send(op, 2**63).to_a, b.send(op, 2**63).to_a, op.to_s
    assert_equal :int64, b.send(op, 2**63).data_type
  end
  assert_equal ((2**63) - i).to_a, ((2**63) - b).to_a
  assert_equal (i.lazy + 2**70).copy.to_a, (b.lazy + 2**70).copy.to_a
  assert_equal [1, 0], b.pmin(2**70).to_a
  assert_equal [1, 0], b.clip(0, 2**70).to_a
  %i[/ %].each { |op| assert_raise(RangeError, op.to_s) { b.send(op, 2**63) } }
  assert_raise(RangeError) { b.pmax(2**70) }
  assert_raise(CArray::DataTypeError) { b & 2**63 }
end# A boolean array compares with an Integer beyond int64 by value, as an
# int64 array does.
def test_boolean_compares_an_integer_beyond_int64_by_value
  b = CA_BOOLEAN([true, false])
  assert_equal [false, false], b.eq(2**64).to_a
  assert_equal [true, true], b.ne(2**64).to_a
  assert_equal [true, true], (b < 2**64).to_a
  assert_equal [true, true], (2**64 > b).to_a
  assert_equal [true, true], (b > -2**70).to_a
  assert_equal [false, false], b.lazy.eq(2**64).copy.to_a
  assert_equal [true, false], b.eq(1).to_a
end
# fma and fms take a scalar the receiver's type can not hold as + and *
# take it, unless a Float or an array of another type decides the answer.
def test_fma_takes_an_integer_as_plus_and_times_do
  i = CA_INT64([1, 0])
  f = CA_INT32([1, 2])
  assert_equal (i * 2**63 + 1).to_a, i.fma(2**63, 1).to_a
  assert_equal (f * 2**40 + 1).to_a, f.fma(2**40, 1).to_a
  assert_equal :int32, f.fma(2**40, 1).data_type
  assert_equal (f * 3 - 2**33).to_a, f.fms(3, 2**33).to_a
  assert_equal (i * 2**63 + 1).to_a, i.lazy.fma(2**63, 1).copy.to_a
  assert_equal (i * 2**63 + 1).to_a, CA_BOOLEAN([true, false]).fma(2**63, 1).to_a
  assert_equal [1099511627777.5, 1099511627779.0], f.fma(1.5, 2**40).to_a
  assert_equal [1099511627777.5, 1099511627779.0], f.lazy.fma(1.5, 2**40).copy.to_a
  r = f.fma(CA_FLOAT64([1.0, 1.0]), 2**40)
  assert_equal [:float64, [1099511627777.0, 1099511627778.0]], [r.data_type, r.to_a]
end# A Complex with an imaginary part is no value of a real array: count and
# search find no cell for it, as eq does, and bsearch / search_nearest
# refuse it, since it has no place in the order.
def test_real_array_with_a_complex_query
  f = CA_FLOAT64([1, 2])
  i = CA_INT32([1, 2])
  assert_equal 0, f.count(Complex(1, 2))
  assert_nil f.search(Complex(1, 2))
  assert_nil i.search_addr(Complex(1, 2))
  assert_equal [0, 0], CA_FLOAT64([[1, 2], [2, 1]]).count(Complex(1, 2), axis: 1).to_a
  assert_equal 1, f.count(Complex(2, 0))
  assert_equal 1, f.search(Complex(2, 0))
  assert_equal 1, f.bsearch(Complex(2, 0))
  e = assert_raise(TypeError) { f.bsearch(Complex(1, 2)) }
  assert_match(/no place in the order of a float64 array/, e.message)
  assert_raise(TypeError) { i.search_nearest(Complex(1, 2)) }
end
# A complex array counts and searches by value; search takes tol: as the
# modulus of the difference.
def test_complex_count_and_search
  c = CA_CMPLX128([1, Complex(2, 1), 2, Complex(2, 1)])
  c[2] = UNDEF
  assert_equal 2, c.count(Complex(2, 1))
  assert_equal 1, c.count(1)
  assert_equal 0, c.count(2)
  assert_equal 0, c.count(nil)
  assert_equal [2, 1], CA_CMPLX128([1, 2, 2]).count(CA_CMPLX128([2, 1])).to_a
  assert_equal [1, 2], CA_CMPLX128([[1, 2], [2, 2]]).count(2, axis: 1).to_a
  assert_equal 1, c.search(Complex(2, 1))
  assert_nil c.search(2)
  assert_nil c.search(nil)
  assert_equal 1, c.search(Complex(2.1, 1), tol: 0.2)
  assert_nil c.search(Complex(2.1, 1))
  assert_equal 1, c.search_addr(Complex(2, 1))
  assert_equal [1, UNDEF], c.search(CA_CMPLX128([Complex(2, 1), 9])).to_a
  assert_equal [1, 0], CA_CMPLX128([[1, 2], [2, 1]]).search(2, axis: 1).to_a
  assert_equal 1, CA_CMPLX64([1, Complex(2, 1)]).search(Complex(2, 1))
end# A boolean cell reads text by its words, 1 / 0 / true / false in any
# case with spaces around them ignored: CA_BOOLEAN splits a String as
# CA_INT32 does, to_type makes another word UNDEF and as_type refuses it.
# A store still refuses a String, as an integer cell does.
def test_boolean_reads_text_by_its_words
  assert_equal [true, false, true], CA_BOOLEAN("1 0 1").to_a
  assert_equal [true, false, true], CA_BOOLEAN("1,0,1").to_a
  assert_equal [[true, false], [true, UNDEF]], CA_BOOLEAN("true FALSE; 1 _").to_a
  assert_equal [], CA_BOOLEAN("").to_a
  %w[101 2 yes].each do |w|
    e = assert_raise(ArgumentError, w) { CA_BOOLEAN(w) }
    assert_match(/cannot be read as boolean/, e.message)
  end
  o = CA_OBJECT(["1", " True ", "0", "x", :y, 2, true, nil])
  assert_equal [true, true, false, UNDEF, UNDEF, UNDEF, true, UNDEF], o.to_type(:boolean).to_a
  assert_equal [true, false], CA_OBJECT(["1", "false"]).as_type(:boolean).to_a
  assert_raise(ArgumentError) { CA_OBJECT(["1", "x"]).as_type(:boolean).copy }
  b = CA_BOOLEAN([false])
  e = assert_raise(TypeError) { b[0] = "1" }
  assert_match(/is not a value of a boolean cell/, e.message)
  assert_raise(TypeError) { b.fill("true") }
  assert_raise(TypeError) { CArray.boolean(2) { "1" } }
end
end
