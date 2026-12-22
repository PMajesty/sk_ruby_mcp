# frozen_string_literal: true

module SkRubyMcp
  module Runtime
    # Resizes one exactly identified group in world axes. Uses local definition bounds,
    # full parent transforms and conservative sibling AABB collision checks.
    class GroupResizeOps
      MM_PER_INCH = 25.4
      COLLISION_GROWTH_TOLERANCE_MM3 = 100.0
      SIZE_TOLERANCE_MM = 0.25
      ANCHOR_TOLERANCE_MM = 0.10

      class Error < StandardError
        attr_reader :code

        def initialize(code, message)
          @code = code
          super(message)
        end
      end

      Plan = Struct.new(
        :group, :group_path, :parent_entities, :parent_transform, :axis, :axis_index,
        :target_size_mm, :old_bounds, :new_bounds, :world_transform, :local_transform,
        :anchor, :anchor_before_mm, :check_collisions, :collision_count,
        keyword_init: true
      )

      def initialize(model)
        @model = model
      end

      def plan(group_path:, axis:, target_size_mm:, anchor: 'min', check_collisions: true)
        path = group_path.to_s.split('/')
        fail_with('invalid_group_path', 'group_path must be an exact slash-separated path from the model root') if path.empty? || path.any?(&:empty?)

        axis_name = axis.to_s.downcase
        axis_index = { 'x' => 0, 'y' => 1, 'z' => 2 }[axis_name]
        fail_with('invalid_axis', 'axis must be x, y or z') if axis_index.nil?

        target_mm = Float(target_size_mm)
        fail_with('invalid_size', 'target_size_mm must be greater than zero') unless target_mm.finite? && target_mm.positive?

        anchor_name = anchor.to_s.downcase
        fail_with('invalid_anchor', 'anchor must be min, center or max') unless %w[min center max].include?(anchor_name)

        found = find_group_path(path)
        fail_with('group_not_found', "No group found at exact path #{group_path.inspect}") if found.nil?

        group = found[:group]
        if group.respond_to?(:locked?) && group.locked?
          fail_with('group_locked', "Group #{group_path.inspect} is locked")
        end

        world_transform = found[:parent_transform] * group.transformation
        ensure_axis_aligned!(world_transform, group_path)

        old_bounds = bounds_in_world(group, world_transform)
        old_size_in = old_bounds[:size][axis_index]
        fail_with('empty_group', 'The target group has no measurable geometry') unless old_size_in && old_size_in > 1.0e-8

        target_size_in = target_mm / MM_PER_INCH
        scale = target_size_in / old_size_in
        fail_with('scale_out_of_range', 'Requested resize is outside the safe scale range (0.05x to 20x)') unless scale.between?(0.05, 20.0)

        anchor_coordinate = case anchor_name
                            when 'min' then old_bounds[:min][axis_index]
                            when 'center' then (old_bounds[:min][axis_index] + old_bounds[:max][axis_index]) / 2.0
                            else old_bounds[:max][axis_index]
                            end
        anchor_point = point_for_axis(anchor_coordinate, axis_index)
        scales = [1.0, 1.0, 1.0]
        scales[axis_index] = scale
        world_resize = Geom::Transformation.scaling(anchor_point, *scales)
        local_resize = found[:parent_transform].inverse * world_resize * found[:parent_transform]
        new_bounds = transform_bounds(old_bounds, world_resize)

        siblings = sibling_entities(found[:parent_entities], group)
        collision_count = 0
        if check_collisions
          collisions = collision_changes(old_bounds, new_bounds, siblings, found[:parent_transform])
          collision_count = siblings.length
          unless collisions.empty?
            names = collisions.map { |row| row[:name] }.join(', ')
            fail_with('collision_detected', "Resize would increase bounding-box overlap with: #{names}")
          end
        end

        Plan.new(
          group: group,
          group_path: path.join('/'),
          parent_entities: found[:parent_entities],
          parent_transform: found[:parent_transform],
          axis: axis_name,
          axis_index: axis_index,
          target_size_mm: target_mm,
          old_bounds: old_bounds,
          new_bounds: new_bounds,
          world_transform: world_resize,
          local_transform: local_resize,
          anchor: anchor_name,
          anchor_before_mm: anchor_coordinate * MM_PER_INCH,
          check_collisions: check_collisions == true,
          collision_count: collision_count
        )
      rescue ArgumentError, TypeError
        fail_with('invalid_size', 'target_size_mm must be a finite positive number')
      end

      def apply(plan)
        plan.group.transform!(plan.local_transform)

        new_world_transform = plan.parent_transform * plan.group.transformation
        actual_bounds = bounds_in_world(plan.group, new_world_transform)
        actual_size_mm = actual_bounds[:size][plan.axis_index] * MM_PER_INCH
        unless (actual_size_mm - plan.target_size_mm).abs <= SIZE_TOLERANCE_MM
          fail_with('postcondition_failed', "Resize produced #{actual_size_mm.round(3)} mm; expected #{plan.target_size_mm.round(3)} mm")
        end

        old_other = plan.old_bounds[:size].each_with_index.reject { |_v, i| i == plan.axis_index }.map { |v, _i| v * MM_PER_INCH }
        new_other = actual_bounds[:size].each_with_index.reject { |_v, i| i == plan.axis_index }.map { |v, _i| v * MM_PER_INCH }
        unless old_other.zip(new_other).all? { |before, after| (before - after).abs <= SIZE_TOLERANCE_MM }
          fail_with('postcondition_failed', 'Resize changed a dimension other than the requested axis')
        end

        anchor_coordinate = case plan.anchor
                            when 'min' then actual_bounds[:min][plan.axis_index]
                            when 'center' then (actual_bounds[:min][plan.axis_index] + actual_bounds[:max][plan.axis_index]) / 2.0
                            else actual_bounds[:max][plan.axis_index]
                            end
        anchor_after_mm = anchor_coordinate * MM_PER_INCH
        unless (anchor_after_mm - plan.anchor_before_mm).abs <= ANCHOR_TOLERANCE_MM
          fail_with('postcondition_failed', 'Resize moved the requested anchor')
        end

        if plan.check_collisions
          siblings = sibling_entities(plan.parent_entities, plan.group)
          collisions = collision_changes(plan.old_bounds, actual_bounds, siblings, plan.parent_transform)
          unless collisions.empty?
            names = collisions.map { |row| row[:name] }.join(', ')
            fail_with('collision_detected', "Post-check found increased bounding-box overlap with: #{names}")
          end
        end

        {
          'ok' => true,
          'group_path' => plan.group_path,
          'axis' => plan.axis,
          'anchor' => plan.anchor,
          'old_size_mm' => round_mm(plan.old_bounds[:size][plan.axis_index] * MM_PER_INCH),
          'new_size_mm' => round_mm(actual_size_mm),
          'bounds_before_mm' => bounds_mm(plan.old_bounds),
          'bounds_after_mm' => bounds_mm(actual_bounds),
          'anchor_before_mm' => round_mm(plan.anchor_before_mm),
          'anchor_after_mm' => round_mm(anchor_after_mm),
          'anchor_preserved' => true,
          'other_axes_preserved' => true,
          'collision_check' => plan.check_collisions ? 'passed' : 'skipped',
          'collision_count' => plan.collision_count,
          'collision_method' => 'axis_aligned_bounding_boxes'
        }
      end

      private

      def fail_with(code, message)
        raise Error.new(code, message)
      end

      def find_group_path(segments)
        entities = @model.entities
        parent_transform = Geom::Transformation.new
        parent_entities = entities
        group = nil

        segments.each do |segment|
          candidates = entities.to_a.select do |entity|
            group_entity?(entity) && entity.respond_to?(:name) && entity.name.to_s == segment
          end
          fail_with('group_not_found', "No group named #{segment.inspect} at this level") if candidates.empty?
          fail_with('ambiguous_group', "More than one group named #{segment.inspect} exists at this level") if candidates.length > 1

          group = candidates.first
          parent_entities = entities
          parent_transform = parent_transform * group.transformation
          entities = group.entities
        end

        {
          group: group,
          parent_entities: parent_entities,
          parent_transform: parent_transform * identity_transform_inverse(group.transformation)
        }
      end

      def identity_transform_inverse(_last_transformation)
        # find_group_path stores the transform of the target as well; remove it to
        # return the transform of its parent coordinate system.
        @last_target_parent_transform
      end

      def group_entity?(entity)
        return entity.is_a?(Sketchup::Group) if defined?(Sketchup::Group)

        entity.respond_to?(:entities) && entity.respond_to?(:transformation) && !entity.respond_to?(:definition)
      end

      def component_entity?(entity)
        return entity.is_a?(Sketchup::ComponentInstance) if defined?(Sketchup::ComponentInstance)

        entity.respond_to?(:definition) && entity.respond_to?(:transformation)
      end

      def sibling_entities(entities, target)
        entities.to_a.select do |entity|
          !entity.equal?(target) && (group_entity?(entity) || component_entity?(entity))
        end
      end

      def identity_transform
        Geom::Transformation.new
      end

      def bounds_for(entity)
        if entity.respond_to?(:definition) && entity.definition.respond_to?(:bounds)
          entity.definition.bounds
        elsif entity.respond_to?(:local_bounds)
          entity.local_bounds
        else
          fail_with('bounds_unavailable', "Cannot read local bounds for #{entity.respond_to?(:name) ? entity.name : entity.class}")
        end
      end

      def bounds_in_world(entity, world_transform)
        local = bounds_for(entity)
        points = (0..7).map { |index| local.corner(index).transform(world_transform) }
        points_to_bounds(points)
      end

      def transform_bounds(bounds, transformation)
        corners = []
        8.times do |index|
          x = (index & 1).zero? ? bounds[:min][0] : bounds[:max][0]
          y = (index & 2).zero? ? bounds[:min][1] : bounds[:max][1]
          z = (index & 4).zero? ? bounds[:min][2] : bounds[:max][2]
          corners << Geom::Point3d.new(x, y, z).transform(transformation)
        end
        points_to_bounds(corners)
      end

      def points_to_bounds(points)
        xyz = points.map { |point| [point.x.to_f, point.y.to_f, point.z.to_f] }
        min = 3.times.map { |index| xyz.map { |row| row[index] }.min }
        max = 3.times.map { |index| xyz.map { |row| row[index] }.max }
        { min: min, max: max, size: 3.times.map { |index| max[index] - min[index] } }
      end

      def point_for_axis(coordinate, index)
        values = [0.0, 0.0, 0.0]
        values[index] = coordinate
        Geom::Point3d.new(*values)
      end

      def ensure_axis_aligned!(transformation, group_path)
        axes = [transformation.xaxis, transformation.yaxis, transformation.zaxis]
        dominant = axes.map do |vector|
          values = [vector.x.to_f, vector.y.to_f, vector.z.to_f]
          length = Math.sqrt(values.sum { |value| value * value })
          fail_with('unsupported_transform', "Group #{group_path.inspect} has a singular transform") if length <= 1.0e-10
          normalized = values.map { |value| value / length }
          index = normalized.each_with_index.max_by { |value, _i| value.abs }[1]
          fail_with('unsupported_transform', "Group #{group_path.inspect} is rotated or sheared; only world-axis-aligned groups are supported") if normalized[index].abs < 0.999
          index
        end
        fail_with('unsupported_transform', "Group #{group_path.inspect} has a non-axis-aligned transform") unless dominant.uniq.length == 3
      end

      def collision_changes(old_bounds, new_bounds, siblings, parent_transform)
        siblings.filter_map do |sibling|
          name = sibling.respond_to?(:name) ? sibling.name.to_s : ''
          sibling_transform = parent_transform * sibling.transformation
          sibling_bounds = bounds_in_world(sibling, sibling_transform)
          before = intersection_volume_mm3(old_bounds, sibling_bounds)
          after = intersection_volume_mm3(new_bounds, sibling_bounds)
          next unless after - before > COLLISION_GROWTH_TOLERANCE_MM3

          { name: name.empty? ? '(unnamed)' : name, before_overlap_mm3: before.round(1), after_overlap_mm3: after.round(1) }
        end
      end

      def intersection_volume_mm3(left, right)
        overlaps = 3.times.map do |index|
          [left[:max][index], right[:max][index]].min - [left[:min][index], right[:min][index]].max
        end
        return 0.0 if overlaps.any? { |distance| distance <= 0.0 }

        overlaps.inject(1.0) { |volume, distance| volume * distance } * (MM_PER_INCH**3)
      end

      def bounds_mm(bounds)
        {
          'min' => bounds[:min].map { |value| round_mm(value * MM_PER_INCH) },
          'max' => bounds[:max].map { |value| round_mm(value * MM_PER_INCH) },
          'size' => bounds[:size].map { |value| round_mm(value * MM_PER_INCH) }
        }
      end

      def round_mm(value)
        value.to_f.round(3)
      end
    end
  end
end
