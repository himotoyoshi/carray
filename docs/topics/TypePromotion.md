# Data type promotion

When the two operands of an arithmetic operator have different data types, the result has one data type for the whole array. This page gives that type for every pair of types, in three tables: two arrays, an array with a CScalar, and an array with a Ruby value.

The result type comes from the two data types alone. The values are not looked at, so the result can lose what one side held (see "When the result type loses a value" below).

The rules keep the result as narrow as the operands allow. Two integer types give an integer type no wider than the wider of the two, `float32` stays `float32`, and a scalar does not change the type of the array beside it unless it is of a higher kind (a Float beside an integer array, for example). An array of `uint8` or `int16` stays that size through a chain of operations with scalars.

`CArray.result_type` answers the same question without doing the work:

```ruby
CArray.result_type(CA_INT8([1]), CA_UINT8([1]))   #=> :uint8
CArray.result_type(CA_INT8([1]), 1.5)             #=> :float64
```

To get another type, convert one side before the operation, for example with `to_type(:float64)` or `to_type(:int16)`.

## The order of the types

The tables use this order of the data types:

```
boolean  int8  uint8  int16  uint16  int32  uint32  int64  uint64  float32  float64  cmplx64  cmplx128  object
```

The kinds, in the same order, are boolean, integer, float, complex and object.

## Two arrays

For two arrays, the type that comes later in the order is the result type. There are two exceptions: two boolean arrays give `int64`, and a `float64` array with a `cmplx64` array gives `cmplx128`. The rule is the same with the operands swapped, and the same for two CScalars.

Some consequences of the rule:

- A signed integer type with the unsigned type of the same size gives the unsigned type, so a negative value wraps: `CA_INT8([-2]) + CA_UINT8([1])` is `[255]`.
- An integer type with `float32` gives `float32`, for `int32` and `int64` too. An integer above 2²⁴ loses its low digits: `CA_INT32([16777217]) + CA_FLOAT32([0])` is `[16777216.0]`.
- `float64` with `cmplx64` gives `cmplx128`, not `cmplx64`: the parts of a `cmplx64` are `float32`, which would round the `float64` values. `CA_FLOAT64([0.1]) + CA_CMPLX64([0])` is `[0.1+0.0i]` in `cmplx128`.

In the table, the row is one operand and the column is the other.

| array | boolean | int8 | uint8 | int16 | uint16 | int32 | uint32 | int64 | uint64 | float32 | float64 | cmplx64 | cmplx128 | object |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| **boolean** | int64 | int8 | uint8 | int16 | uint16 | int32 | uint32 | int64 | uint64 | float32 | float64 | cmplx64 | cmplx128 | object |
| **int8** | int8 | int8 | uint8 | int16 | uint16 | int32 | uint32 | int64 | uint64 | float32 | float64 | cmplx64 | cmplx128 | object |
| **uint8** | uint8 | uint8 | uint8 | int16 | uint16 | int32 | uint32 | int64 | uint64 | float32 | float64 | cmplx64 | cmplx128 | object |
| **int16** | int16 | int16 | int16 | int16 | uint16 | int32 | uint32 | int64 | uint64 | float32 | float64 | cmplx64 | cmplx128 | object |
| **uint16** | uint16 | uint16 | uint16 | uint16 | uint16 | int32 | uint32 | int64 | uint64 | float32 | float64 | cmplx64 | cmplx128 | object |
| **int32** | int32 | int32 | int32 | int32 | int32 | int32 | uint32 | int64 | uint64 | float32 | float64 | cmplx64 | cmplx128 | object |
| **uint32** | uint32 | uint32 | uint32 | uint32 | uint32 | uint32 | uint32 | int64 | uint64 | float32 | float64 | cmplx64 | cmplx128 | object |
| **int64** | int64 | int64 | int64 | int64 | int64 | int64 | int64 | int64 | uint64 | float32 | float64 | cmplx64 | cmplx128 | object |
| **uint64** | uint64 | uint64 | uint64 | uint64 | uint64 | uint64 | uint64 | uint64 | uint64 | float32 | float64 | cmplx64 | cmplx128 | object |
| **float32** | float32 | float32 | float32 | float32 | float32 | float32 | float32 | float32 | float32 | float32 | float64 | cmplx64 | cmplx128 | object |
| **float64** | float64 | float64 | float64 | float64 | float64 | float64 | float64 | float64 | float64 | float64 | float64 | cmplx128 | cmplx128 | object |
| **cmplx64** | cmplx64 | cmplx64 | cmplx64 | cmplx64 | cmplx64 | cmplx64 | cmplx64 | cmplx64 | cmplx64 | cmplx64 | cmplx128 | cmplx64 | cmplx128 | object |
| **cmplx128** | cmplx128 | cmplx128 | cmplx128 | cmplx128 | cmplx128 | cmplx128 | cmplx128 | cmplx128 | cmplx128 | cmplx128 | cmplx128 | cmplx128 | cmplx128 | object |
| **object** | object | object | object | object | object | object | object | object | object | object | object | object | object | object |

