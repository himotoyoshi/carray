require "test/unit"
require "carray"
require "stringio"

# CAFrame group_by / join (MEMO_DATAFRAME_ON_CARRAY.md §5, §11.6, §11.7, §13.3).
#
# group_by routes through categorize -> group_by_category (single / composite
# / external keys, masked rows excluded). aggregate (Symbol + Proc), table
# escape, and the grp.mean shortcut. join delegates to locate_addr (left) and
# align_addr (inner/outer/right), gathering columns via project including the
# N-D flat-address expansion.

class TestCAFrameGroupBy < Test::Unit::TestCase
  def setup
    @df = CAFrame.new(
      "station" => CA_OBJECT(["tokyo", "osaka", "tokyo", "osaka", "kyoto"]),
      "temp"    => CA_FLOAT64([22.1, 25.3, 19.0, 30.0, 15.0]),
      "wind"    => CA_FLOAT64([[1, 2], [3, 4], [5, 6], [7, 8], [9, 10]]),
    )
  end

  def test_group_by_returns_grouped_frame
    grp = @df.group_by("station")
    assert_kind_of GroupedFrame, grp
    assert_equal 3, grp.ngroups
    refute grp.respond_to?(:ngroup)
    assert_equal ["tokyo", "osaka", "kyoto"], grp.labels
  end

  def test_grp_exposes_group_iterator
    it = @df.group_by("station")["temp"]
    assert_kind_of CACategoricalIterator, it
    assert_equal [20.55, 27.65, 15.0], it.mean.to_a
  end

  def test_aggregate_symbol_reductions
    stat = @df.group_by("station").aggregate(
      "temp_mean" => ["temp", :mean],
      "temp_max"  => ["temp", :max],
    )
    assert_equal ["temp_mean", "temp_max"], stat.column_names
    assert_equal [20.55, 27.65, 15.0], stat["temp_mean"].to_a
    assert_equal [22.1, 30.0, 15.0], stat["temp_max"].to_a
  end

  def test_aggregate_index_is_group_labels
    stat = @df.group_by("station").aggregate("m" => ["temp", :mean])
    assert_equal "station", stat.axis_name
    assert_equal ["tokyo", "osaka", "kyoto"], stat.index.to_a
  end

  def test_aggregate_proc_reduction_nd_column
    stat = @df.group_by("station").aggregate(
      "wind_mean" => ["wind", ->(c) { c.mean(axis: 0) }],
    )
    # tokyo rows: [1,2] and [5,6] -> mean [3,4]; one vector per group stacks
    # into an N-D column, as from_records stacks array cells
    assert_equal [3, 2], stat["wind_mean"].shape
    assert_equal [3.0, 4.0], stat["wind_mean"][0, nil].to_a
  end

  def test_table_escape_cross_column
    t = @df.group_by("station").table do |g|
      { "n" => g.nrow, "tmax" => g["temp"].max }
    end
    assert_equal [2, 2, 1], t["n"].to_a
    assert_equal [22.1, 30.0, 15.0], t["tmax"].to_a
  end

  # A name only a later group gives is a column too; a group without it
  # is UNDEF there.
  def test_table_takes_the_names_of_every_group
    i = -1
    t = @df.group_by("station").table do |g|
      i += 1
      i == 1 ? { "n" => g.nrow, "late" => 9 } : (i == 2 ? { "tmax" => 1.5 } : { "n" => g.nrow })
    end
    assert_equal %w[n late tmax], t.column_names
    assert_equal [2, 2, UNDEF], t["n"].to_a
    assert_equal [UNDEF, 9, UNDEF], t["late"].to_a
    assert_equal [UNDEF, UNDEF, 1.5], t["tmax"].to_a
  end

  # A frame whose row count changed since it was grouped has rows the
  # grouping does not know: every verb refuses it, to_frame included.
  def test_a_changed_row_count_is_refused
    df = CAFrame.new("g" => CA_INT32([1, 1, 2]), "v" => CA_FLOAT64([1, 2, 3]))
    grp = df.group_by("g")
    df[3...3] = CAFrame.new("g" => CA_INT32([2, 3]), "v" => CA_FLOAT64([4, 5]))
    [-> { grp.mean }, -> { grp.to_frame }, -> { grp.lag }, -> { grp["v"] },
     -> { grp.filter { |x| x.mean("v").gt(0) } }, -> { grp.fill("v", :ffill) },
     -> { grp.table { |_| { "n" => 1 } } }].each do |call|
      err = assert_raise(ArgumentError) { call.() }
      assert_match(/the frame has 5 rows, 3 when it was grouped; group it again/, err.message)
    end
  end

  def test_filter_names_the_type_the_block_gave
    grp = CAFrame.new("g" => CA_INT32([1, 1, 2]), "v" => CA_FLOAT64([1, 2, 3])).group_by("g")
    err = assert_raise(ArgumentError) { grp.filter { |x| x["v"].mean } }
    assert_match(/\(got a float64 CArray\)/, err.message)
  end

  def test_table_g_is_view_frame
    seen = nil
    @df.group_by("station").table { |g| seen = g; { "n" => g.nrow } }
    assert_kind_of CAFrame, seen
  end

  def test_escape_path_high_ngroup_membership_and_order
    # The escape helpers (table / Proc) ride the categorical grouping plan
    # (perm/offsets), not a per-group O(N) scan. Verify at high ngroups that
    # each group gets exactly its rows, in ascending original order.
    ng = 50
    n  = 1000
    df = CAFrame.new(
      "key" => CArray.int32(n) { |i| i % ng },
      "idx" => CArray.int32(n) { |i| i },
    )
    res = df.group_by("key").table { |g| { "members" => g["idx"].to_a } }
    assert_equal (0...ng).to_a, res.index.to_a
    ng.times do |k|
      assert_equal (k...n).step(ng).to_a, res["members"][k, nil].to_a
    end
  end

  def test_mean_shortcut_over_numeric_columns
    m = @df.group_by("station").mean
    # the key "station" is the index; an N-D column is reduced along the rows,
    # so "wind" keeps its two components per group
    assert_equal ["temp", "wind"], m.column_names
    assert_equal [20.55, 27.65, 15.0], m["temp"].to_a
    assert_equal [[3.0, 4.0], [5.0, 6.0], [9.0, 10.0]], m["wind"].to_a
  end

  # An N-D column of any type: its per-group answer has the trailing shape,
  # in the type the core gives (a time column's mean is a time).
  def test_group_reductions_of_n_d_columns
    df = CAFrame.new("k" => CA_INT32([1, 2, 1, 2]),
                     "p" => CA_FLOAT64([[1, 2, 3], [4, 5, 6], [7, 8, 9], [10, 11, 12]]),
                     "t" => CArray.time(%w[2024-01-01 2024-01-02 2024-01-03 2024-01-04
                                           2024-01-05 2024-01-06 2024-01-07 2024-01-08]).reshape(4, 2),
                     "b" => CA_BOOLEAN([[1, 0], [1, 1], [0, 0], [1, 0]]),
                     "s" => CArray.const_string(%w[a b c d e f g h]).reshape(4, 2))
    df["p"][1, 1] = UNDEF
    g = df.group_by("k")
    assert_equal [[4.0, 5.0, 6.0], [7.0, 11.0, 9.0]], g.mean["p"].to_a
    assert_equal [[8.0, 10.0, 12.0], [14.0, UNDEF, 18.0]], g.sum(min_count: 2)["p"].to_a
    assert_kind_of CATime, g.mean["t"]
    assert_equal CArray.time(%w[2024-01-03 2024-01-04 2024-01-05 2024-01-06]).reshape(2, 2).to_a,
                 g.mean["t"].to_a
    assert_equal %w[p b], g.sum.column_names                    # a time has no sum, a string no sum
    assert_equal [[0.5, 0.0], [1.0, 0.5]], g.mean["b"].to_a
    assert_equal [%w[a b], %w[c d]], g.min["s"].to_a
    a = g.aggregate("pmax" => ["p", :max, { min_count: 2 }], "pv" => ["p", :variance])
    assert_equal [[7.0, 8.0, 9.0], [10.0, UNDEF, 12.0]], a["pmax"].to_a
    assert_equal [2, 3], a["pv"].shape
  end

  # The key column is the result's index, so it must not also come back as a
  # reduced column -- whatever its data type. A string key was excluded only
  # because reductions skip object columns, which left a numeric key colliding
  # with the axis name it had just been given.
  def test_mean_shortcut_with_a_numeric_key
    df = CAFrame.new("id" => CA_INT32([7, 7, 9]),
                     "v"  => CA_FLOAT64([1, 2, 3]))
    m = df.group_by("id").mean
    assert_equal ["v"], m.column_names
    assert_equal "id", m.axis_name
    assert_equal [7, 9], m.index.to_a
    assert_equal [1.5, 3.0], m["v"].to_a
  end

  # A composite numeric key has the same duty: neither key column is a result
  # column, so the result has the same column set as the string-key case.
  def test_mean_shortcut_with_a_composite_numeric_key
    df = CAFrame.new("a" => CA_INT32([1, 1, 2]),
                     "b" => CA_INT32([5, 5, 6]),
                     "v" => CA_FLOAT64([1, 2, 3]))
    m = df.group_by("a", "b").mean
    assert_equal ["a", "b", "v"], m.column_names
    assert_nil m.index
    assert_equal [1.5, 3.0], m["v"].to_a
  end

  # Every reduction in the family goes through the same path.
  def test_every_reduction_shortcut_accepts_a_numeric_key
    df = CAFrame.new("id" => CA_INT32([7, 7, 9]),
                     "v"  => CA_FLOAT64([1, 2, 3]))
    grp = df.group_by("id")
    [:mean, :sum, :min, :max].each do |op|
      assert_equal ["v"], grp.public_send(op).column_names, "#{op} kept the key column"
    end
  end

  def test_composite_key
    df = CAFrame.new(
      "a" => CA_OBJECT(["x", "x", "y"]),
      "b" => CA_INT32([1, 2, 1]),
      "v" => CA_FLOAT64([10, 20, 30]),
    )
    stat = df.group_by("a", "b").aggregate("s" => ["v", :sum])
    assert_nil stat.index
    assert_equal ["a", "b", "s"], stat.column_names
    assert_equal ["x", "x", "y"], stat["a"].to_a
    assert_equal [1, 2, 1], stat["b"].to_a
    assert_equal :int32, stat["b"].data_type
    assert_equal [10.0, 20.0, 30.0], stat["s"].to_a
  end

  # A CArray key among several names its column by its position, and a
  # result column with a key column's name is refused.
  def test_composite_key_with_an_unnamed_key
    df = CAFrame.new("a" => CA_OBJECT(["x", "x", "y"]), "v" => CA_FLOAT64([10, 20, 30]))
    stat = df.group_by("a", CA_INT32([1, 1, 2])).sum
    assert_equal ["a", "key1", "v"], stat.column_names
    assert_equal [1, 2], stat["key1"].to_a
    err = assert_raise(ArgumentError) {
      df.group_by("a", CA_INT32([1, 1, 2])).aggregate("a" => ["v", :sum])
    }
    assert_match(/a result column has the name of a key column: "a"/, err.message)
  end

  def test_external_carray_key
    df = CAFrame.new("v" => CA_FLOAT64([1, 2, 3, 4]))
    stat = df.group_by(CA_INT32([0, 1, 0, 1])).aggregate("s" => ["v", :sum])
    assert_equal [4.0, 6.0], stat["s"].to_a
  end

  def test_external_key_length_mismatch_raises
    df = CAFrame.new("v" => CA_FLOAT64([1, 2, 3]))
    assert_raise(ArgumentError) { df.group_by(CA_INT32([0, 1])) }
  end

  def test_masked_key_rows_excluded
    st = CA_OBJECT(["a", "b", "a"])
    st[1] = UNDEF
    df = CAFrame.new("st" => st, "v" => CA_FLOAT64([10, 20, 30]))
    stat = df.group_by("st").aggregate("s" => ["v", :sum])
    # only group "a": 10 + 30
    assert_equal [40.0], stat["s"].to_a
  end

  # A single masked key cell means the row's group is undetermined, and such a
  # row forms no group (test_masked_key_rows_excluded). A composite key has to
  # say the same: one undetermined component makes the tuple undetermined, not
  # a group of its own labelled with UNDEF.
  def test_masked_component_of_a_composite_key_excludes_the_row
    k = CA_OBJECT(["a", "b", "c"])
    k[1] = UNDEF
    df = CAFrame.new("k" => k,
                     "p" => CA_OBJECT(["p", "p", "p"]),
                     "v" => CA_FLOAT64([1, 2, 3]))
    grp = df.group_by("k", "p")
    assert_equal 2, grp.ngroups
    assert_equal [["a", "p"], ["c", "p"]], grp.labels.to_a
    assert_equal [1.0, 3.0], grp.aggregate("s" => ["v", :sum])["s"].to_a
  end

  # The grouping and its index are taken when group_by is called; the values
  # are read when a reduction is.  A later change to the key does not rename
  # the groups.
  def test_index_is_taken_with_the_grouping
    df = CAFrame.new("k" => CA_INT32([1, 1, 2, 2, 3]), "v" => CA_FLOAT64([10, 20, 30, 40, 50]))
    g = df.group_by("k")
    df["k"][2] = 1
    df["k"][0] = UNDEF
    r = g.mean
    assert_equal [1, 2, 3], r.index.to_a
    assert_equal [15.0, 35.0, 50.0], r["v"].to_a
  end

  def test_index_of_an_external_key_is_taken_with_the_grouping
    key = CA_INT32([1, 1, 2])
    df = CAFrame.new("v" => CA_FLOAT64([10, 20, 30]))
    g = df.group_by(key)
    key[0] = 7
    assert_equal [1, 2], g.sum.index.to_a
  end

  def test_index_after_a_splice_names_the_rows_grouped
    df = CAFrame.new("k" => CA_INT32([1, 1, 2]), "v" => CA_FLOAT64([10, 20, 30]))
    g = df.group_by("k")
    df[0..1] = CAFrame.new("k" => CA_INT32([2, 2]), "v" => CA_FLOAT64([7, 8]))
    assert_equal [1, 2], g.mean.index.to_a
  end

  def test_values_are_read_when_reduced
    df = CAFrame.new("k" => CA_INT32([1, 1, 2]), "v" => CA_FLOAT64([10, 20, 30]))
    g = df.group_by("k")
    df["v"][2] = 90
    assert_equal [15.0, 90.0], g.mean["v"].to_a
  end

  def test_results_do_not_share_an_index
    df = CAFrame.new("k" => CA_INT32([1, 1, 2]), "v" => CA_FLOAT64([10, 20, 30]))
    g = df.group_by("k")
    a = g.mean
    a.index[0] = 9
    assert_equal [1, 2], g.sum.index.to_a
    t = CArray.time(["2024-01-01 00:10", "2024-01-01 01:10"], unit: :m)
    g = CAFrame.new("t" => t, "v" => CA_FLOAT64([1, 2])).resample("t", "1 hour")
    refute g.mean.index.equal?(g.sum.index)
  end

  def test_empty_group_by_raises
    assert_raise(ArgumentError) { @df.group_by }
  end

  # A column is in a convenience reduction when its type defines it, whatever
  # its storage data type: a time column has a mean but no sum, a string
  # column a minimum but no mean.
  def test_convenience_reductions_take_every_column_whose_type_answers
    df = CAFrame.new("k" => CA_INT32([1, 1, 2]),
                     "t" => CArray.time(["2024-01-01", "2024-01-03", "2024-01-05"]),
                     "v" => CA_FLOAT64([1, 2, 3]),
                     "s" => CArray.const_string(%w[a b c]),
                     "b" => CA_BOOLEAN([1, 0, 1]),
                     "o" => CA_OBJECT([1, 2, 3]),
                     "z" => CA_CMPLX128([1, 2, 3]))
    g = df.group_by("k")
    assert_equal %w[v b o z],         g.sum.column_names
    assert_equal %w[t v b o z],       g.mean.column_names
    assert_equal %w[t v s b o],       g.min.column_names
    assert_equal %w[t v s b o],       g.max.column_names
    mean = g.mean["t"]
    assert_kind_of CATime, mean
    assert_equal CArray.time(["2024-01-02", "2024-01-05"]).to_a, mean.to_a
    assert_equal ["a", "c"], g.min["s"].to_a
    # an empty frame keeps the same columns, except an object column, which
    # has no value to show what it holds
    e = df[CA_BOOLEAN([0, 0, 0])].group_by("k")
    assert_equal %w[t v s b], e.min.column_names
    assert_equal %w[t v b z], e.mean.column_names
  end

  def test_minimum_of_a_raw_fixlen_column_per_group
    fx = CArray.fixlen(3, bytes: 2)
    fx[0] = "cd"; fx[1] = "ab"; fx[2] = "ef"
    df = CAFrame.new("k" => CA_INT32([1, 1, 2]), "f" => fx)
    assert_equal ["ab", "ef"], df.group_by("k").min["f"].to_a
    assert_equal ["ab", "ef"], fx.group_by_category(CA_INT32([1, 1, 2]).categorize).min.to_a
  end

  # keep_rows: true gives each row its own group's result, in the frame's
  # rows and index; a row whose key is masked is UNDEF.
  def test_keep_rows_gives_each_row_its_group
    @df["station"][4] = UNDEF
    g = @df.group_by("station")
    m = g.mean(keep_rows: true)
    assert_equal 5, m.nrow
    assert_equal [20.55, 27.65, 20.55, 27.65, UNDEF], m["temp"].to_a.map { |v| UNDEF.equal?(v) ? v : v.round(2) }
    assert_equal [[3.0, 4.0], [5.0, 6.0], [3.0, 4.0], [5.0, 6.0]], m["wind"][0..3, nil].to_a
    a = g.aggregate("hi" => ["temp", :max], "rng" => ["temp", ->(c) { c.max - c.min }], keep_rows: true)
    assert_equal [22.1, 30.0, 22.1, 30.0, UNDEF], a["hi"].to_a
    assert_in_delta 3.1, a["rng"][0], 1e-12
    t = g.table(keep_rows: true) { |f| { "n" => f.nrow } }
    assert_equal [2, 2, 2, 2, UNDEF], t["n"].to_a
    assert_equal 2, g.mean.nrow
  end

  # Named columns give the frame of those columns, one row per group; with
  # keep_rows one comes back as df[name] gives it, several as a frame.
  def test_reductions_take_column_names
    g = @df.group_by("station")
    r = g.mean("temp")
    assert_equal ["temp"], r.column_names
    assert_equal g.mean.index.to_a, r.index.to_a
    assert_equal [20.55, 27.65, 15.0], r["temp"].to_a.map { |v| v.round(2) }
    assert_equal [22.1, 30.0, 22.1, 30.0, 15.0], g.max("temp", keep_rows: true).to_a
    r = g.max("temp", "wind")
    assert_equal %w[temp wind], r.column_names
    assert_equal [22.1, 30.0, 15.0], r["temp"].to_a
    assert_equal [3, 2], r["wind"].shape
    assert_equal [1.55, -2.35, -1.55, 2.35, 0.0],
                 (@df["temp"] - g.mean("temp", keep_rows: true)).to_a.map { |v| v.round(2) }
    assert_raise(KeyError) { g.mean("nope") }
    assert_raise(TypeError) { g.mean(:temp) }
    err = assert_raise(ArgumentError) { g.sum("station") }
    assert_equal 'sum: "station" is the group key, already in the result', err.message
    d = CAFrame.new("k" => CA_INT32([1, 1]), "s" => CA_OBJECT(%w[x y]))
    err = assert_raise(CArray::DataTypeError) { d.group_by("k").sum("s") }
    assert_equal 'sum: column "s" (object) has no sum', err.message
  end

  def test_is_duplicate_marks_later_repeats
    df = CAFrame.new("a" => CA_INT32([1, 1, 2, 1, 2, 1]),
                     "b" => CA_OBJECT(%w[x x y z y x]),
                     "f" => CA_FLOAT64([Float::NAN, Float::NAN, 0.0, 1, -0.0, 3]))
    df["a"][5] = UNDEF
    assert_equal [false, true, false, false, true, false], df.is_duplicate.to_a
    assert_equal [false, true, false, true, true, false], df.is_duplicate("a").to_a
    assert_equal [false, true, false, false, true, false], df.is_duplicate("f").to_a
    assert_equal 4, df[df.is_duplicate("a", "b").not].nrow
    assert_raise(TypeError) { df.is_duplicate(:a) }
    assert_raise(KeyError) { df.is_duplicate("zz") }
    assert_raise(ArgumentError) { CAFrame.new("v" => CArray.float64(3, 2)).is_duplicate }
  end

  # except: names the occurrence left unmarked; :none marks every row whose
  # values appear more than once, so its negation is the rows seen once.
  def test_is_duplicate_except
    df = CAFrame.new("a" => CA_INT32([1, 2, 1, 1, 3, 2]))
    assert_equal [false, false, true, true, false, true], df.is_duplicate(except: :first).to_a
    assert_equal [true, true, true, false, false, false], df.is_duplicate(except: :last).to_a
    assert_equal [true, true, true, true, false, true], df.is_duplicate(except: :none).to_a
    df["a"][4] = UNDEF
    assert_equal [true, true, true, true, false, true], df.is_duplicate(except: :none).to_a
    err = assert_raise(ArgumentError) { df.is_duplicate(except: false) }
    assert_equal "is_duplicate: except: must be :first, :last or :none (got false)", err.message
  end

  # The values the groups give are typed as from_records types a record's:
  # Integers int64, numbers float64, missing UNDEF, anything else object.
  def test_table_and_proc_results_are_typed
    df = CAFrame.new("k" => CA_OBJECT(%w[a b a c]), "v" => CA_FLOAT64([1, 2, 3, 4]))
    df["v"][3] = UNDEF
    g = df.group_by("k")
    t = g.table { |f| { "n" => f.nrow, "hi" => f["v"].max, "big" => f.nrow > 1, "s" => "x" } }
    assert_equal({ "n" => :int64, "hi" => :float64, "big" => :object, "s" => CAString }, t.data_types)
    assert_equal [3.0, 2.0, UNDEF], t["hi"].to_a
    a = g.aggregate("r" => ["v", ->(c) { c.count_not_masked == 0 ? nil : c.max - c.min }])
    assert_equal :float64, a["r"].data_type
    assert_equal [2.0, 0.0, UNDEF], a["r"].to_a
    assert_equal :int64, g.table(keep_rows: true) { |f| { "n" => f.nrow } }["n"].data_type
  end

  def test_keep_rows_keeps_the_index
    df = CAFrame.new({ "k" => CA_OBJECT(%w[a b a]), "v" => CA_FLOAT64([1, 2, 5]) }, index: CA_INT32([7, 8, 9]), axis_name: "id")
    m = df.group_by("k").mean(keep_rows: true)
    assert_equal [7, 8, 9], m.index.to_a
    assert_equal "id", m.axis_name
    assert_equal [3.0, 2.0, 3.0], m["v"].to_a
  end
