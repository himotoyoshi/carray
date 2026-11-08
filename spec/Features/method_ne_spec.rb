require "carray"
require 'rspec-power_assert'

using CArray::CoreExtensions

describe "CArray#ne" do
  it "returns 0 if self is not a valid IEEE floating-point number" do
    nan = 0.0/0.0
    is_asserted_by { 0.0.ne(CA_FLOAT64(nan))[0] == true }
    is_asserted_by { nan.ne(CA_FLOAT64(nan))[0] == true }
    is_asserted_by { nan.ne(CA_FLOAT64(0.0))[0] == true }
    is_asserted_by { CA_FLOAT64(nan).ne(0.0)[0] == true }
    is_asserted_by { CA_FLOAT64(nan).ne(nan)[0] == true }
    is_asserted_by { CA_FLOAT64(0.0).ne(nan)[0] == true }
    is_asserted_by { CA_FLOAT64(nan).ne(CA_FLOAT64(0.0))[0] == true }
    is_asserted_by { CA_FLOAT64(nan).ne(CA_FLOAT64(nan))[0] == true }
    is_asserted_by { CA_FLOAT64(0.0).ne(CA_FLOAT64(nan))[0] == true }
  end
end
    