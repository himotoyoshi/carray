require "test/unit"
require "carray"

# CAFrame#resample: group rows into time bins.
class TestCAFrameResample < Test::Unit::TestCase
  def setup
    @time = CArray.time(["2024-01-01 00:10", "2024-01-01 00:50", "2024-01-01 01:00",
                         "2024-01-01 03:05", "2024-01-01 03:40"], unit: :m)
    @df = CAFrame.new("time" => @time, "temp" => CA_FLOAT64([1, 2, 3, 4, 5]),
                      "rain" => CA_INT32([0, 1, 1, 0, 2]))
  end

  def labels(frame)
    frame.index.to_a.map(&:to_s)
  end

  def test_left_bins_start_at_their_label
    r = @df.resample("time", "1 hour").mean
    assert_kind_of CATime, r.index
    assert_equal "time", r.axis_name
    assert_equal ["2024-01-01T00:00:00Z", "2024-01-01T01:00:00Z", "2024-01-01T03:00:00Z"], labels(r)
    assert_equal [1.5, 3.0, 4.5], r["temp"].to_a
  end

  def test_right_bins_end_at_their_label_and_include_it
    r = @df.resample("time", "1 hour", label: :right).mean
    assert_equal ["2024-01-01T01:00:00Z", "2024-01-01T04:00:00Z"], labels(r)
    assert_equal [2.0, 4.5], r["temp"].to_a      # 01:00 belongs to (00:00, 01:00]
  end

  def test_fill_lays_every_bin
    r = @df.resample("time", "1 hour", keep_empty: true).mean
    assert_equal ["2024-01-01T00:00:00Z", "2024-01-01T01:00:00Z",
                  "2024-01-01T02:00:00Z", "2024-01-01T03:00:00Z"], labels(r)
    assert_equal [1.5, 3.0, UNDEF, 4.5], r["temp"].to_a
  end

  def test_an_empty_bin_counts_and_sums_to_zero
    r = @df.resample("time", "1 hour", keep_empty: true).aggregate(
      "n" => ["temp", :count], "rain" => ["rain", :sum])
    assert_equal [2, 1, 0, 2], r["n"].to_a
    assert_equal [1, 1, 0, 2], r["rain"].to_a
  end

  def test_origin_shifts_the_bins
    r = @df.resample("time", "1 hour", origin: "2024-01-01 00:30", keep_empty: true).mean
    assert_equal ["2023-12-31T23:30:00Z", "2024-01-01T00:30:00Z", "2024-01-01T01:30:00Z",
                  "2024-01-01T02:30:00Z", "2024-01-01T03:30:00Z"], labels(r)
    assert_equal [1.0, 2.5, UNDEF, 4.0, 5.0], r["temp"].to_a
  end

  def test_rows_in_any_order
    df = @df[CA_INT64([4, 2, 0, 3, 1])]
    r = df.resample("time", "1 hour").mean
    assert_equal ["2024-01-01T00:00:00Z", "2024-01-01T01:00:00Z", "2024-01-01T03:00:00Z"], labels(r)
    assert_equal [1.5, 3.0, 4.5], r["temp"].to_a
  end

  def test_calendar_bins
    t = CArray.time(["2024-01-05", "2024-01-20", "2024-03-02"], unit: :D)
    df = CAFrame.new("time" => t, "v" => CA_FLOAT64([1, 3, 10]))
    r = df.resample("time", "1 month", keep_empty: true).mean
    assert_equal ["2024-01-01", "2024-02-01", "2024-03-01"], labels(r)
    assert_equal [2.0, UNDEF, 10.0], r["v"].to_a
  end

  def test_a_masked_time_belongs_to_no_bin
    @time[1] = UNDEF
    r = @df.resample("time", "1 hour").mean
    assert_equal [1.0, 3.0, 4.5], r["temp"].to_a
  end

  def test_the_time_column_is_not_a_result_column
    assert_not_include @df.resample("time", "1 hour").mean.column_names, "time"
  end

  def test_the_index_as_the_time_key
    df = @df.set_index("time")
    r = df.resample("time", "1 hour").mean
    assert_equal ["temp", "rain"], r.column_names
    assert_equal [1.5, 3.0, 4.5], r["temp"].to_a
  end

  def test_table_and_raw_iterators_work
    g = @df.resample("time", "1 hour")
    assert_equal 3, g.ngroups
    r = g.table { |sub| { "n" => sub.nrow } }
    assert_equal [2, 1, 2], r["n"].to_a
  end

  def test_the_result_aligns_with_a_time_grid
    r = @df.resample("time", "1 hour").mean
    grid = CArray.time_range("2024-01-01 00:00", "2024-01-01 03:00", unit: :m, step: "1 hour")
    assert_equal [1.5, 3.0, UNDEF, 4.5], r.align("time", grid)["temp"].to_a
  end

  def test_no_present_time
    @time[] = UNDEF
    r = @df.resample("time", "1 hour", keep_empty: true).mean
    assert_equal 0, r.nrow
  end

  def test_rejects_a_column_that_is_not_time
    assert_raise(ArgumentError) { @df.resample("temp", "1 hour") }
  end

  def test_rejects_an_unknown_label
    assert_raise(ArgumentError) { @df.resample("time", "1 hour", label: :center) }
  end