## An array and a CScalar

A CScalar beside an array counts as a scalar, like a Ruby number, and not as a one-element array.

- If the CScalar is of the same kind as the array (both integers, both floats or both complex), the result has the array's type, whatever the width of the CScalar.
- If the kinds differ, the result has the type of the operand of the higher kind. A `float32` CScalar beside an `int8` array gives `float32`, and a `float64` CScalar beside a `cmplx64` array gives `cmplx64`.
- A boolean CScalar beside a boolean array gives `int64`, as two boolean arrays do.

```ruby
(CA_INT8([1, 2]) + CA_INT64(100)).data_type     #=> :int8
(CA_INT8([1, 2]) + CA_INT64([100])).data_type   #=> :int64     a one-element array
(CA_INT8([1]) + CA_FLOAT32(0.5)).data_type      #=> :float32
```

The rule is the same with the operands swapped. In the table, the row is the CScalar and the column is the array.

| CScalar | boolean | int8 | uint8 | int16 | uint16 | int32 | uint32 | int64 | uint64 | float32 | float64 | cmplx64 | cmplx128 | object |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| **boolean** | int64 | int8 | uint8 | int16 | uint16 | int32 | uint32 | int64 | uint64 | float32 | float64 | cmplx64 | cmplx128 | object |
| **int8** | int8 | int8 | uint8 | int16 | uint16 | int32 | uint32 | int64 | uint64 | float32 | float64 | cmplx64 | cmplx128 | object |
| **uint8** | uint8 | int8 | uint8 | int16 | uint16 | int32 | uint32 | int64 | uint64 | float32 | float64 | cmplx64 | cmplx128 | object |
| **int16** | int16 | int8 | uint8 | int16 | uint16 | int32 | uint32 | int64 | uint64 | float32 | float64 | cmplx64 | cmplx128 | object |
| **uint16** | uint16 | int8 | uint8 | int16 | uint16 | int32 | uint32 | int64 | uint64 | float32 | float64 | cmplx64 | cmplx128 | object |
| **int32** | int32 | int8 | uint8 | int16 | uint16 | int32 | uint32 | int64 | uint64 | float32 | float64 | cmplx64 | cmplx128 | object |
| **uint32** | uint32 | int8 | uint8 | int16 | uint16 | int32 | uint32 | int64 | uint64 | float32 | float64 | cmplx64 | cmplx128 | object |
| **int64** | int64 | int8 | uint8 | int16 | uint16 | int32 | uint32 | int64 | uint64 | float32 | float64 | cmplx64 | cmplx128 | object |
| **uint64** | uint64 | int8 | uint8 | int16 | uint16 | int32 | uint32 | int64 | uint64 | float32 | float64 | cmplx64 | cmplx128 | object |
| **float32** | float32 | float32 | float32 | float32 | float32 | float32 | float32 | float32 | float32 | float32 | float64 | cmplx64 | cmplx128 | object |
| **float64** | float64 | float64 | float64 | float64 | float64 | float64 | float64 | float64 | float64 | float32 | float64 | cmplx64 | cmplx128 | object |
| **cmplx64** | cmplx64 | cmplx64 | cmplx64 | cmplx64 | cmplx64 | cmplx64 | cmplx64 | cmplx64 | cmplx64 | cmplx64 | cmplx64 | cmplx64 | cmplx128 | object |
| **cmplx128** | cmplx128 | cmplx128 | cmplx128 | cmplx128 | cmplx128 | cmplx128 | cmplx128 | cmplx128 | cmplx128 | cmplx128 | cmplx128 | cmplx64 | cmplx128 | object |
| **object** | object | object | object | object | object | object | object | object | object | object | object | object | object | object |

