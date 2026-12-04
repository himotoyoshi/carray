# Ruby/CArray

Ruby/CArray is an extension library for the multi-dimensional array class. It provides arrays of a single, uniform data type, with indexing and slicing in many forms, element-wise arithmetic and mathematical functions, reductions and statistics over the whole array or along any axis, and broadcasting between shapes that differ in size-1 axes. The features listed below are in addition to these.

## Features

* Every array carries a per-element mask for missing values, respected by reductions and statistics
* Views compose without copying — a write through the outermost view reaches the source data
* [MemoryView protocol](guides/users/15_memory_view.md) on both sides: share buffers with other numerical libraries without copying
* Define your own array class in pure Ruby while keeping the full CArray interface
* Kernel-style iteration: run a Ruby block over each sub-array spanning the axes you choose
* Faces: array types for time, strings and categories, with methods of their own on top of everything CArray does (experimental)
* Comes with a DataFrame ([`CAFrame`](guides/dataframe/README.md)) whose columns are plain CArrays, so masks and views keep working on them (experimental)

Each of these is shown, briefly and with a runnable example, in [A tour of the features](docs/FeatureTour.md).

## Install

```
gem install carray
```

Or add it to your `Gemfile`:

```ruby
gem "carray"
```

Requires Ruby 3.2 or later.

On a multi-core machine, parallel `make` cuts install time noticeably:

```
MAKEFLAGS="-j$(nproc)" gem install carray                     # Linux
MAKEFLAGS="-j$(sysctl -n hw.ncpu)" gem install carray         # macOS
```

If you build the gem on one machine and run it on another, as with a container image, see [Getting started](guides/users/00_getting_started.md#install) for the build option to use.

## Quick example

```ruby
require "carray"

# --- create a 2x3 array ---
a = CArray.float64(2, 3) { |i, j| i * 3 + j }
#  => [ [ 0.0, 1.0, 2.0 ],
#       [ 3.0, 4.0, 5.0 ] ]

# --- reductions over the whole array or along an axis ---
a.sum                      #  => 15.0                over the whole array
a.sum(axis: 0)             #  => [ 3.0, 5.0, 7.0 ]   sum down each column
a.sum(axis: 1)             #  => [ 3.0, 12.0 ]       sum across each row

# --- element-wise operations and functions ---
a + 1
#  => [ [ 1.0, 2.0, 3.0 ],
#       [ 4.0, 5.0, 6.0 ] ]

a.exp
#  => [ [  1.000,   2.718,   7.389 ],
#       [ 20.086,  54.598, 148.413 ] ]

# --- select by condition ---
a[(a % 2).eq(0)]           #  => [ 0.0, 2.0, 4.0 ]   the even elements

# --- views share storage with the original ---
a.reshape(3, 2)
#  => [ [ 0.0, 1.0 ],
#       [ 2.0, 3.0 ],
#       [ 4.0, 5.0 ] ]

a.transpose
#  => [ [ 0.0, 3.0 ],
#       [ 1.0, 4.0 ],
#       [ 2.0, 5.0 ] ]

a[0, nil]                  #  => [ 0.0, 1.0, 2.0 ]   the first row
a[nil, 0]                  #  => [ 0.0, 3.0 ]        the first column

a[nil, 1..2]               #  a block view of the last two columns
#  => [ [ 1.0, 2.0 ],
#       [ 4.0, 5.0 ] ]

# --- writing through a view updates the original ---
a[0, nil] = -1
a
#  => [ [ -1.0, -1.0, -1.0 ],
#       [  3.0,  4.0,  5.0 ] ]

# --- missing values ---
b = CArray.float64(2, 3) { |i, j| i * 3 + j }
b[0, 1] = UNDEF            #  mark some missing values
b[1, 2] = UNDEF
b
#  => [ [ 0.0, _, 2.0 ],
#       [ 3.0, 4.0, _ ] ]

b.sum                      #  => 9.0                 missing values are ignored
b.sum(axis: 0)             #  => [ 3.0, 4.0, 2.0 ]   (column sums)
b.sum(axis: 1)             #  => [ 2.0, 7.0 ]        (row sums)

# the mask is not NaN: dropping it to NaN lets IEEE rules take over instead
b.strip_mask(Float::NAN).sum(axis: 0)
#  => [ 3.0, NaN, NaN ]    NaN propagates rather than being ignored
```

## Documentation

#### Basics

* [Introduction](guides/users/introduction.md) — what Ruby/CArray is
* [Getting started](guides/users/00_getting_started.md) — install, and a first array
* [Creating arrays](guides/users/01_creating_arrays.md) — constructors, data types, filling
* [Indexing and slicing](guides/users/02_indexing_and_slicing.md) — elements, rows, blocks, conditions
* [Element-wise operations](guides/users/03_elementwise.md) — arithmetic and mathematical functions
* [Reduction and statistics](guides/users/04_reduction_and_statistics.md) — summaries, whole or per axis
* [Masks and missing values](guides/users/05_masks.md) — undefined elements, and how calculations treat them
* [Views](guides/users/06_views.md) — referring to data without copying
* [Broadcasting](guides/users/07_broadcasting.md) — shapes that differ

#### Using arrays

* [Indexer reference](guides/users/16_indexer_reference.md) — every form `[]` accepts

#### Data that is not plain numbers

* [Object arrays](guides/users/13_object_arrays.md) — arrays whose cells hold Ruby objects
* [Faces](guides/users/12_faces.md) — arrays that read their data as times, categories or strings

#### Processing along axes

* [Slab iteration](guides/users/11_slab_iteration.md) — running a Ruby block on each slab along an axis

#### Data frames

* [Data frames](guides/dataframe/README.md) — tables of named columns, each column a CArray

#### Appendix

* [Vocabulary](guides/users/08_vocabulary.md) — the terms used in these documents

## Experimental APIs

The following parts are still experimental:

* Faces: `CATime`, `CATimedelta`, `CACategorical`, the string arrays and record arrays
* `CAFrame`
* Grouping along an axis: `axis_group`, a categorical array used as an index, and `axis: :group`

## Contributing

Bug reports and feature requests are welcome — please open an issue.

**Before opening a pull request, read [CONTRIBUTING.md](CONTRIBUTING.md).** It is short, and it says which form a contribution is best sent in. A small, self-contained bug fix is fine as a pull request. Anything larger is better started as an issue: code here gets rewritten as a matter of course, so a patch for a larger change is likely to end up reimplemented rather than merged, and describing the problem gets you further than writing one.

## Credits

CArray is created and maintained by himotoyoshi.

Versions up to 2.0 were written by the author. For version 3.0, the author provided the design, and most of the implementation was rewritten with AI coding tools; it has been verified primarily through the test suite and practical use.

## License

MIT (after version 1.5.0)

Copyright (C) 2005-2026 himotoyoshi