end

class TestCAFrameJoin < Test::Unit::TestCase
  def setup
    @df = CAFrame.new(
      "station" => CA_OBJECT(["tokyo", "osaka", "tokyo"]),
      "temp"    => CA_FLOAT64([22.1, 25.3, 19.0]),
    )
    @meta = CAFrame.new(
      "station" => CA_OBJECT(["tokyo", "osaka", "kyoto"]),
      "lat"     => CA_FLOAT64([35.7, 34.7, 35.0]),
      "wvec"    => CA_FLOAT64([[1, 2], [3, 4], [5, 6]]),
    )
  end

  def test_left_join_is_row_preserving
    j = @df.join(@meta, on: "station")
    assert_equal 3, j.nrow
    assert_equal ["station", "temp", "lat", "wvec"], j.column_names
    assert_equal [22.1, 25.3, 19.0], j["temp"].to_a
    assert_equal [35.7, 34.7, 35.7], j["lat"].to_a
  end

  def test_left_join_nd_column_gathered
    j = @df.join(@meta, on: "station")
    # tokyo -> [1,2], osaka -> [3,4], tokyo -> [1,2]
    assert_equal [[1.0, 2.0], [3.0, 4.0], [1.0, 2.0]], j["wvec"].to_a
  end

  def test_left_join_miss_is_undef
    df = CAFrame.new("station" => CA_OBJECT(["tokyo", "nagoya"]), "t" => CA_FLOAT64([1, 2]))
    j = df.join(@meta, on: "station")
    assert_equal 35.7, j["lat"][0]
    assert_equal UNDEF, j["lat"][1]
    # N-D miss row fully masked
    assert_equal UNDEF, j["wvec"][1, 0]
    assert_equal UNDEF, j["wvec"][1, 1]
  end

  def test_inner_join
    j = @df.join(@meta, on: "station", how: :inner)
    assert_equal ["tokyo", "osaka", "tokyo"], j["station"].to_a
    assert_equal [35.7, 34.7, 35.7], j["lat"].to_a
  end

  def test_outer_join
    j = @df.join(@meta, on: "station", how: :outer)
    assert_equal ["tokyo", "osaka", "tokyo", "kyoto"], j["station"].to_a
    assert_equal [22.1, 25.3, 19.0, UNDEF], j["temp"].to_a  # kyoto has no left row
    assert_equal 35.0, j["lat"][3]
  end

  def test_left_join_keeps_index
    d = CAFrame.new(
      "id" => CA_INT32([100, 200, 300]),
      "station" => CA_OBJECT(["tokyo", "osaka", "tokyo"]),
      "temp" => CA_FLOAT64([1, 2, 3]),
    ).set_index("id")
    j = d.join(@meta, on: "station")
    assert_equal "id", j.axis_name
    assert_equal [100, 200, 300], j.index.to_a
  end

  def test_outer_join_carries_left_index
    # The index rides the left rows just like the left columns: rows with no
    # left match (outer/right) become UNDEF.
    d = CAFrame.new(
      "id" => CA_INT32([100, 200, 300]),
      "station" => CA_OBJECT(["tokyo", "osaka", "tokyo"]),
      "temp" => CA_FLOAT64([1, 2, 3]),
    ).set_index("id")
    j = d.join(@meta, on: "station", how: :outer)
    assert_equal "id", j.axis_name
    # every left row, then kyoto, which has no left row
    assert_equal [100, 200, 300, UNDEF], j.index.to_a
  end

  def test_inner_join_carries_left_index
    d = CAFrame.new(
      "id" => CA_INT32([100, 200, 300]),
      "station" => CA_OBJECT(["tokyo", "osaka", "tokyo"]),
      "temp" => CA_FLOAT64([1, 2, 3]),
    ).set_index("id")
    j = d.join(@meta, on: "station", how: :inner)
    # every left row has a match, so every left id stays
    assert_equal [100, 200, 300], j.index.to_a
  end

  def test_collision_auto_suffixes_both_sides
    other = CAFrame.new("station" => CA_OBJECT(["tokyo", "osaka"]),
                        "temp" => CA_FLOAT64([9, 8]), "lat" => CA_FLOAT64([35.7, 34.7]))
    j = @df.join(other, on: "station")
    # key stays single; colliding "temp" suffixed both sides; "lat" untouched
    assert_equal ["station", "temp_left", "temp_right", "lat"], j.column_names
    assert_equal [22.1, 25.3, 19.0], j["temp_left"].to_a
    assert_equal [9.0, 8.0, 9.0], j["temp_right"].to_a
  end

  def test_custom_suffixes
    other = CAFrame.new("station" => CA_OBJECT(["tokyo"]), "temp" => CA_FLOAT64([9]))
    j = @df.join(other, on: "station", suffixes: ["_obs", "_fcst"])
    assert_equal ["station", "temp_obs", "temp_fcst"], j.column_names
  end

  def test_suffixes_false_raises_on_collision
    other = CAFrame.new("station" => CA_OBJECT(["tokyo"]), "temp" => CA_FLOAT64([9]))
    assert_raise(ArgumentError) { @df.join(other, on: "station", suffixes: false) }
  end

  def test_no_collision_no_suffix
    j = @df.join(@meta, on: "station")
    assert_equal ["station", "temp", "lat", "wvec"], j.column_names
  end

  def test_inner_join_suffixes_collision
    other = CAFrame.new("station" => CA_OBJECT(["tokyo", "osaka"]), "temp" => CA_FLOAT64([9, 8]))
    j = @df.join(other, on: "station", how: :inner)
    assert_includes j.column_names, "temp_left"
    assert_includes j.column_names, "temp_right"
  end

  def test_bad_suffixes_raise
    other = CAFrame.new("station" => CA_OBJECT(["tokyo"]), "temp" => CA_FLOAT64([9]))
    assert_raise(ArgumentError) { @df.join(other, on: "station", suffixes: ["_x"]) }
  end

  def test_secondary_suffix_collision_raises
    left  = CAFrame.new("station" => CA_OBJECT(["tokyo"]),
                        "temp" => CA_FLOAT64([1]), "temp_left" => CA_FLOAT64([9]))
    right = CAFrame.new("station" => CA_OBJECT(["tokyo"]), "temp" => CA_FLOAT64([2]))
    assert_raise(ArgumentError) { left.join(right, on: "station") }
  end

  def test_unknown_how_raises
    assert_raise(ArgumentError) { @df.join(@meta, on: "station", how: :sideways) }
  end
