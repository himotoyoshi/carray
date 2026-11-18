require "test/unit"
require "carray"

# A grouped frame's within-group transforms (lag, order and the running
# scans) keep the frame's rows: each row gets its group's value, as the
# column's group iterator gives it.

class TestCAFrameGroupTransform < Test::Unit::TestCase

  OPS = { lag: [[], { n: 1 }], rank_index: [[], {}], cumsum: [[], {}], cumprod: [[], {}],
          cummax: [[], {}], cummin: [[], {}], cumcount: [[], {}] }.freeze

  def frame
    station = CA_OBJECT(%w[tokyo osaka tokyo osaka tokyo osaka])
    station[5] = UNDEF
    CAFrame.new("station" => station,
                "temp"    => CA_FLOAT64([10, 20, 11, 22, 9, 30]),
                "time"    => CArray.time_series("2024-01-01", count: 6, unit: :D),
                "wind"    => CArray.float64(6, 2) { |i, j| i * 10 + j })
  end

  # The column's own group iterator gives the reference answer.
  def iterator_answer (df, name, op, kw)
    col = df[name]
    it  = col.group_by_category(df["station"].categorize)
    it_kw = op == :lag ? {} : kw
    args  = op == :lag ? [kw[:n]] : []
    it_kw = it_kw.merge(axis: 0) if col.ndim > 1
    it.public_send(op, *args, **it_kw)
  end

  def test_named_column_matches_the_iterator
    df  = frame
    grp = df.group_by("station")
    OPS.each do |op, (_, kw)|
      %w[temp wind].each do |name|
        assert_equal iterator_answer(df, name, op, kw).to_a, grp.public_send(op, name, **kw).to_a,
                     "#{op} #{name}"
      end
    end
  end

  def test_lag_and_order
    grp = frame.group_by("station")
    assert_equal [UNDEF, UNDEF, 10.0, 20.0, 11.0, UNDEF], grp.lag("temp").to_a
    assert_equal [11.0, 22.0, 9.0, UNDEF, UNDEF, UNDEF], grp.lag("temp", n: -1).to_a
    assert_equal [1, 0, 2, 1, 0, UNDEF], grp.rank_index("temp").to_a
    assert_equal [1, 1, 0, 0, 2, UNDEF], grp.rank_index("temp", descending: true).to_a
  end

  def test_order_descending_keeps_ties_in_row_order
    df = CAFrame.new("st" => CA_INT32([1, 1, 2, 1, 2]), "t" => CA_INT32([5, 3, 7, 5, 7]))
    assert_equal [0, 2, 0, 1, 1], df.group_by("st").rank_index("t", descending: true).to_a
  end

  def test_order_dense_descending_starts_at_zero_in_each_group
    df = CAFrame.new("st" => CA_INT32([1, 1, 1, 2, 2]), "t" => CA_INT32([10, 12, 12, 5, 7]))
    assert_equal [1, 0, 0, 1, 0],
                 df.group_by("st").rank_index("t", descending: true, method: :dense).to_a
    nan = Float::NAN
    df = CAFrame.new("st" => CA_INT32([1, 1, 1]), "t" => CA_FLOAT64([nan, 1.0, nan]))
    assert_equal [1, 0, 1], df.group_by("st").rank_index("t", method: :dense).to_a
  end

  def test_several_names
    grp = frame.group_by("station")
    out = grp.lag("temp", "wind")
    assert_kind_of CAFrame, out
    assert_equal %w[temp wind], out.column_names
    temp, wind = out["temp"], out["wind"]
    assert_equal grp.lag("temp").to_a, temp.to_a
    assert_equal [6, 2], wind.shape
    assert_equal [0.0, 1.0], wind[2, nil].to_a
  end

  # Without names: every column that has the operation, on the frame's
  # rows and index, the keys left out.
  def test_frame_form
    df  = frame.set_index("temp")
    grp = df.group_by("station")
    lagged = grp.lag
    assert_equal %w[time wind], lagged.column_names
    assert_equal df.index.to_a, lagged.index.to_a
    assert_equal df.nrow, lagged.nrow
    # a sum of instants is refused by a time column, so it is left out
    assert_equal %w[wind], grp.cumsum.column_names
  end

  def test_a_named_column_without_the_operation_raises
    grp = frame.group_by("station")
    assert_raise(CArray::DataTypeError) { grp.cumsum("time") }
    assert_raise(KeyError) { grp.lag("nope") }
  end

  # A wrong keyword is refused, rather than leaving every column out.
  def test_keywords_are_checked
    grp = frame.group_by("station")
    assert_raise(ArgumentError) { grp.rank_index(method: :average) }
    assert_raise(ArgumentError) { grp.rank_index("temp", kind: :merge) }
    assert_raise(TypeError) { grp.lag(n: 1.5) }
    assert_raise(TypeError) { grp.lag("temp", 1) }   # n is a keyword, 1 is not a column name
  end

  # fill(name, :forward / :backward) fills a column in place from the rows of the
  # same group, and leaves a row in no group as it is.
  def test_fill
    df = frame
    df["temp"][1] = UNDEF          # osaka's first row: nothing to carry in osaka
    df["temp"][2] = UNDEF
    df["temp"][4] = UNDEF
    df["temp"][5] = UNDEF          # its key is masked: in no group
    grp = df.group_by("station")
    assert_same grp, grp.unmask("temp", method: :forward)
    # tokyo: 10, _, _ -> 10, 10, 10; osaka: _, 22 stays, not carried from tokyo
    assert_equal [10.0, UNDEF, 10.0, 22.0, 10.0, UNDEF], df["temp"].to_a
  end

  def test_fill_backward_and_n_dimensional
    df = frame
    df["wind"][0, 1] = UNDEF
    df["wind"][2, 1] = UNDEF
    df.group_by("station").unmask("wind", method: :backward)
    # tokyo's column 1 is _, _, 41 down its rows 0, 2, 4
    assert_equal [41.0, 41.0, 41.0], [df["wind"][0, 1], df["wind"][2, 1], df["wind"][4, 1]]
  end

  def test_fill_time_column
    df = frame
    df["time"][4] = UNDEF
    df.group_by("station").unmask("time", method: :forward)
    assert_equal "2024-01-03", df["time"][4].to_s
  end

  def test_fill_constant_and_refusals
    df = frame
    df["temp"][5] = UNDEF
    df.group_by("station").unmask("temp", 0.0)        # as CAFrame#fill: every masked cell
    assert_equal 0.0, df["temp"][5]
    grp = df.group_by("station")
    assert_raise(ArgumentError) { grp.unmask("station", method: :linear) }   # not a number
    assert_raise(ArgumentError) { grp.unmask("temp", method: :zero) }
    assert_raise(KeyError) { grp.unmask("nope", method: :forward) }
    assert_raise(FrozenError) { frame.freeze.group_by("station").unmask("temp", method: :forward) }
  end

  # fill(name, :linear) interpolates within each group, against the index.
  def test_fill_linear_against_the_index
    df = frame
    df["temp"][2] = UNDEF          # tokyo: 10 at x 0, _ at x 1, 9 at x 4
    df["temp"][3] = UNDEF          # osaka: 20 at x 0, _ at x 1, nothing after
    df["temp"][5] = UNDEF          # its key is masked: in no group
    df  = df.append("x", CA_FLOAT64([0, 0, 1, 1, 4, 4])).set_index("x")
    grp = df.group_by("station")
    assert_same grp, grp.unmask("temp", method: :linear)
    assert_equal [10.0, 20.0, 9.75, UNDEF, 9.0, UNDEF], df["temp"].to_a
  end

  def test_fill_linear_by_row_position_without_an_index
    df = frame
    df["temp"][2] = UNDEF
    df.group_by("station").unmask("temp", method: :linear)
    # tokyo's rows 0, 2, 4 are its positions 0, 1, 2: halfway between 10 and 9
    assert_equal [10.0, 20.0, 9.5, 22.0, 9.0, 30.0], df["temp"].to_a
  end

  def test_fill_linear_reads_each_group_in_index_order
    t = CArray.time(["2024-01-01 03:00", "2024-01-01 00:00", "2024-01-01 01:00",
                     "2024-01-01 00:00", "2024-01-01 02:00"])
    v = CA_FLOAT64([3.0, 0.0, 0.0, 100.0, 0.0])
    v[2] = UNDEF
    df = CAFrame.new({ "s" => CA_OBJECT(%w[a a a b a]), "v" => v },
                     axis_name: "time", index: t)
    df.group_by("s").unmask("v", method: :linear)
    # a: 0 at 00:00, _ at 01:00, 0 at 02:00, 3 at 03:00; b never enters
    assert_equal [3.0, 0.0, 0.0, 100.0, 0.0], df["v"].to_a
  end

  def test_fill_linear_checks_the_column_without_groups_too
    k = CA_OBJECT(%w[a b])
    k[] = UNDEF
    df = CAFrame.new("k" => k, "s" => CArray.string(%w[x y]))
    assert_raise(ArgumentError) { df.group_by("k").unmask("s", method: :linear) }
  end

  def test_resample_groups
    t  = CArray.time_range("2024-01-01T00:00", "2024-01-01T05:00", unit: :h)
    df = CAFrame.new("time" => t, "v" => CA_FLOAT64([1, 2, 3, 4, 5, 6])).set_index("time")
    grp = df.resample("time", "3 hours")
    assert_equal [UNDEF, 1.0, 2.0, UNDEF, 4.0, 5.0], grp.lag("v").to_a
    assert_equal [1.0, 3.0, 6.0, 4.0, 9.0, 15.0], grp.cumsum("v").to_a
  end
end
