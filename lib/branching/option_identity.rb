# frozen_string_literal: true

require_relative 'route'

module Branching
  # Maps one signer's existing DocuSeal radio/select value. The
  # caller supplies the translated word used for an empty option label.
  module OptionIdentity
    module_function

    def from_label(field, value, fallback_word:)
      unless field.is_a?(Hash) && %w[radio select].include?(field['type'])
        raise InvalidRoute, 'Anchor must be a single-choice field'
      end
      unless fallback_word.is_a?(String) && !fallback_word.match?(/\A[[:space:]]*\z/)
        raise InvalidRoute,
              'Invalid fallback label'
      end

      options = field['options']
      raise InvalidRoute, 'Anchor has no options' unless options.is_a?(Array) && !options.empty?

      labels = option_labels(options, fallback_word)
      return nil if value.nil? || (value.is_a?(String) && value.match?(/\A[[:space:]]*\z/))
      raise InvalidRoute, 'Invalid choice answer' unless value.is_a?(String) && labels.key?(value)

      labels.fetch(value)
    end

    def option_labels(options, fallback_word)
      labels = {}
      ids = Set.new
      options.each_with_index do |option, index|
        id = option.is_a?(Hash) && option['uuid']
        raise InvalidRoute, 'Invalid anchor option' unless id.is_a?(String) && !id.empty? && ids.add?(id)

        label = option['value']
        raise InvalidRoute, 'Invalid option label' unless label.nil? || label.is_a?(String)

        label = "#{fallback_word} #{index + 1}" if label.nil? || label.match?(/\A[[:space:]]*\z/)
        raise InvalidRoute, 'Ambiguous anchor labels' if labels.key?(label)

        labels[label] = id
      end

      labels
    end
    private_class_method :option_labels
  end
end