## An array and a Ruby value

A Ruby value beside an array is taken as a CScalar of this type, and the rules of the previous section apply:

| Ruby value | taken as |
|---|---|
| `true`, `false` | `boolean` |
| Integer | `int64` |
| Float | `float64` |
| Complex | `cmplx64` beside a `float32` array, `cmplx128` beside any other |

So an Integer gives the array's type beside any array but a boolean one, and a Float gives `float64` beside an integer array and the array's type beside a float or complex array. `CA_FLOAT32([1]) + 0.1` stays `float32`. A Complex keeps the width of a `float32` array in the same way: `CA_FLOAT32([1]) + Complex(0, 1)` is `cmplx64`.

A Rational beside an integer or boolean array gives an `object` array of Rationals. Beside a float or complex array it gives the array's type. A BigDecimal follows the same rule: `object` beside an integer or boolean array, where its digits are kept, and the array's type beside a float or complex array, where it is rounded to a Float.

Other Ruby objects (a String, a Symbol, an Array) are refused beside a numeric or boolean array (`TypeError`). Beside an `object` array, each cell is computed by the cell's own Ruby method.

The rule is the same with the operands swapped: `1 + a` has the same type as `a + 1`. In the table, the row is the Ruby value and the column is the array.

| Ruby value | boolean | int8 | uint8 | int16 | uint16 | int32 | uint32 | int64 | uint64 | float32 | float64 | cmplx64 | cmplx128 | object |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| **`true`, `false`** | int64 | int8 | uint8 | int16 | uint16 | int32 | uint32 | int64 | uint64 | float32 | float64 | cmplx64 | cmplx128 | object |
| **Integer** | int64 | int8 | uint8 | int16 | uint16 | int32 | uint32 | int64 | uint64 | float32 | float64 | cmplx64 | cmplx128 | object |
| **Float** | float64 | float64 | float64 | float64 | float64 | float64 | float64 | float64 | float64 | float32 | float64 | cmplx64 | cmplx128 | object |
| **Complex** | cmplx128 | cmplx128 | cmplx128 | cmplx128 | cmplx128 | cmplx128 | cmplx128 | cmplx128 | cmplx128 | cmplx64 | cmplx128 | cmplx64 | cmplx128 | object |
| **Rational** | object | object | object | object | object | object | object | object | object | float32 | float64 | cmplx64 | cmplx128 | object |
| **BigDecimal** | object | object | object | object | object | object | object | object | object | float32 | float64 | cmplx64 | cmplx128 | object |

## When the result type loses a value

### An Integer the array's type cannot hold

An Integer operand (or an integer CScalar, taken at its value) that the integer array's type cannot hold is taken by what the operation does with it:

- `+ - * & | ^` give the answer modulo 2 ** bits, the same answer as computing in a wider type and cutting the result to the array's type.
- `pmin`, `pmax`, `clip`, `scatter_min!`, `scatter_max!`, `elem_min` and `elem_max` take a bound that can never be picked as the type's own bound. A bound that would be picked in every cell is refused (`RangeError`).
- `/`, `%`, `divmod` and `fmod` refuse it (`RangeError`), since cut to the type it would give another answer.
- Comparisons, `count` and the search methods answer by value: every `uint8` cell is `< 256`.
- The exponent of `**` is a count of multiplications, of any size.

```ruby
u = CA_UINT8([0, 1, 2])
(u + 256).to_a               #=> [0, 1, 2]
(u + -1).to_a                #=> [255, 0, 1]   the same as u - 1
u / 256                      # RangeError
(u < 256).to_a               #=> [true, true, true]
CA_INT8([1, 2]).pmin(1000).to_a   #=> [1, 2]
```

### An integer result the type cannot hold

An operation on integer arrays answers in the result type of the tables above, and a result that type cannot hold wraps modulo 2 ** bits: `+`, `-`, `*`, the unary `-`, `abs`, `abs2` and `square`, and their in-place forms. To keep the values, convert to a wider type first.

