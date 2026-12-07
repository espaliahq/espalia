# frozen_string_literal: true

# Runs a projection's resets through a hook for one block. Prepended once,
# never stubbed: Minitest's stub of a method another module prepends (the
# write catalogue wraps reset!) leaves it calling itself for good after.
module AroundResets
  KEY = :around_resets
  RESETS = %i[reset! reset_stream! reset_unbacked!].freeze
  WATCHED = Set.new
  WATCHED_LOCK = Mutex.new

  private

  # @param projection_class [Class]
  # @param around [Proc] called with the reset's name, its keyword arguments
  #   and a proc that runs the reset; its value is the reset's
  # @yield while each reset of projection_class goes through around
  def around_resets(projection_class, around)
    watch_resets(projection_class)
    outer = Thread.current[KEY]
    Thread.current[KEY] = (outer || {}).merge(projection_class => around)
    yield
  ensure
    Thread.current[KEY] = outer
  end

  def watch_resets(projection_class)
    WATCHED_LOCK.synchronize do
      next unless WATCHED.add?(projection_class)

      names = RESETS.select { projection_class.respond_to?(it) }
      projection_class.singleton_class.prepend(Module.new do
        names.each do |name|
          define_method(name) do |**args|
            around = Thread.current[KEY]&.[](self)
            around ? around.call(name, args, -> { super(**args) }) : super(**args)
          end
        end
      end)
    end
  end
end
