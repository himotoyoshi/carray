# CAFrame#fill — mask gap-fill delegate (memo §6 / §11.8).

require "test/unit"
require "carray"
require "carray/categorical"

class TestCAFrameFill < Test::Unit::TestCase

  def col(vals, *masked)
    c = CA_FLOAT64(vals)
    masked.each { |i| c[i] = UNDEF }
    c
  end

  def test_forward_in_place_returns_self
    df = CAFrame.new("temp" => col([22.1, 25.3, 0, 0], 2, 3))
    r = df.unmask("temp", method: :forward)
    assert_same(df, r)
    assert_equal([22.1, 25.3, 25.3, 25.3], df["temp"].to_a)
  end

  def test_backward
    df = CAFrame.new("temp" => col([22.1, 25.3, 0, 0], 2, 3))
    df.unmask("temp", method: :backward)
    assert_equal([22.1, 25.3, UNDEF, UNDEF], df["temp"].to_a)
  end

  def test_constant
    df = CAFrame.new("temp" => col([22.1, 25.3, 0, 0], 2, 3))
    df.unmask("temp", 0.0)
    assert_equal([22.1, 25.3, 0.0, 0.0], df["temp"].to_a)
  end

  def test_linear_uses_frame_index
    idx = CArray.time_series("2020-01-01", count: 5, unit: :D)
    df  = CAFrame.new({ "v" => col([0, 0, 0, 0, 8.0], 1, 2, 3) },
                      axis_name: "time", index: idx)
    df.unmask("v", method: :linear)
    assert_equal([0.0, 2.0, 4.0, 6.0, 8.0], df["v"].to_a)
  end

  def test_linear_falls_back_to_cell_index_without_frame_index
    df = CAFrame.new("v" => col([0, 0, 8.0], 1))
    df.unmask("v", method: :linear)
    assert_equal([0.0, 4.0, 8.0], df["v"].to_a)
  end

  # An integer column whose masked cells fall outside the interpolable span:
  # out of range is NaN, which has to be marked before the cast back to the
  # column's type turns it into a plausible 0. Both the indexed path and the
  # cell-position fallback go through their own copy of that expression.
  def test_linear_leaves_an_integer_column_exterior_masked
    v = CA_INT32([0, 2, 5, 8, 0]); v[0] = UNDEF; v[4] = UNDEF
    df = CAFrame.new({ "v" => v }, index: CA_INT32([0, 1, 2, 3, 4]))
    df.unmask("v", method: :linear)
    assert_equal([true, false, false, false, true], df["v"].is_masked.to_a)
    assert_equal([2, 5, 8], df["v"][1..3].to_a)
  end

  def test_linear_leaves_an_integer_column_exterior_masked_without_an_index
    v = CA_INT32([0, 2, 5, 8, 0]); v[0] = UNDEF; v[4] = UNDEF
    df = CAFrame.new("v" => v)
    df.unmask("v", method: :linear)
    assert_equal([true, false, false, false, true], df["v"].is_masked.to_a)
    assert_equal([2, 5, 8], df["v"][1..3].to_a)
  end

  # ---- time columns ------------------------------------------------------

  def time_col(masked)
    t = CArray.time(["2024-01-01", "2024-01-02", "2024-01-03"], unit: :D)
    t[masked] = UNDEF
    t
  end

  def test_time_column_forward_and_backward
    # write-through works for a time column too: the fill goes through the
    # Face's storage instead of casting int64 ticks to its fixlen surface.
    df = CAFrame.new("when" => time_col(1))
    df.unmask("when", method: :forward)
    assert_equal(CATime, df["when"].class)
    assert_equal([19723, 19723, 19725], df["when"].parent.to_a)

    df = CAFrame.new("when" => time_col(1))
    df.unmask("when", method: :backward)
    assert_equal([19723, 19725, 19725], df["when"].parent.to_a)
  end

  def test_time_column_linear_without_index_uses_the_cell_position
    df = CAFrame.new("when" => time_col(1))
    df.unmask("when", method: :linear)
    assert_equal(CATime, df["when"].class)
    assert_equal([19723, 19724, 19725], df["when"].parent.to_a)
  end

  def test_time_column_linear_uses_frame_index
    t = CArray.time(["2024-01-01", "2024-01-02", "2024-01-03", "2024-01-05"],
                    unit: :D)
    t[2] = UNDEF
    df = CAFrame.new("x" => CA_FLOAT64([0, 1, 2, 3]), "when" => t).set_index("x")
    df.unmask("when", method: :linear)
    # x = 2 sits halfway between (1, 19724) and (3, 19727) -> 19725.5 -> 19726
    assert_equal([19723, 19724, 19726, 19727], df["when"].parent.to_a)
    assert_equal(0, df["when"].count_masked)
  end

  def test_time_column_linear_leaves_the_exterior_masked
    t = CArray.time(["2024-01-01", "2024-01-02", "2024-01-03", "2024-01-04"],
                    unit: :D)
    t[0] = UNDEF
    t[3] = UNDEF
    df = CAFrame.new("when" => t)
    df.unmask("when", method: :linear)
    assert_equal([true, false, false, true], df["when"].is_masked.to_a)
  end

  def test_categorical_column_forward_raises
    # fill is write-through (§3.8); categorical codes are read-only (§13.4),
    # so an in-place fill raises. Recode by rebinding a filled copy.
    keys = CArray.object(4) { |i| %w[a b c a][i] }
    keys[1] = UNDEF; keys[2] = UNDEF
    df = CAFrame.new("s" => keys.categorize)
    assert_raise(RuntimeError) { df.unmask("s", method: :forward) }
    df = df.append("s", df["s"].strip_mask(method: :forward))   # rebind a filled copy
    assert_equal(["a", "a", "a", "a"], df["s"].to_a)
  end

  def test_unknown_method_raises
    df = CAFrame.new("temp" => col([1.0, 0], 1))
    assert_raise(ArgumentError) { df.unmask("temp", method: :bogus) }
  end

  def test_missing_column_raises
    df = CAFrame.new("temp" => col([1.0, 0], 1))
    assert_raise(KeyError) { df.unmask("nope", method: :forward) }
  end

  def test_linear_rejects_non_numeric_column
    keys = CArray.object(2) { |i| %w[a b][i] }; keys[1] = UNDEF
    df = CAFrame.new("s" => keys.categorize)
    assert_raise(ArgumentError) { df.unmask("s", method: :linear) }
  end

  def test_chains
    df = CAFrame.new("a" => col([1.0, 0], 1), "b" => col([0, 2.0], 0))
    df.unmask("a", method: :forward).unmask("b", method: :backward)
    assert_equal([1.0, 1.0], df["a"].to_a)
    assert_equal([2.0, 2.0], df["b"].to_a)
  end

  def test_linear_against_the_index_keeps_present_cells_exact
    big = 2**53
    df = CAFrame.new({ "t" => CA_FLOAT64([0.0, 1.0, 3.0]), "x" => CA_INT64([big + 1, 0, big + 5]) })
    df["x"][1] = UNDEF
    df = df.set_index("t")
    df.unmask("x", method: :linear)
    assert_equal [big + 1, big + 2, big + 5], df["x"].to_a
  end
