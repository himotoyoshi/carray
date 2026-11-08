require "carray"
require 'rspec-power_assert'

describe "CArray.linspace" do

  # 2020-07-10
  example "float range" do

    a = CArray.linspace(0.0,1.0)
    b = CArray.float64(100).span(0.0..1.0)
    
    is_asserted_by { a == b }

  end

  # 2020-07-10
  example "integer range -> float array" do

    a = CArray.linspace(0,1)
    b = CArray.float64(100).span(0.0..1.0)
    
    is_asserted_by { a == b }

  end

  # 2020-07-10
  example "specify number" do

    a = CArray.linspace(0.0,1.0,5)
    b = CArray.float64(5).span(0.0..1.0)
    
    is_asserted_by { a == b }

  end

  # 2026-07-21
  # linspace with an integer data_type: matches NumPy's
  # `np.linspace(x1, x2, n, dtype=int)`: values are computed in float
  # with endpoint-hitting step, then floored to the target type.
  example "integer array (NumPy-compatible)" do

    a = CArray.linspace(0, 10, 5, data_type: :int32)
    is_asserted_by { a == CA_INT32([0, 2, 5, 7, 10]) }

    #  Handles negative direction the same way NumPy does (round
    #  toward -infinity, not toward zero, so -2.5 -> -3).
    b = CArray.linspace(0, -10, 5, data_type: :int32)
    is_asserted_by { b == CA_INT32([0, -3, -5, -8, -10]) }

  end


end
  