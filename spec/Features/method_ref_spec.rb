require "carray"
require 'rspec-power_assert'

describe "CArray#[]" do

  example "should refuse a Ruby Array as an index" do
    ca = CArray.int32(4,4).seq!
    expect { ca[[nil,-1]] }.to raise_error(TypeError)
    expect { ca[[0]] }.to raise_error(TypeError)
    expect { ca[[nil,-1],nil] }.to raise_error(TypeError)
    expect { ca[nil,[nil,-1]] }.to raise_error(TypeError)
    expect { ca[[nil,-1],[nil,-1]] }.to raise_error(TypeError)
  end

  example "should return the first row or column with a one-cell Range" do
    ca = CArray.int32(4,4).seq!
    is_asserted_by { ca[0..0].elements == 1 }
    is_asserted_by { ca[0..0, nil] == ca[(0..) % 4, nil] }
    is_asserted_by { ca[nil, 0..0] == ca[nil, (0..) % 4] }
  end

end