end

# group_by on a single key keeps the key's data type and Face in the index.
class TestCAFrameGroupByIndexType < Test::Unit::TestCase
  def test_a_time_key_gives_a_time_index
    t = CArray.time(["2024-01-02", "2024-01-01", "2024-01-02"], unit: :D)
    df = CAFrame.new("day" => t, "v" => CA_FLOAT64([1, 2, 3]))
    r = df.group_by("day").mean
    assert_kind_of CATime, r.index
    assert_equal ["2024-01-02", "2024-01-01"], r.index.to_a.map(&:to_s)
    assert_equal [2.0, 2.0], r["v"].to_a
  end

  def test_an_integer_key_gives_an_integer_index
    df = CAFrame.new("k" => CA_INT32([3, 1, 3]), "v" => CA_FLOAT64([1, 2, 3]))
    r = df.group_by("k").mean
    assert_equal :int32, r.index.data_type
    assert_equal [3, 1], r.index.to_a
  end

  def test_an_external_key
    df = CAFrame.new("v" => CA_FLOAT64([1, 2, 3]))
    r = df.group_by(CA_INT16([5, 5, 6])).sum
    assert_equal :int16, r.index.data_type
    assert_equal [3.0, 3.0], r["v"].to_a
  end

  def test_a_composite_key_keeps_tuples
    df = CAFrame.new("a" => CA_INT32([1, 1, 2]), "b" => CA_OBJECT(%w[x x y]),
                     "v" => CA_FLOAT64([1, 2, 3]))
    r = df.group_by("a", "b").sum
    assert_nil r.index
    assert_equal [1, 2], r["a"].to_a
    assert_equal :int32, r["a"].data_type
    assert_equal ["x", "y"], r["b"].to_a
  end

  # Month and year bins keep the time column's unit with keep_empty: true, as
  # they do without it.
  def test_filled_month_bins_keep_the_unit
    t = CArray.time(%w[2024-01-05 2024-02-10 2024-04-20], unit: :D)
    df = CAFrame.new("time" => t, "v" => CA_FLOAT64([1, 2, 3]))
    plain  = df.resample("time", "1 month").sum
    filled = df.resample("time", "1 month", keep_empty: true).sum
    assert_equal "D", filled.index.unit.to_s
    assert_equal plain.index.unit.to_s, filled.index.unit.to_s
    assert_equal %w[2024-01-01 2024-02-01 2024-03-01 2024-04-01], filled.index.to_a.map(&:to_s)
    assert_equal [1.0, 2.0, 0.0, 3.0], filled["v"].to_a
  end

  # Filled calendar bins keep the phase of an origin and of label: :right.
  def test_filled_calendar_bins_keep_the_phase
    t = CArray.time(%w[2023-11-30 2024-04-30 2024-09-02], unit: :D)
    df = CAFrame.new("time" => t, "v" => CA_FLOAT64([1, 2, 4]))
    r = df.resample("time", "3 months", origin: "2024-02-01", keep_empty: true).sum
    assert_equal %w[2023-11-01 2024-02-01 2024-05-01 2024-08-01], r.index.to_a.map(&:to_s)
    assert_equal [1.0, 2.0, 0.0, 4.0], r["v"].to_a
    r = df.resample("time", "3 months", origin: "2024-02-01", label: :right, keep_empty: true).sum
    assert_equal %w[2024-02-01 2024-05-01 2024-08-01 2024-11-01], r.index.to_a.map(&:to_s)
    assert_equal [1.0, 2.0, 0.0, 4.0], r["v"].to_a
    r = df.resample("time", "2 years", origin: "1971-01-01", keep_empty: true).sum
    assert_equal %w[2023-01-01], r.index.to_a.map(&:to_s)
    assert_equal [7.0], r["v"].to_a
  end
