# frozen_string_literal: true

module SkRubyMcp
  module Tools
    # Narrow, schema-driven resize operation for a single exactly named group.
    class ResizeGroup < ModelTool
      NAME = 'resize_group'
      TITLE = 'Resize one SketchUp group'
      DESCRIPTION = <<~TEXT.strip
        Resize one named SketchUp group to an exact dimension in millimetres. group_path must be the exact slash-separated hierarchy from the model root (for example "AI_SZAFKA_800/Front_szuflady_1"); no fuzzy matching is used. axis is a WORLD axis: x=width, y=depth, z=height. anchor defaults to min (the lower/left/front boundary on the selected axis), and may be center or max. Collision checks compare axis-aligned world bounding boxes of sibling groups/components before and after the planned edit; an edit that increases overlap is rejected. Only world-axis-aligned group transforms are supported. The operation validates the final size, unchanged other dimensions and preserved anchor, all in one undo transaction. This is a geometric bounding-box check, not a solid-intersection proof.
        Arguments: group_path (required exact path), axis (required x/y/z), target_size_mm (required positive millimetres), anchor (optional min/center/max; default min), check_collisions (optional boolean; default true).
      TEXT

      INPUT_SCHEMA = {
        type: 'object',
        properties: {
          group_path: {
            type: 'string',
            minLength: 1,
            description: 'Exact slash-separated group path from the model root, e.g. AI_SZAFKA_800/Front_szuflady_1.'
          },
          axis: {
            type: 'string',
            enum: %w[x y z],
            description: 'World axis: x=width, y=depth, z=height.'
          },
          target_size_mm: {
            type: 'number',
            exclusiveMinimum: 0,
            description: 'Desired final size along the selected axis, in millimetres.'
          },
          anchor: {
            type: 'string',
            enum: %w[min center max],
            description: 'Boundary to keep fixed: min, center or max. Default min.'
          },
          check_collisions: {
            type: 'boolean',
            description: 'Check sibling group/component bounding boxes before and after resizing (default true).'
          }
        },
        required: %w[group_path axis target_size_mm],
        additionalProperties: false
      }.freeze

      ALLOWED_KEYS = INPUT_SCHEMA[:properties].keys.map(&:to_s).freeze

      OUTPUT_SCHEMA = {
        type: 'object',
        properties: {
          ok: { type: 'boolean' },
          error: { type: 'string' },
          message: { type: 'string' },
          retry: { type: 'boolean' },
          group_path: { type: 'string' },
          axis: { type: 'string' },
          anchor: { type: 'string' },
          old_size_mm: { type: 'number' },
          new_size_mm: { type: 'number' },
          bounds_before_mm: { type: 'object' },
          bounds_after_mm: { type: 'object' },
          anchor_before_mm: { type: 'number' },
          anchor_after_mm: { type: 'number' },
          anchor_preserved: { type: 'boolean' },
          other_axes_preserved: { type: 'boolean' },
          collision_check: { type: 'string' },
          collision_count: { type: 'integer' },
          collision_method: { type: 'string' }
        },
        required: ['ok']
      }.freeze

      ANNOTATIONS = {
        title: TITLE,
        readOnlyHint: false,
        destructiveHint: true,
        idempotentHint: false,
        openWorldHint: false
      }.freeze

      def output_schema
        OUTPUT_SCHEMA
      end

      def parse_arguments(arguments)
        group_path = text(arguments['group_path'])
        return invalid('group_path is required') if group_path.to_s.strip.empty?

        axis = text(arguments['axis']).to_s.downcase
        return invalid('axis must be x, y or z') unless %w[x y z].include?(axis)

        target_size_mm = number(arguments['target_size_mm'], 'target_size_mm')
        return invalid('target_size_mm must be greater than zero') if target_size_mm.nil? || !target_size_mm.finite? || target_size_mm <= 0.0

        anchor = text(arguments['anchor']) || 'min'
        anchor = anchor.downcase
        return invalid('anchor must be min, center or max') unless %w[min center max].include?(anchor)

        check_collisions = arguments.key?('check_collisions') ? boolean(arguments['check_collisions'], 'check_collisions') : true

        {
          group_path: group_path.strip,
          axis: axis,
          target_size_mm: target_size_mm,
          anchor: anchor,
          check_collisions: check_collisions
        }
      end

      def run_on_model(model, parsed)
        ops = Runtime::GroupResizeOps.new(model)
        plan = ops.plan(**parsed)
        with_operation(model, 'MCP resize_group') { ops.apply(plan) }
      rescue Runtime::GroupResizeOps::Error => error
        {
          'ok' => false,
          'error' => error.code,
          'message' => error.message,
          'retry' => false
        }
      end
    end
  end
end