end

class TestCAFrameFillLinearIndexType < Test::Unit::TestCase
  def test_linear_refuses_a_text_index_and_names_it
    df = CAFrame.new({ "v" => CA_FLOAT64([1, 2, 4]) }, axis_name: "k",
                     index: CA_OBJECT(["a", "b", "c"]))
    e = assert_raise(ArgumentError) { df.unmask("v", method: :linear) }
    assert_match(/the index "k" is object, not numeric or time/, e.message)
    assert_match(/unmask\(method: :linear\)/, e.message)
  end

  def test_linear_suggests_axis_for_an_nd_column
    df = CAFrame.new({ "w" => CA_FLOAT64([[1, 2], [3, 4]]) }, axis_name: "k",
                     index: CA_OBJECT(["a", "b"]))
    e = assert_raise(ArgumentError) { df.unmask("w", method: :linear) }
    assert_match(/unmask\(method: :linear, axis: 0\)/, e.message)
  end
end

# An index out of order (stations stacked one after another, each in time
# order) is read as one series in the order of its values, as windows(on:)
# and join_asof read it.
class TestCAFrameFillLinearUnorderedIndex < Test::Unit::TestCase
  def stacked_stations
    t = CArray.time(["2024-01-01 00:00", "2024-01-01 00:30", "2024-01-01 01:00",
                     "2024-01-01 01:30", "2024-01-01 03:00",
                     "2024-01-01 00:00", "2024-01-01 01:00", "2024-01-01 02:00"])
    v = CA_FLOAT64([1.5, 1.8, 0.0, 2.4, 3.0, 5.0, 5.5, 6.1])
    v[2] = UNDEF
    return CAFrame.new({ "temp" => v }, axis_name: "time", index: t)
  end

  def test_stacked_stations_interpolate_as_one_series_in_time
    df = stacked_stations
    df.unmask("temp", method: :linear)
    # 01:00 of the first station takes the other station's reading at 01:00
    assert_equal([1.5, 1.8, 5.5, 2.4, 3.0, 5.0, 5.5, 6.1], df["temp"].to_a)
  end

  def test_one_station_at_a_time_keeps_them_apart
    df = stacked_stations
    first = df.filter { |f| CArray.boolean(f.nrow) { |i| i < 5 } }
    first.unmask("temp", method: :linear)
    assert_in_delta(2.1, df["temp"][2], 1e-12)
  end

  def test_interior_cells_of_an_unordered_index
    v = CA_FLOAT64([3.0, 0, 0, 0.0])
    v[1] = UNDEF
    v[2] = UNDEF
    df = CAFrame.new({ "x" => CA_FLOAT64([3, 1, 2, 0]), "v" => v }).set_index("x")
    df.unmask("v", method: :linear)
    assert_equal([3.0, 1.0, 2.0, 0.0], df["v"].to_a)
  end

  def test_exterior_of_an_unordered_index_stays_masked
    v = CA_FLOAT64([3.0, 0, 0, 2.0])
    v[1] = UNDEF
    v[2] = UNDEF
    df = CAFrame.new({ "x" => CA_FLOAT64([3, 0, 1, 2]), "v" => v }).set_index("x")
    df.unmask("v", method: :linear)
    assert_equal([3.0, UNDEF, UNDEF, 2.0], df["v"].to_a)
  end

  def test_time_column_against_an_unordered_index
    t = CArray.time(["2024-01-01 03:00", "2024-01-01 01:00",
                     "2024-01-01 02:00", "2024-01-01 00:00"])
    t[1] = UNDEF
    df = CAFrame.new("x" => CA_FLOAT64([3, 1, 2, 0]), "when" => t).set_index("x")
    df.unmask("when", method: :linear)
    assert_equal(CArray.time("2024-01-01 01:00").parent.to_a,
                 [df["when"].parent[1]])
    assert_equal(0, df["when"].count_masked)
  end

  def test_present_cells_sharing_an_index_value_keep_their_row_order
    v = CA_FLOAT64([0.0, 10.0, 20.0, 40.0, 0.0])
    v[4] = UNDEF
    # x = 1 holds 10 then 20; the masked cell at x = 1.5 lies between the
    # later of them and x = 2
    df = CAFrame.new({ "x" => CA_FLOAT64([0, 1, 1, 2, 1.5]), "v" => v }).set_index("x")
    df.unmask("v", method: :linear)
    assert_equal([0.0, 10.0, 20.0, 40.0, 30.0], df["v"].to_a)
  end