end

class TestCAFrameJoinSeveralKeys < Test::Unit::TestCase
  def setup
    @obs  = CAFrame.new({"station" => CA_OBJECT(%w[a a b b]),
                         "day"     => CA_INT32([1, 2, 1, 2]),
                         "t"       => CA_FLOAT64([10, 11, 12, 13])})
    @fcst = CAFrame.new({"station" => CA_OBJECT(%w[b a c]),
                         "day"     => CA_INT32([1, 2, 1]),
                         "f"       => CA_FLOAT64([20, 21, 22])})
  end

  def rows(df, names)
    (0...df.nrow).map { |i| names.map { |n| v = df[n][i]; UNDEF.equal?(v) ? nil : v } }
  end

  def test_rows_match_when_every_key_matches
    j = @obs.join(@fcst, on: ["station", "day"])
    assert_equal %w[station day t f], j.column_names
    assert_equal [["a", 1, 10.0, nil], ["a", 2, 11.0, 21.0],
                  ["b", 1, 12.0, 20.0], ["b", 2, 13.0, nil]],
                 rows(j, %w[station day t f])
  end

  def test_inner_and_outer
    assert_equal [["a", 2, 11.0, 21.0], ["b", 1, 12.0, 20.0]],
                 rows(@obs.join(@fcst, on: ["station", "day"], how: :inner), %w[station day t f])
    outer = @obs.join(@fcst, on: ["station", "day"], how: :outer)
    assert_equal ["c", 1, nil, 22.0], rows(outer, %w[station day t f]).last
    assert_equal 5, outer.nrow
  end

  def test_right_join
    j = @obs.join(@fcst, on: ["station", "day"], how: :right)
    assert_equal [["b", 1, 12.0, 20.0], ["a", 2, 11.0, 21.0], ["c", 1, nil, 22.0]],
                 rows(j, %w[station day t f])
  end

  def test_a_masked_key_cell_matches_nothing
    @obs["day"][2] = UNDEF
    @fcst["station"][1] = UNDEF
    j = @obs.join(@fcst, on: ["station", "day"], how: :inner)
    assert_equal 0, j.nrow
  end

  def test_a_pair_key_matches_many_rows_as_sql
    fcst = CAFrame.new({"station" => CA_OBJECT(%w[a a]), "day" => CA_INT32([2, 2]),
                        "f" => CA_FLOAT64([1, 2])})
    j = @obs.join(fcst, on: ["station", "day"], how: :inner)
    assert_equal [["a", 2, 11.0, 1.0], ["a", 2, 11.0, 2.0]], rows(j, %w[station day t f])
  end

  def test_key_types_are_reconciled_per_column
    fcst = CAFrame.new({"station" => CA_OBJECT(%w[b]), "day" => CA_FLOAT64([1.0]),
                        "f" => CA_FLOAT64([5])})
    j = @obs.join(fcst, on: ["station", "day"], how: :outer)
    assert_equal :float64, j["day"].data_type
    assert_equal ["b", 1.0, 12.0, 5.0], rows(j, %w[station day t f])[2]
  end

  def test_a_one_name_array_is_one_key
    assert_equal rows(@obs.join(@fcst, on: "day"), %w[day t f]),
                 rows(@obs.join(@fcst, on: ["day"]), %w[day t f])
  end

  def test_refuses_no_key_and_a_repeated_key
    assert_raise(ArgumentError) { @obs.join(@fcst, on: []) }
    assert_raise(ArgumentError) { @obs.join(@fcst, on: %w[day day]) }
    assert_raise(TypeError)     { @obs.join(@fcst, on: ["day", :station]) }
  end
