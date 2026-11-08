
require 'carray'
require "rspec-power_assert"

describe "TestCArrayCAWindow " do


  example "basic_features" do
    # ---
    a = CArray.int32(3,3).seq!
    b = a.window(-1..1, -1..1)
    is_asserted_by { CA_INT32([[0,0,0],
                         [0,0,1],
                         [0,3,4]]) ==  b }

    # ---
    a = CArray.int32(3,3).seq!
    b = a.window(-1..1, -1..1, fill_value: UNDEF)
    _ = UNDEF
    is_asserted_by { CA_INT32([[_,_,_],
                         [_,0,1],
                         [_,3,4]]) == b }
  end

  example "invalid_args" do
    # ---
    a = CArray.int32(3,3).seq
    expect { a.window(1) }.to raise_error(ArgumentError)
    expect { a.window([nil]) }.to raise_error(ArgumentError)
    expect { a.window(nil, [nil,2]) }.to raise_error(ArgumentError)
    expect { a.window(1..-1, nil) }.to raise_error(ArgumentError)
  end

  example "out_of_index" do
    # ---
    a = CArray.int32(3,3).seq
    i1 = CA_INT32([1,2,3])
    i2 = CA_INT32([-4,-3,-2])
    expect { a[i1,nil] }.to raise_error(IndexError)
    expect { a[nil,i1] }.to raise_error(IndexError)
    expect { a[i2,nil] }.to raise_error(IndexError)
    expect { a[nil,i2] }.to raise_error(IndexError)
  end

end