```ruby
(CA_INT8([127]) + CA_INT8([1])).to_a   #=> [-128]
(-CA_UINT8([5])).to_a                  #=> [251]
CA_INT8([-128]).abs.to_a               #=> [-128]
CA_INT8([100]).abs2.to_a               #=> [16]
CA_INT8([100]).int16.abs2.to_a         #=> [10000]
```

`sum`, `prod`, `wsum`, `cumsum` and `cumprod` are the exception: they total in int64 (uint64), and give float64 where the total does not fit.

### Storing a value

A store writes a value of the cell's type, so it does not follow the tables above:

- A number cell (an integer, float or complex one) takes a Numeric. A String or another object is refused (`TypeError`), also one with `to_i` or `to_f` such as a `Time`: `a[0] = "12"` raises. To read text as numbers, convert an object array with `to_type` or `as_type`, or give the text form `CA_INT32("1 2 3")`.
- An Integer the type cannot hold is refused (`RangeError`), in `a[i] = v`, `fill`, and `CA_INT8([...])`.
- A Float stored into an integer array loses its fraction (toward zero). A Float out of the type's range is refused (`RangeError`).
- An array stored into an array of another type is converted value by value, as `to_type` converts it.

```ruby
a = CA_INT32([1, 2])
a[0] = 1.7
a.to_a                       #=> [1, 2]
a[0] = 2 ** 40               # RangeError
a[0] = "3"                   # TypeError
CA_OBJECT(["3", "x"]).to_type(:int32).to_a   #=> [3, UNDEF]
```

### Operating in place

The in-place forms (`add!`, `sub!`, `mul!` and the others) write the result into the receiver, so the result type of the operation must be the receiver's type. An operand that would give another type is refused (`CArray::DataTypeError`):

```ruby
a = CA_INT32([3])
a.add!(1)                     # a is [4]
a.add!(CA_FLOAT64([1.5]))     # CArray::DataTypeError
a[] = a + 1.5                 # a is [5]: the float64 result is stored, losing the fraction
```

## Comparing values

The element-wise comparisons (`eq`, `ne`, `lt`, `le`, `gt`, `ge` and the operators `<`, `<=`, `>`, `>=`) follow the tables above with one change: an array of a signed integer type and an array of an unsigned one are compared in a type that holds both, so `CA_INT8([-1]).lt(CA_UINT8([1]))` is `[true]`. An integer array and a `float32` array are still compared in `float32`.

The methods that match the values of one array against another (`count(v)`, the search methods, `is_in`, the set operations and `locate_addr`) go further: an integer type of 32 bits or more beside `float32` meets it in `float64`, and a 64-bit signed and unsigned pair meets in `object`.

```ruby
CA_INT32([16777217]).eq(CA_FLOAT32([16777216])).to_a     #=> [true]
CA_INT32([16777217]).is_in(CA_FLOAT32([16777216])).to_a  #=> [false]
```

## Joining arrays

`CArray.stack`, `CArray.meld`, `CArray.concatenate`, `CAFrame.concatenate` and the other methods that join arrays (through `CArray.promote_list`) put the arrays in the type of the tables above. When that type would change some of the values, the join is refused with `CArray::DataTypeError`. This happens for a signed integer type with an unsigned one (in `uint8`, the `-1` of an `int8` array would read as `255`) and for an integer type of 32 bits or more with `float32`. An `int64` or `uint64` array with a `float64` or `cmplx128` one joins in that type while its integers are within 2\*\*53, and is refused when one is past it. Give the type with `data_type:`; the message names a type that holds both.

```ruby
CArray.stack([CA_INT8([-1]), CA_UINT8([1])])
  # CArray::DataTypeError: stack: int8 and uint8 meet in uint8, which changes
  #   some of their values; name the type to join them in (int16 holds both)
CArray.stack([CA_INT8([-1]), CA_UINT8([1])], data_type: :int16).to_a   #=> [[-1], [1]]
```

A frame has no `data_type:`, so convert the column first, for example with `to_type(:int16)`, or bring the frame to one type with `promote(:int16)`.
