# frozen_string_literal: true

module MessageDequeuer
  class State

    attr_accessor :send_result

    def sender_for(klass, *args, **kwargs)
      @cached_senders ||= {}
      key = [klass, args, kwargs]
      if kwargs[:decision] && (cached = @cached_senders[key]) && !cached.reusable?
        @cached_senders.delete(key).finish
      end
      @cached_senders[key] ||= begin
        klass_instance = klass.new(*args, **kwargs)
        klass_instance.start
        klass_instance
      end
    end

    def finished
      @cached_senders&.each_value do |sender|
        sender.finish
      rescue StandardError
        false
      end
    end

  end
end
