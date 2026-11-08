require "carray"
require 'rspec-power_assert'

describe "CArray#is_nan" do
  example "returns 1 if self is not a valid IEEE floating-point number" do
    is_asserted_by { CA_FLOAT64(0.0).is_nan[0] == false }
    is_asserted_by { CA_FLOAT64(-1.5).is_nan[0] == false }
    is_asserted_by { (CA_FLOAT64(0.0)/CA_FLOAT64(0.0)).is_nan[0] == true }
    is_asserted_by { CA_FLOAT64(0.0/0.0).is_nan[0] == true }
  end
end

