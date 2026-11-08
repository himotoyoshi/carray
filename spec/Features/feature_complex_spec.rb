
require 'carray'
require "rspec-power_assert"

describe "TestComplex " do

  example "complex" do
    a = CArray.cmplx64(3,3) { 1 + 2*Complex::I }
    is_asserted_by { a.real == CArray.float32(3, 3) { 1 } }
    is_asserted_by { a.imag == CArray.float32(3, 3) { 2 } }
    a.real[] = -1
    a.imag[] = -2
    is_asserted_by { a.real == CArray.float32(3, 3) { -1 } }
    is_asserted_by { a.imag == CArray.float32(3, 3) { -2 } }
  end

  example "dcomplex" do
    a = CArray.cmplx128(3,3) { 1 + 2*Complex::I }
    is_asserted_by { a.real == CArray.float64(3, 3) { 1 } }
    is_asserted_by { a.imag == CArray.float64(3, 3) { 2 } }
    a.real = -1
    a.imag = -2
    is_asserted_by { a.real == CArray.float64(3, 3) { -1 } }
    is_asserted_by { a.imag == CArray.float64(3, 3) { -2 } }
  end

  example "conj" do
    a = CArray.cmplx64(3,3) { 1 + 2*Complex::I }
    a.conj!
    is_asserted_by { a.real == CArray.float32(3, 3) { 1 } }
    is_asserted_by { a.imag == CArray.float32(3, 3) { -2 } }
  end

  example "arg" do
    a = CArray.cmplx64(3,3) { 1 + 2*Complex::I }
    a.conj!
    is_asserted_by { a.real == CArray.float32(3, 3) { 1 } }
    is_asserted_by { a.imag == CArray.float32(3, 3) { -2 } }
  end


end
