
require "carray"
require 'rspec-power_assert'

using CArray::CoreExtensions

describe "CArray#eq" do

  example "returns 1 if self and other equal (int)" do
    ca123 = CA_INT32([123])

    is_asserted_by { (ca123).eq(123  )[0] == true }
    is_asserted_by { (ca123).eq(ca123)[0] == true }
  end

  example "returns 1 if self and other equal (object)" do
    ca123 = CA_OBJECT(["123"])

    is_asserted_by { (ca123).eq("123")[0] == true }
    is_asserted_by { (ca123).eq(ca123)[0] == true }
  end

  example "returns 1 if self and other equal (fixlen)" do
    ca123 = CA_FIXLEN(["123"], :bytes=>3)

    is_asserted_by { (ca123).eq("123")[0] == true }
    is_asserted_by { (ca123).eq(ca123)[0] == true }
  end

  example "returns 0 if self and other equal (int)" do
    ca123 = CA_INT32([123])
    ca124 = CA_INT32([124])

    is_asserted_by { (ca123).eq(124  )[0] == false }
    is_asserted_by { (ca123).eq(ca124)[0] == false }
  end

  example "returns 0 if self and other equal (object)" do
    ca123 = CA_OBJECT(["123"])
    ca124 = CA_OBJECT(["124"])

    is_asserted_by { (ca123).eq("124")[0] == false }
    is_asserted_by { (ca123).eq(ca124)[0] == false }
  end

  example "returns 0 if self and other equal (fixlen)" do
    ca123 = CA_FIXLEN(["123"], :bytes=>3)
    ca124 = CA_FIXLEN(["124"], :bytes=>3)
    ca12  = CA_FIXLEN(["12"], :bytes=>3)

    is_asserted_by { (ca123).eq("124")[0] == false }
    is_asserted_by { (ca123).eq(ca124)[0] == false }

    is_asserted_by { (ca123).eq("12")[0] == false }
    is_asserted_by { (ca123).eq(ca12)[0] == false }
  end

  example "returns 0 if self is a NaN" do
    nan = 0.0/0.0 

    is_asserted_by { (nan             ).eq(CA_FLOAT64([0.0]))[0] == false }
    is_asserted_by { (CA_FLOAT64([nan])).eq(0.0             )[0] == false }
    is_asserted_by { (CA_FLOAT64([nan])).eq(CA_FLOAT64([0.0]))[0] == false }
  end

  example "returns 0 if self and other are NaN" do
    nan = 0.0/0.0 

    is_asserted_by { (nan             ).eq(CA_FLOAT64([nan]))[0] == false }
    is_asserted_by { (CA_FLOAT64([nan])).eq(nan             )[0] == false }
    is_asserted_by { (CA_FLOAT64([nan])).eq(CA_FLOAT64([nan]))[0] == false }
  end

  example "returns 0 if other is a NaN" do
    nan = 0.0/0.0 

    is_asserted_by { (0.0             ).eq(CA_FLOAT64([nan]))[0] == false }
    is_asserted_by { (CA_FLOAT64([0.0])).eq(nan             )[0] == false }
    is_asserted_by { (CA_FLOAT64([0.0])).eq(CA_FLOAT64([nan]))[0] == false }
  end

end