end

class TestCAFrameAlign < Test::Unit::TestCase
  def setup
    # 10-min series (minutes) with a gap 720 -> 760 (750,740,730 missing)
    @df = CAFrame.new(
      "time" => CA_INT64([700, 710, 720, 760, 770]),
      "temp" => CA_FLOAT64([0.8, 0.7, 0.6, 0.4, 0.3]),
      "rh"   => CA_INT32([53, 55, 58, 62, 60]),
    )
    @ref = CA_INT64([700, 710, 720, 730, 740, 750, 760, 770])
  end

  def test_align_inserts_missing_rows_as_undef
    out = @df.align("time", @ref)
    assert_equal 8, out.nrow
    assert_equal @ref.to_a, out["time"].to_a               # key column = reference
    assert_equal [0.8, 0.7, 0.6, UNDEF, UNDEF, UNDEF, 0.4, 0.3], out["temp"].to_a
    assert_equal [53, 55, 58, UNDEF, UNDEF, UNDEF, 62, 60], out["rh"].to_a
  end

  def test_align_keeps_int_type_no_float_promotion
    out = @df.align("time", @ref)
    assert_equal :int32, out["rh"].data_type              # gaps are UNDEF, not float NaN
  end

  def test_align_on_index
    out = @df.set_index("time").align("time", @ref)
    assert_equal "time", out.axis_name
    assert_equal @ref.to_a, out.index.to_a
    assert_equal [0.8, 0.7, 0.6, UNDEF, UNDEF, UNDEF, 0.4, 0.3], out["temp"].to_a
  end

  def test_align_datetime_object_keys
    require "date"
    mk = ->(h, m) { DateTime.new(2023, 1, 26, h, m) }
    df = CAFrame.new(
      "time" => CA_OBJECT([mk[11, 40], mk[12, 20]]),
      "temp" => CA_FLOAT64([0.8, 0.3]),
    )
    ref = CA_OBJECT([mk[11, 40], mk[11, 50], mk[12, 20]])
    out = df.align("time", ref)
    assert_equal [0.8, UNDEF, 0.3], out["temp"].to_a
  end

  def test_align_nd_column_missing_row_fully_masked
    df = CAFrame.new(
      "time" => CA_INT64([700, 720]),
      "wind" => CA_FLOAT64([[1, 2], [3, 4]]),
    )
    out = df.align("time", CA_INT64([700, 710, 720]))
    assert_equal [1.0, 2.0], out["wind"][0, nil].to_a
    assert_equal UNDEF, out["wind"][1, 0]
    assert_equal UNDEF, out["wind"][1, 1]
    assert_equal [3.0, 4.0], out["wind"][2, nil].to_a
  end

  def test_align_accepts_array_reference
    out = @df.align("time", [700, 710, 720, 730, 740, 750, 760, 770])
    assert_equal 8, out.nrow
  end
