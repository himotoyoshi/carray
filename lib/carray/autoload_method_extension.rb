# Mixin that adds a small `autoload_method` DSL to a class:
#
#   class Foo
#     extend CArray::AutoloadMethodExtension
#     autoload_method "self.bar", "libfoo"   # singleton method stub
#     autoload_method "baz",      "libfoo"   # instance method stub
#   end
#
# Each stub requires `library` on first call; after the require, the
# real definition (which the library must install) replaces the stub
# and the original call is forwarded.
#
# Companion gems can extend their own classes with the same DSL.
# Module-wide monkey patching is avoided -- only classes that explicitly
# `extend CArray::AutoloadMethodExtension` gain the method.

class CArray
  # @private
  module AutoloadMethodExtension
    # Ruby 3.x can deadlock when Ractors require files at the same time, so a
    # stub loads its library only in the main Ractor there.  Ruby 4.0 and later
    # load from any Ractor.
    LOAD_IN_MAIN_RACTOR_ONLY = RUBY_VERSION.split(".").first.to_i < 4

    # @!visibility private
    def autoload_method(method, library)
      if method.to_s =~ /\Aself\.(.+)\z/
        name   = $1.to_sym
        target = singleton_class
      else
        name   = method.to_sym
        target = self
      end
      autoload_define(target, name, library, method)
    end

    private

    def autoload_define(target, name, library_given, spec_given)
      # The stub reads these two, so they are never assigned again: Ruby 4.0
      # refuses to make a Proc shareable when a variable it reads may be.
      library       = Ractor.make_shareable(library_given.to_s.dup)
      original_spec = Ractor.make_shareable(spec_given.to_s.dup)
      # Shareable, so the stub answers in any Ractor.  Where only the main
      # Ractor may load (LOAD_IN_MAIN_RACTOR_ONLY), another Ractor is told what
      # to load there instead.
      target.define_method(name, &Ractor.make_shareable(proc do |*args, **kwargs, &block|
        if LOAD_IN_MAIN_RACTOR_ONLY and Ractor.current != Ractor.main
          raise Ractor::IsolationError,
                "'#{original_spec}' is loaded on first use from '#{library}'; " \
                "require it in the main Ractor before other Ractors use it"
        end
        begin
          require library
        rescue LoadError
          raise "error in autoloading '#{library}' hooked by method " \
                "'#{original_spec}', check gem installation."
        end
        # The require is supposed to have replaced this stub with the real
        # definition. If it has not, the method does not exist anywhere, and
        # forwarding would land straight back here and keep doing so until the
        # stack gave out -- naming neither the method nor the library. Say
        # which, once.  The stub is told by its file: another Ractor may have
        # replaced it before this call read where the method was defined.
        if target.instance_method(name).source_location&.first == __FILE__
          raise NoMethodError,
                "'#{original_spec}' is registered for autoload from " \
                "'#{library}', but that library defines no such method"
        end
        send(name, *args, **kwargs, &block)
      end))
      # The library replaces the stub with a plain `def`, which `ruby -w`
      # reports as a redefinition.  Replacing is what the stub is for, so mark
      # it as aliased: Ruby does not warn when the old definition has an alias.
      tmp = :"__autoload_stub_#{name}__"
      target.send(:alias_method, tmp, name)
      target.send(:remove_method, tmp)
    end
  end
  private_constant :AutoloadMethodExtension
end