end

# resample(by:) bins each group of rows on its own; the by: columns and the
# bins are columns of the result.
class TestCAFrameResampleBy < Test::Unit::TestCase
  def frame
    t = CArray.time(%w[2024-01-01 2024-01-01 2024-01-02 2024-01-03 2024-01-03 2024-01-04], unit: :D)
    CAFrame.new("time" => t,
                "shop" => CA_OBJECT(%w[n s n s n n]),
                "v"    => CA_INT32([1, 2, 3, 4, 5, 6]))
  end

  def test_one_row_per_group_and_bin
    r = frame.resample("time", "2 days", origin: "2024-01-01", by: "shop").sum
    assert_nil r.index
    assert_equal %w[shop time v], r.column_names
    assert_equal %w[n n s s], r["shop"].to_a
    assert_equal %w[2024-01-01 2024-01-03 2024-01-01 2024-01-03], r["time"].to_a.map(&:to_s)
    assert_kind_of CATime, r["time"]
    assert_equal [4.0, 11.0, 2.0, 4.0], r["v"].to_a
  end

  def test_fill_gives_every_group_every_bin
    r = frame.resample("time", "1 day", by: "shop", keep_empty: true).sum
    assert_equal 8, r.nrow
    assert_equal %w[n n n n s s s s], r["shop"].to_a
    assert_equal [1.0, 3.0, 5.0, 6.0, 2.0, 0.0, 4.0, 0.0], r["v"].to_a
    m = frame.resample("time", "1 day", by: "shop", keep_empty: true).mean
    assert_equal UNDEF, m["v"][5]
  end

  def test_a_masked_by_value_is_in_no_group
    df = frame
    df["shop"][1] = UNDEF
    r = df.resample("time", "2 days", origin: "2024-01-01", by: "shop").sum
    assert_equal %w[n n s], r["shop"].to_a
    assert_equal [4.0, 11.0, 4.0], r["v"].to_a
  end

  def test_several_by_columns_and_the_time_index
    df = frame
    df["k"] = CA_INT32([0, 0, 0, 0, 1, 1])
    r = df.copy.set_index("time").resample("time", "2 days", origin: "2024-01-01", by: ["shop", "k"]).count("v")
    assert_equal [2, 1, 1, 2], r["v"].to_a
    assert_equal %w[shop k time v], r.column_names
    names = df.resample("time", "2 days", origin: "2024-01-01", by: ["shop", "k"]).sum.column_names
    assert_equal %w[shop k time v], names
  end

  def test_keep_rows_lines_up_with_the_frame
    r = frame.resample("time", "2 days", origin: "2024-01-01", by: "shop").sum("v", keep_rows: true)
    assert_equal [4.0, 2.0, 4.0, 4.0, 11.0, 11.0], r.to_a
  end

  def test_by_naming_the_time_column_raises
    err = assert_raise(ArgumentError) { frame.resample("time", "1 day", by: "time") }
    assert_match(/by: names the time column "time"/, err.message)
  end

  def test_fill_steps_a_fixed_unit_finer_than_the_key
    d = CAFrame.new("t" => CArray.time(["2024-01-01", "2024-01-03"], unit: :D), "v" => CA_FLOAT64([1, 2]))
    r = d.resample("t", "6 hours", keep_empty: true).sum
    assert_equal %w[2024-01-01 2024-01-02 2024-01-03], r.index.to_a.map(&:to_s)
    assert_equal [1.0, 0.0, 2.0], r["v"].to_a
    h = CAFrame.new("t" => CArray.time(["2024-01-01T05", "2024-01-01T08"], unit: :h), "v" => CA_FLOAT64([1, 2]))
    assert_equal 4, h.resample("t", "30 minutes", keep_empty: true).sum.nrow
  end
end