end

class TestCAFramePaste < Test::Unit::TestCase
  def test_binds_columns_by_position
    a = CAFrame.new("s" => CA_OBJECT(%w[x y]), "temp" => CA_FLOAT64([1, 2]))
    b = CAFrame.new("rh" => CA_FLOAT64([40, 60]), "wind" => CA_FLOAT64([[1, 2], [3, 4]]))
    r = a.paste(b)
    assert_equal %w[s temp rh wind], r.column_names
    assert_equal 2, r.nrow
    assert_equal [[1.0, 2.0], [3.0, 4.0]], r["wind"].to_a
  end

  def test_collision_suffixes_both_sides
    a = CAFrame.new("s" => CA_OBJECT(%w[x y]), "temp" => CA_FLOAT64([1, 2]))
    c = CAFrame.new("temp" => CA_FLOAT64([9, 8]), "p" => CA_FLOAT64([1, 2]))
    r = a.paste(c)
    assert_equal %w[s temp_left temp_right p], r.column_names
    assert_equal [1.0, 2.0], r["temp_left"].to_a
    assert_equal [9.0, 8.0], r["temp_right"].to_a
  end

  def test_custom_suffixes_and_false
    a = CAFrame.new("temp" => CA_FLOAT64([1]))
    c = CAFrame.new("temp" => CA_FLOAT64([9]))
    assert_equal %w[temp_a temp_c], a.paste(c, suffixes: ["_a", "_c"]).column_names
    assert_raise(ArgumentError) { a.paste(c, suffixes: false) }
  end

  def test_nrow_mismatch_raises
    a = CAFrame.new("t" => CA_FLOAT64([1, 2]))
    assert_raise(ArgumentError) { a.paste(CAFrame.new("z" => CA_INT32([1, 2, 3]))) }
  end

  def test_keeps_left_index_drops_other_index
    ai = CAFrame.new("v" => CA_FLOAT64([1, 2]), "t" => CA_INT64([10, 20])).set_index("t")
    bi = CAFrame.new("w" => CA_FLOAT64([3, 4]))
    ri = ai.paste(bi)
    assert_equal "t", ri.axis_name
    assert_equal [10, 20], ri.index.to_a
    assert_equal %w[v w], ri.column_names
  end

  def test_non_frame_raises
    assert_raise(ArgumentError) { CAFrame.new("t" => CA_INT32([1])).paste([1]) }
  end

  # ---------- CAFrame.paste class method (N-ary symmetric) ----------

  def test_class_method_binds_three_frames
    a = CAFrame.new("s" => CA_OBJECT(%w[x y]))
    b = CAFrame.new("t" => CA_FLOAT64([1, 2]))
    c = CAFrame.new("u" => CA_INT32([10, 20]))
    r = CAFrame.paste(a, b, c)
    assert_equal %w[s t u], r.column_names
    assert_equal 2, r.nrow
  end

  def test_class_method_accepts_array_argument
    a = CAFrame.new("s" => CA_OBJECT(%w[x y]))
    b = CAFrame.new("t" => CA_FLOAT64([1, 2]))
    r = CAFrame.paste([a, b])
    assert_equal %w[s t], r.column_names
  end

  def test_class_method_three_frame_collision_needs_k_suffixes
    a = CAFrame.new("temp" => CA_FLOAT64([1, 2]))
    b = CAFrame.new("temp" => CA_FLOAT64([3, 4]))
    c = CAFrame.new("temp" => CA_FLOAT64([5, 6]))
    # Without a 3-element suffix list, DEFAULT (2-element) raises.
    assert_raise(ArgumentError) { CAFrame.paste(a, b, c) }
    r = CAFrame.paste(a, b, c, suffixes: ["_a", "_b", "_c"])
    assert_equal %w[temp_a temp_b temp_c], r.column_names
  end

  def test_class_method_collision_free_no_suffixes_needed
    a = CAFrame.new("s" => CA_OBJECT(%w[x y]))
    b = CAFrame.new("t" => CA_FLOAT64([1, 2]))
    c = CAFrame.new("u" => CA_INT32([10, 20]))
    # Even without suffixes:, collision-free paste of 3 works with default.
    r = CAFrame.paste(a, b, c)
    assert_equal %w[s t u], r.column_names
  end

  def test_class_method_nrow_mismatch_raises
    a = CAFrame.new("t" => CA_FLOAT64([1, 2]))
    b = CAFrame.new("z" => CA_INT32([1, 2, 3]))
    assert_raise(ArgumentError) { CAFrame.paste(a, b) }
  end

  def test_class_method_keeps_first_frame_index
    ai = CAFrame.new("v" => CA_FLOAT64([1, 2]), "t" => CA_INT64([10, 20])).set_index("t")
    bi = CAFrame.new("w" => CA_FLOAT64([3, 4]))
    ci = CAFrame.new("x" => CA_FLOAT64([5, 6]))
    r = CAFrame.paste(ai, bi, ci)
    assert_equal "t", r.axis_name
    assert_equal [10, 20], r.index.to_a
  end

  def test_class_method_empty_and_non_frame_raise
    assert_raise(ArgumentError) { CAFrame.paste }
    assert_raise(ArgumentError) { CAFrame.paste(CAFrame.new("t" => CA_INT32([1])), 42) }
  end

  def test_class_method_wrong_suffix_length_raises
    a = CAFrame.new("temp" => CA_FLOAT64([1]))
    b = CAFrame.new("temp" => CA_FLOAT64([2]))
    c = CAFrame.new("temp" => CA_FLOAT64([3]))
    # Suffix array length must match frame count when collision exists.
    assert_raise(ArgumentError) { CAFrame.paste(a, b, c, suffixes: ["_x", "_y"]) }
  end

  def test_class_method_result_shares_column_storage
    # paste is a view frame — writes to result columns propagate to inputs.
    a = CAFrame.new("t" => CA_FLOAT64([1, 2]))
    b = CAFrame.new("u" => CA_FLOAT64([3, 4]))
    r = CAFrame.paste(a, b)
    r["t"][0] = 99.0
    assert_equal 99.0, a["t"][0]
    r["u"][1] = 77.0
    assert_equal 77.0, b["u"][1]
  end
end

class TestCAFrameMeld < Test::Unit::TestCase
  # CAFrame.meld — view frame, strict same-dtype per column, writes propagate.

  def test_stacks_rows_matching_columns_by_name
    a = CAFrame.new("s" => CA_OBJECT(%w[x y]), "t" => CA_FLOAT64([1, 2]))
    b = CAFrame.new("t" => CA_FLOAT64([4, 5]), "s" => CA_OBJECT(%w[p q])) # order differs
    r = CAFrame.meld(a, b)
    assert_equal 4, r.nrow
    assert_equal %w[s t], r.column_names
    assert_equal %w[x y p q], r["s"].to_a
    assert_equal [1.0, 2.0, 4.0, 5.0], r["t"].to_a
  end

  def test_dtype_mismatch_across_frames_raises
    # CAFrame.meld routes each column through CArray.meld — strict same-dtype.
    # Callers with mixed dtypes cast beforehand or use CAFrame.concatenate.
    a = CAFrame.new("t" => CA_FLOAT64([1, 2]))
    b = CAFrame.new("t" => CA_INT32([3]))
    assert_raise(ArgumentError) { CAFrame.meld(a, b) }
  end

  def test_preserves_mask
    a = CAFrame.new("t" => CA_FLOAT64([1, 2])); a["t"][1] = UNDEF
    b = CAFrame.new("t" => CA_FLOAT64([3]))
    assert_equal [false, true, false], CAFrame.meld(a, b)["t"].is_masked.to_a
  end

  def test_carries_nd_column
    u = CAFrame.new("w" => CA_FLOAT64([[1, 2], [3, 4]]))
    v = CAFrame.new("w" => CA_FLOAT64([[5, 6]]))
    assert_equal [[1.0, 2.0], [3.0, 4.0], [5.0, 6.0]], CAFrame.meld(u, v)["w"].to_a
  end

  def test_melds_index_when_all_indexed
    a = CAFrame.new("v" => CA_FLOAT64([1, 2]), "time" => CA_INT64([10, 20])).set_index("time")
    b = CAFrame.new("v" => CA_FLOAT64([3]), "time" => CA_INT64([30])).set_index("time")
    r = CAFrame.meld(a, b)
    assert_equal "time", r.axis_name
    assert_equal [10, 20, 30], r.index.to_a
    assert_equal [1.0, 2.0, 3.0], r["v"].to_a
  end

  def test_accepts_array_argument
    a = CAFrame.new("t" => CA_INT32([1]))
    b = CAFrame.new("t" => CA_INT32([2]))
    assert_equal [1, 2], CAFrame.meld([a, b])["t"].to_a
  end

  def test_single_frame_returns_view_sharing_input
    # N=1 meld returns a view frame sharing column storage with the input
    # (symmetric with N>=2 for the view-everywhere contract).
    a = CAFrame.new("t" => CA_FLOAT64([1, 2]))
    s = CAFrame.meld(a)
    assert_equal a["t"].to_a, s["t"].to_a
    s["t"][0] = 99.0
    assert_equal 99.0, a["t"][0]   # view semantic — write reaches parent
  end

  def test_column_set_mismatch_raises
    a = CAFrame.new("s" => CA_OBJECT(%w[x]), "t" => CA_FLOAT64([1]))
    b = CAFrame.new("s" => CA_OBJECT(%w[z]))
    assert_raise(ArgumentError) { CAFrame.meld(a, b) }
  end

  def test_index_mix_raises
    a = CAFrame.new("v" => CA_FLOAT64([1]), "time" => CA_INT64([10])).set_index("time")
    b = CAFrame.new("v" => CA_FLOAT64([2]))
    assert_raise(ArgumentError) { CAFrame.meld(a, b) }
  end

  def test_empty_and_non_frame_raise
    assert_raise(ArgumentError) { CAFrame.meld }
    assert_raise(ArgumentError) { CAFrame.meld(CAFrame.new("t" => CA_INT32([1])), "nope") }
  end