end

# A row whose index is masked (or NaN) has no place on the line: it is not
# interpolated between, and it is not filled.
class TestCAFrameFillLinearIndexWithoutPlace < Test::Unit::TestCase
  def test_a_masked_index_leaves_its_row_masked
    idx = CA_INT64([0, 1, 2])
    idx[1] = UNDEF
    df = CAFrame.new({ "x" => CA_FLOAT64([100, UNDEF, 300]) }, axis_name: "t", index: idx)
    df.unmask("x", method: :linear)
    assert_equal [100.0, UNDEF, 300.0], df["x"].to_a
  end

  def test_a_present_row_with_a_masked_index_is_kept_and_not_used
    idx = CA_INT64([0, 1, 2, 3])
    idx[1] = UNDEF
    df = CAFrame.new({ "x" => CA_FLOAT64([100, 150, UNDEF, 300]) }, axis_name: "t", index: idx)
    df.unmask("x", method: :linear)
    assert_equal [100.0, 150.0], df["x"].to_a[0, 2]
    assert_in_delta 233.333333, df["x"][2], 1e-6
  end

  def test_a_nan_index
    df = CAFrame.new({ "x" => CA_FLOAT64([100, UNDEF, 300, 400]) }, axis_name: "t",
                     index: CA_FLOAT64([0, 1, Float::NAN, 3]))
    df.unmask("x", method: :linear)
    assert_equal [100.0, 200.0, 300.0, 400.0], df["x"].to_a
  end

  def test_a_time_column_keeps_a_present_row_with_a_masked_index
    t = CArray.time(%w[2024-01-01 2024-01-02 2024-01-03 2024-01-05])
    t[1] = UNDEF
    x = CA_FLOAT64([0, 1, 2, 3])
    x[0] = UNDEF
    df = CAFrame.new("x" => x, "when" => t).set_index("x")
    df.unmask("when", method: :linear)
    assert_equal "2024-01-01", df["when"][0].to_s
    assert_equal UNDEF, df["when"][1]          # x = 1 lies outside 2..3
  end

  def test_within_groups
    idx = CA_INT64([0, 0, 1, 1, 2, 2])
    idx[3] = UNDEF
    df = CAFrame.new({ "g" => CA_OBJECT(%w[a b a b a b]), "x" => CA_FLOAT64([0, 100, UNDEF, UNDEF, 20, 300]) },
                     axis_name: "t", index: idx)
    df.group_by("g").unmask("x", method: :linear)
    assert_equal [0.0, 100.0, 10.0, UNDEF, 20.0, 300.0], df["x"].to_a
  end

  # A constant a column cannot hold names the column.
  def test_a_constant_the_column_cannot_take_names_it
    df = CAFrame.new("g" => CA_INT32([1, UNDEF]))
    e = assert_raise(FloatDomainError) { df.unmask("g", Float::NAN) }
    assert_match(/\Aunmask: column "g" \(int32\) cannot take NaN/, e.message)
  end
end