end

class TestCAFrameConcatenate < Test::Unit::TestCase
  # CAFrame.concatenate — eager frame, per-column auto-cast, independent result.

  def test_stacks_rows_matching_columns_by_name
    a = CAFrame.new("s" => CA_OBJECT(%w[x y]), "t" => CA_FLOAT64([1, 2]))
    b = CAFrame.new("t" => CA_INT32([4, 5]), "s" => CA_OBJECT(%w[p q]))   # int32 mix
    r = CAFrame.concatenate(a, b)
    assert_equal 4, r.nrow
    assert_equal %w[s t], r.column_names
    assert_equal %w[x y p q], r["s"].to_a
    # per-column auto-cast: int32 + float64 → float64
    assert_equal [1.0, 2.0, 4.0, 5.0], r["t"].to_a
    assert_equal :float64, r["t"].data_type
  end

  def test_result_is_independent_of_inputs
    a = CAFrame.new("t" => CA_FLOAT64([1, 2]))
    b = CAFrame.new("t" => CA_FLOAT64([3, 4]))
    r = CAFrame.concatenate(a, b)
    r["t"][0] = 99.0
    # Eager: writes to result don't propagate to inputs.
    assert_equal 1.0, a["t"][0]
    assert_equal 3.0, b["t"][0]
  end

  def test_preserves_mask
    a = CAFrame.new("t" => CA_FLOAT64([1, 2])); a["t"][1] = UNDEF
    b = CAFrame.new("t" => CA_FLOAT64([3]))
    assert_equal [false, true, false], CAFrame.concatenate(a, b)["t"].is_masked.to_a
  end

  def test_concatenates_index_when_all_indexed
    a = CAFrame.new("v" => CA_FLOAT64([1, 2]), "time" => CA_INT64([10, 20])).set_index("time")
    b = CAFrame.new("v" => CA_FLOAT64([3]), "time" => CA_INT64([30])).set_index("time")
    r = CAFrame.concatenate(a, b)
    assert_equal "time", r.axis_name
    assert_equal [10, 20, 30], r.index.to_a
    assert_equal [1.0, 2.0, 3.0], r["v"].to_a
  end

  def test_accepts_array_argument
    a = CAFrame.new("t" => CA_INT32([1]))
    b = CAFrame.new("t" => CA_INT32([2]))
    assert_equal [1, 2], CAFrame.concatenate([a, b])["t"].to_a
  end

  def test_column_set_mismatch_raises
    a = CAFrame.new("s" => CA_OBJECT(%w[x]), "t" => CA_FLOAT64([1]))
    b = CAFrame.new("s" => CA_OBJECT(%w[z]))
    assert_raise(ArgumentError) { CAFrame.concatenate(a, b) }
  end

  def test_index_mix_raises
    a = CAFrame.new("v" => CA_FLOAT64([1]), "time" => CA_INT64([10])).set_index("time")
    b = CAFrame.new("v" => CA_FLOAT64([2]))
    assert_raise(ArgumentError) { CAFrame.concatenate(a, b) }
  end

  def test_empty_and_non_frame_raise
    assert_raise(ArgumentError) { CAFrame.concatenate }
    assert_raise(ArgumentError) { CAFrame.concatenate(CAFrame.new("t" => CA_INT32([1])), "nope") }
  end
end

# A frame with no rows adds no values, so its data types take no part: a
# header-only CSV reads as object columns, which used to make meld refuse and
# concatenate demote every column to object.
class TestCAFrameJoinEmptyFrame < Test::Unit::TestCase
  def setup
    @full  = CAFrame.new("a" => CA_INT32([1, 2]), "b" => CA_FLOAT64([1.5, 2.5]))
    @empty = CAFrame.from_csv("a,b\n", types: :string)
  end

  def test_an_empty_frame_of_other_types_joins_in_either_place
    [[@full, @empty], [@empty, @full], [@empty, @full, @empty]].each do |frames|
      [:meld, :concatenate].each do |verb|
        r = CAFrame.public_send(verb, *frames)
        assert_equal [:int32, :float64], r.columns.map(&:data_type), verb.inspect
        assert_equal [[1, 2], [1.5, 2.5]], r.columns.map(&:to_a), verb.inspect
      end
    end
  end

  def test_all_empty_frames_keep_the_first_ones_types
    e = @full[CA_BOOLEAN([0, 0])]
    [:meld, :concatenate].each do |verb|
      r = CAFrame.public_send(verb, e, @empty)
      assert_equal 0, r.nrow
      assert_equal [:int32, :float64], r.columns.map(&:data_type)
    end
  end

  def test_an_empty_frame_still_has_to_agree_on_columns_and_index
    [:meld, :concatenate].each do |verb|
      assert_raise(ArgumentError) { CAFrame.public_send(verb, @full, CAFrame.new("a" => CA_INT32([]))) }
      indexed = CAFrame.new({ "a" => CA_INT32([]), "b" => CA_FLOAT64([]) }, index: CA_INT32([]), axis_name: "i")
      assert_raise(ArgumentError) { CAFrame.public_send(verb, @full, indexed) }
    end
  end

  def test_meld_still_writes_through_to_the_frames_with_rows
    r = CAFrame.meld(@empty, @full)
    r["a"][1] = 9
    assert_equal [1, 9], @full["a"].to_a
  end

  def test_meld_names_the_column_types_it_refuses
    a = CAFrame.new("t" => CA_INT32([1]))
    b = CAFrame.new("t" => CA_OBJECT([2]))
    err = assert_raise(ArgumentError) { CAFrame.meld(a, b) }
    assert_match(/column "t" is object in piece 1, int32 in piece 0/, err.message)
  end
end

class TestCAFrameSort < Test::Unit::TestCase
  def setup
    @df = CAFrame.new(
      "station" => CA_OBJECT(%w[tokyo osaka tokyo osaka]),
      "temp"    => CA_FLOAT64([22, 25, 19, 30]),
      "wind"    => CA_FLOAT64([[1, 2], [3, 4], [5, 6], [7, 8]]),
    )
  end

  def test_single_key_ascending
    s = @df.sort_by_key("temp")
    assert_equal [19.0, 22.0, 25.0, 30.0], s["temp"].to_a
    assert_equal %w[tokyo tokyo osaka osaka], s["station"].to_a
  end

  def test_multi_key_lexicographic
    m = @df.sort_by_key("station", "temp")
    assert_equal %w[osaka osaka tokyo tokyo], m["station"].to_a
    assert_equal [25.0, 30.0, 19.0, 22.0], m["temp"].to_a
  end

  def test_nd_column_rides_along
    m = @df.sort_by_key("station", "temp")
    assert_equal [[3.0, 4.0], [7.0, 8.0], [5.0, 6.0], [1.0, 2.0]], m["wind"].to_a
  end

  def test_returns_view_frame
    s = @df.sort_by_key("temp")
    assert_kind_of CAFrame, s
    refute_same @df["temp"], s["temp"]
  end

  def test_masked_key_rows_go_to_end
    dm = CAFrame.new("k" => CA_FLOAT64([3, 1, 2]), "v" => CA_OBJECT(%w[x y z]))
    dm["k"][0] = UNDEF
    sm = dm.sort_by_key("k")
    assert_equal [1.0, 2.0], sm["k"].to_a[0, 2]
    assert_equal UNDEF, sm["k"][2]
    assert_equal %w[y z x], sm["v"].to_a
  end

  def test_sort_by_datetime_index
    require "date"
    t = CArray.time(CA_OBJECT(%w[2024-03-01 2024-01-01 2024-02-01]), unit: :D)
    di = CAFrame.new("time" => t, "v" => CA_INT32([3, 1, 2])).set_index("time")
    si = di.sort_by_key("time")
    assert_equal [1, 2, 3], si["v"].to_a
  end

  def test_empty_missing_and_nd_key_raise
    assert_raise(ArgumentError) { @df.sort_by_key }
    assert_raise(KeyError)      { @df.sort_by_key("nope") }
    assert_raise(ArgumentError) { @df.sort_by_key("wind") } # N-D key
  end

  def test_sort_by_key_order_desc
    s = @df.sort_by_key("temp", descending: true)
    assert_equal [30.0, 25.0, 22.0, 19.0], s["temp"].to_a
  end

  def test_sort_by_key_per_key_direction
    df = CAFrame.new("station" => CA_OBJECT(%w[z a m a]),
                     "temp"    => CA_FLOAT64([25, 25, 19, 30]))
    m = df.sort_by_key(["temp", :desc], ["station", :asc])
    assert_equal [30.0, 25.0, 25.0, 19.0], m["temp"].to_a
    assert_equal %w[a a z m], m["station"].to_a
  end

  def test_sort_by_key_blanket_order_over_multi_key
    m = @df.sort_by_key("station", "temp", descending: true)
    assert_equal %w[tokyo tokyo osaka osaka], m["station"].to_a
    assert_equal [22.0, 19.0, 30.0, 25.0], m["temp"].to_a
  end

  def test_sort_by_key_mixed_bare_and_pair
    df = CAFrame.new("station" => CA_OBJECT(%w[z a m a]),
                     "temp"    => CA_FLOAT64([25, 25, 19, 30]))
    m = df.sort_by_key("station", ["temp", :desc]) # station asc, temp desc
    assert_equal %w[a a m z], m["station"].to_a
    assert_equal [30.0, 25.0, 19.0, 25.0], m["temp"].to_a
  end

  def test_sort_by_key_object_descending
    df = CAFrame.new("s" => CA_OBJECT(%w[b a b c]))
    assert_equal %w[c b b a], df.sort_by_key("s", descending: true)["s"].to_a
  end

  def test_sort_by_key_masked_position
    df = CAFrame.new("k" => CA_FLOAT64([3, 1, 2]))
    df["k"][0] = UNDEF
    assert_equal UNDEF, df.sort_by_key("k")["k"][2]                       # last (default)
    assert_equal UNDEF, df.sort_by_key("k", masked_position: :first)["k"][0]
  end

  def test_sort_by_key_bad_order_and_spec_raise
    assert_raise(ArgumentError) { @df.sort_by_key("temp", order: :desc) }   # the keyword is descending:
    assert_raise(ArgumentError) { @df.sort_by_key(["temp"]) }         # 1-element spec
    assert_raise(ArgumentError) { @df.sort_by_key(["temp", :up]) }    # bad per-key dir
  end

  def test_sort_by_block_masked_position
    df = CAFrame.new("k" => CA_FLOAT64([3, 1, 2]))
    df["k"][0] = UNDEF
    s = df.sort_by(masked_position: :first) { |f| f["k"] }
    assert_equal UNDEF, s["k"][0]
  end

  def test_sort_by_block_descending_via_dense_rank
    s = @df.sort_by { |f| f["temp"].rank_index(descending: true, method: :dense) }
    assert_equal [30.0, 25.0, 22.0, 19.0], s["temp"].to_a
  end

  def test_sort_by_block_descending_object_key
    df = CAFrame.new("s" => CA_OBJECT(%w[b a b c]), "v" => CA_INT32([1, 2, 3, 4]))
    s = df.sort_by { |f| f["s"].rank_index(descending: true, method: :dense) }
    assert_equal %w[c b b a], s["s"].to_a
  end

  def test_sort_by_block_multi_key_mixed_direction
    m = @df.sort_by { |f| [f["station"], f["temp"].rank_index(descending: true, method: :dense)] }
    assert_equal %w[osaka osaka tokyo tokyo], m["station"].to_a
    assert_equal [30.0, 25.0, 22.0, 19.0], m["temp"].to_a
  end

  def test_sort_by_block_descending_ties_fall_through_to_next_key
    # temp descending with a tie (25 twice); station breaks the tie ascending.
    # A dense rank keeps the tie equal so the later key is consulted.
    df = CAFrame.new("station" => CA_OBJECT(%w[z a m a]),
                     "temp"    => CA_FLOAT64([25, 25, 19, 30]))
    m = df.sort_by { |f| [f["temp"].rank_index(descending: true, method: :dense), f["station"]] }
    assert_equal [30.0, 25.0, 25.0, 19.0], m["temp"].to_a
    assert_equal %w[a a z m], m["station"].to_a
  end

  def test_sort_by_key_descending_puts_nan_last_and_passes_ties_on
    nan = Float::NAN
    df = CAFrame.new("a" => CA_FLOAT64([nan, 1, nan, nan, 1]), "b" => CA_INT32([3, 9, 1, 2, 0]))
    assert_equal [0, 9, 1, 2, 3], df.sort_by_key(["a", :desc], ["b", :asc])["b"].to_a
    df = CAFrame.new("a" => CA_FLOAT64([nan, 1, nan]), "b" => CA_INT32([0, 1, 2]))
    assert_equal [1, 0, 2], df.sort_by_key(["a", :desc])["b"].to_a
  end

  def test_sort_by_block_derived_key
    s = @df.sort_by { |f| (f["temp"] - 24).abs }
    assert_equal [25.0, 22.0, 19.0, 30.0], s["temp"].to_a
  end

  def test_sort_by_block_errors
    assert_raise(ArgumentError) { @df.sort_by }                       # no block
    assert_raise(ArgumentError) { @df.sort_by { |f| 42 } }            # non-CArray
    assert_raise(ArgumentError) { @df.sort_by { |f| CA_INT32([1,2]) } } # wrong length
    assert_raise(ArgumentError) { @df.sort_by { |f| [] } }            # empty
  end
end

# A join key gives each row one value: an N-D key column is refused by every
# key-matching verb rather than matched cell by cell.
class TestCAFrameJoinNDKey < Test::Unit::TestCase
  def setup
    @left  = CAFrame.new("wind" => CA_FLOAT64([[1.2, -0.3], [2.1, 0.5], [0.0, 0.0]]),
                         "t"    => CA_FLOAT64([1, 2, 3]))
    @right = CAFrame.new("wind" => CA_FLOAT64([[1.2, -0.3], [9, 9]]),
                         "z"    => CA_INT64([1, 2]))
  end

  def test_join_refuses_nd_key
    [:left, :inner, :outer, :right].each do |how|
      e = assert_raise(ArgumentError) { @left.join(@right, on: "wind", how: how) }
      assert_match(/join: the key "wind" has shape \[3, 2\], not one value per row/, e.message)
    end
  end

  def test_join_refuses_nd_key_on_the_right_only
    l = CAFrame.new("wind" => CA_FLOAT64([1, 2, 3]))
    e = assert_raise(ArgumentError) { l.join(@right, on: "wind") }
    assert_match(/has shape \[2, 2\]/, e.message)
  end

  def test_join_asof_refuses_nd_key
    e = assert_raise(ArgumentError) { @left.join_asof(@right, on: "wind") }
    assert_match(/join_asof: the key "wind" has shape \[3, 2\]/, e.message)
  end

  # A raw fixlen key is a cell-width blob: keys of different widths share
  # no value, and the join says so by the column (it named the set
  # operation it runs, `union`).  A fixlen string compares as strings.
  def test_join_refuses_raw_fixlen_keys_of_different_widths
    l = CAFrame.new("k" => CA_FIXLEN(["ab", "cd"], bytes: 2), "t" => CA_FLOAT64([1, 2]))
    r = CAFrame.new("k" => CA_FIXLEN(["ab", "zz"], bytes: 4), "t" => CA_FLOAT64([1, 2]))
    [:left, :inner, :outer, :right].each do |how|
      e = assert_raise(CArray::DataTypeError) { l.join(r, on: "k", how: how) }
      assert_match(/\Ajoin: the key "k" is fixlen 2 bytes wide on the left and 4 on the right/, e.message)
    end
    e = assert_raise(CArray::DataTypeError) { l.join_asof(r, on: "t", by: "k") }
    assert_match(/\Ajoin_asof: the key "k" is fixlen 2 bytes wide/, e.message)
    ls = CAFrame.new("k" => CArray.fixlen_string(["ab", "cd"], bytes: 2))
    rs = CAFrame.new("k" => CArray.fixlen_string(["ab", "zz"], bytes: 4))
    assert_equal ["ab", "cd", "zz"], ls.join(rs, on: "k", how: :outer)["k"].to_a
  end

  def test_align_refuses_nd_key_and_nd_reference
    e = assert_raise(ArgumentError) { @left.align("wind", CA_FLOAT64([1.2])) }
    assert_match(/align: the key "wind" has shape \[3, 2\]/, e.message)
    e = assert_raise(ArgumentError) { @left.align("t", CA_FLOAT64([[1, 2]])) }
    assert_match(/align: the reference has shape \[1, 2\]/, e.message)
  end

  def test_nd_payload_still_gathers
    l = CAFrame.new("k" => CA_INT64([1, 2, 5]))
    r = CAFrame.new("k" => CA_INT64([1, 2]), "v" => CA_FLOAT64([[1, 2], [3, 4]]))
    assert_equal [[1.0, 2.0], [3.0, 4.0], [UNDEF, UNDEF]], l.join(r, on: "k")["v"].to_a
  end
end

# join_asof's tolerance: is a duration for a time key.
class TestCAFrameJoinAsofBy < Test::Unit::TestCase
  def setup
    t = ->(a) { CArray.time(a, unit: :s) }
    @obs   = CAFrame.new("st"   => CA_OBJECT(%w[a b a b]),
                         "time" => t.(["2024-01-01 00:10", "2024-01-01 00:10",
                                       "2024-01-01 00:30", "2024-01-01 00:01"]),
                         "x"    => CA_INT64([1, 2, 3, 4]))
    @radar = CAFrame.new("st"   => CA_OBJECT(%w[b a a]),
                         "time" => t.(["2024-01-01 00:05", "2024-01-01 00:08", "2024-01-01 00:29"]),
                         "y"    => CA_INT64([10, 20, 30]))
  end

  def test_the_nearest_row_with_the_same_by_values
    j = @obs.join_asof(@radar, on: "time", by: "st")
    assert_equal %w[st time x y], j.column_names
    assert_equal [20, 10, 30, UNDEF], j["y"].to_a
  end

  def test_direction_and_tolerance_apply_within_the_group
    assert_equal [30, UNDEF, UNDEF, 10],
                 @obs.join_asof(@radar, on: "time", by: "st", direction: :ceil)["y"].to_a
    assert_equal [20, UNDEF, 30, UNDEF],
                 @obs.join_asof(@radar, on: "time", by: "st", tolerance: "3 minutes")["y"].to_a
  end

  def test_several_by_columns_and_a_masked_by_cell
    @obs["k"]   = CA_INT32([0, 0, 1, 0])
    @radar["k"] = CA_INT32([0, 1, 1])
    assert_equal [UNDEF, 10, 30, UNDEF],
                 @obs.join_asof(@radar, on: "time", by: %w[st k])["y"].to_a
    @obs["st"][1] = UNDEF
    assert_equal [UNDEF, UNDEF, 30, UNDEF],
                 @obs.join_asof(@radar, on: "time", by: %w[st k])["y"].to_a
  end

  def test_refuses_the_on_key_as_a_by_key
    assert_raise(ArgumentError) { @obs.join_asof(@radar, on: "time", by: "time") }
    assert_raise(ArgumentError) { @obs.join_asof(@radar, on: "time", by: []) }
  end
end

class TestCAFrameJoinAsofTimeTolerance < Test::Unit::TestCase
  def setup
    t = ->(a, unit = :s) { CArray.time(a, unit: unit) }
    @obs   = CAFrame.new("time" => t.(["2024-01-01 00:10", "2024-01-01 00:30", "2024-01-01 00:05"]),
                         "x" => CA_INT64([1, 2, 3]))
    @radar = CAFrame.new("time" => t.(["2024-01-01 00:20", "2024-01-01 00:00", "2024-01-01 00:09"]),
                         "y" => CA_INT64([10, 20, 30]))
  end

  def test_string_duration
    assert_equal [30, 10, 20], @obs.join_asof(@radar, on: "time", tolerance: "10 minutes")["y"].to_a
    assert_equal [30, UNDEF, 20], @obs.join_asof(@radar, on: "time", tolerance: "5 minutes")["y"].to_a
    assert_equal [30, UNDEF, UNDEF], @obs.join_asof(@radar, on: "time", tolerance: "1 minute")["y"].to_a
  end

  def test_timedelta_value_matches_the_string
    td = CATimedelta::Element.new(300, :s)
    assert_equal @obs.join_asof(@radar, on: "time", tolerance: "5 minutes")["y"].to_a,
                 @obs.join_asof(@radar, on: "time", tolerance: td)["y"].to_a
  end

  def test_duration_does_not_depend_on_the_key_unit
    coarse = CAFrame.new("time" => CArray.time(["2024-01-01 00:10", "2024-01-01 00:30"], unit: :m),
                         "x" => CA_INT64([1, 2]))
    assert_equal [30, 10], coarse.join_asof(@radar, on: "time", tolerance: "10 minutes")["y"].to_a
    assert_equal [30, UNDEF], coarse.join_asof(@radar, on: "time", tolerance: "1 minute")["y"].to_a
  end

  def test_bare_number_refused_for_a_time_key
    e = assert_raise(ArgumentError) { @obs.join_asof(@radar, on: "time", tolerance: 600) }
    assert_match(/time key needs a duration such as "10 minutes"/, e.message)
    assert_raise(ArgumentError) { @obs.join_asof(@radar, on: "time", tolerance: "soon") }
  end

  def test_numeric_key_takes_a_number_and_refuses_a_duration
    l = CAFrame.new("k" => CA_FLOAT64([5, 1.2]))
    r = CAFrame.new("k" => CA_FLOAT64([4, 0, 1]), "y" => CA_INT64([1, 2, 3]))
    assert_equal [UNDEF, 3], l.join_asof(r, on: "k", tolerance: 0.5)["y"].to_a
    e = assert_raise(ArgumentError) { l.join_asof(r, on: "k", tolerance: "10 minutes") }
    assert_match(/is a duration, but the key is float64; give a number/, e.message)
  end

  def test_locate_nearest_addr_takes_the_duration_too
    a = CArray.time(["2024-01-01 00:10"], unit: :s)
    ref = CArray.time(["2024-01-01 00:00", "2024-01-01 00:20"], unit: :s)
    assert_equal [UNDEF], a.locate_nearest_addr(ref, tolerance: "5 minutes").to_a
    assert_equal [0], a.locate_nearest_addr(ref, direction: :floor, tolerance: "10 minutes").to_a
  end
end

# how: :semi / :anti keep this frame's rows by whether +other+ has their key.
class TestCAFrameJoinSemiAnti < Test::Unit::TestCase
  def setup
    @left  = CAFrame.new("k" => CA_INT64([1, 2, UNDEF, 3, 2]),
                         "v" => CA_OBJECT(%w[a b c d e]))
    @right = CAFrame.new("k" => CA_FLOAT64([2, UNDEF, 4, 2]),
                         "v" => CA_INT32([10, 20, 30, 40]))
  end

  def test_semi_keeps_matched_rows_once_in_left_order
    s = @left.join(@right, on: "k", how: :semi)
    assert_equal ["k", "v"], s.column_names
    assert_equal [2, 2], s["k"].to_a
    assert_equal ["b", "e"], s["v"].to_a
  end

  def test_anti_keeps_unmatched_rows_and_masked_keys
    n = @left.join(@right, on: "k", how: :anti)
    assert_equal [1, UNDEF, 3], n["k"].to_a
    assert_equal ["a", "c", "d"], n["v"].to_a
  end

  def test_several_keys
    x = CAFrame.new("p" => CA_INT32([1, 1, 2]), "q" => CA_OBJECT(%w[a b a]), "r" => CA_INT32([7, 8, 9]))
    y = CAFrame.new("p" => CA_INT32([1, 2]), "q" => CA_OBJECT(%w[b a]))
    assert_equal [8, 9], x.join(y, on: ["p", "q"], how: :semi)["r"].to_a
    assert_equal [7], x.join(y, on: ["p", "q"], how: :anti)["r"].to_a
  end

  def test_other_with_no_rows
    e = CAFrame.new("k" => CA_INT64([]), "v" => CA_INT32([]))
    assert_equal 0, @left.join(e, on: "k", how: :semi).nrow
    assert_equal 5, @left.join(e, on: "k", how: :anti).nrow
    assert_equal 0, e.join(@left, on: "k", how: :anti).nrow
  end

  def test_shares_columns_and_index_as_filter
    df = CAFrame.new("k" => CA_INT64([1, 2, 3]), "v" => CA_INT32([4, 5, 6]))
    df = df.set_index("k")
    s = df.join(CAFrame.new("k" => CA_INT64([2, 3])), on: "k", how: :semi)
    assert_equal [2, 3], s.index.to_a
    s["v"][0] = 50
    assert_equal [4, 50, 6], df["v"].to_a
  end

  def test_refuses_suffixes
    [["_l", "_r"], false].each do |suffixes|
      e = assert_raise(ArgumentError) { @left.join(@right, on: "k", how: :semi, suffixes: suffixes) }
      assert_match(/how: :semi adds no column of the other frame/, e.message)
    end
  end
end
